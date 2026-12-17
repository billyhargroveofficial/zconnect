# zconnect

An ultra-low-memory **Zig 0.16** standalone rewrite/fork of `cc-connect`, focused strictly on **Telegram (Bot API 10.5 rich streaming)** and **3 coding-agent backends** (`acp`/`agy`, `codex`, `pi`), bundled with **`zasr`** and **`ztranscribe`** as zero-dependency native binaries.

---

## Memory Footprint

`zconnect` replaces the multi-runtime Go + Python stack with three static Zig binaries:

| Stack | Components | Idle RSS |
|---|---|---|
| Previous (`cc-connect` + Python ASR) | Go hub (~166 MB) + Python ASR / transcriber (~520 MB) | ~686 MB |
| **`zconnect` suite** | `zconnect` + `zasr` + `ztranscribe` (static Zig binaries) | **~15–20 MB total** |

Local offline ASR (`zgigaam`) runs GigaAM v3 RNN-T + Silero VAD directly from Zig via `dlopen("libonnxruntime.so")` with **zero Python** and exits immediately after transcription, keeping **0 MB** of model memory resident at idle.

---

## Binaries Included

| Binary | Role |
|---|---|
| `zconnect` | Unified Telegram bot hub bridging Telegram chats/topics to `acp` (`agy`), `codex`, and `pi` coding agents, with built-in cron scheduler and Unix-socket IPC. |
| `zasr` | Lightweight OpenAI-compatible HTTP ASR server (`GET /health`, `POST /v1/audio/transcriptions`) supporting per-request routing (`?backend=gigaam\|gemini` or multipart `model=gigaam-v3` / `gemini-3.5-transcribe`) with hot-reloading vocabulary (`ASR_VOCAB_FILE`) and lazy one-shot `zgigaam` runner (`ASR_GIGAAM_BIN`). |
| `zgigaam` | Native Zig GigaAM v3 RNN-T + Silero VAD ONNX CLI (`dlopen` against `libonnxruntime.so`, zero Python) for local CPU speech recognition with automatic 20s VAD chunking. |
| `ztranscribe` | Standalone Telegram long-polling daemon that transcribes incoming `voice` and `video_note` messages via `zasr` (`TRANSCRIBE_ASR_MODEL`) and optionally appends transcripts to `TRANSCRIBE_CHAT_LOG_DIR`. |

---

## Features

- **3 Coding-Agent Backends**
  - `acp` (alias `agy`): Antigravity / ACP JSON-RPC driver over stdio with session resume, model/mode discovery, and mid-turn steering.
  - `codex`: OpenAI Codex CLI driver with configurable `codex_home`, `model`, `reasoning_effort`, and `mode`.
  - `pi`: Pi Coding Agent RPC driver with `thinking` level control and streaming tool/text events.
- **Telegram Bot API 10.5 Rich Streaming (`telegram-rich`)**
  - Native `sendMessageDraft` streaming updates with automatic fallback to `sendMessage` / `editMessageText` progress cards when drafts are unsupported.
  - Markdown → Telegram HTML renderer supporting fenced code blocks, tables, math expressions, collapsible `<details>` (`<blockquote expandable>`), and local media extraction constrained by `rich_local_media_dirs` allowlist.
- **Group Chat Context & Ephemeral Commands**
  - `chat_log_dir` JSONL logging and transcript caching with configurable `context_inject_max` injection on directed turns.
  - Ephemeral commands such as `/ask` and `/tldr` (`ephemeral_commands`, `ephemeral_commands_from`) that avoid polluting persistent session history.
- **Access Control & Role Restrictions**
  - Per-project `admin_from`, `allow_from`, `allow_chats`, `commands_from`, `reply_from`, `ignore_file`, `ignore_exempt`, and role-based `disabled_commands` under `[projects.users.roles.<role>]`.
- **Session Lifecycle & Turn Handling**
  - `steer_mid_turn` and `batch_queued` message handling during active turns.
  - `auto_compress` (`max_tokens`, `min_gap_mins`) and idle compaction (`idle_compact_mins`, `idle_compact_min_tokens`).
  - Configurable `statusline` reply footer (`footer_style`, `footer_command`, context and workdir indicators).
- **Built-in Cron Scheduler**
  - Standard 5-field cron expressions with optional `CRON_TZ=` / `TZ=` prefixes (IANA zone table, fixed UTC offsets, or `/etc/localtime` TZif fallback), persisted in `<data_dir>/crons/jobs.json`.
- **Unix-Socket IPC**
  - HTTP-over-Unix-socket server at `api_socket` (default `<data_dir>/run/api.sock`) exposing `/api/v1/status`, `/api/v1/send`, `/api/v1/cron`, and `/api/v1/cron/run` for `zconnect send` and `zconnect cron`.

---

## Building & Cross-Compiling

Requires **Zig 0.16.0** (`minimum_zig_version = "0.16.0"`).

```bash
# Native release build (outputs zig-out/bin/{zconnect,zasr,ztranscribe})
zig build -Doptimize=ReleaseSafe

# Cross-compile static Linux ARM64 (musl) binaries
zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe

# Cross-compile zgigaam (links libc for dlopen(libonnxruntime.so))
zig build gigaam -Dtarget=aarch64-linux-gnu.2.39 -Doptimize=ReleaseSafe

# Cross-compile static Linux x86_64 (musl) binaries
zig build -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe

# Run all unit tests
zig build test
```

### Release Bundle Script

Build stripped binaries for `aarch64-linux-musl`, `x86_64-linux-musl`, and native macOS into `dist/<target>/` with binary sizes and SHA-256 checksums:

```bash
./scripts/build-release.sh
```

Override targets or optimization mode if needed:

```bash
OPTIMIZE=ReleaseSmall TARGETS="aarch64-linux-musl x86_64-linux-musl" ./scripts/build-release.sh
```

---

## Quick Start & Drop-In Migration

`zconnect` is **drop-in compatible** with existing `cc-connect` state and configuration layouts:

- **`config.toml`**: Existing `[projects]`, `[projects.agent]`, `[[projects.platforms]]`, `[speech]`, `[projects.display]`, `[projects.auto_compress]`, and `[projects.users.roles.*]` sections work directly (non-Telegram platforms and non-`acp`/`codex`/`pi` agent types are excluded by design).
- **`sessions/*.json`**: Compatible with `<data_dir>/sessions/<project>_<8hex>.json` session records.
- **`crons/jobs.json`**: Compatible with `<data_dir>/crons/jobs.json` cron job definitions.

### Local Run

1. Copy and edit the example configuration:

   ```bash
   cp config.example.toml config.toml
   ```

2. Replace placeholders (`YOUR_BOT_TOKEN`, chat/user IDs, `work_dir`, and `data_dir`).
3. Start `zasr` (optional, for voice transcription) and `zconnect`:

   ```bash
   export GEMINI_API_KEY="YOUR_GEMINI_API_KEY"
   ./zig-out/bin/zasr &
   ./zig-out/bin/zconnect -config ./config.toml
   ```

---

## Systemd Deployment (Linux)

Hardened unit templates are provided in `deploy/systemd/`:

- [deploy/systemd/zconnect.service](deploy/systemd/zconnect.service)
- [deploy/systemd/zasr.service](deploy/systemd/zasr.service)
- [deploy/systemd/ztranscribe.service](deploy/systemd/ztranscribe.service)

Example installation on a Linux server:

```bash
# 1. Create service user and directories
sudo useradd --system --home-dir /var/lib/zconnect --shell /usr/sbin/nologin zconnect || true
sudo install -d -o zconnect -g zconnect /var/lib/zconnect /var/lib/zconnect/chatlogs
sudo install -d -m 0750 -o root -g zconnect /etc/zconnect

# 2. Install binaries (from dist/<target>/ or zig-out/bin/)
sudo install -m 0755 zconnect zasr ztranscribe /usr/local/bin/

# 3. Install config & environment files (create with your secrets)
sudo install -m 0640 -o root -g zconnect config.example.toml /etc/zconnect/config.toml
# Optional env files: /etc/zconnect/zconnect.env, /etc/zconnect/zasr.env, /etc/zconnect/ztranscribe.env

# 4. Install and enable systemd units
sudo cp deploy/systemd/*.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now zasr.service zconnect.service
# Optional standalone voice transcriber:
# sudo systemctl enable --now ztranscribe.service
```

If you enable `zasr`'s offline GigaAM fallback (`scripts/gigaam-oneshot.py`), install Python dependencies (`onnx-asr`, `numpy`) into a virtualenv and set `ASR_GIGAAM_PYTHON` and `ASR_GIGAAM_WORKER` in `/etc/zconnect/zasr.env`.

---

## License

[MIT](LICENSE)
