const std = @import("std");
const builtin = @import("builtin");

pub const types = @import("types.zig");
pub const config = @import("config.zig");
pub const session = @import("session.zig");
pub const cron = @import("cron.zig");
pub const ipc = @import("ipc.zig");
pub const agent = @import("agent/mod.zig");
pub const telegram = @import("telegram/mod.zig");
pub const speech = @import("speech.zig");
pub const statusline = @import("statusline.zig");

const builtin_commands = [_][]const u8{
    "new",
    "stop",
    "status",
    "compact",
    "model",
    "reasoning",
    "help",
};

// ============================================================================
// Pure Helpers (Role Permissions, Session Keys, Prompt Assembly, NO_REPLY)
// ============================================================================

pub fn isGroupChat(chat_type: []const u8) bool {
    return std.mem.eql(u8, chat_type, "group") or std.mem.eql(u8, chat_type, "supergroup");
}

pub fn isAdmin(cfg: types.ProjectConfig, user_id: i64) bool {
    if (cfg.admin_from.len == 0) return false;
    return telegram.chatlog.isAllowedId(cfg.admin_from, user_id);
}

/// Returns `true` when `session_key` is pinned in `cfg.keep_alive_sessions` so
/// neither LRU eviction nor idle session reaping closes its live agent session.
pub fn isKeepAliveSession(cfg: types.ProjectConfig, session_key: []const u8) bool {
    if (session_key.len == 0) return false;
    for (cfg.keep_alive_sessions) |raw| {
        const entry = std.mem.trim(u8, raw, " \t\r\n");
        if (entry.len > 0 and std.mem.eql(u8, entry, session_key)) return true;
    }
    return false;
}

/// Resolves the effective `RoleConfig` for `user_id`:
/// 1. Exact `user_id` match in any configured role's `user_ids`.
/// 2. If user matches `admin_from`, looks for a role named `"admin"` (or returns `null` so member restrictions do not block admins).
/// 3. Wildcard `"*"` match in any role's `user_ids`.
/// 4. Role whose `name` matches `cfg.default_role`.
pub fn resolveRole(cfg: types.ProjectConfig, user_id: i64) ?types.RoleConfig {
    var uid_buf: [32]u8 = undefined;
    const uid_str = std.fmt.bufPrint(&uid_buf, "{d}", .{user_id}) catch return null;

    // 1. Explicit exact match
    for (cfg.roles) |role| {
        for (role.user_ids) |entry| {
            const trimmed = std.mem.trim(u8, entry, " \t\r\n");
            if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "*")) continue;
            if (std.mem.eql(u8, trimmed, uid_str)) return role;
        }
    }

    // 2. Admin override via admin_from
    if (isAdmin(cfg, user_id)) {
        for (cfg.roles) |role| {
            if (std.ascii.eqlIgnoreCase(role.name, "admin")) return role;
        }
        return null;
    }

    // 3. Wildcard "*" match
    for (cfg.roles) |role| {
        for (role.user_ids) |entry| {
            const trimmed = std.mem.trim(u8, entry, " \t\r\n");
            if (std.mem.eql(u8, trimmed, "*")) return role;
        }
    }

    // 4. Default role by name
    if (cfg.default_role.len > 0) {
        for (cfg.roles) |role| {
            if (std.ascii.eqlIgnoreCase(role.name, cfg.default_role)) return role;
        }
    }

    return null;
}

fn isCommandDisabledInList(disabled_list: []const []const u8, cmd: []const u8) bool {
    for (disabled_list) |raw| {
        var entry = std.mem.trim(u8, raw, " \t\r\n");
        if (entry.len > 0 and entry[0] == '/') entry = entry[1..];
        if (entry.len == 0) continue;
        if (std.mem.eql(u8, entry, "*") or std.ascii.eqlIgnoreCase(entry, "all")) return true;
        if (std.ascii.eqlIgnoreCase(entry, cmd)) return true;
    }
    return false;
}

/// Checks whether `user_id` is allowed to run slash command `raw_cmd` under `cfg`.
pub fn isCommandAllowed(cfg: types.ProjectConfig, user_id: i64, raw_cmd: []const u8) bool {
    var cmd = std.mem.trim(u8, raw_cmd, " \t\r\n");
    if (cmd.len > 0 and cmd[0] == '/') cmd = cmd[1..];
    if (cmd.len == 0) return false;

    const user_is_admin = isAdmin(cfg, user_id);

    // Telegram commands_from gate (admins always bypass).
    if (!user_is_admin and cfg.telegram.commands_from.len > 0) {
        if (!telegram.chatlog.isAllowedId(cfg.telegram.commands_from, user_id)) {
            return false;
        }
    }

    // Project-wide disabled_commands
    if (isCommandDisabledInList(cfg.disabled_commands, cmd)) {
        return false;
    }

    // Role-specific disabled_commands
    if (resolveRole(cfg, user_id)) |role| {
        if (isCommandDisabledInList(role.disabled_commands, cmd)) {
            return false;
        }
    }

    return true;
}

pub fn isBuiltinCommand(cmd: []const u8) bool {
    for (builtin_commands) |c| {
        if (std.ascii.eqlIgnoreCase(cmd, c)) return true;
    }
    return false;
}

/// Derives the canonical session key for an incoming Telegram message:
/// - Ephemeral (`/ask`, `/tldr`): `telegram:<chat_id>:ephemeral:<user_id>`
/// - Group with `share_session_in_channel`: `telegram:<chat_id>` (or `telegram:<chat_id>:topic:<thread_id>`)
/// - Standard private/group: `telegram:<chat_id>:<user_id>` (or `telegram:<chat_id>:<thread_id>:<user_id>`)
pub fn deriveSessionKey(
    allocator: std.mem.Allocator,
    cfg: types.ProjectConfig,
    msg: types.IncomingMessage,
) ![]u8 {
    if (msg.ephemeral_cmd.len > 0) {
        return std.fmt.allocPrint(allocator, "telegram:{d}:ephemeral:{d}", .{ msg.chat_id, msg.user_id });
    }
    if (isGroupChat(msg.chat_type) and cfg.telegram.share_session_in_channel) {
        if (msg.thread_id != 0) {
            return std.fmt.allocPrint(allocator, "telegram:{d}:topic:{d}", .{ msg.chat_id, msg.thread_id });
        }
        return std.fmt.allocPrint(allocator, "telegram:{d}", .{msg.chat_id});
    }
    if (msg.thread_id != 0) {
        return std.fmt.allocPrint(allocator, "telegram:{d}:{d}:{d}", .{ msg.chat_id, msg.thread_id, msg.user_id });
    }
    return std.fmt.allocPrint(allocator, "telegram:{d}:{d}", .{ msg.chat_id, msg.user_id });
}

/// Extracts the numeric Telegram `chat_id` from a session key such as
/// `telegram:12345:67890`, `telegram:-100123456`, or a raw numeric ID.
pub fn parseChatIdFromSessionKey(session_key: []const u8) ?i64 {
    const trimmed = std.mem.trim(u8, session_key, " \t\r\n");
    if (trimmed.len == 0) return null;

    if (std.mem.startsWith(u8, trimmed, "telegram:")) {
        const rest = trimmed["telegram:".len..];
        const end = std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
        return std.fmt.parseInt(i64, rest[0..end], 10) catch null;
    }
    return std.fmt.parseInt(i64, trimmed, 10) catch null;
}

/// Returns `true` when Telegram delivery should be suppressed completely:
/// - `silent == true` (e.g. silent cron job whose agent delivers via IPC `zconnect send`)
/// - Final assistant response is strictly `NO_REPLY` (ignoring surrounding whitespace)
pub fn shouldSuppressReply(silent: bool, final_text: []const u8) bool {
    if (silent) return true;
    const trimmed = std.mem.trim(u8, final_text, " \t\r\n");
    return std.mem.eql(u8, trimmed, "NO_REPLY");
}

pub const AssembledPrompt = struct {
    prompt: []u8,
    images: [][]u8,

    pub fn deinit(self: *AssembledPrompt, allocator: std.mem.Allocator) void {
        allocator.free(self.prompt);
        for (self.images) |img| allocator.free(img);
        allocator.free(self.images);
        self.* = undefined;
    }
};

fn appendEscapedSenderName(allocator: std.mem.Allocator, out: *std.ArrayList(u8), raw: []const u8) !void {
    for (raw) |c| {
        switch (c) {
            '"', '\\' => {
                try out.append(allocator, '\\');
                try out.append(allocator, c);
            },
            '\n', '\r' => try out.append(allocator, ' '),
            else => try out.append(allocator, c),
        }
    }
}

/// Assembles the full prompt for an incoming message:
/// - Optional `[zconnect sender_id=<uid> sender_name="<name>"]\n` header (`inject_sender`)
/// - Optional group chat history context from `telegram.chatlog.loadRecentContext`
/// - Optional replied-to voice transcript from `telegram.chatlog.loadReplyTranscript`
/// - Optional voice/audio/video_note ASR transcripts when `speech_cfg.enabled`
/// - User text + document paths + collected image attachment paths
pub fn assemblePrompt(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: types.ProjectConfig,
    speech_cfg: types.SpeechConfig,
    msg: types.IncomingMessage,
) !AssembledPrompt {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var images: std.ArrayList([]u8) = .empty;
    errdefer {
        for (images.items) |p| allocator.free(p);
        images.deinit(allocator);
    }

    // 1. Sender injection
    if (cfg.inject_sender and (msg.user_id != 0 or msg.sender_name.len > 0)) {
        var hdr_buf: [64]u8 = undefined;
        const prefix = std.fmt.bufPrint(&hdr_buf, "[zconnect sender_id={d} sender_name=\"", .{msg.user_id}) catch "[zconnect sender_id=0 sender_name=\"";
        try out.appendSlice(allocator, prefix);
        const eff_name = if (msg.sender_name.len > 0) msg.sender_name else msg.username;
        try appendEscapedSenderName(allocator, &out, eff_name);
        try out.appendSlice(allocator, "\"]\n");
    }

    // 2. Group chat context injection (also for ephemeral commands like /ask, /tldr)
    var have_reply_transcript = false;
    const want_context = (isGroupChat(msg.chat_type) or msg.ephemeral_cmd.len > 0) and
        cfg.telegram.chat_log_dir.len > 0;
    if (want_context) {
        const ctx_max: usize = if (cfg.telegram.context_inject_max > 0)
            cfg.telegram.context_inject_max
        else if (msg.ephemeral_cmd.len > 0)
            50
        else
            0;

        if (ctx_max > 0) {
            if (telegram.chatlog.loadRecentContext(
                allocator,
                io,
                cfg.telegram.chat_log_dir,
                msg.chat_id,
                ctx_max,
            ) catch null) |ctx_block| {
                defer allocator.free(ctx_block);
                try out.appendSlice(allocator, ctx_block);
                try out.appendSlice(allocator, "\n\n");
            }
        }

        if (msg.reply_to_message_id != 0) {
            if (telegram.chatlog.loadReplyTranscript(
                allocator,
                io,
                cfg.telegram.chat_log_dir,
                msg.chat_id,
                msg.reply_to_message_id,
            ) catch null) |reply_tr| {
                defer allocator.free(reply_tr);
                try out.appendSlice(allocator, reply_tr);
                try out.append(allocator, '\n');
                have_reply_transcript = true;
            }
        }
    }

    // 2b. Replied-to text/caption snippet (useful in DMs, older replies, or captioned media)
    const trimmed_reply_text = std.mem.trim(u8, msg.reply_to_text, " \t\r\n");
    if (msg.reply_to_message_id != 0 and trimmed_reply_text.len > 0) {
        const trunc_reply = try telegram.chatlog.truncateUtf8(allocator, trimmed_reply_text, 1000);
        defer allocator.free(trunc_reply);
        var hdr_buf: [96]u8 = undefined;
        const r_hdr = std.fmt.bufPrint(&hdr_buf, "[Ответ на сообщение #{d}", .{msg.reply_to_message_id}) catch "[Ответ на сообщение";
        try out.appendSlice(allocator, r_hdr);
        if (msg.reply_to_sender.len > 0) {
            try out.appendSlice(allocator, " (");
            try appendEscapedSenderName(allocator, &out, msg.reply_to_sender);
            try out.append(allocator, ')');
        }
        try out.appendSlice(allocator, "]: ");
        try out.appendSlice(allocator, trunc_reply);
        try out.append(allocator, '\n');
    }

    // 3. Attachments: transcribe voice/audio/video_note, collect images & documents
    var effective_speech = speech_cfg;
    if (cfg.speech_model.len > 0) {
        effective_speech.model = cfg.speech_model;
    }
    for (msg.attachments) |att| {
        const src_id = if (att.source_message_id != 0) att.source_message_id else msg.reply_to_message_id;
        switch (att.kind) {
            .voice, .audio, .video_note => {
                if (att.from_reply and have_reply_transcript and (att.kind == .voice or att.kind == .video_note)) {
                    continue;
                }
                if (att.download_failed) {
                    var buf: [128]u8 = undefined;
                    const note = if (att.from_reply and src_id != 0)
                        std.fmt.bufPrint(&buf, "[Не удалось скачать аудио-вложение из ответа #{d}]\n", .{src_id}) catch "[Не удалось скачать аудио-вложение из ответа]\n"
                    else
                        "[Не удалось скачать аудио-вложение]\n";
                    try out.appendSlice(allocator, note);
                    continue;
                }
                if (effective_speech.enabled and att.path.len > 0) {
                    if (speech.transcribeFile(allocator, io, effective_speech, att.path)) |transcript| {
                        defer allocator.free(transcript);
                        const trimmed_tr = std.mem.trim(u8, transcript, " \t\r\n");
                        if (trimmed_tr.len > 0) {
                            const kind_ru = switch (att.kind) {
                                .voice => "Голосовое сообщение",
                                .video_note => "Видеокружок",
                                .audio => "Аудио",
                                else => "Аудио",
                            };
                            if (att.from_reply and src_id != 0) {
                                var lbl_buf: [128]u8 = undefined;
                                const lbl = std.fmt.bufPrint(&lbl_buf, "[{s} из ответа #{d}]: ", .{ kind_ru, src_id }) catch "[Аудио из ответа]: ";
                                try out.appendSlice(allocator, lbl);
                            } else {
                                try out.append(allocator, '[');
                                try out.appendSlice(allocator, kind_ru);
                                try out.appendSlice(allocator, "]: ");
                            }
                            try out.appendSlice(allocator, trimmed_tr);
                            try out.append(allocator, '\n');
                        }
                    } else |_| {}
                }
            },
            .image => {
                if (att.path.len > 0) {
                    try images.append(allocator, try allocator.dupe(u8, att.path));
                    if (att.from_reply and src_id != 0) {
                        var lbl_buf: [96]u8 = undefined;
                        const hdr = std.fmt.bufPrint(&lbl_buf, "[Изображение из ответа #{d}", .{src_id}) catch "[Изображение из ответа";
                        try out.appendSlice(allocator, hdr);
                        if (att.file_name.len > 0 and !std.mem.eql(u8, att.file_name, "photo.jpg")) {
                            try out.appendSlice(allocator, " (");
                            try out.appendSlice(allocator, att.file_name);
                            try out.appendSlice(allocator, "): ");
                            try out.appendSlice(allocator, att.path);
                        }
                        try out.appendSlice(allocator, "]\n");
                    }
                } else if (att.download_failed) {
                    var lbl_buf: [96]u8 = undefined;
                    if (att.from_reply and src_id != 0) {
                        const hdr = std.fmt.bufPrint(&lbl_buf, "[Не удалось скачать изображение из ответа #{d}", .{src_id}) catch "[Не удалось скачать изображение из ответа";
                        try out.appendSlice(allocator, hdr);
                    } else {
                        try out.appendSlice(allocator, "[Не удалось скачать изображение");
                    }
                    if (att.file_name.len > 0) {
                        try out.appendSlice(allocator, " (");
                        try out.appendSlice(allocator, att.file_name);
                        try out.append(allocator, ')');
                    }
                    try out.appendSlice(allocator, "]\n");
                }
            },
            .document => {
                if (att.path.len > 0) {
                    if (att.from_reply and src_id != 0) {
                        var lbl_buf: [96]u8 = undefined;
                        const hdr = std.fmt.bufPrint(&lbl_buf, "[Прикреплённый файл из ответа #{d}", .{src_id}) catch "[Прикреплённый файл из ответа";
                        try out.appendSlice(allocator, hdr);
                        if (att.file_name.len > 0) {
                            try out.appendSlice(allocator, " (");
                            try out.appendSlice(allocator, att.file_name);
                            try out.append(allocator, ')');
                        }
                        try out.appendSlice(allocator, ": ");
                        try out.appendSlice(allocator, att.path);
                        try out.appendSlice(allocator, "]\n");
                    } else {
                        try out.appendSlice(allocator, "[Прикреплённый файл: ");
                        try out.appendSlice(allocator, att.path);
                        try out.appendSlice(allocator, "]\n");
                    }
                } else if (att.download_failed) {
                    var lbl_buf: [96]u8 = undefined;
                    if (att.from_reply and src_id != 0) {
                        const hdr = std.fmt.bufPrint(&lbl_buf, "[Не удалось скачать файл из ответа #{d}", .{src_id}) catch "[Не удалось скачать файл из ответа";
                        try out.appendSlice(allocator, hdr);
                    } else {
                        try out.appendSlice(allocator, "[Не удалось скачать файл");
                    }
                    if (att.file_name.len > 0) {
                        try out.appendSlice(allocator, " (");
                        try out.appendSlice(allocator, att.file_name);
                        try out.append(allocator, ')');
                    }
                    try out.appendSlice(allocator, " — возможно, файл превышает лимит Telegram Bot API 20 МБ]\n");
                }
            },
        }
    }

    // 4. Main user text (or default prompt for /tldr without args)
    const trimmed_text = std.mem.trim(u8, msg.text, " \t\r\n");
    if (trimmed_text.len > 0) {
        try out.appendSlice(allocator, trimmed_text);
    } else if (std.ascii.eqlIgnoreCase(msg.ephemeral_cmd, "tldr")) {
        try out.appendSlice(allocator, "Сделай краткое саммари последних сообщений в чате.");
    }

    return .{
        .prompt = try out.toOwnedSlice(allocator),
        .images = try images.toOwnedSlice(allocator),
    };
}

// ============================================================================
// Runtime State Types
// ============================================================================

const QueuedItem = struct {
    prompt: []u8,
    raw_text: []u8,
    images: [][]u8,
    chat_id: i64,
    reply_to_message_id: ?i64,
    silent: bool,

    fn deinit(self: *QueuedItem, allocator: std.mem.Allocator) void {
        allocator.free(self.prompt);
        allocator.free(self.raw_text);
        for (self.images) |img| allocator.free(img);
        allocator.free(self.images);
        self.* = undefined;
    }
};

const ActiveTurn = struct {
    allocator: std.mem.Allocator,
    draft_stream: ?telegram.DraftStream = null,
    silent: bool = false,
    text_buf: std.ArrayList(u8) = .empty,
    error_buf: std.ArrayList(u8) = .empty,
    model_buf: [128]u8 = undefined,
    model_len: usize = 0,
    effort_buf: [64]u8 = undefined,
    effort_len: usize = 0,
    last_usage: types.UsageStats = .{},
    done_seen: bool = false,

    fn deinit(self: *ActiveTurn) void {
        if (self.draft_stream) |*ds| ds.deinit();
        self.text_buf.deinit(self.allocator);
        self.error_buf.deinit(self.allocator);
    }

    fn setModel(self: *ActiveTurn, m: []const u8) void {
        if (m.len == 0) return;
        const n = @min(m.len, self.model_buf.len);
        @memcpy(self.model_buf[0..n], m[0..n]);
        self.model_len = n;
    }

    fn setEffort(self: *ActiveTurn, e: []const u8) void {
        if (e.len == 0) return;
        const n = @min(e.len, self.effort_buf.len);
        @memcpy(self.effort_buf[0..n], e[0..n]);
        self.effort_len = n;
    }

    fn modelSlice(self: *const ActiveTurn) []const u8 {
        return self.model_buf[0..self.model_len];
    }

    fn effortSlice(self: *const ActiveTurn) []const u8 {
        return self.effort_buf[0..self.effort_len];
    }
};

pub const SessionRuntime = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    proj: *ProjectRuntime,
    session_key: []u8,

    mutex: std.Io.Mutex = .init,
    event_mutex: std.Io.Mutex = .init,

    busy: bool = false,
    agent_session: ?*agent.AgentSession = null,
    last_used_ms: i64 = 0,
    last_input_tokens: u64 = 0,
    last_compact_unix: i64 = 0,
    compacted_while_idle: bool = false,

    active_turn: ?*ActiveTurn = null,
    pending_queue: std.ArrayList(QueuedItem) = .empty,

    fn create(
        allocator: std.mem.Allocator,
        io: std.Io,
        proj: *ProjectRuntime,
        session_key: []const u8,
    ) !*SessionRuntime {
        const self = try allocator.create(SessionRuntime);
        errdefer allocator.destroy(self);
        const key_dup = try allocator.dupe(u8, session_key);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .proj = proj,
            .session_key = key_dup,
            .last_used_ms = std.Io.Timestamp.now(io, .real).toMilliseconds(),
        };
        return self;
    }

    fn destroy(self: *SessionRuntime) void {
        if (self.agent_session) |sess| {
            sess.deinit();
            self.agent_session = null;
        }
        for (self.pending_queue.items) |*item| item.deinit(self.allocator);
        self.pending_queue.deinit(self.allocator);
        const alloc = self.allocator;
        alloc.free(self.session_key);
        alloc.destroy(self);
    }

    fn onAgentEvent(raw_ctx: *anyopaque, ev: types.AgentEvent) void {
        const self: *SessionRuntime = @ptrCast(@alignCast(raw_ctx));

        // Unsolicited ACP/agent events are logged cleanly without crashing or spamming.
        if (ev.unsolicited) {
            std.log.info(
                "zconnect [{s}/{s}] unsolicited event kind={s}: {s}",
                .{ self.proj.config.name, self.session_key, @tagName(ev.kind), ev.text },
            );
            return;
        }

        if (ev.kind == .session_id and ev.session_id.len > 0) {
            self.proj.store.setAgentSessionId(
                self.session_key,
                ev.session_id,
                self.proj.config.agent.kind.toString(),
            ) catch {};
            self.proj.store.saveAtomic() catch {};
        }

        self.event_mutex.lockUncancelable(self.io);
        defer self.event_mutex.unlock(self.io);

        const turn = self.active_turn orelse {
            std.log.debug(
                "zconnect [{s}/{s}] idle event kind={s}",
                .{ self.proj.config.name, self.session_key, @tagName(ev.kind) },
            );
            return;
        };

        if (ev.model.len > 0) turn.setModel(ev.model);
        if (ev.effort.len > 0) turn.setEffort(ev.effort);
        if (ev.usage.input_tokens > 0 or ev.usage.output_tokens > 0 or ev.usage.context_window_size > 0) {
            if (ev.usage.input_tokens > 0) turn.last_usage.input_tokens = ev.usage.input_tokens;
            if (ev.usage.output_tokens > 0) turn.last_usage.output_tokens = ev.usage.output_tokens;
            if (ev.usage.cached_input_tokens > 0) turn.last_usage.cached_input_tokens = ev.usage.cached_input_tokens;
            if (ev.usage.context_window_size > 0) turn.last_usage.context_window_size = ev.usage.context_window_size;
        }

        switch (ev.kind) {
            .text => {
                turn.text_buf.appendSlice(turn.allocator, ev.text) catch {};
            },
            .result => {
                if (ev.text.len > 0) {
                    turn.text_buf.clearRetainingCapacity();
                    turn.text_buf.appendSlice(turn.allocator, ev.text) catch {};
                }
            },
            .err => {
                turn.error_buf.clearRetainingCapacity();
                turn.error_buf.appendSlice(turn.allocator, ev.text) catch {};
            },
            .done => {
                turn.done_seen = true;
            },
            else => {},
        }

        if (!turn.silent) {
            if (turn.draft_stream) |*ds| {
                ds.pushEvent(ev) catch {};
            }
        }
    }
};

// ============================================================================
// ProjectRuntime
// ============================================================================

pub const ProjectRuntime = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    engine: *Engine,
    config: types.ProjectConfig,
    store: session.SessionStore,
    bot: telegram.TelegramBot,

    runtime_mutex: std.Io.Mutex = .init,
    model_override: []u8 = &.{},
    effort_override: []u8 = &.{},
    sessions: std.StringHashMapUnmanaged(*SessionRuntime) = .empty,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        engine: *Engine,
        proj_cfg: types.ProjectConfig,
        data_dir: []const u8,
    ) !*ProjectRuntime {
        const self = try allocator.create(ProjectRuntime);
        errdefer allocator.destroy(self);

        const store_path = try session.projectSessionPathForWorkDir(
            allocator,
            data_dir,
            proj_cfg.name,
            proj_cfg.agent.work_dir,
        );
        defer allocator.free(store_path);

        var store = try session.SessionStore.init(allocator, io, store_path);
        errdefer store.deinit();
        store.load() catch |err| {
            std.log.warn("zconnect [{s}] failed to load session store: {s}", .{ proj_cfg.name, @errorName(err) });
        };

        var bot = try telegram.TelegramBot.init(allocator, io, proj_cfg.telegram, data_dir);
        errdefer bot.deinit();
        try bot.setProjectName(proj_cfg.name);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .engine = engine,
            .config = proj_cfg,
            .store = store,
            .bot = bot,
        };
        return self;
    }

    pub fn deinit(self: *ProjectRuntime) void {
        var it = self.sessions.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.destroy();
        }
        self.sessions.deinit(self.allocator);

        if (self.model_override.len > 0) self.allocator.free(self.model_override);
        if (self.effort_override.len > 0) self.allocator.free(self.effort_override);

        self.bot.deinit();
        self.store.deinit();
        const alloc = self.allocator;
        alloc.destroy(self);
    }

    pub fn getOrCreateSessionState(self: *ProjectRuntime, session_key: []const u8) !*SessionRuntime {
        self.runtime_mutex.lockUncancelable(self.io);
        defer self.runtime_mutex.unlock(self.io);

        if (self.sessions.get(session_key)) |existing| return existing;

        const state = try SessionRuntime.create(self.allocator, self.io, self, session_key);
        errdefer state.destroy();

        const key_copy = try self.allocator.dupe(u8, session_key);
        errdefer self.allocator.free(key_copy);

        try self.sessions.put(self.allocator, key_copy, state);
        return state;
    }

    pub fn effectiveModelAlloc(self: *ProjectRuntime, allocator: std.mem.Allocator) ![]u8 {
        self.runtime_mutex.lockUncancelable(self.io);
        defer self.runtime_mutex.unlock(self.io);
        const src = if (self.model_override.len > 0) self.model_override else self.config.agent.model;
        return allocator.dupe(u8, src);
    }

    pub fn effectiveEffortAlloc(self: *ProjectRuntime, allocator: std.mem.Allocator) ![]u8 {
        self.runtime_mutex.lockUncancelable(self.io);
        defer self.runtime_mutex.unlock(self.io);
        const src = if (self.effort_override.len > 0)
            self.effort_override
        else if (self.config.agent.reasoning_effort.len > 0)
            self.config.agent.reasoning_effort
        else
            self.config.agent.thinking;
        return allocator.dupe(u8, src);
    }

    pub fn setModelOverride(self: *ProjectRuntime, model: []const u8) !void {
        self.runtime_mutex.lockUncancelable(self.io);
        defer self.runtime_mutex.unlock(self.io);
        const dup = try self.allocator.dupe(u8, model);
        if (self.model_override.len > 0) self.allocator.free(self.model_override);
        self.model_override = dup;
    }

    pub fn setEffortOverride(self: *ProjectRuntime, effort: []const u8) !void {
        self.runtime_mutex.lockUncancelable(self.io);
        defer self.runtime_mutex.unlock(self.io);
        const dup = try self.allocator.dupe(u8, effort);
        if (self.effort_override.len > 0) self.allocator.free(self.effort_override);
        self.effort_override = dup;
    }

    pub fn closeLiveSession(self: *ProjectRuntime, session_key: []const u8) void {
        self.runtime_mutex.lockUncancelable(self.io);
        const state_opt = self.sessions.get(session_key);
        self.runtime_mutex.unlock(self.io);

        const state = state_opt orelse return;
        state.mutex.lockUncancelable(self.io);
        const sess_opt = state.agent_session;
        state.agent_session = null;
        state.mutex.unlock(self.io);

        if (sess_opt) |sess| {
            sess.deinit();
        }
    }

    pub fn abortSession(self: *ProjectRuntime, session_key: []const u8) bool {
        self.runtime_mutex.lockUncancelable(self.io);
        const state_opt = self.sessions.get(session_key);
        self.runtime_mutex.unlock(self.io);

        const state = state_opt orelse return false;
        state.mutex.lockUncancelable(self.io);
        // Clear pending queued turns on explicit /stop
        for (state.pending_queue.items) |*item| item.deinit(state.allocator);
        state.pending_queue.clearRetainingCapacity();
        const sess_opt = state.agent_session;
        const was_busy = state.busy;
        state.mutex.unlock(self.io);

        if (sess_opt) |sess| {
            sess.abort();
            return true;
        }
        return was_busy;
    }

    pub fn liveSessionCount(self: *ProjectRuntime) usize {
        self.runtime_mutex.lockUncancelable(self.io);
        defer self.runtime_mutex.unlock(self.io);
        var count: usize = 0;
        var it = self.sessions.valueIterator();
        while (it.next()) |st_ptr| {
            const st = st_ptr.*;
            st.mutex.lockUncancelable(self.io);
            if (st.agent_session) |s| {
                if (s.isAlive()) count += 1;
            }
            st.mutex.unlock(self.io);
        }
        return count;
    }

    fn sendQuickReply(self: *ProjectRuntime, chat_id: i64, reply_to: ?i64, text: []const u8) void {
        self.bot.sendReply(chat_id, text, reply_to, null) catch |err| {
            std.log.warn("zconnect [{s}] sendReply error: {s}", .{ self.config.name, @errorName(err) });
        };
    }

    /// Handles a slash command if `msg` invokes a built-in command. Returns `true` if handled.
    pub fn tryHandleSlashCommand(
        self: *ProjectRuntime,
        session_key: []const u8,
        msg: types.IncomingMessage,
    ) !bool {
        if (msg.ephemeral_cmd.len > 0) return false;
        const parsed = telegram.chatlog.parseBotCommand(msg.text, self.bot.bot_username) orelse return false;
        if (!isBuiltinCommand(parsed.cmd)) return false;

        const reply_id: ?i64 = if (msg.message_id != 0) msg.message_id else null;

        if (!isCommandAllowed(self.config, msg.user_id, parsed.cmd)) {
            const denied = try std.fmt.allocPrint(self.allocator, "⛔ Команда `/{s}` недоступна.", .{parsed.cmd});
            defer self.allocator.free(denied);
            self.sendQuickReply(msg.chat_id, reply_id, denied);
            return true;
        }

        if (std.ascii.eqlIgnoreCase(parsed.cmd, "new")) {
            const rec = try self.store.newSession(session_key, parsed.args);
            self.store.saveAtomic() catch {};
            self.closeLiveSession(session_key);
            const reply = try std.fmt.allocPrint(self.allocator, "🆕 Новая сессия `{s}` создана.", .{rec.id});
            defer self.allocator.free(reply);
            self.sendQuickReply(msg.chat_id, reply_id, reply);
            return true;
        }

        if (std.ascii.eqlIgnoreCase(parsed.cmd, "stop")) {
            const stopped = self.abortSession(session_key);
            self.sendQuickReply(
                msg.chat_id,
                reply_id,
                if (stopped) "⏹️ Текущий запрос остановлен." else "ℹ️ Нет активного запроса.",
            );
            return true;
        }

        if (std.ascii.eqlIgnoreCase(parsed.cmd, "status")) {
            const status_text = try self.formatStatusMarkdown(self.allocator, session_key);
            defer self.allocator.free(status_text);
            self.sendQuickReply(msg.chat_id, reply_id, status_text);
            return true;
        }

        if (std.ascii.eqlIgnoreCase(parsed.cmd, "compact")) {
            const state = try self.getOrCreateSessionState(session_key);
            state.mutex.lockUncancelable(self.io);
            const sess_opt = state.agent_session;
            state.mutex.unlock(self.io);

            if (sess_opt) |sess| {
                if (sess.compact()) |_| {
                    state.mutex.lockUncancelable(self.io);
                    state.last_compact_unix = std.Io.Timestamp.now(self.io, .real).toSeconds();
                    state.mutex.unlock(self.io);
                    self.sendQuickReply(msg.chat_id, reply_id, "🗜️ Контекст сессии сжат.");
                } else |err| {
                    const err_msg = try std.fmt.allocPrint(self.allocator, "⚠️ Не удалось сжать контекст: `{s}`", .{@errorName(err)});
                    defer self.allocator.free(err_msg);
                    self.sendQuickReply(msg.chat_id, reply_id, err_msg);
                }
            } else {
                self.sendQuickReply(msg.chat_id, reply_id, "ℹ️ Нет активной живой сессии агента для сжатия.");
            }
            return true;
        }

        if (std.ascii.eqlIgnoreCase(parsed.cmd, "model")) {
            if (parsed.args.len == 0) {
                const cur = try self.effectiveModelAlloc(self.allocator);
                defer self.allocator.free(cur);
                const reply = try std.fmt.allocPrint(
                    self.allocator,
                    "🤖 Текущая модель: `{s}`",
                    .{if (cur.len > 0) cur else "(по умолчанию)"},
                );
                defer self.allocator.free(reply);
                self.sendQuickReply(msg.chat_id, reply_id, reply);
            } else {
                try self.setModelOverride(parsed.args);
                const reply = try std.fmt.allocPrint(self.allocator, "🤖 Модель обновлена: `{s}`", .{parsed.args});
                defer self.allocator.free(reply);
                self.sendQuickReply(msg.chat_id, reply_id, reply);
            }
            return true;
        }

        if (std.ascii.eqlIgnoreCase(parsed.cmd, "reasoning")) {
            if (parsed.args.len == 0) {
                const cur = try self.effectiveEffortAlloc(self.allocator);
                defer self.allocator.free(cur);
                const reply = try std.fmt.allocPrint(
                    self.allocator,
                    "🧠 Уровень рассуждений: `{s}`",
                    .{if (cur.len > 0) cur else "(по умолчанию)"},
                );
                defer self.allocator.free(reply);
                self.sendQuickReply(msg.chat_id, reply_id, reply);
            } else {
                try self.setEffortOverride(parsed.args);
                const reply = try std.fmt.allocPrint(self.allocator, "🧠 Уровень рассуждений обновлён: `{s}`", .{parsed.args});
                defer self.allocator.free(reply);
                self.sendQuickReply(msg.chat_id, reply_id, reply);
            }
            return true;
        }

        if (std.ascii.eqlIgnoreCase(parsed.cmd, "help")) {
            const help_md = try self.formatHelpMarkdown(self.allocator, msg.user_id);
            defer self.allocator.free(help_md);
            self.sendQuickReply(msg.chat_id, reply_id, help_md);
            return true;
        }

        return false;
    }

    pub fn formatStatusMarkdown(self: *ProjectRuntime, allocator: std.mem.Allocator, session_key: []const u8) ![]u8 {
        const rec = try self.store.getOrCreateActive(session_key);
        const model = try self.effectiveModelAlloc(allocator);
        defer allocator.free(model);
        const effort = try self.effectiveEffortAlloc(allocator);
        defer allocator.free(effort);

        self.runtime_mutex.lockUncancelable(self.io);
        const state_opt = self.sessions.get(session_key);
        self.runtime_mutex.unlock(self.io);

        var alive = false;
        var busy = false;
        var queued: usize = 0;
        if (state_opt) |st| {
            st.mutex.lockUncancelable(self.io);
            if (st.agent_session) |s| alive = s.isAlive();
            busy = st.busy;
            queued = st.pending_queue.items.len;
            st.mutex.unlock(self.io);
        }

        return std.fmt.allocPrint(
            allocator,
            "**Проект:** `{s}`\n**Агент:** `{s}`\n**Модель:** `{s}`\n**Усилие:** `{s}`\n**Сессия:** `{s}` (agent: `{s}`)\n**Статус:** {s} · busy={s} · queue={d}",
            .{
                self.config.name,
                self.config.agent.kind.toString(),
                if (model.len > 0) model else "default",
                if (effort.len > 0) effort else "default",
                rec.id,
                if (rec.agent_session_id.len > 0) rec.agent_session_id else "-",
                if (alive) "alive" else "idle",
                if (busy) "yes" else "no",
                queued,
            },
        );
    }

    pub fn formatHelpMarkdown(self: *ProjectRuntime, allocator: std.mem.Allocator, user_id: i64) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        try out.appendSlice(allocator, "**Доступные команды:**\n");
        const descs = [_]struct { cmd: []const u8, desc: []const u8 }{
            .{ .cmd = "new", .desc = "начать новую сессию" },
            .{ .cmd = "stop", .desc = "остановить текущий запрос" },
            .{ .cmd = "status", .desc = "показать статус проекта и сессии" },
            .{ .cmd = "compact", .desc = "сжать контекст сессии" },
            .{ .cmd = "model", .desc = "показать или сменить модель (`/model [name]`)" },
            .{ .cmd = "reasoning", .desc = "показать или сменить уровень рассуждений (`/reasoning [level]`)" },
            .{ .cmd = "help", .desc = "показать эту справку" },
        };
        for (descs) |item| {
            if (isCommandAllowed(self.config, user_id, item.cmd)) {
                try out.appendSlice(allocator, "- `/");
                try out.appendSlice(allocator, item.cmd);
                try out.appendSlice(allocator, "` — ");
                try out.appendSlice(allocator, item.desc);
                try out.append(allocator, '\n');
            }
        }
        if (self.config.telegram.ephemeral_commands.len > 0) {
            try out.appendSlice(allocator, "- Эфемерные команды: `");
            try out.appendSlice(allocator, self.config.telegram.ephemeral_commands);
            try out.appendSlice(allocator, "`\n");
        }
        return out.toOwnedSlice(allocator);
    }

    /// Entry point for incoming Telegram messages.
    /// When `async_turn == true` (production polling), spawns a worker thread for long-running
    /// agent turns so subsequent Telegram messages can immediately trigger `/stop`, `steer_mid_turn`,
    /// or `batch_queued`. When `async_turn == false`, executes synchronously.
    pub fn handleIncomingMessage(
        self: *ProjectRuntime,
        msg: types.IncomingMessage,
        async_turn: bool,
    ) !void {
        const session_key = try deriveSessionKey(self.allocator, self.config, msg);
        defer self.allocator.free(session_key);

        if (try self.tryHandleSlashCommand(session_key, msg)) {
            return;
        }

        var assembled = try assemblePrompt(
            self.allocator,
            self.io,
            self.config,
            self.engine.config.speech,
            msg,
        );
        defer assembled.deinit(self.allocator);

        if (assembled.prompt.len == 0 and assembled.images.len == 0) {
            return;
        }

        const reply_to: ?i64 = if (msg.message_id != 0) msg.message_id else null;
        try self.submitTurn(
            session_key,
            msg.chat_id,
            reply_to,
            assembled.prompt,
            msg.text,
            assembled.images,
            false,
            async_turn,
        );
    }

    pub fn submitTurn(
        self: *ProjectRuntime,
        session_key: []const u8,
        chat_id: i64,
        reply_to_message_id: ?i64,
        prompt: []const u8,
        raw_text: []const u8,
        images: []const []const u8,
        silent: bool,
        async_turn: bool,
    ) !void {
        const state = try self.getOrCreateSessionState(session_key);

        state.mutex.lockUncancelable(self.io);
        if (state.busy) {
            const sess_opt = state.agent_session;
            state.mutex.unlock(self.io);

            // Mid-turn steer attempt
            if (self.config.steer_mid_turn) {
                if (sess_opt) |sess| {
                    if (sess.steer(prompt) catch false) {
                        return;
                    }
                }
            }

            // Fallback to batch_queued
            if (self.config.batch_queued) {
                var queued_item = try makeQueuedItem(
                    self.allocator,
                    prompt,
                    raw_text,
                    images,
                    chat_id,
                    reply_to_message_id,
                    silent,
                );
                state.mutex.lockUncancelable(self.io);
                if (state.busy) {
                    state.pending_queue.append(state.allocator, queued_item) catch |err| {
                        state.mutex.unlock(self.io);
                        queued_item.deinit(self.allocator);
                        return err;
                    };
                    state.mutex.unlock(self.io);
                    return;
                }
                // Turn finished right as we checked; fall through and run now.
                state.busy = true;
                state.mutex.unlock(self.io);
                self.dispatchTurnItem(state, queued_item, async_turn);
                return;
            }
            return;
        }

        state.busy = true;
        state.mutex.unlock(self.io);

        const initial_item = makeQueuedItem(
            self.allocator,
            prompt,
            raw_text,
            images,
            chat_id,
            reply_to_message_id,
            silent,
        ) catch |err| {
            state.mutex.lockUncancelable(self.io);
            state.busy = false;
            state.mutex.unlock(self.io);
            return err;
        };

        self.dispatchTurnItem(state, initial_item, async_turn);
    }

    fn dispatchTurnItem(
        self: *ProjectRuntime,
        state: *SessionRuntime,
        item: QueuedItem,
        async_turn: bool,
    ) void {
        if (!async_turn) {
            self.runTurnLoop(state, item);
            return;
        }

        const WorkerArgs = struct {
            proj: *ProjectRuntime,
            state: *SessionRuntime,
            item: QueuedItem,
        };
        const args = self.allocator.create(WorkerArgs) catch {
            self.runTurnLoop(state, item);
            return;
        };
        args.* = .{ .proj = self, .state = state, .item = item };

        self.engine.incActiveWorkers();
        const thread = std.Thread.spawn(.{}, struct {
            fn entry(a: *WorkerArgs) void {
                const proj = a.proj;
                const st = a.state;
                const it = a.item;
                proj.allocator.destroy(a);
                defer proj.engine.decActiveWorkers();
                proj.runTurnLoop(st, it);
            }
        }.entry, .{args}) catch {
            self.engine.decActiveWorkers();
            const it = args.item;
            self.allocator.destroy(args);
            self.runTurnLoop(state, it);
            return;
        };
        thread.detach();
    }

    fn runTurnLoop(self: *ProjectRuntime, state: *SessionRuntime, first_item: QueuedItem) void {
        var current = first_item;
        while (true) {
            self.executeSingleTurn(state, &current);
            current.deinit(self.allocator);

            // Drain any batched messages queued while this turn was active.
            state.mutex.lockUncancelable(self.io);
            if (state.pending_queue.items.len == 0) {
                state.busy = false;
                state.mutex.unlock(self.io);
                return;
            }
            const next_item = combineQueuedItems(self.allocator, &state.pending_queue) catch |err| {
                std.log.warn("zconnect [{s}] failed combining queued items: {s}", .{ self.config.name, @errorName(err) });
                for (state.pending_queue.items) |*q| q.deinit(state.allocator);
                state.pending_queue.clearRetainingCapacity();
                state.busy = false;
                state.mutex.unlock(self.io);
                return;
            };
            state.mutex.unlock(self.io);
            current = next_item;
        }
    }

    fn executeSingleTurn(self: *ProjectRuntime, state: *SessionRuntime, item: *const QueuedItem) void {
        if (!item.silent and item.chat_id != 0) {
            self.bot.sendTyping(item.chat_id);
        }

        const agent_sess = self.engine.acquireAgentSession(self, state) catch |err| {
            std.log.err("zconnect [{s}/{s}] failed to start agent session: {s}", .{
                self.config.name,
                state.session_key,
                @errorName(err),
            });
            if (!item.silent and item.chat_id != 0) {
                const msg = std.fmt.allocPrint(self.allocator, "❌ Не удалось запустить агента: `{s}`", .{@errorName(err)}) catch return;
                defer self.allocator.free(msg);
                self.sendQuickReply(item.chat_id, item.reply_to_message_id, msg);
            }
            return;
        };

        var turn: ActiveTurn = .{
            .allocator = self.allocator,
            .silent = item.silent,
        };
        defer turn.deinit();

        if (!item.silent and item.chat_id != 0) {
            turn.draft_stream = telegram.DraftStream.init(
                self.allocator,
                &self.bot,
                item.chat_id,
                item.reply_to_message_id,
            );
        }

        state.event_mutex.lockUncancelable(self.io);
        state.active_turn = &turn;
        state.event_mutex.unlock(self.io);
        defer {
            state.event_mutex.lockUncancelable(self.io);
            state.active_turn = null;
            state.event_mutex.unlock(self.io);
        }

        const model_override = self.effectiveModelAlloc(self.allocator) catch return;
        defer self.allocator.free(model_override);
        const effort_override = self.effectiveEffortAlloc(self.allocator) catch return;
        defer self.allocator.free(effort_override);

        const rec = self.store.getOrCreateActive(state.session_key) catch null;
        const resume_sid = if (rec) |r| r.agent_session_id else "";

        var img_views: std.ArrayList([]const u8) = .empty;
        defer img_views.deinit(self.allocator);
        for (item.images) |p| {
            img_views.append(self.allocator, p) catch break;
        }

        const turn_err: ?anyerror = if (agent_sess.sendTurn(.{
            .prompt = item.prompt,
            .images = img_views.items,
            .session_id = resume_sid,
            .model_override = model_override,
            .effort_override = effort_override,
        })) |_| null else |err| err;

        // Update session activity timestamp & persist agent_session_id.
        const now_ms = std.Io.Timestamp.now(self.io, .real).toMilliseconds();
        const sid = agent_sess.currentSessionId();
        if (sid.len > 0) {
            self.store.setAgentSessionId(
                state.session_key,
                sid,
                self.config.agent.kind.toString(),
            ) catch {};
        }

        // Detach `state.active_turn` under `event_mutex` BEFORE reading `turn` buffers or
        // running `DraftStream.finish()`, so the background agent reader thread can never
        // concurrently mutate `turn.text_buf` / `turn.draft_stream` during final delivery.
        state.event_mutex.lockUncancelable(self.io);
        state.active_turn = null;
        const final_text = std.mem.trim(u8, turn.text_buf.items, " \t\r\n");
        const err_text = std.mem.trim(u8, turn.error_buf.items, " \t\r\n");
        const usage = turn.last_usage;
        const turn_model = turn.modelSlice();
        const turn_effort = turn.effortSlice();
        state.event_mutex.unlock(self.io);

        state.mutex.lockUncancelable(self.io);
        state.last_used_ms = now_ms;
        state.last_input_tokens = usage.input_tokens;
        state.compacted_while_idle = false;
        state.mutex.unlock(self.io);

        // Suppress delivery for silent cron jobs or strict NO_REPLY responses.
        const suppressed = shouldSuppressReply(item.silent, final_text);
        if (suppressed) {
            if (turn.draft_stream) |*ds| {
                if (ds.preview_message_id) |mid| {
                    self.bot.client.deleteMessage(ds.chat_id, mid) catch {};
                    ds.preview_message_id = null;
                }
                ds.finished = true;
            }
        } else if (item.chat_id != 0) {
            var footer_owned: ?[]u8 = null;
            defer if (footer_owned) |f| self.allocator.free(f);

            if (self.config.reply_footer) {
                const eff_model = if (turn_model.len > 0) turn_model else model_override;
                const eff_effort = if (turn_effort.len > 0) turn_effort else effort_override;
                footer_owned = statusline.renderFooter(self.allocator, self.io, self.config.display, .{
                    .model_id = eff_model,
                    .effort_level = eff_effort,
                    .total_input_tokens = usage.input_tokens,
                    .context_window_size = usage.context_window_size,
                }) catch null;
            }

            if (turn.draft_stream) |*ds| {
                const override_text: ?[]const u8 = if (final_text.len > 0)
                    final_text
                else if (turn_err) |te|
                    if (err_text.len > 0) err_text else @errorName(te)
                else
                    null;
                ds.finish(override_text, footer_owned) catch |err| {
                    std.log.warn("zconnect [{s}] DraftStream.finish error: {s}", .{ self.config.name, @errorName(err) });
                };
            }
        }

        // Persist conversation history
        if (item.raw_text.len > 0) {
            self.store.appendHistory(state.session_key, "user", item.raw_text, "") catch {};
        }
        if (final_text.len > 0) {
            self.store.appendHistory(state.session_key, "assistant", final_text, "") catch {};
        }
        self.store.saveAtomic() catch {};

        // Auto-compress check when token threshold exceeded
        if (self.config.auto_compress.enabled and
            self.config.auto_compress.max_tokens > 0 and
            usage.input_tokens >= self.config.auto_compress.max_tokens)
        {
            const now_sec = std.Io.Timestamp.now(self.io, .real).toSeconds();
            const min_gap_sec: i64 = @as(i64, self.config.auto_compress.min_gap_mins) * 60;
            state.mutex.lockUncancelable(self.io);
            const can_compact = (now_sec - state.last_compact_unix) >= min_gap_sec;
            if (can_compact) state.last_compact_unix = now_sec;
            state.mutex.unlock(self.io);

            if (can_compact) {
                agent_sess.compact() catch |err| {
                    std.log.warn("zconnect [{s}/{s}] auto_compress failed: {s}", .{
                        self.config.name,
                        state.session_key,
                        @errorName(err),
                    });
                };
            }
        }
    }
};

fn makeQueuedItem(
    allocator: std.mem.Allocator,
    prompt: []const u8,
    raw_text: []const u8,
    images: []const []const u8,
    chat_id: i64,
    reply_to_message_id: ?i64,
    silent: bool,
) !QueuedItem {
    const prompt_dup = try allocator.dupe(u8, prompt);
    errdefer allocator.free(prompt_dup);
    const raw_dup = try allocator.dupe(u8, raw_text);
    errdefer allocator.free(raw_dup);

    var imgs = try allocator.alloc([]u8, images.len);
    var built: usize = 0;
    errdefer {
        for (imgs[0..built]) |p| allocator.free(p);
        allocator.free(imgs);
    }
    for (images) |img| {
        imgs[built] = try allocator.dupe(u8, img);
        built += 1;
    }

    return .{
        .prompt = prompt_dup,
        .raw_text = raw_dup,
        .images = imgs,
        .chat_id = chat_id,
        .reply_to_message_id = reply_to_message_id,
        .silent = silent,
    };
}

fn combineQueuedItems(allocator: std.mem.Allocator, queue: *std.ArrayList(QueuedItem)) !QueuedItem {
    var prompt_out: std.ArrayList(u8) = .empty;
    errdefer prompt_out.deinit(allocator);
    var raw_out: std.ArrayList(u8) = .empty;
    errdefer raw_out.deinit(allocator);
    var images_out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (images_out.items) |p| allocator.free(p);
        images_out.deinit(allocator);
    }

    const last = queue.items[queue.items.len - 1];
    var all_silent = true;

    for (queue.items, 0..) |*it, idx| {
        if (!it.silent) all_silent = false;
        if (it.prompt.len > 0) {
            if (prompt_out.items.len > 0 and idx > 0) try prompt_out.appendSlice(allocator, "\n\n");
            try prompt_out.appendSlice(allocator, it.prompt);
        }
        if (it.raw_text.len > 0) {
            if (raw_out.items.len > 0 and idx > 0) try raw_out.appendSlice(allocator, "\n\n");
            try raw_out.appendSlice(allocator, it.raw_text);
        }
        for (it.images) |img| {
            try images_out.append(allocator, try allocator.dupe(u8, img));
        }
        it.deinit(allocator);
    }
    queue.clearRetainingCapacity();

    return .{
        .prompt = try prompt_out.toOwnedSlice(allocator),
        .raw_text = try raw_out.toOwnedSlice(allocator),
        .images = try images_out.toOwnedSlice(allocator),
        .chat_id = last.chat_id,
        .reply_to_message_id = last.reply_to_message_id,
        .silent = all_silent,
    };
}

// ============================================================================
// Core Engine
// ============================================================================

pub const Engine = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    config: types.Config,
    data_dir: []u8,
    sock_path: []u8,

    projects: std.ArrayList(*ProjectRuntime) = .empty,
    cron_store: cron.CronStore,
    ipc_server: ?ipc.Server = null,

    pool_mutex: std.Io.Mutex = .init,
    running: std.atomic.Value(bool) = .init(false),
    stop_event: std.Io.Event = .unset,

    workers_mutex: std.Io.Mutex = .init,
    workers_cond: std.Io.Condition = .init,
    active_workers: usize = 0,

    cron_thread: ?std.Thread = null,
    reaper_thread: ?std.Thread = null,
    poll_threads: std.ArrayList(std.Thread) = .empty,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        cfg: types.Config,
        effective_data_dir: []const u8,
    ) !*Engine {
        const self = try allocator.create(Engine);
        errdefer allocator.destroy(self);

        const data_dir_dup = try allocator.dupe(u8, effective_data_dir);
        errdefer allocator.free(data_dir_dup);

        const sock_path = if (cfg.api_socket.len > 0)
            try allocator.dupe(u8, cfg.api_socket)
        else
            try ipc.socketPath(allocator, data_dir_dup);
        errdefer allocator.free(sock_path);

        var cron_store = try cron.CronStore.init(allocator, io, data_dir_dup);
        errdefer cron_store.deinit();
        cron_store.load() catch |err| {
            std.log.warn("zconnect failed to load cron store: {s}", .{@errorName(err)});
        };

        self.* = .{
            .allocator = allocator,
            .io = io,
            .config = cfg,
            .data_dir = data_dir_dup,
            .sock_path = sock_path,
            .cron_store = cron_store,
        };
        errdefer self.deinitProjects();

        for (cfg.projects) |proj_cfg| {
            const rt = try ProjectRuntime.init(allocator, io, self, proj_cfg, data_dir_dup);
            errdefer rt.deinit();
            try self.projects.append(allocator, rt);
        }

        return self;
    }

    fn deinitProjects(self: *Engine) void {
        for (self.projects.items) |proj| proj.deinit();
        self.projects.deinit(self.allocator);
        self.projects = .empty;
    }

    pub fn deinit(self: *Engine) void {
        self.stop();
        self.poll_threads.deinit(self.allocator);
        self.deinitProjects();
        self.cron_store.deinit();
        self.allocator.free(self.sock_path);
        self.allocator.free(self.data_dir);
        const alloc = self.allocator;
        alloc.destroy(self);
    }

    pub fn findProject(self: *Engine, name: []const u8) ?*ProjectRuntime {
        if (name.len == 0 and self.projects.items.len == 1) {
            return self.projects.items[0];
        }
        for (self.projects.items) |proj| {
            if (std.mem.eql(u8, proj.config.name, name)) return proj;
        }
        return null;
    }

    pub fn ipcHandler(self: *Engine) ipc.Handler {
        return .{
            .userdata = self,
            .onStatus = ipcOnStatus,
            .onSend = ipcOnSend,
            .onCronList = ipcOnCronList,
            .onCronAdd = ipcOnCronAdd,
            .onCronRun = ipcOnCronRun,
            .onCronDelete = ipcOnCronDelete,
        };
    }

    /// Starts the IPC Unix socket server, cron scheduler thread, idle session reaper thread,
    /// and Telegram polling threads for all projects with a configured bot token.
    pub fn start(self: *Engine) !void {
        if (self.running.swap(true, .acq_rel)) return;
        self.stop_event = .unset;

        // 1. Start IPC server (store in `self.ipc_server` BEFORE `start()` so its thread pointer is stable!)
        self.ipc_server = try ipc.Server.init(self.allocator, self.io, self.sock_path, self.ipcHandler());
        errdefer {
            if (self.ipc_server) |*s| {
                s.stop();
                self.ipc_server = null;
            }
        }
        try self.ipc_server.?.start();

        // 2. Start Cron scheduler thread
        self.cron_thread = try std.Thread.spawn(.{}, cronSchedulerLoop, .{self});

        // 3. Start Idle session reaper thread
        self.reaper_thread = try std.Thread.spawn(.{}, idleReaperLoop, .{self});

        // 4. Start Telegram polling thread per project with non-empty token or receiver_socket
        for (self.projects.items) |proj| {
            if (proj.config.telegram.token.len == 0 and proj.config.telegram.receiver_socket.len == 0) continue;
            const t = try std.Thread.spawn(.{}, projectPollLoop, .{proj});
            try self.poll_threads.append(self.allocator, t);
        }
    }

    /// Stops all loops, aborts active agent turns, waits for in-flight workers, and unlinks IPC socket.
    pub fn stop(self: *Engine) void {
        const was_running = self.running.swap(false, .acq_rel);
        self.stop_event.set(self.io);

        // Stop Telegram bots
        for (self.projects.items) |proj| {
            proj.bot.stop();
        }

        // Stop IPC server first so no new requests arrive
        if (self.ipc_server) |*srv| {
            srv.stop();
            self.ipc_server = null;
        }

        // Abort all live agent sessions so in-flight turns exit quickly
        for (self.projects.items) |proj| {
            proj.runtime_mutex.lockUncancelable(self.io);
            var it = proj.sessions.valueIterator();
            while (it.next()) |st_ptr| {
                const st = st_ptr.*;
                st.mutex.lockUncancelable(self.io);
                if (st.agent_session) |sess| sess.abort();
                st.mutex.unlock(self.io);
            }
            proj.runtime_mutex.unlock(self.io);
        }

        if (self.cron_thread) |t| {
            t.join();
            self.cron_thread = null;
        }
        if (self.reaper_thread) |t| {
            t.join();
            self.reaper_thread = null;
        }
        for (self.poll_threads.items) |t| {
            t.join();
        }
        self.poll_threads.clearRetainingCapacity();

        // Wait for any detached turn/cron workers to finish cleanly before deinit.
        if (was_running) {
            self.waitForWorkers();
        }
    }

    fn incActiveWorkers(self: *Engine) void {
        self.workers_mutex.lockUncancelable(self.io);
        self.active_workers += 1;
        self.workers_mutex.unlock(self.io);
    }

    fn decActiveWorkers(self: *Engine) void {
        self.workers_mutex.lockUncancelable(self.io);
        if (self.active_workers > 0) self.active_workers -= 1;
        if (self.active_workers == 0) {
            self.workers_cond.broadcast(self.io);
        }
        self.workers_mutex.unlock(self.io);
    }

    fn waitForWorkers(self: *Engine) void {
        self.workers_mutex.lockUncancelable(self.io);
        defer self.workers_mutex.unlock(self.io);
        while (self.active_workers > 0) {
            self.workers_cond.waitUncancelable(self.io, &self.workers_mutex);
        }
    }

    /// Acquires or lazily spawns/resumes an `AgentSession` for `(proj, state)`,
    /// enforcing the global `max_live_sessions` LRU cap.
    pub fn acquireAgentSession(
        self: *Engine,
        proj: *ProjectRuntime,
        state: *SessionRuntime,
    ) !*agent.AgentSession {
        const now_ms = std.Io.Timestamp.now(self.io, .real).toMilliseconds();

        state.mutex.lockUncancelable(self.io);
        if (state.agent_session) |existing| {
            if (existing.isAlive()) {
                state.last_used_ms = now_ms;
                state.mutex.unlock(self.io);
                return existing;
            }
            state.agent_session = null;
            state.mutex.unlock(self.io);
            existing.deinit();
        } else {
            state.mutex.unlock(self.io);
        }

        // Enforce global LRU cap before spawning a new live session.
        self.evictLruIfNeeded();

        const rec = try proj.store.getOrCreateActive(state.session_key);
        const eff_model = try proj.effectiveModelAlloc(self.allocator);
        defer self.allocator.free(eff_model);
        const eff_effort = try proj.effectiveEffortAlloc(self.allocator);
        defer self.allocator.free(eff_effort);

        var agent_cfg = proj.config.agent;
        if (eff_model.len > 0) agent_cfg.model = eff_model;
        if (eff_effort.len > 0) {
            agent_cfg.reasoning_effort = eff_effort;
            agent_cfg.thinking = eff_effort;
        }

        const new_sess = try agent.AgentSession.start(
            self.allocator,
            self.io,
            agent_cfg,
            rec.agent_session_id,
            @ptrCast(state),
            SessionRuntime.onAgentEvent,
        );
        errdefer new_sess.deinit();

        const sid = new_sess.currentSessionId();
        if (sid.len > 0) {
            proj.store.setAgentSessionId(
                state.session_key,
                sid,
                proj.config.agent.kind.toString(),
            ) catch {};
            proj.store.saveAtomic() catch {};
        }

        state.mutex.lockUncancelable(self.io);
        state.agent_session = new_sess;
        state.last_used_ms = now_ms;
        state.mutex.unlock(self.io);
        return new_sess;
    }

    /// Evicts least-recently-used idle `AgentSession`s until total live sessions < `max_live_sessions`.
    pub fn evictLruIfNeeded(self: *Engine) void {
        const cap = self.config.max_live_sessions;
        if (cap == 0) return;

        self.pool_mutex.lockUncancelable(self.io);
        defer self.pool_mutex.unlock(self.io);

        while (true) {
            var live_count: usize = 0;
            var victim: ?*SessionRuntime = null;
            var oldest_ms: i64 = std.math.maxInt(i64);

            for (self.projects.items) |proj| {
                proj.runtime_mutex.lockUncancelable(self.io);
                var it = proj.sessions.valueIterator();
                while (it.next()) |st_ptr| {
                    const st = st_ptr.*;
                    st.mutex.lockUncancelable(self.io);
                    if (st.agent_session) |s| {
                        if (s.isAlive()) {
                            live_count += 1;
                            if (!st.busy and !isKeepAliveSession(proj.config, st.session_key) and st.last_used_ms < oldest_ms) {
                                oldest_ms = st.last_used_ms;
                                victim = st;
                            }
                        }
                    }
                    st.mutex.unlock(self.io);
                }
                proj.runtime_mutex.unlock(self.io);
            }

            if (live_count < cap) break;
            const target = victim orelse break;

            target.mutex.lockUncancelable(self.io);
            const sess_to_close = if (!target.busy) blk: {
                const s = target.agent_session;
                target.agent_session = null;
                break :blk s;
            } else null;
            target.mutex.unlock(self.io);

            if (sess_to_close) |s| {
                std.log.info("zconnect LRU evicting idle agent session [{s}/{s}]", .{
                    target.proj.config.name,
                    target.session_key,
                });
                s.deinit();
            } else {
                break;
            }
        }
    }

    /// Reaps idle agent sessions exceeding `agent_session_idle_timeout_mins` and runs
    /// optional `idle_compact_mins` compaction.
    pub fn reapIdleSessionsOnce(self: *Engine, now_ms: i64) void {
        for (self.projects.items) |proj| {
            const timeout_ms: i64 = @as(i64, proj.config.agent_session_idle_timeout_mins) * 60 * 1000;
            const compact_ms: i64 = @as(i64, proj.config.idle_compact_mins) * 60 * 1000;
            if (timeout_ms == 0 and compact_ms == 0) continue;

            var to_close: std.ArrayList(*agent.AgentSession) = .empty;
            defer to_close.deinit(self.allocator);

            var to_compact: std.ArrayList(*agent.AgentSession) = .empty;
            defer to_compact.deinit(self.allocator);

            proj.runtime_mutex.lockUncancelable(self.io);
            var it = proj.sessions.valueIterator();
            while (it.next()) |st_ptr| {
                const st = st_ptr.*;
                st.mutex.lockUncancelable(self.io);
                if (!st.busy) {
                    if (st.agent_session) |sess| {
                        const idle_ms = now_ms - st.last_used_ms;
                        const keep_alive = isKeepAliveSession(proj.config, st.session_key);
                        if (timeout_ms > 0 and !keep_alive and idle_ms >= timeout_ms) {
                            st.agent_session = null;
                            to_close.append(self.allocator, sess) catch {
                                st.agent_session = sess;
                            };
                        } else if (compact_ms > 0 and
                            !st.compacted_while_idle and
                            idle_ms >= compact_ms and
                            st.last_input_tokens >= proj.config.idle_compact_min_tokens)
                        {
                            st.compacted_while_idle = true;
                            to_compact.append(self.allocator, sess) catch {};
                        }
                    }
                }
                st.mutex.unlock(self.io);
            }
            proj.runtime_mutex.unlock(self.io);

            for (to_compact.items) |sess| {
                sess.compact() catch {};
            }
            for (to_close.items) |sess| {
                sess.deinit();
            }
        }
    }

    fn idleReaperLoop(self: *Engine) void {
        while (self.running.load(.acquire)) {
            self.stop_event.waitTimeout(self.io, .{
                .duration = .{
                    .raw = std.Io.Duration.fromSeconds(30),
                    .clock = .awake,
                },
            }) catch {};
            if (!self.running.load(.acquire)) break;
            const now_ms = std.Io.Timestamp.now(self.io, .real).toMilliseconds();
            self.reapIdleSessionsOnce(now_ms);
        }
    }

    fn cronSchedulerLoop(self: *Engine) void {
        while (self.running.load(.acquire)) {
            self.stop_event.waitTimeout(self.io, .{
                .duration = .{
                    .raw = std.Io.Duration.fromSeconds(30),
                    .clock = .awake,
                },
            }) catch {};
            if (!self.running.load(.acquire)) break;

            // Reload jobs.json so out-of-band CLI edits (enable/disable) take effect immediately.
            self.cron_store.load() catch {};

            const now_unix = std.Io.Timestamp.now(self.io, .real).toSeconds();
            const due = self.cron_store.dueJobs(self.allocator, now_unix) catch continue;
            defer cron.CronStore.freeJobs(self.allocator, due);

            for (due) |job| {
                self.executeCronJob(job, now_unix);
            }
        }
    }

    pub fn executeCronJob(self: *Engine, job: types.CronJob, now_unix: i64) void {
        if (job.exec.len > 0) {
            self.executeShellCronJob(job, now_unix);
            return;
        }

        const proj = self.findProject(job.project) orelse {
            _ = self.cron_store.markRun(job.id, now_unix, "project not found") catch {};
            return;
        };

        const chat_id = parseChatIdFromSessionKey(job.session_key) orelse 0;
        if (proj.submitTurn(
            job.session_key,
            chat_id,
            null,
            job.prompt,
            job.prompt,
            &.{},
            job.silent,
            false,
        )) |_| {
            _ = self.cron_store.markRun(job.id, now_unix, "") catch {};
        } else |err| {
            _ = self.cron_store.markRun(job.id, now_unix, @errorName(err)) catch {};
        }
    }

    fn executeShellCronJob(self: *Engine, job: types.CronJob, now_unix: i64) void {
        const argv: []const []const u8 = if (builtin.os.tag == .windows)
            &.{ "cmd.exe", "/C", job.exec }
        else
            &.{ "/bin/sh", "-c", job.exec };

        const res = std.process.run(self.allocator, self.io, .{
            .argv = argv,
            .stdout_limit = .limited(256 * 1024),
            .stderr_limit = .limited(64 * 1024),
        }) catch |err| {
            _ = self.cron_store.markRun(job.id, now_unix, @errorName(err)) catch {};
            return;
        };
        defer self.allocator.free(res.stdout);
        defer self.allocator.free(res.stderr);

        const failed = switch (res.term) {
            .exited => |code| code != 0,
            else => true,
        };

        if (failed) {
            const err_slice = std.mem.trim(u8, res.stderr, " \t\r\n");
            _ = self.cron_store.markRun(
                job.id,
                now_unix,
                if (err_slice.len > 0) err_slice else "exec failed",
            ) catch {};
            return;
        }

        const out_trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
        if (!shouldSuppressReply(job.silent, out_trimmed) and out_trimmed.len > 0) {
            if (self.findProject(job.project)) |proj| {
                if (parseChatIdFromSessionKey(job.session_key)) |chat_id| {
                    proj.bot.sendReply(chat_id, out_trimmed, null, null) catch {};
                }
            }
        }
        _ = self.cron_store.markRun(job.id, now_unix, "") catch {};
    }

    fn projectPollLoop(proj: *ProjectRuntime) void {
        const onMsg = struct {
            fn handle(p: *ProjectRuntime, bot: *telegram.TelegramBot, msg: *const types.IncomingMessage) void {
                _ = bot;
                p.handleIncomingMessage(msg.*, true) catch |err| {
                    std.log.warn("zconnect [{s}] handleIncomingMessage error: {s}", .{
                        p.config.name,
                        @errorName(err),
                    });
                };
            }
        }.handle;

        proj.bot.pollLoop(proj, onMsg) catch |err| {
            if (proj.engine.running.load(.acquire)) {
                std.log.err("zconnect [{s}] Telegram pollLoop exited: {s}", .{
                    proj.config.name,
                    @errorName(err),
                });
            }
        };
    }

    // ── IPC Handler Callbacks ────────────────────────────────────────────────

    fn ipcOnStatus(ud: ?*anyopaque, allocator: std.mem.Allocator) !ipc.Response {
        const self: *Engine = @ptrCast(@alignCast(ud.?));

        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };

        try jw.beginObject();
        try jw.objectField("status");
        try jw.write("running");
        try jw.objectField("max_live_sessions");
        try jw.write(self.config.max_live_sessions);

        const jobs = try self.cron_store.list(allocator);
        defer cron.CronStore.freeJobs(allocator, jobs);
        try jw.objectField("cron_jobs");
        try jw.write(jobs.len);

        try jw.objectField("projects");
        try jw.beginArray();
        for (self.projects.items) |proj| {
            const eff_model = try proj.effectiveModelAlloc(allocator);
            defer allocator.free(eff_model);

            try jw.beginObject();
            try jw.objectField("name");
            try jw.write(proj.config.name);
            try jw.objectField("agent");
            try jw.write(proj.config.agent.kind.toString());
            try jw.objectField("model");
            try jw.write(eff_model);
            try jw.objectField("live_sessions");
            try jw.write(proj.liveSessionCount());
            try jw.endObject();
        }
        try jw.endArray();
        try jw.endObject();

        return .{
            .status_code = 200,
            .body = try out.toOwnedSlice(),
            .owned = true,
        };
    }

    fn ipcOnSend(ud: ?*anyopaque, allocator: std.mem.Allocator, req: ipc.SendRequest) !ipc.Response {
        const self: *Engine = @ptrCast(@alignCast(ud.?));
        const proj = self.findProject(req.project) orelse {
            return .{
                .status_code = 404,
                .body = try allocator.dupe(u8, "{\"error\":\"project not found\"}"),
                .owned = true,
            };
        };

        const chat_id = parseChatIdFromSessionKey(req.session_key) orelse {
            return .{
                .status_code = 400,
                .body = try allocator.dupe(u8, "{\"error\":\"invalid session_key\"}"),
                .owned = true,
            };
        };

        if (req.message.len == 0 and req.images.len == 0) {
            return .{
                .status_code = 400,
                .body = try allocator.dupe(u8, "{\"error\":\"message or images required\"}"),
                .owned = true,
            };
        }

        if (req.message.len > 0) {
            try proj.bot.sendReply(chat_id, req.message, null, null);
        }
        for (req.images) |img_path| {
            if (img_path.len == 0) continue;
            _ = try proj.bot.client.sendPhotoMultipart(chat_id, img_path, null, null, null);
        }

        const body = try std.json.Stringify.valueAlloc(allocator, .{
            .ok = true,
            .project = proj.config.name,
            .chat_id = chat_id,
            .images = req.images.len,
        }, .{});
        return .{ .status_code = 200, .body = body, .owned = true };
    }

    fn ipcOnCronList(ud: ?*anyopaque, allocator: std.mem.Allocator, project_filter: ?[]const u8) !ipc.Response {
        const self: *Engine = @ptrCast(@alignCast(ud.?));
        self.cron_store.load() catch {};

        const jobs = try self.cron_store.list(allocator);
        defer cron.CronStore.freeJobs(allocator, jobs);

        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        var jw: std.json.Stringify = .{ .writer = &out.writer };

        try jw.beginArray();
        for (jobs) |job| {
            if (project_filter) |pf| {
                if (pf.len > 0 and !std.mem.eql(u8, job.project, pf)) continue;
            }
            try jw.write(job);
        }
        try jw.endArray();

        return .{
            .status_code = 200,
            .body = try out.toOwnedSlice(),
            .owned = true,
        };
    }

    fn ipcOnCronAdd(ud: ?*anyopaque, allocator: std.mem.Allocator, req: ipc.CronAddRequest) !ipc.Response {
        const self: *Engine = @ptrCast(@alignCast(ud.?));
        if (req.project.len == 0 or req.session_key.len == 0 or req.cron_expr.len == 0) {
            return .{
                .status_code = 400,
                .body = try allocator.dupe(u8, "{\"error\":\"project, session_key, and cron_expr are required\"}"),
                .owned = true,
            };
        }
        if (req.prompt.len == 0 and req.exec.len == 0) {
            return .{
                .status_code = 400,
                .body = try allocator.dupe(u8, "{\"error\":\"prompt or exec is required\"}"),
                .owned = true,
            };
        }

        const id = self.cron_store.add(.{
            .id = "",
            .project = req.project,
            .session_key = req.session_key,
            .cron_expr = req.cron_expr,
            .prompt = req.prompt,
            .exec = req.exec,
            .description = req.description,
            .enabled = true,
            .silent = req.silent orelse false,
        }) catch |err| {
            const err_body = try std.fmt.allocPrint(allocator, "{{\"error\":\"{s}\"}}", .{@errorName(err)});
            return .{ .status_code = 400, .body = err_body, .owned = true };
        };
        defer self.allocator.free(id);

        const body = try std.json.Stringify.valueAlloc(allocator, .{
            .ok = true,
            .id = id,
        }, .{});
        return .{ .status_code = 201, .body = body, .owned = true };
    }

    fn ipcOnCronRun(ud: ?*anyopaque, allocator: std.mem.Allocator, id: []const u8) !ipc.Response {
        const self: *Engine = @ptrCast(@alignCast(ud.?));
        self.cron_store.load() catch {};

        const job_opt = try self.cron_store.get(self.allocator, id);
        var job = job_opt orelse {
            return .{
                .status_code = 404,
                .body = try allocator.dupe(u8, "{\"error\":\"cron job not found\"}"),
                .owned = true,
            };
        };

        const RunArgs = struct {
            engine: *Engine,
            job: types.CronJob,
        };
        const args = self.allocator.create(RunArgs) catch |err| {
            cron.CronStore.freeJob(self.allocator, &job);
            return err;
        };
        args.* = .{ .engine = self, .job = job };

        self.incActiveWorkers();
        if (std.Thread.spawn(.{}, struct {
            fn entry(a: *RunArgs) void {
                const eng = a.engine;
                var owned_job = a.job;
                eng.allocator.destroy(a);
                defer eng.decActiveWorkers();
                defer cron.CronStore.freeJob(eng.allocator, &owned_job);
                const now_unix = std.Io.Timestamp.now(eng.io, .real).toSeconds();
                eng.executeCronJob(owned_job, now_unix);
            }
        }.entry, .{args})) |thread| {
            thread.detach();
        } else |_| {
            self.decActiveWorkers();
            var owned_job = args.job;
            self.allocator.destroy(args);
            defer cron.CronStore.freeJob(self.allocator, &owned_job);
            const now_unix = std.Io.Timestamp.now(self.io, .real).toSeconds();
            self.executeCronJob(owned_job, now_unix);
        }

        const body = try std.json.Stringify.valueAlloc(allocator, .{
            .ok = true,
            .id = id,
            .status = "triggered",
        }, .{});
        return .{ .status_code = 202, .body = body, .owned = true };
    }

    fn ipcOnCronDelete(ud: ?*anyopaque, allocator: std.mem.Allocator, id: []const u8) !ipc.Response {
        const self: *Engine = @ptrCast(@alignCast(ud.?));
        const deleted = try self.cron_store.delete(id);
        if (!deleted) {
            return .{
                .status_code = 404,
                .body = try allocator.dupe(u8, "{\"error\":\"cron job not found\"}"),
                .owned = true,
            };
        }
        const body = try std.json.Stringify.valueAlloc(allocator, .{
            .ok = true,
            .deleted = id,
        }, .{});
        return .{ .status_code = 200, .body = body, .owned = true };
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

test "role resolution and command permissions (user_ids, wildcard, admin_from, commands_from)" {
    const admin_uids = [_][]const u8{"100"};
    const member_uids = [_][]const u8{"*"};
    const member_disabled = [_][]const u8{ "new", "/compact", "model" };
    const roles = [_]types.RoleConfig{
        .{ .name = "admin", .user_ids = &admin_uids, .disabled_commands = &.{} },
        .{ .name = "member", .user_ids = &member_uids, .disabled_commands = &member_disabled },
    };
    const proj_disabled = [_][]const u8{"reasoning"};

    const cfg: types.ProjectConfig = .{
        .name = "demo",
        .admin_from = "999",
        .disabled_commands = &proj_disabled,
        .default_role = "member",
        .roles = &roles,
        .telegram = .{
            .commands_from = "100, 200",
        },
    };

    // User 100: explicit admin role + in commands_from
    try std.testing.expect(isCommandAllowed(cfg, 100, "new"));
    try std.testing.expect(isCommandAllowed(cfg, 100, "compact"));
    try std.testing.expect(!isCommandAllowed(cfg, 100, "reasoning")); // project-wide disabled

    // User 999: admin_from bypasses commands_from & member wildcard restrictions
    try std.testing.expect(isAdmin(cfg, 999));
    try std.testing.expect(isCommandAllowed(cfg, 999, "new"));
    try std.testing.expect(isCommandAllowed(cfg, 999, "model"));

    // User 200: in commands_from, matches wildcard member role
    try std.testing.expect(!isCommandAllowed(cfg, 200, "new"));
    try std.testing.expect(!isCommandAllowed(cfg, 200, "compact"));
    try std.testing.expect(!isCommandAllowed(cfg, 200, "model"));
    try std.testing.expect(isCommandAllowed(cfg, 200, "status"));
    try std.testing.expect(isCommandAllowed(cfg, 200, "help"));

    // User 300: blocked by commands_from
    try std.testing.expect(!isCommandAllowed(cfg, 300, "status"));
}

test "NO_REPLY and silent cron suppression" {
    try std.testing.expect(shouldSuppressReply(true, "Hello user"));
    try std.testing.expect(shouldSuppressReply(true, ""));
    try std.testing.expect(shouldSuppressReply(false, "NO_REPLY"));
    try std.testing.expect(shouldSuppressReply(false, "  NO_REPLY \n"));
    try std.testing.expect(!shouldSuppressReply(false, "NO_REPLY please check"));
    try std.testing.expect(!shouldSuppressReply(false, "Everything is OK"));
}

test "deriveSessionKey and parseChatIdFromSessionKey" {
    const alloc = std.testing.allocator;

    const priv_cfg: types.ProjectConfig = .{
        .name = "p",
        .telegram = .{ .share_session_in_channel = false },
    };
    const shared_cfg: types.ProjectConfig = .{
        .name = "p",
        .telegram = .{ .share_session_in_channel = true },
    };

    // Private chat
    const k1 = try deriveSessionKey(alloc, priv_cfg, .{
        .chat_id = 555,
        .user_id = 555,
        .chat_type = "private",
    });
    defer alloc.free(k1);
    try std.testing.expectEqualStrings("telegram:555:555", k1);
    try std.testing.expectEqual(@as(?i64, 555), parseChatIdFromSessionKey(k1));

    // Shared group chat
    const k2 = try deriveSessionKey(alloc, shared_cfg, .{
        .chat_id = -100123456,
        .user_id = 42,
        .chat_type = "supergroup",
    });
    defer alloc.free(k2);
    try std.testing.expectEqualStrings("telegram:-100123456", k2);
    try std.testing.expectEqual(@as(?i64, -100123456), parseChatIdFromSessionKey(k2));

    // Ephemeral /ask or /tldr
    const k3 = try deriveSessionKey(alloc, shared_cfg, .{
        .chat_id = -100123456,
        .user_id = 42,
        .chat_type = "supergroup",
        .ephemeral_cmd = "ask",
    });
    defer alloc.free(k3);
    try std.testing.expectEqualStrings("telegram:-100123456:ephemeral:42", k3);
    try std.testing.expectEqual(@as(?i64, -100123456), parseChatIdFromSessionKey(k3));
}

test "assemblePrompt injects sender header, group chat context, and attachments" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const abs_dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(abs_dir);

    try telegram.chatlog.appendMessage(alloc, io, abs_dir, -100777, .{
        .id = 10,
        .date = "2026-12-17T12:00:00Z",
        .from_id = 11,
        .from = "Alice",
        .text = "Did anyone test Wave 2?",
    });

    const cfg: types.ProjectConfig = .{
        .name = "grp",
        .inject_sender = true,
        .telegram = .{
            .chat_log_dir = abs_dir,
            .context_inject_max = 10,
        },
    };

    const atts = [_]types.Attachment{
        .{ .kind = .image, .path = "/tmp/pic.png" },
        .{ .kind = .document, .path = "/tmp/spec.pdf" },
    };

    var assembled = try assemblePrompt(alloc, io, cfg, .{}, .{
        .chat_id = -100777,
        .user_id = 42,
        .sender_name = "Bob \"Dev\"",
        .chat_type = "supergroup",
        .text = "Summarize this",
        .attachments = &atts,
    });
    defer assembled.deinit(alloc);

    try std.testing.expect(std.mem.startsWith(u8, assembled.prompt, "[zconnect sender_id=42 sender_name=\"Bob \\\"Dev\\\"\"]\n"));
    try std.testing.expect(std.mem.indexOf(u8, assembled.prompt, "[Сообщения в чате с прошлого обращения к боту]") != null);
    try std.testing.expect(std.mem.indexOf(u8, assembled.prompt, "Did anyone test Wave 2?") != null);
    try std.testing.expect(std.mem.indexOf(u8, assembled.prompt, "[Прикреплённый файл: /tmp/spec.pdf]") != null);
    try std.testing.expect(std.mem.endsWith(u8, assembled.prompt, "Summarize this"));
    try std.testing.expectEqual(@as(usize, 1), assembled.images.len);
    try std.testing.expectEqualStrings("/tmp/pic.png", assembled.images[0]);
}

test "Engine IPC handlers wiring (status, cron add/list/delete) with zero leaks" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const abs_dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(abs_dir);

    const projects = [_]types.ProjectConfig{
        .{
            .name = "alpha",
            .agent = .{
                .kind = .codex,
                .model = "gpt-5.4",
                .work_dir = abs_dir,
            },
            .telegram = .{
                .token = "", // no network polling in unit test
            },
        },
    };

    const cfg: types.Config = .{
        .data_dir = abs_dir,
        .max_live_sessions = 4,
        .projects = &projects,
    };

    const engine = try Engine.init(alloc, io, cfg, abs_dir);
    defer engine.deinit();
    try engine.start();

    // 1. GET /api/v1/status
    var status_resp = try ipc.clientStatus(alloc, io, engine.sock_path);
    defer status_resp.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 200), status_resp.status_code);
    try std.testing.expect(std.mem.indexOf(u8, status_resp.body, "\"alpha\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, status_resp.body, "\"codex\"") != null);

    // 2. POST /api/v1/cron
    var add_resp = try ipc.clientCronAdd(alloc, io, engine.sock_path, .{
        .project = "alpha",
        .session_key = "telegram:123:456",
        .cron_expr = "0 9 * * *",
        .prompt = "Good morning",
        .description = "daily check",
        .silent = true,
    });
    defer add_resp.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 201), add_resp.status_code);

    var parsed_add = try std.json.parseFromSlice(std.json.Value, alloc, add_resp.body, .{});
    defer parsed_add.deinit();
    const job_id = parsed_add.value.object.get("id").?.string;
    try std.testing.expect(job_id.len > 0);

    // 3. GET /api/v1/cron
    var list_resp = try ipc.clientCronList(alloc, io, engine.sock_path);
    defer list_resp.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 200), list_resp.status_code);
    try std.testing.expect(std.mem.indexOf(u8, list_resp.body, job_id) != null);
    try std.testing.expect(std.mem.indexOf(u8, list_resp.body, "\"silent\":true") != null);

    // 4. DELETE /api/v1/cron?id=...
    var del_resp = try ipc.clientCronDelete(alloc, io, engine.sock_path, job_id);
    defer del_resp.deinit(alloc);
    try std.testing.expectEqual(@as(u16, 200), del_resp.status_code);
    try std.testing.expect(std.mem.indexOf(u8, del_resp.body, job_id) != null);

    // Verify deleted
    var list_resp2 = try ipc.clientCronList(alloc, io, engine.sock_path);
    defer list_resp2.deinit(alloc);
    try std.testing.expectEqualStrings("[]", list_resp2.body);
}

test "Engine end-to-end mock agent turn with silent NO_REPLY and session persistence" {
    if (builtin.os.tag == .windows) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const abs_dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(abs_dir);

    const mock_script =
        \\cat >/dev/null
        \\printf '{"type":"thread.started","thread_id":"th_engine_1"}\n'
        \\printf '{"type":"item.completed","item":{"type":"agent_message","text":"NO_REPLY"}}\n'
        \\printf '{"type":"turn.completed","usage":{"input_tokens":10,"output_tokens":2}}\n'
    ;
    const args = [_][]const u8{ "-c", mock_script, "--" };

    const projects = [_]types.ProjectConfig{
        .{
            .name = "mock",
            .agent = .{
                .kind = .codex,
                .cmd = "/bin/sh",
                .args = &args,
                .work_dir = abs_dir,
                .mode = "yolo",
            },
            .telegram = .{ .token = "" },
        },
    };

    const engine = try Engine.init(alloc, io, .{
        .data_dir = abs_dir,
        .max_live_sessions = 2,
        .projects = &projects,
    }, abs_dir);
    defer engine.deinit();

    const proj = engine.findProject("mock").?;
    try proj.handleIncomingMessage(.{
        .chat_id = 0, // suppressed by NO_REPLY & no network call
        .user_id = 42,
        .text = "ping",
    }, false);

    const rec = try proj.store.getOrCreateActive("telegram:0:42");
    try std.testing.expectEqualStrings("th_engine_1", rec.agent_session_id);
    try std.testing.expectEqual(@as(usize, 2), rec.history.len);
    try std.testing.expectEqualStrings("ping", rec.history[0].content);
    try std.testing.expectEqualStrings("NO_REPLY", rec.history[1].content);
}

test "keep_alive_sessions exempts pinned sessions from both LRU eviction and idle reaping" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const abs_dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(abs_dir);

    const keep_alive = [_][]const u8{"wife"};
    const projects = [_]types.ProjectConfig{
        .{
            .name = "home",
            .agent_session_idle_timeout_mins = 1,
            .keep_alive_sessions = &keep_alive,
            .agent = .{
                .kind = .codex,
                .work_dir = abs_dir,
            },
            .telegram = .{ .token = "" },
        },
    };

    const engine = try Engine.init(alloc, io, .{
        .data_dir = abs_dir,
        .max_live_sessions = 2,
        .projects = &projects,
    }, abs_dir);
    defer engine.deinit();

    const proj = engine.findProject("home").?;
    const st_wife = try proj.getOrCreateSessionState("wife");
    const st_guest = try proj.getOrCreateSessionState("telegram:100:200");

    // Start lightweight one-shot codex sessions (no subprocess spawned on start(), isAlive() == true)
    _ = try engine.acquireAgentSession(proj, st_wife);
    _ = try engine.acquireAgentSession(proj, st_guest);

    // Make `wife` strictly OLDER than `st_guest`, then trigger LRU eviction (cap=2, live=2 -> must evict 1)
    st_wife.last_used_ms = 1_000;
    st_guest.last_used_ms = 2_000;
    engine.evictLruIfNeeded();

    // `st_guest` must be evicted while older pinned `wife` stays alive
    try std.testing.expect(st_guest.agent_session == null);
    try std.testing.expect(st_wife.agent_session != null);
    try std.testing.expect(st_wife.agent_session.?.isAlive());

    // Re-acquire `st_guest`, age both past idle timeout (1 min), and run idle reaper
    _ = try engine.acquireAgentSession(proj, st_guest);
    st_wife.last_used_ms = 1_000;
    st_guest.last_used_ms = 1_000;
    engine.reapIdleSessionsOnce(1_000 + 5 * 60 * 1000);

    // `st_guest` must be reaped while pinned `wife` remains alive
    try std.testing.expect(st_guest.agent_session == null);
    try std.testing.expect(st_wife.agent_session != null);
    try std.testing.expect(st_wife.agent_session.?.isAlive());
}

test "runTurnLoop drains batched pending_queue without use-after-free or leaks" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const abs_dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(abs_dir);

    // Mock codex script printing one simple JSONL result line per turn
    try tmp.dir.writeFile(io, .{
        .sub_path = "mock-codex.sh",
        .data = "#!/bin/sh\necho '{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"NO_REPLY\"}}'\n",
    });
    const script_path = try std.fs.path.join(alloc, &.{ abs_dir, "mock-codex.sh" });
    defer alloc.free(script_path);
    const args = [_][]const u8{script_path};

    const projects = [_]types.ProjectConfig{
        .{
            .name = "batchtest",
            .batch_queued = true,
            .agent = .{
                .kind = .codex,
                .cmd = "/bin/sh",
                .args = &args,
                .work_dir = abs_dir,
            },
            .telegram = .{ .token = "" },
        },
    };

    const engine = try Engine.init(alloc, io, .{
        .data_dir = abs_dir,
        .projects = &projects,
    }, abs_dir);
    defer engine.deinit();

    const proj = engine.findProject("batchtest").?;
    const st = try proj.getOrCreateSessionState("telegram:1:1");

    // Pre-populate pending_queue to simulate a 2nd message arriving mid-turn
    const first = try makeQueuedItem(alloc, "turn one", "turn one", &.{}, 0, null, true);
    const queued = try makeQueuedItem(alloc, "turn two", "turn two", &.{}, 0, null, true);
    try st.pending_queue.append(st.allocator, queued);
    st.busy = true;

    proj.runTurnLoop(st, first);
    try std.testing.expect(!st.busy);
    try std.testing.expectEqual(@as(usize, 0), st.pending_queue.items.len);
}

test "assemblePrompt forwards reply image documents, reply files, reply text, and download failures" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const cfg: types.ProjectConfig = .{
        .name = "grp",
        .inject_sender = false,
    };

    const atts = [_]types.Attachment{
        .{
            .kind = .image,
            .path = "/tmp/attachments/grp/-100_397390_stats.png",
            .file_name = "stats.png",
            .from_reply = true,
            .source_message_id = 397390,
        },
        .{
            .kind = .document,
            .path = "/tmp/attachments/grp/-100_397391_report.pdf",
            .file_name = "report.pdf",
            .from_reply = true,
            .source_message_id = 397391,
        },
        .{
            .kind = .document,
            .path = "",
            .file_name = "huge.zip",
            .from_reply = true,
            .source_message_id = 397392,
            .download_failed = true,
        },
    };

    var assembled = try assemblePrompt(alloc, io, cfg, .{}, .{
        .chat_id = -100,
        .reply_to_message_id = 397390,
        .reply_to_sender = "Alice",
        .reply_to_text = "Q4 numbers",
        .chat_type = "supergroup",
        .text = "Analyze these figures",
        .attachments = &atts,
    });
    defer assembled.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), assembled.images.len);
    try std.testing.expectEqualStrings("/tmp/attachments/grp/-100_397390_stats.png", assembled.images[0]);
    try std.testing.expect(std.mem.indexOf(u8, assembled.prompt, "[Ответ на сообщение #397390 (Alice)]: Q4 numbers") != null);
    try std.testing.expect(std.mem.indexOf(u8, assembled.prompt, "[Изображение из ответа #397390 (stats.png): /tmp/attachments/grp/-100_397390_stats.png]") != null);
    try std.testing.expect(std.mem.indexOf(u8, assembled.prompt, "[Прикреплённый файл из ответа #397391 (report.pdf): /tmp/attachments/grp/-100_397391_report.pdf]") != null);
    try std.testing.expect(std.mem.indexOf(u8, assembled.prompt, "[Не удалось скачать файл из ответа #397392 (huge.zip)") != null);
    try std.testing.expect(std.mem.endsWith(u8, assembled.prompt, "Analyze these figures"));
}
