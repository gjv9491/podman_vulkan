# podman_vulkan

GPU-accelerated LLM inference + agent tooling in sandboxed Linux containers on Apple Silicon (M1–M5).

## Architecture

```
┌─── macOS Host (Apple Silicon) ──────────────────────────────────────────────┐
│                                                                             │
│  Persistent storage (bind-mounted into containers):                         │
│  ~/.ollama/    ~/.colibri/    ~/.hermes/    ~/.qdrant/    ~/git_code/       │
│      │              │             │             │              │             │
│  ┌───┼──────────────┼─────────────┼─────────────┼──────────────┼────────┐   │
│  │   │    podman machine (libkrun VM, /dev/dri GPU passthrough)│        │   │
│  │   │              │             │             │              │        │   │
│  │   ▼              ▼             ▼             ▼              ▼        │   │
│  │  ┌─── ollama-net (container DNS resolution) ────────────────────┐   │   │
│  │  │                                                               │   │   │
│  │  │  ┌──────────────────────┐    ┌─────────────────────────────┐ │   │   │
│  │  │  │  ollama-sandbox      │    │  qdrant                     │ │   │   │
│  │  │  │  (always-on)         │    │  (always-on)                │ │   │   │
│  │  │  │                      │    │                             │ │   │   │
│  │  │  │  Ollama    :11434  ◄─┼────┼── hermes-agent ──────────►  │ │   │   │
│  │  │  │  colibri   :8080     │    │   (ephemeral TUI)           │ │   │   │
│  │  │  │  Vulkan GPU ✓        │    │                             │ │   │   │
│  │  │  │  --device /dev/dri   │    │  REST  :6333                │ │   │   │
│  │  │  └──────────────────────┘    │  gRPC  :6334                │ │   │   │
│  │  │                              │  storage persisted to disk  │ │   │   │
│  │  │  ┌──────────────────────┐    └─────────────────────────────┘ │   │   │
│  │  │  │  open-webui          │                                    │   │   │
│  │  │  │  (optional)  :3000   │                                    │   │   │
│  │  │  └──────────────────────┘                                    │   │   │
│  │  └──────────────────────────────────────────────────────────────┘   │   │
│  └─────────────────────────────────────────────────────────────────────┘   │
│                                                                             │
│  GPU path: Vulkan → Mesa Venus → virtio-gpu → MoltenVK → Apple Metal       │
└─────────────────────────────────────────────────────────────────────────────┘
```

### How the GPU path works

The official `ollama/ollama` arm64 image ships CPU-only — its Vulkan backend is compiled for amd64 only. On Apple Silicon, podman uses `krunkit` (libkrun) to virtualise Linux. The VM gets a virtual GPU device (`/dev/dri/renderD128`) that forwards Vulkan calls to the host's Metal GPU through the Venus protocol. This requires patched `slp/mesa-krunkit` mesa drivers, which are only available for EPEL 9 (AlmaLinux 9 / Rocky 9), so we build from AlmaLinux 9 instead of Fedora.

```
Container process → Vulkan API → Mesa Venus driver → virtio-gpu → MoltenVK → Apple Metal → GPU
```

### Containers

| Container | Image | Role | Lifecycle | Host ports |
|-----------|-------|------|-----------|------------|
| `ollama-sandbox` | `ollama-vulkan-krunkit:v0.40.3` | LLM inference (Ollama + colibri) with Vulkan GPU | Always-on, `--restart unless-stopped` | 11435→11434, 8080→8080 |
| `qdrant` | `qdrant/qdrant:latest` | Vector similarity search database for agent memory | Always-on, `--restart unless-stopped` | 6333→6333, 6334→6334 |
| `hermes-agent` | `hermes-agent:latest` | Hermes agent TUI (connects to ollama + qdrant) | Ephemeral, `--rm` per session | none |
| `open-webui` | `ghcr.io/open-webui/open-webui:main` | Browser-based chat UI for Ollama | Optional, always-on | 3000→8080 |
| `kokoro` | `ghcr.io/remsky/kokoro-fastapi-cpu:latest` | Text-to-speech API (CPU only) | Optional, always-on | 8880→8880 (localhost only) |

### Persistent storage

All data lives on the macOS host filesystem via bind mounts. Containers can be destroyed and recreated without data loss.

| Host path | Container mount | Contents | Used by |
|-----------|----------------|----------|---------|
| `~/.ollama` | `/root/.ollama` | Ollama model weights, manifests, blobs | ollama-sandbox |
| `~/.colibri` | `/root/.colibri` | colibri MoE model shards | ollama-sandbox |
| `~/.hermes` | `/root/.hermes` | Hermes agent config (`config.yaml`) | hermes-agent |
| `~/.qdrant/storage` | `/qdrant/storage` | Qdrant vector collections, WAL, indexes | qdrant |
| `~/.qdrant/snapshots` | `/qdrant/snapshots` | Qdrant snapshots | qdrant |
| `~/.open-webui` | `/app/backend/data` | Open WebUI user data, chat history | open-webui |
| `~/Documents/git_code` | `/root/git_code` | Shared code workspace | hermes-agent, open-webui |
| `~/.ssh` (read-only) | `/root/.ssh` | SSH keys for git operations | ollama-sandbox |

### Network

All containers join the `ollama-net` podman network, which provides container-name DNS resolution. Containers reach each other by name (e.g., `http://ollama-sandbox:11434`, `http://qdrant:6333`). Host access uses the mapped ports (e.g., `http://localhost:11435`).

### Inference engines

- **Ollama** — standard LLM serving via an OpenAI-compatible API. Model must fit in RAM + VRAM. Runs with Vulkan GPU acceleration via the Venus paravirtualization path.
- **colibri** — expert-offloading MoE inference. Runs 100B–700B+ parameter Mixture-of-Experts models (GLM-5.2, DeepSeek V4, Qwen3.6, etc.) on modest hardware by streaming only the active experts from disk. A 744B model runs with ~10 GB RAM. Also uses Vulkan GPU.

### Vector memory (Qdrant)

Qdrant provides persistent vector storage for hermes-agent. Embeddings and metadata survive across hermes sessions, container restarts, and podman machine reboots — all data is bind-mounted to `~/.qdrant/` on the host. The hermes-agent container receives the connection URL via `QDRANT_URL=http://qdrant:6333` and has `qdrant-client` (Python SDK) pre-installed.

## Prerequisites

| Requirement | Notes |
|-------------|-------|
| macOS on Apple Silicon (M1–M5) | Intel Macs lack the `libkrun` Vulkan passthrough path |
| [Homebrew](https://brew.sh) | Used to install `krunkit` (setup.sh does this automatically) |
| [Podman](https://podman.io) | `brew install podman` — the script manages the podman machine for you |
| ~40 GB free RAM | Configurable via `MACHINE_MEMORY` in setup.sh (default 40960 MB) |
| ~100 GB free disk | Container images (~10 GB) + model weights (varies) |
| ~20 min for first run | Compiles Ollama + colibri + shaderc from source inside the container build |

### Install Podman (if not already installed)

```bash
brew install podman
```

You do **not** need to run `podman machine init` yourself — `setup.sh` handles machine creation, configuration, GPU passthrough, and DNS setup.

## Quick start

```bash
# 1. Clone the repo
git clone https://github.com/<your-username>/podman_vulkan.git
cd podman_vulkan

# 2. Minimal: just Ollama with GPU
./setup.sh

# 3. Verify GPU is working
podman logs ollama-sandbox 2>&1 | grep 'inference compute'
# Expected: description="Virtio-GPU Venus (Apple M<N> ...)" total="<X> GiB"

# 4. Run a model
curl http://localhost:11435/api/generate -d '{"model":"llama3.2","prompt":"Hello","stream":false}'
```

### Common setups

```bash
# Agent stack: Ollama + qwen3 model + hermes-agent TUI + Qdrant vector memory
./setup.sh --hermes-agent

# Large MoE models via colibri (100B–700B+ parameters)
./setup.sh --colibri

# Browser chat UI
./setup.sh --webui

# Text-to-speech
./setup.sh --kokoro

# Everything
./setup.sh --all
```

### Running the agent after setup

```bash
# Start the hermes-agent TUI (requires setup.sh --hermes-agent first)
./hermes.sh

# Run colibri commands (requires setup.sh --colibri first)
./colibri.sh chat --model /root/.colibri/<model>

# Use Claude Code with local Ollama
./claude_qwen.sh

# Open WebUI in browser (requires setup.sh --webui first)
open http://localhost:3000
```

### Pulling models into Ollama

```bash
# Pull a model (runs inside the container)
podman exec ollama-sandbox ollama pull llama3.2
podman exec ollama-sandbox ollama pull qwen3
podman exec ollama-sandbox ollama pull mistral

# List available models
podman exec ollama-sandbox ollama list

# Interactive chat
podman exec -it ollama-sandbox ollama run qwen3
```

### Stopping and restarting

```bash
# Stop all containers (they restart on next podman machine start)
podman stop ollama-sandbox qdrant open-webui kokoro

# Stop the entire podman machine (stops all containers)
podman machine stop

# Restart everything (containers auto-start due to --restart unless-stopped)
podman machine start

# Or re-run setup.sh — it detects existing containers and skips what's already correct
./setup.sh --all
```

### Removing everything

```bash
# Remove individual containers
podman rm -f ollama-sandbox qdrant hermes-agent open-webui kokoro

# Remove built images
podman image rm ollama-vulkan-krunkit:v0.40.3 hermes-agent:latest

# Nuclear: remove the entire podman machine (deletes all containers, images, volumes)
podman machine stop && podman machine rm -f podman-machine-default

# Model data is on the host — remove manually if desired:
# rm -rf ~/.ollama ~/.colibri ~/.hermes ~/.qdrant ~/.open-webui
```

### setup.sh flags

| Flag | What it does |
|------|-------------|
| *(none)* | Builds ollama-vulkan image, starts ollama-sandbox with GPU |
| `--webui` | Also starts Open WebUI (browser chat at :3000) |
| `--hermes` | Pulls the qwen3 model into Ollama |
| `--hermes-agent` | Builds hermes-agent image, implies `--hermes` and `--qdrant` |
| `--colibri` | Verifies colibri GPU detection, prints usage instructions |
| `--colibri-model PATH` | Like `--colibri`, plus sets the container path to a specific model directory |
| `--qdrant` | Starts Qdrant vector database container |
| `--kokoro` | Starts Kokoro text-to-speech (CPU, OpenAI-compatible API) |
| `--all` | Enables all of the above |

### What setup.sh does (step by step)

1. **Host prerequisites** — installs `krunkit` via Homebrew if missing
2. **Podman machine** — creates/starts a podman machine with `--provider libkrun` (8 CPUs, 40 GB RAM, 100 GB disk), verifies GPU passthrough (`/dev/dri/renderD128`), fixes VM DNS resolution
3. **Image build** — builds `ollama-vulkan-krunkit:v0.40.3` from `Dockerfile` (multi-stage: AlmaLinux 9 + Go + CMake + shaderc from source + Ollama with Vulkan + colibri with Vulkan). First build takes ~15–20 min
4. **Network** — creates `ollama-net` podman network if it doesn't exist
5. **ollama-sandbox** — starts the container with `--device /dev/dri`, bind mounts, and environment config. Checks existing container config and only recreates if it differs
6. **Open WebUI** (`--webui`) — pulls and starts `open-webui` connected to ollama-sandbox
7. **qwen3 model** (`--hermes`) — runs `ollama pull qwen3` inside the container
8. **hermes-agent image** (`--hermes-agent`) — builds from `Dockerfile.hermes` (Python 3.11-slim + hermes-agent + qdrant-client + ddgs)
9. **Qdrant** (`--qdrant`) — pulls and starts `qdrant/qdrant:latest` with persistent storage
10. **colibri** (`--colibri`) — verifies Vulkan GPU detection, prints model download/usage instructions
11. **Kokoro TTS** (`--kokoro`) — pulls and starts `kokoro-fastapi-cpu` container for text-to-speech (CPU, localhost-only port 8880)

## Endpoints

| Service | Host URL | Container URL (on ollama-net) |
|---------|----------|-------------------------------|
| Ollama API | http://localhost:11435 | http://ollama-sandbox:11434 |
| Qdrant REST API | http://localhost:6333 | http://qdrant:6333 |
| Qdrant gRPC | localhost:6334 | qdrant:6334 |
| Qdrant Dashboard | http://localhost:6333/dashboard | — |
| Open WebUI | http://localhost:3000 | — |
| colibri API | http://localhost:8080 | http://ollama-sandbox:8080 |
| Kokoro TTS | http://localhost:8880/v1 (this Mac only) | http://kokoro:8880/v1 |

## Using hermes-agent

```bash
./hermes.sh            # interactive TUI
./hermes.sh --help     # hermes help
./hermes.sh --reconfigure   # back up and regenerate ~/.hermes/config.yaml, then start
```

Hermes reads the Ollama model list live, so newly pulled models show up on their own. `HERMES_MODEL`, `NVIDIA_API_KEY` and the colibri provider only reach the config when it is generated, so use `--reconfigure` after changing them.

`hermes.sh` does the following:
1. Checks that `ollama-sandbox` is running (required)
2. Warns if `qdrant` is not running (vector memory unavailable)
3. Generates `~/.hermes/config.yaml` on first run (points at `http://ollama-sandbox:11434/v1`, model `qwen3`)
4. Launches the hermes-agent container on `ollama-net` with bind mounts for git_code and hermes config
5. Passes `QDRANT_URL=http://qdrant:6333` as an environment variable

The hermes-agent container is ephemeral (`--rm`) — it is destroyed when you exit. Config persists in `~/.hermes/`, vector memory persists in `~/.qdrant/`.

### Web search

The hermes-agent image includes `ddgs` (DuckDuckGo search), which provides the `web_search` built-in tool. No API keys needed — DuckDuckGo has server-side rate limits but no auth. The container has full internet access through the podman VM's NAT.

## Using colibri (large MoE models)

colibri is always compiled into the ollama-sandbox image with Vulkan GPU support. Use `./colibri.sh` (a wrapper around `podman exec -it ollama-sandbox coli`):

```bash
./colibri.sh setup                                                       # download a model interactively
./colibri.sh chat --model /root/.colibri/<model>                         # interactive chat
./colibri.sh run "Hello" --model /root/.colibri/<model>                  # one-shot generation
./colibri.sh serve --model /root/.colibri/<model> --host 0.0.0.0 --port 8080  # OpenAI-compatible API
./colibri.sh import /root/.ollama/models/blobs/<blob>                    # import an Ollama GGUF
```

Models are stored in `~/.colibri` on the host (mounted at `/root/.colibri` in the container).

## Text-to-speech (Kokoro)

Kokoro is an OpenAI-compatible text-to-speech API running on CPU. The container is bound to `127.0.0.1` only (not reachable from other machines). Other containers on `ollama-net` reach it at `http://kokoro:8880/v1`.

### Setup

```bash
./setup.sh --kokoro
```

First run pulls the `ghcr.io/remsky/kokoro-fastapi-cpu:latest` image (~1 GB). The container starts with `--restart unless-stopped` and survives machine reboots.

### Quick test

```bash
curl -fsS http://localhost:8880/v1/audio/speech \
  -H 'Content-Type: application/json' \
  -d '{"model":"kokoro","input":"Hello there","voice":"af_heart","response_format":"mp3"}' \
  -o hello.mp3
afplay hello.mp3
```

### Generating speech from a text file

```bash
jq -n --rawfile t affirmations.txt \
  '{model:"kokoro",input:$t,voice:"af_heart",response_format:"mp3"}' |
  curl -fsS http://localhost:8880/v1/audio/speech \
    -H 'Content-Type: application/json' \
    -d @- -o affirmations.mp3
afplay affirmations.mp3
```

### API reference

The API follows the OpenAI `/v1/audio/speech` format:

| Field | Type | Description |
|-------|------|-------------|
| `model` | string | Always `"kokoro"` |
| `input` | string | Text to synthesise |
| `voice` | string | Voice ID (e.g. `af_heart`, `af_bella`, `am_adam`, `bf_emma`, `bm_lewis`) |
| `response_format` | string | `mp3`, `wav`, `opus`, `flac`, `aac`, or `pcm` |

### Open WebUI integration

Go to **Admin Settings → Audio → Text-to-Speech**, choose **OpenAI** and configure:

| Setting | Value |
|---------|-------|
| API URL | `http://kokoro:8880/v1` |
| API Key | any value (not checked) |
| Model | `kokoro` |
| Voice | `af_heart` |

### Hermes agent integration

From inside a hermes-agent session, Kokoro is reachable at `http://kokoro:8880/v1` (both containers are on `ollama-net`).

## Using Claude Code with Ollama models

`claude_qwen.sh` launches Claude Code pointed at the local Ollama API with the `qwen3.6-omni` model:

```bash
./claude_qwen.sh
```

This sets `ANTHROPIC_BASE_URL=http://localhost:11435` and an `Authorization` header so Claude Code uses the local Ollama instance instead of the Anthropic API.

## Custom model configuration

`Modelfile_simple` contains a custom Ollama Modelfile for Qwen 3.6 with a tuned system prompt (direct, no-fluff, sequential decomposition). To create it:

```bash
podman cp Modelfile_simple ollama-sandbox:/tmp/Modelfile_simple
podman exec -it ollama-sandbox ollama create qwen-custom -f /tmp/Modelfile_simple
```

## GPU verification

```bash
podman logs ollama-sandbox 2>&1 | grep 'inference compute'
# Expected: description="Virtio-GPU Venus (Apple M<N> ...)" total="<X> GiB"
```

To verify Vulkan inside the VM:

```bash
podman machine ssh podman-machine-default ls /dev/dri/renderD128
```

To verify colibri GPU detection:

```bash
podman exec ollama-sandbox coli plan --model /root/.colibri
```

## Performance

Paravirtualized GPU (Venus → Metal) is ~40× faster than CPU-only containers but slower than native Metal due to Vulkan translation overhead. Expect roughly ~50% of native Metal throughput — the tradeoff for full Linux sandbox isolation.

colibri's expert offloading adds disk I/O latency per token but enables models that would never fit in memory. Fast NVMe storage helps significantly.

## Key configuration

### Ollama environment variables (set in ollama-sandbox)

| Env var | Value | Purpose |
|---------|-------|---------|
| `OLLAMA_HOST` | `0.0.0.0:11434` | Listen on all interfaces inside container |
| `OLLAMA_VULKAN` | `1` | Enable Vulkan backend (required for Venus GPU path) |
| `OLLAMA_MAX_LOADED_MODELS` | `1` | Limit concurrent models to conserve VRAM |
| `OLLAMA_KEEP_ALIVE` | `5m` | Unload idle models after 5 minutes |
| `OLLAMA_CONTEXT_LENGTH` | `8192` (or `65536` with `--hermes-agent`) | Cap context window to prevent OOM on virtio-gpu buffer allocation |
| `OLLAMA_FLASH_ATTENTION` | `1` | Flash attention to reduce VRAM for KV cache |
| `OLLAMA_KV_CACHE_TYPE` | `q8_0` | Quantized KV cache for further VRAM savings |

### colibri environment variables (set in ollama-sandbox)

| Env var | Value | Purpose |
|---------|-------|---------|
| `COLI_VULKAN` | `1` | Enable colibri Vulkan GPU backend |
| `COLI_VK_DENSE` | `1` | Run dense layers on GPU |
| `COLI_VK_ATTN` | `1` | Run attention on GPU |
| `COLI_NO_OMP_TUNE` | `1` | Disable OpenMP auto-tuning |
| `COLI_VK_SHADERS` | `/usr/local/libexec/colibri/shaders` | Path to pre-compiled Vulkan shaders |

### Podman machine configuration

| Setting | Value | Notes |
|---------|-------|-------|
| Provider | `libkrun` | Required for GPU passthrough (not `applehv`) |
| CPUs | 8 | Shared with all containers |
| Memory | 40960 MB (~40 GB) | Needed for large models |
| Disk | 100 GB | Model storage + container images |
| GPU device | `--device /dev/dri` | **Critical** — without this, inference is CPU-only |

## File reference

| File | Purpose |
|------|---------|
| `setup.sh` | Main orchestrator — builds images, creates/manages all containers |
| `Dockerfile` | Multi-stage build for ollama-vulkan-krunkit image (Ollama + colibri + Vulkan) |
| `Dockerfile.hermes` | Lightweight image for hermes-agent (Python 3.11 + hermes-agent + qdrant-client + ddgs) |
| `entrypoint.sh` | Container entrypoint — starts ollama serve and optionally colibri serve |
| `hermes.sh` | Convenience wrapper to launch hermes-agent container |
| `colibri.sh` | Convenience wrapper to run colibri commands in ollama-sandbox |
| `claude_qwen.sh` | Launches Claude Code using local Ollama API with Qwen model |
| `Modelfile_simple` | Custom Ollama Modelfile for Qwen 3.6 with tuned system prompt |

## Slimming down the Hermes system prompt

Hermes ships with 53 builtin skills enabled by default. Each injects tool schemas into the system prompt, totalling ~56 KB (~15K tokens). On local models (especially MoE models via colibri), this massive prompt causes multi-minute cold starts because every token must be prefilled through the expert routing layers.

Check current prompt size:

```bash
podman exec hermes-agent hermes prompt-size
```

### Nuclear option: remove all bundled skills

```bash
podman exec hermes-agent hermes skills opt-out --remove --yes
```

Then restart hermes (`Ctrl+C` your `./hermes.sh` and rerun it). This drops the prompt from ~15K to ~4–5K tokens, cutting cold-start prefill time by roughly 2/3.

### Reinstall only what you need

```bash
# Re-enable bundled skill seeding (if you want to cherry-pick)
podman exec hermes-agent hermes skills opt-in

# Install specific skills
podman exec hermes-agent hermes skills install github
podman exec hermes-agent hermes skills install codebase-inspection
```

### List / verify

```bash
podman exec hermes-agent hermes skills list       # see what's installed
podman exec hermes-agent hermes prompt-size        # confirm token savings
```

## Troubleshooting

**GPU not detected:**
```bash
# Check VM has GPU device
podman machine ssh podman-machine-default ls /dev/dri/renderD128

# If missing, the machine is likely using applehv instead of libkrun
podman machine stop podman-machine-default
podman machine rm -f podman-machine-default
./setup.sh  # will recreate with --provider libkrun
```

**DNS issues in VM:**
```bash
# setup.sh patches this automatically, but if pulls fail:
podman machine ssh podman-machine-default "echo 'nameserver 1.1.1.1' | sudo tee /etc/resolv.conf"
```

**Container config drift:**
`setup.sh` detects when a running container's configuration (image version, ports, env vars, mounts) differs from the desired config and automatically recreates it. A larger context length and the colibri model set by earlier `--hermes-agent` / `--colibri` runs are kept when you omit those flags; to reset them, run `podman rm -f ollama-sandbox` before `./setup.sh`.

**Podman machine config drift:**
`setup.sh` stops the machine and resizes it in place. If that isn't possible (wrong provider, or a smaller disk), it asks before deleting and recreating it, because that removes every container, image and volume in the machine.

**Qdrant data location:**
All vector data is at `~/.qdrant/storage/` on the host. Deleting this directory destroys all collections. The container itself is stateless.

**Kokoro not responding:**
```bash
# Check container is running
podman ps | grep kokoro

# View logs
podman logs kokoro

# Kokoro takes ~30s to load voices on first start. Wait and retry.
curl -fsS http://localhost:8880/v1/audio/speech \
  -H 'Content-Type: application/json' \
  -d '{"model":"kokoro","input":"test","voice":"af_heart","response_format":"mp3"}' \
  -o /dev/null && echo "OK" || echo "Not ready"
```
