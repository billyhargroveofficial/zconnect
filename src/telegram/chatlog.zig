const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const chat_log_max_text_len: usize = 4000;
pub const context_line_max_text_len: usize = 1500;

pub const ChatLogEntry = struct {
    id: i64,
    date: []const u8,
    from_id: i64,
    from: []const u8,
    username: []const u8 = "",
    kind: []const u8 = "text",
    text: []const u8 = "",
    reply_to: i64 = 0,
    to_bot: bool = false,
};

pub const ParsedCommand = struct {
    cmd: []const u8,
    args: []const u8,
};

/// Truncate a UTF-8 string to at most `max_codepoints` codepoints, appending "…" if truncated.
pub fn truncateUtf8(allocator: Allocator, s: []const u8, max_codepoints: usize) Allocator.Error![]u8 {
    if (max_codepoints == 0) return allocator.dupe(u8, "");
    var count: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (count == max_codepoints) {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            try out.appendSlice(allocator, s[0..i]);
            try out.appendSlice(allocator, "…");
            return out.toOwnedSlice(allocator);
        }
        const cp_len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        i = @min(i + cp_len, s.len);
        count += 1;
    }
    return allocator.dupe(u8, s);
}

/// Format a Unix epoch timestamp (UTC seconds) as RFC3339 (`YYYY-MM-DDTHH:MM:SSZ`).
pub fn formatUnixRfc3339(buf: *[24]u8, unix_sec: i64) []const u8 {
    const secs_per_day: i64 = 86400;
    const days = @divFloor(unix_sec, secs_per_day);
    const sod: u32 = @intCast(@mod(unix_sec, secs_per_day));

    // Howard Hinnant's civil_from_days algorithm (days since 1970-01-01)
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe: u64 = @intCast(z - era * 146097);
    const yoe: u64 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    var y: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u64 = (5 * doy + 2) / 153;
    const d: u32 = @intCast(doy - (153 * mp + 2) / 5 + 1);
    const m: u32 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    if (m <= 2) y += 1;

    const hour: u32 = sod / 3600;
    const min: u32 = (sod % 3600) / 60;
    const sec: u32 = sod % 60;
    const year_u: u32 = if (y < 0) 0 else @intCast(y);

    return std.fmt.bufPrint(
        buf,
        "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z",
        .{ year_u, m, d, hour, min, sec },
    ) catch "1970-01-01T00:00:00Z";
}

/// Convert civil UTC date (year, month 1..12, day 1..31) to days since 1970-01-01.
fn daysFromCivil(year_in: i64, month: u32, day: u32) i64 {
    const y = if (month <= 2) year_in - 1 else year_in;
    const era = @divFloor(y, 400);
    const yoe: i64 = y - era * 400;
    const m: i64 = month;
    const d: i64 = day;
    const mp: i64 = if (m > 2) m - 3 else m + 9;
    const doy: i64 = @divTrunc(153 * mp + 2, 5) + d - 1;
    const doe: i64 = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// Parse RFC3339 / ISO8601 timestamps into Unix epoch seconds.
/// Accepts:
///   - `2026-12-17T18:30:00Z`
///   - `2026-12-17T18:30:00.123456Z`
///   - `2026-12-17T21:30:00+03:00`
///   - `2026-12-17T21:30:00+0300`
///   - `2026-12-17 21:30:00+0300`
pub fn parseRfc3339ToUnix(raw_input: []const u8) ?i64 {
    const s = std.mem.trim(u8, raw_input, " \t\r\n");
    if (s.len < 19) return null;
    if (s[4] != '-' or s[7] != '-' or (s[10] != 'T' and s[10] != 't' and s[10] != ' ') or s[13] != ':' or s[16] != ':') {
        return null;
    }

    const year = std.fmt.parseInt(i64, s[0..4], 10) catch return null;
    const month = std.fmt.parseInt(u32, s[5..7], 10) catch return null;
    const day = std.fmt.parseInt(u32, s[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(u32, s[11..13], 10) catch return null;
    const minute = std.fmt.parseInt(u32, s[14..16], 10) catch return null;
    const second = std.fmt.parseInt(u32, s[17..19], 10) catch return null;

    if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 60) {
        return null;
    }

    var idx: usize = 19;
    // Skip optional fractional seconds `.123456`
    if (idx < s.len and s[idx] == '.') {
        idx += 1;
        while (idx < s.len and std.ascii.isDigit(s[idx])) : (idx += 1) {}
    }

    var tz_offset_sec: i64 = 0;
    if (idx < s.len) {
        const tz_char = s[idx];
        if (tz_char == 'Z' or tz_char == 'z') {
            if (idx + 1 != s.len) return null;
            tz_offset_sec = 0;
        } else if (tz_char == '+' or tz_char == '-') {
            const sign: i64 = if (tz_char == '+') 1 else -1;
            const tz_part = s[idx + 1 ..];
            var tz_h: u32 = 0;
            var tz_m: u32 = 0;
            if (tz_part.len == 5 and tz_part[2] == ':') {
                tz_h = std.fmt.parseInt(u32, tz_part[0..2], 10) catch return null;
                tz_m = std.fmt.parseInt(u32, tz_part[3..5], 10) catch return null;
            } else if (tz_part.len == 4) {
                tz_h = std.fmt.parseInt(u32, tz_part[0..2], 10) catch return null;
                tz_m = std.fmt.parseInt(u32, tz_part[2..4], 10) catch return null;
            } else {
                return null;
            }
            if (tz_h > 23 or tz_m > 59) return null;
            tz_offset_sec = sign * (@as(i64, tz_h) * 3600 + @as(i64, tz_m) * 60);
        } else {
            return null;
        }
    }

    const days = daysFromCivil(year, month, day);
    const local_sec = days * 86400 + @as(i64, hour) * 3600 + @as(i64, minute) * 60 + @as(i64, second);
    return local_sec - tz_offset_sec;
}

/// Extract `HH:MM` from an RFC3339 date string if valid, otherwise return input as-is.
fn extractHHMM(date_str: []const u8) []const u8 {
    if (date_str.len >= 16 and (date_str[10] == 'T' or date_str[10] == ' ') and date_str[13] == ':') {
        return date_str[11..16];
    }
    return date_str;
}

/// Append a ChatLogEntry as a single JSONL line to `<chat_log_dir>/<chat_id>.jsonl`.
pub fn appendMessage(
    allocator: Allocator,
    io: Io,
    chat_log_dir: []const u8,
    chat_id: i64,
    entry: ChatLogEntry,
) !void {
    if (chat_log_dir.len == 0) return;

    try Io.Dir.cwd().createDirPath(io, chat_log_dir);

    const truncated_text = try truncateUtf8(allocator, entry.text, chat_log_max_text_len);
    defer allocator.free(truncated_text);

    var aw: Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();

    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(entry.id);
    try jw.objectField("date");
    try jw.write(entry.date);
    try jw.objectField("from_id");
    try jw.write(entry.from_id);
    try jw.objectField("from");
    try jw.write(entry.from);
    if (entry.username.len > 0) {
        try jw.objectField("username");
        try jw.write(entry.username);
    }
    try jw.objectField("kind");
    try jw.write(if (entry.kind.len > 0) entry.kind else "text");
    if (truncated_text.len > 0) {
        try jw.objectField("text");
        try jw.write(truncated_text);
    }
    if (entry.reply_to != 0) {
        try jw.objectField("reply_to");
        try jw.write(entry.reply_to);
    }
    if (entry.to_bot) {
        try jw.objectField("to_bot");
        try jw.write(true);
    }
    try jw.endObject();
    try aw.writer.writeByte('\n');

    const line = aw.writer.buffered();
    const path = try std.fmt.allocPrint(allocator, "{s}/{d}.jsonl", .{ chat_log_dir, chat_id });
    defer allocator.free(path);

    var file = try Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
    defer file.close(io);
    const end_offset = try file.length(io);
    try file.writePositionalAll(io, line, end_offset);
}

fn readTranscriptFile(allocator: Allocator, io: Io, chat_log_dir: []const u8, chat_id: i64, msg_id: i64) !?[]u8 {
    if (chat_log_dir.len == 0) return null;
    const path = try std.fmt.allocPrint(allocator, "{s}/transcripts/{d}/{d}.txt", .{ chat_log_dir, chat_id, msg_id });
    defer allocator.free(path);

    const raw = Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(256 * 1024)) catch return null;
    defer allocator.free(raw);

    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return null;
    return try allocator.dupe(u8, trimmed);
}

/// Load a single reply voice/video_note transcript formatted for agent context.
pub fn loadReplyTranscript(
    allocator: Allocator,
    io: Io,
    chat_log_dir: []const u8,
    chat_id: i64,
    reply_msg_id: i64,
) !?[]u8 {
    const t = (try readTranscriptFile(allocator, io, chat_log_dir, chat_id, reply_msg_id)) orelse return null;
    defer allocator.free(t);
    return try std.fmt.allocPrint(
        allocator,
        "[Расшифровка голосового #{d}, на которое ответили]: {s}",
        .{ reply_msg_id, t },
    );
}

fn appendSingleLineText(allocator: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    const trunc = try truncateUtf8(allocator, text, context_line_max_text_len);
    defer allocator.free(trunc);

    for (trunc) |c| {
        if (c == '\n') {
            try out.appendSlice(allocator, " ⏎ ");
        } else if (c != '\r') {
            try out.append(allocator, c);
        }
    }
}

const JsonChatLogLine = struct {
    id: i64 = 0,
    date: []const u8 = "",
    from_id: i64 = 0,
    from: []const u8 = "",
    username: []const u8 = "",
    kind: []const u8 = "text",
    text: []const u8 = "",
    reply_to: i64 = 0,
    to_bot: bool = false,
};

/// Read the last `max_messages` entries from `<chat_log_dir>/<chat_id>.jsonl`,
/// merging any transcripts from `<chat_log_dir>/transcripts/<chat_id>/<msg_id>.txt`,
/// and format the `[Сообщения в чате с прошлого обращения к боту]` context block.
/// Returns `null` if no messages are available or `max_messages == 0`.
pub fn loadRecentContext(
    allocator: Allocator,
    io: Io,
    chat_log_dir: []const u8,
    chat_id: i64,
    max_messages: usize,
) !?[]u8 {
    if (chat_log_dir.len == 0 or max_messages == 0) return null;

    const path = try std.fmt.allocPrint(allocator, "{s}/{d}.jsonl", .{ chat_log_dir, chat_id });
    defer allocator.free(path);

    const data = Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(16 * 1024 * 1024)) catch return null;
    defer allocator.free(data);

    // Collect non-empty raw JSON lines first so we only JSON-parse the tail window.
    var raw_lines: std.ArrayList([]const u8) = .empty;
    defer raw_lines.deinit(allocator);

    var line_it = std.mem.splitScalar(u8, data, '\n');
    while (line_it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) {
            try raw_lines.append(allocator, trimmed);
        }
    }
    if (raw_lines.items.len == 0) return null;

    // Parse all valid lines into an arena so malformed lines don't shrink the window.
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var entries: std.ArrayList(JsonChatLogLine) = .empty;
    for (raw_lines.items) |raw| {
        const parsed = std.json.parseFromSliceLeaky(JsonChatLogLine, arena, raw, .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        }) catch continue;
        try entries.append(arena, parsed);
    }
    if (entries.items.len == 0) return null;

    const start_idx = if (entries.items.len > max_messages) entries.items.len - max_messages else 0;
    const window = entries.items[start_idx..];

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "[Сообщения в чате с прошлого обращения к боту]\n");

    for (window) |e| {
        const ts = extractHHMM(e.date);
        var from_id_buf: [32]u8 = undefined;
        const from_name = if (e.from.len > 0)
            e.from
        else
            std.fmt.bufPrint(&from_id_buf, "{d}", .{e.from_id}) catch "0";

        var hdr_buf: [128]u8 = undefined;
        const hdr = std.fmt.bufPrint(&hdr_buf, "[{s} #{d}] ", .{ ts, e.id }) catch "[? #0] ";
        try out.appendSlice(allocator, hdr);
        try out.appendSlice(allocator, from_name);

        if (e.username.len > 0) {
            try out.appendSlice(allocator, " (@");
            try out.appendSlice(allocator, e.username);
            try out.append(allocator, ')');
        }
        if (e.reply_to != 0) {
            var rbuf: [32]u8 = undefined;
            const rstr = std.fmt.bufPrint(&rbuf, " ↩#{d}", .{e.reply_to}) catch "";
            try out.appendSlice(allocator, rstr);
        }
        if (e.kind.len > 0 and !std.mem.eql(u8, e.kind, "text")) {
            try out.appendSlice(allocator, " [");
            try out.appendSlice(allocator, e.kind);
            try out.append(allocator, ']');
        }
        try out.appendSlice(allocator, ": ");
        try appendSingleLineText(allocator, &out, e.text);

        // Merge any transcriber output from transcripts/<chat_id>/<msg_id>.txt
        if (std.mem.eql(u8, e.kind, "voice") or std.mem.eql(u8, e.kind, "video_note") or
            std.mem.indexOf(u8, e.text, "transcripts/") != null)
        {
            if (try readTranscriptFile(allocator, io, chat_log_dir, chat_id, e.id)) |transcript| {
                defer allocator.free(transcript);
                while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') {
                    _ = out.pop();
                }
                try out.appendSlice(allocator, " 🎙️ ");
                try appendSingleLineText(allocator, &out, transcript);
            }
        }
        try out.append(allocator, '\n');
    }

    try out.appendSlice(allocator, "[Конец; ниже — обращение к боту]");
    return try out.toOwnedSlice(allocator);
}

/// Check if `user_id` is currently ignored according to `ignore_file` (JSON TTL map).
/// Users listed in `ignore_exempt` are NEVER ignored.
/// Missing or malformed `ignore_file` returns `false`.
pub fn isUserIgnored(
    allocator: Allocator,
    io: Io,
    ignore_file: []const u8,
    ignore_exempt: []const u8,
    user_id: i64,
    now_unix: i64,
) bool {
    if (ignore_file.len == 0) return false;
    if (isAllowedId(ignore_exempt, user_id)) return false;

    const data = Io.Dir.cwd().readFileAlloc(io, ignore_file, allocator, .limited(2 * 1024 * 1024)) catch return false;
    defer allocator.free(data);

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, data, .{}) catch return false;
    defer parsed.deinit();

    if (parsed.value != .object) return false;

    var key_buf: [32]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buf, "{d}", .{user_id}) catch return false;

    const entry_val = parsed.value.object.get(key) orelse return false;
    if (entry_val != .object) return false;

    const until_val = entry_val.object.get("until") orelse return false;
    switch (until_val) {
        .string => |s| {
            const until_unix = parseRfc3339ToUnix(s) orelse return false;
            return now_unix < until_unix;
        },
        .integer => |ts| return now_unix < ts,
        .float => |ts| return @as(f64, @floatFromInt(now_unix)) < ts,
        else => return false,
    }
}

/// Access-control check for comma-separated numeric IDs or `"*"`.
/// Empty `allow_list` returns `false`.
pub fn isAllowedId(allow_list: []const u8, id: i64) bool {
    var buf: [32]u8 = undefined;
    const id_str = std.fmt.bufPrint(&buf, "{d}", .{id}) catch return false;
    return isAllowedIdStr(allow_list, id_str);
}

pub fn isAllowedIdStr(allow_list: []const u8, id_str: []const u8) bool {
    const trimmed_all = std.mem.trim(u8, allow_list, " \t\r\n");
    if (trimmed_all.len == 0) return false;

    var it = std.mem.splitScalar(u8, trimmed_all, ',');
    while (it.next()) |raw| {
        const part = std.mem.trim(u8, raw, " \t\r\n");
        if (part.len == 0) continue;
        if (std.mem.eql(u8, part, "*")) return true;
        if (std.mem.eql(u8, part, id_str)) return true;
    }
    return false;
}

/// Check if `chat_id` is allowed by `allow_chats`.
/// Empty `allow_chats` allows all chats (matches chatlog.go).
pub fn isChatAllowed(allow_chats: []const u8, chat_id: i64) bool {
    if (std.mem.trim(u8, allow_chats, " \t\r\n").len == 0) return true;
    return isAllowedId(allow_chats, chat_id);
}

/// Parse a leading `/command[@botname] [args]` from message text.
/// If `@otherbot` targets a different bot than `bot_username` (when non-empty), returns `null`.
pub fn parseBotCommand(text: []const u8, bot_username: []const u8) ?ParsedCommand {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len < 2 or trimmed[0] != '/') return null;

    const ws_idx = std.mem.indexOfAny(u8, trimmed, " \t\r\n");
    const token = if (ws_idx) |idx| trimmed[0..idx] else trimmed;
    const rest = if (ws_idx) |idx| std.mem.trim(u8, trimmed[idx + 1 ..], " \t\r\n") else "";

    var raw_cmd = token[1..]; // strip leading '/'
    if (std.mem.indexOfScalar(u8, raw_cmd, '@')) |at| {
        const target_bot = raw_cmd[at + 1 ..];
        raw_cmd = raw_cmd[0..at];
        if (bot_username.len > 0 and target_bot.len > 0 and !std.ascii.eqlIgnoreCase(target_bot, bot_username)) {
            return null;
        }
    }
    if (raw_cmd.len == 0) return null;

    // Validate Telegram command characters (letters, digits, underscore)
    for (raw_cmd) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return null;
    }

    return .{
        .cmd = raw_cmd,
        .args = rest,
    };
}

/// Detect whether `text` invokes a configured ephemeral command (e.g. `/ask`, `/tldr`,
/// optionally suffixed with `@botname`). Matches `ephemeral_list` (comma-separated,
/// with or without leading `/`, case-insensitive).
pub fn parseEphemeralCommand(
    text: []const u8,
    ephemeral_list: []const u8,
    bot_username: []const u8,
) ?ParsedCommand {
    if (std.mem.trim(u8, ephemeral_list, " \t\r\n").len == 0) return null;
    const parsed = parseBotCommand(text, bot_username) orelse return null;

    var it = std.mem.splitScalar(u8, ephemeral_list, ',');
    while (it.next()) |raw| {
        var candidate = std.mem.trim(u8, raw, " \t\r\n");
        if (candidate.len > 0 and candidate[0] == '/') candidate = candidate[1..];
        if (candidate.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(parsed.cmd, candidate)) {
            return parsed;
        }
    }
    return null;
}

// ============================================================================
// Unit Tests
// ============================================================================

test "formatUnixRfc3339 and parseRfc3339ToUnix roundtrip" {
    var buf: [24]u8 = undefined;
    const ts: i64 = 1797516432; // 2026-12-17T14:07:12Z
    const formatted = formatUnixRfc3339(&buf, ts);
    try std.testing.expectEqualStrings("2026-12-17T14:07:12Z", formatted);
    try std.testing.expectEqual(ts, parseRfc3339ToUnix(formatted).?);

    // Timezone offset (+03:00 and +0300)
    try std.testing.expectEqual(ts, parseRfc3339ToUnix("2026-12-17T17:07:12+03:00").?);
    try std.testing.expectEqual(ts, parseRfc3339ToUnix("2026-12-17 17:07:12+0300").?);
    try std.testing.expectEqual(ts, parseRfc3339ToUnix("2026-12-17T14:07:12.987Z").?);
    try std.testing.expect(parseRfc3339ToUnix("not-a-date") == null);
}

test "appendMessage and loadRecentContext with voice transcript merge" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var base_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &base_buf);
    const log_dir = base_buf[0..base_len];

    const chat_id: i64 = -100999888;

    try appendMessage(alloc, io, log_dir, chat_id, .{
        .id = 10,
        .date = "2026-12-17T10:01:00Z",
        .from_id = 111,
        .from = "Alice",
        .username = "alice",
        .kind = "text",
        .text = "Old message ignored by window",
    });
    try appendMessage(alloc, io, log_dir, chat_id, .{
        .id = 11,
        .date = "2026-12-17T10:02:00Z",
        .from_id = 222,
        .from = "Bob",
        .kind = "text",
        .text = "Line 1\nLine 2",
        .reply_to = 10,
    });
    try appendMessage(alloc, io, log_dir, chat_id, .{
        .id = 12,
        .date = "2026-12-17T10:03:00Z",
        .from_id = 333,
        .from = "Carol",
        .username = "carol",
        .kind = "voice",
        .text = "",
    });

    // Write matching voice transcript file
    try tmp.dir.createDirPath(io, "transcripts/-100999888");
    try tmp.dir.writeFile(io, .{
        .sub_path = "transcripts/-100999888/12.txt",
        .data = "Привет, давайте деплоить сегодня!",
    });

    const ctx = (try loadRecentContext(alloc, io, log_dir, chat_id, 2)).?;
    defer alloc.free(ctx);

    try std.testing.expect(std.mem.startsWith(u8, ctx, "[Сообщения в чате с прошлого обращения к боту]\n"));
    try std.testing.expect(std.mem.endsWith(u8, ctx, "[Конец; ниже — обращение к боту]"));
    // Window of 2 excludes msg #10
    try std.testing.expect(std.mem.indexOf(u8, ctx, "#10]") == null);
    // Includes msg #11 with reply marker and flattened newline
    try std.testing.expect(std.mem.indexOf(u8, ctx, "[10:02 #11] Bob ↩#10: Line 1 ⏎ Line 2") != null);
    // Includes msg #12 with merged transcript
    try std.testing.expect(std.mem.indexOf(u8, ctx, "[10:03 #12] Carol (@carol) [voice]: 🎙️ Привет, давайте деплоить сегодня!") != null);

    // Reply transcript helper
    const reply_tr = (try loadReplyTranscript(alloc, io, log_dir, chat_id, 12)).?;
    defer alloc.free(reply_tr);
    try std.testing.expectEqualStrings(
        "[Расшифровка голосового #12, на которое ответили]: Привет, давайте деплоить сегодня!",
        reply_tr,
    );
}

test "isUserIgnored respects TTL and ignore_exempt" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "ignore.json",
        .data =
            \\{
            \\  "1001": {"until": "2026-12-18T00:00:00Z", "reason": "spam"},
            \\  "1002": {"until": "2026-12-16T00:00:00Z", "reason": "expired"},
            \\  "9999": {"until": "2099-01-01T00:00:00Z", "reason": "exempt admin"}
            \\}
        ,
    });

    var base_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &base_buf);
    const ignore_path = try std.fmt.allocPrint(alloc, "{s}/ignore.json", .{base_buf[0..base_len]});
    defer alloc.free(ignore_path);

    const now_unix = parseRfc3339ToUnix("2026-12-17T12:00:00Z").?;

    // Active TTL -> ignored
    try std.testing.expect(isUserIgnored(alloc, io, ignore_path, "9999", 1001, now_unix));
    // Expired TTL -> not ignored
    try std.testing.expect(!isUserIgnored(alloc, io, ignore_path, "9999", 1002, now_unix));
    // Exempt user -> never ignored even with future TTL
    try std.testing.expect(!isUserIgnored(alloc, io, ignore_path, "9999, 8888", 9999, now_unix));
    // Unknown user -> not ignored
    try std.testing.expect(!isUserIgnored(alloc, io, ignore_path, "", 5555, now_unix));
    // Missing file -> not ignored
    try std.testing.expect(!isUserIgnored(alloc, io, "/nonexistent/ignore.json", "", 1001, now_unix));
}

test "isAllowedId, isChatAllowed, and parseEphemeralCommand" {
    try std.testing.expect(isAllowedId("*", 12345));
    try std.testing.expect(isAllowedId("111, 222, -100333", 222));
    try std.testing.expect(isAllowedId("111, 222, -100333", -100333));
    try std.testing.expect(!isAllowedId("111, 222", 333));
    try std.testing.expect(!isAllowedId("", 111));

    try std.testing.expect(isChatAllowed("", -100555));
    try std.testing.expect(isChatAllowed("-100555, 777", -100555));
    try std.testing.expect(!isChatAllowed("-100555", -100666));

    // Ephemeral commands
    const ask1 = parseEphemeralCommand("/ask what happened?", "ask, tldr", "mybot").?;
    try std.testing.expectEqualStrings("ask", ask1.cmd);
    try std.testing.expectEqualStrings("what happened?", ask1.args);

    const tldr1 = parseEphemeralCommand("/tldr@MyBot", "/ask,/tldr", "mybot").?;
    try std.testing.expectEqualStrings("tldr", tldr1.cmd);
    try std.testing.expectEqualStrings("", tldr1.args);

    // Command addressed to a different bot is rejected
    try std.testing.expect(parseEphemeralCommand("/ask@otherbot hi", "ask,tldr", "mybot") == null);
    // Non-ephemeral command is rejected
    try std.testing.expect(parseEphemeralCommand("/help", "ask,tldr", "mybot") == null);
}
