#!/usr/bin/env python3
"""test_qwen_video.py — pins the qualified Qwen3.5-4B video request.

Run (from this dir):  python3 test_qwen_video.py

Each test states which part of the qualification notes
(or the 2026-11-03 review) it pins. No footage, GPU or network is used.
"""
import io
import json
import logging
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

import describe_worker as dw
import qwen_video as qv

HERE = Path(__file__).parent
PROMPTS = HERE / "prompts"

# qualification notes, section 3, copied verbatim (the markdown code span, single line).
SPEC_REGEX = (
    r'\{"description": "[^"\\\n]+", "interaction_evidence": "(none|ambiguous|direct)", '
    r'"interaction_likelihood": (0(\.[0-9]{1,2})?|1(\.00?)?)\}'
)

# Optional: a saved copy of the qualified request, to compare byte for byte.
# Not part of this repository; the test is skipped without it.
QUALIFIED_REQUESTS = Path(
    os.environ.get("DESCRIBE_QUALIFIED_REQUEST", "/nonexistent/interaction-v-zone-8f.json"))


def cfg(**kw) -> qv.QwenVideoConfig:
    return qv.QwenVideoConfig(**kw)


def prompt_text(name: str) -> str:
    with mock.patch.object(dw, "PROMPTS_DIR", PROMPTS):
        return qv.prompt_body_for_video(dw.load_prompt(name))


def utc(s: str) -> datetime:
    return datetime.fromisoformat(s.replace("Z", "+00:00"))


class RequestShapeTest(unittest.TestCase):
    """qualification notes, section 2: the exact request JSON."""

    FRAMES = [f"/tmp/describe-frames/ev-x/f{i}.jpg" for i in range(8)]

    def interaction(self, **kw):
        return qv.build_video_request(
            model="qwen3.5-4b", frame_paths=self.FRAMES, fps=8 / 19,
            text="LAYOUT\n\nPROMPT", kind=qv.KIND_INTERACTION, cfg=cfg(**kw))

    def test_interaction_request_is_exactly_the_qualified_one(self):
        self.assertEqual(self.interaction(), {
            "model": "qwen3.5-4b",
            "messages": [{"role": "user", "content": [
                {"type": "video", "frames": self.FRAMES, "fps": 8 / 19},
                {"type": "text", "text": "LAYOUT\n\nPROMPT"},
            ]}],
            "temperature": 0.0, "top_k": 1, "top_p": 1.0, "max_tokens": 96,
            "chat_template_kwargs": {"enable_thinking": False},
            "guided_decoding": {"regex": SPEC_REGEX},
            "logprobs": True, "top_logprobs": 10,
            "stream": False,
        })

    def test_qualified_request_without_logprobs_is_unchanged(self):
        body = self.interaction(logprobs=False)
        self.assertNotIn("logprobs", body)
        self.assertNotIn("top_logprobs", body)
        self.assertEqual(body["guided_decoding"], {"regex": SPEC_REGEX})

    def test_logprobs_only_on_guided_interaction_requests(self):
        gone = qv.build_video_request(model="m", frame_paths=self.FRAMES, fps=0.4, text="t",
                                      kind=qv.KIND_GONE, cfg=cfg())
        self.assertNotIn("logprobs", gone)
        unguided = qv.build_video_request(model="m", frame_paths=self.FRAMES, fps=0.4, text="t",
                                          kind=qv.KIND_INTERACTION, cfg=cfg(), guided=False)
        self.assertNotIn("logprobs", unguided)
        self.assertEqual(self.interaction(top_logprobs=5)["top_logprobs"], 5)

    def test_video_item_comes_first_and_there_is_one_user_message(self):
        body = self.interaction()
        self.assertEqual([m["role"] for m in body["messages"]], ["user"])
        content = body["messages"][0]["content"]
        self.assertEqual([c["type"] for c in content], ["video", "text"])
        self.assertEqual(list(content[0]), ["type", "frames", "fps"])

    def test_regex_guide_is_the_spec_regex_and_accepts_only_the_contract(self):
        self.assertEqual(qv.INTERACTION_REGEX, SPEC_REGEX)
        rx = re.compile(SPEC_REGEX)
        ok = ('{"description": "A person walked past.", "interaction_evidence": "none", '
              '"interaction_likelihood": 0.1}')
        self.assertTrue(rx.fullmatch(ok))
        for bad in (
            ok.replace('"none"', '"none|direct"'),
            ok.replace("0.1", "1.5"),
            '```json\n' + ok + '\n```',
            '{"description": "has \\" quote", "interaction_evidence": "none", "interaction_likelihood": 0}',
        ):
            self.assertFalse(rx.fullmatch(bad), bad)

    def test_gone_request_is_greedy_prose_without_guide(self):
        body = qv.build_video_request(
            model="qwen3.5-4b", frame_paths=self.FRAMES, fps=0.4, text="t",
            kind=qv.KIND_GONE, cfg=cfg())
        self.assertNotIn("guided_decoding", body)
        self.assertEqual(body["max_tokens"], 160)
        self.assertEqual((body["temperature"], body["top_k"], body["top_p"]), (0.0, 1, 1.0))
        self.assertNotIn("seed", body)

    def test_nonzero_temperature_is_never_sent_unseeded(self):
        body = self.interaction(temperature=0.15, seed=7)
        self.assertEqual((body["temperature"], body["seed"]), (0.15, 7))

    def test_no_event_context_and_no_context_reuse_fields(self):
        raw = json.dumps(self.interaction())
        self.assertNotIn("EVENT CONTEXT", raw)
        for key in ("reuse_context", "enable_context_reuse", "response_format"):
            self.assertNotIn(key, raw)

    def test_unknown_kind_is_rejected(self):
        with self.assertRaises(ValueError):
            qv.build_video_request(model="m", frame_paths=[], fps=1, text="", kind="tamper", cfg=cfg())

    def test_facts_first_is_rejected_and_has_no_hook(self):
        # RESULTS.md: facts-first scored 30/39 and 31/39 with 2 false direct.
        self.assertFalse(hasattr(qv, "facts_first_contract"))
        self.assertFalse(hasattr(qv, "escalation_plan"))


class PromptTest(unittest.TestCase):
    def test_video_wording_replaces_every_frame_phrase(self):
        text = prompt_text("interaction-generic")
        self.assertIn("You are reviewing a time-ordered video clip", text)
        self.assertIn("decide only from what the clip shows.", text)
        self.assertIn("the parked motorcycle", text)
        self.assertNotIn("{object}", text)
        gone = prompt_text("gone-generic")
        self.assertIn("seconds from the clip start", gone)
        self.assertIn("using the clip timestamps.", gone)

    def test_layout_paragraph_matches_the_qualified_wording(self):
        self.assertEqual(
            qv.layout_paragraph(8, 19.0, True),
            "The input is one short video clip from a fixed security camera: 8 frames sampled evenly "
            "over about 19 seconds, cropped to a close-up of the camera view around the usual place "
            "of the parked motorcycle. The clip is in time order; the timestamps in it are seconds "
            "from the clip start.\n\n")
        self.assertIn("showing the full camera view", qv.layout_paragraph(8, 19.0, False))

    @unittest.skipUnless(QUALIFIED_REQUESTS.exists(), "qualified request file not on this host")
    def test_reproduces_the_qualified_requests_for_the_golden_set(self):
        """Offline parity: structure and text of all 39 qualified requests.

        The file holds the requests the Nano scored 36/39 on (paths only, no
        footage). For each case, rebuild the request with the worker's builder
        from the case's frame count and window length and compare everything
        except the Nano-local frame paths.
        """
        qualified = json.loads(QUALIFIED_REQUESTS.read_text())
        self.assertEqual((qualified["temperature"], qualified["top_k"],
                          qualified["max_generate_length"]), (0.0, 1, 96))
        body_text = prompt_text("interaction-generic")
        self.assertEqual(len(qualified["requests"]), 39)
        for i, ref in enumerate(qualified["requests"]):
            with self.subTest(case=i + 1):
                video, text = ref["messages"][0]["content"]
                n = len(video["frames"])
                span = n / video["fps"]
                mine = qv.build_video_request(
                    model="qwen3.5-4b", frame_paths=video["frames"],
                    fps=qv.fps_from_offsets(qv.frame_offsets(span, n)),
                    text=qv.layout_paragraph(n, span, True) + body_text,
                    kind=qv.KIND_INTERACTION, cfg=cfg())
                got_video, got_text = mine["messages"][0]["content"]
                self.assertEqual(got_text, text)
                self.assertEqual([got_video["type"], got_text["type"]], ["video", "text"])
                self.assertAlmostEqual(got_video["fps"], video["fps"], places=9)
                self.assertEqual(len(got_video["frames"]), n)
                self.assertEqual((mine["temperature"], mine["top_k"], mine["max_tokens"]),
                                 (qualified["temperature"], qualified["top_k"],
                                  qualified["max_generate_length"]))


class FrameSamplingTest(unittest.TestCase):
    def test_default_is_eight_frames_regardless_of_window(self):
        for window in (9.0, 22.0, 54.0):
            self.assertEqual(qv.frame_count(window, cfg()), 8)

    def test_offsets_are_uniform_midpoints_and_fps_follows_spacing(self):
        offsets = qv.frame_offsets(19.0, 8)
        self.assertEqual(len(offsets), 8)
        self.assertAlmostEqual(offsets[0], 0.5 * 19 / 8)
        self.assertAlmostEqual(offsets[-1], 19 - 0.5 * 19 / 8)
        self.assertAlmostEqual(qv.fps_from_offsets(offsets), 8 / 19, places=12)
        # 16 frames over 22 s -> 0.727 fps; spacing 1.375 s
        o16 = qv.frame_offsets(22.0, 16)
        self.assertAlmostEqual(qv.fps_from_offsets(o16), 16 / 22, places=12)

    def test_spacing_scales_count_with_the_window_and_stays_even_and_capped(self):
        c = cfg(frames=16, frame_spacing_s=1.5)
        self.assertEqual(qv.frame_count(9.0, c), 6)      # 9/1.5 = 6
        self.assertEqual(qv.frame_count(15.0, c), 10)
        self.assertEqual(qv.frame_count(22.0, c), 14)    # 14.67 -> 15 -> even 14
        self.assertEqual(qv.frame_count(60.0, c), 16)    # capped
        self.assertEqual(qv.frame_count(2.0, c), 4)      # floor
        for w in range(1, 90):
            self.assertEqual(qv.frame_count(float(w), c) % 2, 0)

    def test_env_configuration_default_and_sixteen(self):
        with mock.patch.dict(os.environ, {}, clear=False):
            for k in ("DESCRIBE_QWEN_FRAMES", "DESCRIBE_QWEN_FRAMES_MAX", "DESCRIBE_QWEN_FRAME_SPACING_S"):
                os.environ.pop(k, None)
            self.assertEqual(qv.load_config().frames, 8)
        with mock.patch.dict(os.environ, {"DESCRIBE_QWEN_FRAMES": "16"}):
            self.assertEqual(qv.load_config().frames, 16)
        with mock.patch.dict(os.environ, {"DESCRIBE_QWEN_FRAMES": "99"}):
            self.assertEqual(qv.load_config().frames, 16)   # capped at frames_max
        with mock.patch.dict(os.environ, {"DESCRIBE_QWEN_FRAMES": "7"}):
            self.assertEqual(qv.load_config().frames, 6)    # tubelets pair frames

    def test_temperature_and_seed_defaults_are_greedy(self):
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("DESCRIBE_QWEN_TEMPERATURE", None)
            self.assertEqual(qv.load_config().temperature, 0.0)


class WindowTest(unittest.TestCase):
    AT = utc("2026-11-03T12:00:00Z")

    def window(self, alert, total_s, after=5.0, **kw):
        t2 = self.AT + timedelta(seconds=after)
        return qv.select_window(alert, self.AT, t2 - timedelta(seconds=total_s), t2, cfg(**kw))

    def test_default_is_uniform_over_the_whole_window_for_every_length(self):
        self.assertEqual(qv.load_config().window_policy, "uniform")
        self.assertEqual(qv.load_config().frame_spacing_s, 0.0)
        for alert, total in (("interaction_observed", 22.0), ("interaction_observed", 54.0),
                             ("interaction_observed", 78.0), ("person_at_bike", 30.0), ("gone", 75.0)):
            with self.subTest(alert=alert, total=total):
                w = self.window(alert, total)
                self.assertEqual((w.policy, w.duration_s), ("uniform", total))

    def test_auto_policy_is_uniform_up_to_the_limit_and_centred_above_it(self):
        w = self.window("interaction_observed", 22.0, window_policy="auto")
        self.assertEqual((w.policy, w.duration_s), ("uniform", 22.0))

    def test_long_interaction_window_is_centred_on_the_decision_instant(self):
        w = self.window("interaction_observed", 54.0, window_policy="auto")
        self.assertEqual(w.policy, "centred")
        self.assertEqual((w.start, w.end), (self.AT - timedelta(seconds=10), self.AT + timedelta(seconds=5)))

    def test_long_person_at_bike_window_uses_the_adr_offsets(self):
        w = self.window("person_at_bike", 60.0, after=1.0, window_policy="auto")
        self.assertEqual((w.start, w.end), (self.AT - timedelta(seconds=15), self.AT + timedelta(seconds=1)))

    def test_gone_is_centred_on_the_absent_edge_not_the_alert(self):
        # t1 = episode start - 10 s = alert - 70 s, t2 = alert + 5 s (75 s)
        w = self.window("gone", 75.0, window_policy="auto")
        edge = self.AT - timedelta(seconds=60)
        self.assertEqual((w.policy, w.start, w.end),
                         ("centred", edge - timedelta(seconds=10), edge + timedelta(seconds=10)))

    def test_centred_window_is_clamped_to_the_clip_range(self):
        t2 = self.AT + timedelta(seconds=2)
        w = qv.select_window("interaction_observed", self.AT, self.AT - timedelta(seconds=40), t2,
                             cfg(window_max_s=10, window_policy="auto"))
        self.assertEqual(w.end, t2)

    def test_policy_overrides(self):
        self.assertEqual(self.window("interaction_observed", 54.0, window_policy="centred").policy, "centred")
        self.assertEqual(self.window("interaction_observed", 20.0, window_policy="centred").policy, "centred")
        with mock.patch.dict(os.environ, {"DESCRIBE_QWEN_WINDOW_POLICY": "auto"}):
            self.assertEqual(qv.load_config().window_policy, "auto")
        with mock.patch.dict(os.environ, {"DESCRIBE_QWEN_WINDOW_POLICY": "bogus"}):
            self.assertEqual(qv.load_config().window_policy, "uniform")

    def test_missing_clip_range_falls_back_to_the_adr_window_around_at(self):
        w = qv.select_window("interaction_observed", self.AT, None, None, cfg())
        self.assertEqual(w.duration_s, 15.0)
        self.assertIsNone(qv.select_window("interaction_observed", None, None, None, cfg()))
        self.assertIsNone(qv.select_window("interaction_observed", self.AT, self.AT, self.AT, cfg()))


def stamp(box, frames=40, frame=(1920, 1080), zone=(900, 500, 1300, 800)):
    out = {"schema": qv.BIKE_BOX_SCHEMA, "box": list(box), "frames": frames,
           "first": "2026-11-03T12:00:00Z", "last": "2026-11-03T12:00:10Z", "frame": list(frame)}
    if zone is not None:
        out["zone"] = list(zone)
    return {qv.BIKE_BOX_KEY: json.dumps(out)}


def bcfg(**kw) -> qv.QwenVideoConfig:
    return qv.QwenVideoConfig(crop_source="bike_box", **kw)


def crop_zone(box=(720, 500, 951, 720), frame=(1920, 1080)) -> dict:
    return {qv.CROP_ZONE_KEY: json.dumps({"schema": qv.CROP_ZONE_SCHEMA, "box": list(box), "frame": list(frame)})}


class ZoneCropTest(unittest.TestCase):
    def test_default_is_the_qualified_zone_crop_plus_fifteen_percent_per_side(self):
        self.assertEqual(cfg().crop_source, "zone")
        meta = {**crop_zone(), **stamp((1000, 600, 1200, 700))}
        d = qv.decide_crop(meta, 1920, 1080, cfg())
        self.assertEqual((d.source, d.reason), (qv.CROP_REGISTERED_ZONE, None))
        # 231x220 zone bound: 1.3x per dimension, as register.py cuts it.
        self.assertEqual(d.box, qv._pad_and_align((720, 500, 951, 720), 0.15, 1920, 1080))
        self.assertEqual(d.box, (684, 466, 986, 754))

    def test_without_a_crop_zone_it_falls_back_to_the_bike_box_with_the_reason(self):
        for reason, meta in {
            "no_crop_zone_stamp": {},
            "crop_zone_malformed": {qv.CROP_ZONE_KEY: "{not json"},
            "frame_size_mismatch": crop_zone(frame=(1280, 720)),
        }.items():
            with self.subTest(reason=reason):
                with self.assertLogs("describe_worker.qwen_video", level="WARNING") as logs:
                    d = qv.decide_crop({**meta, **stamp((1000, 600, 1200, 700))}, 1920, 1080, cfg(), "evt-2")
                self.assertEqual((d.source, d.reason), (qv.CROP_BIKE_BOX, reason))
                self.assertIn(reason, "\n".join(logs.output))

    def test_reasons_chain_when_both_stamps_are_missing(self):
        with self.assertLogs("describe_worker.qwen_video", level="WARNING"):
            d = qv.decide_crop({}, 1920, 1080, cfg())
        self.assertEqual((d.source, d.reason), (qv.CROP_FULL_FRAME, "no_crop_zone_stamp,no_bike_box_stamp"))

    def test_bike_box_source_ignores_the_crop_zone(self):
        d = qv.decide_crop({**crop_zone(), **stamp((1000, 600, 1200, 700))}, 1920, 1080, bcfg())
        self.assertEqual(d.source, qv.CROP_BIKE_BOX)

    def test_env_selects_the_source_and_rejects_unknown_values(self):
        with mock.patch.dict(os.environ, {"DESCRIBE_CROP_SOURCE": "bike_box"}):
            self.assertEqual(qv.load_config().crop_source, "bike_box")
        with mock.patch.dict(os.environ, {"DESCRIBE_CROP_SOURCE": "nope"}):
            self.assertEqual(qv.load_config().crop_source, "zone")


class CropTest(unittest.TestCase):
    def test_crop_is_the_union_box_plus_fifteen_percent_per_side_even_aligned(self):
        d = qv.decide_crop(stamp((1000, 600, 1200, 700)), 1920, 1080, bcfg())
        self.assertEqual(d.source, qv.CROP_BIKE_BOX)
        self.assertIsNone(d.reason)
        # 200x100 box: pad 30 / 15 per side -> 970..1230 x 585..715
        self.assertEqual(d.box, (970, 584, 1230, 716))
        for v in d.box:
            self.assertEqual(v % 2, 0)

    def test_crop_is_clamped_to_the_frame(self):
        d = qv.decide_crop(stamp((1800, 1000, 1915, 1078), zone=None), 1920, 1080, bcfg())
        self.assertEqual(d.source, qv.CROP_BIKE_BOX)
        self.assertLessEqual(d.box[2], 1920)
        self.assertLessEqual(d.box[3], 1080)

    def test_each_sanity_failure_falls_back_with_a_logged_reason(self):
        cases = {
            "bike_box_too_few_frames": stamp((1000, 600, 1200, 700), frames=1),
            "bike_box_too_small": stamp((1000, 600, 1010, 610)),
            "bike_box_too_large": stamp((0, 0, 1900, 1000), zone=None),
            "bike_box_outside_zone": stamp((100, 100, 300, 200)),
            "bike_box_too_large_for_zone": stamp((600, 300, 1500, 900)),
            "bike_box_outside_frame": stamp((1700, 900, 2400, 1000), zone=None),
            "frame_size_mismatch": stamp((1000, 600, 1200, 700), frame=(1280, 720)),
            "bike_box_malformed": {qv.BIKE_BOX_KEY: "{not json"},
            "no_bike_box_stamp": {},
        }
        for reason, meta in cases.items():
            with self.subTest(reason=reason):
                with self.assertLogs("describe_worker.qwen_video", level="WARNING") as logs:
                    d = qv.decide_crop(meta, 1920, 1080, bcfg(), event_id="evt-1")
                self.assertEqual(d.reason, reason)
                self.assertIn(reason, "\n".join(logs.output))
                self.assertIn("evt-1", "\n".join(logs.output))
                self.assertNotEqual(d.source, qv.CROP_BIKE_BOX)

    def test_fallback_order_zone_bounds_then_configured_box_then_full_frame(self):
        bad_box_with_zone = stamp((100, 100, 300, 200))           # outside the zone
        d = qv.decide_crop(bad_box_with_zone, 1920, 1080, bcfg())
        self.assertEqual(d.source, qv.CROP_ZONE_BOUNDS)
        self.assertEqual(d.box, qv._pad_and_align((900, 500, 1300, 800), 0.15, 1920, 1080))

        d = qv.decide_crop({}, 1920, 1080, bcfg(fallback_box=(800.0, 400.0, 1400.0, 900.0)))
        self.assertEqual((d.source, d.box), (qv.CROP_CONFIGURED, (800, 400, 1400, 900)))

        d = qv.decide_crop({}, 1920, 1080, bcfg())
        self.assertEqual((d.source, d.box, d.reason), (qv.CROP_FULL_FRAME, None, "no_bike_box_stamp"))

    def test_grid_matches_the_qualified_geometry_and_respects_the_token_budget(self):
        c = cfg()
        # ~320x288 stays on its own 32-grid: 90 tokens per tubelet.
        self.assertEqual(qv.grid_size(314, 290, 4, c), (320, 288))
        # A big crop is scaled down until a tubelet is within the budget.
        gw, gh = qv.grid_size(900, 600, 8, c)
        self.assertLessEqual((gw // 32) * (gh // 32), c.max_tokens_per_tubelet)
        self.assertEqual((gw % 32, gh % 32), (0, 0))
        # And the engine input limit bounds the total video tokens.
        gw, gh = qv.grid_size(900, 600, 14, cfg(max_input_tokens=1024))
        self.assertLessEqual(7 * 2 * (gw // 32) * (gh // 32) // 2 * 2, 1024)


class ExtractionTest(unittest.TestCase):
    def test_frames_are_jpeg_same_size_and_cropped_to_the_grid(self):
        from PIL import Image

        def fake_extract(_ffmpeg, _clip, t):
            buf = io.BytesIO()
            Image.new("RGB", (1920, 1080), (int(t * 10) % 255, 20, 30)).save(buf, format="PNG")
            return buf.getvalue()

        crop = qv.CropDecision((970, 584, 1230, 716), qv.CROP_BIKE_BOX, None)
        offsets = qv.frame_offsets(19.0, 8)
        with tempfile.TemporaryDirectory() as tmp:
            video = qv.extract_video_frames(Path("clip.mp4"), offsets, crop, Path(tmp) / "ev", cfg(),
                                            extract=fake_extract)
            self.assertEqual(len(video.frames), 8)
            self.assertEqual([p.name for p in video.frames], [f"f{i}.jpg" for i in range(8)])
            sizes = set()
            for p in video.frames:
                with Image.open(p) as im:
                    sizes.add(im.size)
            self.assertEqual(sizes, {video.size})
            self.assertEqual(video.size, (256, 128))
            with Image.open(video.frames[0]) as im:
                self.assertEqual(im.format, "JPEG")
            self.assertEqual(video.tokens, 4 * 8 * 4)
            self.assertAlmostEqual(video.fps, 8 / 19, places=12)
            self.assertTrue(all(str(p).startswith(tmp) for p in video.frames))

    def test_a_missing_frame_fails_the_whole_extraction(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertIsNone(qv.extract_video_frames(
                Path("clip.mp4"), [1.0, 2.0], qv.CropDecision(None, qv.CROP_FULL_FRAME, None),
                Path(tmp), cfg(), extract=lambda *_: None))


T0 = utc("2026-11-03T12:00:00Z")


def grid_pts(seconds: float, fps: int = 10, first_s: float = 0.0) -> list[int]:
    step = 1_000_000_000 // fps
    return [int(first_s * 1e9) + k * step for k in range(int(seconds * fps))]


class TimelineTest(unittest.TestCase):
    """MediaMTX starts a clip at the previous IDR: place samples by real PTS."""

    def test_lead_in_is_the_excess_of_the_display_span_over_the_request(self):
        tl = qv.build_timeline(grid_pts(25), T0, 22, cfg())
        self.assertAlmostEqual(tl.lead_in_s, 3.0)
        self.assertEqual(tl.origin, T0 - timedelta(seconds=3))
        self.assertAlmostEqual(tl.span_s, 25.0)
        # No excess -> no lead-in; a short clip has none either.
        self.assertEqual(qv.build_timeline(grid_pts(22), T0, 22, cfg()).lead_in_s, 0.0)
        short = qv.build_timeline(grid_pts(18), T0, 22, cfg())
        self.assertEqual(short.lead_in_s, 0.0)
        self.assertAlmostEqual((short.end - T0).total_seconds(), 18.0)

    def test_implausible_lead_in_is_clamped_and_logged(self):
        with self.assertLogs("describe_worker.qwen_video", level="WARNING"):
            tl = qv.build_timeline(grid_pts(40), T0, 22, cfg(max_lead_in_s=4.0))
        self.assertEqual(tl.lead_in_s, 4.0)

    def test_samples_stay_inside_the_requested_window_not_the_lead_in(self):
        tl = qv.build_timeline(grid_pts(25), T0, 22, cfg())
        plan = qv.plan_samples(tl, T0, T0 + timedelta(seconds=22), 8)
        self.assertEqual(len(plan.offsets_s), 8)
        for t in plan.utc:
            self.assertGreaterEqual(t, T0)
            self.assertLessEqual(t, T0 + timedelta(seconds=22))
        # Nominal midpoints (i + .5) * 22 / 8 after the requested start, i.e.
        # 3 s later in clip time because of the lead-in; snapped to the 0.1 s grid.
        for i, offset in enumerate(plan.offsets_s):
            self.assertAlmostEqual(offset, 3.0 + (i + 0.5) * 22 / 8, delta=0.051)
        self.assertGreaterEqual(plan.offsets_s[0], 3.0)
        self.assertAlmostEqual(plan.window_s, 22.0)
        self.assertAlmostEqual(plan.fps, 8 / 22, delta=0.005)

    def test_the_old_nominal_offsets_would_have_sampled_the_lead_in(self):
        nominal = qv.frame_offsets(22.0, 8)
        self.assertLess(nominal[0], 3.0)   # inside the 3 s lead-in; what the PR fixes

    def test_pts_origin_is_the_first_displayed_frame_not_zero(self):
        tl = qv.build_timeline(grid_pts(25, first_s=100.0), T0, 22, cfg())
        plan = qv.plan_samples(tl, T0, T0 + timedelta(seconds=22), 8)
        self.assertEqual(plan.pts_ns[0] - 100_000_000_000, round(plan.offsets_s[0] * 1e9))
        self.assertGreaterEqual(plan.offsets_s[0], 3.0)
        self.assertLess(plan.offsets_s[-1], 25.0)

    def test_window_beyond_the_clip_is_truncated_to_what_exists(self):
        tl = qv.build_timeline(grid_pts(18), T0, 22, cfg())
        plan = qv.plan_samples(tl, T0, T0 + timedelta(seconds=22), 8)
        self.assertAlmostEqual(plan.window_s, 18.0)
        self.assertIsNone(qv.plan_samples(tl, T0 + timedelta(seconds=40), T0 + timedelta(seconds=50), 8))

    def test_low_frame_rate_cannot_supply_distinct_frames(self):
        tl = qv.build_timeline(grid_pts(22, fps=1), T0, 22, cfg())
        self.assertIsNotNone(qv.plan_samples(tl, T0, T0 + timedelta(seconds=22), 8))
        self.assertIsNone(qv.plan_samples(tl, T0, T0 + timedelta(seconds=2), 8))

    def test_pts_parser_follows_the_eval_convention_and_fails_closed(self):
        ok = {"frames": [{"best_effort_timestamp_time": "0.000000000"},
                         {"best_effort_timestamp_time": "0"},
                         {"best_effort_timestamp_time": "0.000000001"}]}
        self.assertEqual(qv.parse_display_pts(ok), [0, 0, 1])
        for bad in ({"frames": []}, {}, {"frames": [{"best_effort_timestamp_time": "N/A"}]},
                    {"frames": [{"best_effort_timestamp_time": "-1"}]},
                    {"frames": [{"best_effort_timestamp_time": "2"}, {"best_effort_timestamp_time": "1"}]},
                    {"frames": [{"best_effort_timestamp_time": "0.0000000001"}]}):
            with self.subTest(bad=bad):
                with self.assertRaises(ValueError):
                    qv.parse_display_pts(bad)


@unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "ffmpeg not installed")
class SyntheticLeadInClipTest(unittest.TestCase):
    """A real clip whose red channel encodes its display time (10 per second),
    25 s long for a 22 s request, so the first 3 s are lead-in."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.clips = {}
        for name, extra in (("zero", []), ("offset", ["-output_ts_offset", "5"])):
            path = Path(cls.tmp.name) / f"{name}.mp4"
            subprocess.run(
                ["ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i",
                 "color=c=black:size=320x240:rate=10:duration=25,format=rgb24,"
                 "geq=r='min(255,T*10)':g=0:b=0",
                 "-c:v", "libx264", "-pix_fmt", "yuv420p", "-g", "20", *extra, str(path)],
                check=True)
            cls.clips[name] = path

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def sampled_clip_times(self, clip, n=8):
        from PIL import Image
        pts = qv.probe_display_pts(clip)
        tl = qv.build_timeline(pts, T0, 22, cfg())
        plan = qv.plan_samples(tl, T0, T0 + timedelta(seconds=22), n)
        video = qv.extract_video_frames(
            clip, plan.offsets_s, qv.CropDecision(None, qv.CROP_FULL_FRAME, None),
            Path(self.tmp.name) / f"frames-{clip.stem}-{n}", cfg())
        times = []
        for path in video.frames:
            with Image.open(path) as im:
                times.append(im.convert("RGB").getpixel((10, 10))[0] / 10.0)
        return tl, plan, video, times

    def test_probe_sees_the_lead_in(self):
        tl = qv.build_timeline(qv.probe_display_pts(self.clips["zero"]), T0, 22, cfg())
        self.assertAlmostEqual(tl.lead_in_s, 3.0, delta=0.11)

    def test_extracted_frames_come_from_the_window_not_the_lead_in(self):
        for name in ("zero", "offset"):
            with self.subTest(clip=name):
                tl, plan, video, times = self.sampled_clip_times(self.clips[name])
                self.assertEqual(len(times), 8)
                # decoded display time (red channel) is >= the 3 s lead-in and
                # tracks the planned offsets despite a 5 s container start
                self.assertGreaterEqual(min(times), 3.0 - 0.5)
                for decoded, planned in zip(times, plan.offsets_s):
                    self.assertAlmostEqual(decoded, planned, delta=0.7)
                self.assertAlmostEqual(video.fps, plan.fps, places=9)

    def test_sixteen_frames_also_stay_in_the_window(self):
        _tl, plan, _video, times = self.sampled_clip_times(self.clips["zero"], n=16)
        self.assertEqual(len(times), 16)
        self.assertGreaterEqual(min(times), 3.0 - 0.5)
        self.assertAlmostEqual(plan.window_s, 22.0, delta=0.11)


class WorkerRoutingTest(unittest.TestCase):
    """process_event_qwen_video: routing per alert, request contents, PATCH."""

    VERDICT = json.dumps({"description": "A person lifted the cover.",
                          "interaction_evidence": "direct", "interaction_likelihood": 0.9})

    LEAD_IN_S = 2.0

    def run_event(self, event, reply=None, env=None):
        captured = {"bodies": [], "patch": None, "fetch": None}

        def fake_chat(body, structured):
            captured["bodies"].append((body, structured))
            return dw.ChatResult(dw.DescribeOutcome(reply or self.VERDICT), "stop", {"choices": []})

        def fake_pts(_clip):
            # 10 fps clip that starts LEAD_IN_S before the requested start.
            duration = captured["fetch"][1]
            return [k * 100_000_000 for k in range(int((duration + self.LEAD_IN_S) * 10))]

        def fake_extract(clip, offsets, crop, out_dir, config, **_kw):
            out_dir.mkdir(parents=True, exist_ok=True)
            paths = []
            for i in range(len(offsets)):
                p = out_dir / f"f{i}.jpg"
                p.write_bytes(b"jpeg")
                paths.append(p)
            captured["offsets"], captured["crop"] = offsets, crop
            return qv.ExtractedVideo(paths, (320, 288), offsets, qv.fps_from_offsets(offsets), 4 * 90)

        def fake_fetch(_event, _path, start=None, duration_s=None):
            captured["fetch"] = (start, duration_s)
            return dw.FETCH_OK

        def fake_patch(event_id, description, model, **kwargs):
            captured["patch"] = (event_id, description, model, kwargs)
            return True

        with tempfile.TemporaryDirectory() as frame_dir, mock.patch.multiple(
                dw, REQUEST_PROFILE=qv.PROFILE_QWEN35_VIDEO, PROMPTS_DIR=PROMPTS,
                VLM_API_MODEL="qwen3.5-4b", MODEL_NAME="qwen3.5-4b-test",
                fetch_clip=fake_fetch, wait_for_quiet_scene=lambda: None,
                _clip_duration_s=lambda _p: 22.0, _chat_completion=fake_chat,
                patch_description=fake_patch), \
                mock.patch.object(qv, "probe_frame_size", lambda _p: (1920, 1080)), \
                mock.patch.object(qv, "probe_display_pts", fake_pts), \
                mock.patch.object(qv, "extract_video_frames", fake_extract), \
                mock.patch.dict(os.environ, {"DESCRIBE_FRAME_DIR": frame_dir, **(env or {})}):
            outcome = dw.process_event_outcome(event)
            captured["leftover"] = list(Path(frame_dir).iterdir())
        captured["outcome"] = outcome
        return captured

    @staticmethod
    def event(alert, kind="present", window_s=22.0, with_box=True, with_zone=True):
        at = utc("2026-11-03T12:00:00Z")
        meta = {"alert": alert,
                "clip.t1": (at - timedelta(seconds=window_s - 5)).strftime("%Y-%m-%dT%H:%M:%SZ"),
                "clip.t2": (at + timedelta(seconds=5)).strftime("%Y-%m-%dT%H:%M:%SZ")}
        if alert == "":
            meta.pop("alert")
        if with_box:
            meta.update(stamp((1000, 600, 1200, 700)))
        if with_zone:
            meta.update(crop_zone())
        return {"event_id": f"{alert or 'gone'}-1", "kind": kind, "at": "2026-11-03T12:00:00Z", "metadata": meta}

    def test_interaction_observed_sends_the_qualified_request_and_a_verifier(self):
        got = self.run_event(self.event("interaction_observed"))
        self.assertTrue(got["outcome"].success)
        (body, structured), = got["bodies"]
        self.assertTrue(structured)
        content = body["messages"][0]["content"]
        self.assertEqual([c["type"] for c in content], ["video", "text"])
        self.assertEqual(len(content[0]["frames"]), 8)
        # fps comes from the real spacing of the chosen frames (10 fps grid).
        self.assertAlmostEqual(content[0]["fps"], 8 / 22, delta=0.01)
        # Offsets are placed after the clip's lead-in, never inside it.
        self.assertGreaterEqual(got["offsets"][0], self.LEAD_IN_S)
        self.assertAlmostEqual(got["offsets"][0], self.LEAD_IN_S + 0.5 * 22 / 8, delta=0.06)
        self.assertEqual(body["guided_decoding"], {"regex": SPEC_REGEX})
        self.assertEqual((body["temperature"], body["top_k"], body["max_tokens"]), (0.0, 1, 96))
        self.assertEqual(body["model"], "qwen3.5-4b")
        self.assertNotIn("EVENT CONTEXT", content[1]["text"])
        self.assertTrue(content[1]["text"].startswith(
            "The input is one short video clip from a fixed security camera: 8 frames sampled evenly "
            "over about 22 seconds, cropped"))
        self.assertIn("interaction", content[1]["text"].lower())
        # Frame paths are server-local and under the configured frame directory.
        self.assertTrue(all("/ev-" in p for p in content[0]["frames"]))
        self.assertEqual(got["leftover"], [], "per-event frame directory must be removed")
        self.assertEqual(got["crop"].source, qv.CROP_REGISTERED_ZONE)
        _eid, description, model, kwargs = got["patch"]
        self.assertEqual((description, model), ("A person lifted the cover.", "qwen3.5-4b-test"))
        verifier = kwargs["interaction_verifier"]
        self.assertEqual((verifier["evidence"], verifier["likelihood"]), ("direct", 0.9))
        self.assertEqual(len(verifier["prompt_sha256"]), 64)

    def test_person_at_bike_is_routed_through_the_qualified_interaction_request(self):
        got = self.run_event(self.event("person_at_bike", window_s=30.0))
        self.assertTrue(got["outcome"].success)
        (body, _), = got["bodies"]
        text = body["messages"][0]["content"][1]["text"]
        legacy = (PROMPTS / "person_at_bike.md").read_text()
        self.assertNotIn("security camera analyst", text)
        self.assertNotIn("Write one paragraph", text)
        self.assertIn("possible interaction", text)
        self.assertEqual(body["guided_decoding"], {"regex": SPEC_REGEX})
        self.assertEqual(body["messages"][0]["content"][0]["type"], "video")
        self.assertIn("security camera analyst", legacy)
        _eid, description, _model, kwargs = got["patch"]
        self.assertEqual(description, "A person lifted the cover.")
        # The notifier rejects a verifier on a non-interaction alert.
        self.assertEqual(kwargs, {})

    def test_gone_uses_the_gone_prompt_greedy_prose_without_a_guide(self):
        got = self.run_event(self.event("", kind="gone", window_s=75.0),
                             reply="The motorcycle left at about 4.0 seconds.")
        self.assertTrue(got["outcome"].success)
        (body, structured), = got["bodies"]
        self.assertFalse(structured)
        self.assertNotIn("guided_decoding", body)
        self.assertEqual((body["temperature"], body["top_k"], body["max_tokens"]), (0.0, 1, 160))
        text = body["messages"][0]["content"][1]["text"]
        self.assertIn("no longer detected at its usual place", text)
        self.assertEqual(got["patch"][1], "The motorcycle left at about 4.0 seconds.")
        # Default: uniform over the whole 75 s window.
        self.assertEqual(got["fetch"], ("2026-11-03T11:58:50.000Z", 75))

    def test_gone_decision_centred_window_is_opt_in(self):
        got = self.run_event(self.event("", kind="gone", window_s=75.0),
                             reply="Gone.", env={"DESCRIBE_QWEN_WINDOW_POLICY": "auto"})
        # absent edge (alert - 60 s) -/+ 10 s
        self.assertEqual(got["fetch"], ("2026-11-03T11:58:50.000Z", 20))

    def test_long_interaction_window_is_sampled_whole_by_default(self):
        got = self.run_event(self.event("interaction_observed", window_s=54.0))
        self.assertEqual(got["fetch"], ("2026-11-03T11:59:11.000Z", 54))
        self.assertEqual(len(got["offsets"]), 8)
        self.assertGreaterEqual(got["offsets"][0], self.LEAD_IN_S)
        self.assertLess(got["offsets"][-1], self.LEAD_IN_S + 54)

    def test_long_interaction_window_fetches_only_the_decision_window_when_enabled(self):
        got = self.run_event(self.event("interaction_observed", window_s=54.0),
                             env={"DESCRIBE_QWEN_WINDOW_POLICY": "auto"})
        self.assertEqual(got["fetch"], ("2026-11-03T11:59:50.000Z", 15))

    def test_missing_box_falls_back_and_still_describes(self):
        with self.assertLogs("describe_worker.qwen_video", level="WARNING"):
            got = self.run_event(self.event("interaction_observed", with_box=False, with_zone=False))
        self.assertTrue(got["outcome"].success)
        self.assertEqual((got["crop"].source, got["crop"].reason),
                         (qv.CROP_FULL_FRAME, "no_crop_zone_stamp,no_bike_box_stamp"))
        text = got["bodies"][0][0]["messages"][0]["content"][1]["text"]
        self.assertIn("showing the full camera view", text)

    def test_sixteen_frames_when_configured(self):
        with mock.patch.dict(os.environ, {"DESCRIBE_QWEN_FRAMES": "16"}):
            got = self.run_event(self.event("interaction_observed"))
        content = got["bodies"][0][0]["messages"][0]["content"]
        self.assertEqual(len(content[0]["frames"]), 16)
        self.assertAlmostEqual(content[0]["fps"], 16 / 22, delta=0.02)
        self.assertIn("16 frames sampled evenly", content[1]["text"])

    def test_tamper_posture_fails_closed_under_this_profile(self):
        got = self.run_event(self.event("tamper_posture"))
        self.assertFalse(got["outcome"].success)
        self.assertEqual(got["outcome"].failure_reason, "prompt_unavailable")
        self.assertEqual(got["bodies"], [])

    def test_invalid_assessment_is_not_persisted(self):
        got = self.run_event(self.event("interaction_observed"), reply="not json")
        self.assertEqual(got["outcome"].failure_reason, "assessment_invalid")
        self.assertIsNone(got["patch"])

    def test_legacy_profile_still_uses_the_image_request(self):
        with mock.patch.object(dw, "REQUEST_PROFILE", qv.PROFILE_LEGACY_IMAGES), \
                mock.patch.object(dw, "process_event_qwen_video",
                                  side_effect=AssertionError("must not run")):
            with mock.patch.object(dw, "PROMPTS_DIR", PROMPTS), \
                    mock.patch.object(dw, "fetch_clip", return_value=dw.FETCH_FAIL):
                outcome = dw.process_event_outcome(self.event("person_at_bike"))
        self.assertEqual(outcome.failure_reason, "clip_fetch_failed")


class RetryTest(unittest.TestCase):
    def test_length_is_retried_once_and_error_retries_without_the_guide(self):
        calls = []

        def seq(replies):
            it = iter(replies)

            def fake(body, structured):
                calls.append(("guided_decoding" in body, structured))
                return next(it)
            return fake

        length = dw.ChatResult(dw.DescribeOutcome(None, "vlm_output_length"), "length")
        ok = dw.ChatResult(dw.DescribeOutcome("{}"), "stop")
        err = dw.ChatResult(dw.DescribeOutcome(None, "vlm_invalid_output"), "error")
        body = {"guided_decoding": {"regex": "x"}}

        with mock.patch.object(dw, "_chat_completion", seq([length, ok])):
            self.assertEqual(dw.send_video_request(body, True).outcome.text, "{}")
        self.assertEqual(calls, [(True, True), (True, True)])

        calls.clear()
        with mock.patch.object(dw, "_chat_completion", seq([err, ok])):
            self.assertEqual(dw.send_video_request(body, True).outcome.text, "{}")
        self.assertEqual(calls, [(True, True), (False, False)])

        calls.clear()
        with mock.patch.object(dw, "_chat_completion", seq([length, length])):
            self.assertEqual(dw.send_video_request(body, True).outcome.failure_reason, "vlm_output_length")
        self.assertEqual(len(calls), 2)


class LegacyRequestTest(unittest.TestCase):
    def test_prose_is_greedy_or_explicitly_seeded(self):
        captured = []

        def fake(body, structured):
            captured.append(body)
            return dw.ChatResult(dw.DescribeOutcome("ok"), "stop")

        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(dw, "_chat_completion", fake):
            frame = Path(tmp) / "f.jpg"
            frame.write_bytes(b"x")
            with mock.patch.object(dw, "TEMPERATURE", 0.0):
                dw.run_describe("p", [frame])
            with mock.patch.object(dw, "TEMPERATURE", 0.15), mock.patch.object(dw, "SEED", 11):
                dw.run_describe("p", [frame])
        self.assertEqual((captured[0]["temperature"], captured[0]["top_k"]), (0.0, 1))
        self.assertNotIn("seed", captured[0])
        self.assertEqual((captured[1]["temperature"], captured[1]["seed"]), (0.15, 11))

    def test_default_worker_temperature_is_zero(self):
        self.assertEqual(dw.TEMPERATURE, 0.0)


if __name__ == "__main__":
    logging.disable(logging.NOTSET)
    unittest.main()


class LiveCropZoneTest(unittest.TestCase):
    """Old notifiers send no clip.crop_zone; the worker reads the live zone spec."""

    def write_spec(self, root: Path, zones: dict) -> Path:
        path = root / "zones.json"
        path.write_text(json.dumps({"schema": "swift-edge-vision.zone-spec/v1", "frame_size": [1920, 1080],
                                    "zones": {k: {"polygon": v} for k, v in zones.items()}}))
        return path

    def test_stamp_is_the_unpadded_bound_of_the_bike_and_buffer_zones(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = self.write_spec(Path(tmp), {
                "motorcycle_zone": [[700, 540], [790, 500], [850, 720], [745, 710]],
                "motorcycle_buffer_zone": [[660, 545], [855, 535], [900, 705], [685, 715]],
            })
            stamp = dw.live_crop_zone_stamp(path, ("motorcycle_zone", "motorcycle_buffer_zone"))
        self.assertEqual(json.loads(stamp)["box"], [660.0, 500.0, 900.0, 720.0])
        d = qv.decide_crop({qv.CROP_ZONE_KEY: stamp}, 1920, 1080, cfg())
        self.assertEqual((d.source, d.box), (qv.CROP_REGISTERED_ZONE,
                                             qv._pad_and_align((660, 500, 900, 720), 0.15, 1920, 1080)))

    def test_unusable_spec_gives_no_stamp(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self.assertIsNone(dw.live_crop_zone_stamp(root / "missing.json", ("motorcycle_zone",)))
            path = self.write_spec(root, {"motorcycle_zone": [[0, 0], [10, 0], [10, 10]]})
            self.assertIsNone(dw.live_crop_zone_stamp(path, ("motorcycle_zone", "motorcycle_buffer_zone")))
