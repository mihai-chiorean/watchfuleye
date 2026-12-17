#!/usr/bin/env python3
"""test_describe_worker.py — tests for the describe-sidecar queue-drain logic.

Run (from this dir):  python3 test_describe_worker.py
     or:              python3 -m unittest test_describe_worker

Dependency-light (stdlib unittest only), mirroring the repo's no-framework JS
convention. Covers the durable outcome contract plus its bounded emergency
fallback:

  1. `poll_floor` returns a rolling 24h lookback (no fragile per-batch cursor,
     and stale work ages out as its recording rotates).
  2. Failed work is reported to the notifier through the bounded attempt API;
     if that state write is unavailable, the process-local circuit breaker
     retries at most MAX_EVENT_ATTEMPTS times and remains memory-bounded.

The local fallback's eligibility + failure-counting is reproduced here as a
pure helper (`drive_local_fallback_cycle`) so it is tested without a running
VLM server or notifier.
"""
import io
import json
import shutil
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path

import describe_worker
import qwen_video
from describe_worker import MAX_EVENT_ATTEMPTS, _evict_oldest, poll_floor

# These tests pin the legacy multi-image request path (llama.cpp and the 0.8B
# engine, EVENT CONTEXT, prose prompts). The qualified Qwen3.5-4B video request
# is covered by test_qwen_video.py, which selects its profile explicitly.
describe_worker.REQUEST_PROFILE = qwen_video.PROFILE_LEGACY_IMAGES


def ev(event_id: str) -> dict:
    return {"event_id": event_id, "at": "2026-07-22T15:00:00Z", "kind": "gone",
            "metadata": {}}


def drive_local_fallback_cycle(events, failures, outcomes):
    """Reproduce one main-loop cycle when durable attempt writes are unavailable.

    Filter by the local circuit-breaker budget, process each eligible event with
    a caller-supplied outcome (True=described, False=failed), and update the
    fallback counter. Returns the event IDs attempted in this cycle.
    """
    fresh = [e for e in events
             if failures.get(e.get("event_id", ""), 0) < MAX_EVENT_ATTEMPTS]
    attempted = []
    for e in fresh:
        eid = e.get("event_id", "")
        attempted.append(eid)
        ok = outcomes.get(eid, False)
        if not eid:
            continue
        if ok:
            failures.pop(eid, None)
        else:
            failures[eid] = failures.get(eid, 0) + 1
    return attempted



def fake_storyboard_hooks(dw, calls=None, cropped=True):
    """Replace the media steps after fetch_clip with in-memory doubles.

    Returns the originals to restore. `calls`, when given, records
    "extract" when the storyboard is built.
    """
    originals = {name: getattr(dw, name) for name in
                 ("probe_clip", "load_crop_plan", "extract_storyboard")}
    dw.probe_clip = lambda _clip: dw.ClipInfo(1920, 1080, 0.0, 30.0)
    plan = (dw.CropPlan((744, 466, 312, 288), (820.0, 500.0, 971.0, 721.0), "zone")
            if cropped else dw.CropPlan(None, None, "zone spec missing"))
    dw.load_crop_plan = lambda _w, _h: plan

    def extract(_clip, _info, _plan, out_dir, *_args, **_kwargs):
        if calls is not None:
            calls.append("extract")
        return dw.Storyboard(Path(out_dir) / "storyboard.jpg", 1440, 864, 6, 3, 2,
                             (0.0, 5.0, 10.0, 15.0, 20.0, 25.0),
                             (0.0, 5.0, 10.0, 15.0, 20.0, 25.0), cropped, "tr")
    dw.extract_storyboard = extract
    return originals

class PollFloorTest(unittest.TestCase):
    def test_is_24h_lookback_rfc3339(self):
        floor = poll_floor()
        parsed = datetime.fromisoformat(floor.replace("Z", "+00:00"))
        delta = datetime.now(timezone.utc) - parsed
        # ~24h, allow a couple minutes of slack for execution time.
        self.assertGreater(delta, timedelta(hours=23, minutes=58))
        self.assertLess(delta, timedelta(hours=24, minutes=2))

    def test_advances_with_each_poll(self):
        first_now = datetime(2026, 7, 30, 12, 0, tzinfo=timezone.utc)
        second_now = first_now + timedelta(days=9)
        first = datetime.fromisoformat(poll_floor(first_now).replace("Z", "+00:00"))
        second = datetime.fromisoformat(poll_floor(second_now).replace("Z", "+00:00"))
        self.assertEqual(second - first, timedelta(days=9))

    def test_no_module_level_side_effects_on_import(self):
        # Importing the worker must not start the loop or the server wait —
        # everything runs under __main__. A trivial attribute check proves the
        # module imported cleanly (used by the other tests too).
        self.assertTrue(callable(describe_worker.process_event))


class VLMServerCompatibilityTest(unittest.TestCase):
    class FakeResp(io.BytesIO):
        def __enter__(self):
            return self

        def __exit__(self, *_args):
            return False

    def test_health_accepts_llama_cpp_and_tensorrt_edge_llm(self):
        dw = describe_worker
        original = dw.urllib.request.urlopen
        try:
            for status in ("ok", "healthy"):
                with self.subTest(status=status):
                    dw.urllib.request.urlopen = lambda *_args, **_kwargs: self.FakeResp(
                        json.dumps({"status": status}).encode()
                    )
                    self.assertTrue(dw.server_healthy("http://vlm.test"))
        finally:
            dw.urllib.request.urlopen = original

    def test_health_rejects_unrecognized_success_payload(self):
        dw = describe_worker
        original = dw.urllib.request.urlopen
        dw.urllib.request.urlopen = lambda *_args, **_kwargs: self.FakeResp(
            b'{"status":"starting"}'
        )
        try:
            self.assertFalse(dw.server_healthy("http://vlm.test"))
        finally:
            dw.urllib.request.urlopen = original

    def test_chat_request_uses_configured_api_model(self):
        import tempfile

        dw = describe_worker
        captured = {}
        response = json.dumps({
            "choices": [{"message": {"content": "visible action"}}],
        }).encode()

        def fake_urlopen(request, timeout):
            captured.update(json.loads(request.data.decode()))
            return self.FakeResp(response)

        original_urlopen = dw.urllib.request.urlopen
        original_model = dw.VLM_API_MODEL
        original_url = dw.VLM_SERVER_URL
        dw.urllib.request.urlopen = fake_urlopen
        dw.VLM_API_MODEL = "llm"
        dw.VLM_SERVER_URL = "http://trt-edge.test:8000"
        try:
            with tempfile.TemporaryDirectory() as tmpdir:
                frame = Path(tmpdir) / "frame.jpg"
                frame.write_bytes(b"jpeg fixture")
                result = dw.run_describe("neutral prompt", [frame])
        finally:
            dw.urllib.request.urlopen = original_urlopen
            dw.VLM_API_MODEL = original_model
            dw.VLM_SERVER_URL = original_url

        self.assertEqual(result, "visible action")
        self.assertEqual(captured["model"], "llm")
        self.assertEqual(captured["temperature"], dw.TEMPERATURE)
        self.assertEqual(captured["max_tokens"], dw.MAX_TOKENS)
        self.assertNotIn("top_p", captured)
        # Prose is greedy, never an unseeded temperature.
        self.assertEqual(captured["top_k"], 1)
        self.assertEqual(captured["temperature"], 0.0)
        self.assertNotIn("seed", captured)

    def test_failed_attempt_patch_uses_bounded_durable_contract(self):
        dw = describe_worker
        captured = {}

        def fake_urlopen(request, timeout):
            captured["method"] = request.method
            captured["url"] = request.full_url
            captured["body"] = json.loads(request.data.decode())
            response = self.FakeResp(b"{}")
            response.status = 200
            return response

        original = dw.urllib.request.urlopen
        dw.urllib.request.urlopen = fake_urlopen
        try:
            self.assertTrue(dw.patch_description_attempt(
                "//camera/person/#event", "vlm_output_length", "qwen-test"
            ))
        finally:
            dw.urllib.request.urlopen = original

        self.assertEqual(captured["method"], "PATCH")
        self.assertIn("%2F%2Fcamera%2Fperson%2F%23event", captured["url"])
        self.assertEqual(captured["body"], {
            "model": "qwen-test",
            "failure_reason": "vlm_output_length",
            "max_attempts": dw.MAX_EVENT_ATTEMPTS,
        })

    def test_description_patch_collapses_adjacent_exact_paragraphs(self):
        dw = describe_worker
        captured = {}

        def fake_urlopen(request, timeout):
            captured.update(json.loads(request.data.decode()))
            response = self.FakeResp(b"{}")
            response.status = 200
            return response

        original = dw.urllib.request.urlopen
        dw.urllib.request.urlopen = fake_urlopen
        try:
            self.assertTrue(dw.patch_description(
                "duplicate-description",
                " A person uncovered the motorcycle. \n\n\n"
                "A  person uncovered\n the motorcycle. ",
                "qwen-test",
            ))
        finally:
            dw.urllib.request.urlopen = original

        self.assertEqual(
            captured["description"],
            "A person uncovered the motorcycle.",
        )

    def test_description_patch_preserves_distinct_and_nonadjacent_paragraphs(self):
        dw = describe_worker
        captured = {}

        def fake_urlopen(request, timeout):
            captured.update(json.loads(request.data.decode()))
            response = self.FakeResp(b"{}")
            response.status = 200
            return response

        original = dw.urllib.request.urlopen
        dw.urllib.request.urlopen = fake_urlopen
        try:
            self.assertTrue(dw.patch_description(
                "distinct-description",
                "A person approached the motorcycle.\n\n"
                "The person walked toward the motorcycle.\n\n"
                "A person approached the motorcycle.",
                "qwen-test",
            ))
        finally:
            dw.urllib.request.urlopen = original

        self.assertEqual(
            captured["description"],
            "A person approached the motorcycle.\n\n"
            "The person walked toward the motorcycle.\n\n"
            "A person approached the motorcycle.",
        )


class LocalFallbackRetryBudgetTest(unittest.TestCase):
    def test_permanent_failure_drains_after_budget(self):
        pending = [ev("rotated-clip")]          # 404s forever
        failures: dict[str, int] = {}
        outcomes = {"rotated-clip": False}       # always fails

        # It is attempted exactly MAX_EVENT_ATTEMPTS times, then never again.
        for i in range(MAX_EVENT_ATTEMPTS):
            attempted = drive_local_fallback_cycle(pending, failures, outcomes)
            self.assertEqual(attempted, ["rotated-clip"], f"cycle {i}")
        # Budget now exhausted → dropped.
        self.assertEqual(drive_local_fallback_cycle(pending, failures, outcomes), [])
        self.assertEqual(failures["rotated-clip"], MAX_EVENT_ATTEMPTS)

    def test_transient_failure_then_success_clears_counter(self):
        pending = [ev("blip")]
        failures: dict[str, int] = {}
        # Fails once (transient), then succeeds while still within budget.
        self.assertEqual(drive_local_fallback_cycle(pending, failures, {"blip": False}), ["blip"])
        self.assertEqual(failures["blip"], 1)
        self.assertLess(failures["blip"], MAX_EVENT_ATTEMPTS)
        # Still eligible → attempted again; this time it succeeds and the counter
        # is dropped (no residue for a transient-then-good event).
        self.assertEqual(drive_local_fallback_cycle(pending, failures, {"blip": True}), ["blip"])
        self.assertNotIn("blip", failures, "success must clear the failure count")

    def test_success_never_added_to_failures(self):
        pending = [ev("good")]
        failures: dict[str, int] = {}
        drive_local_fallback_cycle(pending, failures, {"good": True})
        self.assertNotIn("good", failures, "successful ids must not accumulate")


class EvictOldestTest(unittest.TestCase):
    def test_evicts_oldest_first_down_to_cap(self):
        failures = {f"e{i}": 1 for i in range(10)}  # insertion order e0..e9
        _evict_oldest(failures, cap=4)
        self.assertEqual(len(failures), 4)
        # Oldest (e0..e5) evicted; newest kept.
        self.assertEqual(list(failures), ["e6", "e7", "e8", "e9"])

    def test_noop_when_under_cap(self):
        failures = {"a": 3, "b": 1}
        _evict_oldest(failures, cap=512)
        self.assertEqual(failures, {"a": 3, "b": 1})

    def test_overflow_across_cycles_stays_bounded(self):
        # More than `cap` distinct permanent failures: the map stays capped, and
        # only the OLDEST spill over (become retry-eligible again) — the newest
        # cap entries keep suppressing their events. This documents the bounded
        # trade-off: no unbounded growth, no return to the tight per-poll spin.
        failures: dict[str, int] = {}
        cap = 4
        # Simulate 8 distinct events failing over successive cycles.
        for i in range(8):
            failures[f"e{i}"] = MAX_EVENT_ATTEMPTS  # exhausted
            _evict_oldest(failures, cap)
            self.assertLessEqual(len(failures), cap, f"after e{i}")
        # The most recent `cap` ids survive and remain suppressed.
        self.assertEqual(list(failures), ["e4", "e5", "e6", "e7"])

    def test_describable_event_alongside_exhausted_one(self):
        pending = [ev("dead"), ev("live")]
        failures = {"dead": MAX_EVENT_ATTEMPTS}   # already given up
        attempted = drive_local_fallback_cycle(pending, failures, {"live": True, "dead": False})
        self.assertEqual(attempted, ["live"], "exhausted event skipped, live one runs")


class GapDetectionTest(unittest.TestCase):
    def setUp(self):
        self._deterministic_context_enabled = (
            describe_worker.DETERMINISTIC_CONTEXT_ENABLED
        )
        describe_worker.DETERMINISTIC_CONTEXT_ENABLED = True

    def tearDown(self):
        describe_worker.DETERMINISTIC_CONTEXT_ENABLED = (
            self._deterministic_context_enabled
        )

    def test_gap_constant_defined(self):
        self.assertIn(describe_worker.FETCH_GAP, ("gap",))

    def test_gap_threshold_is_70_percent(self):
        # Verify the gap threshold logic: actual < 70% of requested → gap
        requested = 45
        threshold = requested * 0.70
        self.assertLess(30.0, threshold + 0.1)  # 30s < 31.5s → gap
        self.assertGreater(32.0, threshold - 0.1)  # 32s > 31.5s → not gap

    def test_clip_gap_metadata_honored(self):
        """An event with clip.gap=true in metadata must skip the fetch and drain."""
        # We test the logic by checking that process_event with clip.gap=true
        # calls patch_description with the no-footage marker.
        patched = []

        def fake_patch(event_id, description, model):
            patched.append((event_id, description, model))
            return True

        event = {
            "event_id": "gap-event-001",
            "kind": "present",
            "at": "2026-07-22T17:52:00Z",
            "metadata": {
                "alert": "person_at_bike",
                "clip.t1": "2026-07-22T17:51:55Z",
                "clip.gap": True,
            }
        }

        # Monkey-patch patch_description
        orig = describe_worker.patch_description
        describe_worker.patch_description = fake_patch
        try:
            result = describe_worker.process_event(event)
        finally:
            describe_worker.patch_description = orig

        self.assertTrue(result, "clip.gap event should return True (drain)")
        self.assertEqual(len(patched), 1)
        self.assertIn("no footage", patched[0][1].lower())
        self.assertEqual(patched[0][2], "no_footage")

    def test_short_clip_is_gap(self):
        """A clip that is only 30% of the requested duration triggers gap path."""
        # Test the threshold calculation directly
        import describe_worker as dw
        requested_s = dw.CLIP_DURATION_S  # 45 by default
        gap_threshold = requested_s * 0.70
        # A 10-second clip is well below threshold
        self.assertLess(10.0, gap_threshold)
        # A 40-second clip is above threshold (not a gap)
        self.assertGreater(40.0, gap_threshold)

    def test_drain_no_retry_on_gap(self):
        """Gap events return True so the retry budget is not consumed."""
        # When process_event returns True, the main loop does NOT increment failures
        failures: dict[str, int] = {}
        ev_gap = {"event_id": "gap-001", "kind": "present",
                  "at": "2026-07-22T17:52:00Z",
                  "metadata": {"alert": "person_at_bike", "clip.gap": True,
                                "clip.t1": "2026-07-22T17:51:55Z"}}

        patched = []
        def fake_patch(event_id, description, model):
            patched.append(event_id)
            return True

        import describe_worker as dw
        orig = dw.patch_description
        dw.patch_description = fake_patch
        try:
            ok = dw.process_event(ev_gap)
        finally:
            dw.patch_description = orig

        self.assertTrue(ok)
        # Simulate what main() does: success → don't increment failures
        if ok:
            failures.pop("gap-001", None)
        self.assertNotIn("gap-001", failures, "gap events must not consume retry budget")

    def test_build_prompt_injects_context(self):
        """_build_prompt must include time and alert type in the injected header."""
        event = {
            "event_id": "test-001",
            "kind": "present",
            "at": "2026-07-22T17:52:00Z",
            "metadata": {"alert": "person_at_bike", "dwell_s": 23},
        }
        result = describe_worker._build_prompt("BASE PROMPT", event)
        self.assertIn("BASE PROMPT", result)
        self.assertIn("17:52:00", result)
        self.assertIn("person detected near the motorcycle", result)
        self.assertIn("23", result)  # dwell
        self.assertIn("ONLY what is actually visible", result)

    def test_build_prompt_uses_canonical_dwell_confirmed(self):
        event = {
            "event_id": "test-canonical-dwell",
            "kind": "present",
            "at": "2026-08-04T15:18:46-07:00",
            "metadata": {
                "alert": "person_at_bike",
                "dwell_confirmed": "15s",
                "dwell_s": 99,
            },
        }

        result = describe_worker._build_prompt("BASE PROMPT", event)

        self.assertIn("Dwell: ~15s near the motorcycle", result)
        self.assertNotIn("15ss", result)
        self.assertNotIn("99s", result)

    def test_build_prompt_converts_offset_timestamp_to_utc(self):
        event = {
            "event_id": "test-offset-time",
            "kind": "present",
            "at": "2026-08-04T15:18:46-07:00",
            "metadata": {"alert": "person_at_bike"},
        }

        result = describe_worker._build_prompt("BASE PROMPT", event)

        self.assertIn("Time: 2026-08-04 22:18:46 UTC", result)
        self.assertNotIn("15:18:46 UTC", result)

    def test_build_prompt_does_not_guess_timezone_for_naive_timestamp(self):
        event = {
            "event_id": "test-naive-time",
            "kind": "present",
            "at": "2026-08-04T15:18:46",
            "metadata": {"alert": "person_at_bike"},
        }

        result = describe_worker._build_prompt("BASE PROMPT", event)

        self.assertIn(
            "Time: 2026-08-04 15:18:46 (timezone unspecified)", result
        )
        self.assertNotIn("15:18:46 UTC", result)

    def test_tamper_context_does_not_lead_with_detector_cue(self):
        event = {
            "event_id": "tamper-001",
            "kind": "present",
            "at": "2026-07-22T17:52:00Z",
            "metadata": {"alert": "tamper_posture", "dwell_s": 47},
        }
        result = describe_worker._build_prompt("BASE PROMPT", event)
        self.assertIn("look for direct visual evidence", result)
        self.assertNotIn("crouching", result.lower())
        self.assertNotIn("kneeling", result.lower())
        self.assertNotIn("Dwell:", result)

    def test_interaction_context_omits_original_decision_basis(self):
        event = {
            "event_id": "interaction-001", "kind": "present",
            "at": "2026-08-01T17:52:00Z",
            "metadata": {
                "alert": "interaction_observed",
                "interaction.summary": "cover state changed from covered to uncovered",
            },
        }
        result = describe_worker._build_prompt("BASE PROMPT", event)
        self.assertIn("independently assess", result)
        self.assertNotIn("cover state changed", result)

    def test_build_prompt_renders_bounded_observation_chronology(self):
        chronology = {
            "schema": "swift-edge-vision.observation-chronology/v1",
            "transitions": [
                {"offset_s": -75, "validity": "known", "reason": "visible"},
                {"offset_s": -12, "validity": "unknown", "reason": "occluded"},
                {"offset_s": -4, "validity": "known", "reason": "visible"},
                {"offset_s": 0, "validity": "known", "reason": "clear_absent"},
            ],
        }
        event = {
            "kind": "gone", "at": "2026-09-04T18:00:00Z",
            "metadata": {"observation.chronology": json.dumps(chronology)},
        }

        result = describe_worker._build_prompt("BASE PROMPT", event)

        self.assertIn("75 seconds before", result)
        self.assertIn("position was occluded; presence unknown", result)
        self.assertIn("4 seconds before", result)
        self.assertIn("parking zone confirmed clear", result)
        self.assertIn("visible elsewhere in the frame", result)
        self.assertNotIn("trackId", result)

    def test_deterministic_context_defaults_to_one_switch_off(self):
        describe_worker.DETERMINISTIC_CONTEXT_ENABLED = False
        chronology = {
            "schema": "swift-edge-vision.observation-chronology/v1",
            "transitions": [
                {"offset_s": 0, "validity": "known", "reason": "clear_absent"},
            ],
        }
        result = describe_worker._build_prompt("BASE PROMPT", {
            "kind": "gone", "at": "2026-09-04T18:00:00Z",
            "metadata": {"observation.chronology": json.dumps(chronology)},
        })
        self.assertNotIn("Deterministic notifier timeline", result)
        self.assertNotIn("visible elsewhere in the frame", result)

    def test_build_prompt_omits_malformed_or_discontinuous_chronology(self):
        invalid_payloads = [
            "not-json",
            json.dumps({
                "schema": "swift-edge-vision.observation-chronology/v1",
                "transitions": [{
                    "offset_s": -1, "validity": "unknown",
                    "reason": "discontinuity",
                }],
            }),
            json.dumps({
                "schema": "swift-edge-vision.observation-chronology/v1",
                "transitions": [{
                    "offset_s": -1, "validity": "unknown", "reason": "occluded",
                    "trackId": "must-not-pass",
                }],
            }),
        ]
        for raw in invalid_payloads:
            with self.subTest(raw=raw):
                result = describe_worker._build_prompt("BASE PROMPT", {
                    "kind": "gone", "at": "2026-09-04T18:00:00Z",
                    "metadata": {"observation.chronology": raw},
                })
                self.assertNotIn("Deterministic notifier timeline", result)
                self.assertNotIn("must-not-pass", result)

    def test_with_anchor_context_states_fact_without_claiming_coarrival(self):
        event = {
            "kind": "present", "at": "2026-09-04T18:00:15Z",
            "metadata": {
                "alert": "person_at_bike", "arrival": "with-anchor",
                "anchor_present_at": "2026-09-04T18:00:00Z",
                "arrival_delta_s": "15.000",
            },
        }
        result = describe_worker._build_prompt("BASE PROMPT", event)
        self.assertIn("became present in the configured parking zone", result)
        self.assertIn("does not prove that the person arrived with it", result)
        self.assertNotIn("person and motorcycle arrived together", result)

    def test_approach_existing_context_is_pedestrian_negative_safe(self):
        event = {
            "kind": "present", "at": "2026-09-04T18:00:15Z",
            "metadata": {
                "alert": "person_at_bike", "arrival": "approach-existing",
            },
        }
        result = describe_worker._build_prompt("BASE PROMPT", event)
        self.assertIn("presence predated this person-proximity alert", result)
        self.assertIn("no person-motorcycle co-arrival is inferred", result)

    def test_interaction_context_uses_only_versioned_typed_evidence(self):
        evidence = {
            "schema": "swift-edge-vision.interaction-evidence/v1",
            "candidate": "person_bike_interaction",
            "candidate_observed": True,
            "decision": "interaction_observed",
            "proximity": {"observed": True},
            "temporal": {"minimum_satisfied": True, "near_seconds": 3.2},
            "local_bike_or_cover_change": {
                "observed": True, "class_before": "covered_motorcycle",
                "class_after": "uncovered_motorcycle",
            },
            "motion_or_departure": {"departed": True},
        }
        event = {
            "kind": "present", "at": "2026-09-04T18:00:15Z",
            "metadata": {
                "alert": "interaction_observed",
                "interaction.schema": "swift-edge-vision.interaction-evidence/v1",
                "interaction.evidence": json.dumps(evidence),
                "interaction.summary": "do not copy an unchecked summary",
            },
        }
        result = describe_worker._build_prompt("BASE PROMPT", event)
        self.assertIn("proximity for about 3 seconds", result)
        self.assertIn("covered motorcycle to uncovered motorcycle", result)
        self.assertIn("departing its configured area", result)
        self.assertNotIn("do not copy an unchecked summary", result)


class InteractionVerifierTest(unittest.TestCase):
    def test_structured_prompts_do_not_offer_a_joined_enum_placeholder(self):
        prompt_dir = Path(__file__).parent / "prompts"
        for name in ("interaction.md", "tamper.md"):
            with self.subTest(prompt=name):
                prompt = (prompt_dir / name).read_text(encoding="utf-8")
                self.assertNotIn("none|ambiguous|direct", prompt)
                self.assertIn("Never join or repeat the choices", prompt)

    def test_repairs_exact_tensorrt_description_boundary_escape(self):
        raw = (
            '{"description":"A person remained separated from the motorcycle.\\", '
            '"interaction_evidence":"none","interaction_likelihood":0.0}'
        )
        self.assertEqual(describe_worker.parse_interaction_assessment(raw), {
            "description": "A person remained separated from the motorcycle.",
            "interaction_evidence": "none",
            "interaction_likelihood": 0.0,
        })

    def test_boundary_repair_rejects_duplicate_interaction_fields(self):
        conflicting_evidence = (
            '{"description":"A person touched the motorcycle.",'
            '"interaction_evidence":"direct\\", '
            '"interaction_evidence":"none","interaction_likelihood":0.0}'
        )
        conflicting_likelihood = (
            '{"description":"A person touched the motorcycle.\\", '
            '"interaction_evidence":"direct","interaction_likelihood":0.9,'
            '"interaction_likelihood":0.0}'
        )
        self.assertIsNone(describe_worker.parse_interaction_assessment(
            conflicting_evidence
        ))
        self.assertIsNone(describe_worker.parse_interaction_assessment(
            conflicting_likelihood
        ))

    def test_parser_rejects_partial_extra_and_invalid_assessments(self):
        invalid = [
            "not json",
            '{"description":"x","interaction_evidence":"none"}',
            '{"description":"x","interaction_evidence":"maybe","interaction_likelihood":0.5}',
            '{"description":"x","interaction_evidence":"none","interaction_likelihood":true}',
            '{"description":"x","interaction_evidence":"none","interaction_likelihood":1.2}',
            '{"description":"x","interaction_evidence":"none","interaction_likelihood":0.1,"unexpected":true}',
        ]
        for raw in invalid:
            with self.subTest(raw=raw):
                self.assertIsNone(describe_worker.parse_interaction_assessment(raw))

    def test_parse_and_process_versioned_assessment(self):
        dw = describe_worker
        raw = json.dumps({
            "description": "A person lifted the motorcycle cover.",
            "interaction_evidence": "direct", "interaction_likelihood": 0.91,
        })
        parsed = dw.parse_interaction_assessment(raw)
        self.assertEqual(parsed["interaction_evidence"], "direct")

        captured = {}
        originals = {
            "load_prompt": dw.load_prompt, "fetch_clip": dw.fetch_clip,
            "run_describe": dw.run_describe,
            "patch_description": dw.patch_description,
            "wait_for_quiet_scene": dw.wait_for_quiet_scene,
        }
        dw.load_prompt = lambda _name: "stable neutral interaction prompt"
        dw.fetch_clip = lambda _event, _path: dw.FETCH_OK
        dw.wait_for_quiet_scene = lambda: None
        originals.update(fake_storyboard_hooks(dw))
        dw.run_describe = lambda _prompt, _frames, **kwargs: raw
        def fake_patch(event_id, description, model, **kwargs):
            captured.update(event_id=event_id, description=description, model=model, **kwargs)
            return True
        dw.patch_description = fake_patch
        try:
            ok = dw.process_event({
                "event_id": "interaction-001", "kind": "present",
                "metadata": {"alert": "interaction_observed"},
            })
        finally:
            for name, value in originals.items():
                setattr(dw, name, value)
        self.assertTrue(ok)
        verifier = captured["interaction_verifier"]
        self.assertEqual(verifier["schema"], dw.INTERACTION_VERIFIER_SCHEMA)
        self.assertEqual(verifier["evidence"], "direct")
        self.assertEqual(len(verifier["prompt_sha256"]), 64)


class TamperAssessmentTest(unittest.TestCase):
    def test_run_describe_requests_backend_json_schema(self):
        import io
        import tempfile
        dw = describe_worker
        captured = {}

        class FakeResp(io.BytesIO):
            def __enter__(self): return self
            def __exit__(self, *_args): return False

        response = json.dumps({
            "choices": [{"finish_reason": "stop", "message": {"content": json.dumps({
                "description": "No interaction was visible.",
                "tamper_evidence": "none",
                "tamper_likelihood": 0.05,
            })}}],
        }).encode()

        def fake_urlopen(req, timeout):
            captured.update(json.loads(req.data.decode()))
            return FakeResp(response)

        original = dw.urllib.request.urlopen
        dw.urllib.request.urlopen = fake_urlopen
        try:
            with tempfile.TemporaryDirectory() as tmpdir:
                frame = Path(tmpdir) / "frame.jpg"
                frame.write_bytes(b"jpeg fixture")
                result = dw.run_describe(
                    "neutral prompt", [frame],
                    response_format=dw.TAMPER_RESPONSE_FORMAT,
                )
        finally:
            dw.urllib.request.urlopen = original

        self.assertIsNotNone(result)
        self.assertEqual(captured["response_format"]["type"], "json_schema")
        self.assertEqual(captured["temperature"], 0.0)
        self.assertEqual(captured["top_p"], 1.0)
        self.assertEqual(captured["top_k"], 1)
        self.assertEqual(captured["max_tokens"], 128)
        schema = captured["response_format"]["json_schema"]["schema"]
        self.assertEqual(schema["required"], [
            "description", "tamper_evidence", "tamper_likelihood",
        ])

    def test_run_describe_rejects_length_finished_response(self):
        import io
        import tempfile
        dw = describe_worker

        class FakeResp(io.BytesIO):
            def __enter__(self): return self
            def __exit__(self, *_args): return False

        response = json.dumps({
            "choices": [{
                "finish_reason": "length",
                "message": {"content": '{"description":"partial'},
            }],
        }).encode()

        def fake_urlopen(_req, timeout):
            return FakeResp(response)

        original = dw.urllib.request.urlopen
        dw.urllib.request.urlopen = fake_urlopen
        try:
            with tempfile.TemporaryDirectory() as tmpdir:
                frame = Path(tmpdir) / "frame.jpg"
                frame.write_bytes(b"jpeg fixture")
                result = dw.run_describe(
                    "neutral prompt", [frame],
                    response_format=dw.TAMPER_RESPONSE_FORMAT,
                )
        finally:
            dw.urllib.request.urlopen = original

        self.assertIsNone(result)

        original = dw.urllib.request.urlopen
        dw.urllib.request.urlopen = fake_urlopen
        try:
            with tempfile.TemporaryDirectory() as tmpdir:
                frame = Path(tmpdir) / "frame.jpg"
                frame.write_bytes(b"jpeg fixture")
                outcome = dw.run_describe(
                    "neutral prompt", [frame],
                    response_format=dw.TAMPER_RESPONSE_FORMAT,
                    return_outcome=True,
                )
        finally:
            dw.urllib.request.urlopen = original
        self.assertIsNone(outcome.text)
        self.assertEqual(outcome.failure_reason, "vlm_output_length")

    def test_run_describe_rejects_all_non_stop_structured_finishes(self):
        import io
        import tempfile
        dw = describe_worker

        class FakeResp(io.BytesIO):
            def __enter__(self): return self
            def __exit__(self, *_args): return False

        original = dw.urllib.request.urlopen
        try:
            with tempfile.TemporaryDirectory() as tmpdir:
                frame = Path(tmpdir) / "frame.jpg"
                frame.write_bytes(b"jpeg fixture")
                cases = [
                    ("missing", False, None),
                    ("null", True, None),
                    ("content_filter", True, "content_filter"),
                    ("tool_calls", True, "tool_calls"),
                    ("unknown", True, "unexpected"),
                ]
                for name, include_reason, reason in cases:
                    with self.subTest(finish_reason=name):
                        choice = {"message": {"content": json.dumps({
                            "description": "No interaction was visible.",
                            "tamper_evidence": "none",
                            "tamper_likelihood": 0.0,
                        })}}
                        if include_reason:
                            choice["finish_reason"] = reason
                        response = json.dumps({"choices": [choice]}).encode()
                        dw.urllib.request.urlopen = lambda *_args, **_kwargs: FakeResp(
                            response
                        )
                        self.assertIsNone(dw.run_describe(
                            "neutral prompt", [frame],
                            response_format=dw.TAMPER_RESPONSE_FORMAT,
                        ))
        finally:
            dw.urllib.request.urlopen = original

    def test_run_describe_preserves_reasoning_content_fallback(self):
        import io
        import tempfile
        dw = describe_worker

        class FakeResp(io.BytesIO):
            def __enter__(self): return self
            def __exit__(self, *_args): return False

        response = json.dumps({
            "choices": [{"message": {
                "content": "",
                "reasoning_content": "The person walks past the motorcycle.",
            }}],
        }).encode()

        def fake_urlopen(_req, timeout):
            return FakeResp(response)

        original = dw.urllib.request.urlopen
        dw.urllib.request.urlopen = fake_urlopen
        try:
            with tempfile.TemporaryDirectory() as tmpdir:
                frame = Path(tmpdir) / "frame.jpg"
                frame.write_bytes(b"jpeg fixture")
                result = dw.run_describe("neutral prompt", [frame])
        finally:
            dw.urllib.request.urlopen = original

        self.assertEqual(result, "The person walks past the motorcycle.")

    def test_parses_strict_and_fenced_json(self):
        raw = ('{"description":"A person walked past the motorcycle.",'
               '"tamper_evidence":"none","tamper_likelihood":0.08}')
        parsed = describe_worker.parse_tamper_assessment(raw)
        self.assertEqual(parsed["tamper_evidence"], "none")
        self.assertEqual(parsed["tamper_likelihood"], 0.08)
        fenced = "```json\n" + raw + "\n```"
        self.assertEqual(describe_worker.parse_tamper_assessment(fenced), parsed)

    def test_parses_backend_preamble_without_relaxing_object_validation(self):
        raw = (
            'Assessment follows:\n'
            '{"description":"No contact was visible.",'
            '"tamper_evidence":"none","tamper_likelihood":0.1}\nDone.'
        )
        self.assertEqual(describe_worker.parse_tamper_assessment(raw), {
            "description": "No contact was visible.",
            "tamper_evidence": "none",
            "tamper_likelihood": 0.1,
        })

    def test_repairs_exact_live_tensorrt_description_boundary_escape(self):
        raw = (
            '{"description":"A parked vehicle had no visible state change.\\", '
            '"tamper_evidence": "none", "tamper_likelihood": 0.0}'
        )
        self.assertEqual(describe_worker.parse_tamper_assessment(raw), {
            "description": "A parked vehicle had no visible state change.",
            "tamper_evidence": "none",
            "tamper_likelihood": 0.0,
        })

    def test_boundary_repair_does_not_accept_broader_corruption(self):
        raw = (
            '{"description":"No state change.\\", "tamper_evidence": "none", '
            '"tamper_likelihood": nope}'
        )
        self.assertIsNone(describe_worker.parse_tamper_assessment(raw))

    def test_boundary_repair_rejects_multiple_repairs(self):
        raw = (
            '{"description":"No state change.\\", "tamper_evidence": '
            '"none\\", "interaction_evidence": "none", '
            '"tamper_likelihood": 0.0}'
        )
        self.assertIsNone(describe_worker.parse_tamper_assessment(raw))

    def test_boundary_repair_rejects_duplicate_tamper_fields(self):
        conflicting_evidence = (
            '{"description":"Contact was visible.","tamper_evidence":"direct\\", '
            '"tamper_evidence":"none","tamper_likelihood":0.0}'
        )
        conflicting_likelihood = (
            '{"description":"Contact was visible.\\", "tamper_evidence":"direct",'
            '"tamper_likelihood":0.9,"tamper_likelihood":0.0}'
        )
        self.assertIsNone(describe_worker.parse_tamper_assessment(
            conflicting_evidence
        ))
        self.assertIsNone(describe_worker.parse_tamper_assessment(
            conflicting_likelihood
        ))

    def test_rejects_conflicting_multiple_objects(self):
        first = (
            '{"description":"No contact.","tamper_evidence":"none",'
            '"tamper_likelihood":0.0}'
        )
        second = (
            '{"description":"Correction: direct contact.",'
            '"tamper_evidence":"direct","tamper_likelihood":0.9}'
        )
        self.assertIsNone(describe_worker.parse_tamper_assessment(
            first + "\nCorrection:\n" + second
        ))
        self.assertIsNone(describe_worker.parse_tamper_assessment(
            first + "\nMalformed note: {not-json}\nCorrection:\n" + second
        ))

    def test_rejects_duplicate_key_trailing_correction(self):
        first = (
            '{"description":"No contact.","tamper_evidence":"none",'
            '"tamper_likelihood":0.0}'
        )
        duplicate_correction = (
            '{"description":"Contact occurred.","tamper_evidence":"none",'
            '"tamper_evidence":"direct","tamper_likelihood":0.9}'
        )
        self.assertIsNone(describe_worker.parse_tamper_assessment(
            first + "\nCorrection:\n" + duplicate_correction
        ))

    def test_rejects_partial_or_invalid_assessments(self):
        invalid = [
            "not json",
            '{"description":"x","tamper_evidence":"none"}',
            '{"description":"x","tamper_evidence":"maybe","tamper_likelihood":0.5}',
            '{"description":"x","tamper_evidence":"none","tamper_likelihood":true}',
            '{"description":"x","tamper_evidence":"none","tamper_likelihood":1.2}',
        ]
        for raw in invalid:
            with self.subTest(raw=raw):
                self.assertIsNone(describe_worker.parse_tamper_assessment(raw))

    def test_process_tamper_patches_structured_assessment(self):
        dw = describe_worker
        captured = {}
        originals = {
            "load_prompt": dw.load_prompt,
            "fetch_clip": dw.fetch_clip,
            "run_describe": dw.run_describe,
            "patch_description": dw.patch_description,
            "wait_for_quiet_scene": dw.wait_for_quiet_scene,
        }
        dw.load_prompt = lambda _name: "neutral prompt"
        dw.fetch_clip = lambda _event, _path: dw.FETCH_OK
        dw.wait_for_quiet_scene = lambda: None
        originals.update(fake_storyboard_hooks(dw))
        dw.run_describe = lambda _prompt, _frames, **_kwargs: json.dumps({
            "description": "A person pushed a stroller past the motorcycle without touching it.",
            "tamper_evidence": "none",
            "tamper_likelihood": 0.05,
        })

        def fake_patch(event_id, description, model, **kwargs):
            captured.update(event_id=event_id, description=description,
                            model=model, **kwargs)
            return True

        dw.patch_description = fake_patch
        try:
            ok = dw.process_event({
                "event_id": "tamper-stroller",
                "kind": "present",
                "at": "2026-07-31T15:22:00Z",
                "metadata": {"alert": "tamper_posture"},
            })
        finally:
            for name, value in originals.items():
                setattr(dw, name, value)

        self.assertTrue(ok)
        self.assertEqual(captured["tamper_evidence"], "none")
        self.assertEqual(captured["tamper_likelihood"], 0.05)
        self.assertIn("stroller", captured["description"])

    def test_process_retries_invalid_then_persists_valid(self):
        dw = describe_worker
        outputs = iter([
            "plain prose instead of JSON",
            json.dumps({
                "description": "The person remained away from the motorcycle.",
                "tamper_evidence": "none",
                "tamper_likelihood": 0.1,
            }),
        ])
        patched = []
        originals = {
            "load_prompt": dw.load_prompt,
            "fetch_clip": dw.fetch_clip,
            "run_describe": dw.run_describe,
            "patch_description": dw.patch_description,
            "wait_for_quiet_scene": dw.wait_for_quiet_scene,
        }
        dw.load_prompt = lambda _name: "neutral prompt"
        dw.fetch_clip = lambda _event, _path: dw.FETCH_OK
        dw.wait_for_quiet_scene = lambda: None
        originals.update(fake_storyboard_hooks(dw))
        dw.run_describe = lambda *_args, **_kwargs: next(outputs)
        dw.patch_description = lambda *args, **kwargs: patched.append((args, kwargs)) or True
        event = {
            "event_id": "retry-structured",
            "kind": "present",
            "at": "2026-07-31T15:22:00Z",
            "metadata": {"alert": "tamper_posture"},
        }
        try:
            self.assertFalse(dw.process_event(event))
            self.assertTrue(dw.process_event(event))
        finally:
            for name, value in originals.items():
                setattr(dw, name, value)

        self.assertEqual(len(patched), 1)
        self.assertEqual(patched[0][1]["tamper_evidence"], "none")


class ActivityGateTest(unittest.TestCase):
    """scene_is_quiet gates ffmpeg extraction on active people. It is pure
    w.r.t. clock/sleep/reader via injected fns, so these run instantly."""

    def _fake_clock(self):
        """Monotonic clock that advances by the sleep amount, so the injected
        sleep and now() stay consistent without real time passing."""
        state = {"t": 0.0}
        def now():
            return state["t"]
        def sleep(dt):
            state["t"] += dt
        return now, sleep

    def test_quiet_immediately_when_no_tracks(self):
        now, sleep = self._fake_clock()
        # Always 0 tracks → must go quiet after quiet_s worth of polls.
        ok = describe_worker.scene_is_quiet(
            read_fn=lambda: 0, quiet_s=5, poll_s=2, max_defer_s=120,
            sleep_fn=sleep, now_fn=now)
        self.assertTrue(ok)

    def test_blocks_while_person_tracked_then_proceeds(self):
        now, sleep = self._fake_clock()
        # Busy for the first 3 reads, then quiet. Must NOT return until quiet.
        seq = iter([2, 1, 1, 0, 0, 0, 0, 0, 0])
        reads = []
        def reader():
            v = next(seq)
            reads.append(v)
            return v
        ok = describe_worker.scene_is_quiet(
            read_fn=reader, quiet_s=4, poll_s=2, max_defer_s=120,
            sleep_fn=sleep, now_fn=now)
        self.assertTrue(ok)
        # It must have observed the busy reads before proceeding.
        self.assertIn(2, reads)
        self.assertIn(1, reads)

    def test_activity_resets_quiet_window(self):
        now, sleep = self._fake_clock()
        # quiet, quiet, then a person reappears → window resets → must wait for a
        # fresh full quiet_s stretch before proceeding.
        seq = iter([0, 0, 3, 0, 0, 0, 0, 0])
        def reader():
            return next(seq)
        ok = describe_worker.scene_is_quiet(
            read_fn=reader, quiet_s=4, poll_s=2, max_defer_s=120,
            sleep_fn=sleep, now_fn=now)
        self.assertTrue(ok)
        # If the window had NOT reset, it would have returned around t=4 after the
        # first two 0-reads; the reappearance forces more polling. now() advanced
        # well past 4 proves the reset happened.
        self.assertGreater(now(), 4.0)

    def test_defer_cap_forces_proceed_on_busy_scene(self):
        now, sleep = self._fake_clock()
        # Never quiet. Must give up at the defer cap and return False (proceed).
        ok = describe_worker.scene_is_quiet(
            read_fn=lambda: 1, quiet_s=5, poll_s=2, max_defer_s=10,
            sleep_fn=sleep, now_fn=now)
        self.assertFalse(ok, "busy scene past the cap must return False (proceed)")
        # And it must not loop forever — clock advanced to at least the cap.
        self.assertGreaterEqual(now(), 10.0)

    def test_fail_open_when_metric_unreadable(self):
        now, sleep = self._fake_clock()
        # read_fn returns None (detector metrics down) → do not block the queue.
        ok = describe_worker.scene_is_quiet(
            read_fn=lambda: None, quiet_s=5, poll_s=2, max_defer_s=120,
            sleep_fn=sleep, now_fn=now)
        self.assertTrue(ok, "unreadable detector must fail-open, not wedge queue")
        self.assertEqual(now(), 0.0, "fail-open must not sleep")

    def test_static_non_person_tracks_do_not_block(self):
        # Parked vehicles keep the aggregate gauge nonzero, but the dedicated
        # person gauge is zero and must let the quiet window complete.
        import io
        sample = (b'# HELP deepstream_active_tracks Number of confirmed active tracks\n'
                  b'# TYPE deepstream_active_tracks gauge\n'
                  b'deepstream_active_tracks{stream="camera1"} 6\n'
                  b'# HELP deepstream_active_person_tracks Number of confirmed active person tracks\n'
                  b'# TYPE deepstream_active_person_tracks gauge\n'
                  b'deepstream_active_person_tracks{stream="camera1"} 0\n')

        class FakeResp(io.BytesIO):
            def __enter__(self): return self
            def __exit__(self, *a): return False

        orig = describe_worker.urllib.request.urlopen
        describe_worker.urllib.request.urlopen = lambda *a, **k: FakeResp(sample)
        try:
            n = describe_worker.read_active_person_tracks("http://x/metrics")
        finally:
            describe_worker.urllib.request.urlopen = orig
        self.assertEqual(n, 0)

        now, sleep = self._fake_clock()
        ok = describe_worker.scene_is_quiet(
            read_fn=lambda: n, quiet_s=4, poll_s=2, max_defer_s=120,
            sleep_fn=sleep, now_fn=now)
        self.assertTrue(ok)

    def test_missing_person_metric_fails_open_during_rolling_deploy(self):
        import io
        sample = (b'# HELP deepstream_active_tracks Number of confirmed active tracks\n'
                  b'# TYPE deepstream_active_tracks gauge\n'
                  b'deepstream_active_tracks{stream="camera1"} 6\n')

        class FakeResp(io.BytesIO):
            def __enter__(self): return self
            def __exit__(self, *a): return False

        orig = describe_worker.urllib.request.urlopen
        describe_worker.urllib.request.urlopen = lambda *a, **k: FakeResp(sample)
        try:
            n = describe_worker.read_active_person_tracks("http://x/metrics")
        finally:
            describe_worker.urllib.request.urlopen = orig
        self.assertIsNone(n)

    def test_gate_disabled_is_noop(self):
        # With gating off, wait_for_quiet_scene returns immediately without a read.
        orig = describe_worker.GATE_ENABLED
        describe_worker.GATE_ENABLED = False
        called = {"n": 0}
        orig_read = describe_worker.read_active_person_tracks
        describe_worker.read_active_person_tracks = lambda *a, **k: called.__setitem__("n", called["n"] + 1)
        try:
            describe_worker.wait_for_quiet_scene()  # must not raise, must not read
        finally:
            describe_worker.GATE_ENABLED = orig
            describe_worker.read_active_person_tracks = orig_read
        self.assertEqual(called["n"], 0, "disabled gate must not poll the detector")

    def test_process_event_gates_immediately_before_frame_extraction(self):
        dw = describe_worker
        calls = []
        originals = {
            "load_prompt": dw.load_prompt,
            "fetch_clip": dw.fetch_clip,
            "wait_for_quiet_scene": dw.wait_for_quiet_scene,
            "run_describe": dw.run_describe,
            "patch_description": dw.patch_description,
        }
        dw.load_prompt = lambda _name: "neutral prompt"
        dw.fetch_clip = lambda _event, _path: calls.append("fetch") or dw.FETCH_OK
        dw.wait_for_quiet_scene = lambda: calls.append("gate")
        originals.update(fake_storyboard_hooks(dw, calls))
        dw.run_describe = lambda *_args, **_kwargs: calls.append("infer") or "No contact is visible."
        dw.patch_description = lambda *_args, **_kwargs: calls.append("patch") or True
        try:
            ok = dw.process_event({
                "event_id": "gate-order", "kind": "present",
                "at": "2026-08-30T12:00:00Z",
                "metadata": {"alert": "person_at_bike"},
            })
        finally:
            for name, value in originals.items():
                setattr(dw, name, value)

        self.assertTrue(ok)
        self.assertEqual(calls, ["fetch", "gate", "extract", "infer", "patch"])


PROMPTS = Path(__file__).resolve().parent / "prompts"


def write_zone_spec(path: Path, frame_size=(1920, 1080), zones=None) -> Path:
    zones = zones if zones is not None else {
        "motorcycle_zone": {"polygon": [[820.5, 540.5], [900.5, 500.5], [970.5, 720.5], [860.5, 710.5]]},
        "motorcycle_buffer_zone": {"polygon": [[780.1, 550.1], [975.1, 540.1], [1020.1, 705.1], [805.1, 720.1]]},
        "approach_zone": {"polygon": [[300, 900], [800, 860], [900, 1000], [300, 1040]]},
    }
    path.write_text(json.dumps({"schema": "swift-edge-vision.zone-spec/v1", "revision": 1,
                                "frame_size": list(frame_size), "zones": zones}))
    return path


class StoryboardGeometryTest(unittest.TestCase):
    def test_resize_target_matches_runtime_pins(self):
        # unittests/cpp/multimodal/resizeTargetTests.cpp (TensorRT Edge-LLM fork)
        for h, w, eh, ew in [(224, 224, 896, 896), (448, 644, 728, 1064),
                             (1080, 1920, 672, 1176), (64, 64, 896, 896),
                             (100, 6000, 112, 6888), (6000, 100, 6888, 112),
                             (896, 896, 896, 896), (500, 700, 728, 1008)]:
            with self.subTest(size=(h, w)):
                self.assertEqual(describe_worker.gemma4_resize_target(h, w, 256, 4, 14), (eh, ew))

    def test_matrix_composites_land_on_the_qualified_sizes(self):
        dw = describe_worker
        # qualified sizes: 3x2 zone crops (314x290) -> 540 tokens; 3x2 full -> 532.
        zone = dw.storyboard_geometry(314, 290, 6, 3, 560)
        self.assertEqual((zone["width"], zone["height"]), (1440, 864))
        full = dw.storyboard_geometry(1920, 1080, 6, 3, 560)
        self.assertEqual((full["width"], full["height"]), (1824, 672))
        for g in (zone, full):
            self.assertEqual((g["columns"], g["rows"]), (3, 2))
            self.assertLessEqual((g["width"] // 48) * (g["height"] // 48), 560)
            self.assertEqual(dw.gemma4_resize_target(g["height"], g["width"], 560),
                             (g["height"], g["width"]))
            self.assertLessEqual(3 * g["tile_w"] + 2 * g["gap"], g["width"])
            self.assertLessEqual(2 * g["tile_h"] + g["gap"], g["height"])

    def test_frames_sit_at_slice_centres(self):
        self.assertEqual(describe_worker.select_frame_times(30.0, 6),
                         [2.5, 7.5, 12.5, 17.5, 22.5, 27.5])

    def test_stamp_is_order_and_offset_from_tile_one(self):
        self.assertEqual(describe_worker.stamp_text(1, 0.0), "1 · +0.0 s")
        self.assertEqual(describe_worker.stamp_text(4, 12.34), "4 · +12.3 s")

    def test_label_corner_avoids_the_object(self):
        dw = describe_worker
        top_left_object = (0.0, 0.0, 200.0, 150.0)
        self.assertEqual(dw.choose_label_corner(480, 432, 120, 30, top_left_object, True), "tr")
        everywhere_but_bl = (0.0, 0.0, 480.0, 380.0)
        self.assertEqual(dw.choose_label_corner(480, 432, 120, 30, everywhere_but_bl, True), "bl")
        # Full frames keep clear of the camera's own clock in the top-left.
        self.assertNotEqual(dw.choose_label_corner(480, 270, 120, 30, (300, 200, 480, 270), False), "tl")

    def test_layout_paragraph_states_order_and_crop(self):
        dw = describe_worker
        text = dw.layout_paragraph(6, 3, True, "the parked motorcycle")
        self.assertIn("six frames", text)
        self.assertIn("2 rows and 3 columns", text)
        self.assertIn("tile 1 (top-left) is the earliest and tile 6 (bottom-right) is the latest", text)
        self.assertIn('"2 · +7.5 s"', text)
        self.assertIn("around the usual place of the parked motorcycle", text)
        self.assertIn("full camera view", dw.layout_paragraph(6, 3, False))


class ShowinfoParseTest(unittest.TestCase):
    def test_pts_comes_from_integer_pts_and_time_base(self):
        stderr = ("[Parsed_showinfo_0 @ 0xaaaa] config in time_base: 1/90000, frame_rate: 20/1\n"
                  "[Parsed_showinfo_0 @ 0xaaaa] n:   0 pts:90000045000 pts_time:1e+06    duration: 4500\n"
                  "[Parsed_showinfo_0 @ 0xaaaa] n:   1 pts:90000049500 pts_time:1e+06\n")
        self.assertAlmostEqual(describe_worker._showinfo_first_pts(stderr), 1000000.5)

    def test_missing_showinfo_gives_none(self):
        self.assertIsNone(describe_worker._showinfo_first_pts("no frames"))


class ClipWindowTest(unittest.TestCase):
    def test_window_is_clip_t1_to_t2(self):
        event = {"at": "2026-10-30T10:00:20Z", "metadata": {
            "clip.t1": "2026-10-30T10:00:00Z", "clip.t2": "2026-10-30T10:00:37.4Z"}}
        self.assertEqual(describe_worker.clip_window(event), ("2026-10-30T10:00:00Z", 38))

    def test_legacy_event_without_t2_uses_fixed_duration(self):
        dw = describe_worker
        self.assertEqual(dw.clip_window({"metadata": {"clip.t1": "2026-10-30T10:00:00Z"}}),
                         ("2026-10-30T10:00:00Z", dw.CLIP_DURATION_S))
        self.assertEqual(dw.clip_window({"at": "2026-10-30T10:00:00Z", "metadata": {}}),
                         ("2026-10-30T10:00:00Z", dw.CLIP_DURATION_S))
        self.assertEqual(dw.clip_window({"metadata": {}}), (None, dw.CLIP_DURATION_S))

    def test_long_window_keeps_its_alert_end(self):
        dw = describe_worker
        event = {"metadata": {"clip.t1": "2026-10-30T10:00:00Z", "clip.t2": "2026-10-30T11:00:00Z"}}
        start, duration = dw.clip_window(event)
        self.assertEqual(duration, dw.CLIP_MAX_DURATION_S)
        self.assertEqual(dw._parse_timestamp(start) + timedelta(seconds=duration),
                         dw._parse_timestamp("2026-10-30T11:00:00Z"))

    def test_fetch_requests_the_window_and_judges_gaps_against_it(self):
        dw = describe_worker
        urls = []

        class Resp(io.BytesIO):
            def __enter__(self):
                return self

            def __exit__(self, *exc):
                return False

        orig_open, orig_dur = dw.urllib.request.urlopen, dw._clip_duration_s
        dw.urllib.request.urlopen = lambda url, timeout=None: urls.append(url) or Resp(b"\x00mp4")
        try:
            event = {"metadata": {"clip.t1": "2026-10-30T10:00:00-07:00",
                                  "clip.t2": "2026-10-30T10:00:20-07:00"}}
            import tempfile
            with tempfile.TemporaryDirectory() as tmp:
                dw._clip_duration_s = lambda _p: 15.0   # 75 % of 20 s
                self.assertEqual(dw.fetch_clip(event, Path(tmp) / "c.mp4"), dw.FETCH_OK)
                dw._clip_duration_s = lambda _p: 13.0   # 65 % of 20 s
                self.assertEqual(dw.fetch_clip(event, Path(tmp) / "c.mp4"), dw.FETCH_GAP)
        finally:
            dw.urllib.request.urlopen, dw._clip_duration_s = orig_open, orig_dur
        self.assertIn("start=2026-10-30T10%3A00%3A00-07%3A00&duration=20", urls[0])


class CropPlanTest(unittest.TestCase):
    def setUp(self):
        import tempfile
        self._tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self._tmp.name)

    def tearDown(self):
        self._tmp.cleanup()

    def test_union_of_zones_padded_fifteen_percent(self):
        spec = write_zone_spec(self.dir / "spec.json")
        plan = describe_worker.load_crop_plan(1920, 1080, spec,
                                              ("motorcycle_zone", "motorcycle_buffer_zone"), 0.15)
        self.assertTrue(plan.cropped)
        # union x 780.1..1020.1 (w 240.0), y 500.5..720.5 (h 220.0), +15 % per side
        x, y, w, h = plan.box
        self.assertEqual((x, y), (744, 466))   # floor(744.1), floor(467.5) to even
        self.assertEqual((w, h), (312, 288))   # ceil(1056.1)-744, ceil(753.5)-466 to even
        self.assertEqual(plan.object_box, (820.5, 500.5, 970.5, 720.5))

    def test_spec_is_scaled_to_a_smaller_clip(self):
        spec = write_zone_spec(self.dir / "spec.json")
        full = describe_worker.load_crop_plan(1920, 1080, spec, ("motorcycle_zone",), 0.0)
        half = describe_worker.load_crop_plan(960, 540, spec, ("motorcycle_zone",), 0.0)
        self.assertAlmostEqual(half.box[0], full.box[0] / 2, delta=2)
        self.assertAlmostEqual(half.box[2], full.box[2] / 2, delta=2)

    def test_problems_fall_back_to_full_frames_with_a_reason(self):
        dw = describe_worker
        cases = {
            "missing file": (self.dir / "absent.json", 1920, 1080, ("motorcycle_zone",)),
            "unknown zone": (write_zone_spec(self.dir / "a.json"), 1920, 1080, ("bin_zone",)),
            "aspect": (write_zone_spec(self.dir / "b.json"), 1440, 1080, ("motorcycle_zone",)),
        }
        cases["malformed points"] = (write_zone_spec(self.dir / "m.json", zones={
            "motorcycle_zone": {"polygon": [{"x": 1, "y": 2}, {"x": 3, "y": 4}, {"x": 5, "y": 1}]}}),
            1920, 1080, ("motorcycle_zone",))
        cases["boolean coordinates"] = (write_zone_spec(self.dir / "n.json", zones={
            "motorcycle_zone": {"polygon": [[True, 2], [3, 4], [5, 1]]}}),
            1920, 1080, ("motorcycle_zone",))
        bad_schema = self.dir / "c.json"
        bad_schema.write_text(json.dumps({"schema": "other", "zones": {}}))
        cases["schema"] = (bad_schema, 1920, 1080, ("motorcycle_zone",))
        for name, (path, w, h, zones) in cases.items():
            with self.subTest(name):
                plan = dw.load_crop_plan(w, h, path, zones, 0.15)
                self.assertFalse(plan.cropped)
                self.assertIsNone(plan.object_box)
                self.assertTrue(plan.reason)


@unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "needs ffmpeg")
class StoryboardExtractionTest(unittest.TestCase):
    """Real ffmpeg + Pillow on a synthetic 1080p clip with a visible clock."""

    @classmethod
    def setUpClass(cls):
        import subprocess
        import tempfile
        cls._tmp = tempfile.TemporaryDirectory()
        cls.dir = Path(cls._tmp.name)
        cls.clip = cls.dir / "clip.mp4"
        subprocess.run(
            ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi",
             "-i", "testsrc2=size=1920x1080:rate=20:duration=30", "-g", "40",
             "-pix_fmt", "yuv420p", "-movflags", "+frag_keyframe+empty_moov",
             str(cls.clip)], check=True, timeout=120)
        cls.spec = write_zone_spec(cls.dir / "spec.json")

    @classmethod
    def tearDownClass(cls):
        cls._tmp.cleanup()

    def build(self, plan, name):
        out = self.dir / name
        out.mkdir()
        info = describe_worker.probe_clip(self.clip)
        self.assertEqual((info.width, info.height), (1920, 1080))
        return describe_worker.extract_storyboard(self.clip, info, plan, out, 6, 3)

    def test_zone_storyboard_is_one_stamped_composite_at_the_target_size(self):
        from PIL import Image
        dw = describe_worker
        plan = dw.load_crop_plan(1920, 1080, self.spec,
                                 ("motorcycle_zone", "motorcycle_buffer_zone"), 0.15)
        board = self.build(plan, "zone")
        self.assertIsNotNone(board)
        self.assertTrue(board.cropped)
        with Image.open(board.path) as im:
            self.assertEqual(im.format, "JPEG")
            self.assertEqual(im.size, (board.width, board.height))
            pixels = im.convert("RGB")
        self.assertEqual((board.width % 48, board.height % 48), (0, 0))
        self.assertLessEqual(board.image_tokens, 560)
        self.assertEqual((board.columns, board.rows, board.tiles), (3, 2, 6))
        self.assertEqual(board.offsets_s[0], 0.0)
        steps = [b - a for a, b in zip(board.offsets_s, board.offsets_s[1:])]
        for step in steps:   # 30 s / 6 = 5 s apart, within one 20 fps frame
            self.assertAlmostEqual(step, 5.0, delta=0.06)
        # The stamp box (black behind white text) sits in the chosen corner of
        # every tile; testsrc2 is never black there.
        g = dw.storyboard_geometry(plan.box[2], plan.box[3], 6, 3)
        for i in range(6):
            ox, oy = (i % 3) * (g["tile_w"] + g["gap"]), (i // 3) * (g["tile_h"] + g["gap"])
            x = ox + (4 if board.label_corner in ("tl", "bl") else g["tile_w"] - 5)
            y = oy + (4 if board.label_corner in ("tl", "tr") else g["tile_h"] - 5)
            self.assertLess(max(pixels.getpixel((x, y))), 40, f"tile {i + 1} has no stamp box")

    def test_recording_hole_fails_closed(self):
        import subprocess
        holed = self.dir / "holed.mp4"
        # 30 s of video with no frames between 9 s and 16 s; the container
        # duration still says 30 s, so seeks into the hole land at 16 s.
        subprocess.run(
            ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi",
             "-i", "testsrc2=size=1920x1080:rate=20:duration=30",
             "-vf", "select='not(between(t,9,16))'", "-fps_mode", "passthrough",
             "-g", "40", "-pix_fmt", "yuv420p", str(holed)], check=True, timeout=120)
        out = self.dir / "holed-out"
        out.mkdir()
        dw = describe_worker
        info = dw.probe_clip(holed)
        plan = dw.load_crop_plan(1920, 1080, self.spec)
        self.assertAlmostEqual(dw.max_frame_gap_s(holed), 7.05, delta=0.06)
        self.assertIsNone(dw.extract_storyboard(holed, info, plan, out, 6, 3))
        # A hole between tiles (no tile lands in it) is caught as well.
        small = self.dir / "small-hole.mp4"
        subprocess.run(
            ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi",
             "-i", "testsrc2=size=1920x1080:rate=20:duration=30",
             "-vf", "select='not(between(t,3.0,5.6))'", "-fps_mode", "passthrough",
             "-g", "40", "-pix_fmt", "yuv420p", str(small)], check=True, timeout=120)
        out2 = self.dir / "small-out"
        out2.mkdir()
        self.assertIsNone(dw.extract_storyboard(small, dw.probe_clip(small), plan, out2, 6, 3))
        self.assertLess(dw.max_frame_gap_s(self.clip), 0.1)

    def test_missing_zone_spec_gives_a_full_frame_storyboard(self):
        dw = describe_worker
        plan = dw.load_crop_plan(1920, 1080, self.dir / "absent.json", ("motorcycle_zone",), 0.15)
        board = self.build(plan, "full")
        self.assertIsNotNone(board)
        self.assertFalse(board.cropped)
        self.assertEqual((board.width, board.height), (1824, 672))
        self.assertNotEqual(board.label_corner, "tl")


class StoryboardPromptTest(unittest.TestCase):
    def run_event(self, event, cropped=True, prompt_set=None):
        dw = describe_worker
        captured = {}
        originals = {name: getattr(dw, name) for name in
                     ("fetch_clip", "wait_for_quiet_scene", "run_describe",
                      "patch_description", "PROMPTS_DIR", "PROMPT_SET")}
        dw.PROMPTS_DIR = PROMPTS
        if prompt_set:
            dw.PROMPT_SET = prompt_set
        dw.fetch_clip = lambda _event, _path: dw.FETCH_OK
        dw.wait_for_quiet_scene = lambda: None
        originals.update(fake_storyboard_hooks(dw, cropped=cropped))

        def run(prompt, frames, **kwargs):
            captured.update(prompt=prompt, frames=frames, **kwargs)
            if kwargs.get("response_format") is dw.INTERACTION_RESPONSE_FORMAT:
                return json.dumps({"description": "A person walked past the motorcycle.",
                                   "interaction_evidence": "none",
                                   "interaction_likelihood": 0.1})
            return "The motorcycle was ridden away."
        dw.run_describe = run
        dw.patch_description = lambda _id, _desc, _model, **kwargs: captured.update(patch=kwargs) or True
        try:
            self.assertTrue(dw.process_event(event))
        finally:
            for name, value in originals.items():
                setattr(dw, name, value)
        return captured

    interaction = {"event_id": "i-1", "kind": "present", "at": "2026-10-30T10:00:20Z",
                   "metadata": {"alert": "interaction_observed",
                                "clip.t1": "2026-10-30T10:00:00Z",
                                "clip.t2": "2026-10-30T10:00:30Z"}}

    def test_zone_storyboard_uses_generic_prompt_after_the_layout(self):
        dw = describe_worker
        got = self.run_event(self.interaction)
        body = dw.render_prompt_template(
            (PROMPTS / "interaction-generic.md").read_text().split("\n---\n", 1)[1].strip())
        layout = dw.layout_paragraph(dw.FRAMES_PER_CLIP, dw.STORYBOARD_COLUMNS, True)
        self.assertEqual(got["prompt"], layout + "\n\n" + body)
        self.assertNotIn("{object}", got["prompt"])
        self.assertIn("the parked motorcycle", got["prompt"])
        self.assertEqual(len(got["frames"]), 1)
        self.assertEqual(got["response_format"], dw.INTERACTION_RESPONSE_FORMAT)
        verifier = got["patch"]["interaction_verifier"]
        self.assertEqual(verifier["prompt_sha256"],
                         __import__("hashlib").sha256(body.encode()).hexdigest())

    def test_gone_uses_generic_prompt(self):
        event = {"event_id": "g-1", "kind": "gone", "at": "2026-10-30T10:00:20Z",
                 "metadata": {"clip.t1": "2026-10-30T10:00:00Z", "clip.t2": "2026-10-30T10:00:30Z"}}
        got = self.run_event(event)
        self.assertIn("The alert\nfired because the parked motorcycle was no longer detected", got["prompt"])
        self.assertNotIn("response_format", {k for k, v in got.items() if v is not None})

    def test_full_frame_fallback_uses_legacy_prompt_with_layout(self):
        dw = describe_worker
        got = self.run_event(self.interaction, cropped=False)
        self.assertTrue(got["prompt"].startswith(dw.layout_paragraph(6, 3, False)))
        self.assertIn("Each tile is the full camera view.", got["prompt"])
        self.assertIn("EVENT CONTEXT", got["prompt"])
        self.assertIn(dw.load_prompt.__globals__["Path"](PROMPTS / "interaction.md").read_text()
                      .split("\n---\n", 1)[1].strip()[:80], got["prompt"])

    def test_legacy_prompt_set_keeps_old_prompts_on_crops(self):
        got = self.run_event(self.interaction, prompt_set="legacy")
        self.assertIn("EVENT CONTEXT", got["prompt"])
        self.assertNotIn("A\nreal-time system flagged a possible interaction", got["prompt"])

    def test_legacy_alerts_keep_their_prompts(self):
        dw = describe_worker
        event = {"event_id": "p-1", "kind": "present", "at": "2026-10-30T10:00:20Z",
                 "metadata": {"alert": "person_at_bike"}}
        got = self.run_event(event)
        self.assertIn("Alert: person detected near the motorcycle", got["prompt"])
        self.assertTrue(got["prompt"].startswith(dw.layout_paragraph(6, 3, True)))


if __name__ == "__main__":
    unittest.main(verbosity=2)
