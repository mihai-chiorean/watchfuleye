#!/usr/bin/env python3
"""describe_worker.py — lazy incident description queue.

Polls GET /api/events/pending-description for alert-class events that lack
a description, fetches the event's clip.t1 -> clip.t2 window via the mediamtx
playback API, tiles six zone-cropped, order-stamped frames into one composite
image, runs it through a long-lived OpenAI-compatible VLM server, and PATCHes
the description back to the notifier.

Design constraints:
  - Concurrency 1: one event at a time. The VLM is the bottleneck.
  - Max 2 min per event. Skip + log on failure; never block the queue.
  - Graceful degrade: if /pending-description returns 404 (endpoint not yet
    deployed), back off and retry every POLL_BACKOFF_S seconds.
  - No third-party deps beyond stdlib + Pillow (already in the image).
  - The VLM server is a long-lived child process started at container boot;
    this worker waits up to SERVER_READY_TIMEOUT_S for it to become healthy.

Environment variables (all have defaults wired in the Dockerfile):
  DESCRIBE_NOTIFIER_URL      base URL of the notifier service (default 127.0.0.1:9093)
  DESCRIBE_MEDIAMTX_URL      base URL of the mediamtx playback API (default 127.0.0.1:9996)
  DESCRIBE_MEDIAMTX_PATH     recorded path name on the playback API (default camera)
  DESCRIBE_VLM_SERVER_URL    base URL of the VLM server (preferred)
  DESCRIBE_LLAMA_SERVER_URL  legacy base URL fallback (default 127.0.0.1:8081)
  DESCRIBE_VLM_API_MODEL     model value sent to /v1/chat/completions (default vlm)
  DESCRIBE_FRAMES_PER_CLIP   storyboard tiles per event (default 6, at most 12)
  DESCRIBE_STORYBOARD_COLUMNS storyboard columns (default 3)
  DESCRIBE_IMAGE_MAX_TOKENS  per-image visual token cap of the visual engine (default 560)
  DESCRIBE_CLIP_MAX_DURATION_S longest clip window fetched per event (default 180)
  DESCRIBE_ZONE_SPEC_PATH    zone spec the crop comes from (default /data/scene/zones.json)
  DESCRIBE_CROP_ZONES        zones bounding the crop, object zone first
                             (default motorcycle_zone,motorcycle_buffer_zone)
  DESCRIBE_CROP_PAD          crop padding per side as a fraction of the zone box (default 0.15)
  DESCRIBE_MONITORED_OBJECT  object phrase for the generic prompts (default "the parked motorcycle")
  DESCRIBE_PROMPT_SET        generic (default) or legacy interaction/gone prompts
  DESCRIBE_FRAME_SCALE       optional ffmpeg scale W:H for sample_frames (tests; default: none)
  DESCRIBE_IMAGE_DO_RESIZE   0 sends images with do_resize=false (server keeps their size; default 1)
  DESCRIBE_PER_EVENT_TIMEOUT timeout per event in seconds (default 120)
  DESCRIBE_POLL_INTERVAL_S   seconds between queue polls when no events pending (default 15)
  DESCRIBE_POLL_BACKOFF_S    seconds to wait when endpoint returns 404 (default 60)
  DESCRIBE_PROMPTS_DIR       directory holding interaction[-generic].md / gone[-generic].md /
                             legacy tamper.md / person_at_bike.md
  DESCRIBE_MODEL_NAME        model name reported in the PATCH payload (default qwen3.5-0.8b)
  DESCRIBE_CLIP_DURATION_S   seconds fetched when an event has no usable clip.t2 (default 45)
  DESCRIBE_MAX_TOKENS        max VLM output tokens, legacy-images profile (default 256)
  DESCRIBE_TEMP              VLM temperature, legacy-images profile (default 0 = greedy;
                             a nonzero value is always sent with DESCRIBE_SEED)
  DESCRIBE_SEED              explicit sampling seed used with a nonzero temperature (default 42)
  DESCRIBE_REQUEST_PROFILE   qwen35-video (default; the qualified Qwen3.5-4B video request)
                             or legacy-images (images + EVENT CONTEXT, for llama.cpp and the
                             0.8B engine). See qwen_video.py for the DESCRIBE_QWEN_* knobs.
  DESCRIBE_STRUCTURED_MAX_TOKENS max structured-review tokens (default 128)
  DESCRIBE_STRUCTURED_TEMP   structured-review temperature (default 0)
  DESCRIBE_STRUCTURED_TOP_P  structured-review top-p (default 1)
  DESCRIBE_STRUCTURED_TOP_K  structured-review top-k (default 1)
  DESCRIBE_DETERMINISTIC_CONTEXT_ENABLED render notifier chronology/arrival/evidence context (default 0)
  SERVER_READY_TIMEOUT_S     seconds to wait for the VLM server (default 120)
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import json
import logging
import math
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from datetime import datetime, timedelta, timezone
from dataclasses import dataclass
from pathlib import Path
from typing import Optional

import qwen_video


# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

def _env(key: str, default: str) -> str:
    return os.environ.get(key) or default

def _env_int(key: str, default: int) -> int:
    try:
        return int(os.environ.get(key) or default)
    except (TypeError, ValueError):
        return default

def _env_float(key: str, default: float) -> float:
    try:
        return float(os.environ.get(key) or default)
    except (TypeError, ValueError):
        return default


NOTIFIER_URL        = _env("DESCRIBE_NOTIFIER_URL",     "http://127.0.0.1:9093")
MEDIAMTX_URL        = _env("DESCRIBE_MEDIAMTX_URL",     "http://127.0.0.1:9996")
MEDIAMTX_PATH       = _env("DESCRIBE_MEDIAMTX_PATH",    "camera")
# Prefer the backend-neutral name while preserving the deployed llama.cpp
# variable as a fallback. This keeps rollback configuration compatible and
# lets TensorRT Edge-LLM use the same worker without pretending it is llama.cpp.
VLM_SERVER_URL      = _env(
    "DESCRIBE_VLM_SERVER_URL",
    _env("DESCRIBE_LLAMA_SERVER_URL", "http://127.0.0.1:8081"),
)
VLM_API_MODEL       = _env("DESCRIBE_VLM_API_MODEL", "vlm")
# Storyboard tiles. Six 3x2 zone crops are the qualified Gemma 4 E4B shape
# . Each tile is decoded by its own keyframe seek
# (extract_tile), so the burst per tile is one GOP, not the whole clip: the
# old whole-clip decode at 6 frames dipped detector FPS to 0-6.
FRAMES_PER_CLIP     = max(1, min(12, _env_int("DESCRIBE_FRAMES_PER_CLIP", 6)))
# TensorRT Edge-LLM Gemma 4: an exact WxH (multiples of 48) extracted by ffmpeg
# and sent with do_resize=false fixes the visual tokens per frame instead of
# letting the server resize to its engine's per-image cap. 1008:576 is 252
# soft tokens, the grid the runtime itself picks at a 256-token budget.
_FRAME_SCALE_RAW    = _env("DESCRIBE_FRAME_SCALE", "").strip()
FRAME_SCALE         = _FRAME_SCALE_RAW if re.fullmatch(r"[1-9][0-9]{1,4}:[1-9][0-9]{1,4}", _FRAME_SCALE_RAW) else ""
IMAGE_DO_RESIZE     = _env("DESCRIBE_IMAGE_DO_RESIZE", "1").strip().lower() not in ("0", "false", "no")
PER_EVENT_TIMEOUT   = _env_int("DESCRIBE_PER_EVENT_TIMEOUT", 120)
POLL_INTERVAL_S     = _env_int("DESCRIBE_POLL_INTERVAL_S",   15)
POLL_BACKOFF_S      = _env_int("DESCRIBE_POLL_BACKOFF_S",    60)
# Give-up threshold: an event is retried up to this many times before the worker
# stops attempting it this session. A transient failure (clip not yet flushed, a
# VLM timeout, a notifier blip) gets a few retries; a permanent one (clip rotated
# out of the recording store → 404 forever) drains after the cap instead of
# pinning the queue and re-running the VLM every poll indefinitely.
MAX_EVENT_ATTEMPTS  = max(1, min(10, _env_int("DESCRIBE_MAX_EVENT_ATTEMPTS", 3)))
# Emergency process-local suppression is used only when the notifier cannot
# persist an attempt. Normal retry authority lives in event metadata.
FAILURES_MAX        = _env_int("DESCRIBE_FAILURES_MAX", 512)
PROMPTS_DIR         = Path(_env("DESCRIBE_PROMPTS_DIR",  "/app/prompts"))
MODEL_NAME          = _env("DESCRIBE_MODEL_NAME",        "qwen3.5-0.8b")
CLIP_DURATION_S     = _env_int("DESCRIBE_CLIP_DURATION_S",  45)
MAX_TOKENS          = _env_int("DESCRIBE_MAX_TOKENS",    256)
# Greedy by default. TensorRT Edge-LLM samples with a fixed seed and Philox offset
# 0 at every step when a request carries a temperature but no seed (upstream
# issue 211), so an unseeded 0.15 is neither random nor reproducible. A nonzero
# DESCRIBE_TEMP is therefore always sent together with DESCRIBE_SEED.
TEMPERATURE         = _env_float("DESCRIBE_TEMP",         0.0)
SEED                = _env_int("DESCRIBE_SEED",           42)
# Which request recipe the worker sends. qwen35-video is the one qualified on
# the golden set (video item first, no EVENT CONTEXT, regex guide, greedy);
# legacy-images keeps the old multi-image request for the llama.cpp / 0.8B
# rollback backends and must be selected explicitly (start-description.sh does
# it for those backends).
REQUEST_PROFILE     = _env("DESCRIBE_REQUEST_PROFILE", qwen_video.PROFILE_QWEN35_VIDEO)
STRUCTURED_MAX_TOKENS = _env_int("DESCRIBE_STRUCTURED_MAX_TOKENS", 128)
STRUCTURED_TEMPERATURE = _env_float("DESCRIBE_STRUCTURED_TEMP", 0.0)
STRUCTURED_TOP_P = _env_float("DESCRIBE_STRUCTURED_TOP_P", 1.0)
STRUCTURED_TOP_K = _env_int("DESCRIBE_STRUCTURED_TOP_K", 1)
DETERMINISTIC_CONTEXT_ENABLED = _env(
    "DESCRIBE_DETERMINISTIC_CONTEXT_ENABLED", "0"
).strip().lower() not in ("0", "false", "no", "")
SERVER_READY_TIMEOUT = _env_int("SERVER_READY_TIMEOUT_S", 120)

# ---------------------------------------------------------------------------
# Storyboard (one composite image per request)
# ---------------------------------------------------------------------------
# Every request carries one tiled composite: FRAMES_PER_CLIP frames spread over
# the event's clip.t1 -> clip.t2 window, each cropped to the monitored zone and
# stamped with its order and its offset from tile 1. Gemma 4 E4B's 0.11.1
# runner encodes all images of a request in one ViT call, so a single
# composite under the visual engine's per-image cap is the only shape the
# stock 560-token engine accepts.
STORYBOARD_COLUMNS  = max(1, _env_int("DESCRIBE_STORYBOARD_COLUMNS", 3))
IMAGE_MAX_TOKENS    = max(4, _env_int("DESCRIBE_IMAGE_MAX_TOKENS", 560))
# Longest clip window fetched and decoded for one event. Longer windows are
# truncated at clip.t1 + this value (the frames still spread over it evenly).
CLIP_MAX_DURATION_S = max(1, _env_int("DESCRIBE_CLIP_MAX_DURATION_S", 180))
# Largest hole between consecutive video packets a clip may have; a longer
# one (recorder gap inside the window) fails the storyboard.
MAX_FRAME_GAP_S     = max(0.2, _env_float("DESCRIBE_MAX_FRAME_GAP_S", 2.0))
ZONE_SPEC_PATH      = Path(_env("DESCRIBE_ZONE_SPEC_PATH", "/data/scene/zones.json"))
# Zones whose union bounds the crop. The first one is the monitored object's
# own zone; the stamp is placed in the tile corner farthest from it.
CROP_ZONES          = tuple(z.strip() for z in _env(
    "DESCRIBE_CROP_ZONES", "motorcycle_zone,motorcycle_buffer_zone").split(",") if z.strip())
CROP_PAD            = min(1.0, max(0.0, _env_float("DESCRIBE_CROP_PAD", 0.15)))
_MONITORED_OBJECT_RAW = _env("DESCRIBE_MONITORED_OBJECT", "the parked motorcycle").strip()
MONITORED_OBJECT    = (_MONITORED_OBJECT_RAW
                       if re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9 '\-]{0,63}", _MONITORED_OBJECT_RAW)
                       else "the parked motorcycle")
# generic: interaction-generic.md / gone-generic.md for zone-cropped
# storyboards; legacy: interaction.md / gone.md always.
PROMPT_SET          = "legacy" if _env("DESCRIBE_PROMPT_SET", "generic").strip().lower() == "legacy" else "generic"
STAMP_FONT_PATHS    = (
    "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
    "/usr/share/fonts/dejavu/DejaVuSans-Bold.ttf",
)

# ---------------------------------------------------------------------------
# Activity gating (detector fps protection)
# ---------------------------------------------------------------------------
# Contention anatomy (measured 2026-07-22, Orin Nano 8 GB, unified memory, no
# MPS/MIG): the detector fps dip during a describe is NOT caused by the VLM's
# GPU inference — during inference the detector holds its ~20 fps cap (GR3D
# only rises ~5%, EMC/memory-bandwidth stays ~35%). The dip is caused by the
# ffmpeg FRAME-EXTRACTION burst: decoding a 1080p h264 clip + JPEG-encoding N
# frames is a CPU-heavy burst that starves the detector's CPU-side GStreamer
# threads (and the metrics server) on the 6-core SoC. Measured: 6-frame extract
# drove deepstream_fps to a min of 0.0–6.2 for 1–2 s. Hardware v4l2m2m decode
# would move this off the CPU but the decoder device node is not exposed to the
# container.
#
# Gate: only run a describe when the scene is QUIET — no confirmed active person
# tracks for GATE_QUIET_S consecutive seconds — so the (now smaller, 4-frame)
# ffmpeg burst never lands while the detector is actively working a target.
# Descriptions are lazy by design (already deferred minutes-to-hours), so a few
# seconds of gating is free to alerting. A hard GATE_MAX_DEFER_S cap guarantees
# a busy scene can never starve the queue indefinitely.
GATE_ENABLED        = _env("DESCRIBE_GATE_ENABLED", "1") not in ("0", "false", "no", "")
GATE_METRICS_URL    = _env("DESCRIBE_GATE_METRICS_URL", "http://127.0.0.1:9090/metrics")
# Consecutive seconds the scene must be track-free before a describe may run.
GATE_QUIET_S        = _env_int("DESCRIBE_GATE_QUIET_S",     5)
# Poll cadence while waiting for the scene to go quiet.
GATE_POLL_S         = _env_int("DESCRIBE_GATE_POLL_S",      2)
# Absolute ceiling on how long we defer one batch waiting for quiet. On expiry
# we proceed anyway (a persistently busy scene must not permanently starve the
# lazy queue). 0 disables the cap (not recommended).
GATE_MAX_DEFER_S    = _env_int("DESCRIBE_GATE_MAX_DEFER_S", 120)

# fetch_clip return values
FETCH_OK   = "ok"    # clip fetched and duration is acceptable
FETCH_FAIL = "fail"  # fetch failed (timeout, error, bad bytes)
FETCH_GAP  = "gap"   # clip delivered but duration too short — recording gap

# Alert-class event (kind, alert) pairs that get a description.
# Real events have:
#   kind="present", metadata["alert"]="interaction_observed" → interaction verifier
#   kind="present", metadata["alert"]="tamper_posture"  → legacy tamper prompt
#   kind="present", metadata["alert"]="person_at_bike"  → person_at_bike prompt
#   kind="gone"                                         → gone prompt
#
# ALERT_KINDS is the set of `kind` values we process.
ALERT_KINDS = {"present", "gone"}

TAMPER_RESPONSE_FORMAT = {
    "type": "json_schema",
    "json_schema": {
        "name": "tamper_assessment",
        "strict": True,
        "schema": {
            "type": "object",
            "properties": {
                "description": {"type": "string"},
                "tamper_evidence": {
                    "type": "string",
                    "enum": ["none", "ambiguous", "direct"],
                },
                "tamper_likelihood": {
                    "type": "number",
                    "minimum": 0.0,
                    "maximum": 1.0,
                },
            },
            "required": [
                "description", "tamper_evidence", "tamper_likelihood",
            ],
            "additionalProperties": False,
        },
    },
}

INTERACTION_VERIFIER_SCHEMA = "swift-edge-vision.interaction-verifier/v1"
# Send p_direct / escalated / attempt_frames / attempt_p_direct /
# verdict_confidence with the verifier. Notifiers built before that block
# decode the PATCH strictly and reject it, so set 0 until the notifier is
# updated; the verdict then keeps the legacy likelihood-band status.
VERIFIER_CONFIDENCE = _env("DESCRIBE_QWEN_VERIFIER_CONFIDENCE", "1").lower() not in ("0", "false", "no")
INTERACTION_RESPONSE_FORMAT = {
    "type": "json_schema",
    "json_schema": {
        "name": "interaction_assessment",
        "strict": True,
        "schema": {
            "type": "object",
            "properties": {
                "description": {"type": "string"},
                "interaction_evidence": {
                    "type": "string",
                    "enum": ["none", "ambiguous", "direct"],
                },
                "interaction_likelihood": {
                    "type": "number", "minimum": 0.0, "maximum": 1.0,
                },
            },
            "required": [
                "description", "interaction_evidence", "interaction_likelihood",
            ],
            "additionalProperties": False,
        },
    },
}

def kind_to_prompt_name(event: dict) -> Optional[str]:
    """Return the prompt name (filename without .md) for an event, or None to skip."""
    kind = event.get("kind", "")
    meta = event.get("metadata") or {}
    if kind == "gone":
        return "gone"
    if kind == "present":
        alert = meta.get("alert", "")
        if alert == "tamper_posture":
            return "tamper"
        if alert == "interaction_observed":
            return "interaction"
        if alert == "person_at_bike":
            return "person_at_bike"
        # Other present alerts: skip
        return None
    return None

log = logging.getLogger("describe_worker")


# ---------------------------------------------------------------------------
# VLM server health
# ---------------------------------------------------------------------------

def server_healthy(base_url: str, timeout_s: float = 2.0) -> bool:
    """Return True for readiness contracts used by supported VLM servers.

    llama.cpp reports ``{"status":"ok"}``; TensorRT Edge-LLM reports
    ``{"status":"healthy"}``. Other payloads remain unhealthy so a proxy
    error page cannot accidentally pass readiness.
    """
    url = base_url.rstrip("/") + "/health"
    try:
        with urllib.request.urlopen(url, timeout=timeout_s) as resp:
            body = resp.read().decode("utf-8", "replace")
            data = json.loads(body)
            return (
                isinstance(data, dict)
                and data.get("status") in {"ok", "healthy"}
            )
    except Exception:
        return False


def wait_for_server(base_url: str, timeout_s: int = SERVER_READY_TIMEOUT) -> bool:
    """Block until the VLM server is healthy or timeout. Returns True on success."""
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        if server_healthy(base_url):
            return True
        remaining = deadline - time.monotonic()
        log.debug("VLM server not ready yet (%.0fs remaining)", remaining)
        time.sleep(3.0)
    return False


# ---------------------------------------------------------------------------
# Activity gate — read detector active-person count and wait for a quiet scene
# ---------------------------------------------------------------------------

def read_active_person_tracks(metrics_url: str,
                              timeout_s: float = 2.0) -> Optional[int]:
    """Return deepstream_active_person_tracks from the detector metrics endpoint.

    Returns the integer person-track count, or None if the metric can't be read
    (endpoint down, malformed). Callers treat None as "unknown" and, to stay
    fail-open, do NOT block on it — an unreadable detector must not wedge the
    lazy describe queue. Deliberately do not fall back to the aggregate
    deepstream_active_tracks gauge: parked vehicles keep that value nonzero.
    """
    try:
        with urllib.request.urlopen(metrics_url, timeout=timeout_s) as resp:
            for line in resp.read().decode("utf-8", "replace").splitlines():
                if line.startswith("deepstream_active_person_tracks{"):
                    # gauge value is the last whitespace-separated token
                    return int(float(line.split()[-1]))
    except Exception:
        pass
    return None


def scene_is_quiet(read_fn, quiet_s: int, poll_s: int, max_defer_s: int,
                   sleep_fn=time.sleep, now_fn=time.monotonic) -> bool:
    """Block until the scene has been person-free for `quiet_s` consecutive
    seconds, or `max_defer_s` elapses. Returns True if quiet was reached,
    False if we gave up on the defer cap (caller proceeds anyway).

    Fail-open: if read_fn() returns None (detector metric unreadable), we treat
    the scene as quiet immediately — a broken detector must not starve the queue.

    Pure w.r.t. clock/sleep/reader via injected fns, so it is unit-testable
    without a running detector. `read_fn()` returns the active-person count
    (int) or None.
    """
    deadline = now_fn() + max_defer_s if max_defer_s > 0 else None
    quiet_since: Optional[float] = None
    while True:
        people = read_fn()
        if people is None:
            # Unknown → fail-open: do not block.
            return True
        t = now_fn()
        if people <= 0:
            if quiet_since is None:
                quiet_since = t
            if t - quiet_since >= quiet_s:
                return True
        else:
            quiet_since = None  # activity resets the quiet window
        if deadline is not None and t >= deadline:
            return False
        sleep_fn(poll_s)


def wait_for_quiet_scene() -> None:
    """Gate frame extraction until no person is tracked (or the defer cap
    expires). No-op when gating is disabled."""
    if not GATE_ENABLED:
        return
    ok = scene_is_quiet(
        lambda: read_active_person_tracks(GATE_METRICS_URL),
        GATE_QUIET_S, GATE_POLL_S, GATE_MAX_DEFER_S,
    )
    if ok:
        log.info("activity gate: no person tracked — extracting frames")
    else:
        log.info("activity gate: defer cap (%ds) reached with a person tracked — "
                 "extracting anyway to avoid starving the queue", GATE_MAX_DEFER_S)


# ---------------------------------------------------------------------------
# Notifier API
# ---------------------------------------------------------------------------

def fetch_pending(since: str) -> Optional[list[dict]]:
    """GET /api/events/pending-description?since=<RFC3339>.

    Returns the list of pending events, an empty list if none, or None if
    the endpoint is not available (404 / connection error — caller backs off).
    """
    url = (NOTIFIER_URL.rstrip("/")
           + f"/api/events/pending-description?since={since}")
    try:
        with urllib.request.urlopen(url, timeout=10) as resp:
            body = resp.read().decode("utf-8", "replace")
            data = json.loads(body)
            if isinstance(data, list):
                return data
            log.warning("pending-description: unexpected payload shape: %s", body[:200])
            return []
    except urllib.error.HTTPError as exc:
        if exc.code == 404:
            log.info("pending-description: 404 — endpoint not deployed yet, will retry")
            return None  # signal: back off
        log.warning("pending-description: HTTP %d", exc.code)
        return []
    except Exception as exc:
        log.warning("pending-description: %s", exc)
        return []


def _normalize_description_paragraphs(description: str) -> str:
    """Collapse only adjacent, exactly repeated description paragraphs.

    Whitespace is canonicalized before comparison so line wrapping or repeated
    spaces do not hide a duplicate. Paragraph order is otherwise preserved;
    non-adjacent repeats and reworded paragraphs remain untouched.
    """
    paragraphs = re.split(r"(?:\r?\n[ \t]*){2,}", description.strip())
    normalized: list[str] = []
    for paragraph in paragraphs:
        canonical = " ".join(paragraph.split())
        if canonical and (not normalized or canonical != normalized[-1]):
            normalized.append(canonical)
    return "\n\n".join(normalized)


def patch_description(event_id: str, description: str, model: str,
                      tamper_evidence: Optional[str] = None,
                      tamper_likelihood: Optional[float] = None,
                      interaction_verifier: Optional[dict] = None) -> bool:
    """PATCH /api/events/{id}/description and optional tamper assessment.

    Returns True on success (2xx), False otherwise.

    The event_id is URL-encoded before insertion because some IDs are
    path-like strings (e.g. "//camera/motorcycle-buffer-zone/person/#tamper-…")
    that would otherwise produce double slashes and trigger 307 redirects.
    urllib.parse.quote encodes slashes and # in the id so the notifier router
    sees a single unambiguous path segment.
    """
    from urllib.parse import quote
    encoded_id = quote(event_id, safe="")
    url = NOTIFIER_URL.rstrip("/") + f"/api/events/{encoded_id}/description"
    body = {
        "description": _normalize_description_paragraphs(description),
        "model": model,
    }
    if tamper_evidence is not None and tamper_likelihood is not None:
        body["tamper_evidence"] = tamper_evidence
        body["tamper_likelihood"] = tamper_likelihood
    if interaction_verifier is not None:
        body["interaction_verifier"] = interaction_verifier
    payload = json.dumps(body).encode()
    req = urllib.request.Request(
        url, data=payload, method="PATCH",
        headers={"Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            return 200 <= resp.status < 300
    except urllib.error.HTTPError as exc:
        log.warning("patch_description %s: HTTP %d", event_id, exc.code)
        return False
    except Exception as exc:
        log.warning("patch_description %s: %s", event_id, exc)
        return False


def patch_description_attempt(event_id: str, failure_reason: str,
                              model: str = MODEL_NAME) -> bool:
    """Durably record one failed attempt; notifier owns the increment/state."""
    from urllib.parse import quote
    encoded_id = quote(event_id, safe="")
    url = (NOTIFIER_URL.rstrip("/")
           + f"/api/events/{encoded_id}/description-attempt")
    payload = json.dumps({
        "model": model,
        "failure_reason": failure_reason,
        "max_attempts": MAX_EVENT_ATTEMPTS,
    }).encode()
    req = urllib.request.Request(
        url, data=payload, method="PATCH",
        headers={"Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            return 200 <= resp.status < 300
    except urllib.error.HTTPError as exc:
        log.warning("patch_description_attempt %s: HTTP %d", event_id, exc.code)
        return False
    except Exception as exc:
        log.warning("patch_description_attempt %s: %s", event_id, exc)
        return False


# ---------------------------------------------------------------------------
# Gap cleanup
# ---------------------------------------------------------------------------

def patch_gap_events_by_range(since_iso: str, until_iso: str) -> list[str]:
    """Patch all events in the given time range with a no-footage marker.

    Best-effort: catches all exceptions, logs them, and returns whatever was
    patched before the error. Intended for one-off gap cleanup runs.
    """
    patched: list[str] = []
    try:
        url = (NOTIFIER_URL.rstrip("/")
               + f"/api/events?since={since_iso}&until={until_iso}")
        log.info("gap cleanup: fetching events from %s", url)
        try:
            with urllib.request.urlopen(url, timeout=30) as resp:
                body = resp.read().decode("utf-8", "replace")
                events = json.loads(body)
        except urllib.error.HTTPError as exc:
            if exc.code == 404:
                log.warning("gap cleanup: /api/events endpoint not found (404) — skipping")
                return patched
            raise

        if not isinstance(events, list):
            log.warning("gap cleanup: unexpected response shape, got %r", type(events))
            return patched

        log.info("gap cleanup: %d event(s) in range", len(events))
        for event in events:
            try:
                event_id = event.get("event_id", "")
                if not event_id:
                    continue
                description = event.get("description", "")
                if not description:
                    continue  # already empty / not described
                patch_description(
                    event_id,
                    "(no footage available for this event — recording gap)",
                    "no_footage",
                )
                patched.append(event_id)
            except Exception as exc:
                log.warning("gap cleanup: error patching %s: %s",
                            event.get("event_id", "?"), exc)
    except Exception as exc:
        log.warning("gap cleanup: error fetching events: %s", exc)
    return patched


# ---------------------------------------------------------------------------
# Clip fetch
# ---------------------------------------------------------------------------

def _clip_duration_s(clip: Path) -> float:
    """Return the duration of a video file in seconds using ffprobe.

    Returns 0.0 on any failure (missing ffprobe, non-video file, corrupt clip).
    """
    ffprobe = shutil.which("ffprobe")
    if not ffprobe:
        return 0.0
    try:
        dur_str = subprocess.check_output(
            [ffprobe, "-v", "error", "-show_entries", "format=duration",
             "-of", "default=noprint_wrappers=1:nokey=1", str(clip)],
            text=True, timeout=15,
        ).strip()
        return float(dur_str)
    except Exception:
        return 0.0


def clip_window(event: dict) -> tuple[Optional[str], int]:
    """Return (start, duration_s) of the footage to fetch for an event.

    The window is the event's own clip range, clip.t1 -> clip.t2 (episode
    PRESENT edge - 10 s -> alert + 5 s). A window longer than
    CLIP_MAX_DURATION_S keeps its last CLIP_MAX_DURATION_S, which end at the
    alert: a person episode can start long before the interaction it ends in.
    Events without a usable clip.t2 (legacy rows) fall back to
    CLIP_DURATION_S from clip.t1, or from `at` when clip.t1 is missing.
    """
    meta = event.get("metadata")
    meta = meta if isinstance(meta, dict) else {}
    t1 = meta.get("clip.t1") or event.get("at")
    if not isinstance(t1, str) or not t1:
        return None, CLIP_DURATION_S
    start = _parse_timestamp(meta.get("clip.t1"))
    end = _parse_timestamp(meta.get("clip.t2"))
    if start is not None and end is not None:
        span = (end - start).total_seconds()
        if span > CLIP_MAX_DURATION_S:
            late = end - timedelta(seconds=CLIP_MAX_DURATION_S)
            return late.strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z", CLIP_MAX_DURATION_S
        if span >= 1.0:
            return t1, int(math.ceil(span))
    return t1, CLIP_DURATION_S


def fetch_clip(event: dict, out_path: Path, start: Optional[str] = None,
               duration_s: Optional[int] = None) -> str:
    """Fetch an MP4 clip from the mediamtx playback API.

    Fetches the window from clip_window(): the event's clip.t1 -> clip.t2
    range, or CLIP_DURATION_S from clip.t1 (or `at`) for legacy events.

    Note: the notifier stores clip timestamps as flat dot-notation keys inside
    metadata: metadata["clip.t1"] and metadata["clip.t2"] — NOT as a nested
    dict. This matches the actual event shape from /api/events/pending-description.

    ``start`` (RFC3339) and ``duration_s`` override the legacy "45 s from
    clip.t1" window; the qwen35-video profile passes the window it selected.

    Returns one of FETCH_OK, FETCH_FAIL, or FETCH_GAP.
    """
    if start is None:
        t1, duration_s = clip_window(event)
    else:
        t1, duration_s = start, (duration_s or CLIP_DURATION_S)
    if not t1:
        log.warning("event %s: no clip.t1 or at timestamp", event.get("event_id", "?"))
        return FETCH_FAIL

    from urllib.parse import quote
    url = (MEDIAMTX_URL.rstrip("/")
           + f"/get?path={quote(MEDIAMTX_PATH, safe='')}&start={quote(t1, safe='')}&duration={duration_s}")
    log.info("fetching clip: %s", url)
    try:
        with urllib.request.urlopen(url, timeout=30) as resp:
            data = resp.read()
        # Mediamtx returns JSON error on failure.
        if data[:1] == b"{":
            try:
                err = json.loads(data)
                if err.get("status") == "error":
                    log.warning("mediamtx error: %s", err.get("error", "unknown"))
                    return FETCH_FAIL
            except Exception:
                pass
        if not data:
            log.warning("fetch_clip: empty response")
            return FETCH_FAIL
        out_path.write_bytes(data)
        log.info("clip fetched: %s (%d bytes)", out_path.name, len(data))
    except Exception as exc:
        log.warning("fetch_clip failed: %s", exc)
        return FETCH_FAIL

    # Duration-based gap detection: if mediamtx returns pre-gap footage that is
    # shorter than 70% of the requested window, treat it as a recording gap.
    actual_duration = _clip_duration_s(out_path)
    if actual_duration <= 0.0:
        # ffprobe failed — cannot confirm the clip is valid video.
        log.warning("fetch_clip: ffprobe could not determine duration for %s", out_path.name)
        return FETCH_FAIL

    gap_threshold = duration_s * 0.70
    if actual_duration < gap_threshold:
        log.warning(
            "event %s: delivered clip %.1fs < 70%% of requested %ds — recording gap, "
            "marking no-footage",
            event.get("event_id", "?"), actual_duration, duration_s,
        )
        return FETCH_GAP

    return FETCH_OK


# ---------------------------------------------------------------------------
# Frame sampling
# ---------------------------------------------------------------------------

def sample_frames(clip: Path, k: int, out_dir: Path) -> list[Path]:
    """Extract k evenly-spaced JPEG frames from an MP4 using ffmpeg.

    Returns sorted list of frame paths. Returns [] on any failure.
    """
    ffmpeg = shutil.which("ffmpeg")
    ffprobe = shutil.which("ffprobe")
    if not ffmpeg or not ffprobe:
        log.error("ffmpeg/ffprobe not on PATH")
        return []

    # Get duration.
    duration = _clip_duration_s(clip)
    if duration <= 0.0:
        log.warning("ffprobe duration failed for %s", clip.name)
        return []
    duration = max(0.1, duration)

    # Extract k frames spread evenly. Use fps filter for simplicity.
    fps_expr = f"{k}/{duration:.6f}"
    pattern = out_dir / "frame_%02d.jpg"
    try:
        subprocess.run(
            [ffmpeg, "-hide_banner", "-loglevel", "error", "-y",
             "-i", str(clip),
             "-vf", f"fps={fps_expr}" + (f",scale={FRAME_SCALE}:flags=bicubic" if FRAME_SCALE else ""),
             "-frames:v", str(k),
             str(pattern)],
            check=True, timeout=30,
        )
    except Exception as exc:
        log.warning("ffmpeg frame extraction failed: %s", exc)
        return []

    frames = sorted(out_dir.glob("frame_*.jpg"))
    log.info("extracted %d frames from %s (%.1fs)", len(frames), clip.name, duration)
    return frames


# ---------------------------------------------------------------------------
# Storyboard: zone crop, frame selection, composite, stamps
# ---------------------------------------------------------------------------

@dataclass(frozen=True)
class ClipInfo:
    width: int
    height: int
    start_s: float
    duration_s: float


@dataclass(frozen=True)
class CropPlan:
    """Where to crop each frame, in clip pixels; box None means full frames."""
    box: Optional[tuple[int, int, int, int]]          # x, y, w, h
    object_box: Optional[tuple[float, float, float, float]]  # x0, y0, x1, y1
    reason: str

    @property
    def cropped(self) -> bool:
        return self.box is not None


@dataclass(frozen=True)
class Storyboard:
    path: Path
    width: int
    height: int
    tiles: int
    columns: int
    rows: int
    pts_s: tuple[float, ...]
    offsets_s: tuple[float, ...]
    cropped: bool
    label_corner: str

    @property
    def image_tokens(self) -> int:
        return (self.width // 48) * (self.height // 48)


def probe_clip(clip: Path) -> Optional[ClipInfo]:
    """Return the first video stream's size, start time and the clip duration."""
    ffprobe = shutil.which("ffprobe")
    if not ffprobe:
        return None
    try:
        raw = subprocess.check_output(
            [ffprobe, "-v", "error", "-select_streams", "v:0",
             "-show_entries", "stream=width,height,start_time:format=duration,start_time",
             "-of", "json", str(clip)],
            text=True, timeout=15,
        )
        data = json.loads(raw)
        stream = data["streams"][0]
        fmt = data.get("format") or {}
        width, height = int(stream["width"]), int(stream["height"])
        start = _number(stream.get("start_time"), allow_string=True)
        if start is None:
            start = _number(fmt.get("start_time"), allow_string=True) or 0.0
        duration = _number(fmt.get("duration"), allow_string=True)
    except Exception as exc:
        log.warning("ffprobe failed for %s: %s", clip.name, exc)
        return None
    if width <= 0 or height <= 0 or duration is None or duration <= 0:
        return None
    return ClipInfo(width, height, start, duration)


def max_frame_gap_s(clip: Path) -> Optional[float]:
    """Largest gap between consecutive video packet timestamps (demux only,
    no decode). None when the timestamps cannot be read."""
    ffprobe = shutil.which("ffprobe")
    if not ffprobe:
        return None
    try:
        raw = subprocess.check_output(
            [ffprobe, "-v", "error", "-select_streams", "v:0",
             "-show_entries", "packet=pts_time", "-of", "csv=p=0", str(clip)],
            text=True, timeout=30,
        )
    except Exception as exc:
        log.warning("ffprobe packet scan failed for %s: %s", clip.name, exc)
        return None
    times = sorted(t for t in (_number(v.strip().rstrip(","), allow_string=True)
                               for v in raw.splitlines()) if t is not None)
    if len(times) < 2:
        return None
    return max(b - a for a, b in zip(times, times[1:]))


def live_crop_zone_stamp(spec_path: Path = ZONE_SPEC_PATH,
                         zones: tuple[str, ...] = CROP_ZONES) -> Optional[str]:
    """clip.crop_zone-shaped stamp (unpadded bound of `zones`) from the live spec.

    None when the spec or a zone is unusable; decide_crop() then logs and falls
    back. qwen_video pads the bound itself.
    """
    try:
        spec = json.loads(spec_path.read_text(encoding="utf-8"))
        size = spec["frame_size"]
        points = [pt for name in zones for pt in spec["zones"][name]["polygon"]]
        xs = [float(p[0]) for p in points]
        ys = [float(p[1]) for p in points]
        if (spec.get("schema") != "swift-edge-vision.zone-spec/v1" or not zones or len(points) < 3
                or not all(math.isfinite(v) for v in xs + ys)):
            return None
        frame = [int(size[0]), int(size[1])]
    except (OSError, ValueError, KeyError, TypeError, IndexError):
        return None
    return json.dumps({"schema": qwen_video.CROP_ZONE_SCHEMA,
                       "box": [min(xs), min(ys), max(xs), max(ys)], "frame": frame})


def load_crop_plan(frame_w: int, frame_h: int,
                   spec_path: Path = ZONE_SPEC_PATH,
                   zones: tuple[str, ...] = CROP_ZONES,
                   pad: float = CROP_PAD) -> CropPlan:
    """Crop box from the zone spec the detector and notifier use.

    The box is the bounding box of the named zones' polygons padded by `pad`
    of its width/height on each side, scaled from the spec's frame_size to the
    clip and clamped to the frame. Any problem (missing file, other schema,
    unknown zone, different aspect ratio) returns a full-frame plan whose
    reason says why; the caller logs it.
    """
    def full(reason: str) -> CropPlan:
        return CropPlan(None, None, reason)

    if not zones:
        return full("no crop zones configured")
    try:
        spec = json.loads(spec_path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        return full(f"zone spec {spec_path} not found")
    except (OSError, ValueError) as exc:
        return full(f"zone spec {spec_path} unreadable: {exc}")
    if not isinstance(spec, dict) or spec.get("schema") != "swift-edge-vision.zone-spec/v1":
        return full(f"zone spec {spec_path} is not swift-edge-vision.zone-spec/v1")
    size = spec.get("frame_size")
    spec_zones = spec.get("zones")
    if (not isinstance(size, list) or len(size) != 2
            or not all(isinstance(v, (int, float)) and v > 0 for v in size)
            or not isinstance(spec_zones, dict)):
        return full("zone spec has no frame_size or zones")
    spec_w, spec_h = float(size[0]), float(size[1])
    if abs(spec_w / spec_h - frame_w / frame_h) > 0.01:
        return full(f"clip {frame_w}x{frame_h} does not match zone spec frame {spec_w:.0f}x{spec_h:.0f}")
    sx, sy = frame_w / spec_w, frame_h / spec_h

    boxes = []
    for name in zones:
        zone = spec_zones.get(name)
        polygon = zone.get("polygon") if isinstance(zone, dict) else None
        if not isinstance(polygon, list) or len(polygon) < 3:
            return full(f"zone {name!r} missing from the zone spec")
        points = []
        for point in polygon:
            if (not isinstance(point, (list, tuple)) or len(point) != 2
                    or not all(isinstance(v, (int, float)) and not isinstance(v, bool)
                               and math.isfinite(v) for v in point)):
                return full(f"zone {name!r} has a malformed polygon")
            points.append((float(point[0]) * sx, float(point[1]) * sy))
        xs = [x for x, _ in points]
        ys = [y for _, y in points]
        boxes.append((min(xs), min(ys), max(xs), max(ys)))

    x0 = min(b[0] for b in boxes); y0 = min(b[1] for b in boxes)
    x1 = max(b[2] for b in boxes); y1 = max(b[3] for b in boxes)
    w, h = x1 - x0, y1 - y0
    x0, x1 = max(0.0, x0 - pad * w), min(float(frame_w), x1 + pad * w)
    y0, y1 = max(0.0, y0 - pad * h), min(float(frame_h), y1 + pad * h)
    # Even origin and size keep the crop on 4:2:0 chroma sample boundaries.
    ix0, iy0 = int(math.floor(x0)) & ~1, int(math.floor(y0)) & ~1
    iw = min(frame_w - ix0, int(math.ceil(x1)) - ix0) & ~1
    ih = min(frame_h - iy0, int(math.ceil(y1)) - iy0) & ~1
    if iw < 32 or ih < 32:
        return full(f"crop box {iw}x{ih} is too small")
    return CropPlan((ix0, iy0, iw, ih), boxes[0], "zone")


def gemma4_resize_target(height: int, width: int, max_tokens: int = IMAGE_MAX_TOKENS,
                         pooling: int = 3, patch: int = 16) -> tuple[int, int]:
    """Python replica of rt::imageUtils::gemma4ResizeTarget (TensorRT Edge-LLM fork).

    Returns (height, width): the size the runtime resizes an image to for a
    per-image budget of `max_tokens` soft tokens. A composite already at this
    size reaches the ViT unchanged with do_resize=false.
    """
    if height <= 0 or width <= 0:
        raise ValueError("image height/width must be positive")
    max_patches = max_tokens * pooling * pooling
    target_px = float(max_patches) * patch * patch
    factor = math.sqrt(target_px / (float(height) * float(width)))
    ideal_h, ideal_w = factor * height, factor * width
    side = pooling * patch
    floor_side = lambda v: int(math.floor(v / side)) * side  # noqa: E731
    round_side = lambda v: int(round(v / side)) * side  # noqa: E731
    th, tw = floor_side(ideal_h), floor_side(ideal_w)
    if th == 0 and tw == 0:
        raise ValueError("target image size rounded to 0x0")
    max_side = (max_patches // (pooling * pooling)) * side
    if th == 0:
        th = side
        tw = min(max(round_side(ideal_w), side), min(max_side, floor_side(target_px / th)))
    elif tw == 0:
        tw = side
        th = min(max(round_side(ideal_h), side), min(max_side, floor_side(target_px / tw)))
    return th, tw


STORYBOARD_GAP_PX = 6


def storyboard_geometry(tile_w: int, tile_h: int, tiles: int, columns: int,
                        max_tokens: int = IMAGE_MAX_TOKENS) -> dict:
    """Composite and per-tile size for `tiles` source tiles of tile_w x tile_h."""
    columns = max(1, min(columns, tiles))
    rows = int(math.ceil(tiles / columns))
    height, width = gemma4_resize_target(rows * tile_h, columns * tile_w, max_tokens)
    gap = STORYBOARD_GAP_PX
    tw = (width - (columns - 1) * gap) // columns
    th = (height - (rows - 1) * gap) // rows
    if tw < 16 or th < 16:
        raise ValueError(f"storyboard tile {tw}x{th} is too small")
    return {"width": width, "height": height, "columns": columns, "rows": rows,
            "tile_w": tw, "tile_h": th, "gap": gap}


def select_frame_times(duration_s: float, count: int) -> list[float]:
    """Offsets (from the clip start) of `count` frames at the centres of
    `count` equal slices of the clip: t_i = (i + 0.5) * duration / count."""
    return [(i + 0.5) * duration_s / count for i in range(count)]


def stamp_text(index: int, offset_s: float) -> str:
    """Tile label: 1-based order and seconds after tile 1, e.g. "2 · +7.5 s"."""
    return f"{index} · +{max(0.0, offset_s):.1f} s"


_SHOWINFO_TIME_BASE = re.compile(r"Parsed_showinfo_\d+ @ [^\]]*\] config in time_base:\s*(\d+)/(\d+)")
_SHOWINFO_FIRST_PTS = re.compile(r"Parsed_showinfo_\d+ @ [^\]]*\]\s*n:\s*0\s+pts:\s*(-?\d+)\s")


def _showinfo_first_pts(stderr: str) -> Optional[float]:
    """PTS in seconds of the first frame showinfo saw, from its integer pts
    and time base (pts_time is printed with %g and loses precision)."""
    base = _SHOWINFO_TIME_BASE.search(stderr)
    first = _SHOWINFO_FIRST_PTS.search(stderr)
    if not base or not first or int(base.group(2)) == 0:
        return None
    return int(first.group(1)) * int(base.group(1)) / int(base.group(2))


def extract_tile(clip: Path, offset_s: float, crop: Optional[tuple[int, int, int, int]],
                 tile_w: int, tile_h: int, out: Path) -> Optional[float]:
    """Decode one frame at `offset_s` from the clip start, crop and scale it to
    the tile size in the same ffmpeg pass, and return its PTS in seconds.

    Input seeking decodes from the keyframe before the target only, so the
    burst per tile is at most one GOP instead of the whole window; -copyts
    keeps the source PTS, which showinfo reports for the first kept frame.
    """
    ffmpeg = shutil.which("ffmpeg")
    if not ffmpeg:
        return None
    vf = "showinfo"
    if crop is not None:
        x, y, w, h = crop
        vf += f",crop={w}:{h}:{x}:{y}"
    vf += f",scale={tile_w}:{tile_h}:flags=lanczos"
    # Two decoder threads and one filter/encoder thread bound the burst that
    # competes with the detector's CPU-side pipeline.
    try:
        proc = subprocess.run(
            [ffmpeg, "-hide_banner", "-nostdin", "-nostats", "-loglevel", "info",
             "-filter_threads", "1", "-threads", "2", "-copyts",
             "-ss", f"{max(0.0, offset_s):.3f}", "-i", str(clip),
             "-an", "-sn", "-frames:v", "1", "-vf", vf, "-threads", "1",
             "-y", str(out)],
            capture_output=True, text=True, timeout=30,
        )
    except Exception as exc:
        log.warning("ffmpeg tile extraction failed at %.2fs: %s", offset_s, exc)
        return None
    if proc.returncode != 0 or not out.exists() or out.stat().st_size == 0:
        log.warning("ffmpeg tile extraction failed at %.2fs (rc=%d): %s",
                    offset_s, proc.returncode, proc.stderr.strip()[-300:])
        return None
    return _showinfo_first_pts(proc.stderr)


def _stamp_font(size: int):
    from PIL import ImageFont
    for path in STAMP_FONT_PATHS:
        try:
            return ImageFont.truetype(path, size)
        except OSError:
            continue
    try:
        return ImageFont.load_default(size=size)
    except TypeError:  # Pillow < 10.1
        return ImageFont.load_default()


def choose_label_corner(tile_w: int, tile_h: int, label_w: int, label_h: int,
                        object_box: Optional[tuple[float, float, float, float]],
                        cropped: bool, pad: int = 3) -> str:
    """Corner (tl/tr/bl/br) whose label overlaps the object box least.

    Full frames never use the top-left corner: the camera burns its clock
    there. Ties keep the order tl, tr, bl, br (full frames: bl, br, tr).
    """
    corners = {
        "tl": (pad, pad), "tr": (tile_w - label_w - pad, pad),
        "bl": (pad, tile_h - label_h - pad),
        "br": (tile_w - label_w - pad, tile_h - label_h - pad),
    }
    order = ["tl", "tr", "bl", "br"] if cropped else ["bl", "br", "tr"]
    if object_box is None:
        return order[0]
    ox0, oy0, ox1, oy1 = object_box

    def overlap(name: str) -> float:
        x, y = corners[name]
        return (max(0.0, min(x + label_w, ox1) - max(x, ox0))
                * max(0.0, min(y + label_h, oy1) - max(y, oy0)))
    return min(order, key=overlap)


def compose_storyboard(tiles: list[Path], offsets_s: list[float], geometry: dict,
                       object_box_tile: Optional[tuple[float, float, float, float]],
                       cropped: bool, out: Path) -> str:
    """Tile the frames left-to-right, top-to-bottom on black, stamp each one,
    and write a JPEG at exactly geometry width x height. Returns the corner."""
    from PIL import Image, ImageDraw

    width, height = geometry["width"], geometry["height"]
    tw, th, gap, cols = geometry["tile_w"], geometry["tile_h"], geometry["gap"], geometry["columns"]
    canvas = Image.new("RGB", (width, height), (0, 0, 0))
    draw = ImageDraw.Draw(canvas)
    font = _stamp_font(max(15, min(26, round(0.06 * th))))
    texts = [stamp_text(i + 1, off) for i, off in enumerate(offsets_s)]
    boxes = [draw.textbbox((0, 0), t, font=font) for t in texts]
    label_w = max(r - l for l, _, r, _ in boxes) + 8
    label_h = max(b - t for _, t, _, b in boxes) + 6
    corner = choose_label_corner(tw, th, label_w, label_h, object_box_tile, cropped)
    pad = 3
    lx = pad if corner in ("tl", "bl") else tw - label_w - pad
    ly = pad if corner in ("tl", "tr") else th - label_h - pad
    for i, (tile, text, (l, t, _, _)) in enumerate(zip(tiles, texts, boxes)):
        ox, oy = (i % cols) * (tw + gap), (i // cols) * (th + gap)
        with Image.open(tile) as im:
            frame = im.convert("RGB")
        if frame.size != (tw, th):
            frame = frame.resize((tw, th), Image.LANCZOS)
        canvas.paste(frame, (ox, oy))
        draw.rectangle((ox + lx, oy + ly, ox + lx + label_w, oy + ly + label_h), fill=(0, 0, 0))
        draw.text((ox + lx + 4 - l, oy + ly + 3 - t), text, font=font, fill=(255, 255, 255))
    canvas.save(out, format="JPEG", quality=95)
    return corner


def extract_storyboard(clip: Path, info: ClipInfo, plan: CropPlan, out_dir: Path,
                       count: int = 0, columns: int = 0) -> Optional[Storyboard]:
    """Build the request's composite from the fetched clip; None on failure.

    Frames sit at the centres of `count` equal slices of the delivered clip
    (MediaMTX may start on the keyframe before clip.t1, so offsets are
    relative to the first tile, never wall-clock claims).
    """
    count = count or FRAMES_PER_CLIP
    columns = columns or STORYBOARD_COLUMNS
    if count < 1:
        return None
    src_w, src_h = (plan.box[2], plan.box[3]) if plan.box else (info.width, info.height)
    try:
        geometry = storyboard_geometry(src_w, src_h, count, columns)
    except ValueError as exc:
        log.warning("storyboard geometry: %s", exc)
        return None
    tw, th = geometry["tile_w"], geometry["tile_h"]

    gap = max_frame_gap_s(clip)
    if gap is None or gap > MAX_FRAME_GAP_S:
        log.warning("storyboard: clip has a %s s hole between frames (limit %.1f s)",
                    "unknown" if gap is None else f"{gap:.1f}", MAX_FRAME_GAP_S)
        return None
    tiles: list[Path] = []
    pts: list[float] = []
    # An accurate seek returns the first frame at or after the target, so a
    # tile normally lands within one frame interval of it.
    tolerance = 1.0
    for i, offset in enumerate(select_frame_times(info.duration_s, count)):
        tile = out_dir / f"tile_{i + 1:02d}.png"
        frame_pts = extract_tile(clip, offset, plan.box, tw, th, tile)
        if frame_pts is None:
            log.warning("storyboard: tile %d at %.2fs failed", i + 1, offset)
            return None
        drift = frame_pts - (info.start_s + offset)
        if not -0.5 <= drift <= tolerance:
            log.warning("storyboard: tile %d landed %.2fs from its target %.2fs "
                        "(recording hole?)", i + 1, drift, offset)
            return None
        if pts and frame_pts <= pts[-1]:
            log.warning("storyboard: tile %d PTS %.3f is not after tile %d", i + 1, frame_pts, i)
            return None
        tiles.append(tile)
        pts.append(frame_pts)
    offsets = [p - pts[0] for p in pts]

    object_tile = None
    if plan.object_box is not None:
        ox0, oy0, ox1, oy1 = plan.object_box
        bx, by = (plan.box[0], plan.box[1]) if plan.box else (0, 0)
        kx, ky = tw / src_w, th / src_h
        object_tile = ((ox0 - bx) * kx, (oy0 - by) * ky, (ox1 - bx) * kx, (oy1 - by) * ky)
    path = out_dir / "storyboard.jpg"
    try:
        corner = compose_storyboard(tiles, offsets, geometry, object_tile, plan.cropped, path)
    except Exception as exc:
        log.warning("storyboard composite failed: %s", exc)
        return None
    board = Storyboard(path, geometry["width"], geometry["height"], count,
                       geometry["columns"], geometry["rows"], tuple(pts),
                       tuple(offsets), plan.cropped, corner)
    log.info("storyboard %dx%d (%d image tokens), %d tiles %s, offsets %s",
             board.width, board.height, board.image_tokens, count,
             "zone crop" if plan.cropped else "full frame",
             ", ".join(f"+{o:.1f}" for o in offsets))
    return board


_NUMBER_WORDS = {1: "one", 2: "two", 3: "three", 4: "four", 5: "five", 6: "six",
                 7: "seven", 8: "eight", 9: "nine", 10: "ten", 11: "eleven", 12: "twelve"}


def layout_paragraph(tiles: int, columns: int, cropped: bool,
                     monitored_object: str = MONITORED_OBJECT) -> str:
    """The paragraph that tells the model how to read the composite."""
    columns = max(1, min(columns, tiles))
    rows = int(math.ceil(tiles / columns))
    count = _NUMBER_WORDS.get(tiles, str(tiles))
    plural = lambda n, word: f"{n} {word}" + ("" if n == 1 else "s")  # noqa: E731
    what = (f"Each tile is a close-up crop of the camera view around the usual place of {monitored_object}."
            if cropped else "Each tile is the full camera view.")
    example = 2 if tiles > 1 else 1
    last = f"tile {tiles} (bottom-right)" if tiles == rows * columns else f"tile {tiles}"
    return (f"The image is one storyboard of {count} frames from the same fixed camera, tiled in "
            f"{plural(rows, 'row')} and {plural(columns, 'column')}. The frames are time-ordered "
            f"left-to-right, then top-to-bottom: tile 1 (top-left) is the earliest and {last} "
            f"is the latest. Each tile has a small label in one corner showing its order number and "
            f"its time in seconds after tile 1 (for example \"{stamp_text(example, 7.5)}\"). {what}")


# ---------------------------------------------------------------------------
# VLM call (OpenAI-compatible HTTP)
# ---------------------------------------------------------------------------

def _frame_to_data_uri(path: Path) -> str:
    raw = path.read_bytes()
    b64 = base64.b64encode(raw).decode("ascii")
    return f"data:image/jpeg;base64,{b64}"


@dataclass(frozen=True)
class DescribeOutcome:
    text: Optional[str]
    failure_reason: Optional[str] = None


def _describe_return(text: Optional[str], failure_reason: Optional[str],
                     return_outcome: bool):
    outcome = DescribeOutcome(text=text, failure_reason=failure_reason)
    return outcome if return_outcome else text


@dataclass(frozen=True)
class ChatResult:
    """One /v1/chat/completions round trip, interpreted."""
    outcome: DescribeOutcome
    finish_reason: Optional[str] = None
    envelope: Optional[dict] = None


def _chat_completion(request_body: dict, structured: bool) -> ChatResult:
    """POST request_body and interpret the OpenAI-style envelope."""
    payload = json.dumps(request_body).encode("utf-8")

    url = VLM_SERVER_URL.rstrip("/") + "/v1/chat/completions"
    req = urllib.request.Request(
        url, data=payload, method="POST",
        headers={"Content-Type": "application/json", "Accept": "application/json"},
    )
    t0 = time.monotonic()
    try:
        with urllib.request.urlopen(req, timeout=PER_EVENT_TIMEOUT) as resp:
            raw = resp.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as exc:
        log.warning("VLM server HTTP %d: %s", exc.code, exc.read()[:200])
        return ChatResult(DescribeOutcome(None, "vlm_request_failed"))
    except Exception as exc:
        elapsed = time.monotonic() - t0
        log.warning("VLM server call failed after %.1fs: %s", elapsed, exc)
        return ChatResult(DescribeOutcome(None, "vlm_request_failed"))

    elapsed = time.monotonic() - t0
    log.info("VLM server responded in %.1fs", elapsed)

    try:
        envelope = json.loads(raw)
    except json.JSONDecodeError:
        log.warning("VLM server returned non-JSON: %s", raw[:200])
        return ChatResult(DescribeOutcome(None, "vlm_invalid_output"))

    def fail(reason: str, finish: Optional[str] = None) -> ChatResult:
        return ChatResult(DescribeOutcome(None, reason), finish,
                          envelope if isinstance(envelope, dict) else None)

    choices = envelope.get("choices") if isinstance(envelope, dict) else None
    if not isinstance(choices, list) or not choices:
        log.warning("VLM server: no choices in response")
        return fail("vlm_invalid_output")
    choice = choices[0]
    if not isinstance(choice, dict):
        log.warning("VLM server: invalid choice in response")
        return fail("vlm_invalid_output")
    finish_reason = choice.get("finish_reason")
    if structured and finish_reason != "stop":
        log.warning(
            "VLM server structured result did not finish cleanly (%r); discarding",
            finish_reason,
        )
        reason = "vlm_output_length" if finish_reason == "length" else "vlm_invalid_output"
        return fail(reason, finish_reason)
    if finish_reason == "length":
        log.warning("VLM server hit output token limit; discarding partial result")
        return fail("vlm_output_length", finish_reason)
    msg = choice.get("message")
    text = msg.get("content") if isinstance(msg, dict) else None
    if not isinstance(text, str) or not text.strip():
        # Fallback: reasoning_content (Qwen3 thinking-mode bug).
        if isinstance(msg, dict):
            rc = msg.get("reasoning_content")
            if isinstance(rc, str) and rc.strip():
                text = rc
        if not isinstance(text, str) or not text.strip():
            log.warning("VLM server: empty content in response")
            return fail("vlm_invalid_output", finish_reason)

    return ChatResult(DescribeOutcome(text.strip(), None), finish_reason, envelope)


def run_describe(prompt: str, frames: list[Path],
                 response_format: Optional[dict] = None,
                 return_outcome: bool = False):
    """POST to the VLM /v1/chat/completions endpoint (legacy-images profile).

    By default returns assistant text or None for compatibility. With
    return_outcome=True, returns DescribeOutcome so the queue can persist a
    bounded failure reason without logging raw model output.
    """
    content: list[dict] = [{"type": "text", "text": prompt}]
    for f in frames:
        part = {
            "type": "image_url",
            "image_url": {"url": _frame_to_data_uri(f)},
        }
        if not IMAGE_DO_RESIZE:
            part["do_resize"] = False
        content.append(part)

    structured = response_format is not None
    request_body = {
        "model": VLM_API_MODEL,
        "messages": [{"role": "user", "content": content}],
        "temperature": STRUCTURED_TEMPERATURE if structured else TEMPERATURE,
        "max_tokens": STRUCTURED_MAX_TOKENS if structured else MAX_TOKENS,
        "stream": False,
        # Disable Qwen3 chain-of-thought mode so output goes to content field,
        # not reasoning_content. See vlm_lib.py comment for details.
        "chat_template_kwargs": {"enable_thinking": False},
    }
    if structured:
        # TensorRT Edge-LLM v0.10.0 ignores response_format. Greedy decoding
        # materially reduced copied enum placeholders and repetitive output in
        # live structured-review probes while the strict parser remains the
        # final correctness boundary. llama.cpp accepts the same knobs.
        request_body["top_p"] = STRUCTURED_TOP_P
        request_body["top_k"] = STRUCTURED_TOP_K
    else:
        # Prose is greedy too (top_k 1). A nonzero temperature must carry an
        # explicit seed; see TEMPERATURE.
        request_body["top_k"] = 1
    if request_body["temperature"] > 0:
        request_body["seed"] = SEED
    if response_format is not None:
        # llama.cpp translates this into a generation grammar. TensorRT
        # Edge-LLM v0.10.0 currently ignores it, so the prompt also carries the
        # exact object contract and the parser below tolerates a prose/fence
        # wrapper while still validating keys, enums, and likelihood bounds.
        request_body["response_format"] = response_format

    result = _chat_completion(request_body, structured)
    if return_outcome:
        return result.outcome
    return result.outcome.text


# ---------------------------------------------------------------------------
# Prompt loading and building
# ---------------------------------------------------------------------------

GENERIC_PROMPTS = {"interaction": "interaction-generic", "gone": "gone-generic"}


def select_prompt_name(base_name: str, cropped: bool,
                       prompt_set: Optional[str] = None) -> str:
    """Prompt file for an event: the object-generic variant for interaction
    and gone storyboards cropped to the zone, otherwise the legacy prompt.

    On full frames the generic prompts collapse to `ambiguous` (1/11 and 0/11
    against 4/11 for the legacy prompt), so the zone-crop fallback
    also falls back to the legacy prompt.
    """
    if (prompt_set or PROMPT_SET) == "generic" and cropped and base_name in GENERIC_PROMPTS:
        return GENERIC_PROMPTS[base_name]
    return base_name


def render_prompt_template(body: str, monitored_object: str = MONITORED_OBJECT) -> str:
    """Substitute the generic prompts' only parameter."""
    return body.replace("{object}", monitored_object)


def load_prompt(name: str) -> Optional[str]:
    """Load the prompt file <name>.md from PROMPTS_DIR. Returns None if not found."""
    path = PROMPTS_DIR / f"{name}.md"
    if not path.exists():
        log.warning("prompt file not found: %s", path)
        return None
    text = path.read_text(encoding="utf-8")
    # Strip the header comment block (lines starting with #) and the --- separator.
    lines = text.splitlines()
    body_lines = []
    in_header = True
    for line in lines:
        if in_header and (line.startswith("#") or line.strip() == "---" or line.strip() == ""):
            if line.strip() == "---":
                in_header = False
            continue
        in_header = False
        body_lines.append(line)
    return "\n".join(body_lines).strip()


_OBSERVATION_CHRONOLOGY_SCHEMA = "swift-edge-vision.observation-chronology/v1"
_OBSERVATION_CHRONOLOGY_LIMIT = 12
_OBSERVATION_CHRONOLOGY_WINDOW_S = 120.0
_OBSERVATION_REASON_VALIDITY = {
    "visible": "known",
    "visible_low_confidence": "known",
    "tracker_prediction": "known",
    "clear_departure": "known",
    "clear_absent": "known",
    "occluded": "unknown",
    "unobservable": "unknown",
}
_OBSERVATION_REASON_TEXT = {
    "visible": "motorcycle detected in the configured parking zone",
    "visible_low_confidence": (
        "weak but trusted motorcycle detection in the configured parking zone"
    ),
    "tracker_prediction": "tracker temporarily maintained motorcycle presence evidence",
    "clear_departure": "motorcycle track moved out of the configured parking zone",
    "clear_absent": "configured parking zone confirmed clear of the motorcycle",
    "occluded": "view of the last motorcycle position was occluded; presence unknown",
    "unobservable": "motorcycle presence could not be determined",
}


def _number(value, *, allow_string: bool = False) -> Optional[float]:
    if isinstance(value, bool):
        return None
    if not isinstance(value, (int, float)):
        if not allow_string or not isinstance(value, str):
            return None
        try:
            value = float(value)
        except ValueError:
            return None
    value = float(value)
    return value if math.isfinite(value) else None


def _parse_timestamp(value) -> Optional[datetime]:
    if not isinstance(value, str) or not value:
        return None
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except (TypeError, ValueError):
        return None
    if parsed.tzinfo is None:
        return None
    return parsed.astimezone(timezone.utc)


def _relative_label(offset_s: float) -> str:
    seconds = abs(offset_s)
    if seconds < 0.5:
        return "at alert time"
    rounded = int(round(seconds))
    unit = "second" if rounded == 1 else "seconds"
    return f"about {rounded} {unit} before the alert"


def _observation_chronology_facts(meta: dict) -> list[str]:
    raw = meta.get("observation.chronology")
    if not isinstance(raw, str) or not raw or len(raw) > 8192:
        return []
    try:
        payload = json.loads(raw)
    except (TypeError, ValueError):
        return []
    if not isinstance(payload, dict) or set(payload) != {"schema", "transitions"}:
        return []
    transitions = payload.get("transitions")
    if (payload.get("schema") != _OBSERVATION_CHRONOLOGY_SCHEMA
            or not isinstance(transitions, list)
            or not 1 <= len(transitions) <= _OBSERVATION_CHRONOLOGY_LIMIT):
        return []

    facts: list[str] = []
    previous_offset = -_OBSERVATION_CHRONOLOGY_WINDOW_S - 1.0
    previous_decision = None
    for transition in transitions:
        if not isinstance(transition, dict) or set(transition) != {
                "offset_s", "validity", "reason"}:
            return []
        offset = _number(transition.get("offset_s"))
        validity = transition.get("validity")
        reason = transition.get("reason")
        if (offset is None or offset < -_OBSERVATION_CHRONOLOGY_WINDOW_S
                or offset > 0 or offset < previous_offset
                or _OBSERVATION_REASON_VALIDITY.get(reason) != validity
                or (validity, reason) == previous_decision):
            return []
        previous_offset = offset
        previous_decision = (validity, reason)
        facts.append(
            f"{_relative_label(offset)}, {_OBSERVATION_REASON_TEXT[reason]}"
        )
    return facts


def _arrival_facts(meta: dict, event_at) -> list[str]:
    arrival = meta.get("arrival")
    if arrival == "approach-existing":
        return [
            "motorcycle presence predated this person-proximity alert; "
            "no person-motorcycle co-arrival is inferred"
        ]
    if arrival != "with-anchor":
        return []

    delta = _number(meta.get("arrival_delta_s"), allow_string=True)
    anchor_at = _parse_timestamp(meta.get("anchor_present_at"))
    alert_at = _parse_timestamp(event_at)
    if (delta is None or not 0 <= delta <= 30 or anchor_at is None
            or alert_at is None
            or abs((alert_at - anchor_at).total_seconds() - delta) > 1.5):
        return []
    return [
        f"motorcycle became present in the configured parking zone about "
        f"{int(round(delta))} seconds before this alert; this timing alone "
        "does not prove that the person arrived with it"
    ]


def _interaction_facts(meta: dict) -> list[str]:
    if meta.get("interaction.schema") != "swift-edge-vision.interaction-evidence/v1":
        return []
    raw = meta.get("interaction.evidence")
    if not isinstance(raw, str) or not raw or len(raw) > 16384:
        return []
    try:
        evidence = json.loads(raw)
    except (TypeError, ValueError):
        return []
    if (not isinstance(evidence, dict)
            or evidence.get("schema") != "swift-edge-vision.interaction-evidence/v1"
            or evidence.get("candidate") != "person_bike_interaction"
            or evidence.get("candidate_observed") is not True
            or evidence.get("decision") != "interaction_observed"):
        return []

    facts: list[str] = []
    proximity = evidence.get("proximity")
    temporal = evidence.get("temporal")
    if isinstance(proximity, dict) and isinstance(temporal, dict):
        near_s = _number(temporal.get("near_seconds"))
        if (proximity.get("observed") is True
                and temporal.get("minimum_satisfied") is True
                and near_s is not None and 0 <= near_s <= 300):
            facts.append(
                f"notifier measured person-bike proximity for about "
                f"{int(round(near_s))} seconds"
            )

    change = evidence.get("local_bike_or_cover_change")
    if isinstance(change, dict) and change.get("observed") is True:
        before, after = change.get("class_before"), change.get("class_after")
        allowed = {"covered_motorcycle", "uncovered_motorcycle"}
        if before in allowed and after in allowed and before != after:
            facts.append(
                f"notifier recorded a bike/cover class change from "
                f"{before.replace('_', ' ')} to {after.replace('_', ' ')}"
            )

    motion = evidence.get("motion_or_departure")
    if isinstance(motion, dict) and motion.get("departed") is True:
        facts.append("notifier recorded the motorcycle departing its configured area")
    return facts


def _deterministic_context_facts(event: dict) -> list[str]:
    meta = event.get("metadata")
    if not isinstance(meta, dict):
        return []
    facts = _observation_chronology_facts(meta)
    if meta.get("alert") == "person_at_bike":
        facts.extend(_arrival_facts(meta, event.get("at")))
    elif meta.get("alert") == "interaction_observed":
        facts.extend(_interaction_facts(meta))
    return facts


def _build_prompt(base_prompt: str, event: dict) -> str:
    """Prepend event context to the base prompt so the VLM knows what it's looking at."""
    raw_meta = event.get("metadata")
    meta = raw_meta if isinstance(raw_meta, dict) else {}
    at = event.get("at", "")
    kind = event.get("kind", "")
    alert = meta.get("alert", "")
    # The notifier owns this metadata contract and persists a Go duration under
    # dwell_confirmed (for example, "15s"). Keep the older aliases readable so
    # historical or manually constructed events still render useful context.
    dwell = (meta.get("dwell_confirmed") or meta.get("dwell_s")
             or meta.get("dwell") or "")

    context_lines = ["EVENT CONTEXT (do not describe what is NOT visible):"]
    if at:
        # Format as human-readable time
        try:
            dt = datetime.fromisoformat(at.replace("Z", "+00:00"))
            if dt.tzinfo is None:
                rendered_time = dt.strftime(
                    "%Y-%m-%d %H:%M:%S (timezone unspecified)"
                )
            else:
                rendered_time = dt.astimezone(timezone.utc).strftime(
                    "%Y-%m-%d %H:%M:%S UTC"
                )
            context_lines.append(f"  Time: {rendered_time}")
        except Exception:
            context_lines.append(f"  Time: {at}")
    if alert == "person_at_bike":
        context_lines.append("  Alert: person detected near the motorcycle")
    elif alert == "tamper_posture":
        # The detector cue is intentionally omitted: telling the VLM that a
        # crouch already happened caused it to invent motorcycle interaction.
        context_lines.append("  Review task: look for direct visual evidence of motorcycle interaction or state change")
    elif alert == "interaction_observed":
        # The unversioned free-text summary remains omitted. A separately
        # validated, typed evidence projection may be rendered below, clearly
        # labeled as context rather than proof from these sampled frames.
        context_lines.append("  Post-alert review: independently assess visible person-motorcycle interaction")
    elif kind == "gone":
        context_lines.append("  Alert: motorcycle absence detected")
    if DETERMINISTIC_CONTEXT_ENABLED and kind == "gone":
        context_lines.append(
            "  Scope: the absence decision concerns only the configured parking "
            "zone; a motorcycle visible elsewhere in the frame is compatible "
            "with a move and is not by itself a detection glitch"
        )
    facts = _deterministic_context_facts(event) if DETERMINISTIC_CONTEXT_ENABLED else []
    if facts:
        context_lines.append(
            "  Deterministic notifier timeline (context, not proof of what the sampled frames show):"
        )
        context_lines.extend(f"    - {fact}" for fact in facts)
    if dwell and alert != "tamper_posture":
        dwell_text = str(dwell).strip()
        # Legacy dwell_s payloads were numeric seconds; the canonical Go
        # duration already includes its unit and must not become "15ss".
        try:
            float(dwell_text)
            dwell_text += "s"
        except ValueError:
            pass
        context_lines.append(f"  Dwell: ~{dwell_text} near the motorcycle")
    context_lines.append("")
    context_lines.append("INSTRUCTION: Describe ONLY what is actually visible in these frames.")
    context_lines.append("If the motorcycle is not visible in the frames, say so plainly.")
    context_lines.append("Do not speculate about events outside the visible frames.")
    context_lines.append("")

    return "\n".join(context_lines) + "\n" + base_prompt


TAMPER_EVIDENCE_VALUES = {"none", "ambiguous", "direct"}
_ASSESSMENT_FIELD_BOUNDARY_ESCAPE = re.compile(
    r'\\",(\s*)"(tamper_evidence|interaction_evidence)"\s*:'
)


class _DuplicateJSONKeyError(ValueError):
    """Raised when a model response contains an ambiguous duplicate key."""


def _reject_duplicate_json_keys(pairs: list[tuple[str, object]]) -> dict:
    """Build a JSON object while rejecting ambiguous duplicate keys."""
    result = {}
    for key, value in pairs:
        if key in result:
            raise _DuplicateJSONKeyError(f"duplicate JSON key: {key}")
        result[key] = value
    return result


_STRICT_JSON_DECODER = json.JSONDecoder(
    object_pairs_hook=_reject_duplicate_json_keys
)


def _parse_json_object(text: str) -> Optional[dict]:
    """Return one JSON object from a small-model response.

    Backends with constrained generation return the object directly. Backends
    without it sometimes add a short preamble or Markdown fence despite the
    prompt. Accept that presentation noise, then leave exact key/value checks
    to the assessment-specific parser. Never infer fields from prose.
    """
    raw = text.strip()
    if raw.startswith("```"):
        lines = raw.splitlines()
        if len(lines) >= 3 and lines[-1].strip() == "```":
            raw = "\n".join(lines[1:-1]).strip()
    try:
        data = json.loads(raw, object_pairs_hook=_reject_duplicate_json_keys)
    except (TypeError, ValueError):
        # TensorRT/Qwen occasionally escapes the description's closing quote:
        #   ... vehicle.\", "tamper_evidence": ...
        # Repair only that exact boundary before a required assessment field.
        # Keys/enums/ranges remain strictly checked below; broader malformed
        # JSON still fails closed.
        raw, repairs = _ASSESSMENT_FIELD_BOUNDARY_ESCAPE.subn(
            r'",\1"\2":', raw
        )
        if repairs > 1:
            return None
        start = raw.find("{")
        if start < 0:
            return None
        try:
            fragment = raw[start:]
            data, end = _STRICT_JSON_DECODER.raw_decode(fragment)
        except (TypeError, ValueError):
            return None
        # A small model may emit an answer and then a conflicting correction.
        # Presentation prose is harmless, but two independently decodable
        # objects are ambiguous and must not silently persist the first one.
        suffix = fragment[end:]
        search_from = 0
        while True:
            second_start = suffix.find("{", search_from)
            if second_start < 0:
                break
            try:
                second, _second_end = _STRICT_JSON_DECODER.raw_decode(
                    suffix[second_start:]
                )
            except _DuplicateJSONKeyError:
                return None
            except (TypeError, json.JSONDecodeError):
                search_from = second_start + 1
            else:
                if isinstance(second, dict):
                    return None
                search_from = second_start + max(_second_end, 1)
    return data if isinstance(data, dict) else None


def parse_tamper_assessment(text: str) -> Optional[dict]:
    """Parse the tamper prompt's strict JSON result.

    A fenced JSON object is accepted because small VLMs occasionally wrap an
    otherwise valid answer despite explicit instructions. Invalid or partial
    structures return None so the worker retries instead of persisting a
    misleading assessment.
    """
    data = _parse_json_object(text)
    if data is None:
        return None
    if set(data) != {"description", "tamper_evidence", "tamper_likelihood"}:
        return None
    description = data.get("description")
    evidence = data.get("tamper_evidence")
    likelihood = data.get("tamper_likelihood")
    if not isinstance(description, str) or not description.strip():
        return None
    if evidence not in TAMPER_EVIDENCE_VALUES:
        return None
    if isinstance(likelihood, bool) or not isinstance(likelihood, (int, float)):
        return None
    likelihood = float(likelihood)
    if not 0.0 <= likelihood <= 1.0:
        return None
    return {
        "description": description.strip(),
        "tamper_evidence": evidence,
        "tamper_likelihood": likelihood,
    }


def parse_interaction_assessment(text: str,
                                 likelihood_required: bool = True) -> Optional[dict]:
    """Parse the v1 post-alert interaction verifier result.

    likelihood_required=False accepts the shortened (unmeasured) guide that has
    no interaction_likelihood; the likelihood is then None and the caller must
    supply it from logprobs.
    """
    data = _parse_json_object(text)
    if data is None:
        return None
    if not likelihood_required and set(data) == {"description", "interaction_evidence"}:
        description, evidence = data.get("description"), data.get("interaction_evidence")
        if (not isinstance(description, str) or not description.strip()
                or evidence not in TAMPER_EVIDENCE_VALUES):
            return None
        return {"description": description.strip(),
                "interaction_evidence": evidence, "interaction_likelihood": None}
    if set(data) != {"description", "interaction_evidence", "interaction_likelihood"}:
        return None
    description = data.get("description")
    evidence = data.get("interaction_evidence")
    likelihood = data.get("interaction_likelihood")
    if not isinstance(description, str) or not description.strip():
        return None
    if evidence not in TAMPER_EVIDENCE_VALUES:
        return None
    if isinstance(likelihood, bool) or not isinstance(likelihood, (int, float)):
        return None
    likelihood = float(likelihood)
    if not 0.0 <= likelihood <= 1.0:
        return None
    return {
        "description": description.strip(),
        "interaction_evidence": evidence,
        "interaction_likelihood": likelihood,
    }


# ---------------------------------------------------------------------------
# Event processing
# ---------------------------------------------------------------------------

_NO_FOOTAGE_MSG = "(no footage available for this event — recording gap)"


@dataclass(frozen=True)
class ProcessOutcome:
    success: bool
    failure_reason: Optional[str] = None


def _rfc3339_ms(value: datetime) -> str:
    utc = value.astimezone(timezone.utc)
    return utc.strftime("%Y-%m-%dT%H:%M:%S.") + f"{utc.microsecond // 1000:03d}Z"


def send_video_request(request_body: dict, guided: bool) -> ChatResult:
    """POST the qualified video request with the qualification notes's failure handling.

    finish_reason "length": the output was cut off; retry once (never seen at
    max_tokens 96 with the guide). finish_reason "error": the grammar could not
    be satisfied; retry once without the guide and let the lenient parser judge.
    An HTTP 400 is a request problem (frame outside the allowed root, mixed
    frame sizes, token budget) and is not retried.
    """
    result = _chat_completion(request_body, structured=guided)
    if result.outcome.failure_reason == "vlm_output_length":
        log.warning("video request hit the token limit; retrying once")
        result = _chat_completion(request_body, structured=guided)
    elif result.finish_reason == "error" and "guided_decoding" in request_body:
        log.warning("guide could not be satisfied; retrying once without it")
        unguided = {k: v for k, v in request_body.items() if k != "guided_decoding"}
        result = _chat_completion(unguided, structured=False)
    return result


def process_event_qwen_video(event: dict, prompt_name: str) -> ProcessOutcome:
    """Describe one event with the qualified Qwen3.5-4B video request.

    interaction_observed and person_at_bike use the interaction-generic prompt
    (regex-guided verdict); gone uses gone-generic (greedy prose). Legacy
    tamper_posture events have no qualified prompt and fail closed.
    """
    event_id = event.get("event_id", "?")
    meta = event.get("metadata") or {}
    if prompt_name == "tamper":
        log.warning("event %s: tamper_posture has no qualified %s prompt", event_id,
                    qwen_video.PROFILE_QWEN35_VIDEO)
        return ProcessOutcome(False, "prompt_unavailable")

    cfg = qwen_video.load_config()
    if prompt_name == "gone":
        alert, kind = "gone", qwen_video.KIND_GONE
    else:
        alert = "person_at_bike" if prompt_name == "person_at_bike" else "interaction_observed"
        kind = qwen_video.KIND_INTERACTION
    generic = load_prompt(qwen_video.GENERIC_PROMPT_NAME[kind])
    if not generic:
        return ProcessOutcome(False, "prompt_unavailable")
    body = qwen_video.prompt_body_for_video(generic)
    prompt_sha256 = hashlib.sha256(body.encode("utf-8")).hexdigest()

    window = qwen_video.select_window(
        alert, qwen_video.parse_ts(event.get("at")),
        qwen_video.parse_ts(meta.get("clip.t1")), qwen_video.parse_ts(meta.get("clip.t2")), cfg,
    )
    if window is None:
        log.warning("event %s: no usable clip window (clip.t1/clip.t2/at)", event_id)
        return ProcessOutcome(False, "clip_fetch_failed")
    log.info("processing event %s (%s, recipe %s): %s", event_id, alert,
             qwen_video.REQUEST_RECIPE, window.reason)
    t_start = time.monotonic()

    Path(cfg.frame_dir).mkdir(parents=True, exist_ok=True)
    frame_root = Path(tempfile.mkdtemp(prefix="ev-", dir=cfg.frame_dir))
    try:
        with tempfile.TemporaryDirectory(prefix="describe-") as tmpdir:
            clip_path = Path(tmpdir) / "clip.mp4"
            requested_s = int(math.ceil(window.duration_s))
            fetch_result = fetch_clip(event, clip_path, start=_rfc3339_ms(window.start),
                                      duration_s=requested_s)
            if fetch_result == FETCH_GAP:
                patch_description(event_id, _NO_FOOTAGE_MSG, "no_footage")
                return ProcessOutcome(True)
            if fetch_result != FETCH_OK:
                log.warning("event %s: clip fetch failed", event_id)
                return ProcessOutcome(False, "clip_fetch_failed")

            # Only the software decode + JPEG burst waits for a quiet scene.
            wait_for_quiet_scene()
            size = qwen_video.probe_frame_size(clip_path)
            pts_ns = qwen_video.probe_display_pts(clip_path)
            if size is None or pts_ns is None:
                return ProcessOutcome(False, "frame_extraction_failed")
            # MediaMTX starts the clip at the previous IDR, so the first
            # displayed frame can precede the requested start. Place the
            # window on the real display timeline (first displayed frame =
            # origin) instead of trusting nominal offsets from the clip start.
            timeline = qwen_video.build_timeline(pts_ns, window.start, requested_s, cfg)
            usable = (qwen_video.usable_span(timeline, window.start, window.end)
                      if timeline is not None else None)
            if timeline is None or usable is None:
                log.warning("event %s: delivered clip does not cover the window", event_id)
                return ProcessOutcome(False, "frame_extraction_failed")
            n = qwen_video.frame_count((usable[1] - usable[0]).total_seconds(), cfg)
            log.info("event %s: clip lead-in %.2fs, usable window %.1fs of %.1fs", event_id,
                     timeline.lead_in_s, (usable[1] - usable[0]).total_seconds(), window.duration_s)
            crop_meta = meta
            if not meta.get(qwen_video.CROP_ZONE_KEY):
                # A notifier older than the clip.crop_zone stamp: take the same
                # bound from the live zone spec the detector and notifier use.
                live = live_crop_zone_stamp()
                if live:
                    crop_meta = {**meta, qwen_video.CROP_ZONE_KEY: live}
            crop = qwen_video.decide_crop(crop_meta, size[0], size[1], cfg, event_id)
            guided = kind == qwen_video.KIND_INTERACTION
            attempts: list = []
            assessments: list = []
            result: Optional[ChatResult] = None
            n_next: Optional[int] = n
            while n_next is not None:
                run = _run_video_attempt(
                    event_id, kind, body, cfg, clip_path, timeline, window, crop, n_next,
                    frame_root, guided)
                if run is None:
                    if not attempts:
                        return ProcessOutcome(False, "frame_extraction_failed")
                    break   # the escalated pass failed: keep the first answer
                if isinstance(run, ProcessOutcome):
                    if not attempts:
                        return run
                    log.warning("event %s: %d-frame escalation failed (%s); keeping the %d-frame verdict",
                                event_id, n_next, run.failure_reason, attempts[0].frames)
                    break
                attempt, assessment, chat = run
                attempts.append(attempt)
                assessments.append(assessment)
                result = result or chat
                n_next = (cfg.escalation_frames
                          if attempt.p_direct is not None and len(attempts) == 1
                          and qwen_video.should_escalate(attempt.p_direct, alert, cfg) else None)
    finally:
        shutil.rmtree(frame_root, ignore_errors=True)

    patch_kwargs: dict = {}
    # qualification notes, section 9: an escalated event keeps the 16-frame pass's description
    # (the verdict still averages both passes).
    parsed = [a for a in assessments if a]
    description = parsed[-1]["description"] if parsed else result.outcome.text
    if kind == qwen_video.KIND_INTERACTION:
        verdict = qwen_video.final_verdict(attempts, cfg)
        log.info("event %s: verdict attempts=%s mean=%s escalated=%s -> %s likelihood=%.3f "
                 "uncertain=%s source=%s", event_id,
                 [(a.frames, None if a.p_direct is None else round(a.p_direct, 4)) for a in attempts],
                 None if verdict.source != "logprob" else round(verdict.likelihood, 4),
                 "yes" if verdict.escalated else "no", verdict.evidence, verdict.likelihood,
                 "yes" if verdict.uncertain else "no", verdict.source)
        if alert == "interaction_observed":
            patch_kwargs["interaction_verifier"] = {
                "schema": INTERACTION_VERIFIER_SCHEMA,
                "evidence": verdict.evidence,
                "likelihood": verdict.likelihood,
                "prompt_sha256": prompt_sha256,
                # p_direct, escalated, attempt_frames, verdict_confidence; empty
                # (legacy status mapping) when the logprobs fell back or the
                # notifier predates the block.
                **(verdict.verifier_fields() if VERIFIER_CONFIDENCE else {}),
            }
        else:
            # The notifier only accepts a verifier on interaction_observed
            # events, so person_at_bike keeps the one-sentence description and
            # the verdict is logged for evaluation.
            log.info("event %s: person_at_bike verdict %s (%.2f), description-only",
                     event_id, verdict.evidence, verdict.likelihood)
    log.info("event %s described in %.1fs: %s", event_id, time.monotonic() - t_start,
             description[:80].replace("\n", " "))
    if not patch_description(event_id, description, MODEL_NAME, **patch_kwargs):
        log.warning("event %s: patch failed", event_id)
        return ProcessOutcome(False, "description_persist_failed")
    log.info("event %s: description attached", event_id)
    return ProcessOutcome(True)


def _run_video_attempt(event_id, kind, body, cfg, clip_path, timeline, window, crop, n,
                       frame_root, guided):
    """One request at n frames over the same window.

    Returns (VerdictAttempt, assessment|None, ChatResult), a ProcessOutcome on a
    request/parse failure, or None when frames could not be extracted.
    """
    plan = qwen_video.plan_samples(timeline, window.start, window.end, n)
    if plan is None:
        log.warning("event %s: cannot place %d distinct frames in the window", event_id, n)
        return None
    video = qwen_video.extract_video_frames(
        clip_path, plan.offsets_s, crop, frame_root / f"n{n}", cfg)
    if video is None:
        log.warning("event %s: no frames extracted", event_id)
        return None
    log.info("event %s: %d frames, %.3f fps over %.1fs, %dx%d (%d video tokens), crop=%s%s",
             event_id, n, video.fps, plan.window_s, video.size[0], video.size[1], video.tokens,
             crop.source, f" (fallback: {crop.reason})" if crop.reason else "")
    text = qwen_video.layout_paragraph(n, plan.window_s, crop.cropped) + body
    request_body = qwen_video.build_video_request(
        model=VLM_API_MODEL, frame_paths=[str(p) for p in video.frames], fps=video.fps,
        text=text, kind=kind, cfg=cfg, guided=guided,
    )
    chat = send_video_request(request_body, guided)
    if not chat.outcome.text:
        log.warning("event %s: VLM returned no description", event_id)
        return ProcessOutcome(False, chat.outcome.failure_reason or "vlm_invalid_output")
    if kind != qwen_video.KIND_INTERACTION:
        return (qwen_video.VerdictAttempt(n, None, "none", None, "not_a_verdict"), None, chat)
    needs_likelihood = cfg.guide != qwen_video.GUIDE_NO_LIKELIHOOD
    assessment = parse_interaction_assessment(chat.outcome.text, likelihood_required=needs_likelihood)
    if assessment is None:
        log.warning("event %s: VLM returned invalid interaction assessment", event_id)
        return ProcessOutcome(False, "assessment_invalid")
    probs, reason = (qwen_video.parse_verdict_probs(chat.envelope, cfg.min_allowed_mass)
                     if cfg.logprobs else (None, "logprobs_disabled"))
    if probs is None:
        log.warning("event %s: %d-frame verdict confidence unavailable (%s); using the generated verdict",
                    event_id, n, reason)
        if assessment["interaction_likelihood"] is None:
            log.warning("event %s: no logprobs and no generated likelihood", event_id)
            return ProcessOutcome(False, "assessment_invalid")
    attempt = qwen_video.VerdictAttempt(
        n, None if probs is None else probs.p_direct, assessment["interaction_evidence"],
        assessment["interaction_likelihood"], reason)
    return attempt, assessment, chat


def warm_up_video_server() -> None:
    """Compile every guide the worker uses right after /health turns ready.

    The first guided request builds the grammar tokenizer info and compiles the
    regex (about 0.4 s); doing it on a synthetic gray clip keeps that off the
    first real event. Best effort: failures are logged and ignored.
    """
    if REQUEST_PROFILE == qwen_video.PROFILE_LEGACY_IMAGES:
        return
    cfg = qwen_video.load_config()
    root: Optional[Path] = None
    try:
        from PIL import Image
        Path(cfg.frame_dir).mkdir(parents=True, exist_ok=True)
        root = Path(tempfile.mkdtemp(prefix="warmup-", dir=cfg.frame_dir))
        paths = []
        for i in range(2):
            path = root / f"f{i}.jpg"
            Image.new("RGB", (320, 288), (96, 96, 96)).save(path, format="JPEG")
            paths.append(str(path))
        request_body = qwen_video.build_video_request(
            model=VLM_API_MODEL, frame_paths=paths, fps=0.5, text="Describe the clip.",
            kind=qwen_video.KIND_INTERACTION, cfg=cfg,
        )
        request_body["max_tokens"] = 8
        _chat_completion(request_body, structured=False)
        log.info("video server warm-up done")
    except Exception as exc:  # warm-up must never stop the worker
        log.warning("video server warm-up failed: %s", exc)
    finally:
        if root is not None:
            shutil.rmtree(root, ignore_errors=True)


def process_event_outcome(event: dict) -> ProcessOutcome:
    """Process one pending event and return a bounded failure reason."""
    event_id = event.get("event_id", "?")
    kind = event.get("kind", "")

    if kind not in ALERT_KINDS:
        log.debug("skipping non-alert event %s kind=%s", event_id, kind)
        return ProcessOutcome(True)  # not our problem, don't block queue

    prompt_name = kind_to_prompt_name(event)
    if prompt_name is None:
        meta = event.get("metadata") or {}
        log.debug("skipping event %s kind=%s alert=%s (no prompt mapping)",
                  event_id, kind, meta.get("alert", ""))
        return ProcessOutcome(True)  # not our concern, don't block queue

    # Check for clip.gap metadata flag set by the pinner — no point hitting
    # mediamtx if we already know there is no footage.
    meta = event.get("metadata") or {}
    if meta.get("clip.gap"):
        log.warning("event %s: clip.gap=true in metadata — recording gap, marking no-footage",
                    event_id)
        patch_description(event_id, _NO_FOOTAGE_MSG, "no_footage")
        return ProcessOutcome(True)  # drain — no retries

    if REQUEST_PROFILE != qwen_video.PROFILE_LEGACY_IMAGES:
        return process_event_qwen_video(event, prompt_name)

    log.info("processing event %s (kind=%s)", event_id, kind)
    t_start = time.monotonic()

    with tempfile.TemporaryDirectory(prefix="describe-") as tmpdir:
        tmp = Path(tmpdir)
        clip_path = tmp / "clip.mp4"

        fetch_result = fetch_clip(event, clip_path)
        if fetch_result == FETCH_GAP:
            patch_description(event_id, _NO_FOOTAGE_MSG, "no_footage")
            return ProcessOutcome(True)  # drain — no retries

        if fetch_result != FETCH_OK:
            log.warning("event %s: clip fetch failed", event_id)
            return ProcessOutcome(False, "clip_fetch_failed")

        info = probe_clip(clip_path)
        if info is None:
            log.warning("event %s: clip could not be probed", event_id)
            return ProcessOutcome(False, "frame_extraction_failed")
        plan = load_crop_plan(info.width, info.height)
        if not plan.cropped:
            log.warning("event %s: no zone crop (%s); using full frames and the "
                        "legacy prompt", event_id, plan.reason)

        file_name = select_prompt_name(prompt_name, plan.cropped)
        base_prompt = load_prompt(file_name)
        if not base_prompt:
            log.warning("no prompt file for %s (kind=%s), skipping event %s",
                        file_name, kind, event_id)
            return ProcessOutcome(False, "prompt_unavailable")
        if file_name != prompt_name:
            base_prompt = render_prompt_template(base_prompt)
        # The base prompt (generic ones with {object} filled in) identifies
        # the verifier version; layout and event context are derived from it.
        prompt_sha256 = hashlib.sha256(base_prompt.encode("utf-8")).hexdigest()

        # Only the software decode + extraction burst is deferred. VLM
        # inference itself does not measurably reduce detector throughput, so
        # do not hold the activity gate around the rest of the description job.
        wait_for_quiet_scene()
        board = extract_storyboard(clip_path, info, plan, tmp)
        if board is None:
            log.warning("event %s: storyboard extraction failed", event_id)
            return ProcessOutcome(False, "frame_extraction_failed")
        frames = [board.path]

        layout = layout_paragraph(board.tiles, board.columns, board.cropped)
        if file_name != prompt_name and not DETERMINISTIC_CONTEXT_ENABLED:
            # The generic prompts were qualified as layout + body only.
            prompt = layout + "\n\n" + base_prompt
        else:
            prompt = layout + "\n\n" + _build_prompt(base_prompt, event)

        response_format = None
        if prompt_name == "tamper":
            response_format = TAMPER_RESPONSE_FORMAT
        elif prompt_name == "interaction":
            response_format = INTERACTION_RESPONSE_FORMAT
        run = run_describe(
            prompt, frames, response_format=response_format,
            return_outcome=True,
        )
        # Test doubles predating durable outcomes may still return text/None.
        if isinstance(run, DescribeOutcome):
            result = run.text
            run_failure = run.failure_reason or "vlm_invalid_output"
        else:
            result = run
            run_failure = "vlm_invalid_output"
        if not result:
            log.warning("event %s: VLM returned no description", event_id)
            return ProcessOutcome(False, run_failure)

        tamper_assessment = None
        interaction_assessment = None
        description = result
        if prompt_name == "tamper":
            tamper_assessment = parse_tamper_assessment(result)
            if tamper_assessment is None:
                log.warning("event %s: VLM returned invalid tamper assessment", event_id)
                return ProcessOutcome(False, "assessment_invalid")
            description = tamper_assessment["description"]
        elif prompt_name == "interaction":
            interaction_assessment = parse_interaction_assessment(result)
            if interaction_assessment is None:
                log.warning("event %s: VLM returned invalid interaction assessment", event_id)
                return ProcessOutcome(False, "assessment_invalid")
            description = interaction_assessment["description"]

    elapsed = time.monotonic() - t_start
    log.info("event %s described in %.1fs: %s", event_id, elapsed,
             description[:80].replace("\n", " "))

    patch_kwargs = {}
    if tamper_assessment is not None:
        patch_kwargs = {
            "tamper_evidence": tamper_assessment["tamper_evidence"],
            "tamper_likelihood": tamper_assessment["tamper_likelihood"],
        }
    elif interaction_assessment is not None:
        patch_kwargs = {
            "interaction_verifier": {
                "schema": INTERACTION_VERIFIER_SCHEMA,
                "evidence": interaction_assessment["interaction_evidence"],
                "likelihood": interaction_assessment["interaction_likelihood"],
                "prompt_sha256": prompt_sha256,
            },
        }
    if not patch_description(event_id, description, MODEL_NAME, **patch_kwargs):
        log.warning("event %s: patch failed", event_id)
        return ProcessOutcome(False, "description_persist_failed")

    log.info("event %s: description attached", event_id)
    return ProcessOutcome(True)


def process_event(event: dict) -> bool:
    """Compatibility wrapper used by unit tests and one-off callers."""
    return process_event_outcome(event).success


# ---------------------------------------------------------------------------
# Main loop
# ---------------------------------------------------------------------------

def main() -> None:
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
        stream=sys.stderr,
    )

    parser = argparse.ArgumentParser(description="describe-sidecar worker")
    parser.add_argument(
        "--cleanup-gap", action="store_true",
        help="Patch gap-window events (15:51:30–18:29:00 UTC 2026-07-22) with "
             "no-footage marker and exit",
    )
    args = parser.parse_args()

    if args.cleanup_gap:
        patched = patch_gap_events_by_range(
            "2026-07-22T15:51:30Z", "2026-07-22T18:29:00Z"
        )
        for eid in patched:
            log.info("gap cleanup: patched %s", eid)
        log.info("gap cleanup: %d event(s) patched", len(patched))
        sys.exit(0)

    if REQUEST_PROFILE not in qwen_video.PROFILES:
        log.error("unknown DESCRIBE_REQUEST_PROFILE %r (expected one of %s)",
                  REQUEST_PROFILE, ", ".join(qwen_video.PROFILES))
        sys.exit(2)
    log.info("describe_worker starting (model=%s, server=%s)", MODEL_NAME, VLM_SERVER_URL)
    log.info("waiting up to %ds for VLM server to be ready...", SERVER_READY_TIMEOUT)

    if not wait_for_server(VLM_SERVER_URL, SERVER_READY_TIMEOUT):
        log.error("VLM server never became healthy — exiting")
        sys.exit(1)

    log.info("VLM server is ready (request profile %s)", REQUEST_PROFILE)
    warm_up_video_server()

    # Poll from a MOVING lookback floor (retention horizon). The notifier's
    # /pending-description already excludes described events, so re-listing the
    # same window each poll is cheap and self-correcting; we do NOT advance a
    # cursor per batch. A moving cursor computed by "newest `at` + 1s", formatted
    # without fractional seconds, silently skips a sub-second-later event
    # (…00.1Z → cursor …01Z, so a …00.5Z event is never fetched) — a whole class
    # of dropped descriptions. Recomputing the retention floor plus the give-up
    # map below is both simpler and correct.
    log.info("polling the rolling 24h description window")

    consecutive_404s = 0

    # Durable attempts are owned by notifier event metadata. This small local
    # map is only a circuit breaker when that state write itself is unavailable;
    # a normal worker restart reads the durable count from the queue event.
    failures: dict[str, int] = {}

    while True:
        events = fetch_pending(poll_floor())

        if events is None:
            # 404 — endpoint not yet deployed. Back off.
            consecutive_404s += 1
            log.info("pending-description endpoint not found (attempt %d), "
                     "backing off %ds", consecutive_404s, POLL_BACKOFF_S)
            time.sleep(POLL_BACKOFF_S)
            continue

        consecutive_404s = 0

        # Drop events that have already exhausted their retry budget this session.
        fresh = [e for e in events
                 if failures.get(e.get("event_id", ""), 0) < MAX_EVENT_ATTEMPTS]

        if not fresh:
            if events:
                log.debug("%d pending event(s), all past retry budget this "
                          "session — waiting", len(events))
            else:
                log.debug("no pending events")
            time.sleep(POLL_INTERVAL_S)
            continue

        log.info("found %d pending event(s) (%d eligible)", len(events), len(fresh))

        # Process one event at a time (concurrency=1 by design).
        # process_event applies the bounded person-activity gate immediately
        # before each CPU-heavy frame extraction; clip fetch and VLM inference
        # are deliberately outside that wait.
        for event in fresh:
            event_id = event.get("event_id", "")
            outcome = ProcessOutcome(False, "processing_exception")
            try:
                outcome = process_event_outcome(event)
            except Exception as exc:
                log.exception("unhandled error for event %s: %s",
                              event_id or "?", exc)
            if not event_id:
                # Can't track; real alert-class events always carry an id.
                continue
            if outcome.success:
                # Success: drop any prior failure count so a transient-then-good
                # event leaves no residue (it also drops off /pending-description).
                failures.pop(event_id, None)
                continue
            reason = outcome.failure_reason or "processing_exception"
            if patch_description_attempt(event_id, reason):
                failures.pop(event_id, None)
                log.warning("event %s: recorded failed description attempt (%s)",
                            event_id, reason)
                continue
            # If durable state is unavailable, suppress repeated expensive work
            # for this process lifetime instead of hot-looping the VLM.
            failures[event_id] = failures.get(event_id, 0) + 1
            if failures[event_id] >= MAX_EVENT_ATTEMPTS:
                log.warning("event %s: attempt state unavailable; suppressing "
                            "after %d local failure(s)", event_id,
                            failures[event_id])

        # Defensive bound: the map should only ever hold the small tail of
        # still-failing ids, but cap it so a pathological burst of unique
        # permanent failures can't grow it without limit over a long lifetime.
        _evict_oldest(failures, FAILURES_MAX)

        time.sleep(POLL_INTERVAL_S)


def _evict_oldest(failures: dict[str, int], cap: int) -> None:
    """Drop oldest-inserted entries until len(failures) <= cap. dict preserves
    insertion order, so the first keys are the oldest failures.

    Trade-off: an evicted id becomes retry-eligible again. This only fires when
    MORE THAN `cap` (default 512) DISTINCT events are failing at once — and the
    poll window is a rolling 24h, so the live set is bounded by alert volume in
    that window (a handful per day here, not hundreds). If that ever inverts,
    the worst case is a slow re-attempt of the oldest failures, not the original
    tight per-poll spin (each still costs only one attempt before re-counting).
    Raise DESCRIBE_FAILURES_MAX if a deployment legitimately exceeds it."""
    while len(failures) > cap:
        oldest = next(iter(failures))
        del failures[oldest]


def poll_floor(now: Optional[datetime] = None) -> str:
    """RFC3339 lower bound for one pending-description poll.

    The caller recomputes it every cycle so work ages out with the recorder's
    24-hour rolling retention even when the worker runs for weeks.
    """
    current = now or datetime.now(timezone.utc)
    floor = current - timedelta(hours=24)
    return floor.strftime("%Y-%m-%dT%H:%M:%SZ")


if __name__ == "__main__":
    main()
