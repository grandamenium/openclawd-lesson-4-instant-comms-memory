#!/usr/bin/env bash
# check-telegram.sh - Check for new Telegram messages
# Adapted for OpenClawd Code single-agent setup
# Uses TELEGRAM_BOT_TOKEN and TELEGRAM_ALLOWED_USER from environment
# Called by fast-checker.sh every second for real-time message delivery

set -euo pipefail

PROJECT_DIR="${PROJECT_DIR:-$(pwd)}"

# Source .env if it exists (for bot token)
{ set +x; } 2>/dev/null
if [[ -f "${PROJECT_DIR}/.env" ]]; then
    set -a; source "${PROJECT_DIR}/.env"; set +a
fi

if [[ -z "${TELEGRAM_BOT_TOKEN:-}" ]]; then
    exit 0  # No bot token configured, skip silently
fi

# Source shared Telegram helper
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/_telegram-curl.sh"

ALLOWED_USER="${TELEGRAM_ALLOWED_USER:-}"
OFFSET_FILE="${HOME}/.claude-telegram-offset"

# Read last offset
OFFSET=$(cat "${OFFSET_FILE}" 2>/dev/null || echo "0")

# Poll Telegram
RESPONSE=$(telegram_api_get "getUpdates?offset=${OFFSET}&timeout=5" 2>/dev/null || echo '{"ok":false}')

# Check if response is valid
if ! echo "${RESPONSE}" | jq -e '.ok' > /dev/null 2>&1; then
    exit 0
fi

# Filter messages
if [[ -n "${ALLOWED_USER}" ]]; then
    MESSAGES=$(echo "${RESPONSE}" | jq --arg uid "${ALLOWED_USER}" \
        '[.result[] | select(.message.from.id == ($uid | tonumber) or .callback_query.from.id == ($uid | tonumber))]')
else
    MESSAGES=$(echo "${RESPONSE}" | jq '[.result[]]')
fi

# Update offset
NEW_OFFSET=$(echo "${RESPONSE}" | jq '.result[-1].update_id + 1 // empty')
if [[ -n "${NEW_OFFSET}" ]]; then
    echo "${NEW_OFFSET}" > "${OFFSET_FILE}"
fi

MSG_COUNT=$(echo "${MESSAGES}" | jq 'length')

IMAGE_DIR="${PROJECT_DIR}/telegram-images"
mkdir -p "${IMAGE_DIR}"

if [[ "${MSG_COUNT}" -gt 0 ]]; then
    # Output regular text messages
    echo "${MESSAGES}" | jq -c '.[] | select(.message and .message.text) | {
        chat_id: .message.chat.id,
        from: .message.from.first_name,
        text: .message.text,
        date: .message.date,
        type: "message"
    }'

    # Handle photo messages
    while IFS= read -r photo_msg; do
        [[ -z "$photo_msg" ]] && continue
        CHAT_ID_VAL=$(echo "${photo_msg}" | jq -r '.chat_id')
        FROM_VAL=$(echo "${photo_msg}" | jq -r '.from')
        DATE_VAL=$(echo "${photo_msg}" | jq -r '.date')
        CAPTION_VAL=$(echo "${photo_msg}" | jq -r '.caption // ""')
        FILE_ID=$(echo "${photo_msg}" | jq -r '.file_id')

        FILE_RESPONSE=$(telegram_api_get "getFile?file_id=${FILE_ID}" 2>/dev/null || echo '{"ok":false}')
        FILE_PATH=$(echo "${FILE_RESPONSE}" | jq -r '.result.file_path // empty')

        if [[ -n "${FILE_PATH}" ]]; then
            LOCAL_FILE="${IMAGE_DIR}/${DATE_VAL}.jpg"
            telegram_file_download "${FILE_PATH}" "${LOCAL_FILE}" 2>/dev/null || true

            jq -nc \
                --arg chat_id "${CHAT_ID_VAL}" \
                --arg from "${FROM_VAL}" \
                --arg caption "${CAPTION_VAL}" \
                --argjson date "${DATE_VAL}" \
                --arg image_path "${LOCAL_FILE}" \
                '{chat_id: ($chat_id | tonumber), from: $from, text: $caption, image_path: $image_path, date: $date, type: "photo"}'
        fi
    done < <(echo "${MESSAGES}" | jq -c '.[] | select(.message.photo) | {
        chat_id: .message.chat.id,
        from: .message.from.first_name,
        caption: (.message.caption // ""),
        date: .message.date,
        file_id: (.message.photo | last | .file_id)
    }')

    # Output callback queries (inline button presses)
    echo "${MESSAGES}" | jq -c '.[] | select(.callback_query) | {
        chat_id: .callback_query.message.chat.id,
        from: .callback_query.from.first_name,
        callback_data: .callback_query.data,
        callback_query_id: .callback_query.id,
        message_id: .callback_query.message.message_id,
        date: .callback_query.message.date,
        type: "callback"
    }'
fi
