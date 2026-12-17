#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT

# --- Qwen3.5-4B bundle: the qualified launch -----
QB="$TEST_ROOT/qwen-bundle"
mkdir -p \
    "$QB/llm" "$QB/visual" "$QB/plugin" "$QB/runtime/lib" "$QB/runtime/pybind" \
    "$QB/runtime/python/experimental/server" "$TEST_ROOT/venv/bin"
touch \
    "$QB/plugin/libNvInfer_edgellm_plugin.so.1.0" \
    "$QB/runtime/pybind/_edgellm_runtime.cpython-312-aarch64-linux-gnu.so" \
    "$TEST_ROOT/venv/bin/python"
chmod +x "$TEST_ROOT/venv/bin/python"
printf 'qwen\n' >"$QB/llm/config.json"
(cd "$QB" && sha256sum llm/config.json >MANIFEST.sha256)
qwen_manifest="$(sha256sum "$QB/MANIFEST.sha256" | awk '{print $1}')"
qwen_env=(
    DESCRIBE_SIDECAR_PRINT_CONFIG=1
    TRT_EDGE_LLM_QWEN35_BUNDLE="$QB"
    TRT_EDGE_LLM_QWEN35_PYTHON="$TEST_ROOT/venv/bin/python"
    DESCRIBE_FRAME_DIR="$TEST_ROOT/frames"
)

output="$(env "${qwen_env[@]}" "$SCRIPT_DIR/start-description.sh")"
grep -q '^backend=trt-edge-llm-qwen35$' <<<"$output"
grep -q '^model=qwen3.5-4b$' <<<"$output"
grep -q '^label=qwen3.5-4b-int4awq-g128-trt-edge-llm-17ec7c6$' <<<"$output"
# A caller's generic model variables must not reach the server.
output="$(env "${qwen_env[@]}" DESCRIBE_VLM_API_MODEL=other-model DESCRIBE_MODEL_NAME=other-label "$SCRIPT_DIR/start-description.sh")"
grep -q '^model=qwen3.5-4b$' <<<"$output"
grep -q '^label=qwen3.5-4b-int4awq-g128-trt-edge-llm-17ec7c6$' <<<"$output"
grep -q '^profile=qwen35-video$' <<<"$output"
grep -q '^manifest=unpinned$' <<<"$output"
expected_args="-u -m experimental.server $QB --host 127.0.0.1 --port 8081 \
--served-model-name qwen3.5-4b --max-input-len 2048 --max-batch-size 1 --max-kv-cache-capacity 2560 \
--max-queued-requests 2 --allowed-local-media-path $TEST_ROOT/frames \
--context-cache-encoder-embedding-budget-bytes 0 --host-embedding-tables"
[[ "$(sed -n 's/^args=//p' <<<"$output")" == "$expected_args" ]]
if grep -q -e 'context-reuse' -e 'mtp' <<<"$output"; then
    echo "start-description test: context reuse or MTP leaked into the default launch" >&2
    exit 1
fi

# Host embedding tables can be turned off; nothing else changes.
output="$(env "${qwen_env[@]}" TRT_EDGE_LLM_QWEN35_HOST_EMBEDDING_TABLES=0 "$SCRIPT_DIR/start-description.sh")"
[[ "$(sed -n 's/^args=//p' <<<"$output")" == "${expected_args% --host-embedding-tables}" ]]

# MTP is off by default; on, it uses the fork's --speculative-config form with
# a validated token count. There is no flag pass-through, so context reuse cannot
# be smuggled in.
mtp_json='{"method":"mtp","num_speculative_tokens":2}'
output="$(env "${qwen_env[@]}" TRT_EDGE_LLM_QWEN35_MTP=1 TRT_EDGE_LLM_QWEN35_MTP_TOKENS=2 "$SCRIPT_DIR/start-description.sh")"
[[ "$(sed -n 's/^args=//p' <<<"$output")" == "$expected_args --speculative-config $mtp_json" ]]
output="$(env "${qwen_env[@]}" TRT_EDGE_LLM_QWEN35_MTP=1 "$SCRIPT_DIR/start-description.sh")"
grep -q -F '"num_speculative_tokens":1}' <<<"$output"
for bad in 0 x 1,2 ""; do
    if env "${qwen_env[@]}" TRT_EDGE_LLM_QWEN35_MTP=1 TRT_EDGE_LLM_QWEN35_MTP_TOKENS="$bad" \
        "$SCRIPT_DIR/start-description.sh" >/dev/null 2>&1; then
        # An empty value falls back to the default of 1 and must succeed.
        [[ -z "$bad" ]] || { echo "start-description test: MTP tokens '$bad' accepted" >&2; exit 1; }
    fi
done
if env "${qwen_env[@]}" TRT_EDGE_LLM_QWEN35_MTP=1 TRT_EDGE_LLM_QWEN35_MTP_ARGS="--enable-context-reuse" \
    "$SCRIPT_DIR/start-description.sh" | grep -q 'context-reuse'; then
    echo "start-description test: context reuse reachable through MTP" >&2
    exit 1
fi

# The runtime comes from the bundle, never from the image.
grep -q "^pythonpath=$QB/runtime/python$" <<<"$output"
grep -q "^plugin=$QB/plugin/libNvInfer_edgellm_plugin.so.1.0$" <<<"$output"
grep -q "^pybind=$QB/runtime/pybind$" <<<"$output"
grep -q "^ld_library_path=$QB/runtime/lib:/usr/local/cuda/lib64:/usr/lib/aarch64-linux-gnu" <<<"$output"

# The default bundle path is the compose mount point, and it is unpinned.
output="$(env "${qwen_env[@]}" TRT_EDGE_LLM_QWEN35_BUNDLE= "$SCRIPT_DIR/start-description.sh" 2>&1 || true)"
grep -q '/models/engine' <<<"$output"

# Manifest pin: matching pin starts, mismatching pin refuses, a pin without a
# manifest refuses, and VERIFY_FILES checks every listed file.
output="$(env "${qwen_env[@]}" TRT_EDGE_LLM_QWEN35_MANIFEST_SHA256="$qwen_manifest" "$SCRIPT_DIR/start-description.sh")"
grep -q "^manifest=$qwen_manifest$" <<<"$output"
if env "${qwen_env[@]}" TRT_EDGE_LLM_QWEN35_MANIFEST_SHA256="$(printf '0%.0s' {1..64})" \
    "$SCRIPT_DIR/start-description.sh" >/dev/null 2>&1; then
    echo "start-description test: wrong manifest pin unexpectedly succeeded" >&2
    exit 1
fi
env "${qwen_env[@]}" TRT_EDGE_LLM_QWEN35_MANIFEST_SHA256="$qwen_manifest" TRT_EDGE_LLM_QWEN35_VERIFY_FILES=1 \
    "$SCRIPT_DIR/start-description.sh" >/dev/null
printf 'tampered\n' >"$QB/llm/config.json"
if env "${qwen_env[@]}" TRT_EDGE_LLM_QWEN35_MANIFEST_SHA256="$qwen_manifest" TRT_EDGE_LLM_QWEN35_VERIFY_FILES=1 \
    "$SCRIPT_DIR/start-description.sh" >/dev/null 2>&1; then
    echo "start-description test: tampered bundle file passed VERIFY_FILES" >&2
    exit 1
fi
printf 'qwen\n' >"$QB/llm/config.json"
mv "$QB/MANIFEST.sha256" "$QB/MANIFEST.moved"
if env "${qwen_env[@]}" TRT_EDGE_LLM_QWEN35_MANIFEST_SHA256="$qwen_manifest" \
    "$SCRIPT_DIR/start-description.sh" >/dev/null 2>&1; then
    echo "start-description test: pin without a manifest unexpectedly succeeded" >&2
    exit 1
fi
mv "$QB/MANIFEST.moved" "$QB/MANIFEST.sha256"

# A missing bundle, or a bundle without its runtime, fails closed.
if env "${qwen_env[@]}" TRT_EDGE_LLM_QWEN35_BUNDLE="$TEST_ROOT/nope" "$SCRIPT_DIR/start-description.sh" >/dev/null 2>&1; then
    echo "start-description test: missing bundle unexpectedly succeeded" >&2
    exit 1
fi
mv "$QB/runtime/pybind" "$QB/runtime/pybind.moved"
if env "${qwen_env[@]}" "$SCRIPT_DIR/start-description.sh" >/dev/null 2>&1; then
    echo "start-description test: bundle without pybind unexpectedly succeeded" >&2
    exit 1
fi
mv "$QB/runtime/pybind.moved" "$QB/runtime/pybind"

echo "start-description tests passed"
