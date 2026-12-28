#!/usr/bin/env bash
# Convenience wrapper: runs hermes-agent inside a container on the ollama-net network.
# Usage:
#   ./hermes.sh            # interactive TUI
#   ./hermes.sh --help     # hermes help
#   ./hermes.sh --reconfigure   # back up and regenerate config, then start
#
# Config is generated on first run and persisted in ~/.hermes/. HERMES_MODEL,
# NVIDIA_API_KEY and colibri only reach the config when it is generated.
set -euo pipefail

OLLAMA_CONTAINER="ollama-sandbox"
HERMES_IMAGE="hermes-agent:latest"
NETWORK_NAME="ollama-net"
OLLAMA_PORT="11434"
GIT_DIR="$HOME/Documents/git_code"
HERMES_DATA_DIR="$HOME/.hermes"
HERMES_MODEL_OVERRIDE="${HERMES_MODEL:-}"
HERMES_MODEL="${HERMES_MODEL:-qwen3}"

if ! podman ps --format '{{.Names}}' 2>/dev/null | grep -qx "$OLLAMA_CONTAINER"; then
  echo "Container '$OLLAMA_CONTAINER' is not running. Run ./setup.sh first." >&2
  exit 1
fi

mkdir -p "$HERMES_DATA_DIR"

CONTAINER_URL="http://${OLLAMA_CONTAINER}:${OLLAMA_PORT}/v1"

if [[ "${1:-}" == "--reconfigure" ]]; then
  shift
  if [[ -f "$HERMES_DATA_DIR/config.yaml" ]]; then
    BACKUP="$HERMES_DATA_DIR/config.yaml.$(date +%Y%m%d%H%M%S)"
    mv "$HERMES_DATA_DIR/config.yaml" "$BACKUP"
    echo "[INFO]  Old config saved → $BACKUP"
  fi
elif [[ -n "$HERMES_MODEL_OVERRIDE" && -f "$HERMES_DATA_DIR/config.yaml" ]]; then
  echo "[WARN]  HERMES_MODEL is ignored: config.yaml already exists. Use ./hermes.sh --reconfigure to apply it." >&2
fi

if [[ ! -f "$HERMES_DATA_DIR/config.yaml" ]]; then
  echo "[INFO]  Writing Hermes config → $HERMES_DATA_DIR/config.yaml"
  cat > "$HERMES_DATA_DIR/config.yaml" <<YAML
model:
  default: ${HERMES_MODEL}
  provider: custom
  api_key: "ollama"
  base_url: "${CONTAINER_URL}"
  context_length: 131072
  ollama_num_ctx: 65536
YAML
  # Build providers block — always includes ollama, conditionally colibri + nvidia
  HAS_COLIBRI=false
  if podman inspect "$OLLAMA_CONTAINER" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null | grep -q '^COLIBRI_MODEL=.'; then
    HAS_COLIBRI=true
    COLIBRI_URL="http://${OLLAMA_CONTAINER}:8080/v1"
  fi

  # Hermes only lists a provider's live models if it has an api_key; Ollama ignores the value.
  cat >> "$HERMES_DATA_DIR/config.yaml" <<YAML
providers:
  ollama-launch:
    api: ${CONTAINER_URL}
    api_key: "ollama"
    default_model: ${HERMES_MODEL}
    context_length: 131072
    name: Ollama
YAML
  if $HAS_COLIBRI; then
    cat >> "$HERMES_DATA_DIR/config.yaml" <<YAML
  colibri:
    api: ${COLIBRI_URL}
    default_model: qwen3.6-colibri
    name: Colibri
YAML
    echo "[INFO]  Added colibri provider (${COLIBRI_URL})"
  fi
  if [[ -n "${NVIDIA_API_KEY:-}" ]]; then
    cat >> "$HERMES_DATA_DIR/config.yaml" <<YAML
  nvidia:
    api: https://integrate.api.nvidia.com/v1
    api_key: "${NVIDIA_API_KEY}"
    default_model: deepseek-ai/deepseek-v4.1-flash
    name: NVIDIA NIM
    models:
      - deepseek-ai/deepseek-v4.1-flash
      - deepseek-ai/deepseek-r1
      - meta/llama-4-maverick-17b-128e-instruct
      - meta/llama-4-scout-17b-16e-instruct
      - qwen/qwen3-235b-a22b
      - nvidia/llama-3.1-nemotron-ultra-253b-v1
YAML
    echo "[INFO]  Added nvidia provider with free-tier models"
  fi
elif ! grep -q "$CONTAINER_URL" "$HERMES_DATA_DIR/config.yaml"; then
  echo "[INFO]  Patching config URLs for container network..."
  sed -i.bak \
    -e "s|http://127\.0\.0\.1:[0-9][0-9]*/v1|${CONTAINER_URL}|g" \
    -e "s|http://localhost:[0-9][0-9]*/v1|${CONTAINER_URL}|g" \
    "$HERMES_DATA_DIR/config.yaml"
  rm -f "$HERMES_DATA_DIR/config.yaml.bak"
fi

if ! podman ps --format '{{.Names}}' 2>/dev/null | grep -qx "qdrant"; then
  echo "[WARN]  Qdrant container is not running. Vector memory unavailable. Run ./setup.sh --qdrant" >&2
fi

podman rm -f hermes-agent 2>/dev/null || true

exec podman run --rm -it \
  --name hermes-agent \
  --network "$NETWORK_NAME" \
  --mount type=bind,src="$GIT_DIR",target=/root/git_code,rw=true \
  --mount type=bind,src="$HERMES_DATA_DIR",target=/root/.hermes,rw=true \
  -e QDRANT_URL="http://qdrant:6333" \
  ${NVIDIA_API_KEY:+-e NVIDIA_API_KEY="$NVIDIA_API_KEY"} \
  "$HERMES_IMAGE" "$@"
