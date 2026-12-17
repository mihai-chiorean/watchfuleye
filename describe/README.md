# Description service

An optional service that writes a short text description of each alert. After
the notifier raises an alert, this service fetches the alert's clip from the
recorder, shows it to a small vision-language model on the Jetson's GPU, and
writes the result back into the notifier's event history. For an interaction
alert it also records a verdict: did the clip show contact with the monitored
object (`direct`), not (`none`), or can it not be told (`ambiguous`).

Descriptions are annotations made after the alert. They never delay, suppress
or retract a notification, and they can be wrong.

It is off by default. To run it, see "Descriptions" in
[`../deploy/README.md`](../deploy/README.md).

## What is in here

| File | What it is |
|---|---|
| `describe_worker.py` | The worker: polls the notifier's queue, fetches clips, extracts frames with ffmpeg, calls the model server, writes results back. Standard library plus Pillow. |
| `qwen_video.py` | Builds the Qwen3.5 video request: frame sampling, crop, prompt, guided decoding, verdict confidence. |
| `prompts/` | The prompts. `interaction-generic.md` and `gone-generic.md` are the ones the Qwen request uses. |
| `start-description.sh`, `preflight-description.sh` | Container entry: check the files, start the model server from the engine bundle, start the worker. |
| `Dockerfile` | JetPack 7.2.1 image: TensorRT and CUDA userspace, a Python venv for the server, ffmpeg, the worker. No engines. |
| `test_*.py`, `*_test.sh` | Unit tests. |

## Model and runtime

- **Model:** Qwen3.5-4B, INT4 AWQ, video and text.
- **Runtime:** the OpenAI-compatible server of TensorRT Edge-LLM, from the
  fork [mihai-chiorean/TensorRT-Edge-LLM](https://github.com/mihai-chiorean/TensorRT-Edge-LLM)
  (Apache-2.0), tag `fork-main-0.11.1-2026-11-03-qwen`, commit
  `17ec7c6fd0aa36f7d1c57c4dda2be741f20dc084`.
- **Board:** measured on a Jetson Orin Nano 8 GB with JetPack 7.2.1 (CUDA 13.2,
  TensorRT 10.16.2.10).

The server runs inside the same container as the worker and listens on
loopback only (`127.0.0.1:8081`).

## The engine bundle

The engines are not in the image and not in this repository. The service
expects one directory, mounted read-only at `/models/engine`:

```text
<bundle>/
  llm/        llm.engine, config.json, tokenizer files
  visual/     visual.engine, config.json, preprocessor_config.json
  plugin/     libNvInfer_edgellm_plugin.so.1.0
  runtime/    lib/, pybind/, python/   (the server, built from the same fork commit)
  MANIFEST.sha256
  BUILD-INFO.txt
```

The bundle carries its own runtime on purpose. The plugin, the Python binding
and the server source must come from the same fork commit as the engines, so
the image supplies only the Python venv, TensorRT and CUDA around them.

A prebuilt bundle for the Orin Nano is not published yet; until it is, build
one as described below.

**An engine only loads where it was built for.** A TensorRT engine is tied to
the GPU architecture and the TensorRT version. The bundle described here is
for Jetson Orin (`sm_87`) with TensorRT 10.16.2.10, which is JetPack 7.2.1. On
another board or another JetPack release you have to build your own.

**Pinning.** If you set `DESCRIBE_ENGINE_MANIFEST_SHA256` (compose) to the
sha256 of the bundle's `MANIFEST.sha256`, the service refuses to start with a
bundle that does not match. `TRT_EDGE_LLM_QWEN35_VERIFY_FILES=1` also checks
every file against the manifest at startup; that reads the whole bundle (3.4 GB).

### Building a bundle yourself

The tools are in the fork. In outline:

1. **On a larger NVIDIA GPU host** (Ampere or newer): download the
   `Qwen/Qwen3.5-4B` checkpoint, quantize it and export ONNX with the fork's
   tools. The bundle measured here used INT4 AWQ with group size 128,
   calibrated on 32 samples of the public MMMU dataset, an INT4 language-model
   head, an INT8 embedding table and an FP16 vision tower. This step does not
   fit on an 8 GB Jetson.
2. **On the Jetson**, with the fork built for it (`docker/jp721/` in the fork):
   build the engines from the ONNX export with `llm_build` and `visual_build`.
   The measured bundle used `--max-batch-size 1 --max-input-len 2048
   --max-kv-cache-capacity 2560 --hardware-compatibility
   same_compute_capability`. Stop other GPU workloads first; the engine build
   needs most of the board's memory.
3. Put the engines, the plugin and the fork's runtime (`lib`, `pybind`,
   `python`) into the layout above.

The exact commands are the fork's to document; they are not repeated here.

## How a request is made

- 8 frames, spread evenly over the alert's clip window (`clip.t1` to
  `clip.t2`, stamped by the notifier), each cropped to the monitored zone plus
  15 % on every side. The crop comes from `clip.crop_zone`, which the notifier
  stamps from the zones `motorcycle_zone` and `motorcycle_buffer_zone`.
- One user message: the video first, then the prompt. Greedy decoding.
- For interaction alerts the answer is constrained to one line of JSON, and
  the verdict's probability is read from the token log-probabilities. An
  uncertain first answer is run again with 16 frames and the two are averaged.
- Before it extracts frames, the worker waits until the detector reports no
  person in view (`deepstream_active_person_tracks`), for at most two minutes.
  Frame extraction is a CPU burst that would otherwise take frames from the
  detector.
- Each event is tried at most three times, then marked failed.

The thresholds for the verdict were fit on a small private set of 39 clips
from one camera. Treat them as a starting point, not as calibrated values.

## Settings

The compose file sets what the stack needs. The rest have defaults in the
image and in the header of `describe_worker.py` and `qwen_video.py`.

| Variable | Default | Purpose |
|---|---|---|
| `DESCRIBE_NOTIFIER_URL` | `http://127.0.0.1:9093` (compose: `http://notifier:9093`) | Notifier API |
| `DESCRIBE_MEDIAMTX_URL` | `http://127.0.0.1:9996` (compose: `http://recorder:9996`) | Recorder playback API |
| `DESCRIBE_MEDIAMTX_PATH` | `camera` | Recorded path name |
| `DESCRIBE_GATE_METRICS_URL` | `http://127.0.0.1:9090/metrics` (compose: `http://detector:9090/metrics`) | Detector metrics for the quiet-scene wait |
| `DESCRIBE_GATE_ENABLED` | `1` | Wait for a quiet scene before extracting frames |
| `DESCRIBE_ZONE_SPEC_PATH` | `/data/scene/zones.json` | Zone spec, used when an event has no crop stamp |
| `DESCRIBE_CROP_ZONES` | `motorcycle_zone,motorcycle_buffer_zone` | Zones that bound the crop, object zone first |
| `DESCRIBE_MONITORED_OBJECT` | `the parked motorcycle` | How the prompts name the object |
| `DESCRIBE_QWEN_FRAMES` | `8` | Frames per request |
| `DESCRIBE_PER_EVENT_TIMEOUT` | `120` | Seconds allowed per event |
| `DESCRIBE_MAX_EVENT_ATTEMPTS` | `3` | Attempts per event |
| `TRT_EDGE_LLM_QWEN35_BUNDLE` | `/models/engine` | Bundle directory inside the container |
| `TRT_EDGE_LLM_QWEN35_MANIFEST_SHA256` | empty | Bundle pin, see above |
| `DESCRIBE_LOG_DIR` | `/data/log` | Worker log (`describe.log`) and server log |

The worker also still contains an older request path that sends images
instead of a video (`DESCRIBE_REQUEST_PROFILE=legacy-images`), with the
prompts `interaction.md`, `gone.md`, `person_at_bike.md` and `tamper.md`. It
was used with other models and is not the documented path here.

## Tests

```sh
python3 test_describe_worker.py
python3 test_qwen_video.py
python3 test_verdict_confidence.py
bash preflight-description_test.sh
bash start-description_test.sh
```

They need Python 3 with Pillow, and `ffmpeg`/`ffprobe` for the frame tests. A
few tests compare against qualification files that are not in this
repository; they are skipped.

## License

Same as the repository. The image installs NVIDIA's TensorRT and CUDA runtime
packages from NVIDIA's Jetson apt repository under NVIDIA's licence terms,
ffmpeg from Ubuntu (LGPL/GPL build as packaged by Ubuntu, run as a separate
program), and from PyPI: FastAPI (MIT), Uvicorn (BSD-3-Clause),
huggingface-hub (Apache-2.0), PyAV (BSD-3-Clause), NumPy (BSD-3-Clause),
python-multipart (Apache-2.0) and Pillow (MIT-CMU). None is AGPL. The model
weights have their own licence; check it before you redistribute a bundle.
