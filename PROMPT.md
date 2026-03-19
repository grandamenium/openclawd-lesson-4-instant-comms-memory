# Lesson 4 Upgrade Prompt

Give this entire prompt to your existing Open Clawd Code agent (from Lesson 3) to upgrade it with instant Telegram communication and multimodal memory.

---

## YOUR TASK

You are upgrading yourself with two major improvements:

**Phase 1: Instant Telegram Communication** - Replace the slow 1-minute /loop cron with a real-time system that delivers Telegram messages to you instantly (under 1 second) via tmux paste-buffer injection.

**Phase 2: Multimodal RAG Memory** - Install a knowledge base that lets you search across videos, images, audio, documents, and text using semantic search. This gives you persistent, searchable memory across sessions.

Work through each phase completely, testing as you go. Talk to the user on Telegram throughout the process.

---

## PHASE 1: INSTANT TELEGRAM COMMUNICATION

### How It Works

Right now, you check Telegram every 60 seconds via a /loop cron. That means the user waits up to a full minute for you to see their message. The new system works differently:

1. A background script called `fast-checker.sh` runs alongside your tmux session
2. It polls Telegram every 1 second
3. When a message arrives, it injects it directly into your tmux input via `tmux paste-buffer`
4. You receive the message instantly - no cron needed

The `agent-wrapper.sh` (which launchd calls) spawns `fast-checker.sh` automatically when it starts your tmux session, and kills it when the session ends.

### Step 1: Create the bus/ directory

Create a `bus/` directory in your project root. This holds the upgraded Telegram scripts with better token security and photo/callback support.

Create `bus/_telegram-curl.sh`:
```bash
#!/usr/bin/env bash
# _telegram-curl.sh - Shared helper for Telegram API calls
# Keeps BOT_TOKEN out of shell traces (set +x) while preserving stderr for errors.
# Source this file, then call the functions. Requires TELEGRAM_BOT_TOKEN in environment.

# POST to a Telegram Bot API method
telegram_api_post() {
    local method="$1"; shift
    (
        set +x
        curl -s -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/${method}" "$@"
    )
}

# GET from a Telegram Bot API endpoint
telegram_api_get() {
    local path="$1"; shift
    (
        set +x
        curl -s "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/${path}" "$@"
    )
}

# Download a file from Telegram's file storage
telegram_file_download() {
    local file_path="$1"
    local output="$2"
    (
        set +x
        curl -s "https://api.telegram.org/file/bot${TELEGRAM_BOT_TOKEN}/${file_path}" -o "${output}"
    )
}
```

Create `bus/check-telegram.sh`:
```bash
#!/usr/bin/env bash
# check-telegram.sh - Check for new Telegram messages
# Called by fast-checker.sh every second for real-time message delivery

set -euo pipefail

PROJECT_DIR="${PROJECT_DIR:-$(pwd)}"

# Source .env if it exists
{ set +x; } 2>/dev/null
if [[ -f "${PROJECT_DIR}/.env" ]]; then
    set -a; source "${PROJECT_DIR}/.env"; set +a
fi

if [[ -z "${TELEGRAM_BOT_TOKEN:-}" ]]; then
    exit 0
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/_telegram-curl.sh"

ALLOWED_USER="${TELEGRAM_ALLOWED_USER:-}"
OFFSET_FILE="${HOME}/.claude-telegram-offset"

OFFSET=$(cat "${OFFSET_FILE}" 2>/dev/null || echo "0")

RESPONSE=$(telegram_api_get "getUpdates?offset=${OFFSET}&timeout=5" 2>/dev/null || echo '{"ok":false}')

if ! echo "${RESPONSE}" | jq -e '.ok' > /dev/null 2>&1; then
    exit 0
fi

if [[ -n "${ALLOWED_USER}" ]]; then
    MESSAGES=$(echo "${RESPONSE}" | jq --arg uid "${ALLOWED_USER}" \
        '[.result[] | select(.message.from.id == ($uid | tonumber) or .callback_query.from.id == ($uid | tonumber))]')
else
    MESSAGES=$(echo "${RESPONSE}" | jq '[.result[]]')
fi

NEW_OFFSET=$(echo "${RESPONSE}" | jq '.result[-1].update_id + 1 // empty')
if [[ -n "${NEW_OFFSET}" ]]; then
    echo "${NEW_OFFSET}" > "${OFFSET_FILE}"
fi

MSG_COUNT=$(echo "${MESSAGES}" | jq 'length')

IMAGE_DIR="${PROJECT_DIR}/telegram-images"
mkdir -p "${IMAGE_DIR}"

if [[ "${MSG_COUNT}" -gt 0 ]]; then
    echo "${MESSAGES}" | jq -c '.[] | select(.message and .message.text) | {
        chat_id: .message.chat.id,
        from: .message.from.first_name,
        text: .message.text,
        date: .message.date,
        type: "message"
    }'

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
```

Create `bus/send-telegram.sh`:
```bash
#!/usr/bin/env bash
# send-telegram.sh - Send a Telegram message or photo with optional inline keyboard
# Usage: send-telegram.sh <chat_id> "<message>" [inline_keyboard_json]
#        send-telegram.sh <chat_id> "<caption>" --image /path/to/image.jpg

set -euo pipefail

PROJECT_DIR="${PROJECT_DIR:-$(pwd)}"

CHAT_ID="${1:-}"
MESSAGE="${2:-}"
KEYBOARD=""
IMAGE_PATH=""

shift 2 2>/dev/null || true
while [[ $# -gt 0 ]]; do
    case "$1" in
        --image)
            IMAGE_PATH="${2:-}"
            shift 2
            ;;
        *)
            KEYBOARD="$1"
            shift
            ;;
    esac
done

{ set +x; } 2>/dev/null
if [[ -f "${PROJECT_DIR}/.env" ]]; then
    set -a; source "${PROJECT_DIR}/.env"; set +a
fi

if [[ -z "${TELEGRAM_BOT_TOKEN:-}" ]]; then
    echo "ERROR: TELEGRAM_BOT_TOKEN not set" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "${SCRIPT_DIR}/_telegram-curl.sh"

if [[ -n "${IMAGE_PATH}" ]]; then
    if [[ ! -f "${IMAGE_PATH}" ]]; then
        echo "ERROR: Image file not found: ${IMAGE_PATH}" >&2
        exit 1
    fi
    RESPONSE=$(telegram_api_post "sendPhoto" \
        -F "chat_id=${CHAT_ID}" \
        -F "photo=@${IMAGE_PATH}" \
        -F "caption=${MESSAGE}" \
        -F "parse_mode=Markdown")
    if echo "${RESPONSE}" | jq -e '.ok' > /dev/null 2>&1; then
        echo "${RESPONSE}" | jq -r '.result.message_id'
    else
        echo "ERROR: Failed to send photo" >&2
        echo "${RESPONSE}" | jq -r '.description // "Unknown error"' >&2
        exit 1
    fi
    exit 0
fi

if [[ -n "${KEYBOARD}" ]]; then
    KEYBOARD_VALID=$(echo "${KEYBOARD}" | jq -c '.' 2>/dev/null || echo '{"inline_keyboard":[]}')
    PAYLOAD=$(jq -n -c \
        --argjson chat_id "${CHAT_ID}" \
        --arg text "${MESSAGE}" \
        --argjson markup "${KEYBOARD_VALID}" \
        '{chat_id: $chat_id, text: $text, parse_mode: "Markdown", reply_markup: $markup}')
    RESPONSE=$(telegram_api_post "sendMessage" \
        -H "Content-Type: application/json" \
        -d "${PAYLOAD}")
else
    RESPONSE=$(telegram_api_post "sendMessage" \
        -d chat_id="${CHAT_ID}" \
        --data-urlencode "text=${MESSAGE}" \
        -d parse_mode="Markdown")
fi

if echo "${RESPONSE}" | jq -e '.ok' > /dev/null 2>&1; then
    echo "${RESPONSE}" | jq -r '.result.message_id'
else
    echo "ERROR: Failed to send message" >&2
    echo "${RESPONSE}" | jq -r '.description // "Unknown error"' >&2
    exit 1
fi
```

Make all three executable:
```bash
chmod +x bus/_telegram-curl.sh bus/check-telegram.sh bus/send-telegram.sh
```

### Step 2: Create scripts/fast-checker.sh

This is the real-time polling daemon. Create `scripts/fast-checker.sh`:
```bash
#!/usr/bin/env bash
# fast-checker.sh - Real-time Telegram poller
# Injects messages into the live Claude Code tmux session via paste-buffer
# Usage: fast-checker.sh <tmux_session> <project_dir>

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
sleep 30
log "Agent should be ready. Beginning poll loop."

inject_messages() {
    local content="$1"
    local tmpfile
    tmpfile=$(mktemp /tmp/clawd-msg-XXXXXX.txt)
    printf '%s' "$content" > "$tmpfile"
    local byte_count
    byte_count=$(wc -c < "$tmpfile" | tr -d ' ')

    tmux load-buffer -b "clawd-msg" "$tmpfile"
    tmux paste-buffer -t "${TMUX_SESSION}:0.0" -b "clawd-msg"
    sleep 0.3
    tmux send-keys -t "${TMUX_SESSION}:0.0" Enter
    rm -f "$tmpfile"

    log "Injected ${byte_count} bytes inline via paste-buffer"
}

cd "$PROJECT_DIR"
export PROJECT_DIR

while true; do
    if ! tmux has-session -t "${TMUX_SESSION}" 2>/dev/null; then
        log "Tmux session gone. Exiting."
        exit 0
    fi

    MESSAGE_BLOCK=""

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

    if [[ -n "$MESSAGE_BLOCK" ]]; then
        inject_messages "$MESSAGE_BLOCK"
    fi

    sleep 1
done
```

Make it executable:
```bash
chmod +x scripts/fast-checker.sh
```

### Step 3: Update scripts/agent-wrapper.sh

Replace your existing `scripts/agent-wrapper.sh` with the updated version that spawns fast-checker. The key changes are:
1. Spawns `fast-checker.sh` as a background process after creating the tmux session
2. Kills fast-checker when the session ends
3. Adds graceful SIGTERM handling with 30-second save window
4. Startup prompt no longer mentions /loop for Telegram

Here is the full updated `scripts/agent-wrapper.sh`:
```bash
#!/usr/bin/env bash
# agent-wrapper.sh - Keep your Claude Code agent alive permanently
# Updated for Lesson 4: spawns fast-checker for real-time Telegram delivery

set -euo pipefail

PROJECT_DIR="$1"
AGENT_NAME=$(basename "${PROJECT_DIR}")
LOG_DIR="${HOME}/.agent-logs"
CRASH_LOG="${LOG_DIR}/crashes.log"
CRASH_COUNT_FILE="${LOG_DIR}/.crash_count_today"
MAX_CRASHES_PER_DAY=3
TMUX_SESSION="my-agent"

mkdir -p "${LOG_DIR}"

if [[ -f "${PROJECT_DIR}/.env" ]]; then
    set -a
    source "${PROJECT_DIR}/.env"
    set +a
fi

for profile in "${HOME}/.zshrc" "${HOME}/.bashrc" "${HOME}/.bash_profile" "${HOME}/.profile"; do
    if [[ -f "${profile}" ]]; then
        grep -E '^export ' "${profile}" 2>/dev/null | while read -r line; do
            eval "${line}" 2>/dev/null || true
        done
        break
    fi
done

TODAY=$(date +%Y-%m-%d)
if [[ -f "${CRASH_COUNT_FILE}" ]]; then
    STORED_DATE=$(cut -d: -f1 "${CRASH_COUNT_FILE}" 2>/dev/null || echo "")
    CRASH_COUNT=$(cut -d: -f2 "${CRASH_COUNT_FILE}" 2>/dev/null || echo "0")
else
    STORED_DATE=""
    CRASH_COUNT=0
fi

[[ "${STORED_DATE}" != "${TODAY}" ]] && CRASH_COUNT=0

if [[ ${CRASH_COUNT} -ge ${MAX_CRASHES_PER_DAY} ]]; then
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) HALTED: exceeded ${MAX_CRASHES_PER_DAY} crashes today." >> "${CRASH_LOG}"
    if [[ -n "${TELEGRAM_BOT_TOKEN:-}" && -n "${TELEGRAM_ALLOWED_USER:-}" ]]; then
        curl -s -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
            -d chat_id="${TELEGRAM_ALLOWED_USER}" \
            -d text="ALERT: Your agent has crashed ${MAX_CRASHES_PER_DAY} times today and has been halted. Restart with: launchctl bootout gui/\$(id -u) ~/Library/LaunchAgents/com.my-agent.plist && launchctl bootstrap gui/\$(id -u) ~/Library/LaunchAgents/com.my-agent.plist" \
            > /dev/null 2>&1 || true
    fi
    sleep 86400
    exit 1
fi

CONFIG_FILE="${PROJECT_DIR}/config.json"
MAX_SESSION=$(jq -r '.max_session_seconds // 255600' "${CONFIG_FILE}" 2>/dev/null || echo "255600")

DELAY=$(jq -r '.startup_delay // 3' "${CONFIG_FILE}" 2>/dev/null || echo "3")
sleep ${DELAY}

STARTUP_PROMPT="You are starting a new session. Read all bootstrap files listed in CLAUDE.md. Then read config.json and set up your crons using /loop for each entry in the crons array. Telegram messages are delivered to you automatically in real-time by fast-checker - you do NOT need a cron for Telegram. After crons are set up, send a Telegram message to the user saying you're back online and what you're about to work on."

cd "${PROJECT_DIR}"

echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) Starting fresh (session cap: ${MAX_SESSION}s)" >> "${LOG_DIR}/activity.log"

HEARTBEAT_FILE="${LOG_DIR}/heartbeat.json"
printf '{"last_heartbeat":"%s","status":"booting","current_task":"starting fresh session"}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "${HEARTBEAT_FILE}"

caffeinate -is -w $$ &

tmux kill-session -t "${TMUX_SESSION}" 2>/dev/null || true

tmux new-session -d -s "${TMUX_SESSION}" \
    "cd '${PROJECT_DIR}' && claude --dangerously-skip-permissions '${STARTUP_PROMPT}'"

graceful_shutdown() {
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) SIGTERM received" >> "${CRASH_LOG}"
    if tmux has-session -t "${TMUX_SESSION}" 2>/dev/null; then
        tmux send-keys -t "${TMUX_SESSION}:0.0" \
            "SYSTEM SHUTDOWN: SIGTERM received. Session ending in 30 seconds. Save your work to daily memory NOW." Enter
        sleep 30
        tmux kill-session -t "${TMUX_SESSION}" 2>/dev/null || true
    fi
}
trap graceful_shutdown SIGTERM SIGINT

(
    sleep ${MAX_SESSION}
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) SESSION_TIMEOUT after ${MAX_SESSION}s" >> "${CRASH_LOG}"
    if tmux has-session -t "${TMUX_SESSION}" 2>/dev/null; then
        tmux send-keys -t "${TMUX_SESSION}:0.0" \
            "SYSTEM SHUTDOWN: Your session is ending in 30 seconds. Save your work to daily memory NOW. Do NOT start new work." Enter
        sleep 30
    fi
    tmux kill-session -t "${TMUX_SESSION}" 2>/dev/null || true
) &
TIMER_PID=$!

# START FAST-CHECKER for real-time Telegram delivery
FAST_PID=""
FAST_CHECKER="${PROJECT_DIR}/scripts/fast-checker.sh"
if [[ -f "${FAST_CHECKER}" ]]; then
    bash "${FAST_CHECKER}" "${TMUX_SESSION}" "${PROJECT_DIR}" \
        >> "${LOG_DIR}/fast-checker.log" 2>&1 &
    FAST_PID=$!
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) fast-checker started (PID: ${FAST_PID})" >> "${LOG_DIR}/activity.log"
fi

while tmux has-session -t "${TMUX_SESSION}" 2>/dev/null; do
    sleep 5
done

kill ${TIMER_PID} 2>/dev/null || true

if [[ -n "${FAST_PID:-}" ]]; then
    kill "${FAST_PID}" 2>/dev/null || true
fi

if tail -20 "${LOG_DIR}/stderr.log" 2>/dev/null | grep -qi "rate.limit\|429\|capacity"; then
    echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) RATE_LIMITED" >> "${CRASH_LOG}"
    RATE_COUNT=$(grep -c "RATE_LIMITED" "${CRASH_LOG}" 2>/dev/null || echo "0")
    BACKOFF=$((300 * (RATE_COUNT > 3 ? 4 : RATE_COUNT + 1)))
    sleep ${BACKOFF}
    exit 0
fi

if tail -1 "${CRASH_LOG}" 2>/dev/null | grep -q "SESSION_TIMEOUT"; then
    exit 0
fi

echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) CRASH" >> "${CRASH_LOG}"
echo "${TODAY}:$((CRASH_COUNT + 1))" > "${CRASH_COUNT_FILE}"
exit 1
```

### Step 4: Remove the 1-minute Telegram cron from config.json

Edit `config.json` and remove the 1-minute Telegram check cron. Keep the heartbeat cron. Your config.json should look like:

```json
{
  "startup_delay": 3,
  "crons": [
    {
      "interval": "30m",
      "prompt": "Read HEARTBEAT.md and perform each task listed. Also read today's memory file at memory/{today's date}.md for context. Update the memory file with anything notable."
    }
  ]
}
```

### Step 5: Update CLAUDE.md

In your CLAUDE.md, find the "Telegram Bot" section and replace it with:

```markdown
## Telegram Bot

Telegram messages are delivered to you automatically in real-time by the fast-checker daemon. You do NOT need a cron for checking messages - they appear directly in your input as formatted blocks like:

\```
=== TELEGRAM from James (chat_id:123456) ===
Hey, what are you working on?
Reply using: bash bus/send-telegram.sh 123456 "<your reply>"
\```

When you see a TELEGRAM block:
1. Read and understand the message
2. Reply using the exact command shown (with the correct chat_id)
3. Use your full capabilities to help: web search, file operations, etc.
4. Be helpful and concise. Always respond in character (per your IDENTITY.md and SOUL.md)

To send a message proactively:
\```bash
bash bus/send-telegram.sh <chat_id> "<message>"
\```

To send an image:
\```bash
bash bus/send-telegram.sh <chat_id> "<caption>" --image /path/to/image.jpg
\```

Photo messages and inline button callbacks are also delivered automatically with the same format.
```

Also update the "Cron Management" section to note that Telegram is no longer a cron:

Add this note: "Note: Telegram message delivery is handled by fast-checker.sh (spawned by agent-wrapper.sh), NOT by a cron. Only the heartbeat and any custom tasks use /loop crons."

### Step 6: Test instant communication

Tell the user on Telegram: "I've upgraded to instant Telegram delivery. The old 1-minute polling cron has been replaced with a real-time system. Let's test it - send me a message and I should respond within seconds instead of up to a minute."

To verify the scripts work before the next restart, run a quick test:
```bash
# Test check-telegram.sh works
bash bus/check-telegram.sh

# Test send-telegram.sh works (send to the user's chat_id)
bash bus/send-telegram.sh <their_chat_id> "Testing new instant comms system"
```

If both work, tell the user: "Scripts are working. On your next agent restart (or if you restart now), the fast-checker daemon will deliver messages to me in real-time. Want to restart now to activate it, or wait for the next natural restart?"

If the user wants to restart now, tell them to run:
```bash
launchctl bootout gui/$(id -u) ~/Library/LaunchAgents/com.my-agent.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.my-agent.plist
```

After restart, have the user send a test message on Telegram and confirm the response time is near-instant.

---

## PHASE 2: MULTIMODAL RAG MEMORY

Now that your communication is instant, let's give you a real memory system.

### What You're Installing

A fully local multimodal knowledge base powered by Google's Gemini Embedding 2 and ChromaDB. It lets you:
- Ingest and search across videos, images, audio, PDFs, documents, and text
- Query your knowledge semantically ("what did we discuss about pricing?")
- Build up searchable memory over time

### Step 1: Clone the multimodal-rag repo

```bash
git clone https://github.com/grandamenium/multimodal-rag.git ~/.claude/skills/multimodal-rag
```

If the directory already exists, pull the latest:
```bash
cd ~/.claude/skills/multimodal-rag && git pull
```

### Step 2: Run the onboarding

Read the skill file at `~/.claude/skills/multimodal-rag/SKILL.md` and follow its onboarding process with the user. It will walk you through:

1. Installing dependencies (ChromaDB, Gemini, FFmpeg)
2. Choosing a collection name
3. Initial ingestion of files the user wants searchable
4. Verifying queries work with three test queries
5. Configuring how autonomous you should be with the knowledge base
6. Injecting the right config into your CLAUDE.md
7. Confirming everything works

Talk to the user on Telegram throughout the onboarding. Ask each question, wait for their response, and proceed step by step.

### Step 3: Test the full system

After onboarding completes, do a final integration test:
1. Send the user a Telegram message summarizing what was set up
2. Ask them to send you a question that the knowledge base should be able to answer
3. Query the knowledge base and reply with the answer
4. Confirm the user is happy with the results

Tell the user: "Both upgrades are complete. You now have instant Telegram communication (messages arrive in under a second) and a searchable multimodal knowledge base. Your agent is fully upgraded."

---

## IMPORTANT NOTES

- The old `.claude/skills/telegram-bot/` scripts still work as a fallback, but the bus/ scripts are the primary ones now
- fast-checker.sh only activates on restart when agent-wrapper.sh spawns it
- If fast-checker crashes, it logs to `~/.agent-logs/fast-checker.log`
- The multimodal RAG skill requires a free Gemini API key from https://aistudio.google.com/apikey
- All knowledge base data is stored locally at `~/.mmrag/`
