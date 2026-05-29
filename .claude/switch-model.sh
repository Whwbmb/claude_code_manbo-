#!/usr/bin/env bash
# Quick switch between Claude (Anthropic) and DeepSeek models.
# Usage:
#   ./switch-model.sh claude       -> use Claude (caveman on)
#   ./switch-model.sh deepseek     -> use DeepSeek direct (caveman on, opus-4-1 -> v4-pro, NO thinking)
#   ./switch-model.sh deepseek-proxy -> use DeepSeek via local proxy (caveman on, deepseek-v4-pro + thinking)
#   ./switch-model.sh              -> show current

set -e
DIR="$(cd "$(dirname "$0")" && pwd)"
TARGET="$DIR/settings.json"
CLAUDE_SRC="$DIR/settings.claude.json"
DEEPSEEK_SRC="$DIR/settings.deepseek.json"
PROXY_SRC="$DIR/settings.proxy.json"
PROXY_SCRIPT="$DIR/deepseek-proxy.mjs"
PROXY_LOG="$DIR/deepseek-proxy.log"
PROXY_PORT=8787

current() {
  if grep -q "127.0.0.1:$PROXY_PORT" "$TARGET" 2>/dev/null; then
    echo "DeepSeek-Proxy"
  elif grep -q 'api.deepseek.com' "$TARGET" 2>/dev/null; then
    echo "DeepSeek"
  elif grep -q '"model": "opus"' "$TARGET" 2>/dev/null; then
    echo "Claude"
  else
    echo "unknown"
  fi
}

start_proxy() {
  if ss -ltn 2>/dev/null | grep -q "127.0.0.1:$PROXY_PORT"; then
    echo "  proxy already running on :$PROXY_PORT"
    return 0
  fi
  local NODE
  NODE="$(command -v node 2>/dev/null || echo /home/kali/.nvm/versions/node/v20.20.2/bin/node)"
  nohup "$NODE" "$PROXY_SCRIPT" > "$PROXY_LOG" 2>&1 &
  disown 2>/dev/null || true
  sleep 1
  if ss -ltn 2>/dev/null | grep -q "127.0.0.1:$PROXY_PORT"; then
    echo "  proxy started on :$PROXY_PORT (log: $PROXY_LOG)"
  else
    echo "  WARNING: proxy did not come up — check $PROXY_LOG"
  fi
}

case "${1:-}" in
  claude)
    if [[ "$(current)" == "Claude" ]]; then
      echo "Already using Claude, skip."
      exit 0
    fi
    cp "$CLAUDE_SRC" "$TARGET"
    echo "Switched to Claude (caveman on, Anthropic API)"
    echo "RESTART Claude Code now — settings load only at startup."
    ;;

  deepseek|ds)
    if [[ "$(current)" == "DeepSeek" ]]; then
      echo "Already using DeepSeek, skip."
      exit 0
    fi
    cp "$DEEPSEEK_SRC" "$TARGET"
    echo "Switched to DeepSeek (caveman ON, opus slot -> deepseek-v4-pro)"
    echo "RESTART Claude Code now — settings load only at startup."
    ;;

  deepseek-proxy|dsp)
    start_proxy
    cp "$PROXY_SRC" "$TARGET"
    echo "Switched to DeepSeek via PROXY (caveman ON, deepseek-v4-pro + adaptive thinking)"
    echo "RESTART Claude Code now — settings load only at startup."
    echo "(Proxy keeps running in background; switching to claude/deepseek does not stop it.)"
    ;;

  status|"")
    echo "Current model: $(current)"
    case "$(current)" in
      Claude)
        echo "  env: Anthropic (all blank)"
        echo "  caveman: on" ;;
      DeepSeek-Proxy)
        echo "  env: local proxy http://127.0.0.1:$PROXY_PORT -> DeepSeek"
        echo "  opus slot -> deepseek-v4-pro + adaptive thinking (proxy fixes role:system)"
        echo "  caveman: on"
        if ss -ltn 2>/dev/null | grep -q "127.0.0.1:$PROXY_PORT"; then
          echo "  proxy: running on :$PROXY_PORT"
        else
          echo "  proxy: NOT running — run 'switch-model.sh proxy' again"
        fi ;;
      *)
        echo "  env: DeepSeek (https://api.deepseek.com/anthropic)"
        echo "  opus slot -> claude-opus-4-1-20250805 -> deepseek-v4-pro (no thinking)"
        echo "  caveman: on" ;;
    esac
    ;;

  *)
    echo "Usage: switch-model.sh [claude|deepseek|deepseek-proxy|status]"
    exit 1
    ;;
esac
