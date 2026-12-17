#!/bin/sh
set -eu

# Qwen3.5-4B INT4 AWQ behind the TensorRT Edge-LLM OpenAI-compatible server
# (experimental.server), with the launch flags the request was qualified
# with.
#
# The engines come as one bundle with their own runtime: the plugin, pybind
# module and server source must be built from the same fork commit as the
# engines, so nothing here comes from the image except the Python 3.12
# venv. Layout:
#   <bundle>/llm/ visual/ plugin/ runtime/{lib,pybind,python}/
#   MANIFEST.sha256 BUILD-INFO.txt
# Set TRT_EDGE_LLM_QWEN35_MANIFEST_SHA256 to the sha256 of the bundle's
# MANIFEST.sha256 to pin it; a mismatch refuses to start. Unset or empty
# means unpinned.
#
# Deliberately NOT exposed: --enable-context-reuse. With the video-first
# request it saves nothing (only the user header precedes the video),
# and the layouts that would make it useful (instructions before the
# video) scored 35/39 with 3 false "direct". MTP is off: it saves
# 0.28 s per event for +934 MiB of GPU memory. Enable it with
# TRT_EDGE_LLM_QWEN35_MTP=1 [TRT_EDGE_LLM_QWEN35_MTP_TOKENS=N] only with
# an MTP bundle; that passes
# --speculative-config '{"method":"mtp","num_speculative_tokens":N}'.
backend=trt-edge-llm-qwen35
engine_dir=${TRT_EDGE_LLM_QWEN35_BUNDLE:-/models/engine}
python_bin=${TRT_EDGE_LLM_QWEN35_PYTHON:-/opt/venv/bin/python}
manifest_pin=${TRT_EDGE_LLM_QWEN35_MANIFEST_SHA256:-}
log_dir=${DESCRIBE_LOG_DIR:-/data/log}
server_log=${TRT_EDGE_LLM_SERVER_LOG:-$log_dir/describe-trt-edge-llm-server.log}
frame_dir=${DESCRIBE_FRAME_DIR:-/tmp/describe-frames}
host_tables=${TRT_EDGE_LLM_QWEN35_HOST_EMBEDDING_TABLES:-1}
mtp=${TRT_EDGE_LLM_QWEN35_MTP:-0}
plugin=$engine_dir/plugin/libNvInfer_edgellm_plugin.so.1.0
pybind_dir=$engine_dir/runtime/pybind

for required in \
    "$python_bin" \
    "$plugin" \
    "$pybind_dir/_edgellm_runtime.cpython-312-aarch64-linux-gnu.so" \
    "$engine_dir/runtime/python/experimental/server"; do
    if [ ! -e "$required" ]; then
        echo "[describe] missing Qwen3.5 bundle artifact: $required" >&2
        exit 1
    fi
done
for required in "$engine_dir/llm" "$engine_dir/visual" "$engine_dir/runtime/lib"; do
    if [ ! -d "$required" ]; then
        echo "[describe] missing Qwen3.5 bundle directory: $required" >&2
        exit 1
    fi
done

# The pin is the sha256 of MANIFEST.sha256 itself.
# TRT_EDGE_LLM_QWEN35_VERIFY_FILES=1 also checks every file against it,
# which reads the whole bundle (3.4 GB for the 4B engines).
manifest_actual=unpinned
if [ -n "$manifest_pin" ]; then
    if [ ! -f "$engine_dir/MANIFEST.sha256" ]; then
        echo "[describe] manifest pin set but $engine_dir/MANIFEST.sha256 is missing" >&2
        exit 1
    fi
    manifest_actual=$(sha256sum "$engine_dir/MANIFEST.sha256" | awk '{print $1}')
    if [ "$manifest_actual" != "$manifest_pin" ]; then
        echo "[describe] bundle manifest sha256 $manifest_actual does not match the pin" >&2
        exit 1
    fi
    if [ "${TRT_EDGE_LLM_QWEN35_VERIFY_FILES:-0}" = 1 ] &&
        ! (cd "$engine_dir" && sha256sum --quiet -c MANIFEST.sha256 >&2); then
        echo "[describe] bundle files do not match MANIFEST.sha256" >&2
        exit 1
    fi
fi

set -- -u -m experimental.server "$engine_dir" \
    --host 127.0.0.1 --port "${VLM_SERVER_PORT:-8081}" \
    --served-model-name qwen3.5-4b \
    --max-input-len "${TRT_EDGE_LLM_QWEN35_MAX_INPUT_LEN:-2048}" \
    --max-batch-size 1 \
    --max-kv-cache-capacity "${TRT_EDGE_LLM_QWEN35_MAX_KV_CACHE_CAPACITY:-2560}" \
    --max-queued-requests "${TRT_EDGE_LLM_QWEN35_MAX_QUEUED_REQUESTS:-2}" \
    --allowed-local-media-path "$frame_dir" \
    --context-cache-encoder-embedding-budget-bytes 0
if [ "$host_tables" = 1 ]; then
    set -- "$@" --host-embedding-tables
fi
if [ "$mtp" = 1 ]; then
    # MTP is not qualified through the server under the cap.
    mtp_tokens=${TRT_EDGE_LLM_QWEN35_MTP_TOKENS:-1}
    case "$mtp_tokens" in
        ''|*[!0-9]*|0)
            echo "[describe] TRT_EDGE_LLM_QWEN35_MTP_TOKENS must be a positive integer" >&2
            exit 2
            ;;
    esac
    set -- "$@" --speculative-config \
        "{\"method\":\"mtp\",\"num_speculative_tokens\":$mtp_tokens}"
fi

export PYTHONPATH="$engine_dir/runtime/python"
export EDGELLM_PYBIND_DIR="$pybind_dir"
export EDGELLM_PLUGIN_PATH="$plugin"
export LD_LIBRARY_PATH="$engine_dir/runtime/lib:/usr/local/cuda/lib64:/usr/lib/aarch64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export DESCRIBE_VLM_SERVER_URL="http://127.0.0.1:${VLM_SERVER_PORT:-8081}"
# The server rejects a request for a model name it does not serve, so
# these are set here and not taken from the caller's environment.
export DESCRIBE_VLM_API_MODEL=${TRT_EDGE_LLM_QWEN35_API_MODEL:-qwen3.5-4b}
export DESCRIBE_MODEL_NAME=${TRT_EDGE_LLM_QWEN35_MODEL_LABEL:-qwen3.5-4b-int4awq-g128-trt-edge-llm-17ec7c6}
export DESCRIBE_REQUEST_PROFILE=${DESCRIBE_REQUEST_PROFILE:-qwen35-video}
export DESCRIBE_FRAME_DIR="$frame_dir"

echo "[describe] backend=trt-edge-llm-qwen35 engine=$engine_dir manifest=$manifest_actual"
if [ "${DESCRIBE_SIDECAR_PRINT_CONFIG:-0}" = 1 ]; then
    printf 'backend=%s\npython=%s\nengine=%s\nurl=%s\nmodel=%s\nlabel=%s\nprofile=%s\nframes=%s\nmanifest=%s\npythonpath=%s\nplugin=%s\npybind=%s\nld_library_path=%s\nargs=%s\n' \
        "$backend" "$python_bin" "$engine_dir" \
        "$DESCRIBE_VLM_SERVER_URL" "$DESCRIBE_VLM_API_MODEL" \
        "$DESCRIBE_MODEL_NAME" "$DESCRIBE_REQUEST_PROFILE" "$frame_dir" \
        "$manifest_actual" "$PYTHONPATH" "$EDGELLM_PLUGIN_PATH" "$EDGELLM_PYBIND_DIR" \
        "$LD_LIBRARY_PATH" "$*"
    exit 0
fi

mkdir -p "$log_dir" "$frame_dir"
chmod 700 "$frame_dir"
"$python_bin" "$@" >>"$server_log" 2>&1 &
server_pid=$!

if [ "${DESCRIBE_SIDECAR_SERVER_ONLY:-0}" = 1 ]; then
    # Offline replay/qualification: serve the model, never poll the notifier
    # queue or PATCH live events.
    echo "[describe] server-only mode: describe_worker not started"
    trap 'kill "$server_pid" 2>/dev/null || true; wait "$server_pid" 2>/dev/null || true; exit 0' INT TERM
    wait "$server_pid"
    exit 1
fi

echo "[describe] starting describe_worker"
python3 -u /app/describe_worker.py 2>&1 | tee -a "$log_dir/describe.log" &
worker_pid=$!

shutdown() {
    trap - INT TERM
    kill "$worker_pid" "$server_pid" 2>/dev/null || true
    wait "$worker_pid" "$server_pid" 2>/dev/null || true
    exit 0
}
trap shutdown INT TERM

# A server crash must become a container failure so the restart policy can
# recover it; otherwise a healthy-looking worker would poll forever.
while kill -0 "$server_pid" 2>/dev/null && kill -0 "$worker_pid" 2>/dev/null; do
    sleep 5
done

if ! kill -0 "$server_pid" 2>/dev/null; then
    echo "[describe] VLM server exited; failing container for restart" >&2
else
    echo "[describe] worker exited; failing container for restart" >&2
fi
kill "$worker_pid" "$server_pid" 2>/dev/null || true
wait "$worker_pid" "$server_pid" 2>/dev/null || true
exit 1
