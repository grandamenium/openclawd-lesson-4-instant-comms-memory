# Lesson 4: Instant Comms + Multimodal Memory

Two upgrades for your Open Clawd Code agent.

## What This Adds

Building on your project from Lessons 1-3, this upgrades:

- **Instant Telegram delivery** - Messages arrive in under 1 second instead of up to 60 seconds. A background daemon (`fast-checker.sh`) polls Telegram every second and injects messages directly into your agent's tmux session via paste-buffer. No more `/loop 1m` cron delay.

- **Multimodal RAG memory** - A searchable knowledge base powered by Gemini Embedding 2 and ChromaDB. Your agent can ingest and search across videos, images, audio, PDFs, documents, and text. Persistent memory that survives across sessions.

### New Files

| File | Purpose |
|------|---------|
| `bus/_telegram-curl.sh` | Shared Telegram API helper - keeps bot token out of shell traces |
| `bus/check-telegram.sh` | Upgraded message checker with photo and callback support |
| `bus/send-telegram.sh` | Upgraded sender with photo and inline keyboard support |
| `scripts/fast-checker.sh` | Real-time Telegram poller - injects messages via tmux paste-buffer |
| `scripts/agent-wrapper.sh` | Updated wrapper that spawns fast-checker alongside tmux session |

### Updated Files

| File | What Changed |
|------|-------------|
| `config.json` | Removed 1-minute Telegram cron (fast-checker replaces it) |
| `CLAUDE.md` | Updated Telegram section to reference bus/ scripts and instant delivery |

## How to Use

**If you completed Lessons 1-3** (you have a running agent with persistence):

1. Open Claude Code in your existing project
2. Give your agent the prompt from [PROMPT.md](PROMPT.md) - it contains everything the agent needs to upgrade itself
3. Your agent will walk you through both phases via Telegram

**The prompt tells your agent to:**
1. Create the bus/ directory with upgraded Telegram scripts
2. Create the fast-checker daemon for real-time message injection
3. Update agent-wrapper.sh to spawn fast-checker
4. Remove the old 1-minute Telegram cron
5. Test instant communication with you
6. Install the multimodal RAG knowledge base from [grandamenium/multimodal-rag](https://github.com/grandamenium/multimodal-rag)
7. Run the full RAG onboarding (dependencies, ingestion, query testing, CLAUDE.md config)
8. Test the complete system end-to-end

## How Instant Comms Work

```
Before (Lesson 3):
  User sends Telegram message
  → Agent checks every 60s via /loop cron
  → Up to 60 second delay

After (Lesson 4):
  User sends Telegram message
  → fast-checker.sh polls every 1 second
  → Injects message into tmux via paste-buffer
  → Agent receives it instantly
  → Under 1 second delay
```

The key mechanism is `tmux load-buffer` + `tmux paste-buffer`, which safely injects any content (including special characters, newlines, quotes) directly into Claude's input. This bypasses the need for `send-keys` escaping and handles arbitrary message content.

## Prerequisites

- Completed Lessons 1-3 (running agent with tmux + launchd)
- tmux installed (`brew install tmux`)
- For multimodal RAG: free Gemini API key from https://aistudio.google.com/apikey

## Key Commands After Setup

```bash
# Check fast-checker logs
cat ~/.agent-logs/fast-checker.log

# Query your knowledge base
python3 ~/.claude/skills/multimodal-rag/scripts/mmrag.py query "your question" --collection YOUR_COLLECTION --json

# Add files to knowledge base
python3 ~/.claude/skills/multimodal-rag/scripts/mmrag.py ingest /path/to/files --collection YOUR_COLLECTION

# Check what's indexed
python3 ~/.claude/skills/multimodal-rag/scripts/mmrag.py status --collection YOUR_COLLECTION
```

## Course

This is **Module 1, Lesson 4** of the [OpenClawdCode](https://www.skool.com/agent-architects/classroom) course.

- Lesson 1: [Your First Telegram Bot](https://github.com/grandamenium/openclawd-lesson-1-telegram-bot)
- Lesson 2: [Give Your Agent a Soul](https://github.com/grandamenium/openclawd-lesson-2-agent-soul)
- Lesson 3: [Keep It Alive](https://github.com/grandamenium/openclawd-lesson-3-keep-it-alive)
- **Lesson 4: Instant Comms + Multimodal Memory** (you are here)
