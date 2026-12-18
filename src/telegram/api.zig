const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Apply kernel-level read/write timeouts (and TCP_USER_TIMEOUT on Linux) to a socket so
/// half-open VPN/TUN connections can never wedge a long-polling or API thread indefinitely.
fn setSocketTimeouts(fd: std.posix.fd_t, recv_sec: u32, send_sec: u32, is_tcp: bool) void {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
    const rcv_tv = std.posix.timeval{ .sec = @intCast(recv_sec), .usec = 0 };
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&rcv_tv)) catch {};
    const snd_tv = std.posix.timeval{ .sec = @intCast(send_sec), .usec = 0 };
    std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&snd_tv)) catch {};
    if (is_tcp) {
        const one: c_int = 1;
        std.posix.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.KEEPALIVE, std.mem.asBytes(&one)) catch {};
        if (builtin.os.tag == .linux) {
            const user_timeout_ms: u32 = 20_000;
            std.posix.setsockopt(fd, std.posix.IPPROTO.TCP, std.os.linux.TCP.USER_TIMEOUT, std.mem.asBytes(&user_timeout_ms)) catch {};
        }
    }
}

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
    from_name: []const u8 = "",
    text: []const u8 = "",
    caption: []const u8 = "",
    photo_file_id: []const u8 = "",
    voice: ?TgAudioAttachment = null,
    video_note: ?TgAudioAttachment = null,
    audio: ?TgAudioAttachment = null,
    document: ?TgDocumentAttachment = null,
    sticker_emoji: []const u8 = "",
    has_voice: bool = false,
    has_video_note: bool = false,
    date: i64 = 0,

    pub fn effectiveText(self: TgReplyInfo) []const u8 {
        if (self.text.len > 0) return self.text;
        if (self.caption.len > 0) return self.caption;
        if (self.sticker_emoji.len > 0) return self.sticker_emoji;
        return "";
    }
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

/// Bot API 10.5 `sendMessageDraft` payload serializer (plain/HTML fallback).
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

/// Bot API 10.1 `sendRichMessage` JSON body serializer.
pub fn serializeSendRichMessageBody(
    allocator: Allocator,
    chat_id: i64,
    thread_id: i64,
    markdown: []const u8,
    reply_to_message_id: ?i64,
    disable_notification: bool,
) SerializeError![]u8 {
    var aw: Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("chat_id");
    try jw.write(chat_id);
    if (thread_id != 0) {
        try jw.objectField("message_thread_id");
        try jw.write(thread_id);
    }
    try jw.objectField("rich_message");
    try jw.beginObject();
    try jw.objectField("markdown");
    try jw.write(markdown);
    try jw.endObject();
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
    try jw.endObject();
    return aw.toOwnedSlice();
}

/// Bot API 10.1 `editMessageText` with `rich_message` payload serializer.
pub fn serializeEditMessageRichBody(
    allocator: Allocator,
    chat_id: i64,
    message_id: i64,
    markdown: []const u8,
) SerializeError![]u8 {
    var aw: Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("chat_id");
    try jw.write(chat_id);
    try jw.objectField("message_id");
    try jw.write(message_id);
    try jw.objectField("rich_message");
    try jw.beginObject();
    try jw.objectField("markdown");
    try jw.write(markdown);
    try jw.endObject();
    try jw.endObject();
    return aw.toOwnedSlice();
}

/// Bot API 10.5 `sendRichMessageDraft` (Markdown mode) payload serializer.
pub fn serializeSendRichMessageDraftMarkdownBody(
    allocator: Allocator,
    chat_id: i64,
    thread_id: i64,
    draft_id: i64,
    markdown: []const u8,
    can_stop: bool,
) SerializeError![]u8 {
    var aw: Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("chat_id");
    try jw.write(chat_id);
    if (thread_id != 0) {
        try jw.objectField("message_thread_id");
        try jw.write(thread_id);
    }
    try jw.objectField("draft_id");
    try jw.write(draft_id);
    try jw.objectField("rich_message");
    try jw.beginObject();
    try jw.objectField("markdown");
    try jw.write(markdown);
    try jw.endObject();
    if (can_stop) {
        try jw.objectField("can_stop");
        try jw.write(true);
    }
    try jw.endObject();
    return aw.toOwnedSlice();
}

/// Bot API 10.5 `sendRichMessageDraft` (native thinking + optional collapsed details blocks) serializer.
pub fn serializeSendRichMessageDraftBlocksBody(
    allocator: Allocator,
    chat_id: i64,
    thread_id: i64,
    draft_id: i64,
    details_summary: ?[]const u8,
    details_lines: []const []const u8,
    thinking_text: []const u8,
    can_stop: bool,
) SerializeError![]u8 {
    var aw: Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("chat_id");
    try jw.write(chat_id);
    if (thread_id != 0) {
        try jw.objectField("message_thread_id");
        try jw.write(thread_id);
    }
    try jw.objectField("draft_id");
    try jw.write(draft_id);
    try jw.objectField("rich_message");
    try jw.beginObject();
    try jw.objectField("blocks");
    try jw.beginArray();

    if (details_summary) |sum| {
        if (details_lines.len > 0) {
            try jw.beginObject();
            try jw.objectField("type");
            try jw.write("details");
            try jw.objectField("summary");
            try jw.write(sum);
            try jw.objectField("blocks");
            try jw.beginArray();
            for (details_lines) |line| {
                try jw.beginObject();
                try jw.objectField("type");
                try jw.write("paragraph");
                try jw.objectField("text");
                try jw.write(line);
                try jw.endObject();
            }
            try jw.endArray();
            try jw.objectField("is_open");
            try jw.write(false);
            try jw.endObject();
        }
    }

    if (thinking_text.len > 0) {
        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("thinking");
        try jw.objectField("text");
        try jw.write(thinking_text);
        try jw.endObject();
    }

    try jw.endArray();
    try jw.endObject();
    if (can_stop) {
        try jw.objectField("can_stop");
        try jw.write(true);
    }
    try jw.endObject();
    return aw.toOwnedSlice();
}

pub const RichMediaAttachment = struct {
    id: []const u8,
    path: []const u8,
};

pub const WidgetParams = struct {
    html: []const u8,
    width: u32 = 0,
    height: u32 = 0,
    allow_queries: bool = false,
    caption: []const u8 = "",
    public_data: []const u8 = "",
    chat_data: []const u8 = "",
};

/// Bot API 10.4 `sendWidget` JSON body serializer.
pub fn serializeSendWidgetBody(
    allocator: Allocator,
    chat_id: i64,
    thread_id: i64,
    widget: WidgetParams,
    reply_to_message_id: ?i64,
) SerializeError![]u8 {
    var aw: Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    var jw: std.json.Stringify = .{ .writer = &aw.writer };
    try jw.beginObject();
    try jw.objectField("chat_id");
    try jw.write(chat_id);
    if (thread_id != 0) {
        try jw.objectField("message_thread_id");
        try jw.write(thread_id);
    }
    try jw.objectField("html");
    try jw.write(widget.html);
    if (widget.width > 0) {
        try jw.objectField("width");
        try jw.write(widget.width);
    }
    if (widget.height > 0) {
        try jw.objectField("height");
        try jw.write(widget.height);
    }
    if (widget.public_data.len > 0) {
        try jw.objectField("public_data");
        try jw.write(widget.public_data);
    }
    if (widget.chat_data.len > 0) {
        try jw.objectField("chat_data");
        try jw.write(widget.chat_data);
    }
    if (widget.caption.len > 0) {
        try jw.objectField("caption");
        try jw.write(widget.caption);
    }
    if (widget.allow_queries) {
        try jw.objectField("allow_queries");
        try jw.write(true);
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

fn parsePhotoFileId(arena: Allocator, obj: std.json.ObjectMap) Allocator.Error![]const u8 {
    if (obj.get("photo")) |photo_val| {
        if (photo_val == .array and photo_val.array.items.len > 0) {
            const last = photo_val.array.items[photo_val.array.items.len - 1];
            if (last == .object) {
                return try arena.dupe(u8, jsonGetString(last.object, "file_id"));
            }
        }
    }
    return "";
}

fn parseVoiceAttachment(arena: Allocator, obj: std.json.ObjectMap) Allocator.Error!?TgAudioAttachment {
    if (obj.get("voice")) |v_val| {
        if (v_val == .object) {
            const dur = jsonGetInt(v_val.object, "duration") orelse 0;
            return .{
                .file_id = try arena.dupe(u8, jsonGetString(v_val.object, "file_id")),
                .mime_type = try arena.dupe(u8, jsonGetString(v_val.object, "mime_type")),
                .duration_sec = if (dur >= 0) @intCast(dur) else 0,
            };
        }
    }
    return null;
}

fn parseVideoNoteAttachment(arena: Allocator, obj: std.json.ObjectMap) Allocator.Error!?TgAudioAttachment {
    if (obj.get("video_note")) |vn_val| {
        if (vn_val == .object) {
            const dur = jsonGetInt(vn_val.object, "duration") orelse 0;
            return .{
                .file_id = try arena.dupe(u8, jsonGetString(vn_val.object, "file_id")),
                .mime_type = "video/mp4",
                .duration_sec = if (dur >= 0) @intCast(dur) else 0,
            };
        }
    }
    return null;
}

fn parseAudioAttachment(arena: Allocator, obj: std.json.ObjectMap) Allocator.Error!?TgAudioAttachment {
    if (obj.get("audio")) |a_val| {
        if (a_val == .object) {
            const dur = jsonGetInt(a_val.object, "duration") orelse 0;
            return .{
                .file_id = try arena.dupe(u8, jsonGetString(a_val.object, "file_id")),
                .mime_type = try arena.dupe(u8, jsonGetString(a_val.object, "mime_type")),
                .file_name = try arena.dupe(u8, jsonGetString(a_val.object, "file_name")),
                .duration_sec = if (dur >= 0) @intCast(dur) else 0,
            };
        }
    }
    return null;
}

fn parseDocumentAttachment(arena: Allocator, obj: std.json.ObjectMap) Allocator.Error!?TgDocumentAttachment {
    if (obj.get("document")) |d_val| {
        if (d_val == .object) {
            return .{
                .file_id = try arena.dupe(u8, jsonGetString(d_val.object, "file_id")),
                .mime_type = try arena.dupe(u8, jsonGetString(d_val.object, "mime_type")),
                .file_name = try arena.dupe(u8, jsonGetString(d_val.object, "file_name")),
            };
        }
    }
    return null;
}

fn parseStickerEmoji(arena: Allocator, obj: std.json.ObjectMap) Allocator.Error![]const u8 {
    if (obj.get("sticker")) |s_val| {
        if (s_val == .object) {
            return try arena.dupe(u8, jsonGetString(s_val.object, "emoji"));
        }
    }
    return "";
}

fn formatUserDisplayName(arena: Allocator, u: TgUser) Allocator.Error![]const u8 {
    if (u.first_name.len > 0 and u.last_name.len > 0) {
        return std.fmt.allocPrint(arena, "{s} {s}", .{ u.first_name, u.last_name });
    }
    if (u.first_name.len > 0) return arena.dupe(u8, u.first_name);
    if (u.username.len > 0) return arena.dupe(u8, u.username);
    return "";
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
            const r_voice = try parseVoiceAttachment(arena, ro);
            const r_video_note = try parseVideoNoteAttachment(arena, ro);
            var rinfo: TgReplyInfo = .{
                .message_id = jsonGetInt(ro, "message_id") orelse 0,
                .text = try arena.dupe(u8, jsonGetString(ro, "text")),
                .caption = try arena.dupe(u8, jsonGetString(ro, "caption")),
                .photo_file_id = try parsePhotoFileId(arena, ro),
                .voice = r_voice,
                .video_note = r_video_note,
                .audio = try parseAudioAttachment(arena, ro),
                .document = try parseDocumentAttachment(arena, ro),
                .sticker_emoji = try parseStickerEmoji(arena, ro),
                .has_voice = r_voice != null,
                .has_video_note = r_video_note != null,
                .date = jsonGetInt(ro, "date") orelse 0,
            };
            if (ro.get("from")) |rf| {
                if (rf == .object) {
                    const ru = try parseUserObj(arena, rf.object);
                    rinfo.from_id = ru.id;
                    rinfo.from_is_bot = ru.is_bot;
                    rinfo.from_username = ru.username;
                    rinfo.from_name = try formatUserDisplayName(arena, ru);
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

    // Photo, voice, video_note, audio, document, sticker, poll
    msg.photo_file_id = try parsePhotoFileId(arena, obj);
    msg.voice = try parseVoiceAttachment(arena, obj);
    msg.video_note = try parseVideoNoteAttachment(arena, obj);
    msg.audio = try parseAudioAttachment(arena, obj);
    msg.document = try parseDocumentAttachment(arena, obj);
    msg.sticker_emoji = try parseStickerEmoji(arena, obj);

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
// Unix Domain Socket Dual-Transport Helpers (receiver_socket)
// ============================================================================

pub const UdsHttpResponse = struct {
    status_code: u16,
    body: []u8,

    pub fn deinit(self: *UdsHttpResponse, allocator: Allocator) void {
        allocator.free(self.body);
        self.body = &.{};
    }
};

fn urlEncodeAppend(allocator: Allocator, out: *std.ArrayList(u8), input: []const u8) Allocator.Error!void {
    const hex = "0123456789ABCDEF";
    for (input) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') {
            try out.append(allocator, c);
        } else {
            try out.append(allocator, '%');
            try out.append(allocator, hex[c >> 4]);
            try out.append(allocator, hex[c & 0x0F]);
        }
    }
}

/// Convert a top-level JSON object payload into `application/x-www-form-urlencoded`
/// for the dual-transport Unix socket gateway (`request.form()`).
/// Strings are encoded raw, numbers/booleans are stringified, and nested objects/arrays
/// are serialized as compact JSON string values before URL-encoding.
pub fn jsonObjectToFormUrlEncoded(allocator: Allocator, json_body: []const u8) ![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, json_body, .{}) catch
        return ApiError.InvalidResponse;
    defer parsed.deinit();

    if (parsed.value != .object) return ApiError.InvalidResponse;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var first = true;
    var it = parsed.value.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* == .null) continue;

        if (!first) try out.append(allocator, '&');
        first = false;

        try urlEncodeAppend(allocator, &out, entry.key_ptr.*);
        try out.append(allocator, '=');

        switch (entry.value_ptr.*) {
            .null => unreachable,
            .string => |s| try urlEncodeAppend(allocator, &out, s),
            .bool => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
            .integer => |n| {
                var buf: [32]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable;
                try out.appendSlice(allocator, s);
            },
            .float => |f| {
                var buf: [64]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "{d}", .{f}) catch unreachable;
                try urlEncodeAppend(allocator, &out, s);
            },
            .number_string => |s| try urlEncodeAppend(allocator, &out, s),
            .object, .array => {
                const nested_json = try std.json.Stringify.valueAlloc(
                    allocator,
                    entry.value_ptr.*,
                    .{ .whitespace = .minified },
                );
                defer allocator.free(nested_json);
                try urlEncodeAppend(allocator, &out, nested_json);
            },
        }
    }

    return out.toOwnedSlice(allocator);
}

fn readChunkedBody(
    allocator: Allocator,
    r: *Io.Reader,
    max_bytes: usize,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    while (true) {
        const size_line_raw = (try r.takeDelimiter('\n')) orelse return ApiError.InvalidResponse;
        const size_line_cr = std.mem.trimEnd(u8, size_line_raw, "\r");
        const semi = std.mem.indexOfScalar(u8, size_line_cr, ';') orelse size_line_cr.len;
        const hex_str = std.mem.trim(u8, size_line_cr[0..semi], " \t");
        const chunk_size = std.fmt.parseInt(usize, hex_str, 16) catch return ApiError.InvalidResponse;

        if (chunk_size == 0) {
            // Drain optional trailer headers until empty line
            while (true) {
                const trailer_raw = (r.takeDelimiter('\n') catch null) orelse break;
                const trailer = std.mem.trimEnd(u8, trailer_raw, "\r");
                if (trailer.len == 0) break;
            }
            break;
        }

        if (out.items.len + chunk_size > max_bytes) return ApiError.FileTooLarge;
        const old_len = out.items.len;
        try out.resize(allocator, old_len + chunk_size);
        try r.readSliceAll(out.items[old_len .. old_len + chunk_size]);

        // Consume trailing CRLF after chunk payload
        _ = (try r.takeDelimiter('\n')) orelse return ApiError.InvalidResponse;
    }

    return out.toOwnedSlice(allocator);
}

fn udsHttpRequest(
    allocator: Allocator,
    io: Io,
    sock_path: []const u8,
    http_method: []const u8,
    target: []const u8,
    content_type: ?[]const u8,
    payload: []const u8,
    max_resp_bytes: usize,
    recv_timeout_sec: u32,
) !UdsHttpResponse {
    const addr = try Io.net.UnixAddress.init(sock_path);
    const stream = try addr.connect(io);
    defer stream.close(io);
    setSocketTimeouts(stream.socket.handle, recv_timeout_sec, 15, false);

    var write_buf: [4096]u8 = undefined;
    var s_writer = stream.writer(io, &write_buf);
    const w = &s_writer.interface;

    if (content_type) |ct| {
        try w.print(
            "{s} {s} HTTP/1.1\r\nHost: localhost\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
            .{ http_method, target, ct, payload.len },
        );
        if (payload.len > 0) {
            try w.writeAll(payload);
        }
    } else {
        try w.print(
            "{s} {s} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
            .{ http_method, target },
        );
    }
    try w.flush();

    var read_buf: [8192]u8 = undefined;
    var s_reader = stream.reader(io, &read_buf);
    const r = &s_reader.interface;

    const status_line_raw = (try r.takeDelimiter('\n')) orelse return ApiError.InvalidResponse;
    const status_line = std.mem.trimEnd(u8, status_line_raw, "\r");
    var sit = std.mem.tokenizeScalar(u8, status_line, ' ');
    _ = sit.next() orelse return ApiError.InvalidResponse;
    const code_str = sit.next() orelse return ApiError.InvalidResponse;
    const status_code = std.fmt.parseInt(u16, code_str, 10) catch return ApiError.InvalidResponse;

    var content_length: ?usize = null;
    var is_chunked = false;
    while (true) {
        const line_raw = (try r.takeDelimiter('\n')) orelse break;
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len == 0) break;

        if (std.mem.indexOfScalar(u8, line, ':')) |colon| {
            const name = std.mem.trim(u8, line[0..colon], " \t");
            const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "Content-Length")) {
                content_length = std.fmt.parseInt(usize, val, 10) catch return ApiError.InvalidResponse;
            } else if (std.ascii.eqlIgnoreCase(name, "Transfer-Encoding")) {
                if (containsIgnoreCase(val, "chunked")) {
                    is_chunked = true;
                }
            }
        }
    }

    const resp_body: []u8 = if (is_chunked)
        try readChunkedBody(allocator, r, max_resp_bytes)
    else if (content_length) |clen| blk: {
        if (clen > max_resp_bytes) return ApiError.FileTooLarge;
        const buf = try allocator.alloc(u8, clen);
        errdefer allocator.free(buf);
        if (clen > 0) try r.readSliceAll(buf);
        break :blk buf;
    } else try r.allocRemaining(allocator, .limited(max_resp_bytes));

    return .{
        .status_code = status_code,
        .body = resp_body,
    };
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
    receiver_socket: []u8,
    max_retries: u8 = 3,

    pub fn init(allocator: Allocator, io: Io, token: []const u8, api_base: []const u8) !Client {
        return initWithReceiverSocket(allocator, io, token, api_base, "");
    }

    pub fn initWithReceiverSocket(
        allocator: Allocator,
        io: Io,
        token: []const u8,
        api_base: []const u8,
        receiver_socket: []const u8,
    ) !Client {
        const clean_base = std.mem.trimEnd(
            u8,
            if (api_base.len > 0) api_base else default_api_base,
            "/",
        );
        const owned_token = try allocator.dupe(u8, token);
        errdefer allocator.free(owned_token);
        const owned_base = try allocator.dupe(u8, clean_base);
        errdefer allocator.free(owned_base);
        const owned_sock = try allocator.dupe(u8, std.mem.trim(u8, receiver_socket, " \t\r\n"));
        errdefer allocator.free(owned_sock);

        return .{
            .allocator = allocator,
            .io = io,
            .http_client = .{
                .allocator = allocator,
                .io = io,
            },
            .token = owned_token,
            .api_base = owned_base,
            .receiver_socket = owned_sock,
        };
    }

    pub fn setReceiverSocket(self: *Client, path: []const u8) Allocator.Error!void {
        const dup = try self.allocator.dupe(u8, std.mem.trim(u8, path, " \t\r\n"));
        self.allocator.free(self.receiver_socket);
        self.receiver_socket = dup;
    }

    pub fn deinit(self: *Client) void {
        self.http_client.deinit();
        self.allocator.free(self.token);
        self.allocator.free(self.api_base);
        self.allocator.free(self.receiver_socket);
        self.* = undefined;
    }

    fn buildEndpointUrl(self: *const Client, method: []const u8) Allocator.Error![]u8 {
        return std.fmt.allocPrint(self.allocator, "{s}/bot{s}/{s}", .{ self.api_base, self.token, method });
    }

    fn buildFileUrl(self: *const Client, file_path: []const u8) Allocator.Error![]u8 {
        const clean_path = std.mem.trimStart(u8, file_path, "/");
        return std.fmt.allocPrint(self.allocator, "{s}/file/bot{s}/{s}", .{ self.api_base, self.token, clean_path });
    }

    fn fetchWithTimeout(
        self: *Client,
        http_method: std.http.Method,
        url: []const u8,
        content_type: ?[]const u8,
        payload: ?[]const u8,
        recv_sec: u32,
        send_sec: u32,
        response_writer: *Io.Writer,
    ) !std.http.Status {
        const uri = try std.Uri.parse(url);
        var req = try self.http_client.request(http_method, uri, .{
            .keep_alive = false,
            .headers = .{
                .content_type = if (content_type) |ct| .{ .override = ct } else .default,
            },
        });
        defer req.deinit();

        if (req.connection) |conn| {
            setSocketTimeouts(conn.stream_reader.stream.socket.handle, recv_sec, send_sec, true);
        }

        if (payload) |body_bytes| {
            req.transfer_encoding = .{ .content_length = body_bytes.len };
            var body = try req.sendBodyUnflushed(&.{});
            try body.writer.writeAll(body_bytes);
            try body.end();
            try req.connection.?.flush();
        } else {
            try req.sendBodiless();
        }

        const redirect_buf = try self.allocator.alloc(u8, 8 * 1024);
        defer self.allocator.free(redirect_buf);

        var response = try req.receiveHead(redirect_buf);

        const decompress_buf: []u8 = switch (response.head.content_encoding) {
            .identity => &.{},
            .zstd => try self.allocator.alloc(u8, std.compress.zstd.default_window_len),
            .deflate, .gzip => try self.allocator.alloc(u8, std.compress.flate.max_window_len),
            .compress => return error.UnsupportedCompressionMethod,
        };
        defer if (decompress_buf.len > 0) self.allocator.free(decompress_buf);

        var transfer_buf: [64]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        const reader = response.readerDecompressing(&transfer_buf, &decompress, decompress_buf);

        _ = reader.streamRemaining(response_writer) catch |err| switch (err) {
            error.ReadFailed => return response.bodyErr().?,
            else => |e| return e,
        };

        return response.head.status;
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

        const is_get_updates = std.mem.eql(u8, method, "getUpdates");
        const recv_sec: u32 = if (is_get_updates) 40 else 25;
        const max_attempts: u8 = if (is_get_updates) 0 else self.max_retries;

        var attempt: u8 = 0;
        while (true) {
            var response_buf: Io.Writer.Allocating = .init(self.allocator);
            errdefer response_buf.deinit();

            const fetch_res = self.fetchWithTimeout(
                .POST,
                url,
                content_type,
                payload,
                recv_sec,
                15,
                &response_buf.writer,
            );

            if (fetch_res) |status| {
                const body = try response_buf.toOwnedSlice();
                const status_code: u16 = @intFromEnum(status);

                if (status_code == 429) {
                    const retry_sec = parseRetryAfter(self.allocator, body) orelse (@as(u32, 1) << @min(attempt, 4));
                    self.allocator.free(body);
                    if (attempt >= max_attempts) return ApiError.TelegramRateLimited;
                    attempt += 1;
                    self.io.sleep(Io.Duration.fromSeconds(@intCast(retry_sec)), .awake) catch {};
                    continue;
                }

                if (status_code >= 500 and status_code < 600 and attempt < max_attempts) {
                    self.allocator.free(body);
                    const wait_sec: i64 = @as(i64, 1) << @min(attempt, 4);
                    attempt += 1;
                    self.io.sleep(Io.Duration.fromSeconds(wait_sec), .awake) catch {};
                    continue;
                }

                return body;
            } else |err| {
                response_buf.deinit();
                if (attempt >= max_attempts) return err;
                const wait_sec: i64 = @as(i64, 1) << @min(attempt, 4);
                attempt += 1;
                self.io.sleep(Io.Duration.fromSeconds(wait_sec), .awake) catch {};
            }
        }
    }

    /// Attempt `POST /call/<method>` over the configured `receiver_socket` Unix domain socket.
    /// Returns:
    /// - owned JSON response body on 200 (or Telegram API error envelope),
    /// - `null` when HTTP 421 is returned or when a non-`getUpdates` request cannot reach the socket
    ///   (signalling the caller to fall back to the official Telegram Bot API),
    /// - error when `getUpdates` fails to reach the Unix socket (so we NEVER race with the gateway
    ///   by falling back to official `getUpdates`).
    pub fn tryPostUnixSocket(
        self: *Client,
        method: []const u8,
        content_type: []const u8,
        payload: []const u8,
    ) !?[]u8 {
        if (self.receiver_socket.len == 0) return null;

        const is_get_updates = std.mem.eql(u8, method, "getUpdates");
        const target = try std.fmt.allocPrint(self.allocator, "/call/{s}", .{method});
        defer self.allocator.free(target);

        var attempt: u8 = 0;
        while (true) {
            if (udsHttpRequest(
                self.allocator,
                self.io,
                self.receiver_socket,
                "POST",
                target,
                content_type,
                payload,
                16 * 1024 * 1024,
                if (is_get_updates) 45 else 25,
            )) |resp| {
                if (resp.status_code == 421) {
                    self.allocator.free(resp.body);
                    return null;
                }

                if (resp.status_code == 429) {
                    const retry_sec = parseRetryAfter(self.allocator, resp.body) orelse (@as(u32, 1) << @min(attempt, 4));
                    self.allocator.free(resp.body);
                    if (attempt >= self.max_retries) return ApiError.TelegramRateLimited;
                    attempt += 1;
                    self.io.sleep(Io.Duration.fromSeconds(@intCast(retry_sec)), .awake) catch {};
                    continue;
                }

                if (resp.status_code >= 500 and resp.status_code < 600 and attempt < self.max_retries) {
                    self.allocator.free(resp.body);
                    const wait_sec: i64 = @as(i64, 1) << @min(attempt, 4);
                    attempt += 1;
                    self.io.sleep(Io.Duration.fromSeconds(wait_sec), .awake) catch {};
                    continue;
                }

                return resp.body;
            } else |err| {
                if (!is_get_updates) return null;
                if (attempt >= self.max_retries) return err;
                const wait_sec: i64 = @as(i64, 1) << @min(attempt, 4);
                attempt += 1;
                self.io.sleep(Io.Duration.fromSeconds(wait_sec), .awake) catch {};
            }
        }
    }

    fn postJson(self: *Client, method: []const u8, json_body: []const u8) ![]u8 {
        if (self.receiver_socket.len > 0) {
            const form_body = try jsonObjectToFormUrlEncoded(self.allocator, json_body);
            defer self.allocator.free(form_body);
            if (try self.tryPostUnixSocket(method, "application/x-www-form-urlencoded", form_body)) |resp| {
                return resp;
            }
        }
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

    /// Bot API 10.5 streaming draft update (`sendMessageDraft`, plain/HTML fallback).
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

    /// Bot API 10.1 `sendRichMessage` (native server-side Markdown, up to 32768 chars).
    pub fn sendRichMessage(
        self: *Client,
        chat_id: i64,
        thread_id: i64,
        markdown: []const u8,
        reply_to_message_id: ?i64,
        disable_notification: bool,
    ) !i64 {
        const req_body = try serializeSendRichMessageBody(
            self.allocator,
            chat_id,
            thread_id,
            markdown,
            reply_to_message_id,
            disable_notification,
        );
        defer self.allocator.free(req_body);

        const resp_body = try self.postJson("sendRichMessage", req_body);
        defer self.allocator.free(resp_body);

        const meta = inspectApiEnvelope(self.allocator, resp_body);
        if (!meta.ok) {
            std.log.warn("telegram: sendRichMessage rejected: {s}", .{resp_body[0..@min(resp_body.len, 240)]});
            return ApiError.TelegramApiError;
        }
        return extractResultMessageId(self.allocator, resp_body);
    }

    /// Bot API 10.1 `sendRichMessage` with inline attached local photos (`tg://photo?id=mN` + `attach://fN`).
    pub fn sendRichMessageWithMedia(
        self: *Client,
        chat_id: i64,
        thread_id: i64,
        markdown: []const u8,
        media: []const RichMediaAttachment,
        reply_to_message_id: ?i64,
    ) !i64 {
        var mb = MultipartBuilder.init(self.allocator, null);
        defer mb.deinit();

        try mb.addIntField("chat_id", chat_id);
        if (thread_id != 0) try mb.addIntField("message_thread_id", thread_id);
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

        // Build rich_message JSON with media descriptors
        var rm_aw: Io.Writer.Allocating = .init(self.allocator);
        defer rm_aw.deinit();
        var jw: std.json.Stringify = .{ .writer = &rm_aw.writer };
        try jw.beginObject();
        try jw.objectField("markdown");
        try jw.write(markdown);
        try jw.objectField("media");
        try jw.beginArray();
        for (media, 0..) |m, idx| {
            var field_buf: [32]u8 = undefined;
            const field_name = std.fmt.bufPrint(&field_buf, "f{d}", .{idx + 1}) catch unreachable;
            var attach_buf: [48]u8 = undefined;
            const attach_ref = std.fmt.bufPrint(&attach_buf, "attach://{s}", .{field_name}) catch unreachable;

            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(m.id);
            try jw.objectField("media");
            try jw.beginObject();
            try jw.objectField("type");
            try jw.write("photo");
            try jw.objectField("media");
            try jw.write(attach_ref);
            try jw.endObject();
            try jw.endObject();

            const file_bytes = try Io.Dir.cwd().readFileAlloc(
                self.io,
                m.path,
                self.allocator,
                .limited(10 * 1024 * 1024),
            );
            defer self.allocator.free(file_bytes);
            try mb.addFile(field_name, std.fs.path.basename(m.path), guessMimeType(m.path), file_bytes);
        }
        try jw.endArray();
        try jw.endObject();

        const rm_json = try rm_aw.toOwnedSlice();
        defer self.allocator.free(rm_json);
        try mb.addField("rich_message", rm_json);

        const body = try mb.finish();
        const ct = try mb.contentTypeAlloc();
        defer self.allocator.free(ct);

        const resp_body = blk: {
            if (self.receiver_socket.len > 0) {
                if (try self.tryPostUnixSocket("sendRichMessage", ct, body)) |resp| {
                    break :blk resp;
                }
            }
            break :blk try self.postWithRetry("sendRichMessage", ct, body);
        };
        defer self.allocator.free(resp_body);

        const meta = inspectApiEnvelope(self.allocator, resp_body);
        if (!meta.ok) {
            std.log.warn("telegram: sendRichMessage(media) rejected: {s}", .{resp_body[0..@min(resp_body.len, 240)]});
            return ApiError.TelegramApiError;
        }
        return extractResultMessageId(self.allocator, resp_body);
    }

    /// Bot API 10.1 `editMessageText` with `rich_message`.
    pub fn editMessageRich(
        self: *Client,
        chat_id: i64,
        message_id: i64,
        markdown: []const u8,
    ) !void {
        const req_body = try serializeEditMessageRichBody(self.allocator, chat_id, message_id, markdown);
        defer self.allocator.free(req_body);

        const resp_body = try self.postJson("editMessageText", req_body);
        defer self.allocator.free(resp_body);

        const meta = inspectApiEnvelope(self.allocator, resp_body);
        if (!meta.ok) {
            if (meta.is_not_modified) return;
            return ApiError.TelegramApiError;
        }
    }

    /// Bot API 10.5 `sendRichMessageDraft` (accepts pre-serialized JSON body).
    pub fn sendRichMessageDraftJson(self: *Client, req_body: []const u8) !void {
        const resp_body = try self.postJson("sendRichMessageDraft", req_body);
        defer self.allocator.free(resp_body);

        const meta = inspectApiEnvelope(self.allocator, resp_body);
        if (!meta.ok) {
            if (meta.is_not_modified) return;
            std.log.warn("telegram: sendRichMessageDraft rejected: {s}", .{resp_body[0..@min(resp_body.len, 240)]});
            return ApiError.TelegramApiError;
        }
    }

    /// Bot API 10.4 `sendWidget`.
    pub fn sendWidget(
        self: *Client,
        chat_id: i64,
        thread_id: i64,
        widget: WidgetParams,
        reply_to_message_id: ?i64,
    ) !i64 {
        const req_body = try serializeSendWidgetBody(self.allocator, chat_id, thread_id, widget, reply_to_message_id);
        defer self.allocator.free(req_body);

        const resp_body = try self.postJson("sendWidget", req_body);
        defer self.allocator.free(resp_body);

        const meta = inspectApiEnvelope(self.allocator, resp_body);
        if (!meta.ok) {
            std.log.warn("telegram: sendWidget rejected: {s}", .{resp_body[0..@min(resp_body.len, 240)]});
            return ApiError.TelegramApiError;
        }
        return extractResultMessageId(self.allocator, resp_body);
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

        const resp_body = blk: {
            if (self.receiver_socket.len > 0) {
                if (try self.tryPostUnixSocket(method, ct, body)) |resp| {
                    break :blk resp;
                }
            }
            break :blk try self.postWithRetry(method, ct, body);
        };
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
    /// When `receiver_socket` is configured, tries `GET /file/<file_path>` over Unix socket first
    /// and falls back to official Telegram Bot API on HTTP 421, non-200, or transport errors.
    pub fn downloadFile(self: *Client, file_path: []const u8, dest_path: []const u8) !void {
        const clean_path = std.mem.trimStart(u8, file_path, "/");

        if (self.receiver_socket.len > 0) {
            const target = try std.fmt.allocPrint(self.allocator, "/file/{s}", .{clean_path});
            defer self.allocator.free(target);

            if (udsHttpRequest(
                self.allocator,
                self.io,
                self.receiver_socket,
                "GET",
                target,
                null,
                "",
                64 * 1024 * 1024,
                60,
            )) |resp_val| {
                var resp = resp_val;
                defer resp.deinit(self.allocator);
                if (resp.status_code == 200) {
                    if (std.fs.path.dirname(dest_path)) |parent| {
                        if (parent.len > 0) {
                            try Io.Dir.cwd().createDirPath(self.io, parent);
                        }
                    }
                    try Io.Dir.cwd().writeFile(self.io, .{
                        .sub_path = dest_path,
                        .data = resp.body,
                    });
                    return;
                }
            } else |_| {}
        }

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

        const status = try self.fetchWithTimeout(
            .GET,
            url,
            null,
            null,
            60,
            15,
            &response_buf.writer,
        );
        const status_code: u16 = @intFromEnum(status);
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

test "receiver_socket dual-transport Unix socket: POST /call/<method>, form-urlencoded, 421 fallback, and GET /file/" {
    if (@import("builtin").os.tag == .windows) return;

    const alloc = std.testing.allocator;
    const io = std.testing.io;

    // 1. Direct unit check of jsonObjectToFormUrlEncoded (strings, ints, bools, nested object/array)
    {
        const sample_json =
            \\{"chat_id":12345,"text":"hi & bye!","disable_notification":true,"reply_parameters":{"message_id":99,"allow_sending_without_reply":true},"tags":["a","b"]}
        ;
        const form = try jsonObjectToFormUrlEncoded(alloc, sample_json);
        defer alloc.free(form);

        try std.testing.expect(std.mem.indexOf(u8, form, "chat_id=12345") != null);
        try std.testing.expect(std.mem.indexOf(u8, form, "text=hi%20%26%20bye%21") != null);
        try std.testing.expect(std.mem.indexOf(u8, form, "disable_notification=true") != null);
        try std.testing.expect(std.mem.indexOf(u8, form, "reply_parameters=%7B%22message_id%22%3A99%2C%22allow_sending_without_reply%22%3Atrue%7D") != null);
        try std.testing.expect(std.mem.indexOf(u8, form, "tags=%5B%22a%22%2C%22b%22%5D") != null);
    }

    // 2. Spin up a real temp Unix domain socket mock gateway
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const abs_dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(abs_dir);

    const sock_path = try std.fs.path.join(alloc, &.{ abs_dir, "tg-gw.sock" });
    defer alloc.free(sock_path);

    const addr = try Io.net.UnixAddress.init(sock_path);
    var net_server = try addr.listen(io, .{});
    defer {
        net_server.deinit(io);
        Io.Dir.cwd().deleteFile(io, sock_path) catch {};
    }

    const MockGateway = struct {
        io: Io,
        server: *Io.net.Server,
        stopping: std.atomic.Value(bool) = .init(false),
        mutex: Io.Mutex = .init,
        saw_send_ct_form: bool = false,
        saw_send_form_body: bool = false,

        fn serve(self: *@This()) void {
            while (!self.stopping.load(.acquire)) {
                var stream = self.server.accept(self.io) catch break;
                defer stream.close(self.io);
                if (self.stopping.load(.acquire)) break;
                self.handle(&stream) catch {};
            }
        }

        fn handle(self: *@This(), stream: *Io.net.Stream) !void {
            var rbuf: [4096]u8 = undefined;
            var sr = stream.reader(self.io, &rbuf);
            const r = &sr.interface;

            var wbuf: [4096]u8 = undefined;
            var sw = stream.writer(self.io, &wbuf);
            const w = &sw.interface;

            const req_line_raw = (try r.takeDelimiter('\n')) orelse return;
            const req_line = std.mem.trimEnd(u8, req_line_raw, "\r");
            var parts = std.mem.tokenizeScalar(u8, req_line, ' ');
            const http_method = parts.next() orelse return;
            const target = parts.next() orelse return;

            var content_length: usize = 0;
            var is_form_ct = false;
            while (true) {
                const h_raw = (try r.takeDelimiter('\n')) orelse break;
                const h = std.mem.trimEnd(u8, h_raw, "\r");
                if (h.len == 0) break;
                if (std.mem.indexOfScalar(u8, h, ':')) |colon| {
                    const name = std.mem.trim(u8, h[0..colon], " \t");
                    const val = std.mem.trim(u8, h[colon + 1 ..], " \t");
                    if (std.ascii.eqlIgnoreCase(name, "Content-Length")) {
                        content_length = std.fmt.parseInt(usize, val, 10) catch 0;
                    } else if (std.ascii.eqlIgnoreCase(name, "Content-Type")) {
                        if (containsIgnoreCase(val, "application/x-www-form-urlencoded")) {
                            is_form_ct = true;
                        }
                    }
                }
            }

            var body_buf: [2048]u8 = undefined;
            const body_len = @min(content_length, body_buf.len);
            if (body_len > 0) try r.readSliceAll(body_buf[0..body_len]);
            const body = body_buf[0..body_len];

            if (std.mem.eql(u8, http_method, "POST") and std.mem.eql(u8, target, "/call/getMe")) {
                const resp = "{\"ok\":true,\"result\":{\"id\":1,\"username\":\"gwbot\",\"first_name\":\"GW\"}}";
                try w.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ resp.len, resp });
                try w.flush();
                return;
            }

            if (std.mem.eql(u8, http_method, "POST") and std.mem.eql(u8, target, "/call/sendMessage")) {
                self.mutex.lockUncancelable(self.io);
                self.saw_send_ct_form = is_form_ct;
                self.saw_send_form_body = (std.mem.indexOf(u8, body, "chat_id=42") != null) and
                    (std.mem.indexOf(u8, body, "text=hello%20%26%20world") != null) and
                    (std.mem.indexOf(u8, body, "parse_mode=HTML") != null);
                self.mutex.unlock(self.io);

                const resp = "{\"ok\":true,\"result\":{\"message_id\":777}}";
                try w.print("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ resp.len, resp });
                try w.flush();
                return;
            }

            if (std.mem.eql(u8, http_method, "POST") and std.mem.eql(u8, target, "/call/sendChatAction")) {
                const resp = "{\"ok\":false,\"error_code\":421,\"description\":\"use official api\"}";
                try w.print("HTTP/1.1 421 Misdirected Request\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ resp.len, resp });
                try w.flush();
                return;
            }

            if (std.mem.eql(u8, http_method, "GET") and std.mem.eql(u8, target, "/file/photos/demo.bin")) {
                const data = "UDS_FILE_BYTES_123";
                try w.print("HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ data.len, data });
                try w.flush();
                return;
            }

            try w.writeAll("HTTP/1.1 421 Misdirected Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            try w.flush();
        }
    };

    var gw: MockGateway = .{ .io = io, .server = &net_server };
    const server_thread = try std.Thread.spawn(.{}, MockGateway.serve, .{&gw});
    defer {
        gw.stopping.store(true, .release);
        if (Io.net.UnixAddress.init(sock_path)) |a| {
            if (a.connect(io)) |s| s.close(io) else |_| {}
        } else |_| {}
        server_thread.join();
    }

    // Empty token ensures any accidental official-API call fails immediately with EmptyToken (no live network).
    var client = try Client.initWithReceiverSocket(alloc, io, "", "http://127.0.0.1:1", sock_path);
    defer client.deinit();
    client.max_retries = 0;

    // A. POST /call/getMe -> 200 JSON parsed into BotInfo
    var info = try client.getMe();
    defer info.deinit(alloc);
    try std.testing.expectEqual(@as(i64, 1), info.id);
    try std.testing.expectEqualStrings("gwbot", info.username);
    try std.testing.expectEqualStrings("GW", info.first_name);

    // B. POST /call/sendMessage -> verifies JSON->application/x-www-form-urlencoded conversion on the wire
    const mid = try client.sendMessage(42, "hello & world", "HTML", null, false, null);
    try std.testing.expectEqual(@as(i64, 777), mid);
    gw.mutex.lockUncancelable(io);
    const ct_ok = gw.saw_send_ct_form;
    const body_ok = gw.saw_send_form_body;
    gw.mutex.unlock(io);
    try std.testing.expect(ct_ok);
    try std.testing.expect(body_ok);

    // C. HTTP 421 detection: tryPostUnixSocket returns null, and sendChatAction falls back to official API (EmptyToken)
    const uds_421 = try client.tryPostUnixSocket("sendChatAction", "application/x-www-form-urlencoded", "chat_id=42&action=typing");
    try std.testing.expect(uds_421 == null);
    try std.testing.expectError(ApiError.EmptyToken, client.sendChatAction(42, "typing"));

    // D. GET /file/<file_path> downloads over UDS; 421 falls back to official API (EmptyToken)
    const dest_file = try std.fs.path.join(alloc, &.{ abs_dir, "dl", "demo.bin" });
    defer alloc.free(dest_file);
    try client.downloadFile("photos/demo.bin", dest_file);
    const downloaded = try Io.Dir.cwd().readFileAlloc(io, dest_file, alloc, .limited(1024));
    defer alloc.free(downloaded);
    try std.testing.expectEqualStrings("UDS_FILE_BYTES_123", downloaded);
    try std.testing.expectError(ApiError.EmptyToken, client.downloadFile("photos/missing.bin", dest_file));

    // E. Unreachable receiver_socket: getUpdates MUST NOT fall back to official API (must NOT return EmptyToken)
    const dead_sock = try std.fs.path.join(alloc, &.{ abs_dir, "missing.sock" });
    defer alloc.free(dead_sock);
    try client.setReceiverSocket(dead_sock);
    if (client.getUpdates(0, 1)) |res_val| {
        var res = res_val;
        res.deinit();
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expect(err != ApiError.EmptyToken);
    }
}

test "Bot API 10.1/10.4/10.5 rich message, rich draft, and widget JSON serializers" {
    const alloc = std.testing.allocator;

    const rich_body = try serializeSendRichMessageBody(alloc, 12345, 0, "# Title\n\n| A | B |\n|---|---|\n| 1 | 2 |", 99, false);
    defer alloc.free(rich_body);
    try std.testing.expect(std.mem.indexOf(u8, rich_body, "\"rich_message\":{\"markdown\":\"# Title") != null);
    try std.testing.expect(std.mem.indexOf(u8, rich_body, "\"reply_parameters\":{\"message_id\":99,\"allow_sending_without_reply\":true}") != null);

    const edit_rich = try serializeEditMessageRichBody(alloc, 12345, 77, "Updated **rich**");
    defer alloc.free(edit_rich);
    try std.testing.expectEqualStrings("{\"chat_id\":12345,\"message_id\":77,\"rich_message\":{\"markdown\":\"Updated **rich**\"}}", edit_rich);

    const lines = [_][]const u8{ "⚡ bash: ls", "📖 read: a.zig" };
    const draft_blocks = try serializeSendRichMessageDraftBlocksBody(alloc, 12345, 0, 7, "🔧 2 шага · 3s", &lines, "🔍 grep: foo · 3s", true);
    defer alloc.free(draft_blocks);
    try std.testing.expect(std.mem.indexOf(u8, draft_blocks, "\"draft_id\":7") != null);
    try std.testing.expect(std.mem.indexOf(u8, draft_blocks, "\"type\":\"details\",\"summary\":\"🔧 2 шага · 3s\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, draft_blocks, "\"is_open\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, draft_blocks, "\"type\":\"thinking\",\"text\":\"🔍 grep: foo · 3s\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, draft_blocks, "\"can_stop\":true") != null);

    const draft_md = try serializeSendRichMessageDraftMarkdownBody(alloc, 12345, 0, 7, "Hello **world**", true);
    defer alloc.free(draft_md);
    try std.testing.expectEqualStrings("{\"chat_id\":12345,\"draft_id\":7,\"rich_message\":{\"markdown\":\"Hello **world**\"},\"can_stop\":true}", draft_md);

    const widget_body = try serializeSendWidgetBody(alloc, 12345, 0, .{
        .html = "<div>ok</div>",
        .width = 400,
        .height = 240,
        .allow_queries = true,
        .caption = "Chart",
    }, 10);
    defer alloc.free(widget_body);
    try std.testing.expect(std.mem.indexOf(u8, widget_body, "\"html\":\"<div>ok</div>\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, widget_body, "\"width\":400,\"height\":240") != null);
    try std.testing.expect(std.mem.indexOf(u8, widget_body, "\"allow_queries\":true") != null);
}

test "parseUpdatesResponse parses reply_to_message attachments (document, photo, voice, audio, caption)" {
    const alloc = std.testing.allocator;
    const sample =
        \\{
        \\  "ok": true,
        \\  "result": [
        \\    {
        \\      "update_id": 2001,
        \\      "message": {
        \\        "message_id": 397395,
        \\        "date": 1797517000,
        \\        "chat": {"id": -100123456, "type": "supergroup"},
        \\        "from": {"id": 5001, "is_bot": false, "first_name": "Bob", "username": "bob"},
        \\        "text": "@testbot explain these numbers",
        \\        "reply_to_message": {
        \\          "message_id": 397390,
        \\          "date": 1797516900,
        \\          "from": {"id": 5002, "is_bot": false, "first_name": "Alice", "last_name": "M", "username": "alice"},
        \\          "caption": "Q4 figures",
        \\          "document": {
        \\            "file_id": "DOC_IMG_1",
        \\            "file_name": "stats.png",
        \\            "mime_type": "image/png"
        \\          }
        \\        }
        \\      }
        \\    },
        \\    {
        \\      "update_id": 2002,
        \\      "message": {
        \\        "message_id": 397396,
        \\        "date": 1797517010,
        \\        "chat": {"id": -100123456, "type": "supergroup"},
        \\        "from": {"id": 5001, "is_bot": false, "first_name": "Bob"},
        \\        "text": "@testbot summarize",
        \\        "reply_to_message": {
        \\          "message_id": 397391,
        \\          "date": 1797516910,
        \\          "from": {"id": 5003, "is_bot": false, "first_name": "Carol"},
        \\          "photo": [
        \\            {"file_id": "R_SMALL", "width": 90, "height": 90},
        \\            {"file_id": "R_BIG", "width": 1280, "height": 720}
        \\          ],
        \\          "voice": {"file_id": "R_VOICE", "mime_type": "audio/ogg", "duration": 9}
        \\        }
        \\      }
        \\    }
        \\  ]
        \\}
    ;

    var res = try parseUpdatesResponse(alloc, sample);
    defer res.deinit();

    try std.testing.expectEqual(@as(usize, 2), res.updates.len);

    const r1 = res.updates[0].message.?.reply_to_message.?;
    try std.testing.expectEqual(@as(i64, 397390), r1.message_id);
    try std.testing.expectEqualStrings("Alice M", r1.from_name);
    try std.testing.expectEqualStrings("Q4 figures", r1.effectiveText());
    try std.testing.expectEqualStrings("DOC_IMG_1", r1.document.?.file_id);
    try std.testing.expectEqualStrings("stats.png", r1.document.?.file_name);
    try std.testing.expectEqualStrings("image/png", r1.document.?.mime_type);

    const r2 = res.updates[1].message.?.reply_to_message.?;
    try std.testing.expectEqualStrings("R_BIG", r2.photo_file_id);
    try std.testing.expect(r2.has_voice);
    try std.testing.expectEqualStrings("R_VOICE", r2.voice.?.file_id);
    try std.testing.expectEqual(@as(u32, 9), r2.voice.?.duration_sec);
}
