#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

make_fixture() {
    local root=$1
    mkdir -p "$root/prompts"
    printf '#!/bin/sh\nprintf "started\\n"\n' >"$root/start-description.sh"
    printf 'worker\n' >"$root/describe_worker.py"
    printf 'qwen\n' >"$root/qwen_video.py"
    printf 'gone-generic.md\ngone.md\ninteraction-generic.md\ninteraction.md\nperson_at_bike.md\ntamper.md\n' \
        >"$root/prompts/required-files.txt"
    for prompt in gone-generic.md gone.md interaction-generic.md interaction.md person_at_bike.md tamper.md; do
        printf 'prompt\n' >"$root/prompts/$prompt"
    done
}

run_preflight() {
    DESCRIBE_APP_ROOT=$1 \
        DESCRIBE_PROMPTS_DIR=$1/prompts \
        /bin/sh "$SCRIPT_DIR/preflight-description.sh"
}

make_fixture "$TEST_ROOT/good"
[[ "$(run_preflight "$TEST_ROOT/good")" == "started" ]]

expected_prompts="$TEST_ROOT/expected-prompts"
actual_prompts="$TEST_ROOT/actual-prompts"
sort "$SCRIPT_DIR/prompts/required-files.txt" >"$expected_prompts"
find "$SCRIPT_DIR/prompts" -maxdepth 1 -type f -name '*.md' -printf '%f\n' \
    | sort >"$actual_prompts"
cmp "$expected_prompts" "$actual_prompts"

# The explicit image command guard is load-bearing: if the preflight file's
# own COPY layer is truncated, invoking an empty shell file would otherwise
# reproduce the original silent exit-zero failure.
grep -Fq \
    'test -s /app/preflight-description.sh ||' \
    "$SCRIPT_DIR/Dockerfile"

required_files=(
    start-description.sh
    describe_worker.py
    qwen_video.py
    prompts/required-files.txt
    prompts/gone-generic.md
    prompts/gone.md
    prompts/interaction-generic.md
    prompts/interaction.md
    prompts/person_at_bike.md
    prompts/tamper.md
)

for relative_path in "${required_files[@]}"; do
    fixture="$TEST_ROOT/empty-${relative_path//\//-}"
    make_fixture "$fixture"
    : >"$fixture/$relative_path"

    stderr="$TEST_ROOT/stderr"
    if run_preflight "$fixture" >"$TEST_ROOT/stdout" 2>"$stderr"; then
        echo "preflight test: empty $relative_path unexpectedly succeeded" >&2
        exit 1
    fi
    grep -Fqx \
        "[describe] startup preflight failed: missing or empty $fixture/$relative_path" \
        "$stderr"
    [[ "$(wc -l <"$stderr")" -eq 1 ]]
done

fixture="$TEST_ROOT/missing-prompt"
make_fixture "$fixture"
rm "$fixture/prompts/tamper.md"
if run_preflight "$fixture" >"$TEST_ROOT/stdout" 2>"$TEST_ROOT/stderr"; then
    echo "preflight test: missing prompt unexpectedly succeeded" >&2
    exit 1
fi
grep -Fqx \
    "[describe] startup preflight failed: missing or empty $fixture/prompts/tamper.md" \
    "$TEST_ROOT/stderr"
[[ "$(wc -l <"$TEST_ROOT/stderr")" -eq 1 ]]

fixture="$TEST_ROOT/invalid-manifest"
make_fixture "$fixture"
printf '../outside.md\n' >"$fixture/prompts/required-files.txt"
if run_preflight "$fixture" >"$TEST_ROOT/stdout" 2>"$TEST_ROOT/stderr"; then
    echo "preflight test: invalid prompt entry unexpectedly succeeded" >&2
    exit 1
fi
grep -Fqx \
    '[describe] startup preflight failed: invalid prompt manifest entry' \
    "$TEST_ROOT/stderr"
[[ "$(wc -l <"$TEST_ROOT/stderr")" -eq 1 ]]

echo "preflight-description tests passed"
