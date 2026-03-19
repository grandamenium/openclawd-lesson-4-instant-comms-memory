#!/usr/bin/env bash
# fast-checker.sh - Real-time Telegram poller for OpenClawd Code
# Injects messages into the live Claude Code tmux session via paste-buffer
# Usage: fast-checker.sh <tmux_session> <project_dir>
#
# How it works:
#   1. Polls Telegram every 1 second via bus/check-telegram.sh
#   2. When messages arrive, formats them into a readable block
#   3. Injects the block directly into Claude's tmux input via paste-buffer
#   4. Claude receives the message instantly - no cron delay
#
# Lifecycle: started by agent-wrapper.sh after tmux session is created;
#            exits when tmux session dies

set -uo pipefail

TMUX_SESSION="$1"
PROJECT_DIR="$2"
BUS_DIR="${PROJECT_DIR}/bus"
LOG_DIR="${HOME}/.agent-logs"
LOG_FILE="${LOG_DIR}/fast-checker.log"

mkdir -p "${LOG_DIR}"

log() {
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) [fast-checker] $1" >> "$LOG_FILE"
}

log "Starting. Waiting for agent to finish bootstrapping..."

# Wait for agent to bootstrap (give it time to read files and set up)
sleep 30

log "Agent should be ready. Beginning poll loop."

# Inject a block of messages into the Claude Code session.
# Uses tmux paste-buffer for safe injection of any content
# (quotes, semicolons, newlines, etc. all handled correctly).
inject_messages() {
    local content="$1"
    local tmpfile
    tmpfile=$(mktemp /tmp/clawd-msg-XXXXXX.txt)
    printf '%s' "$content" > "$tmpfile"
    local byte_count
    byte_count=$(wc -c < "$tmpfile" | tr -d ' ')

    # load-buffer reads the file into tmux's paste buffer (handles raw bytes -
    # special chars, quotes, newlines all safe). paste-buffer uses bracketed
    # paste mode to inject the content directly into Claude's input field inline.
    # Enter submits.
    tmux load-buffer -b "clawd-msg" "$tmpfile"
    tmux paste-buffer -t "${TMUX_SESSION}:0.0" -b "clawd-msg"
    sleep 0.3  # Let paste content land in PTY buffer before sending Enter
    tmux send-keys -t "${TMUX_SESSION}:0.0" Enter
    rm -f "$tmpfile"

    log "Injected ${byte_count} bytes inline via paste-buffer"
}

# Main poll loop
cd "$PROJECT_DIR"
export PROJECT_DIR

while true; do
    # Exit if tmux session is gone
    if ! tmux has-session -t "${TMUX_SESSION}" 2>/dev/null; then
        log "Tmux session gone. Exiting."
        exit 0
    fi

    MESSAGE_BLOCK=""

    # --- Telegram ---
    TG_OUTPUT=$(bash "${BUS_DIR}/check-telegram.sh" 2>/dev/null || echo "")
    if [[ -n "$TG_OUTPUT" ]]; then
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            TYPE=$(echo "$line" | jq -r '.type // "message"' 2>/dev/null || echo "message")
            FROM=$(echo "$line" | jq -r '.from // "unknown"' 2>/dev/null || echo "unknown")
            TEXT=$(echo "$line" | jq -r '.text // ""' 2>/dev/null || echo "")
            CHAT_ID=$(echo "$line" | jq -r '.chat_id // ""' 2>/dev/null || echo "")

            if [[ "$TYPE" == "callback" ]]; then
                DATA=$(echo "$line" | jq -r '.callback_data // ""' 2>/dev/null || echo "")
                MSG_ID=$(echo "$line" | jq -r '.message_id // ""' 2>/dev/null || echo "")
                MESSAGE_BLOCK+="=== TELEGRAM CALLBACK from ${FROM} (chat_id:${CHAT_ID}) ===
callback_data: ${DATA}
message_id: ${MSG_ID}
Reply using: bash bus/send-telegram.sh ${CHAT_ID} \"<your reply>\"

"
            elif [[ "$TYPE" == "photo" ]]; then
                IMAGE_PATH=$(echo "$line" | jq -r '.image_path // ""' 2>/dev/null || echo "")
                MESSAGE_BLOCK+="=== TELEGRAM PHOTO from ${FROM} (chat_id:${CHAT_ID}) ===
caption: ${TEXT}
local_file: ${IMAGE_PATH}
Reply using: bash bus/send-telegram.sh ${CHAT_ID} \"<your reply>\"

"
            else
                MESSAGE_BLOCK+="=== TELEGRAM from ${FROM} (chat_id:${CHAT_ID}) ===
${TEXT}
Reply using: bash bus/send-telegram.sh ${CHAT_ID} \"<your reply>\"

"
            fi
        done <<< "$TG_OUTPUT"
    fi

    # --- Inject if anything found ---
    if [[ -n "$MESSAGE_BLOCK" ]]; then
        inject_messages "$MESSAGE_BLOCK"
    fi

    sleep 1
done
