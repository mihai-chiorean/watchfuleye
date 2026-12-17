# Scene-registrar status fixtures

Status documents in the shape the scene registrar publishes: compact JSON,
sorted keys, timestamps as `2026-12-01T10:00:00+00:00`. The registrar itself
is not part of this repository yet.

They were written by hand for the notifier's tests; none is a capture from a
real deployment.

The `active_*` files use `"mode": "active"`, the value the notifier requires
before it pushes.

One incident, in order: `shadow_dry_run` (attempt 1, shadow), `active_failure`
(quick attempts used up, first failure push), `active_reminder` (daily repeat),
`active_fixed_open` (repaired, incident still open), `active_fixed_closed`
(incident closed). Then `active_refreshed_manual` and `active_not_needed`
(a second incident whose run found nothing to repair).
`active_failure_unknown_fields` adds fields the notifier must ignore.
