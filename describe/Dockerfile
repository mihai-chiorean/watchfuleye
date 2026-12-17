# syntax=docker/dockerfile:1.7
#
# Description service for JetPack 7.2.1 (L4T r39.2.1, CUDA 13.2) on a Jetson
# Orin, run by Docker + nvidia-container-toolkit CDI under the compose profile
# `descriptions` (../deploy/compose.yaml).
#
# Model: Qwen3.5-4B (INT4 AWQ), video + text, served by the OpenAI-compatible
# server of TensorRT Edge-LLM, from the fork
# https://github.com/mihai-chiorean/TensorRT-Edge-LLM.
#
# The engines are NOT in the image. They come as a bundle directory that is
# mounted read-only at /models/engine and that carries its own runtime (the
# plugin, the pybind module and the server source, all built from the same
# fork commit as the engines). The image supplies only what that runtime
# needs around it: the JetPack 7.2.1 userspace from NVIDIA's Jetson r39.2 apt
# repository (libnvinfer10 10.16.2.10-1+cuda13.2, CUDA runtime/NVRTC
# 13.2.86), a Python 3.12 venv with the server's dependencies, ffmpeg, and
# the worker. No engine, weight, token or other secret is in the image.
#
# Build on any arm64 host, no GPU needed (compose does this for you):
#   docker build -t swift-edge-vision/describe:local .

ARG BASE_IMAGE=ubuntu:24.04@sha256:534baea6a22c03a63003dbc8dbe78fe34bc0d7e595d9a9dc9834884ff530eb55
ARG JETSON_REPO_URL=https://repo.download.nvidia.com/jetson/common
ARG JETSON_REPO_SUITE=r39.2
ARG JETSON_REPO_KEY_URL=https://repo.download.nvidia.com/jetson/jetson-ota-public.asc
ARG JETSON_REPO_KEY_FINGERPRINT=3C6D1FF3100C8C3ABB0869C0E6543461A9996195
# JetPack 7.2.1 component versions. The r39.2 pocket also holds the JetPack
# 7.2 GA revisions (CUDA 13.2.75/.78), so every package is pinned.
ARG TRT_VERSION=10.16.2.10-1+cuda13.2
ARG CUDA_VERSION=13.2.86-1

# ---------------------------------------------------------------------------
FROM ${BASE_IMAGE} AS jetson-apt
ARG JETSON_REPO_URL
ARG JETSON_REPO_SUITE
ARG JETSON_REPO_KEY_URL
ARG JETSON_REPO_KEY_FINGERPRINT
ENV DEBIAN_FRONTEND=noninteractive
# The OTA key is checked by fingerprint and scoped to this one source.
RUN set -eu; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates curl gnupg; \
    curl -fsSL --retry 3 -o /tmp/jetson.asc "${JETSON_REPO_KEY_URL}"; \
    actual="$(gpg --batch --show-keys --with-fingerprint /tmp/jetson.asc | tr -d ' ' | grep -m1 -oE '^[0-9A-F]{40}$')"; \
    test "${actual}" = "${JETSON_REPO_KEY_FINGERPRINT}"; \
    gpg --batch --dearmor -o /usr/share/keyrings/nvidia-jetson-ota.gpg /tmp/jetson.asc; \
    rm -f /tmp/jetson.asc; \
    printf 'deb [arch=arm64 signed-by=/usr/share/keyrings/nvidia-jetson-ota.gpg] %s %s main\n' \
        "${JETSON_REPO_URL}" "${JETSON_REPO_SUITE}" > /etc/apt/sources.list.d/nvidia-jetson.list; \
    rm -rf /var/lib/apt/lists/*

# ---------------------------------------------------------------------------
# Server dependencies only. torch and the export stack stay out: the server
# never imports them and their CUDA wheels would shadow the JetPack CUDA.
FROM ${BASE_IMAGE} AS venv
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates python3 python3-venv \
    && rm -rf /var/lib/apt/lists/*
RUN --mount=type=bind,source=requirements-server.txt,target=/tmp/req.txt \
    set -eu; \
    python3 -m venv /opt/venv; \
    /opt/venv/bin/pip install --no-cache-dir --upgrade 'pip==25.2' 'setuptools==80.9.0' 'wheel==0.45.1'; \
    /opt/venv/bin/pip install --no-cache-dir -r /tmp/req.txt

# ---------------------------------------------------------------------------
FROM jetson-apt AS runtime
ARG TRT_VERSION
ARG CUDA_VERSION
ARG DESCRIBE_IMAGE_REF=swift-edge-vision/describe:local

# TensorRT/CUDA userspace at exactly the host's JetPack 7.2.1 versions (the
# plans deserialize only with TensorRT 10.16.2.10). ffmpeg: the worker's
# frame extraction; python3-pil + fonts-dejavu-core: the storyboard composite
# and its stamps; procps: health probes.
# The loop after the install reinstalls the owner of any shared library that
# ffmpeg cannot resolve; on this base it finds none and only proves ffmpeg
# runs.
ENV DEBIAN_FRONTEND=noninteractive
RUN set -eu; \
    V="${CUDA_VERSION}"; T="${TRT_VERSION}"; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        cuda-toolkit-config-common=$V cuda-toolkit-13-config-common=$V cuda-toolkit-13-2-config-common=$V \
        cuda-cudart-13-2=$V cuda-nvrtc-13-2=$V \
        libnvinfer10=$T libnvonnxparsers10=$T \
        python3 ffmpeg python3-pil fonts-dejavu-core procps; \
    for _ in 1 2 3 4 5 6; do \
        missing=$(ldd /usr/bin/ffmpeg /usr/bin/ffprobe | awk '/not found/{print $1}' | sort -u); \
        [ -z "$missing" ] && break; \
        pkgs=$(for l in $missing; do dpkg -S "*/$l" 2>/dev/null | head -1 | cut -d: -f1; done | sort -u); \
        [ -n "$pkgs" ] || { echo "no package owns: $missing" >&2; exit 1; }; \
        apt-get install --reinstall -y --no-install-recommends $pkgs; \
    done; \
    ! ldd /usr/bin/ffmpeg /usr/bin/ffprobe | grep -q 'not found'; \
    ffmpeg -hide_banner -loglevel error -f lavfi -i testsrc2=size=1920x1080:rate=10:duration=1 \
        -frames:v 2 -y /tmp/probe.mp4; \
    ffprobe -v error -show_entries format=duration -of csv=p=0 /tmp/probe.mp4; \
    rm -f /tmp/probe.mp4; \
    rm -rf /var/lib/apt/lists/*; \
    test "$(dpkg-query -W -f='${Version}' libnvinfer10)" = "$T"; \
    test "$(dpkg-query -W -f='${Version}' cuda-cudart-13-2)" = "$V"; \
    test -e /usr/local/cuda/lib64/libcudart.so.13; \
    dpkg-query -W -f='${binary:Package}=${Version}\n' | grep -E '^(cuda-|libnv|libcu)' | sort \
        > /etc/sev-nvidia-packages.txt

COPY --from=venv /opt/venv /opt/venv

WORKDIR /app
COPY describe_worker.py qwen_video.py start-description.sh preflight-description.sh /app/
COPY prompts/ /app/prompts/

# ---------------------------------------------------------------------------
# Server and worker configuration. compose.yaml overrides the URLs.
# ---------------------------------------------------------------------------
ENV DESCRIBE_IMAGE_REF=${DESCRIBE_IMAGE_REF}
ENV TRT_EDGE_LLM_QWEN35_BUNDLE=/models/engine
ENV TRT_EDGE_LLM_QWEN35_PYTHON=/opt/venv/bin/python
ENV VLM_SERVER_PORT=8081

ENV DESCRIBE_NOTIFIER_URL=http://127.0.0.1:9093
ENV DESCRIBE_MEDIAMTX_URL=http://127.0.0.1:9996
ENV DESCRIBE_MEDIAMTX_PATH=camera
ENV DESCRIBE_ZONE_SPEC_PATH=/data/scene/zones.json
ENV DESCRIBE_CROP_ZONES=motorcycle_zone,motorcycle_buffer_zone
ENV DESCRIBE_CROP_PAD=0.15
ENV DESCRIBE_MONITORED_OBJECT="the parked motorcycle"
ENV DESCRIBE_PROMPTS_DIR=/app/prompts
ENV DESCRIBE_CLIP_MAX_DURATION_S=180
ENV DESCRIBE_PER_EVENT_TIMEOUT=120
ENV DESCRIBE_GATE_ENABLED=1
ENV DESCRIBE_GATE_METRICS_URL=http://127.0.0.1:9090/metrics
ENV DESCRIBE_GATE_QUIET_S=5
ENV DESCRIBE_GATE_POLL_S=2
ENV DESCRIBE_GATE_MAX_DEFER_S=120
ENV DESCRIBE_POLL_INTERVAL_S=15
ENV DESCRIBE_POLL_BACKOFF_S=60
# Engine load plus the first request; keep the margin.
ENV SERVER_READY_TIMEOUT_S=240

LABEL org.opencontainers.image.title="swift-edge-vision description service (JetPack 7.2.1, Qwen3.5-4B, TensorRT Edge-LLM)" \
      org.opencontainers.image.source="https://github.com/mihai-chiorean/watchfuleye" \
      sev.describe.tensorrt="${TRT_VERSION}" \
      sev.describe.base="ubuntu-24.04+jetson-r39.2" \
      sev.describe.cuda="13.2.86"

ENTRYPOINT []
CMD ["/bin/sh", "-c", "test -s /app/preflight-description.sh || { echo '[describe] startup preflight failed: missing or empty /app/preflight-description.sh' >&2; exit 70; }; exec /bin/sh /app/preflight-description.sh"]
