#!/bin/sh
set -eu

app_root=${DESCRIBE_APP_ROOT:-/app}
prompt_manifest="$app_root/prompts/required-files.txt"
prompt_root=${DESCRIBE_PROMPTS_DIR:-$app_root/prompts}

fail_empty() {
    # Emit one bounded, actionable line. The container must fail instead of
    # treating a truncated shell or Python file as a successful exit.
    printf '[describe] startup preflight failed: missing or empty %s\n' "$1" >&2
    exit 70
}

for required in \
    "$app_root/start-description.sh" \
    "$app_root/describe_worker.py" \
    "$app_root/qwen_video.py" \
    "$prompt_manifest"; do
    [ -s "$required" ] || fail_empty "$required"
done

while IFS= read -r prompt || [ -n "$prompt" ]; do
    [ -n "$prompt" ] || continue
    case "$prompt" in
        *[!A-Za-z0-9_.-]*)
            printf '[describe] startup preflight failed: invalid prompt manifest entry\n' >&2
            exit 70
            ;;
    esac
    [ -s "$prompt_root/$prompt" ] || fail_empty "$prompt_root/$prompt"
done <"$prompt_manifest"

exec /bin/sh "$app_root/start-description.sh"
