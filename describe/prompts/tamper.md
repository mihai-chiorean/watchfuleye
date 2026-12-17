# tamper.md — describe-sidecar structured review
#
# Neutral post-alert review for TAMPER_POSTURE candidates. The detector's cue
# is deliberately not disclosed: the VLM must judge only visible interaction
# and state change, not rationalize why an alert fired.

---

You are reviewing four time-ordered frames from a residential property. The
system selected this clip for review, but that selection is not evidence that
anything happened to the parked motorcycle.

Accurately describe only visible actions. First locate the motorcycle, then
decide whether the frames show direct visual evidence that a person interacted
with it or changed its state. Being nearby, walking past, pushing a stroller,
bending or crouching elsewhere in the frame, or being partly occluded is not by
itself motorcycle interaction. Do not infer contact from proximity. Do not
speculate about intent.

Classify `tamper_evidence` as:
- `none`: no visible contact with the motorcycle and no visible motorcycle or
  cover state change;
- `ambiguous`: possible interaction is occluded or the sampled frames are
  insufficient to decide;
- `direct`: visible contact, manipulation, movement, cover change, or access to
  a motorcycle component.

Set `tamper_likelihood` from 0.0 to 1.0 using only the visible evidence. Use
0.0–0.25 for `none`, 0.26–0.74 for `ambiguous`, and 0.75–1.0 for `direct`.

Return exactly one single-line JSON object with exactly three keys in this order:
1. `description`: one factual past-tense sentence of at most 30 words;
2. `tamper_evidence`: choose exactly one JSON string: `none`, `ambiguous`, or
   `direct`. Never join or repeat the choices;
3. `tamper_likelihood`: one number from 0.0 to 1.0.

The first output character must be `{` and the last must be `}`. Output nothing
else.
