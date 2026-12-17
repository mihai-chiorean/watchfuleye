#!/usr/bin/env python3
"""test_verdict_confidence.py — logprob verdict confidence and 8 -> 16 escalation.

Run (from this dir):  python3 test_verdict_confidence.py

Spec: the confidence qualification results and
analysis.txt (sections 1 and 3). Parity tests read the reference run's raw
logprobs (text only, no footage) when the files exist on this host.
"""
import ast
import json
import math
import os
import re
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import describe_worker as dw
import qwen_video as qv

HERE = Path(__file__).parent
PROMPTS = HERE / "prompts"
# Optional: the reference client and per-case results the thresholds were fit
# on. Not part of this repository; the tests that need them are skipped.
REF = Path(os.environ.get("DESCRIBE_CONFIDENCE_REFERENCE_DIR", "/nonexistent"))

NEG = -1e30


def cfg(**kw) -> qv.QwenVideoConfig:
    return qv.QwenVideoConfig(**kw)


def tok(token, logprob, top=None):
    return {"token": token, "logprob": logprob,
            "top_logprobs": [{"token": t, "logprob": lp} for t, lp in (top or [])]}


def envelope(verdict_top, split_key=False, tail=True):
    """OpenAI-style response whose verdict token carries verdict_top."""
    key = (['"interaction', "_evidence", '": "'] if split_key else ['", "interaction_evidence": "'])
    content = [tok('{"description": "', -0.1), tok("A person walked", -0.5), tok(".", -0.2)]
    content += [tok(k, -0.01) for k in key]
    if verdict_top is not None:
        content.append(tok("direct", -0.3, verdict_top))
        if tail:
            content += [tok('", "interaction_likelihood": ', -0.01), tok("0.9", -0.2), tok("}", -0.0)]
    return {"choices": [{"message": {"content": "x"}, "finish_reason": "stop",
                         "logprobs": {"content": content}}]}


class ParseVerdictProbsTest(unittest.TestCase):
    def test_prefix_tokens_are_summed_per_option_and_normalised(self):
        top = [("direct", math.log(0.5)), ("dire", math.log(0.1)),
               ("amb", math.log(0.2)), ("ambiguous", math.log(0.1)),
               ("none", NEG), ("the", math.log(0.05))]
        probs, reason = qv.parse_verdict_probs(envelope(top))
        self.assertIsNone(reason)
        self.assertAlmostEqual(probs.mass, 0.9)
        self.assertAlmostEqual(probs.p["direct"], 0.6 / 0.9)
        self.assertAlmostEqual(probs.p["ambiguous"], 0.3 / 0.9)
        self.assertEqual(probs.p["none"], 0.0)
        self.assertAlmostEqual(sum(probs.p.values()), 1.0)
        self.assertAlmostEqual(probs.p_direct, 2 / 3)

    def test_masked_entries_are_skipped_even_when_they_name_an_option(self):
        top = [("direct", math.log(0.25)), ("none", NEG), ("ambiguous", -1e30),
               ("none", math.log(0.75))]
        probs, _ = qv.parse_verdict_probs(envelope(top))
        self.assertAlmostEqual(probs.p_direct, 0.25)
        self.assertAlmostEqual(probs.p["none"], 0.75)
        only_masked = [("direct", NEG), ("none", NEG)]
        self.assertEqual(qv.parse_verdict_probs(envelope(only_masked)),
                         (None, "allowed_mass_too_low"))

    def test_token_that_starts_with_the_closing_quote_form_counts(self):
        probs, _ = qv.parse_verdict_probs(envelope([('none"', math.log(0.8)), ("d", math.log(0.2))]))
        self.assertAlmostEqual(probs.p["none"], 0.8)
        self.assertAlmostEqual(probs.p_direct, 0.2)

    def test_ambiguous_and_empty_tokens_are_ignored(self):
        # "" would be a prefix of everything; a token that is a prefix of two
        # options cannot be attributed and is skipped (none of these share a first
        # character, so use a made-up overlap through the closing-quote form).
        probs, _ = qv.parse_verdict_probs(envelope([("", math.log(0.9)), ("direct", math.log(0.1))]))
        self.assertAlmostEqual(probs.p_direct, 1.0)

    def test_key_split_across_tokens_is_still_found(self):
        top = [("direct", math.log(0.7)), ("none", math.log(0.3))]
        probs, reason = qv.parse_verdict_probs(envelope(top, split_key=True))
        self.assertIsNone(reason)
        self.assertAlmostEqual(probs.p_direct, 0.7)

    def test_the_verdict_token_is_the_one_after_the_key_not_the_first_with_top_logprobs(self):
        env = envelope([("none", math.log(1.0))])
        # an earlier token that also carries direct mass must not be used
        env["choices"][0]["logprobs"]["content"][1] = tok("A person walked", -0.5,
                                                          [("direct", math.log(0.99))])
        probs, _ = qv.parse_verdict_probs(env)
        self.assertAlmostEqual(probs.p_direct, 0.0)

    def test_min_mass_fails_closed(self):
        top = [("direct", math.log(0.2)), ("none", math.log(0.1))]
        self.assertEqual(qv.parse_verdict_probs(envelope(top), min_mass=0.5), (None, "allowed_mass_too_low"))
        self.assertIsNotNone(qv.parse_verdict_probs(envelope(top), min_mass=0.3)[0])

    def test_missing_pieces_fail_closed_with_a_reason(self):
        top = [("direct", math.log(1.0))]
        cases = {
            "logprobs_missing": [None, {}, {"choices": []}, {"choices": [{}]},
                                 {"choices": [{"logprobs": None}]},
                                 {"choices": [{"logprobs": {"content": []}}]},
                                 {"choices": ["x"]}, "nope"],
            "verdict_key_missing": [{"choices": [{"logprobs": {"content": [tok("hello", -1, top)]}}]}],
            "verdict_token_missing": [envelope(None)],
            "top_logprobs_missing": [envelope([])],
        }
        for reason, envs in cases.items():
            for env in envs:
                with self.subTest(reason=reason, env=str(env)[:60]):
                    self.assertEqual(qv.parse_verdict_probs(env), (None, reason))

    def test_non_finite_and_malformed_entries_are_skipped(self):
        top = [("direct", float("nan")), ("none", float("inf")), ("direct", True),
               ("direct", math.log(0.5)), ("ambiguous", math.log(0.5))]
        env = envelope(top)
        env["choices"][0]["logprobs"]["content"][-4]["top_logprobs"].append("junk")
        probs, _ = qv.parse_verdict_probs(env)
        self.assertAlmostEqual(probs.p_direct, 0.5)


def attempt(frames, p, generated="none", likelihood=0.0):
    return qv.VerdictAttempt(frames, p, generated, likelihood)


class EscalationTest(unittest.TestCase):
    def test_band_is_the_leads_low_inclusive_high_exclusive(self):
        c = cfg()
        self.assertEqual((c.esc_low, c.esc_high, c.escalation_frames), (0.002, 0.5, 16))
        for p, expected in ((0.0, False), (0.0015, False), (0.0019999, False), (0.002, True), (0.1, True),
                            (0.4999999, True), (0.5, False), (0.9, False), (1.0, False)):
            with self.subTest(p=p):
                self.assertEqual(qv.should_escalate(p, "interaction_observed", c), expected)

    def test_thresholds_are_configurable(self):
        c = cfg(esc_low=0.02, esc_high=0.6)
        self.assertFalse(qv.should_escalate(0.0199, "interaction_observed", c))
        self.assertTrue(qv.should_escalate(0.02, "interaction_observed", c))
        self.assertTrue(qv.should_escalate(0.5, "interaction_observed", c))
        self.assertFalse(qv.should_escalate(0.6, "interaction_observed", c))

    def test_disabled_person_at_bike_and_equal_frame_counts_never_escalate(self):
        self.assertFalse(qv.should_escalate(0.3, "interaction_observed", cfg(escalation=False)))
        self.assertFalse(qv.should_escalate(0.3, "person_at_bike", cfg()))
        self.assertFalse(qv.should_escalate(0.3, "interaction_observed", cfg(frames=16)))

    def test_env_configuration(self):
        env = {"DESCRIBE_QWEN_ESC_LOW": "0.02", "DESCRIBE_QWEN_ESC_HIGH": "0.4",
               "DESCRIBE_QWEN_ESCALATION_FRAMES": "12", "DESCRIBE_QWEN_ESCALATION": "0",
               "DESCRIBE_QWEN_DIRECT_THRESHOLD": "0.6", "DESCRIBE_QWEN_UNCERTAIN_LOW": "0.2",
               "DESCRIBE_QWEN_UNCERTAIN_HIGH": "0.8", "DESCRIBE_QWEN_TOP_LOGPROBS": "5",
               "DESCRIBE_QWEN_LOGPROBS": "0"}
        with mock.patch.dict(os.environ, env):
            c = qv.load_config()
        self.assertEqual((c.esc_low, c.esc_high, c.escalation_frames, c.escalation), (0.02, 0.4, 12, False))
        self.assertEqual((c.direct_threshold, c.uncertain_low, c.uncertain_high), (0.6, 0.2, 0.8))
        self.assertEqual((c.top_logprobs, c.logprobs), (5, False))
        with mock.patch.dict(os.environ, {}, clear=False):
            for k in env:
                os.environ.pop(k, None)
            d = qv.load_config()
        self.assertEqual((d.escalation, d.logprobs, d.top_logprobs), (True, True, 10))

    def test_two_passes_are_averaged(self):
        v = qv.final_verdict([attempt(8, 0.3), attempt(16, 0.9)], cfg())
        self.assertAlmostEqual(v.likelihood, 0.6)
        self.assertEqual((v.evidence, v.escalated, v.source), ("direct", True, "logprob"))

    def test_the_escalated_pass_is_never_used_alone(self):
        # 16f confidently wrong (p=0.908 on a negative): the average stays below 0.5
        v = qv.final_verdict([attempt(8, 0.0015), attempt(16, 0.908)], cfg())
        self.assertAlmostEqual(v.likelihood, (0.0015 + 0.908) / 2)
        self.assertEqual(v.evidence, "none")
        # and a confident 8f 'none' is not overridden by a 16f of 0.0
        self.assertEqual(qv.final_verdict([attempt(8, 0.4), attempt(16, 0.0)], cfg()).evidence, "none")
        self.assertEqual(qv.final_verdict([attempt(8, 0.49), attempt(16, 1.0)], cfg()).evidence, "direct")

    def test_direct_iff_average_at_least_the_threshold(self):
        self.assertEqual(qv.final_verdict([attempt(8, 0.4), attempt(16, 0.6)], cfg()).evidence, "direct")
        self.assertEqual(qv.final_verdict([attempt(8, 0.4), attempt(16, 0.5999)], cfg()).evidence, "none")
        self.assertEqual(qv.final_verdict([attempt(8, 0.5)], cfg()).evidence, "direct")

    def test_uncertain_band_edges_are_exclusive(self):
        for mean, expected in ((0.05, False), (0.1, False), (0.1000001, True), (0.5, True),
                               (0.8999999, True), (0.9, False), (0.99, False)):
            with self.subTest(mean=mean):
                v = qv.final_verdict([attempt(8, mean)], cfg())
                self.assertEqual(v.uncertain, expected)

    def test_non_direct_keeps_the_generated_ambiguous_label(self):
        v = qv.final_verdict([attempt(8, 0.3, generated="ambiguous", likelihood=0.5)], cfg())
        self.assertEqual(v.evidence, "ambiguous")
        self.assertEqual(qv.final_verdict([attempt(8, 0.3, generated="none")], cfg()).evidence, "none")

    def test_fail_closed_to_the_generated_verdict(self):
        failed = qv.VerdictAttempt(8, None, "direct", 0.9, "logprobs_missing")
        v = qv.final_verdict([failed], cfg())
        self.assertEqual((v.evidence, v.likelihood, v.source, v.uncertain), ("direct", 0.9, "generated", False))
        # a failed escalated pass keeps the first answer, still averaged over what exists
        v = qv.final_verdict([attempt(8, 0.3), qv.VerdictAttempt(16, None, "none", 0.0, "x")], cfg())
        # only attempts that contributed a p(direct) count as escalation
        self.assertEqual((v.source, v.escalated, v.frames), ("logprob", False, (8,)))
        self.assertAlmostEqual(v.likelihood, 0.3)

    def test_likelihood_is_clamped_to_unit_interval(self):
        v = qv.final_verdict([attempt(8, 1.0000001)], cfg())
        self.assertEqual(v.likelihood, 1.0)


class VerifierFieldsTest(unittest.TestCase):
    """The block the worker adds to the verifier PATCH."""

    def test_single_pass_block(self):
        v = qv.final_verdict([attempt(8, 0.97, "direct", 0.9)], cfg())
        self.assertEqual(v.verifier_fields(), {
            "p_direct": 0.97, "escalated": False, "attempt_frames": [8],
            "attempt_p_direct": [0.97], "verdict_confidence": "confident"})

    def test_escalated_block_carries_the_average_and_both_frame_counts(self):
        v = qv.final_verdict([attempt(8, 0.3), attempt(16, 0.9, "direct")], cfg())
        fields = v.verifier_fields()
        self.assertAlmostEqual(fields.pop("p_direct"), 0.6)
        self.assertEqual(fields, {"escalated": True, "attempt_frames": [8, 16],
                                  "attempt_p_direct": [0.3, 0.9], "verdict_confidence": "uncertain"})

    def test_attempt_p_direct_lines_up_with_attempt_frames_when_a_pass_failed_closed(self):
        v = qv.final_verdict([attempt(8, 0.3), attempt(16, None)], cfg())
        fields = v.verifier_fields()
        self.assertEqual((fields["attempt_frames"], fields["attempt_p_direct"], fields["escalated"]),
                         ([8], [0.3], False))

    def test_confidence_band_is_configurable_and_exclusive(self):
        for mean, expected in ((0.1, "confident"), (0.1001, "uncertain"), (0.8999, "uncertain"),
                               (0.9, "confident")):
            self.assertEqual(qv.final_verdict([attempt(8, mean)], cfg()).verdict_confidence, expected)
        wide = cfg(uncertain_low=0.02, uncertain_high=0.99)
        self.assertEqual(qv.final_verdict([attempt(8, 0.95)], wide).verdict_confidence, "uncertain")
        with mock.patch.dict(os.environ, {"DESCRIBE_QWEN_UNCERTAIN_LOW": "0.2",
                                          "DESCRIBE_QWEN_UNCERTAIN_HIGH": "0.8"}):
            c = qv.load_config()
        self.assertEqual(qv.final_verdict([attempt(8, 0.15)], c).verdict_confidence, "confident")

    def test_generated_fallback_sends_no_block_so_the_legacy_mapping_applies(self):
        failed = qv.VerdictAttempt(8, None, "direct", 0.9, "logprobs_missing")
        v = qv.final_verdict([failed], cfg())
        self.assertEqual(v.verifier_fields(), {})
        self.assertIsNone(v.p_direct)
        self.assertIsNone(v.verdict_confidence)

    def test_verdict_rule_is_unchanged(self):
        self.assertEqual(qv.final_verdict([attempt(8, 0.5)], cfg()).evidence, "direct")
        self.assertEqual(qv.final_verdict([attempt(8, 0.4999)], cfg()).evidence, "none")


class ReferenceParityTest(unittest.TestCase):
    """Mirror the reference client: regex and p(direct) on its recorded runs."""

    @unittest.skipUnless((REF / "scripts/client.py").exists(), "reference client not on this host")
    def test_regex_matches_the_reference_client(self):
        tree = ast.parse((REF / "scripts/client.py").read_text())
        values = {t.id: ast.literal_eval(n.value) for n in tree.body if isinstance(n, ast.Assign)
                  for t in n.targets if isinstance(t, ast.Name) and t.id == "INTERACTION_REGEX"}
        self.assertEqual(values["INTERACTION_REGEX"], qv.INTERACTION_REGEX)

    @unittest.skipUnless((REF / "data/per-case.json").exists(), "reference results not on this host")
    def test_p_direct_matches_the_reference_on_all_39_cases_for_8f_and_16f(self):
        per_case = json.loads((REF / "data/per-case.json").read_text())
        for run, rel in (("8f", "data/evalA/f8.json"), ("16f", "data/evalA/f16.json"),
                         ("8f-rerun", "data/C/f8r.json"), ("16f-rerun", "data/C/f16r.json")):
            responses = json.loads((REF / rel).read_text())["responses"]
            reference = per_case[run]
            self.assertEqual(len(responses), 39)
            for resp, ref in zip(responses, reference):
                with self.subTest(run=run, case=ref["id"]):
                    env = {"choices": [{"logprobs": {"content": [
                        {"token": e["t"], "logprob": e["lp"],
                         "top_logprobs": [{"token": x[0], "logprob": x[2]} for x in e["top"]]}
                        for e in resp["logprobs"]]}}]}
                    probs, reason = qv.parse_verdict_probs(env)
                    self.assertIsNone(reason)
                    self.assertAlmostEqual(probs.p_direct, ref["pd"], places=9)
                    for option in qv.VERDICT_OPTIONS:
                        self.assertAlmostEqual(probs.p[option], ref["pv"][option], places=9)
                    self.assertAlmostEqual(probs.mass, ref["mass"], places=9)

    @unittest.skipUnless((REF / "data/per-case.json").exists(), "reference results not on this host")
    def test_escalation_band_picks_the_reference_cases(self):
        """qualification notes, section 9: band [0.002, 0.5) on 8f escalates 9 of 39 (o04 at
        p8=0.0015 stays at 8 frames), and the averaged result is 38/39 with no
        false direct."""
        per_case = json.loads((REF / "data/per-case.json").read_text())
        c = cfg()
        escalated = sorted(r["id"] for r in per_case["8f"]
                           if qv.should_escalate(r["pd"], "interaction_observed", c))
        self.assertEqual(escalated, ["d12", "o01", "o06", "o07", "o08", "r01", "r02", "r11", "r13"])
        correct = false_direct = 0
        for r8, r16 in zip(per_case["8f"], per_case["16f"]):
            attempts = [attempt(8, r8["pd"], r8["got"])]
            if r8["id"] in escalated:
                attempts.append(attempt(16, r16["pd"], r16["got"]))
            v = qv.final_verdict(attempts, c)
            correct += (v.evidence == "direct") == (r8["exp"] == "direct")
            false_direct += v.evidence == "direct" and r8["exp"] == "none"
        self.assertEqual((correct, false_direct), (38, 0))   # qualification notes, section 9 result


class GuideFlagTest(unittest.TestCase):
    def test_default_guide_is_the_qualified_one_with_interaction_likelihood(self):
        self.assertEqual(qv.load_config().guide, "full")
        body = qv.build_video_request(model="m", frame_paths=["a", "b"], fps=1.0, text="t",
                                      kind=qv.KIND_INTERACTION, cfg=cfg())
        self.assertEqual(body["guided_decoding"]["regex"], qv.INTERACTION_REGEX)
        self.assertIn("interaction_likelihood", body["guided_decoding"]["regex"])

    def test_shortened_guide_is_opt_in_and_drops_only_the_likelihood(self):
        with mock.patch.dict(os.environ, {"DESCRIBE_QWEN_GUIDE": "no-likelihood"}):
            c = qv.load_config()
        body = qv.build_video_request(model="m", frame_paths=["a", "b"], fps=1.0, text="t",
                                      kind=qv.KIND_INTERACTION, cfg=c)
        rx = re.compile(body["guided_decoding"]["regex"])
        self.assertTrue(rx.fullmatch('{"description": "A person left.", "interaction_evidence": "none"}'))
        self.assertFalse(rx.fullmatch('{"description": "A person left.", "interaction_evidence": "none", '
                                      '"interaction_likelihood": 0.1}'))
        with mock.patch.dict(os.environ, {"DESCRIBE_QWEN_GUIDE": "bogus"}):
            self.assertEqual(qv.load_config().guide, "full")

    def test_parser_accepts_the_short_form_only_when_asked(self):
        raw = '{"description": "A person left.", "interaction_evidence": "none"}'
        self.assertIsNone(dw.parse_interaction_assessment(raw))
        self.assertEqual(dw.parse_interaction_assessment(raw, likelihood_required=False),
                         {"description": "A person left.", "interaction_evidence": "none",
                          "interaction_likelihood": None})


def verdict_json(evidence="none", likelihood=0.0, description="A person walked past."):
    return json.dumps({"description": description, "interaction_evidence": evidence,
                       "interaction_likelihood": likelihood})


class WorkerEscalationTest(unittest.TestCase):
    """process_event_qwen_video with scripted server replies."""

    @staticmethod
    def reply(p_direct, evidence="none", text=None, description="A person walked past."):
        rest = 1.0 - p_direct
        top = [("direct", math.log(p_direct)) if p_direct > 0 else ("direct", NEG),
               ("none", math.log(rest)) if rest > 0 else ("none", NEG), ("ambiguous", NEG)]
        env = envelope(top)
        env["choices"][0]["finish_reason"] = "stop"
        return dw.ChatResult(
            dw.DescribeOutcome(text or verdict_json(evidence, 0.1, description)), "stop", env)

    def run_event(self, replies, alert="interaction_observed", env=None):
        sent, patched = [], {}
        queue = list(replies)

        def fake_chat(body, structured):
            sent.append(body)
            return queue.pop(0)

        def fake_extract(clip, offsets, crop, out_dir, config, **_):
            out_dir.mkdir(parents=True, exist_ok=True)
            paths = []
            for i in range(len(offsets)):
                p = out_dir / f"f{i}.jpg"
                p.write_bytes(b"x")
                paths.append(p)
            return qv.ExtractedVideo(paths, (320, 288), offsets, qv.fps_from_offsets(offsets),
                                     len(offsets) // 2 * 90)

        def fake_patch(event_id, description, model, **kw):
            patched.update(event_id=event_id, description=description, kw=kw)
            return True

        def fake_fetch(_e, _p, start=None, duration_s=None):
            patched["fetch"] = (start, duration_s)
            return dw.FETCH_OK

        def fake_pts(_p):
            return [k * 100_000_000 for k in range(int((patched["fetch"][1] + 2.0) * 10))]

        event = {"event_id": "e1", "kind": "present", "at": "2026-11-03T12:00:00Z",
                 "metadata": {"alert": alert, "clip.t1": "2026-11-03T11:59:38Z",
                              "clip.t2": "2026-11-03T12:00:05Z"}}
        with tempfile.TemporaryDirectory() as frame_dir, mock.patch.multiple(
                dw, REQUEST_PROFILE=qv.PROFILE_QWEN35_VIDEO, PROMPTS_DIR=PROMPTS,
                VLM_API_MODEL="qwen3.5-4b", MODEL_NAME="m", fetch_clip=fake_fetch,
                wait_for_quiet_scene=lambda: None, _chat_completion=fake_chat,
                patch_description=fake_patch), \
                mock.patch.object(qv, "probe_frame_size", lambda _p: (1920, 1080)), \
                mock.patch.object(qv, "probe_display_pts", fake_pts), \
                mock.patch.object(qv, "extract_video_frames", fake_extract), \
                mock.patch.dict(os.environ, {"DESCRIBE_FRAME_DIR": frame_dir, **(env or {})}):
            outcome = dw.process_event_outcome(event)
            leftover = list(Path(frame_dir).iterdir())
        return outcome, sent, patched, leftover

    def frames(self, body):
        return body["messages"][0]["content"][0]["frames"]

    def test_confidence_block_can_be_left_out_for_an_older_notifier(self):
        with mock.patch.object(dw, "VERIFIER_CONFIDENCE", False):
            _o, _s, patched, _l = self.run_event([self.reply(0.9, "direct")])
        verifier = patched["kw"]["interaction_verifier"]
        self.assertEqual(set(verifier), {"schema", "evidence", "likelihood", "prompt_sha256"})
        self.assertAlmostEqual(verifier["likelihood"], 0.9)

    def test_first_request_asks_for_logprobs(self):
        _o, sent, _p, _l = self.run_event([self.reply(0.9, "direct")])
        self.assertEqual((sent[0]["logprobs"], sent[0]["top_logprobs"]), (True, 10))
        self.assertEqual(sent[0]["guided_decoding"], {"regex": qv.INTERACTION_REGEX})

    def test_confident_direct_is_not_escalated_and_stores_p_direct(self):
        outcome, sent, patched, leftover = self.run_event([self.reply(0.9, "direct")])
        self.assertTrue(outcome.success)
        self.assertEqual(len(sent), 1)
        verifier = patched["kw"]["interaction_verifier"]
        self.assertEqual(verifier["evidence"], "direct")
        # p(direct) replaces the generated 0.1 likelihood
        self.assertAlmostEqual(verifier["likelihood"], 0.9)
        self.assertEqual(
            {k: verifier[k] for k in ("p_direct", "escalated", "attempt_frames", "verdict_confidence")},
            {"p_direct": verifier["likelihood"], "escalated": False, "attempt_frames": [8],
             "verdict_confidence": "confident"})
        self.assertEqual(leftover, [])

    def test_confident_none_below_the_band_is_not_escalated(self):
        _o, sent, patched, _l = self.run_event([self.reply(0.0005)])
        self.assertEqual(len(sent), 1)
        self.assertEqual(patched["kw"]["interaction_verifier"]["evidence"], "none")

    def test_uncertain_first_pass_reruns_at_16_frames_over_the_same_window_and_averages(self):
        outcome, sent, patched, _l = self.run_event(
            [self.reply(0.3, description="first"), self.reply(0.9, "direct", description="second")])
        self.assertTrue(outcome.success)
        self.assertEqual([len(self.frames(b)) for b in sent], [8, 16])
        # same window: identical fetch (one clip), 16 frames span the same usable window
        self.assertIn("8 frames sampled", sent[0]["messages"][0]["content"][1]["text"])
        self.assertIn("16 frames sampled", sent[1]["messages"][0]["content"][1]["text"])
        fps = [b["messages"][0]["content"][0]["fps"] for b in sent]
        self.assertAlmostEqual(fps[1] / fps[0], 2.0, delta=0.15)
        self.assertEqual(sent[1]["guided_decoding"], sent[0]["guided_decoding"])
        verifier = patched["kw"]["interaction_verifier"]
        self.assertAlmostEqual(verifier["likelihood"], 0.6)
        self.assertEqual(verifier["evidence"], "direct")
        self.assertAlmostEqual(verifier["p_direct"], 0.6)
        self.assertEqual((verifier["escalated"], verifier["attempt_frames"], verifier["verdict_confidence"]),
                         (True, [8, 16], "uncertain"))
        # qualification notes, section 9: the persisted description is the escalated pass's
        self.assertEqual(patched["description"], "second")

    def test_confidently_wrong_16f_cannot_decide_alone(self):
        _o, sent, patched, _l = self.run_event([self.reply(0.003), self.reply(0.908, "direct")])
        self.assertEqual(len(sent), 2)
        verifier = patched["kw"]["interaction_verifier"]
        self.assertAlmostEqual(verifier["likelihood"], (0.003 + 0.908) / 2)
        self.assertEqual(verifier["evidence"], "none")

    def test_escalation_can_be_disabled_and_thresholds_changed_by_env(self):
        _o, sent, _p, _l = self.run_event([self.reply(0.3)], env={"DESCRIBE_QWEN_ESCALATION": "0"})
        self.assertEqual(len(sent), 1)
        _o, sent, _p, _l = self.run_event([self.reply(0.3)], env={"DESCRIBE_QWEN_ESC_HIGH": "0.2"})
        self.assertEqual(len(sent), 1)

    def test_person_at_bike_never_escalates_but_still_logs_a_verdict(self):
        with self.assertLogs("describe_worker", level="INFO") as logs:
            outcome, sent, patched, _l = self.run_event([self.reply(0.3)], alert="person_at_bike")
        self.assertTrue(outcome.success)
        self.assertEqual(len(sent), 1)
        self.assertEqual(patched["kw"], {})
        self.assertIn("person_at_bike verdict", "\n".join(logs.output))

    def test_failed_escalation_keeps_the_first_verdict(self):
        failed = dw.ChatResult(dw.DescribeOutcome(None, "vlm_request_failed"))
        with self.assertLogs("describe_worker", level="WARNING"):
            outcome, sent, patched, _l = self.run_event([self.reply(0.3), failed])
        self.assertTrue(outcome.success)
        verifier = patched["kw"]["interaction_verifier"]
        self.assertAlmostEqual(verifier["likelihood"], 0.3)
        self.assertEqual(verifier["evidence"], "none")

    def test_missing_logprobs_fall_back_to_the_generated_verdict_and_log_why(self):
        bare = dw.ChatResult(dw.DescribeOutcome(verdict_json("direct", 0.9)), "stop", {"choices": [{}]})
        with self.assertLogs("describe_worker", level="INFO") as logs:
            outcome, sent, patched, _l = self.run_event([bare])
        self.assertTrue(outcome.success)
        self.assertEqual(len(sent), 1, "no p(direct), so no escalation")
        verifier = patched["kw"]["interaction_verifier"]
        self.assertEqual((verifier["evidence"], verifier["likelihood"]), ("direct", 0.9))
        for key in ("p_direct", "escalated", "attempt_frames", "verdict_confidence"):
            self.assertNotIn(key, verifier, "fallback must use the notifier's legacy status mapping")
        self.assertIn("logprobs_missing", "\n".join(logs.output))
        self.assertIn("source=generated", "\n".join(logs.output))

    def test_attempts_are_logged_with_frames_p_average_and_escalation(self):
        with self.assertLogs("describe_worker", level="INFO") as logs:
            self.run_event([self.reply(0.3), self.reply(0.9, "direct")])
        line = next(m for m in logs.output if "verdict attempts" in m)
        self.assertIn("[(8, 0.3), (16, 0.9)]", line)
        self.assertIn("mean=0.6", line)
        self.assertIn("escalated=yes", line)
        self.assertIn("uncertain=yes", line)

    def test_short_guide_takes_the_likelihood_from_logprobs_only(self):
        short = dw.ChatResult(
            dw.DescribeOutcome('{"description": "Cover lifted.", "interaction_evidence": "direct"}'),
            "stop", self.reply(0.95, "direct").envelope)
        _o, sent, patched, _l = self.run_event([short], env={"DESCRIBE_QWEN_GUIDE": "no-likelihood"})
        self.assertNotIn("interaction_likelihood", sent[0]["guided_decoding"]["regex"])
        verifier = patched["kw"]["interaction_verifier"]
        self.assertEqual((verifier["evidence"], round(verifier["likelihood"], 6)), ("direct", 0.95))
        # without logprobs the short guide has nothing to report: fail closed
        no_lp = dw.ChatResult(dw.DescribeOutcome(short.outcome.text), "stop", {"choices": [{}]})
        outcome, *_ = self.run_event([no_lp], env={"DESCRIBE_QWEN_GUIDE": "no-likelihood"})
        self.assertEqual(outcome.failure_reason, "assessment_invalid")


if __name__ == "__main__":
    unittest.main()
