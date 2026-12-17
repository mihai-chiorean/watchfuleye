#!/usr/bin/env python3
"""qwen_video.py — the qualified Qwen3.5-4B video request for the describe worker.

Spec: the qualification notes (server flags, request
JSON, regex guide, frame sampling) and nano-video-understanding-review-2026-11-03
action 3 ("make production run exactly what was qualified").

Everything here is pure or small-I/O so the request can be pinned by unit tests
without a GPU:

  * build_video_request()  one user message: video item FIRST, then the text
                           (layout paragraph + generic prompt, video wording);
                           greedy sampling; regex guide for verdicts.
  * select_window()        which part of the alert's clip window to sample.
  * frame_offsets()/frame_count()/fps_from_offsets()  sampling per qualification notes, section 4.
  * decide_crop()          the qualified crop by default: the notifier-stamped
                           bound of motorcycle_zone + motorcycle_buffer_zone,
                           +15% per side; the detector's motorcycle-box union
                           (not yet qualified) is opt-in; logged fallbacks.
  * extract_video_frames() ffmpeg seek per frame -> crop -> 32-px grid ->
                           JPEG, all frames the same size, under the server's
                           --allowed-local-media-path directory.

The worker (describe_worker.py) owns I/O with the notifier, mediamtx and the
VLM server; this module owns *what the request is*.

Requalification status is tracked in README.md: what was
qualified (video-first order, regex guide, greedy, 8 frames over ~22 s windows
on registered zone crops) and what was not (bike-box crops, long-window
sampling, 16 frames with the guide on production windows, person_at_bike).
"""
from __future__ import annotations

import io
import json
import logging
import math
import os
import shutil
import subprocess
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Callable, Optional

log = logging.getLogger("describe_worker.qwen_video")

# ---------------------------------------------------------------------------
# Profiles
# ---------------------------------------------------------------------------

PROFILE_QWEN35_VIDEO = "qwen35-video"
PROFILE_LEGACY_IMAGES = "legacy-images"
PROFILES = (PROFILE_QWEN35_VIDEO, PROFILE_LEGACY_IMAGES)

# Version stamped into logs so a persisted description can be tied to the
# request recipe that produced it. Bump on any change that can alter outputs.
REQUEST_RECIPE = "qwen35-video/v1"

# ---------------------------------------------------------------------------
# Output contract
# ---------------------------------------------------------------------------

# qualification notes, section 3: single-line JSON, the prompt's own contract. Excludes
# '"', backslash and newline inside description, so quoted text gets paraphrased.
INTERACTION_REGEX = (
    r'\{"description": "[^"\\\n]+", "interaction_evidence": "(none|ambiguous|direct)", '
    r'"interaction_likelihood": (0(\.[0-9]{1,2})?|1(\.00?)?)\}'
)

# Shortened guide without interaction_likelihood. UNMEASURED: every measured run
# used INTERACTION_REGEX. Behind DESCRIBE_QWEN_GUIDE=no-likelihood (default off)
# until a parity re-run on the 39 cases; the likelihood then comes only from the
# logprobs (p(direct)), so logprobs are mandatory with it.
INTERACTION_REGEX_NO_LIKELIHOOD = (
    r'\{"description": "[^"\\\n]+", "interaction_evidence": "(none|ambiguous|direct)"\}'
)
GUIDE_FULL = "full"
GUIDE_NO_LIKELIHOOD = "no-likelihood"

OBJECT_NOUN_PHRASE = "the parked motorcycle"

# ---------------------------------------------------------------------------
# Config (env, read at call time so tests and operators can override)
# ---------------------------------------------------------------------------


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


def _env_str(key: str, default: str) -> str:
    return os.environ.get(key) or default


@dataclass(frozen=True)
class QwenVideoConfig:
    """Tunables for the qualified request. Defaults are the qualified values."""
    # Frames per video. 8 was qualified (36/39, 0 false direct). 16 with the
    # regex guide catches both cover removals that 8 misses on the golden set,
    # but has not been run on production windows; so it is an explicit opt-in.
    frames: int = 8
    # Hard ceiling. The engine profile caps one video at 14 tubelets (28
    # frames) and input 2048 tokens; 16 frames at ~90-130 tokens per tubelet is
    # the largest shape that has been measured.
    frames_max: int = 16
    # 0 (default) = fixed `frames`. >0 = about one frame per this many seconds of sampled
    # window, rounded to an even count, clamped to [4, frames]. The review
    # suggests 1.2-1.5 s; `frames` then acts as the cap.
    frame_spacing_s: float = 0.0
    # Only used by policy "auto": windows up to this long are sampled uniformly
    # (the golden set was 9-33 s), longer ones use the decision-centred
    # window.
    window_max_s: float = 33.0
    # uniform = the whole alert clip window, whatever its length (what was
    # qualified). centred and auto (centred only above window_max_s) are opt-in.
    window_policy: str = "uniform"       # uniform | auto | centred
    window_min_s: float = 4.0
    # Seconds between the BIKE_GONE transition (last present) and the alert.
    # Matches presence.BikeAbsenceWindow in the notifier.
    gone_absence_window_s: float = 60.0
    # Upper bound on the MediaMTX early start (clip begins at the previous IDR,
    # up to about one GOP before the requested start). Larger estimates are
    # clamped and logged.
    max_lead_in_s: float = 4.0
    jpeg_quality: int = 95
    frame_dir: str = "/tmp/describe-frames"
    # Visual token budget. The qualified crop was ~320x288 = 90 tokens/tubelet.
    max_tokens_per_tubelet: int = 128
    max_input_tokens: int = 2048
    text_token_reserve: int = 450       # layout + prompt + template, measured ~340
    # Crop.
    # "zone" is the qualified crop: bound of motorcycle_zone +
    # motorcycle_buffer_zone. "bike_box" crops to the detector's box union and
    # is on the lead's requalification list (item 1), so it is opt-in.
    crop_source: str = "zone"            # zone | bike_box
    # Per side, fraction of the box: 1.3x per dimension, as register.py
    # (PAD = 0.15) and build_video.py cut the qualified crops.
    crop_pad: float = 0.15
    min_box_frames: int = 3             # detector frames behind the union
    min_box_px: int = 32
    max_box_frame_fraction: float = 0.5  # union area / frame area
    zone_margin: float = 0.5            # allowed overshoot past the zone bound, fraction of zone size
    zone_max_area_ratio: float = 4.0    # union area / zone area
    fallback_box: Optional[tuple[float, float, float, float]] = None  # x1,y1,x2,y2 px, optional
    # Verdict confidence from token logprobs (review action 4, RESULTS.md
    # 20261103T1838Z-confidence). top_logprobs 10 matches the measured runs.
    logprobs: bool = True
    top_logprobs: int = 10
    min_allowed_mass: float = 0.5      # grammar-allowed top-k mass below this fails closed
    guide: str = GUIDE_FULL
    # Escalation: 8 frames first; if esc_low <= p(direct) <
    # esc_high re-run at escalation_frames over the SAME window and AVERAGE the
    # two p(direct). Any lower edge from 0.002 to 0.01 scored the same 38/39.
    # RE-FIT REQUIRED: direct_threshold, uncertain_low/high and esc_low/high were
    # fit on the same 39 golden cases. Re-fit them on the production-window dev
    # split, and separately for night/IR, before trusting them. Long production
    # windows will escalate more often than the 22 s golden windows.
    escalation: bool = True
    escalation_frames: int = 16
    esc_low: float = 0.002
    esc_high: float = 0.5
    direct_threshold: float = 0.5       # final direct iff mean p(direct) >= this
    uncertain_low: float = 0.1          # "uncertain" iff low < mean p(direct) < high
    uncertain_high: float = 0.9
    # Sampling / output.
    verdict_max_tokens: int = 96
    prose_max_tokens: int = 160
    seed: int = 42                      # only sent if a nonzero temperature is configured
    temperature: float = 0.0


def _parse_box_env(raw: str) -> Optional[tuple[float, float, float, float]]:
    try:
        parts = [float(p) for p in raw.split(",")]
    except ValueError:
        return None
    if len(parts) != 4 or not all(math.isfinite(p) for p in parts):
        return None
    if parts[2] <= parts[0] or parts[3] <= parts[1]:
        return None
    return (parts[0], parts[1], parts[2], parts[3])


def load_config() -> QwenVideoConfig:
    d = QwenVideoConfig()
    frames_max = max(2, min(_env_int("DESCRIBE_QWEN_FRAMES_MAX", d.frames_max), 24))
    frames = _env_int("DESCRIBE_QWEN_FRAMES", d.frames)
    frames = max(2, min(frames, frames_max))
    frames -= frames % 2  # tubelets pair frames (2k, 2k+1)
    policy = _env_str("DESCRIBE_QWEN_WINDOW_POLICY", d.window_policy)
    if policy not in ("auto", "uniform", "centred"):
        log.warning("unknown DESCRIBE_QWEN_WINDOW_POLICY %r; using uniform", policy)
        policy = "uniform"
    crop_source = _env_str("DESCRIBE_CROP_SOURCE", d.crop_source)
    if crop_source not in ("zone", "bike_box"):
        log.warning("unknown DESCRIBE_CROP_SOURCE %r; using zone", crop_source)
        crop_source = "zone"
    guide = _env_str("DESCRIBE_QWEN_GUIDE", GUIDE_FULL)
    if guide not in (GUIDE_FULL, GUIDE_NO_LIKELIHOOD):
        log.warning("unknown DESCRIBE_QWEN_GUIDE %r; using %s", guide, GUIDE_FULL)
        guide = GUIDE_FULL
    return QwenVideoConfig(
        frames=frames,
        frames_max=frames_max,
        frame_spacing_s=max(0.0, _env_float("DESCRIBE_QWEN_FRAME_SPACING_S", d.frame_spacing_s)),
        window_max_s=max(1.0, _env_float("DESCRIBE_QWEN_WINDOW_MAX_S", d.window_max_s)),
        window_policy=policy,
        window_min_s=max(1.0, _env_float("DESCRIBE_QWEN_WINDOW_MIN_S", d.window_min_s)),
        gone_absence_window_s=max(0.0, _env_float(
            "DESCRIBE_GONE_ABSENCE_WINDOW_S", d.gone_absence_window_s)),
        max_lead_in_s=max(0.0, _env_float("DESCRIBE_MAX_LEAD_IN_S", d.max_lead_in_s)),
        jpeg_quality=max(1, min(100, _env_int("DESCRIBE_QWEN_JPEG_QUALITY", d.jpeg_quality))),
        frame_dir=_env_str("DESCRIBE_FRAME_DIR", d.frame_dir),
        max_tokens_per_tubelet=max(
            4, _env_int("DESCRIBE_QWEN_MAX_TOKENS_PER_TUBELET", d.max_tokens_per_tubelet)),
        max_input_tokens=max(256, _env_int("DESCRIBE_QWEN_MAX_INPUT_TOKENS", d.max_input_tokens)),
        text_token_reserve=d.text_token_reserve,
        crop_source=crop_source,
        crop_pad=min(1.0, max(0.0, _env_float("DESCRIBE_CROP_PAD", d.crop_pad))),
        min_box_frames=max(1, _env_int("DESCRIBE_CROP_MIN_BOX_FRAMES", d.min_box_frames)),
        min_box_px=d.min_box_px,
        max_box_frame_fraction=d.max_box_frame_fraction,
        zone_margin=d.zone_margin,
        zone_max_area_ratio=d.zone_max_area_ratio,
        fallback_box=_parse_box_env(os.environ.get("DESCRIBE_CROP_FALLBACK_BOX", "")),
        logprobs=_env_str("DESCRIBE_QWEN_LOGPROBS", "1").lower() not in ("0", "false", "no"),
        top_logprobs=max(1, min(20, _env_int("DESCRIBE_QWEN_TOP_LOGPROBS", d.top_logprobs))),
        min_allowed_mass=_env_float("DESCRIBE_QWEN_MIN_ALLOWED_MASS", d.min_allowed_mass),
        guide=guide,
        escalation=_env_str("DESCRIBE_QWEN_ESCALATION", "1").lower() not in ("0", "false", "no"),
        escalation_frames=max(2, min(frames_max, _env_int("DESCRIBE_QWEN_ESCALATION_FRAMES",
                                                          d.escalation_frames))) // 2 * 2,
        esc_low=_env_float("DESCRIBE_QWEN_ESC_LOW", d.esc_low),
        esc_high=_env_float("DESCRIBE_QWEN_ESC_HIGH", d.esc_high),
        direct_threshold=_env_float("DESCRIBE_QWEN_DIRECT_THRESHOLD", d.direct_threshold),
        uncertain_low=_env_float("DESCRIBE_QWEN_UNCERTAIN_LOW", d.uncertain_low),
        uncertain_high=_env_float("DESCRIBE_QWEN_UNCERTAIN_HIGH", d.uncertain_high),
        verdict_max_tokens=max(16, _env_int("DESCRIBE_QWEN_VERDICT_MAX_TOKENS", d.verdict_max_tokens)),
        prose_max_tokens=max(16, _env_int("DESCRIBE_QWEN_PROSE_MAX_TOKENS", d.prose_max_tokens)),
        seed=_env_int("DESCRIBE_SEED", d.seed),
        temperature=max(0.0, _env_float("DESCRIBE_QWEN_TEMPERATURE", d.temperature)),
    )


# ---------------------------------------------------------------------------
# Prompts
# ---------------------------------------------------------------------------

# Request kinds. Interaction covers interaction_observed and person_at_bike
# (see the PR for why person_at_bike is routed here); gone is the departure
# prose.
KIND_INTERACTION = "interaction"
KIND_GONE = "gone"

# Generic prompt file per kind (prompts/<name>.md).
GENERIC_PROMPT_NAME = {KIND_INTERACTION: "interaction-generic", KIND_GONE: "gone-generic"}

# The video wording the request was qualified with.
_VIDEO_SUBS = (
    ("You are reviewing time-ordered frames from a fixed security camera.",
     "You are reviewing a time-ordered video clip from a fixed security camera."),
    ("decide only from what the frames show.", "decide only from what the clip shows."),
    ("the first frame, by its number and time, in which it is missing;",
     "the first time in the clip, in seconds from the clip start, at which it is missing;"),
    ("using the frame times.", "using the clip timestamps."),
    ("as far as the frames show", "as far as the clip shows"),
    ("describe only what the frames show.", "describe only what the clip shows."),
)


def videoize(text: str) -> str:
    for old, new in _VIDEO_SUBS:
        text = text.replace(old, new)
    return text


def prompt_body_for_video(generic_prompt: str) -> str:
    """Generic prompt body -> the qualified video wording."""
    out = videoize(generic_prompt.replace("{object}", OBJECT_NOUN_PHRASE))
    # The same guard build_video.py asserts: no frame-based wording left behind.
    if "frames show" in out or "frame times" in out or "by its number" in out:
        raise ValueError("generic prompt still carries frame-based wording after videoize()")
    return out


def layout_paragraph(n_frames: int, duration_s: float, cropped: bool) -> str:
    what = ("cropped to a close-up of the camera view around the usual place of the parked motorcycle"
            if cropped else
            "showing the full camera view; the usual place of the parked motorcycle is a small "
            "part of the view")
    return (f"The input is one short video clip from a fixed security camera: {n_frames} frames sampled "
            f"evenly over about {duration_s:.0f} seconds, {what}. The clip is in time order; the "
            f"timestamps in it are seconds from the clip start.\n\n")


# ---------------------------------------------------------------------------
# Time windows and frame sampling
# ---------------------------------------------------------------------------

# decision-centred windows: (seconds before, seconds after) the
# decision instant. Gone is centred on the ABSENT edge, ten seconds each side.
DECISION_WINDOW_S = {
    "interaction_observed": (10.0, 5.0),
    "person_at_bike": (15.0, 1.0),
    "gone": (10.0, 10.0),
}


def parse_ts(value) -> Optional[datetime]:
    if not isinstance(value, str) or not value:
        return None
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    if parsed.tzinfo is None:
        return None
    return parsed.astimezone(timezone.utc)


@dataclass(frozen=True)
class WindowChoice:
    start: datetime
    end: datetime
    policy: str       # "uniform" | "centred"
    reason: str

    @property
    def duration_s(self) -> float:
        return (self.end - self.start).total_seconds()


def select_window(alert: str, at: Optional[datetime], t1: Optional[datetime],
                  t2: Optional[datetime], cfg: QwenVideoConfig) -> Optional[WindowChoice]:
    """Pick the part of the alert's clip window to sample.

    alert is "interaction_observed" | "person_at_bike" | "gone". Short windows
    (<= window_max_s, the length the golden set was qualified on) are sampled
    uniformly. Longer ones (production interaction windows have a median of
    54 s) use the decision-centred window so frame density stays near
    what was qualified instead of spreading 8 frames over a minute.

    Returns None when no usable window can be derived.
    """
    before_after = DECISION_WINDOW_S.get(alert)
    if t1 is None and at is not None and before_after:
        t1 = at - timedelta(seconds=before_after[0])
    if t2 is None and at is not None and before_after:
        t2 = at + timedelta(seconds=before_after[1])
    if t1 is None or t2 is None or not t2 > t1:
        return None

    def uniform(reason: str) -> WindowChoice:
        return WindowChoice(t1, t2, "uniform", reason)

    total = (t2 - t1).total_seconds()
    policy = cfg.window_policy
    if policy == "uniform" or (policy == "auto" and total <= cfg.window_max_s):
        return uniform("window %.1fs sampled uniformly" % total)
    if not before_after or at is None:
        return uniform("no decision instant for %s; uniform over %.1fs" % (alert, total))

    instant = at
    if alert == "gone":
        instant = at - timedelta(seconds=cfg.gone_absence_window_s)
    start = max(t1, instant - timedelta(seconds=before_after[0]))
    end = min(t2, instant + timedelta(seconds=before_after[1]))
    if (end - start).total_seconds() < cfg.window_min_s:
        return uniform("decision window too short (%.1fs); uniform over %.1fs"
                       % ((end - start).total_seconds(), total))
    return WindowChoice(start, end, "centred",
                        "decision-centred %.1fs of a %.1fs window" % ((end - start).total_seconds(), total))


def frame_count(window_s: float, cfg: QwenVideoConfig) -> int:
    """Number of frames for a sampled window. Always even (tubelet pairs)."""
    cap = cfg.frames
    if cfg.frame_spacing_s <= 0 or window_s <= 0:
        return cap
    n = int(round(window_s / cfg.frame_spacing_s))
    n -= n % 2
    return max(4, min(n, cap)) if cap >= 4 else cap


def frame_offsets(window_s: float, n: int) -> list[float]:
    """qualification notes, section 4: t_i = (i + 0.5) * D / n, seconds from the window start."""
    return [(i + 0.5) * window_s / n for i in range(n)]


def fps_from_offsets(offsets: list[float]) -> float:
    """fps from the actual frame spacing: n frames over D seconds -> n / D."""
    if len(offsets) < 2:
        raise ValueError("need at least two frames")
    spacing = (offsets[-1] - offsets[0]) / (len(offsets) - 1)
    if spacing <= 0:
        raise ValueError("frame offsets must increase")
    return 1.0 / spacing


# ---------------------------------------------------------------------------
# Real display PTS: clip timeline and sample placement
# ---------------------------------------------------------------------------
#
# MediaMTX starts a clip at the previous IDR, so its first displayed frame can
# come up to about a GOP BEFORE the requested start. Nominal offsets from the
# clip start would then land in the lead-in. Convention (eval/description/v1/
# media.py): the first displayed frame's PTS is the origin, frame
# times are `origin_utc + pts - pts0`, and PTS comes from ffprobe
# best_effort_timestamp_time as exact integer nanoseconds.

MAX_PTS_FRAMES = 20000


def parse_display_pts(payload: dict) -> list[int]:
    """ffprobe frame list -> display PTS in integer nanoseconds (eval convention).

    Fails closed (ValueError) on missing, negative, decreasing or sub-nanosecond
    values, mirroring eval/description/v1/media.py parse_ffprobe_frames.
    """
    from decimal import Decimal, InvalidOperation
    frames = payload.get("frames") if isinstance(payload, dict) else None
    if not isinstance(frames, list) or not frames or len(frames) > MAX_PTS_FRAMES:
        raise ValueError("ffprobe returned no usable video frames")
    out: list[int] = []
    for ordinal, frame in enumerate(frames):
        raw = frame.get("best_effort_timestamp_time") if isinstance(frame, dict) else None
        try:
            exact = Decimal(str(raw)) * Decimal(1_000_000_000)
            if not exact.is_finite() or exact != exact.to_integral_value():
                raise ValueError(f"frame {ordinal} PTS is not integer nanoseconds")
            ns = int(exact)
        except (InvalidOperation, TypeError, ValueError) as exc:
            raise ValueError(f"frame {ordinal} has no exact PTS") from exc
        if ns < 0 or (out and ns < out[-1]):
            raise ValueError(f"frame {ordinal} PTS is negative or decreasing")
        out.append(ns)
    return out


def probe_display_pts(clip: Path) -> Optional[list[int]]:
    ffprobe = shutil.which("ffprobe")
    if not ffprobe:
        return None
    try:
        out = subprocess.check_output(
            [ffprobe, "-v", "error", "-select_streams", "v:0",
             "-show_entries", "frame=best_effort_timestamp_time", "-of", "json", str(clip)],
            text=True, timeout=60)
        return parse_display_pts(json.loads(out))
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        log.warning("display PTS inventory failed for %s: %s", clip.name, exc)
        return None


@dataclass(frozen=True)
class ClipTimeline:
    """Real display timeline of a delivered clip."""
    pts_ns: list[int]
    origin: datetime          # UTC of the first displayed frame (estimated)
    lead_in_s: float          # origin is this long before the requested start
    span_s: float             # first displayed frame to the end of the last one

    @property
    def end(self) -> datetime:
        return self.origin + timedelta(seconds=self.span_s)


def build_timeline(pts_ns: list[int], requested_start: datetime, requested_s: float,
                   cfg: QwenVideoConfig) -> Optional[ClipTimeline]:
    """Place the delivered clip on the UTC axis.

    The first displayed frame is the origin. Its UTC is not carried by the file,
    so it is estimated as `requested_start - lead_in`, with the lead-in being how
    much longer the real display span is than the requested duration (the clip
    ends where the request ends and begins at the previous IDR). The estimate is
    clamped to [0, max_lead_in_s]. An independent proof of the origin from
    MediaMTX segment metadata is still missing; this is the stand-in.
    """
    if len(pts_ns) < 2:
        return None
    gaps = sorted(b - a for a, b in zip(pts_ns, pts_ns[1:]) if b > a)
    if not gaps:
        return None
    frame_s = gaps[len(gaps) // 2] / 1e9
    span_s = (pts_ns[-1] - pts_ns[0]) / 1e9 + frame_s
    lead_in = span_s - requested_s
    if lead_in > cfg.max_lead_in_s:
        log.warning("estimated clip lead-in %.2fs exceeds %.2fs; clamping", lead_in, cfg.max_lead_in_s)
    lead_in = min(max(0.0, lead_in), cfg.max_lead_in_s)
    return ClipTimeline(list(pts_ns), requested_start - timedelta(seconds=lead_in), lead_in, span_s)


def usable_span(timeline: ClipTimeline, start: datetime, end: datetime) -> Optional[tuple[datetime, datetime]]:
    """The part of [start, end] the delivered clip actually covers."""
    a, b = max(start, timeline.origin), min(end, timeline.end)
    return (a, b) if (b - a).total_seconds() > 0 else None


@dataclass(frozen=True)
class SamplePlan:
    offsets_s: list[float]    # seconds after the first displayed frame (what ffmpeg -ss takes)
    pts_ns: list[int]         # real PTS of the chosen frames
    utc: list[datetime]       # UTC of the chosen frames
    window_s: float           # usable window length the samples were spread over
    fps: float                # from the real spacing of the chosen frames


def plan_samples(timeline: ClipTimeline, start: datetime, end: datetime, n: int) -> Optional[SamplePlan]:
    """Uniform midpoints of the usable window, snapped to real displayed frames."""
    import bisect
    span = usable_span(timeline, start, end)
    if span is None or n < 2:
        return None
    a, b = span
    window_s = (b - a).total_seconds()
    pts0 = timeline.pts_ns[0]
    chosen: list[int] = []
    for i in range(n):
        t = a + timedelta(seconds=(i + 0.5) * window_s / n)
        target = pts0 + int(round((t - timeline.origin).total_seconds() * 1e9))
        j = bisect.bisect_left(timeline.pts_ns, target)
        if j > 0 and (j == len(timeline.pts_ns)
                      or target - timeline.pts_ns[j - 1] <= timeline.pts_ns[j] - target):
            j -= 1
        chosen.append(timeline.pts_ns[min(j, len(timeline.pts_ns) - 1)])
    if any(y <= x for x, y in zip(chosen, chosen[1:])):
        return None   # clip frame rate too low for this many distinct frames
    offsets = [(p - pts0) / 1e9 for p in chosen]
    return SamplePlan(
        offsets, chosen, [timeline.origin + timedelta(seconds=o) for o in offsets],
        window_s, fps_from_offsets(offsets),
    )


# ---------------------------------------------------------------------------
# Crop
# ---------------------------------------------------------------------------

BIKE_BOX_SCHEMA = "swift-edge-vision.bike-box-union/v1"
BIKE_BOX_KEY = "clip.bike_box"
CROP_ZONE_SCHEMA = "swift-edge-vision.crop-zone/v1"
CROP_ZONE_KEY = "clip.crop_zone"

CROP_REGISTERED_ZONE = "registered_zone"
CROP_BIKE_BOX = "bike_box_union"
CROP_ZONE_BOUNDS = "zone_bounds"
CROP_CONFIGURED = "configured_box"
CROP_FULL_FRAME = "full_frame"


@dataclass(frozen=True)
class CropDecision:
    box: Optional[tuple[int, int, int, int]]  # x1, y1, x2, y2 in frame px; None = full frame
    source: str
    reason: Optional[str]                     # why the primary source was not used

    @property
    def cropped(self) -> bool:
        return self.box is not None


def _finite_box(value) -> Optional[tuple[float, float, float, float]]:
    if (not isinstance(value, list) or len(value) != 4
            or not all(isinstance(v, (int, float)) and not isinstance(v, bool)
                       and math.isfinite(v) for v in value)):
        return None
    x1, y1, x2, y2 = (float(v) for v in value)
    if x2 <= x1 or y2 <= y1:
        return None
    return (x1, y1, x2, y2)


def parse_bike_box(meta: dict) -> tuple[Optional[dict], Optional[str]]:
    """Strictly parse the notifier's clip.bike_box stamp. Returns (stamp, reason)."""
    raw = meta.get(BIKE_BOX_KEY)
    if raw is None or raw == "":
        return None, "no_bike_box_stamp"
    if not isinstance(raw, str) or len(raw) > 2048:
        return None, "bike_box_malformed"
    try:
        data = json.loads(raw)
    except ValueError:
        return None, "bike_box_malformed"
    if not isinstance(data, dict) or data.get("schema") != BIKE_BOX_SCHEMA:
        return None, "bike_box_malformed"
    box = _finite_box(data.get("box"))
    frames = data.get("frames")
    frame = data.get("frame")
    if (box is None or isinstance(frames, bool) or not isinstance(frames, int) or frames < 1
            or not isinstance(frame, list) or len(frame) != 2
            or not all(isinstance(v, int) and not isinstance(v, bool) and v > 0 for v in frame)):
        return None, "bike_box_malformed"
    zone = data.get("zone")
    zone_box = _finite_box(zone) if zone is not None else None
    if zone is not None and zone_box is None:
        return None, "bike_box_malformed"
    return {"box": box, "frames": frames, "frame": (frame[0], frame[1]), "zone": zone_box}, None


def parse_crop_zone(meta: dict) -> tuple[Optional[dict], Optional[str]]:
    """Strictly parse the notifier's clip.crop_zone stamp. Returns (stamp, reason)."""
    raw = meta.get(CROP_ZONE_KEY)
    if raw is None or raw == "":
        return None, "no_crop_zone_stamp"
    if not isinstance(raw, str) or len(raw) > 1024:
        return None, "crop_zone_malformed"
    try:
        data = json.loads(raw)
    except ValueError:
        return None, "crop_zone_malformed"
    if not isinstance(data, dict) or data.get("schema") != CROP_ZONE_SCHEMA:
        return None, "crop_zone_malformed"
    box = _finite_box(data.get("box"))
    frame = data.get("frame")
    if (box is None or not isinstance(frame, list) or len(frame) != 2
            or not all(isinstance(v, int) and not isinstance(v, bool) and v > 0 for v in frame)):
        return None, "crop_zone_malformed"
    return {"box": box, "frame": (frame[0], frame[1])}, None


def _pad_and_align(box: tuple[float, float, float, float], pad: float,
                   frame_w: int, frame_h: int) -> Optional[tuple[int, int, int, int]]:
    """Pad per side by `pad` of the box size, clamp to the frame, even-align."""
    x1, y1, x2, y2 = box
    w, h = x2 - x1, y2 - y1
    x1, x2 = max(0.0, x1 - pad * w), min(float(frame_w), x2 + pad * w)
    y1, y2 = max(0.0, y1 - pad * h), min(float(frame_h), y2 + pad * h)
    ix1, iy1 = int(math.floor(x1)) & ~1, int(math.floor(y1)) & ~1
    ix2 = min(frame_w, (int(math.ceil(x2)) + 1) & ~1)
    iy2 = min(frame_h, (int(math.ceil(y2)) + 1) & ~1)
    if ix2 - ix1 < 32 or iy2 - iy1 < 32:
        return None
    return (ix1, iy1, ix2, iy2)


def _sanity(stamp: dict, frame_w: int, frame_h: int, cfg: QwenVideoConfig) -> Optional[str]:
    """Return a reason string if the stamped union box is not trustworthy."""
    if stamp["frame"] != (frame_w, frame_h):
        return "frame_size_mismatch"
    if stamp["frames"] < cfg.min_box_frames:
        return "bike_box_too_few_frames"
    x1, y1, x2, y2 = stamp["box"]
    w, h = x2 - x1, y2 - y1
    if x1 < -1 or y1 < -1 or x2 > frame_w + 1 or y2 > frame_h + 1:
        return "bike_box_outside_frame"
    if w < cfg.min_box_px or h < cfg.min_box_px:
        return "bike_box_too_small"
    if (w * h) / float(frame_w * frame_h) > cfg.max_box_frame_fraction:
        return "bike_box_too_large"
    zone = stamp["zone"]
    if zone is not None:
        zx1, zy1, zx2, zy2 = zone
        zw, zh = zx2 - zx1, zy2 - zy1
        cx, cy = (x1 + x2) / 2.0, (y1 + y2) / 2.0
        if (cx < zx1 - cfg.zone_margin * zw or cx > zx2 + cfg.zone_margin * zw
                or cy < zy1 - cfg.zone_margin * zh or cy > zy2 + cfg.zone_margin * zh):
            return "bike_box_outside_zone"
        if zw > 0 and zh > 0 and (w * h) / (zw * zh) > cfg.zone_max_area_ratio:
            return "bike_box_too_large_for_zone"
    return None


def decide_crop(meta: dict, frame_w: int, frame_h: int, cfg: QwenVideoConfig,
                event_id: str = "?") -> CropDecision:
    """Crop for one event, by cfg.crop_source.

    zone (default, qualified): the stamped bike + buffer zone bound, +crop_pad
    per side. Without a usable stamp it logs the reason and continues with the
    bike-box chain below.
    """
    if cfg.crop_source == "zone":
        stamp, reason = parse_crop_zone(meta)
        if stamp is not None:
            if stamp["frame"] != (frame_w, frame_h):
                reason = "frame_size_mismatch"
            else:
                box = _pad_and_align(stamp["box"], cfg.crop_pad, frame_w, frame_h)
                if box is not None:
                    return CropDecision(box, CROP_REGISTERED_ZONE, None)
                reason = "crop_zone_too_small"
        log.warning("event %s: zone crop unavailable (%s); trying the bike box", event_id, reason)
        d = _decide_bike_box_crop(meta, frame_w, frame_h, cfg, event_id)
        return CropDecision(d.box, d.source, reason if d.reason is None else reason + "," + d.reason)
    return _decide_bike_box_crop(meta, frame_w, frame_h, cfg, event_id)


def _decide_bike_box_crop(meta: dict, frame_w: int, frame_h: int, cfg: QwenVideoConfig,
                          event_id: str = "?") -> CropDecision:
    """Crop for one event, with a logged reason whenever the primary source fails.

    Primary: the notifier's union of the detector's motorcycle boxes over the
    event window (raw camera pixels), +crop_pad per side, after the sanity and
    zone-containment checks. Fallbacks, in order: the stamped zone bound
    (the stale static crop, used only when no trustworthy box exists), an
    operator-configured box, the full frame. The source is returned so the
    caller can record it.
    """
    stamp, reason = parse_bike_box(meta)
    if stamp is not None:
        reason = _sanity(stamp, frame_w, frame_h, cfg)
        if reason is None:
            box = _pad_and_align(stamp["box"], cfg.crop_pad, frame_w, frame_h)
            if box is not None:
                return CropDecision(box, CROP_BIKE_BOX, None)
            reason = "bike_box_too_small"

    log.warning("event %s: bike-box crop unavailable (%s); falling back", event_id, reason)
    if stamp is not None and stamp["zone"] is not None and stamp["frame"] == (frame_w, frame_h):
        zbox = _pad_and_align(stamp["zone"], cfg.crop_pad, frame_w, frame_h)
        if zbox is not None:
            return CropDecision(zbox, CROP_ZONE_BOUNDS, reason)
    if cfg.fallback_box is not None:
        fbox = _pad_and_align(cfg.fallback_box, 0.0, frame_w, frame_h)
        if fbox is not None:
            return CropDecision(fbox, CROP_CONFIGURED, reason)
    return CropDecision(None, CROP_FULL_FRAME, reason)


def grid_size(w: int, h: int, n_tubelets: int, cfg: QwenVideoConfig) -> tuple[int, int]:
    """Resize target on the 32-px grid, within the visual token budget.

    The qualified geometry is the crop at native resolution, each side rounded
    to the nearest multiple of 32 (at least 32), about 320x288 = 90 tokens per
    tubelet. A crop that would exceed the per-tubelet budget (or the engine's
    input length with all tubelets) is first scaled down, aspect preserved.
    """
    budget = min(cfg.max_tokens_per_tubelet,
                 max(1, (cfg.max_input_tokens - cfg.text_token_reserve) // max(1, n_tubelets)))
    gw, gh = max(32, round(w / 32) * 32), max(32, round(h / 32) * 32)
    scale = 1.0
    while (gw // 32) * (gh // 32) > budget and scale > 0.05:
        scale *= 0.95
        gw = max(32, round(w * scale / 32) * 32)
        gh = max(32, round(h * scale / 32) * 32)
    return gw, gh


# ---------------------------------------------------------------------------
# Frame extraction
# ---------------------------------------------------------------------------


def probe_frame_size(clip: Path) -> Optional[tuple[int, int]]:
    ffprobe = shutil.which("ffprobe")
    if not ffprobe:
        return None
    try:
        out = subprocess.check_output(
            [ffprobe, "-v", "error", "-select_streams", "v:0",
             "-show_entries", "stream=width,height", "-of", "json", str(clip)],
            text=True, timeout=15)
        stream = json.loads(out)["streams"][0]
        w, h = int(stream["width"]), int(stream["height"])
    except (OSError, ValueError, KeyError, IndexError, subprocess.SubprocessError):
        return None
    return (w, h) if w > 0 and h > 0 else None


def _ffmpeg_frame_png(ffmpeg: str, clip: Path, t: float) -> Optional[bytes]:
    """One frame at t seconds as PNG bytes. Accurate seek (-ss before -i)."""
    for pre in (True, False):
        args = [ffmpeg, "-hide_banner", "-loglevel", "error", "-y"]
        args += (["-ss", f"{t:.3f}", "-i", str(clip)] if pre
                 else ["-i", str(clip), "-ss", f"{t:.3f}"])
        args += ["-frames:v", "1", "-f", "image2pipe", "-c:v", "png", "-"]
        try:
            res = subprocess.run(args, check=True, capture_output=True, timeout=30)
        except (OSError, subprocess.SubprocessError) as exc:
            log.warning("ffmpeg frame at %.3fs failed: %s", t, exc)
            continue
        if res.stdout:
            return res.stdout
    return None


@dataclass(frozen=True)
class ExtractedVideo:
    frames: list[Path]
    size: tuple[int, int]
    offsets: list[float]       # seconds from the clip start
    fps: float
    tokens: int               # video tokens: tubelets * grid cells


def extract_video_frames(clip: Path, offsets: list[float], crop: CropDecision,
                         out_dir: Path, cfg: QwenVideoConfig,
                         extract: Callable[[str, Path, float], Optional[bytes]] = _ffmpeg_frame_png,
                         ) -> Optional[ExtractedVideo]:
    """Seek, crop, resize to the 32-px grid and save JPEG frames; all the same size."""
    ffmpeg = shutil.which("ffmpeg") or "ffmpeg"
    from PIL import Image  # Pillow ships in the image (python3-pil)
    out_dir.mkdir(parents=True, exist_ok=True)
    n = len(offsets)
    target: Optional[tuple[int, int]] = None
    paths: list[Path] = []
    for i, t in enumerate(offsets):
        png = extract(ffmpeg, clip, t)
        if not png:
            log.warning("no frame at %.3fs", t)
            return None
        try:
            im = Image.open(io.BytesIO(png)).convert("RGB")
        except (OSError, ValueError) as exc:
            log.warning("undecodable frame at %.3fs: %s", t, exc)
            return None
        if crop.box is not None:
            im = im.crop(crop.box)
        if target is None:
            target = grid_size(im.size[0], im.size[1], n // 2, cfg)
        if im.size != target:
            im = im.resize(target, Image.LANCZOS)
        path = out_dir / f"f{i}.jpg"
        im.save(path, format="JPEG", quality=cfg.jpeg_quality)
        paths.append(path)
    assert target is not None
    tokens = (n // 2) * (target[0] // 32) * (target[1] // 32)
    return ExtractedVideo(paths, target, list(offsets), fps_from_offsets(offsets), tokens)


# ---------------------------------------------------------------------------
# Request
# ---------------------------------------------------------------------------


def build_video_request(*, model: str, frame_paths: list[str], fps: float, text: str,
                        kind: str, cfg: QwenVideoConfig, guided: bool = True) -> dict:
    """The qualified request.

    One user message; the video item first, then the text. No system message,
    no EVENT CONTEXT block. Greedy decoding (temperature 0, top_k 1); a nonzero
    configured temperature is always sent with an explicit seed, because an
    unseeded request samples with a fixed seed and Philox offset 0 at every
    step (upstream TensorRT-Edge-LLM issue 211).
    """
    if kind not in (KIND_INTERACTION, KIND_GONE):
        raise ValueError(f"unknown request kind {kind!r}")
    body: dict = {
        "model": model,
        "messages": [{"role": "user", "content": [
            {"type": "video", "frames": list(frame_paths), "fps": fps},
            {"type": "text", "text": text},
        ]}],
        "temperature": cfg.temperature,
        "top_k": 1,
        "top_p": 1.0,
        "max_tokens": cfg.verdict_max_tokens if kind == KIND_INTERACTION else cfg.prose_max_tokens,
        "chat_template_kwargs": {"enable_thinking": False},
        "stream": False,
    }
    if cfg.temperature > 0:
        body["seed"] = cfg.seed
    if kind == KIND_INTERACTION and guided:
        body["guided_decoding"] = {"regex": interaction_regex(cfg)}
        if cfg.logprobs:
            # Post-mask logprobs: at the verdict token only grammar-allowed
            # options carry mass (RESULTS.md, "Logprobs after the grammar mask").
            body["logprobs"] = True
            body["top_logprobs"] = cfg.top_logprobs
    return body


def interaction_regex(cfg: QwenVideoConfig) -> str:
    return INTERACTION_REGEX_NO_LIKELIHOOD if cfg.guide == GUIDE_NO_LIKELIHOOD else INTERACTION_REGEX


# ---------------------------------------------------------------------------
# Verdict confidence from logprobs, and 8 -> 16 frame escalation
# ---------------------------------------------------------------------------
#
# Facts-first output is NOT shipped: it scored 30/39 (8 frames) and 31/39 (16),
# with 2 false direct, against 36/39 and 0 false direct for the qualified
# guide (the confidence qualification results and
# analysis.txt, section 2). There is deliberately no hook for it.

VERDICT_OPTIONS = ("none", "ambiguous", "direct")
VERDICT_KEY = '"interaction_evidence": "'
MASKED_LOGPROB = -1e29     # the grammar mask writes -1e30; anything below is masked


@dataclass(frozen=True)
class VerdictProbs:
    """Normalised class probabilities at the interaction_evidence value token."""
    p: dict
    mass: float            # allowed top-k mass before normalising

    @property
    def p_direct(self) -> float:
        return self.p["direct"]


def parse_verdict_probs(envelope, min_mass: float = 0.0) -> tuple[Optional[VerdictProbs], Optional[str]]:
    """p(none/ambiguous/direct) from an OpenAI-style logprobs envelope.

    Mirrors the reference client used for qualification: walk logprobs.content until the accumulated text
    reaches `"interaction_evidence": "`; at the next token, each top_logprobs
    entry that is a prefix of exactly one `option"` (or starts with it) adds
    exp(logprob) to that option; entries at -1e30 (masked) are skipped; the
    result is normalised over the options.

    Returns (probs, None) or (None, reason). Never raises; every missing piece
    fails closed with a reason so the caller falls back to the generated verdict.
    """
    try:
        choices = envelope.get("choices") if isinstance(envelope, dict) else None
        lp = choices[0].get("logprobs") if choices else None
        content = lp.get("content") if isinstance(lp, dict) else None
    except (AttributeError, IndexError, TypeError):
        return None, "logprobs_missing"
    if not isinstance(content, list) or not content:
        return None, "logprobs_missing"
    tokens = [e.get("token") if isinstance(e, dict) else None for e in content]
    text = "".join(t for t in tokens if isinstance(t, str))
    pos = text.find(VERDICT_KEY)
    if pos < 0:
        return None, "verdict_key_missing"
    target = pos + len(VERDICT_KEY)
    seen = 0
    for entry, token in zip(content, tokens):
        if seen >= target:
            return _probs_from_top(entry, min_mass)
        seen += len(token) if isinstance(token, str) else 0
    return None, "verdict_token_missing"


def _probs_from_top(entry: dict, min_mass: float) -> tuple[Optional[VerdictProbs], Optional[str]]:
    top = entry.get("top_logprobs") if isinstance(entry, dict) else None
    if not isinstance(top, list) or not top:
        return None, "top_logprobs_missing"
    acc = dict.fromkeys(VERDICT_OPTIONS, 0.0)
    for item in top:
        tok = item.get("token") if isinstance(item, dict) else None
        lp = item.get("logprob") if isinstance(item, dict) else None
        if not isinstance(tok, str) or not tok or isinstance(lp, bool) \
                or not isinstance(lp, (int, float)) or not math.isfinite(lp) or lp < MASKED_LOGPROB:
            continue
        matches = [o for o in VERDICT_OPTIONS if (o + '"').startswith(tok) or tok.startswith(o + '"')]
        if len(matches) == 1:
            acc[matches[0]] += math.exp(lp)
    mass = sum(acc.values())
    if mass <= 0.0 or mass < min_mass:
        return None, "allowed_mass_too_low"
    return VerdictProbs({o: v / mass for o, v in acc.items()}, mass), None


def should_escalate(p_direct: float, alert: str, cfg: QwenVideoConfig) -> bool:
    """True iff esc_low <= p(direct) < esc_high.

    Only interaction_observed escalates: person_at_bike persists no verdict, so a
    second pass would cost GPU time for a logged number.
    """
    return (cfg.escalation and alert == "interaction_observed"
            and cfg.escalation_frames > cfg.frames
            and cfg.esc_low <= p_direct < cfg.esc_high)


@dataclass(frozen=True)
class VerdictAttempt:
    frames: int
    p_direct: Optional[float]      # None when the logprobs failed closed
    generated_evidence: str        # what the model wrote
    generated_likelihood: Optional[float]
    reason: Optional[str] = None   # why p_direct is None


@dataclass(frozen=True)
class FinalVerdict:
    evidence: str
    likelihood: float
    uncertain: bool
    source: str                    # "logprob" | "generated"
    attempts: tuple
    escalated: bool                # two p(direct) values were averaged
    frames: tuple = ()             # frame counts of the attempts that contributed a p(direct)

    @property
    def p_direct(self) -> Optional[float]:
        return self.likelihood if self.source == "logprob" else None

    @property
    def verdict_confidence(self) -> Optional[str]:
        if self.source != "logprob":
            return None
        return "uncertain" if self.uncertain else "confident"

    def verifier_fields(self) -> dict:
        """The additive verdict-confidence block for the notifier PATCH.

        Empty when the verdict fell back to the generated answer, so the notifier
        keeps its legacy likelihood-band status mapping for that result.
        """
        if self.source != "logprob":
            return {}
        return {
            "p_direct": self.likelihood,
            "escalated": self.escalated,
            "attempt_frames": list(self.frames),
            # p8, p16: persisted per event so the escalation band can be re-fit.
            "attempt_p_direct": [a.p_direct for a in self.attempts if a.p_direct is not None],
            "verdict_confidence": self.verdict_confidence,
        }


def final_verdict(attempts: list, cfg: QwenVideoConfig) -> FinalVerdict:
    """Combine attempts. p(direct) values are averaged; the escalated pass is
    never used alone (it was confidently wrong on one golden case).

    With no usable p(direct) in the first attempt it falls back to the generated
    verdict and likelihood.

    Re-fit required: the direct threshold (0.5), the uncertain band (0.1, 0.9) and
    the escalation band [0.002, 0.5) were fit on the same 39 golden cases. Re-fit
    them on the production-window dev split, and separately for night/IR.
    """
    first = attempts[0]
    usable = [a for a in attempts if a.p_direct is not None]
    if first.p_direct is None or not usable:
        like = first.generated_likelihood
        return FinalVerdict(first.generated_evidence, like if like is not None else
                            {"none": 0.0, "ambiguous": 0.5, "direct": 1.0}[first.generated_evidence],
                            False, "generated", tuple(attempts), False)
    mean = sum(a.p_direct for a in usable) / len(usable)
    if mean >= cfg.direct_threshold:
        evidence = "direct"
    else:
        evidence = "ambiguous" if first.generated_evidence == "ambiguous" else "none"
    return FinalVerdict(evidence, min(1.0, max(0.0, mean)), cfg.uncertain_low < mean < cfg.uncertain_high,
                        "logprob", tuple(attempts), len(usable) > 1, tuple(a.frames for a in usable))
