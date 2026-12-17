const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const default_api_base = "https://api.telegram.org";

pub const ApiError = error{
    TelegramApiError,
    TelegramHtmlParseError,
    TelegramRateLimited,
    TelegramNotFound,
    InvalidResponse,
    EmptyToken,
    FileTooLarge,
};

pub const BotInfo = struct {
    id: i64,
    username: []u8,
    first_name: []u8,

    pub fn deinit(self: *BotInfo, allocator: Allocator) void {
        allocator.free(self.username);
        allocator.free(self.first_name);
        self.* = undefined;
    }
};

pub const BotCommand = struct {
    command: []const u8,
    description: []const u8,
};

pub const TgUser = struct {
    id: i64 = 0,
    is_bot: bool = false,
    first_name: []const u8 = "",
    last_name: []const u8 = "",
    username: []const u8 = "",
};

pub const TgChat = struct {
    id: i64 = 0,
    chat_type: []const u8 = "private",
    title: []const u8 = "",
    is_forum: bool = false,
};

pub const TgEntity = struct {
    entity_type: []const u8 = "",
    offset: usize = 0,
    length: usize = 0,
};

pub const TgReplyInfo = struct {
    message_id: i64 = 0,
    from_id: i64 = 0,
    from_is_bot: bool = false,
    from_username: []const u8 = "",
    has_voice: bool = false,
    has_video_note: bool = false,
    date: i64 = 0,
};

pub const TgAudioAttachment = struct {
    file_id: []const u8 = "",
    mime_type: []const u8 = "",
    file_name: []const u8 = "",
    duration_sec: u32 = 0,
};

pub const TgDocumentAttachment = struct {
    file_id: []const u8 = "",
    mime_type: []const u8 = "",
    file_name: []const u8 = "",
};

pub const TgMessage = struct {
    message_id: i64 = 0,
    message_thread_id: i64 = 0,
    date: i64 = 0,
    chat: TgChat = .{},
    from: ?TgUser = null,
    text: []const u8 = "",
    caption: []const u8 = "",
    reply_to_message: ?TgReplyInfo = null,
    entities: []const TgEntity = &.{},
    photo_file_id: []const u8 = "",
    voice: ?TgAudioAttachment = null,
    video_note: ?TgAudioAttachment = null,
    audio: ?TgAudioAttachment = null,
    document: ?TgDocumentAttachment = null,
    sticker_emoji: []const u8 = "",
    poll_question: []const u8 = "",
    is_edited: bool = false,
    ephemeral_message_id: i64 = 0,

    pub fn effectiveText(self: TgMessage) []const u8 {
        if (self.text.len > 0) return self.text;
        if (self.caption.len > 0) return self.caption;
        if (self.sticker_emoji.len > 0) return self.sticker_emoji;
        if (self.poll_question.len > 0) return self.poll_question;
        return "";
    }

    pub fn messageKind(self: TgMessage) []const u8 {
        if (self.photo_file_id.len > 0) return "photo";
        if (self.video_note != null) return "video_note";
        if (self.voice != null) return "voice";
        if (self.audio != null) return "audio";
        if (self.document != null) return "document";
        if (self.sticker_emoji.len > 0) return "sticker";
        if (self.poll_question.len > 0) return "poll";
        return "text";
    }
};

pub const TgCallbackQuery = struct {
    id: []const u8 = "",
    from: TgUser = .{},
    chat_id: i64 = 0,
    chat_type: []const u8 = "private",
    message_id: i64 = 0,
    thread_id: i64 = 0,
    data: []const u8 = "",
};

pub const ParsedUpdate = struct {
    update_id: i64 = 0,
    message: ?TgMessage = null,
    callback_query: ?TgCallbackQuery = null,
};

pub const UpdatesResult = struct {
    arena: std.heap.ArenaAllocator,
    updates: []const ParsedUpdate,

    pub fn deinit(self: *UpdatesResult) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// RFC 7578 multipart/form-data builder for photo/document uploads.
pub const MultipartBuilder = struct {
    allocator: Allocator,
    boundary: []const u8,
    buf: std.ArrayList(u8) = .empty,
    finished: bool = false,

    pub const default_boundary = "----zconnectBoundary7MA4YWxkTrZu0gW";

    pub fn init(allocator: Allocator, boundary: ?[]const u8) MultipartBuilder {
        return .{
            .allocator = allocator,
            .boundary = boundary orelse default_boundary,
        };
    }

    pub fn deinit(self: *MultipartBuilder) void {
        self.buf.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn contentTypeAlloc(self: *const MultipartBuilder) Allocator.Error![]u8 {
        return std.fmt.allocPrint(self.allocator, "multipart/form-data; boundary={s}", .{self.boundary});
    }

    pub fn addField(self: *MultipartBuilder, name: []const u8, value: []const u8) Allocator.Error!void {
        try self.buf.appendSlice(self.allocator, "--");
        try self.buf.appendSlice(self.allocator, self.boundary);
        try self.buf.appendSlice(self.allocator, "\r\nContent-Disposition: form-data; name=\"");
        try appendEscapedDisposition(self.allocator, &self.buf, name);
        try self.buf.appendSlice(self.allocator, "\"\r\n\r\n");
        try self.buf.appendSlice(self.allocator, value);
        try self.buf.appendSlice(self.allocator, "\r\n");
    }

    pub fn addIntField(self: *MultipartBuilder, name: []const u8, value: i64) Allocator.Error!void {
        var tmp: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&tmp, "{d}", .{value}) catch unreachable;
        try self.addField(name, s);
    }

    pub fn addFile(
        self: *MultipartBuilder,
        field_name: []const u8,
        file_name: []const u8,
        mime_type: []const u8,
        data: []const u8,
    ) Allocator.Error!void {
        try self.buf.appendSlice(self.allocator, "--");
        try self.buf.appendSlice(self.allocator, self.boundary);
        try self.buf.appendSlice(self.allocator, "\r\nContent-Disposition: form-data; name=\"");
        try appendEscapedDisposition(self.allocator, &self.buf, field_name);
        try self.buf.appendSlice(self.allocator, "\"; filename=\"");
        try appendEscapedDisposition(self.allocator, &self.buf, file_name);
        try self.buf.appendSlice(self.allocator, "\"\r\nContent-Type: ");
        try self.buf.appendSlice(self.allocator, mime_type);
        try self.buf.appendSlice(self.allocator, "\r\n\r\n");
        try self.buf.appendSlice(self.allocator, data);
        try self.buf.appendSlice(self.allocator, "\r\n");
    }

    pub fn finish(self: *MultipartBuilder) Allocator.Error![]const u8 {
        if (!self.finished) {
            try self.buf.appendSlice(self.allocator, "--");
            try self.buf.appendSlice(self.allocator, self.boundary);
            try self.buf.appendSlice(self.allocator, "--\r\n");
            self.finished = true;
        }
        return self.buf.items;
    }

    fn appendEscapedDisposition(allocator: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
        for (s) |c| {
            switch (c) {
                '"', '\\' => {
                    try out.append(allocator, '\\');
                    try out.append(allocator, c);
                },
                '\r', '\n' => try out.append(allocator, ' '),
                else => try out.append(allocator, c),
            }
        }
    }
};

// ============================================================================
// JSON Request Serializers (pure, unit-testable without network)
// ============================================================================

pub const SerializeError = Allocator.Error || Io.Writer.Error;

pub fn serializeGetUpdatesBody(allocator: Allocator, offset: i64, timeout_sec: u32) SerializeError![]u8 {
    var aw: Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    if (offset != 0) {
        try jw.objectField("offset");
        try jw.write(offset);
    }
    try jw.objectField("timeout");
    try jw.write(timeout_sec);
    try jw.objectField("allowed_updates");
    try jw.beginArray();
    try jw.write("message");
    try jw.write("edited_message");
    try jw.write("callback_query");
    try jw.endArray();
    try jw.endObject();
    return aw.toOwnedSlice();
}

pub fn serializeSendMessageBody(
    allocator: Allocator,
    chat_id: i64,
    text: []const u8,
    parse_mode: ?[]const u8,
    reply_to_message_id: ?i64,
    disable_notification: bool,
    reply_markup_json: ?[]const u8,
) SerializeError![]u8 {
    var aw: Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("chat_id");
    try jw.write(chat_id);
    try jw.objectField("text");
    try jw.write(text);
    if (parse_mode) |pm| {
        if (pm.len > 0) {
            try jw.objectField("parse_mode");
            try jw.write(pm);
        }
    }
    if (reply_to_message_id) |rid| {
        if (rid != 0) {
            try jw.objectField("reply_parameters");
            try jw.beginObject();
            try jw.objectField("message_id");
            try jw.write(rid);
            try jw.objectField("allow_sending_without_reply");
            try jw.write(true);
            try jw.endObject();
        }
    }
    if (disable_notification) {
        try jw.objectField("disable_notification");
        try jw.write(true);
    }
    if (reply_markup_json) |rm| {
        if (rm.len > 0) {
            try jw.objectField("reply_markup");
            try jw.beginWriteRaw();
            try aw.writer.writeAll(rm);
            jw.endWriteRaw();
        }
    }
    try jw.endObject();
    return aw.toOwnedSlice();
}

pub fn serializeEditMessageTextBody(
    allocator: Allocator,
    chat_id: i64,
    message_id: i64,
    text: []const u8,
    parse_mode: ?[]const u8,
    reply_markup_json: ?[]const u8,
) SerializeError![]u8 {
    var aw: Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("chat_id");
    try jw.write(chat_id);
    try jw.objectField("message_id");
    try jw.write(message_id);
    try jw.objectField("text");
    try jw.write(text);
    if (parse_mode) |pm| {
        if (pm.len > 0) {
            try jw.objectField("parse_mode");
            try jw.write(pm);
        }
    }
    if (reply_markup_json) |rm| {
        if (rm.len > 0) {
            try jw.objectField("reply_markup");
            try jw.beginWriteRaw();
            try aw.writer.writeAll(rm);
            jw.endWriteRaw();
        }
    }
    try jw.endObject();
    return aw.toOwnedSlice();
}

pub fn serializeDeleteMessageBody(allocator: Allocator, chat_id: i64, message_id: i64) SerializeError![]u8 {
    var aw: Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("chat_id");
    try jw.write(chat_id);
    try jw.objectField("message_id");
    try jw.write(message_id);
    try jw.endObject();
    return aw.toOwnedSlice();
}

/// Bot API 10.5 `sendMessageDraft` payload serializer.
pub fn serializeSendMessageDraftBody(
    allocator: Allocator,
    chat_id: i64,
    draft_id: i64,
    text: []const u8,
    parse_mode: ?[]const u8,
) SerializeError![]u8 {
    var aw: Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("chat_id");
    try jw.write(chat_id);
    try jw.objectField("draft_id");
    try jw.write(draft_id);
    try jw.objectField("text");
    try jw.write(text);
    if (parse_mode) |pm| {
        if (pm.len > 0) {
            try jw.objectField("parse_mode");
            try jw.write(pm);
        }
    }
    try jw.endObject();
    return aw.toOwnedSlice();
}

pub fn serializeSendChatActionBody(allocator: Allocator, chat_id: i64, action: []const u8) SerializeError![]u8 {
    var aw: Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("chat_id");
    try jw.write(chat_id);
    try jw.objectField("action");
    try jw.write(action);
    try jw.endObject();
    return aw.toOwnedSlice();
}

pub fn serializeGetFileBody(allocator: Allocator, file_id: []const u8) SerializeError![]u8 {
    var aw: Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("file_id");
    try jw.write(file_id);
    try jw.endObject();
    return aw.toOwnedSlice();
}

pub fn serializeSetMyCommandsBody(allocator: Allocator, commands: []const BotCommand) SerializeError![]u8 {
    var aw: Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("commands");
    try jw.beginArray();
    for (commands) |cmd| {
        try jw.beginObject();
        try jw.objectField("command");
        try jw.write(cmd.command);
        try jw.objectField("description");
        try jw.write(cmd.description);
        try jw.endObject();
    }
    try jw.endArray();
    try jw.endObject();
    return aw.toOwnedSlice();
}

pub fn serializeAnswerCallbackQueryBody(
    allocator: Allocator,
    callback_query_id: []const u8,
    text: ?[]const u8,
) SerializeError![]u8 {
    var aw: Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("callback_query_id");
    try jw.write(callback_query_id);
    if (text) |t| {
        if (t.len > 0) {
            try jw.objectField("text");
            try jw.write(t);
        }
    }
    try jw.endObject();
    return aw.toOwnedSlice();
}

// ============================================================================
// JSON Response Parsers (pure, unit-testable without network)
// ============================================================================

fn jsonGetInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .integer => |n| n,
        .float => |f| @intFromFloat(f),
        else => null,
    };
}

fn jsonGetBool(obj: std.json.ObjectMap, key: []const u8) bool {
    const val = obj.get(key) orelse return false;
    return switch (val) {
        .bool => |b| b,
        else => false,
    };
}

fn jsonGetString(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const val = obj.get(key) orelse return "";
    return switch (val) {
        .string => |s| s,
        else => "",
    };
}

fn parseUserObj(arena: Allocator, obj: std.json.ObjectMap) Allocator.Error!TgUser {
    return .{
        .id = jsonGetInt(obj, "id") orelse 0,
        .is_bot = jsonGetBool(obj, "is_bot"),
        .first_name = try arena.dupe(u8, jsonGetString(obj, "first_name")),
        .last_name = try arena.dupe(u8, jsonGetString(obj, "last_name")),
        .username = try arena.dupe(u8, jsonGetString(obj, "username")),
    };
}

fn parseMessageObj(arena: Allocator, obj: std.json.ObjectMap, is_edited: bool) Allocator.Error!TgMessage {
    var msg: TgMessage = .{
        .message_id = jsonGetInt(obj, "message_id") orelse 0,
        .message_thread_id = jsonGetInt(obj, "message_thread_id") orelse 0,
        .date = jsonGetInt(obj, "date") orelse 0,
        .text = try arena.dupe(u8, jsonGetString(obj, "text")),
        .caption = try arena.dupe(u8, jsonGetString(obj, "caption")),
        .is_edited = is_edited,
        .ephemeral_message_id = jsonGetInt(obj, "ephemeral_message_id") orelse 0,
    };

    if (obj.get("chat")) |chat_val| {
        if (chat_val == .object) {
            msg.chat = .{
                .id = jsonGetInt(chat_val.object, "id") orelse 0,
                .chat_type = try arena.dupe(u8, jsonGetString(chat_val.object, "type")),
                .title = try arena.dupe(u8, jsonGetString(chat_val.object, "title")),
                .is_forum = jsonGetBool(chat_val.object, "is_forum"),
            };
        }
    }

    if (obj.get("from")) |from_val| {
        if (from_val == .object) {
            msg.from = try parseUserObj(arena, from_val.object);
        }
    }

    if (obj.get("reply_to_message")) |reply_val| {
        if (reply_val == .object) {
            const ro = reply_val.object;
            var rinfo: TgReplyInfo = .{
                .message_id = jsonGetInt(ro, "message_id") orelse 0,
                .has_voice = ro.get("voice") != null,
                .has_video_note = ro.get("video_note") != null,
                .date = jsonGetInt(ro, "date") orelse 0,
            };
            if (ro.get("from")) |rf| {
                if (rf == .object) {
                    rinfo.from_id = jsonGetInt(rf.object, "id") orelse 0;
                    rinfo.from_is_bot = jsonGetBool(rf.object, "is_bot");
                    rinfo.from_username = try arena.dupe(u8, jsonGetString(rf.object, "username"));
                }
            }
            msg.reply_to_message = rinfo;
        }
    }

    // Parse entities (from "entities" or "caption_entities")
    const entities_val = obj.get("entities") orelse obj.get("caption_entities");
    if (entities_val) |ev| {
        if (ev == .array and ev.array.items.len > 0) {
            var list: std.ArrayList(TgEntity) = .empty;
            for (ev.array.items) |item| {
                if (item != .object) continue;
                const off = jsonGetInt(item.object, "offset") orelse 0;
                const len = jsonGetInt(item.object, "length") orelse 0;
                try list.append(arena, .{
                    .entity_type = try arena.dupe(u8, jsonGetString(item.object, "type")),
                    .offset = if (off >= 0) @intCast(off) else 0,
                    .length = if (len >= 0) @intCast(len) else 0,
                });
            }
            msg.entities = try list.toOwnedSlice(arena);
        }
    }

    // Photo: pick the largest (last) PhotoSize
    if (obj.get("photo")) |photo_val| {
        if (photo_val == .array and photo_val.array.items.len > 0) {
            const last = photo_val.array.items[photo_val.array.items.len - 1];
            if (last == .object) {
                msg.photo_file_id = try arena.dupe(u8, jsonGetString(last.object, "file_id"));
            }
        }
    }

    if (obj.get("voice")) |v_val| {
        if (v_val == .object) {
            const dur = jsonGetInt(v_val.object, "duration") orelse 0;
            msg.voice = .{
                .file_id = try arena.dupe(u8, jsonGetString(v_val.object, "file_id")),
                .mime_type = try arena.dupe(u8, jsonGetString(v_val.object, "mime_type")),
                .duration_sec = if (dur >= 0) @intCast(dur) else 0,
            };
        }
    }

    if (obj.get("video_note")) |vn_val| {
        if (vn_val == .object) {
            const dur = jsonGetInt(vn_val.object, "duration") orelse 0;
            msg.video_note = .{
                .file_id = try arena.dupe(u8, jsonGetString(vn_val.object, "file_id")),
                .mime_type = "video/mp4",
                .duration_sec = if (dur >= 0) @intCast(dur) else 0,
            };
        }
    }

    if (obj.get("audio")) |a_val| {
        if (a_val == .object) {
            const dur = jsonGetInt(a_val.object, "duration") orelse 0;
            msg.audio = .{
                .file_id = try arena.dupe(u8, jsonGetString(a_val.object, "file_id")),
                .mime_type = try arena.dupe(u8, jsonGetString(a_val.object, "mime_type")),
                .file_name = try arena.dupe(u8, jsonGetString(a_val.object, "file_name")),
                .duration_sec = if (dur >= 0) @intCast(dur) else 0,
            };
        }
    }

    if (obj.get("document")) |d_val| {
        if (d_val == .object) {
            msg.document = .{
                .file_id = try arena.dupe(u8, jsonGetString(d_val.object, "file_id")),
                .mime_type = try arena.dupe(u8, jsonGetString(d_val.object, "mime_type")),
                .file_name = try arena.dupe(u8, jsonGetString(d_val.object, "file_name")),
            };
        }
    }

    if (obj.get("sticker")) |s_val| {
        if (s_val == .object) {
            msg.sticker_emoji = try arena.dupe(u8, jsonGetString(s_val.object, "emoji"));
        }
    }

    if (obj.get("poll")) |p_val| {
        if (p_val == .object) {
            msg.poll_question = try arena.dupe(u8, jsonGetString(p_val.object, "question"));
        }
    }

    return msg;
}

/// Parse Telegram `getUpdates` JSON response body into an owned `UpdatesResult`.
pub fn parseUpdatesResponse(allocator: Allocator, body: []const u8) !UpdatesResult {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch
        return ApiError.InvalidResponse;
    if (parsed != .object) return ApiError.InvalidResponse;
    if (!jsonGetBool(parsed.object, "ok")) return ApiError.TelegramApiError;

    const result_val = parsed.object.get("result") orelse return ApiError.InvalidResponse;
    if (result_val != .array) return ApiError.InvalidResponse;

    var list: std.ArrayList(ParsedUpdate) = .empty;
    for (result_val.array.items) |item| {
        if (item != .object) continue;
        var upd: ParsedUpdate = .{
            .update_id = jsonGetInt(item.object, "update_id") orelse 0,
        };

        if (item.object.get("message")) |m_val| {
            if (m_val == .object) {
                upd.message = try parseMessageObj(arena, m_val.object, false);
            }
        } else if (item.object.get("edited_message")) |em_val| {
            if (em_val == .object) {
                upd.message = try parseMessageObj(arena, em_val.object, true);
            }
        }

        if (item.object.get("callback_query")) |cq_val| {
            if (cq_val == .object) {
                const cqo = cq_val.object;
                var cq: TgCallbackQuery = .{
                    .id = try arena.dupe(u8, jsonGetString(cqo, "id")),
                    .data = try arena.dupe(u8, jsonGetString(cqo, "data")),
                };
                if (cqo.get("from")) |f_val| {
                    if (f_val == .object) {
                        cq.from = try parseUserObj(arena, f_val.object);
                    }
                }
                if (cqo.get("message")) |cm_val| {
                    if (cm_val == .object) {
                        cq.message_id = jsonGetInt(cm_val.object, "message_id") orelse 0;
                        cq.thread_id = jsonGetInt(cm_val.object, "message_thread_id") orelse 0;
                        if (cm_val.object.get("chat")) |cc| {
                            if (cc == .object) {
                                cq.chat_id = jsonGetInt(cc.object, "id") orelse 0;
                                cq.chat_type = try arena.dupe(u8, jsonGetString(cc.object, "type"));
                            }
                        }
                    }
                }
                upd.callback_query = cq;
            }
        }

        try list.append(arena, upd);
    }

    return .{
        .arena = arena_state,
        .updates = try list.toOwnedSlice(arena),
    };
}

/// Extract `parameters.retry_after` (in seconds) from a Telegram 429 JSON error body.
pub fn parseRetryAfter(allocator: Allocator, body: []const u8) ?u32 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const params = parsed.value.object.get("parameters") orelse return null;
    if (params != .object) return null;
    const ra = jsonGetInt(params.object, "retry_after") orelse return null;
    if (ra <= 0) return null;
    return @intCast(@min(ra, 120));
}

pub const ApiEnvelopeMeta = struct {
    ok: bool,
    error_code: i64 = 0,
    retry_after_sec: ?u32 = null,
    is_not_modified: bool = false,
    is_html_parse_error: bool = false,
};

pub fn inspectApiEnvelope(allocator: Allocator, body: []const u8) ApiEnvelopeMeta {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch {
        return .{ .ok = false };
    };
    defer parsed.deinit();
    if (parsed.value != .object) return .{ .ok = false };

    const ok = jsonGetBool(parsed.value.object, "ok");
    if (ok) return .{ .ok = true };

    const code = jsonGetInt(parsed.value.object, "error_code") orelse 0;
    const desc = jsonGetString(parsed.value.object, "description");
    var retry_after: ?u32 = null;
    if (parsed.value.object.get("parameters")) |p| {
        if (p == .object) {
            if (jsonGetInt(p.object, "retry_after")) |ra| {
                if (ra > 0) retry_after = @intCast(@min(ra, 120));
            }
        }
    }

    return .{
        .ok = false,
        .error_code = code,
        .retry_after_sec = retry_after,
        .is_not_modified = containsIgnoreCase(desc, "not modified"),
        .is_html_parse_error = containsIgnoreCase(desc, "can't parse"),
    };
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn guessMimeType(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".png")) return "image/png";
    if (std.ascii.eqlIgnoreCase(ext, ".jpg") or std.ascii.eqlIgnoreCase(ext, ".jpeg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(ext, ".gif")) return "image/gif";
    if (std.ascii.eqlIgnoreCase(ext, ".webp")) return "image/webp";
    if (std.ascii.eqlIgnoreCase(ext, ".pdf")) return "application/pdf";
    if (std.ascii.eqlIgnoreCase(ext, ".ogg") or std.ascii.eqlIgnoreCase(ext, ".oga")) return "audio/ogg";
    if (std.ascii.eqlIgnoreCase(ext, ".mp4")) return "video/mp4";
    if (std.ascii.eqlIgnoreCase(ext, ".txt")) return "text/plain";
    return "application/octet-stream";
}

// ============================================================================
// Telegram Bot API 10.5 HTTP Client
// ============================================================================

pub const Client = struct {
    allocator: Allocator,
    io: Io,
    http_client: std.http.Client,
    token: []u8,
    api_base: []u8,
    max_retries: u8 = 3,

    pub fn init(allocator: Allocator, io: Io, token: []const u8, api_base: []const u8) !Client {
        const clean_base = std.mem.trimEnd(
            u8,
            if (api_base.len > 0) api_base else default_api_base,
            "/",
        );
        return .{
            .allocator = allocator,
            .io = io,
            .http_client = .{
                .allocator = allocator,
                .io = io,
            },
            .token = try allocator.dupe(u8, token),
            .api_base = try allocator.dupe(u8, clean_base),
        };
    }

    pub fn deinit(self: *Client) void {
        self.http_client.deinit();
        self.allocator.free(self.token);
        self.allocator.free(self.api_base);
        self.* = undefined;
    }

    fn buildEndpointUrl(self: *const Client, method: []const u8) Allocator.Error![]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}/bot{s}/{s}", .{ self.api_base, self.token, method });
    }

    fn buildFileUrl(self: *const Client, file_path: []const u8) Allocator.Error![]u8 {
        const clean_path = std.mem.trimStart(u8, file_path, "/");
        return std.fmt.allocPrint(self.allocator, "{s}/file/bot{s}/{s}", .{ self.api_base, self.token, clean_path });
    }

    /// Execute an HTTP POST with automatic retry on HTTP 429 (`retry_after`) and transient 5xx / network errors.
    fn postWithRetry(
        self: *Client,
        method: []const u8,
        content_type: []const u8,
        payload: []const u8,
    ) ![]u8 {
        if (self.token.len == 0) return ApiError.EmptyToken;

        const url = try self.buildEndpointUrl(method);
        defer self.allocator.free(url);

        var attempt: u8 = 0;
        while (true) {
            var response_buf: Io.Writer.Allocating = .init(self.allocator);
            errdefer response_buf.deinit();

            const fetch_res = self.http_client.fetch(.{
                .location = .{ .url = url },
                .method = .POST,
                .payload = payload,
                .headers = .{
                    .content_type = .{ .override = content_type },
                },
                .response_writer = &response_buf.writer,
            });

            if (fetch_res) |res| {
                const body = try response_buf.toOwnedSlice();
                const status_code: u16 = @intFromEnum(res.status);

                if (status_code == 429) {
                    const retry_sec = parseRetryAfter(self.allocator, body) orelse (@as(u32, 1) << @min(attempt, 4));
                    self.allocator.free(body);
                    if (attempt >= self.max_retries) return ApiError.TelegramRateLimited;
                    attempt += 1;
                    self.io.sleep(Io.Duration.fromSeconds(@intCast(retry_sec)), .awake) catch {};
                    continue;
                }

                if (status_code >= 500 and status_code < 600 and attempt < self.max_retries) {
                    self.allocator.free(body);
                    const wait_sec: i64 = @as(i64, 1) << @min(attempt, 4);
                    attempt += 1;
                    self.io.sleep(Io.Duration.fromSeconds(wait_sec), .awake) catch {};
                    continue;
                }

                return body;
            } else |err| {
                response_buf.deinit();
                if (attempt >= self.max_retries) return err;
                const wait_sec: i64 = @as(i64, 1) << @min(attempt, 4);
                attempt += 1;
                self.io.sleep(Io.Duration.fromSeconds(wait_sec), .awake) catch {};
            }
        }
    }

    fn postJson(self: *Client, method: []const u8, json_body: []const u8) ![]u8 {
        return self.postWithRetry(method, "application/json", json_body);
    }

    /// Call `getMe` and return the bot's ID, username, and first name.
    pub fn getMe(self: *Client) !BotInfo {
        const body = try self.postJson("getMe", "{}");
        defer self.allocator.free(body);

        const meta = inspectApiEnvelope(self.allocator, body);
        if (!meta.ok) return ApiError.TelegramApiError;

        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, body, .{}) catch
            return ApiError.InvalidResponse;
        defer parsed.deinit();

        if (parsed.value != .object) return ApiError.InvalidResponse;
        const result = parsed.value.object.get("result") orelse return ApiError.InvalidResponse;
        if (result != .object) return ApiError.InvalidResponse;

        const id = jsonGetInt(result.object, "id") orelse return ApiError.InvalidResponse;
        const username = try self.allocator.dupe(u8, jsonGetString(result.object, "username"));
        errdefer self.allocator.free(username);
        const first_name = try self.allocator.dupe(u8, jsonGetString(result.object, "first_name"));
        return .{
            .id = id,
            .username = username,
            .first_name = first_name,
        };
    }

    /// Long-poll `getUpdates` and parse into `UpdatesResult`.
    pub fn getUpdates(self: *Client, offset: i64, timeout_sec: u32) !UpdatesResult {
        const req_body = try serializeGetUpdatesBody(self.allocator, offset, timeout_sec);
        defer self.allocator.free(req_body);

        const resp_body = try self.postJson("getUpdates", req_body);
        defer self.allocator.free(resp_body);

        return parseUpdatesResponse(self.allocator, resp_body);
    }

    /// Send a text message and return the created `message_id`.
    pub fn sendMessage(
        self: *Client,
        chat_id: i64,
        text: []const u8,
        parse_mode: ?[]const u8,
        reply_to_message_id: ?i64,
        disable_notification: bool,
        reply_markup_json: ?[]const u8,
    ) !i64 {
        const req_body = try serializeSendMessageBody(
            self.allocator,
            chat_id,
            text,
            parse_mode,
            reply_to_message_id,
            disable_notification,
            reply_markup_json,
        );
        defer self.allocator.free(req_body);

        const resp_body = try self.postJson("sendMessage", req_body);
        defer self.allocator.free(resp_body);

        const meta = inspectApiEnvelope(self.allocator, resp_body);
        if (!meta.ok) {
            if (meta.is_html_parse_error) return ApiError.TelegramHtmlParseError;
            return ApiError.TelegramApiError;
        }

        return extractResultMessageId(self.allocator, resp_body);
    }

    /// Edit an existing text message. Treats Telegram's "message is not modified" as success.
    pub fn editMessageText(
        self: *Client,
        chat_id: i64,
        message_id: i64,
        text: []const u8,
        parse_mode: ?[]const u8,
        reply_markup_json: ?[]const u8,
    ) !void {
        const req_body = try serializeEditMessageTextBody(
            self.allocator,
            chat_id,
            message_id,
            text,
            parse_mode,
            reply_markup_json,
        );
        defer self.allocator.free(req_body);

        const resp_body = try self.postJson("editMessageText", req_body);
        defer self.allocator.free(resp_body);

        const meta = inspectApiEnvelope(self.allocator, resp_body);
        if (!meta.ok) {
            if (meta.is_not_modified) return;
            if (meta.is_html_parse_error) return ApiError.TelegramHtmlParseError;
            return ApiError.TelegramApiError;
        }
    }

    /// Delete a message by chat_id and message_id.
    pub fn deleteMessage(self: *Client, chat_id: i64, message_id: i64) !void {
        const req_body = try serializeDeleteMessageBody(self.allocator, chat_id, message_id);
        defer self.allocator.free(req_body);

        const resp_body = try self.postJson("deleteMessage", req_body);
        defer self.allocator.free(resp_body);

        const meta = inspectApiEnvelope(self.allocator, resp_body);
        if (!meta.ok) return ApiError.TelegramApiError;
    }

    /// Bot API 10.5 streaming draft update (`sendMessageDraft`).
    pub fn sendMessageDraft(
        self: *Client,
        chat_id: i64,
        draft_id: i64,
        text: []const u8,
        parse_mode: ?[]const u8,
    ) !void {
        const req_body = try serializeSendMessageDraftBody(
            self.allocator,
            chat_id,
            draft_id,
            text,
            parse_mode,
        );
        defer self.allocator.free(req_body);

        const resp_body = try self.postJson("sendMessageDraft", req_body);
        defer self.allocator.free(resp_body);

        const meta = inspectApiEnvelope(self.allocator, resp_body);
        if (!meta.ok) {
            if (meta.is_not_modified) return;
            if (meta.is_html_parse_error) return ApiError.TelegramHtmlParseError;
            return ApiError.TelegramApiError;
        }
    }

    fn sendMediaMultipart(
        self: *Client,
        method: []const u8,
        media_field: []const u8,
        chat_id: i64,
        file_path: []const u8,
        caption: ?[]const u8,
        parse_mode: ?[]const u8,
        reply_to_message_id: ?i64,
    ) !i64 {
        const file_bytes = try Io.Dir.cwd().readFileAlloc(
            self.io,
            file_path,
            self.allocator,
            .limited(50 * 1024 * 1024),
        );
        defer self.allocator.free(file_bytes);

        var mb = MultipartBuilder.init(self.allocator, null);
        defer mb.deinit();

        try mb.addIntField("chat_id", chat_id);
        if (caption) |cap| {
            if (cap.len > 0) try mb.addField("caption", cap);
        }
        if (parse_mode) |pm| {
            if (pm.len > 0) try mb.addField("parse_mode", pm);
        }
        if (reply_to_message_id) |rid| {
            if (rid != 0) {
                var rp_buf: [96]u8 = undefined;
                const rp_json = std.fmt.bufPrint(
                    &rp_buf,
                    "{{\"message_id\":{d},\"allow_sending_without_reply\":true}}",
                    .{rid},
                ) catch unreachable;
                try mb.addField("reply_parameters", rp_json);
            }
        }
        const base_name = std.fs.path.basename(file_path);
        try mb.addFile(media_field, base_name, guessMimeType(file_path), file_bytes);

        const body = try mb.finish();
        const ct = try mb.contentTypeAlloc();
        defer self.allocator.free(ct);

        const resp_body = try self.postWithRetry(method, ct, body);
        defer self.allocator.free(resp_body);

        const meta = inspectApiEnvelope(self.allocator, resp_body);
        if (!meta.ok) {
            if (meta.is_html_parse_error) return ApiError.TelegramHtmlParseError;
            return ApiError.TelegramApiError;
        }
        return extractResultMessageId(self.allocator, resp_body);
    }

    /// Upload a local photo via multipart/form-data (`sendPhoto`).
    pub fn sendPhotoMultipart(
        self: *Client,
        chat_id: i64,
        file_path: []const u8,
        caption: ?[]const u8,
        parse_mode: ?[]const u8,
        reply_to_message_id: ?i64,
    ) !i64 {
        return self.sendMediaMultipart("sendPhoto", "photo", chat_id, file_path, caption, parse_mode, reply_to_message_id);
    }

    /// Upload a local document via multipart/form-data (`sendDocument`).
    pub fn sendDocumentMultipart(
        self: *Client,
        chat_id: i64,
        file_path: []const u8,
        caption: ?[]const u8,
        parse_mode: ?[]const u8,
        reply_to_message_id: ?i64,
    ) !i64 {
        return self.sendMediaMultipart("sendDocument", "document", chat_id, file_path, caption, parse_mode, reply_to_message_id);
    }

    /// Send chat action indicator (e.g. `"typing"`).
    pub fn sendChatAction(self: *Client, chat_id: i64, action: []const u8) !void {
        const req_body = try serializeSendChatActionBody(self.allocator, chat_id, action);
        defer self.allocator.free(req_body);

        const resp_body = try self.postJson("sendChatAction", req_body);
        defer self.allocator.free(resp_body);

        const meta = inspectApiEnvelope(self.allocator, resp_body);
        if (!meta.ok) return ApiError.TelegramApiError;
    }

    /// Resolve a Telegram `file_id` to its remote `file_path` (caller owns returned slice).
    pub fn getFile(self: *Client, file_id: []const u8) ![]u8 {
        const req_body = try serializeGetFileBody(self.allocator, file_id);
        defer self.allocator.free(req_body);

        const resp_body = try self.postJson("getFile", req_body);
        defer self.allocator.free(resp_body);

        const meta = inspectApiEnvelope(self.allocator, resp_body);
        if (!meta.ok) return ApiError.TelegramApiError;

        var parsed = std.json.parseFromSlice(std.json.Value, self.allocator, resp_body, .{}) catch
            return ApiError.InvalidResponse;
        defer parsed.deinit();

        if (parsed.value != .object) return ApiError.InvalidResponse;
        const result = parsed.value.object.get("result") orelse return ApiError.InvalidResponse;
        if (result != .object) return ApiError.InvalidResponse;
        const fp = jsonGetString(result.object, "file_path");
        if (fp.len == 0) return ApiError.InvalidResponse;
        return self.allocator.dupe(u8, fp);
    }

    /// Download a remote Telegram `file_path` to local `dest_path`.
    pub fn downloadFile(self: *Client, file_path: []const u8, dest_path: []const u8) !void {
        if (self.token.len == 0) return ApiError.EmptyToken;
        const url = try self.buildFileUrl(file_path);
        defer self.allocator.free(url);

        if (std.fs.path.dirname(dest_path)) |parent| {
            if (parent.len > 0) {
                try Io.Dir.cwd().createDirPath(self.io, parent);
            }
        }

        var response_buf: Io.Writer.Allocating = .init(self.allocator);
        defer response_buf.deinit();

        const res = try self.http_client.fetch(.{
            .location = .{ .url = url },
            .method = .GET,
            .response_writer = &response_buf.writer,
        });
        const status_code: u16 = @intFromEnum(res.status);
        if (status_code < 200 or status_code >= 300) {
            return ApiError.TelegramNotFound;
        }

        try Io.Dir.cwd().writeFile(self.io, .{
            .sub_path = dest_path,
            .data = response_buf.writer.buffered(),
        });
    }

    /// Register bot commands via `setMyCommands`.
    pub fn setMyCommands(self: *Client, commands: []const BotCommand) !void {
        const req_body = try serializeSetMyCommandsBody(self.allocator, commands);
        defer self.allocator.free(req_body);

        const resp_body = try self.postJson("setMyCommands", req_body);
        defer self.allocator.free(resp_body);

        const meta = inspectApiEnvelope(self.allocator, resp_body);
        if (!meta.ok) return ApiError.TelegramApiError;
    }

    /// Clear bot command menu via `deleteMyCommands`.
    pub fn deleteMyCommands(self: *Client) !void {
        const resp_body = try self.postJson("deleteMyCommands", "{}");
        defer self.allocator.free(resp_body);

        const meta = inspectApiEnvelope(self.allocator, resp_body);
        if (!meta.ok) return ApiError.TelegramApiError;
    }

    /// Acknowledge an inline keyboard callback query via `answerCallbackQuery`.
    pub fn answerCallbackQuery(self: *Client, callback_query_id: []const u8, text: ?[]const u8) !void {
        const req_body = try serializeAnswerCallbackQueryBody(self.allocator, callback_query_id, text);
        defer self.allocator.free(req_body);

        const resp_body = try self.postJson("answerCallbackQuery", req_body);
        defer self.allocator.free(resp_body);

        const meta = inspectApiEnvelope(self.allocator, resp_body);
        if (!meta.ok) return ApiError.TelegramApiError;
    }
};

fn extractResultMessageId(allocator: Allocator, body: []const u8) !i64 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch
        return ApiError.InvalidResponse;
    defer parsed.deinit();
    if (parsed.value != .object) return ApiError.InvalidResponse;
    const result = parsed.value.object.get("result") orelse return ApiError.InvalidResponse;
    if (result != .object) return ApiError.InvalidResponse;
    return jsonGetInt(result.object, "message_id") orelse ApiError.InvalidResponse;
}

// ============================================================================
// Unit Tests (zero live network required)
// ============================================================================

test "parseUpdatesResponse handles text, mention, reply, voice, photo, callback_query" {
    const alloc = std.testing.allocator;
    const sample =
        \\{
        \\  "ok": true,
        \\  "result": [
        \\    {
        \\      "update_id": 1001,
        \\      "message": {
        \\        "message_id": 42,
        \\        "date": 1797516000,
        \\        "chat": {"id": -100123456, "type": "supergroup", "title": "Dev Chat", "is_forum": true},
        \\        "message_thread_id": 7,
        \\        "from": {"id": 5001, "is_bot": false, "first_name": "Alice", "last_name": "K", "username": "alice"},
        \\        "text": "@testbot hello there",
        \\        "entities": [{"type": "mention", "offset": 0, "length": 8}],
        \\        "reply_to_message": {
        \\          "message_id": 40,
        \\          "date": 1797515900,
        \\          "from": {"id": 999, "is_bot": true, "username": "testbot"}
        \\        }
        \\      }
        \\    },
        \\    {
        \\      "update_id": 1002,
        \\      "message": {
        \\        "message_id": 43,
        \\        "date": 1797516010,
        \\        "chat": {"id": 5001, "type": "private"},
        \\        "from": {"id": 5001, "is_bot": false, "first_name": "Alice"},
        \\        "voice": {"file_id": "VOICE_FILE_ID", "mime_type": "audio/ogg", "duration": 12}
        \\      }
        \\    },
        \\    {
        \\      "update_id": 1003,
        \\      "message": {
        \\        "message_id": 44,
        \\        "date": 1797516020,
        \\        "chat": {"id": 5001, "type": "private"},
        \\        "from": {"id": 5001, "is_bot": false, "first_name": "Alice"},
        \\        "caption": "look at this",
        \\        "photo": [
        \\          {"file_id": "SMALL_PHOTO", "width": 90, "height": 90},
        \\          {"file_id": "LARGE_PHOTO", "width": 1280, "height": 720}
        \\        ]
        \\      }
        \\    },
        \\    {
        \\      "update_id": 1004,
        \\      "callback_query": {
        \\        "id": "cbq_123",
        \\        "from": {"id": 5001, "is_bot": false, "first_name": "Alice", "username": "alice"},
        \\        "data": "model:gemini",
        \\        "message": {
        \\          "message_id": 45,
        \\          "chat": {"id": 5001, "type": "private"}
        \\        }
        \\      }
        \\    }
        \\  ]
        \\}
    ;

    var res = try parseUpdatesResponse(alloc, sample);
    defer res.deinit();

    try std.testing.expectEqual(@as(usize, 4), res.updates.len);

    // Update 1: mention + reply in supergroup forum
    const upd1 = res.updates[0];
    try std.testing.expectEqual(@as(i64, 1001), upd1.update_id);
    const m1 = upd1.message.?;
    try std.testing.expectEqual(@as(i64, 42), m1.message_id);
    try std.testing.expectEqual(@as(i64, 7), m1.message_thread_id);
    try std.testing.expect(m1.chat.is_forum);
    try std.testing.expectEqualStrings("supergroup", m1.chat.chat_type);
    try std.testing.expectEqualStrings("alice", m1.from.?.username);
    try std.testing.expectEqual(@as(usize, 1), m1.entities.len);
    try std.testing.expectEqualStrings("mention", m1.entities[0].entity_type);
    try std.testing.expectEqual(@as(i64, 40), m1.reply_to_message.?.message_id);
    try std.testing.expectEqual(@as(i64, 999), m1.reply_to_message.?.from_id);

    // Update 2: voice message
    const m2 = res.updates[1].message.?;
    try std.testing.expectEqualStrings("VOICE_FILE_ID", m2.voice.?.file_id);
    try std.testing.expectEqual(@as(u32, 12), m2.voice.?.duration_sec);
    try std.testing.expectEqualStrings("voice", m2.messageKind());

    // Update 3: photo picks largest PhotoSize
    const m3 = res.updates[2].message.?;
    try std.testing.expectEqualStrings("LARGE_PHOTO", m3.photo_file_id);
    try std.testing.expectEqualStrings("look at this", m3.effectiveText());
    try std.testing.expectEqualStrings("photo", m3.messageKind());

    // Update 4: callback_query
    const cq = res.updates[3].callback_query.?;
    try std.testing.expectEqualStrings("cbq_123", cq.id);
    try std.testing.expectEqualStrings("model:gemini", cq.data);
    try std.testing.expectEqual(@as(i64, 45), cq.message_id);
    try std.testing.expectEqual(@as(i64, 5001), cq.chat_id);
}

test "MultipartBuilder produces valid RFC 7578 multipart body" {
    const alloc = std.testing.allocator;
    var mb = MultipartBuilder.init(alloc, "TestBoundary123");
    defer mb.deinit();

    try mb.addIntField("chat_id", -10042);
    try mb.addField("caption", "Chart");
    try mb.addFile("photo", "chart.png", "image/png", "PNG_BYTES");

    const body = try mb.finish();
    const ct = try mb.contentTypeAlloc();
    defer alloc.free(ct);

    try std.testing.expectEqualStrings("multipart/form-data; boundary=TestBoundary123", ct);
    try std.testing.expect(std.mem.indexOf(u8, body, "--TestBoundary123\r\nContent-Disposition: form-data; name=\"chat_id\"\r\n\r\n-10042\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "name=\"photo\"; filename=\"chart.png\"\r\nContent-Type: image/png\r\n\r\nPNG_BYTES\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, body, "--TestBoundary123--\r\n"));
}

test "JSON request serializers and 429 retry_after inspection" {
    const alloc = std.testing.allocator;

    const send_json = try serializeSendMessageBody(
        alloc,
        12345,
        "<b>Hi</b>",
        "HTML",
        99,
        true,
        "{\"inline_keyboard\":[[{\"text\":\"OK\",\"callback_data\":\"ok\"}]]}",
    );
    defer alloc.free(send_json);

    // Ensure output is valid JSON with expected fields
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, send_json, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 12345), parsed.value.object.get("chat_id").?.integer);
    try std.testing.expectEqualStrings("HTML", parsed.value.object.get("parse_mode").?.string);
    try std.testing.expect(parsed.value.object.get("disable_notification").?.bool);
    try std.testing.expectEqual(@as(i64, 99), parsed.value.object.get("reply_parameters").?.object.get("message_id").?.integer);
    try std.testing.expect(parsed.value.object.get("reply_markup").?.object.get("inline_keyboard") != null);

    // Bot API 10.5 sendMessageDraft
    const draft_json = try serializeSendMessageDraftBody(alloc, 12345, 7, "Thinking...", "HTML");
    defer alloc.free(draft_json);
    var parsed_draft = try std.json.parseFromSlice(std.json.Value, alloc, draft_json, .{});
    defer parsed_draft.deinit();
    try std.testing.expectEqual(@as(i64, 7), parsed_draft.value.object.get("draft_id").?.integer);
    try std.testing.expectEqualStrings("Thinking...", parsed_draft.value.object.get("text").?.string);

    // 429 retry_after & envelope errors
    const err_429 = "{\"ok\":false,\"error_code\":429,\"description\":\"Too Many Requests: retry after 17\",\"parameters\":{\"retry_after\":17}}";
    try std.testing.expectEqual(@as(?u32, 17), parseRetryAfter(alloc, err_429));
    const meta_429 = inspectApiEnvelope(alloc, err_429);
    try std.testing.expect(!meta_429.ok);
    try std.testing.expectEqual(@as(?u32, 17), meta_429.retry_after_sec);

    const err_nm = "{\"ok\":false,\"error_code\":400,\"description\":\"Bad Request: message is not modified\"}";
    try std.testing.expect(inspectApiEnvelope(alloc, err_nm).is_not_modified);

    const err_html = "{\"ok\":false,\"error_code\":400,\"description\":\"Bad Request: can't parse entities\"}";
    try std.testing.expect(inspectApiEnvelope(alloc, err_html).is_html_parse_error);

    // Verify all remaining serializers produce valid JSON
    const upd_json = try serializeGetUpdatesBody(alloc, 42, 30);
    defer alloc.free(upd_json);
    try std.testing.expect(std.mem.indexOf(u8, upd_json, "\"offset\":42") != null);

    const edit_json = try serializeEditMessageTextBody(alloc, 123, 456, "new text", "HTML", null);
    defer alloc.free(edit_json);
    try std.testing.expect(std.mem.indexOf(u8, edit_json, "\"message_id\":456") != null);

    const del_json = try serializeDeleteMessageBody(alloc, 123, 456);
    defer alloc.free(del_json);
    try std.testing.expect(std.mem.indexOf(u8, del_json, "\"message_id\":456") != null);

    const act_json = try serializeSendChatActionBody(alloc, 123, "typing");
    defer alloc.free(act_json);
    try std.testing.expect(std.mem.indexOf(u8, act_json, "\"action\":\"typing\"") != null);

    const gf_json = try serializeGetFileBody(alloc, "FILE123");
    defer alloc.free(gf_json);
    try std.testing.expect(std.mem.indexOf(u8, gf_json, "\"file_id\":\"FILE123\"") != null);

    const cmds_json = try serializeSetMyCommandsBody(alloc, &.{
        .{ .command = "ask", .description = "Private ask" },
        .{ .command = "tldr", .description = "Chat summary" },
    });
    defer alloc.free(cmds_json);
    try std.testing.expect(std.mem.indexOf(u8, cmds_json, "\"command\":\"ask\"") != null);

    const cbq_json = try serializeAnswerCallbackQueryBody(alloc, "cb1", "Done");
    defer alloc.free(cbq_json);
    try std.testing.expect(std.mem.indexOf(u8, cbq_json, "\"callback_query_id\":\"cb1\"") != null);
}

test "Client init/deinit and compile-time method verification" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var client = try Client.init(alloc, io, "", "http://127.0.0.1:1/");
    defer client.deinit();

    // Empty token fails immediately without touching the network
    try std.testing.expectError(ApiError.EmptyToken, client.getMe());
    try std.testing.expectError(ApiError.EmptyToken, client.sendChatAction(1, "typing"));
    try std.testing.expectError(ApiError.EmptyToken, client.sendMessageDraft(1, 1, "hi", "HTML"));
    try std.testing.expectError(ApiError.EmptyToken, client.deleteMessage(1, 2));
    try std.testing.expectError(ApiError.EmptyToken, client.editMessageText(1, 2, "x", "HTML", null));
    try std.testing.expectError(ApiError.EmptyToken, client.setMyCommands(&.{}));
    try std.testing.expectError(ApiError.EmptyToken, client.deleteMyCommands());
    try std.testing.expectError(ApiError.EmptyToken, client.answerCallbackQuery("cb", null));
    try std.testing.expectError(ApiError.EmptyToken, client.getFile("fid"));
    try std.testing.expectError(ApiError.EmptyToken, client.downloadFile("a/b", "/tmp/unused"));
    _ = &Client.getUpdates;
    _ = &Client.sendMessage;
    _ = &Client.sendPhotoMultipart;
    _ = &Client.sendDocumentMultipart;
}
