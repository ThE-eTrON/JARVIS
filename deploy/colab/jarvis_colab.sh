#!/usr/bin/env bash
# Runs the JARVIS backend (jv-api + jv-brain + Ollama) natively on a Google Colab VM and puts jv-api
# on the internet through a Cloudflare Tunnel. Colab has no Docker, so this does what
# docker-compose.yml does, by hand. The notebook next to this file drives it; see README.md here.
#
#   jarvis_colab.sh up       install what is missing, restore the vault, start everything
#   jarvis_colab.sh status   health of each part + the public URL
#   jarvis_colab.sh invite [--admin]   one-time code to register another device
#   jarvis_colab.sh sync     copy the vault to Google Drive now
#   jarvis_colab.sh stop     final Drive sync, then stop every process this script started
#
# Settings (environment variables; the notebook fills them from Colab secrets):
#   JARVIS_JWT_SECRET      signs device tokens. Keep it the same across sessions or phones must
#                          re-register. Empty: generated once and kept with the vault on Drive.
#   CF_TUNNEL_TOKEN        Cloudflare named-tunnel token (stable hostname). Empty: a random
#                          https://<words>.trycloudflare.com quick tunnel that changes each session.
#   JARVIS_DRIVE_DIR       persistent copy of the vault, e.g. /content/drive/MyDrive/JARVIS.
#                          Empty: the vault lives only on this VM and is lost when it is recycled.
#   JARVIS_LLM_MODEL       default qwen3:8b with a GPU, qwen3:4b without (must be tool-capable).
#   JARVIS_EMBEDDING_MODEL default nomic-embed-text
#   JARVIS_TIMEZONE        default Asia/Kolkata
#   JARVIS_COLAB_HOME      runtime folder, default /content/jarvis
set -euo pipefail

SELF="$(realpath "${BASH_SOURCE[0]}")"
REPO_DIR="$(cd "$(dirname "$SELF")/../.." && pwd)"
HOME_DIR="${JARVIS_COLAB_HOME:-/content/jarvis}"
VAULT="$HOME_DIR/vault"
BACKUPS="$HOME_DIR/backups"
LOGS="$HOME_DIR/logs"
RUN="$HOME_DIR/run"
VENVS="$HOME_DIR/venv"
BIN="$HOME_DIR/bin"
DRIVE_DIR="${JARVIS_DRIVE_DIR:-}"
BRAIN_USER=jvbrain
SHARED_GROUP=jarvis
SYNC_EVERY_SECONDS=300

API_PORT=8000
BRAIN_PORT=8001
OLLAMA_ADDR=127.0.0.1:11434

log() { printf '\033[1;36m[jarvis]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[jarvis] %s\033[0m\n' "$*" >&2; }
die() { printf '\033[1;31m[jarvis] %s\033[0m\n' "$*" >&2; exit 1; }

have_gpu() { command -v nvidia-smi >/dev/null 2>&1 && nvidia-smi -L >/dev/null 2>&1; }

pid_alive() { [[ -f "$RUN/$1.pid" ]] && kill -0 "$(cat "$RUN/$1.pid")" 2>/dev/null; }

# Starts a background process in its own session so it outlives the notebook cell.
spawn() {
  local name=$1; shift
  if pid_alive "$name"; then log "$name already running (pid $(cat "$RUN/$name.pid"))"; return; fi
  setsid "$@" >>"$LOGS/$name.log" 2>&1 < /dev/null &
  echo $! > "$RUN/$name.pid"
}

wait_http() { # url seconds name
  local url=$1 secs=$2 name=$3
  for _ in $(seq "$secs"); do
    if curl -fs -o /dev/null --max-time 3 "$url"; then return 0; fi
    sleep 1
  done
  warn "$name did not answer at $url within ${secs}s. Last log lines:"
  tail -n 40 "$LOGS/$name.log" >&2 || true
  return 1
}

# ---------------------------------------------------------------- install

install_system() {
  local need=()
  for c in curl rsync zstd setpriv; do command -v "$c" >/dev/null || need+=("$c"); done
  if ((${#need[@]})); then
    log "apt: installing ${need[*]}"
    local pkgs=()
    for c in "${need[@]}"; do [[ $c == setpriv ]] && pkgs+=(util-linux) || pkgs+=("$c"); done
    apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${pkgs[@]}" pciutils >/dev/null
  fi
}

install_ollama() {
  if ! command -v ollama >/dev/null; then
    log "installing Ollama"
    curl -fsSL https://ollama.com/install.sh | sh >"$LOGS/ollama-install.log" 2>&1 \
      || { tail -n 20 "$LOGS/ollama-install.log" >&2; die "Ollama install failed"; }
  fi
}

install_cloudflared() {
  if [[ ! -x "$BIN/cloudflared" ]]; then
    log "installing cloudflared"
    curl -fsSL -o "$BIN/cloudflared" \
      https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64
    chmod 755 "$BIN/cloudflared"
  fi
}

make_venv() { # name requirements-file
  local dir="$VENVS/$1" req=$2 stamp
  stamp="$(sha256sum "$req" | cut -c1-16)"
  if [[ -f "$dir/.req-$stamp" ]]; then return; fi
  log "python deps for $1 (first run takes a minute or two)"
  command -v uv >/dev/null || python3 -m pip install -q uv
  rm -rf "$dir"
  uv venv -q --python "$(command -v python3)" "$dir"
  VIRTUAL_ENV="$dir" uv pip install -q -r "$req"
  touch "$dir/.req-$stamp"
}

# ---------------------------------------------------------------- vault + permissions

restore_from_drive() {
  [[ -n $DRIVE_DIR ]] || { warn "JARVIS_DRIVE_DIR not set: the vault is NOT persisted and is lost when this VM is recycled."; return; }
  [[ -d $(dirname "$DRIVE_DIR") ]] || die "JARVIS_DRIVE_DIR parent $(dirname "$DRIVE_DIR") does not exist. Is Google Drive mounted?"
  mkdir -p "$DRIVE_DIR/vault" "$DRIVE_DIR/backups"
  if [[ -f $RUN/restored ]]; then return; fi
  log "restoring vault from $DRIVE_DIR (only the first 'up' of a VM does this)"
  rsync -a --no-perms --no-owner --no-group "$DRIVE_DIR/vault/" "$VAULT/"
  rsync -a --no-perms --no-owner --no-group "$DRIVE_DIR/backups/" "$BACKUPS/"
  touch "$RUN/restored"
}

# jv-brain must never read Secrets/ or system/ (devices, setup secret). In Docker an empty tmpfs is
# laid over both; here the brain runs as its own user and those two folders are root-only. The rest
# of the vault is group-writable for both processes (setgid dirs, umask 002), since approved agent
# tools write notes there. tools.safe_path() stays the primary guard, as in Docker.
setup_permissions() {
  getent group "$SHARED_GROUP" >/dev/null || groupadd --system "$SHARED_GROUP"
  id "$BRAIN_USER" >/dev/null 2>&1 || useradd --system --no-create-home --gid "$SHARED_GROUP" --shell /usr/sbin/nologin "$BRAIN_USER"
  mkdir -p "$VAULT/Secrets" "$VAULT/system" /app/data
  chgrp -R "$SHARED_GROUP" "$VAULT"
  chmod -R g+rwX "$VAULT"
  find "$VAULT" -type d -exec chmod g+s {} +
  for d in Secrets system; do
    chown -R root:root "$VAULT/$d"
    chmod -R go-rwx "$VAULT/$d"
  done
  chmod 755 "$HOME_DIR"
  chown "$BRAIN_USER:$SHARED_GROUP" /app/data
}

jwt_secret() {
  if [[ -n ${JARVIS_JWT_SECRET:-} ]]; then printf '%s' "$JARVIS_JWT_SECRET"; return; fi
  local keep="${DRIVE_DIR:-$HOME_DIR}/jwt_secret"
  if [[ ! -s $keep ]]; then
    warn "JARVIS_JWT_SECRET not set: generating one and keeping it in $keep"
    (umask 077; python3 -c 'import secrets; print(secrets.token_urlsafe(48))' > "$keep")
  fi
  tr -d '\n' < "$keep"
}

# ---------------------------------------------------------------- processes

# The brain's text chunker loads tiktoken's cl100k_base at startup, which downloads it the first
# time. Fetch it once here, as root, into a cache the brain user can read. With that, neither
# service needs the internet: both talk only to 127.0.0.1, and env -i gives them no proxy settings.
prefetch_tiktoken() {
  local cache="$HOME_DIR/tiktoken"
  mkdir -p "$cache"
  TIKTOKEN_CACHE_DIR="$cache" "$VENVS/brain/bin/python" -c 'import tiktoken; tiktoken.get_encoding("cl100k_base")' \
    || die "could not download the tiktoken encoding"
  chmod -R a+rX "$cache"
}

start_ollama() {
  local models="$HOME_DIR/ollama-models"
  mkdir -p "$models"
  spawn ollama env OLLAMA_HOST="$OLLAMA_ADDR" OLLAMA_MODELS="$models" \
    OLLAMA_FLASH_ATTENTION=1 OLLAMA_KEEP_ALIVE=30m ollama serve
  wait_http "http://$OLLAMA_ADDR/api/tags" 60 ollama
  local m
  for m in "$LLM_MODEL" "$EMBED_MODEL"; do
    if ! grep -qx -e "$m" -e "$m:latest" < <(OLLAMA_HOST="$OLLAMA_ADDR" ollama list | awk 'NR>1{print $1}'); then
      log "pulling $m"
      OLLAMA_HOST="$OLLAMA_ADDR" ollama pull "$m" >>"$LOGS/ollama-pull.log" 2>&1 \
        || { tail -n 5 "$LOGS/ollama-pull.log" >&2; die "could not pull $m"; }
    fi
  done
}

start_brain() {
  # The brain's user must be able to walk every parent of the venv, the code and the vault.
  local p
  for p in "$VENVS/brain/bin/uvicorn" "$REPO_DIR/brain/app/api.py" "$VAULT"; do
    setpriv --reuid="$BRAIN_USER" --regid="$SHARED_GROUP" --init-groups test -r "$p" \
      || die "user $BRAIN_USER cannot read $p: every parent folder needs o+x (put JARVIS_COLAB_HOME and the repo under /content)"
  done
  # The same list as docker-compose.yml's brain service: no JWT secret, no jobs secret.
  prefetch_tiktoken
  spawn brain setpriv --reuid="$BRAIN_USER" --regid="$SHARED_GROUP" --init-groups \
    env -i PATH="$VENVS/brain/bin:/usr/bin:/bin" HOME=/tmp LANG=C.UTF-8 \
      TIKTOKEN_CACHE_DIR="$HOME_DIR/tiktoken" \
      JARVIS_VAULT_PATH="$VAULT" \
      JARVIS_OLLAMA_URL="http://$OLLAMA_ADDR" \
      JARVIS_EMBEDDING_MODEL="$EMBED_MODEL" \
      JARVIS_LLM_MODEL="$LLM_MODEL" \
      JARVIS_FORM_MODEL="${JARVIS_FORM_MODEL:-}" \
      JARVIS_LOG_LEVEL="${JARVIS_LOG_LEVEL:-INFO}" \
      JARVIS_NUM_CTX="${JARVIS_NUM_CTX:-8192}" \
      JARVIS_AGENT_THINK="${JARVIS_AGENT_THINK:-false}" \
      JARVIS_HYBRID_SEARCH="${JARVIS_HYBRID_SEARCH:-true}" \
      JARVIS_VECTOR_BACKEND=sqlite \
      JARVIS_MEMORY_EXTRACTION="${JARVIS_MEMORY_EXTRACTION:-true}" \
      JARVIS_TRACE_TEXT="${JARVIS_TRACE_TEXT:-false}" \
      JARVIS_TIMEZONE="${JARVIS_TIMEZONE:-Asia/Kolkata}" \
      JARVIS_DIGEST_TIME="${JARVIS_DIGEST_TIME:-07:30}" \
      JARVIS_NTFY_URL="${JARVIS_NTFY_URL:-}" \
    bash -c "umask 002; cd '$REPO_DIR/brain' && exec uvicorn app.api:app --host 127.0.0.1 --port $BRAIN_PORT"
  wait_http "http://127.0.0.1:$BRAIN_PORT/brain/status" 120 brain
}

start_api() {
  local secret; secret="$(jwt_secret)"
  # The JWT secret goes through the environment, never argv, so `ps` does not show it.
  spawn api env -i PATH="$VENVS/api/bin:/usr/bin:/bin" HOME=/root LANG=C.UTF-8 \
      JARVIS_VAULT_PATH="$VAULT" \
      JARVIS_JWT_SECRET="$secret" \
      JARVIS_BRAIN_URL="http://127.0.0.1:$BRAIN_PORT" \
      JARVIS_BACKUP_PATH="$BACKUPS" \
      JARVIS_BACKUP_INTERVAL_HOURS="${JARVIS_BACKUP_INTERVAL_HOURS:-24}" \
      JARVIS_BACKUP_KEEP="${JARVIS_BACKUP_KEEP:-10}" \
      JARVIS_MAX_UPLOAD_MB="${JARVIS_MAX_UPLOAD_MB:-100}" \
      JARVIS_MAX_DEVICES="${JARVIS_MAX_DEVICES:-5}" \
      JARVIS_LOG_LEVEL="${JARVIS_LOG_LEVEL:-INFO}" \
      JARVIS_JOBS_URL=http://127.0.0.1:8002 \
    bash -c "umask 002; cd '$REPO_DIR/server' && exec uvicorn app.main:app --host 127.0.0.1 --port $API_PORT --proxy-headers --forwarded-allow-ips 127.0.0.1"
  wait_http "http://127.0.0.1:$API_PORT/health" 60 api
}

start_tunnel() {
  if [[ -n ${CF_TUNNEL_TOKEN:-} ]]; then
    log "starting Cloudflare named tunnel"
    rm -f "$RUN/quick_url"
    # TUNNEL_TOKEN in the environment, not on the command line.
    spawn tunnel env TUNNEL_TOKEN="$CF_TUNNEL_TOKEN" "$BIN/cloudflared" tunnel --no-autoupdate run
    for _ in $(seq 30); do grep -q "Registered tunnel connection" "$LOGS/tunnel.log" 2>/dev/null && return; sleep 1; done
    warn "tunnel has not registered a connection yet; see $LOGS/tunnel.log"
  else
    log "no CF_TUNNEL_TOKEN: starting a temporary trycloudflare.com tunnel"
    : > "$LOGS/tunnel.log"
    spawn tunnel "$BIN/cloudflared" tunnel --no-autoupdate --url "http://127.0.0.1:$API_PORT"
    local url=""
    for _ in $(seq 40); do
      url="$(grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' "$LOGS/tunnel.log" | grep -v '//api\.' | head -n1 || true)"
      [[ -n $url ]] && break; sleep 1
    done
    [[ -n $url ]] && echo "$url" > "$RUN/quick_url" || warn "no trycloudflare URL yet; see $LOGS/tunnel.log"
  fi
}

# Vault -> Drive every few minutes. Never pushes an empty vault over a full Drive copy.
sync_to_drive() {
  [[ -n $DRIVE_DIR && -f $RUN/restored ]] || return 0
  if [[ -f $DRIVE_DIR/vault/system/devices.json && ! -f $VAULT/system/devices.json ]]; then
    warn "local vault has no devices.json but Drive does: refusing to sync (would wipe Drive)"; return 1
  fi
  rsync -a --delete --no-perms --no-owner --no-group "$VAULT/" "$DRIVE_DIR/vault/"
  rsync -a --no-perms --no-owner --no-group "$BACKUPS/" "$DRIVE_DIR/backups/"
  date -u +%FT%TZ > "$RUN/last_sync"
}

start_sync_loop() {
  [[ -n $DRIVE_DIR ]] || return 0
  spawn drive-sync bash -c "while sleep $SYNC_EVERY_SECONDS; do '$SELF' sync || true; done"
}

public_url() {
  if [[ -n ${JARVIS_PUBLIC_URL:-} ]]; then echo "$JARVIS_PUBLIC_URL"
  elif [[ -f $RUN/quick_url ]]; then cat "$RUN/quick_url"
  else echo "(named tunnel: the hostname you routed to it in Cloudflare)"; fi
}

# ---------------------------------------------------------------- commands

cmd_up() {
  [[ $EUID -eq 0 ]] || die "run as root (Colab cells already are)"
  mkdir -p "$VAULT" "$BACKUPS" "$LOGS" "$RUN" "$VENVS" "$BIN"
  if have_gpu; then LLM_MODEL="${JARVIS_LLM_MODEL:-qwen3:8b}"; else
    LLM_MODEL="${JARVIS_LLM_MODEL:-qwen3:4b}"; warn "no GPU: answers will be slow. Runtime > Change runtime type > T4 GPU."; fi
  EMBED_MODEL="${JARVIS_EMBEDDING_MODEL:-nomic-embed-text}"

  install_system
  install_ollama
  install_cloudflared
  make_venv api "$REPO_DIR/server/requirements.txt"
  make_venv brain "$REPO_DIR/brain/requirements.txt"
  restore_from_drive
  setup_permissions

  start_ollama
  start_brain
  start_api
  start_tunnel
  start_sync_loop
  cmd_status
}

cmd_status() {
  local s
  for s in ollama brain api tunnel drive-sync; do
    if pid_alive "$s"; then printf '  %-11s running\n' "$s"; else printf '  %-11s stopped\n' "$s"; fi
  done
  printf '  %-11s %s\n' health "$(curl -fsS --max-time 3 "http://127.0.0.1:$API_PORT/health" 2>/dev/null || echo unreachable)"
  printf '  %-11s %s\n' brain "$(curl -fsS --max-time 6 "http://127.0.0.1:$BRAIN_PORT/brain/status" 2>/dev/null || echo unreachable)"
  [[ -f $RUN/last_sync ]] && printf '  %-11s %s\n' last-sync "$(cat "$RUN/last_sync")"
  echo
  log "Server URL for the app: $(public_url)"
  if [[ -f $VAULT/system/setup_secret.txt ]]; then
    log "First-device setup secret (single use): $(cat "$VAULT/system/setup_secret.txt")"
  else
    log "Devices already registered. Another device: '$SELF invite' (or 'invite --admin' to re-register an admin)."
  fi
}

cmd_invite() {
  (cd "$REPO_DIR/server" && JARVIS_VAULT_PATH="$VAULT" JARVIS_JWT_SECRET="$(jwt_secret)" \
    "$VENVS/api/bin/python" -m app.invite "$@")
}

cmd_stop() {
  sync_to_drive || true
  local s
  for s in tunnel api brain ollama drive-sync; do
    if pid_alive "$s"; then kill -- -"$(cat "$RUN/$s.pid")" 2>/dev/null || kill "$(cat "$RUN/$s.pid")" 2>/dev/null || true; fi
    rm -f "$RUN/$s.pid"
  done
  log "stopped"
}

case "${1:-up}" in
  up) cmd_up ;;
  status) cmd_status ;;
  invite) shift; cmd_invite "$@" ;;
  sync) sync_to_drive && log "vault copied to $DRIVE_DIR" ;;
  stop) cmd_stop ;;
  *) die "usage: $0 up|status|invite [--admin]|sync|stop" ;;
esac
