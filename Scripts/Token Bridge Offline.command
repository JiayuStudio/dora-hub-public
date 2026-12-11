#!/bin/bash
set -euo pipefail
umask 077
contents="$(cd "$(dirname "$0")/.." && pwd)"
bridge="$contents/MacOS/APIBridge"
support="${DORA_PUBLIC_LIBRARY:-$HOME/Library/Application Support/Dora Hub Public}"
export DORA_PUBLIC_LIBRARY="$support" HOME="$support/home" CFFIXED_USER_HOME="$support/home" ZDOTDIR="$support/home" CODEX_HOME="$support/offline-codex" CODEX_SQLITE_HOME="$support/offline-codex"
unset OPENAI_API_KEY CODEX_API_KEY OPENVIKING_API_KEY OPENVIKING_CONFIG_FILE CODEX_DESKTOP_MCP_BINDINGS
cli=""
for bundle in /Applications/ChatGPT.app /Applications/Codex.app; do
  candidate="$bundle/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
  if [[ -x "$candidate" ]]; then cli="$candidate"; break; fi
done
if [[ -z "$cli" ]]; then
  printf '%s\n' '未找到已安装的官方 Codex CLI。' >&2
  exit 2
fi
mkdir -p "$support/profiles" "$support/offline-codex" "$support/offline-workspace"
run_dir="$(mktemp -d "$support/profiles/signal-offline-XXXXXXXX")"
bridge_pid=""
cleanup() {
  if [[ -n "$bridge_pid" ]]; then kill "$bridge_pid" 2>/dev/null || true; wait "$bridge_pid" 2>/dev/null || true; fi
  rm -f "$run_dir/bridge-token" "$run_dir/catalog.json" "$run_dir/port" "$run_dir/route-status.json"
  rmdir "$run_dir" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
if ! "$bridge" --signal-local-catalog "$support" > "$run_dir/catalog.json"; then
  printf '%s\n' '本机 Granite 或推理后端尚未就绪。请在 Dora Hub Public 的本地模型页查看。' >&2
  exit 3
fi
token="$(uuidgen)"
printf '%s' "$token" > "$run_dir/bridge-token"
"$bridge" "$run_dir" "$support/offline-codex/auth.json" > "$run_dir/port" &
bridge_pid=$!
port=""
for ((attempt=0;attempt<100;attempt++)); do
  if [[ -s "$run_dir/port" ]]; then
    port="$(/usr/bin/sed -nE 's/^\{"port":([0-9]+)\}$/\1/p' "$run_dir/port")"
    if [[ -n "$port" ]]; then break; fi
  fi
  if ! kill -0 "$bridge_pid" 2>/dev/null; then break; fi
  sleep 0.1
done
if [[ -z "$port" ]]; then printf '%s\n' '离线模型桥未启动。' >&2; exit 4; fi
cd "$support/offline-workspace"
exec_args=(--model signal/local/granite
  -c 'model_provider="token_bridge_local"'
  -c 'model_providers.token_bridge_local.name="Token Bridge Offline"'
  -c "model_providers.token_bridge_local.base_url=\"http://127.0.0.1:$port/v1\""
  -c 'model_providers.token_bridge_local.env_key="TOKEN_BRIDGE_OFFLINE_TOKEN"'
  -c 'model_providers.token_bridge_local.wire_api="responses"'
  -c 'model_providers.token_bridge_local.requires_openai_auth=false'
  -c 'model_providers.token_bridge_local.request_max_retries=0'
  -c 'model_providers.token_bridge_local.stream_max_retries=0'
  -c "model_catalog_json=\"$run_dir/catalog.json\""
  -c 'web_search="disabled"'
  -c 'check_for_update_on_startup=false'
  -c 'analytics.enabled=false'
  -c 'feedback.enabled=false'
  -c 'skills.bundled.enabled=false'
  --disable multi_agent
  --disable goals
  --disable image_generation
  -c 'shell_environment_policy.exclude=["TOKEN_BRIDGE_OFFLINE_TOKEN"]' 
  -c 'sandbox_mode="workspace-write"'
  -c 'sandbox_workspace_write.network_access=false')
env -i HOME="$HOME" USER="$USER" PATH="/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
  TERM="${TERM:-xterm-256color}" LANG=en_US.UTF-8 TMPDIR="${TMPDIR:-/tmp}" \
  CODEX_HOME="$support/offline-codex" TOKEN_BRIDGE_OFFLINE_TOKEN="$token" "$cli" "${exec_args[@]}" "$@"
