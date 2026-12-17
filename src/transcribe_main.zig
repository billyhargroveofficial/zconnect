const std = @import("std");

const max_tg_file_bytes: usize = 20 * 1024 * 1024;
const max_chunk_chars: usize = 4000;
const min_backoff_sec: u32 = 2;
const max_backoff_sec: u32 = 30;
const poll_timeout_sec: u32 = 50;
const default_asr_url = "http://127.0.0.1:17432/v1/audio/transcriptions";
const default_tg_api_base = "https://api.telegram.org";
const default_asr_model = "gemini-3.5-transcribe";

pub const Config = struct {
    token: []const u8 = "",
    allowed_chat_ids: []i64 = &.{},
    asr_url: []const u8 = default_asr_url,
    asr_model: []const u8 = default_asr_model,
    tg_api_base: []const u8 = default_tg_api_base,
    chat_log_dir: []const u8 = "",
    owned_strings: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        if (self.allowed_chat_ids.len > 0) allocator.free(self.allowed_chat_ids);
        for (self.owned_strings.items) |s| allocator.free(s);
        self.owned_strings.deinit(allocator);
        self.* = undefined;
    }

    fn dupeOwned(self: *Config, allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
        const duped = try allocator.dupe(u8, s);
        errdefer allocator.free(duped);
        try self.owned_strings.append(allocator, duped);
        return duped;
    }

    fn expandHome(self: *Config, allocator: std.mem.Allocator, home: []const u8, path: []const u8) ![]const u8 {
        if (std.mem.startsWith(u8, path, "~/") and home.len > 0) {
            const joined = try std.fmt.allocPrint(allocator, "{s}/{s}", .{
                std.mem.trimEnd(u8, home, "/"),
                path[2..],
            });
            errdefer allocator.free(joined);
            try self.owned_strings.append(allocator, joined);
            return joined;
        }
        return self.dupeOwned(allocator, path);
    }

    pub fn loadFromEnv(allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !Config {
        var cfg: Config = .{};
        errdefer cfg.deinit(allocator);

        const home = env.get("HOME") orelse "";

        if (env.get("TRANSCRIBE_TOKEN")) |v| {
            const trimmed = std.mem.trim(u8, v, " \t\r\n");
            if (trimmed.len > 0) cfg.token = try cfg.dupeOwned(allocator, trimmed);
        }
        if (cfg.token.len == 0) {
            if (env.get("TRANSCRIBE_TOKEN_FILE")) |tf| {
                const path = try cfg.expandHome(allocator, home, std.mem.trim(u8, tf, " \t\r\n"));
                if (std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(4096))) |bytes| {
                    defer allocator.free(bytes);
                    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
                    if (trimmed.len > 0) cfg.token = try cfg.dupeOwned(allocator, trimmed);
                } else |_| {}
            }
        }

        if (env.get("TRANSCRIBE_CHAT_IDS")) |v| {
            cfg.allowed_chat_ids = try parseChatIds(allocator, v);
        }
        if (env.get("TRANSCRIBE_ASR_URL")) |v| {
            const trimmed = std.mem.trim(u8, v, " \t\r\n");
            if (trimmed.len > 0) cfg.asr_url = try cfg.dupeOwned(allocator, trimmed);
        }
        if (env.get("TRANSCRIBE_ASR_MODEL")) |v| {
            const trimmed = std.mem.trim(u8, v, " \t\r\n");
            if (trimmed.len > 0) cfg.asr_model = try cfg.dupeOwned(allocator, trimmed);
        }
        if (env.get("TRANSCRIBE_TG_API_BASE")) |v| {
            const trimmed = std.mem.trimEnd(u8, std.mem.trim(u8, v, " \t\r\n"), "/");
            if (trimmed.len > 0) cfg.tg_api_base = try cfg.dupeOwned(allocator, trimmed);
        }
        if (env.get("TRANSCRIBE_CHAT_LOG_DIR")) |v| {
            const trimmed = std.mem.trim(u8, v, " \t\r\n");
            if (trimmed.len > 0) cfg.chat_log_dir = try cfg.expandHome(allocator, home, trimmed);
        }

        return cfg;
    }
};

/// Parses a comma-separated list of Telegram chat IDs (ignoring empty/invalid items).
pub fn parseChatIds(allocator: std.mem.Allocator, raw: []const u8) ![]i64 {
    var list: std.ArrayList(i64) = .empty;
    errdefer list.deinit(allocator);

    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |seg| {
        const trimmed = std.mem.trim(u8, seg, " \t\r\n");
        if (trimmed.len == 0) continue;
        const id = std.fmt.parseInt(i64, trimmed, 10) catch continue;
        try list.append(allocator, id);
    }
    return list.toOwnedSlice(allocator);
}

/// Returns true if `chat_id` is permitted. Empty allowlist permits all chats.
pub fn isChatAllowed(allowed_chat_ids: []const i64, chat_id: i64) bool {
    if (allowed_chat_ids.len == 0) return true;
    for (allowed_chat_ids) |id| {
        if (id == chat_id) return true;
    }
    return false;
}

pub const MediaKind = enum {
    voice,
    video_note,

    pub fn asString(self: MediaKind) []const u8 {
        return switch (self) {
            .voice => "voice",
            .video_note => "video_note",
        };
    }

    pub fn defaultFilename(self: MediaKind) []const u8 {
        return switch (self) {
            .voice => "voice.ogg",
            .video_note => "video_note.mp4",
        };
    }
};

pub const MediaTask = struct {
    update_id: i64,
    chat_id: i64,
    message_id: i64,
    thread_id: i64 = 0,
    date: i64 = 0,
    user_id: i64 = 0,
    username: []const u8 = "",
    sender: []const u8 = "",
    kind: MediaKind,
    file_id: []const u8,
    file_size: u64 = 0,
    duration: u32 = 0,
};

pub const UpdatesBatch = struct {
    next_offset: ?i64 = null,
    retry_after: ?u32 = null,
    tasks: []MediaTask = &.{},
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *UpdatesBatch) void {
        self.arena.deinit();
    }
};

fn jsonIntField(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .integer => |n| n,
        else => null,
    };
}

fn jsonStringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .string => |s| s,
        else => null,
    };
}

/// Parses Telegram `getUpdates` JSON response into a batch of voice/video_note tasks.
pub fn parseGetUpdatesResponse(backing_allocator: std.mem.Allocator, json_bytes: []const u8) !UpdatesBatch {
    var arena = std.heap.ArenaAllocator.init(backing_allocator);
    errdefer arena.deinit();
    const alloc = arena.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, json_bytes, .{}) catch {
        return error.InvalidTelegramJson;
    };
    if (parsed.value != .object) return error.InvalidTelegramJson;
    const root = parsed.value.object;

    if (root.get("ok")) |ok_val| {
        if (ok_val == .bool and !ok_val.bool) {
            var retry_after: ?u32 = null;
            if (root.get("parameters")) |params| {
                if (params == .object) {
                    if (jsonIntField(params.object, "retry_after")) |ra| {
                        if (ra > 0) retry_after = @intCast(@min(ra, std.math.maxInt(u32)));
                    }
                }
            }
            return .{
                .retry_after = retry_after,
                .arena = arena,
            };
        }
    }

    const result_val = root.get("result") orelse return .{ .arena = arena };
    if (result_val != .array) return error.InvalidTelegramJson;

    var tasks: std.ArrayList(MediaTask) = .empty;
    var max_update_id: ?i64 = null;

    for (result_val.array.items) |upd| {
        if (upd != .object) continue;
        const upd_id = jsonIntField(upd.object, "update_id") orelse continue;
        if (max_update_id == null or upd_id > max_update_id.?) {
            max_update_id = upd_id;
        }

        const msg_val = upd.object.get("message") orelse continue;
        if (msg_val != .object) continue;
        const msg = msg_val.object;

        const message_id = jsonIntField(msg, "message_id") orelse continue;
        const chat_val = msg.get("chat") orelse continue;
        if (chat_val != .object) continue;
        const chat_id = jsonIntField(chat_val.object, "id") orelse continue;

        const media_kind: MediaKind, const media_obj: std.json.ObjectMap = blk: {
            if (msg.get("voice")) |v| {
                if (v == .object) break :blk .{ .voice, v.object };
            }
            if (msg.get("video_note")) |vn| {
                if (vn == .object) break :blk .{ .video_note, vn.object };
            }
            continue;
        };

        const file_id = jsonStringField(media_obj, "file_id") orelse continue;
        if (file_id.len == 0) continue;

        const file_size_raw = jsonIntField(media_obj, "file_size") orelse 0;
        const file_size: u64 = if (file_size_raw > 0) @intCast(file_size_raw) else 0;
        if (file_size > max_tg_file_bytes) continue;

        const duration_raw = jsonIntField(media_obj, "duration") orelse 0;
        const duration: u32 = if (duration_raw > 0) @intCast(@min(duration_raw, std.math.maxInt(u32))) else 0;

        var user_id: i64 = 0;
        var username: []const u8 = "";
        var sender_name: []const u8 = "";
        if (msg.get("from")) |from_val| {
            if (from_val == .object) {
                user_id = jsonIntField(from_val.object, "id") orelse 0;
                username = try alloc.dupe(u8, jsonStringField(from_val.object, "username") orelse "");
                const first = jsonStringField(from_val.object, "first_name") orelse "";
                const last = jsonStringField(from_val.object, "last_name") orelse "";
                if (first.len > 0 and last.len > 0) {
                    sender_name = try std.fmt.allocPrint(alloc, "{s} {s}", .{ first, last });
                } else if (first.len > 0) {
                    sender_name = try alloc.dupe(u8, first);
                } else if (username.len > 0) {
                    sender_name = try alloc.dupe(u8, username);
                }
            }
        }

        try tasks.append(alloc, .{
            .update_id = upd_id,
            .chat_id = chat_id,
            .message_id = message_id,
            .thread_id = jsonIntField(msg, "message_thread_id") orelse 0,
            .date = jsonIntField(msg, "date") orelse 0,
            .user_id = user_id,
            .username = username,
            .sender = sender_name,
            .kind = media_kind,
            .file_id = try alloc.dupe(u8, file_id),
            .file_size = file_size,
            .duration = duration,
        });
    }

    return .{
        .next_offset = if (max_update_id) |m| m + 1 else null,
        .tasks = try tasks.toOwnedSlice(alloc),
        .arena = arena,
    };
}

/// Splits UTF-8 text into slices of at most `max_chars` Unicode codepoints without splitting multi-byte sequences.
/// Prefers breaking at a newline or space when possible. Caller owns the returned slice (slices borrow `text`).
pub fn chunkUtf8Text(allocator: std.mem.Allocator, text: []const u8, max_chars: usize) ![][]const u8 {
    var chunks: std.ArrayList([]const u8) = .empty;
    errdefer chunks.deinit(allocator);

    if (text.len == 0 or max_chars == 0) {
        return chunks.toOwnedSlice(allocator);
    }

    var start: usize = 0;
    while (start < text.len) {
        var idx: usize = start;
        var chars: usize = 0;
        var last_newline: ?usize = null;
        var last_space: ?usize = null;

        while (idx < text.len and chars < max_chars) {
            const seq_len = std.unicode.utf8ByteSequenceLength(text[idx]) catch 1;
            const next_idx = @min(idx + seq_len, text.len);
            if (next_idx == idx + 1) {
                if (text[idx] == '\n') last_newline = next_idx;
                if (text[idx] == ' ') last_space = next_idx;
            }
            idx = next_idx;
            chars += 1;
        }

        if (idx < text.len) {
            // Break cleanly at whitespace if it preserves at least half the chunk.
            const min_split = start + (idx - start) / 2;
            if (last_newline) |nl| {
                if (nl > min_split) idx = nl;
            } else if (last_space) |sp| {
                if (sp > min_split) idx = sp;
            }
        }

        const chunk = std.mem.trimEnd(u8, text[start..idx], " \t\r\n");
        if (chunk.len > 0) {
            try chunks.append(allocator, chunk);
        } else if (idx > start) {
            try chunks.append(allocator, text[start..idx]);
        }

        start = idx;
        while (start < text.len and (text[start] == ' ' or text[start] == '\n' or text[start] == '\r')) {
            start += 1;
        }
    }

    return chunks.toOwnedSlice(allocator);
}

/// Formats a single JSONL transcript log entry matching `parilka-transcribe.py` format.
pub fn formatTranscriptJsonlEntry(
    allocator: std.mem.Allocator,
    ts_unix: i64,
    task: MediaTask,
    text: []const u8,
) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, .{
        .ts = ts_unix,
        .date = task.date,
        .chat_id = task.chat_id,
        .msg_id = task.message_id,
        .user_id = task.user_id,
        .username = task.username,
        .sender = task.sender,
        .kind = task.kind.asString(),
        .duration = task.duration,
        .text = text,
    }, .{});
}

fn writeTranscriptLog(
    allocator: std.mem.Allocator,
    io: std.Io,
    log_dir: []const u8,
    task: MediaTask,
    text: []const u8,
) !void {
    if (log_dir.len == 0) return;

    const clean_dir = std.mem.trimEnd(u8, log_dir, "/");
    const transcript_dir = try std.fmt.allocPrint(allocator, "{s}/transcripts/{d}", .{ clean_dir, task.chat_id });
    defer allocator.free(transcript_dir);

    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, transcript_dir);

    // 1. Atomically write <dir>/transcripts/<chat>/<msg_id>.txt
    const txt_path = try std.fmt.allocPrint(allocator, "{s}/{d}.txt", .{ transcript_dir, task.message_id });
    defer allocator.free(txt_path);

    var atomic = try cwd.createFileAtomic(io, txt_path, .{ .make_path = true, .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, text);
    try atomic.replace(io);

    // 2. Append JSONL entry to <dir>/<chat>.jsonl
    const jsonl_path = try std.fmt.allocPrint(allocator, "{s}/{d}.jsonl", .{ clean_dir, task.chat_id });
    defer allocator.free(jsonl_path);

    const now_sec = std.Io.Clock.real.now(io).toSeconds();
    const jsonl_entry = try formatTranscriptJsonlEntry(allocator, now_sec, task, text);
    defer allocator.free(jsonl_entry);

    const line = try std.fmt.allocPrint(allocator, "{s}\n", .{jsonl_entry});
    defer allocator.free(line);

    var file = try cwd.createFile(io, jsonl_path, .{ .read = true, .truncate = false });
    defer file.close(io);
    const end_pos = try file.length(io);
    try file.writePositionalAll(io, line, end_pos);
}

fn tgPostJson(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    cfg: Config,
    method_name: []const u8,
    payload: []const u8,
) !struct { status: std.http.Status, body: []u8 } {
    const url = try std.fmt.allocPrint(allocator, "{s}/bot{s}/{s}", .{
        cfg.tg_api_base,
        cfg.token,
        method_name,
    });
    defer allocator.free(url);

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    const res = try client.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = payload,
        .response_writer = &out.writer,
        .keep_alive = true,
        .headers = .{
            .content_type = .{ .override = "application/json" },
        },
    });

    return .{
        .status = res.status,
        .body = try out.toOwnedSlice(),
    };
}

fn getTelegramFilePath(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    cfg: Config,
    file_id: []const u8,
) ![]u8 {
    const req_body = try std.json.Stringify.valueAlloc(allocator, .{ .file_id = file_id }, .{});
    defer allocator.free(req_body);

    const resp = try tgPostJson(allocator, client, cfg, "getFile", req_body);
    defer allocator.free(resp.body);
    if (resp.status.class() != .success) return error.TelegramGetFileFailed;

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, resp.body, .{}) catch {
        return error.TelegramGetFileFailed;
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.TelegramGetFileFailed;

    const result = parsed.value.object.get("result") orelse return error.TelegramGetFileFailed;
    if (result != .object) return error.TelegramGetFileFailed;

    if (jsonIntField(result.object, "file_size")) |sz| {
        if (sz > @as(i64, @intCast(max_tg_file_bytes))) return error.FileTooLarge;
    }
    const file_path = jsonStringField(result.object, "file_path") orelse return error.TelegramGetFileFailed;
    return allocator.dupe(u8, file_path);
}

fn downloadTelegramFile(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    cfg: Config,
    file_path: []const u8,
) ![]u8 {
    const clean_rel = std.mem.trimStart(u8, file_path, "/");
    const url = try std.fmt.allocPrint(allocator, "{s}/file/bot{s}/{s}", .{
        cfg.tg_api_base,
        cfg.token,
        clean_rel,
    });
    defer allocator.free(url);

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    const res = try client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .response_writer = &out.writer,
        .keep_alive = true,
    });
    if (res.status.class() != .success) return error.TelegramDownloadFailed;

    const bytes = try out.toOwnedSlice();
    if (bytes.len > max_tg_file_bytes) {
        allocator.free(bytes);
        return error.FileTooLarge;
    }
    return bytes;
}

fn postToAsrServer(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    cfg: Config,
    audio_bytes: []const u8,
    filename: []const u8,
) ![]u8 {
    const boundary = "----ztranscribeAsrBoundary91a2b3c4";
    var body_out: std.Io.Writer.Allocating = .init(allocator);
    defer body_out.deinit();
    const w = &body_out.writer;

    try w.print("--{s}\r\n", .{boundary});
    try w.print("Content-Disposition: form-data; name=\"file\"; filename=\"{s}\"\r\n", .{filename});
    try w.writeAll("Content-Type: application/octet-stream\r\n\r\n");
    try w.writeAll(audio_bytes);
    try w.writeAll("\r\n");

    try w.print("--{s}\r\n", .{boundary});
    try w.writeAll("Content-Disposition: form-data; name=\"model\"\r\n\r\n");
    try w.writeAll(cfg.asr_model);
    try w.writeAll("\r\n");

    try w.print("--{s}--\r\n", .{boundary});

    const ct = try std.fmt.allocPrint(allocator, "multipart/form-data; boundary={s}", .{boundary});
    defer allocator.free(ct);

    var resp_out: std.Io.Writer.Allocating = .init(allocator);
    defer resp_out.deinit();

    const res = try client.fetch(.{
        .location = .{ .url = cfg.asr_url },
        .method = .POST,
        .payload = body_out.written(),
        .response_writer = &resp_out.writer,
        .keep_alive = true,
        .headers = .{
            .content_type = .{ .override = ct },
        },
    });
    if (res.status.class() != .success) return error.AsrHttpError;

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, resp_out.written(), .{}) catch {
        return error.InvalidAsrResponse;
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidAsrResponse;
    const text_val = parsed.value.object.get("text") orelse return error.InvalidAsrResponse;
    if (text_val != .string) return error.InvalidAsrResponse;
    return allocator.dupe(u8, std.mem.trim(u8, text_val.string, " \t\r\n"));
}

fn sendTelegramReply(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    cfg: Config,
    task: MediaTask,
    full_text: []const u8,
) !void {
    const prefixed = try std.fmt.allocPrint(allocator, "🎙️ {s}", .{full_text});
    defer allocator.free(prefixed);

    const chunks = try chunkUtf8Text(allocator, prefixed, max_chunk_chars);
    defer allocator.free(chunks);

    for (chunks) |chunk| {
        var json_out: std.Io.Writer.Allocating = .init(allocator);
        defer json_out.deinit();

        var jw: std.json.Stringify = .{ .writer = &json_out.writer };
        try jw.beginObject();
        try jw.objectField("chat_id");
        try jw.write(task.chat_id);
        try jw.objectField("text");
        try jw.write(chunk);
        try jw.objectField("disable_notification");
        try jw.write(true);
        if (task.thread_id != 0) {
            try jw.objectField("message_thread_id");
            try jw.write(task.thread_id);
        }
        try jw.objectField("reply_parameters");
        try jw.beginObject();
        try jw.objectField("message_id");
        try jw.write(task.message_id);
        try jw.objectField("allow_sending_without_reply");
        try jw.write(true);
        try jw.endObject();
        try jw.endObject();

        const resp = try tgPostJson(allocator, client, cfg, "sendMessage", json_out.written());
        allocator.free(resp.body);
        if (resp.status.class() != .success) return error.TelegramSendFailed;
    }
}

fn processTask(
    allocator: std.mem.Allocator,
    io: std.Io,
    client: *std.http.Client,
    cfg: Config,
    task: MediaTask,
) !void {
    if (!isChatAllowed(cfg.allowed_chat_ids, task.chat_id)) return;

    const file_path = try getTelegramFilePath(allocator, client, cfg, task.file_id);
    defer allocator.free(file_path);

    const audio_bytes = try downloadTelegramFile(allocator, client, cfg, file_path);
    defer allocator.free(audio_bytes);

    const base_name = std.fs.path.basename(file_path);
    const filename = if (base_name.len > 0) base_name else task.kind.defaultFilename();

    const text = try postToAsrServer(allocator, client, cfg, audio_bytes, filename);
    defer allocator.free(text);
    if (text.len == 0) return;

    if (cfg.chat_log_dir.len > 0) {
        writeTranscriptLog(allocator, io, cfg.chat_log_dir, task, text) catch |err| {
            std.debug.print("ztranscribe chatlog error: {s}\n", .{@errorName(err)});
        };
    }

    try sendTelegramReply(allocator, client, cfg, task, text);
}

pub fn nextBackoffSeconds(current_sec: u32) u32 {
    return @min(current_sec *| 2, max_backoff_sec);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var cfg = try Config.loadFromEnv(allocator, io, init.environ_map);
    defer cfg.deinit(allocator);

    if (cfg.token.len == 0) {
        std.debug.print("ztranscribe: TRANSCRIBE_TOKEN or TRANSCRIBE_TOKEN_FILE is required\n", .{});
        return error.MissingToken;
    }

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    var offset: i64 = 0;
    var backoff_sec: u32 = min_backoff_sec;

    std.debug.print("ztranscribe started (asr={s}, chats={d})\n", .{
        cfg.asr_url,
        cfg.allowed_chat_ids.len,
    });

    while (true) {
        const poll_payload = try std.json.Stringify.valueAlloc(allocator, .{
            .offset = offset,
            .timeout = poll_timeout_sec,
            .allowed_updates = [_][]const u8{"message"},
        }, .{});
        defer allocator.free(poll_payload);

        const resp = tgPostJson(allocator, &client, cfg, "getUpdates", poll_payload) catch |err| {
            std.debug.print("ztranscribe poll error: {s}, retrying in {d}s\n", .{
                @errorName(err),
                backoff_sec,
            });
            io.sleep(.fromSeconds(@intCast(backoff_sec)), .awake) catch return;
            backoff_sec = nextBackoffSeconds(backoff_sec);
            continue;
        };
        defer allocator.free(resp.body);

        const status_code = @intFromEnum(resp.status);
        var batch = parseGetUpdatesResponse(allocator, resp.body) catch |err| {
            std.debug.print("ztranscribe parse error ({d}): {s}, retrying in {d}s\n", .{
                status_code,
                @errorName(err),
                backoff_sec,
            });
            io.sleep(.fromSeconds(@intCast(backoff_sec)), .awake) catch return;
            backoff_sec = nextBackoffSeconds(backoff_sec);
            continue;
        };
        defer batch.deinit();

        if (status_code == 429 or batch.retry_after != null) {
            const wait_sec = batch.retry_after orelse backoff_sec;
            std.debug.print("ztranscribe rate-limited (429), sleeping {d}s\n", .{wait_sec});
            io.sleep(.fromSeconds(@intCast(wait_sec)), .awake) catch return;
            backoff_sec = nextBackoffSeconds(backoff_sec);
            continue;
        }

        if (resp.status.class() != .success) {
            std.debug.print("ztranscribe http {d}, retrying in {d}s\n", .{ status_code, backoff_sec });
            io.sleep(.fromSeconds(@intCast(backoff_sec)), .awake) catch return;
            backoff_sec = nextBackoffSeconds(backoff_sec);
            continue;
        }

        backoff_sec = min_backoff_sec;

        if (batch.next_offset) |next_off| {
            offset = next_off;
        }

        for (batch.tasks) |task| {
            processTask(allocator, io, &client, cfg, task) catch |err| {
                std.debug.print("ztranscribe task failed (chat={d} msg={d}): {s}\n", .{
                    task.chat_id,
                    task.message_id,
                    @errorName(err),
                });
            };
        }
    }
}

test "parseChatIds and isChatAllowed filter chat IDs properly" {
    const alloc = std.testing.allocator;
    const ids = try parseChatIds(alloc, " -1001234567890, , 42 , bad_id, -99 ");
    defer alloc.free(ids);

    try std.testing.expectEqual(@as(usize, 3), ids.len);
    try std.testing.expectEqual(@as(i64, -1001234567890), ids[0]);
    try std.testing.expectEqual(@as(i64, 42), ids[1]);
    try std.testing.expectEqual(@as(i64, -99), ids[2]);

    try std.testing.expect(isChatAllowed(ids, -1001234567890));
    try std.testing.expect(isChatAllowed(ids, 42));
    try std.testing.expect(!isChatAllowed(ids, 999));

    const empty_ids = try parseChatIds(alloc, "");
    defer alloc.free(empty_ids);
    try std.testing.expect(isChatAllowed(empty_ids, 12345));
}

test "parseGetUpdatesResponse extracts voice, video_note, skips >20MB, and handles 429 retry_after" {
    const alloc = std.testing.allocator;
    const payload =
        \\{
        \\  "ok": true,
        \\  "result": [
        \\    {
        \\      "update_id": 100,
        \\      "message": {
        \\        "message_id": 501,
        \\        "date": 1700000000,
        \\        "chat": {"id": -100555},
        \\        "from": {"id": 77, "username": "alice", "first_name": "Alice", "last_name": "Smith"},
        \\        "voice": {"file_id": "voice-id-1", "file_size": 12345, "duration": 7}
        \\      }
        \\    },
        \\    {
        \\      "update_id": 101,
        \\      "message": {
        \\        "message_id": 502,
        \\        "message_thread_id": 9,
        \\        "date": 1700000010,
        \\        "chat": {"id": -100555},
        \\        "from": {"id": 88, "first_name": "Bob"},
        \\        "video_note": {"file_id": "vnote-id-2", "file_size": 500000, "duration": 15}
        \\      }
        \\    },
        \\    {
        \\      "update_id": 102,
        \\      "message": {
        \\        "message_id": 503,
        \\        "chat": {"id": -100555},
        \\        "voice": {"file_id": "too-big", "file_size": 25000000, "duration": 900}
        \\      }
        \\    }
        \\  ]
        \\}
    ;

    var batch = try parseGetUpdatesResponse(alloc, payload);
    defer batch.deinit();

    try std.testing.expectEqual(@as(?i64, 103), batch.next_offset);
    try std.testing.expectEqual(@as(?u32, null), batch.retry_after);
    try std.testing.expectEqual(@as(usize, 2), batch.tasks.len);

    try std.testing.expectEqual(MediaKind.voice, batch.tasks[0].kind);
    try std.testing.expectEqualStrings("voice-id-1", batch.tasks[0].file_id);
    try std.testing.expectEqualStrings("Alice Smith", batch.tasks[0].sender);
    try std.testing.expectEqualStrings("alice", batch.tasks[0].username);
    try std.testing.expectEqual(@as(u32, 7), batch.tasks[0].duration);

    try std.testing.expectEqual(MediaKind.video_note, batch.tasks[1].kind);
    try std.testing.expectEqualStrings("vnote-id-2", batch.tasks[1].file_id);
    try std.testing.expectEqual(@as(i64, 9), batch.tasks[1].thread_id);
    try std.testing.expectEqualStrings("Bob", batch.tasks[1].sender);

    const rate_limit_json =
        \\{"ok":false,"error_code":429,"description":"Too Many Requests","parameters":{"retry_after":17}}
    ;
    var rl = try parseGetUpdatesResponse(alloc, rate_limit_json);
    defer rl.deinit();
    try std.testing.expectEqual(@as(?u32, 17), rl.retry_after);
    try std.testing.expectEqual(@as(usize, 0), rl.tasks.len);
}

test "formatTranscriptJsonlEntry produces valid JSONL record" {
    const alloc = std.testing.allocator;
    const task: MediaTask = .{
        .update_id = 1,
        .chat_id = -10012345,
        .message_id = 99,
        .date = 1700000123,
        .user_id = 42,
        .username = "tester",
        .sender = "Test User",
        .kind = .voice,
        .file_id = "f1",
        .duration = 12,
    };

    const line = try formatTranscriptJsonlEntry(alloc, 1700000200, task, "Привет \"мир\"\nстрока 2");
    defer alloc.free(line);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, line, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expectEqual(@as(i64, 1700000200), obj.get("ts").?.integer);
    try std.testing.expectEqual(@as(i64, -10012345), obj.get("chat_id").?.integer);
    try std.testing.expectEqual(@as(i64, 99), obj.get("msg_id").?.integer);
    try std.testing.expectEqualStrings("voice", obj.get("kind").?.string);
    try std.testing.expectEqualStrings("Привет \"мир\"\nстрока 2", obj.get("text").?.string);
}

test "chunkUtf8Text splits cleanly at 4000-char boundary without breaking UTF-8" {
    const alloc = std.testing.allocator;

    // 4500 Cyrillic 'а' (2 bytes each in UTF-8 = 9000 bytes)
    var buf: [4500 * 2]u8 = undefined;
    var i: usize = 0;
    while (i < buf.len) : (i += 2) {
        buf[i] = 0xD0;
        buf[i + 1] = 0xB0;
    }

    const chunks = try chunkUtf8Text(alloc, &buf, max_chunk_chars);
    defer alloc.free(chunks);

    try std.testing.expectEqual(@as(usize, 2), chunks.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(chunks[0]));
    try std.testing.expect(std.unicode.utf8ValidateSlice(chunks[1]));
    try std.testing.expectEqual(@as(usize, 4000 * 2), chunks[0].len);
    try std.testing.expectEqual(@as(usize, 500 * 2), chunks[1].len);
}
