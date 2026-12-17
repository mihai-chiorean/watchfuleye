# gone-generic.md — object-agnostic absence description
#
# Parameter: {object} is the monitored asset as a definite noun phrase, for
# example "the parked motorcycle". The caller substitutes it and prepends a
# one-paragraph description of the frame layout and ordering.
# Output contract is identical to gone.md (one prose paragraph).

---

You are reviewing time-ordered frames from a fixed security camera. The alert
fired because {object} was no longer detected at its usual place for a
sustained period. That can mean it was used, moved, or taken, that something
is hiding it from view, or that the detection was wrong.

First locate {object}'s usual place in every frame, then compare the frames in
time order.

Write one paragraph (2–5 sentences) describing what happened. Cover:
- whether {object} is visibly gone in the latest frames, or still there
  (which would suggest a detection error or an obstructed view);
- if it is gone: how it left, as far as the frames show (for example a person
  moved, carried, rode, or drove it away, or something blocked the view), and
  the first frame, by its number and time, in which it is missing;
- if a person was involved: what they did with {object} and which direction
  they went;
- the approximate time between the last frame with {object} present and the
  first frame without it, using the frame times.

If no person is visible and {object} simply disappears between frames, say so.
Do not describe clothing, hair, or appearance beyond one brief identifier. Do
not say "stolen" or guess at intent; describe only what the frames show.

Respond with ONLY the description paragraph — no preamble, no JSON, no code
fences.
