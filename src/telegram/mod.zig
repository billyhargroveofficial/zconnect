const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const types = @import("../types.zig");

pub const api = @import("api.zig");
pub const rich = @import("rich.zig");
pub const chatlog = @import("chatlog.zig");

/// Owned wrapper around `types.IncomingMessage` backed by an arena for zero-leak cleanup.
pub const ReceivedMessage = struct {
    arena: std.heap.ArenaAllocator,
    msg: types.IncomingMessage,

    pub fn deinit(self: *ReceivedMessage) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// High-level Telegram Bot API 10.5 Rich Platform controller.
pub const TelegramBot = struct {
    allocator: Allocator,
    io: Io,
    config: types.TelegramPlatformConfig,
    data_dir: []u8,
    project_name: []u8 = &.{},
    client: api.Client,
    bot_id: i64 = 0,
    bot_username: []u8 = &.{},
    offset: i64 = 0,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    next_draft_id: std.atomic.Value(i64) = std.atomic.Value(i64).init(1),

    pub fn init(
        allocator: Allocator,
        io: Io,
        config: types.TelegramPlatformConfig,
        data_dir: []const u8,
    ) !TelegramBot {
        var client = try api.Client.initWithReceiverSocket(
            allocator,
            io,
            config.token,
            config.api_base,
            config.receiver_socket,
        );
        errdefer client.deinit();

        const owned_data_dir = try allocator.dupe(u8, data_dir);
        errdefer allocator.free(owned_data_dir);

        return .{
            .allocator = allocator,
            .io = io,
            .config = config,
            .data_dir = owned_data_dir,
            .client = client,
        };
    }

    pub fn deinit(self: *TelegramBot) void {
        self.client.deinit();
        self.allocator.free(self.data_dir);
        if (self.project_name.len > 0) {
            self.allocator.free(self.project_name);
        }
        if (self.bot_username.len > 0) {
            self.allocator.free(self.bot_username);
        }
        self.* = undefined;
    }

    /// Set project name so downloaded attachments are isolated per project
    /// (`<data_dir>/attachments/<project>/...`).
    pub fn setProjectName(self: *TelegramBot, name: []const u8) Allocator.Error!void {
        if (self.project_name.len > 0) {
            self.allocator.free(self.project_name);
            self.project_name = &.{};
        }
        if (name.len == 0) return;
        var buf: [128]u8 = undefined;
        const safe = sanitizeFilename(&buf, name);
        const trimmed = std.mem.trim(u8, safe, ".");
        if (trimmed.len > 0) {
            self.project_name = try self.allocator.dupe(u8, trimmed);
        }
    }

    /// Set bot identity manually (useful for unit tests or pre-fetched identity).
    pub fn setBotIdentity(self: *TelegramBot, id: i64, username: []const u8) Allocator.Error!void {
        if (self.bot_username.len > 0) {
            self.allocator.free(self.bot_username);
            self.bot_username = &.{};
        }
        self.bot_id = id;
        if (username.len > 0) {
            self.bot_username = try self.allocator.dupe(u8, username);
        }
    }

    /// Fetch bot identity via `getMe` and optionally clear/register command menu.
    pub fn connect(self: *TelegramBot) !void {
        var info = try self.client.getMe();
        defer info.deinit(self.allocator);
        try self.setBotIdentity(info.id, info.username);

        if (!self.config.command_menu) {
            self.client.deleteMyCommands() catch {};
        }
    }

    /// Signal `pollLoop` to stop cleanly.
    pub fn stop(self: *TelegramBot) void {
        self.running.store(false, .release);
    }

    /// Allocate a monotonically increasing positive non-zero Bot API 10.5 `draft_id`.
    pub fn allocateDraftId(self: *TelegramBot) i64 {
        while (true) {
            const raw = self.next_draft_id.fetchAdd(1, .monotonic);
            const masked = raw & 0x7fffffff;
            if (masked > 0) return masked;
        }
    }

    /// Check whether `msg` mentions this bot (`@bot_username`).
    pub fn isMentionOfBot(self: *const TelegramBot, msg: api.TgMessage) bool {
        if (self.bot_username.len == 0) return false;
        const text = msg.effectiveText();
        if (text.len == 0) return false;

        // Check `@bot_username` (case-insensitive) at a token boundary
        var pos: usize = 0;
        while (std.mem.indexOfScalarPos(u8, text, pos, '@')) |at| {
            const start = at + 1;
            const end = start + self.bot_username.len;
            if (end <= text.len and std.ascii.eqlIgnoreCase(text[start..end], self.bot_username)) {
                const boundary_ok = (end == text.len) or
                    (!std.ascii.isAlphanumeric(text[end]) and text[end] != '_');
                if (boundary_ok) return true;
            }
            pos = start;
        }
        return false;
    }

    /// Check whether `msg` is a direct reply to a message from this bot.
    pub fn isReplyToBot(self: *const TelegramBot, msg: api.TgMessage) bool {
        const reply = msg.reply_to_message orelse return false;
        if (self.bot_id != 0 and reply.from_id == self.bot_id) return true;
        if (self.bot_username.len > 0 and reply.from_username.len > 0 and
            std.ascii.eqlIgnoreCase(reply.from_username, self.bot_username))
        {
            return true;
        }
        return false;
    }

    /// Filter, log, and normalize a single `api.ParsedUpdate` into a `ReceivedMessage`.
    /// Returns `null` when the update is filtered out or logged-only.
    pub fn processUpdate(
        self: *TelegramBot,
        update: api.ParsedUpdate,
        now_unix: i64,
        download_attachments: bool,
    ) !?ReceivedMessage {
        // 1. Handle inline callback_query updates
        if (update.callback_query) |cq| {
            if (!chatlog.isChatAllowed(self.config.allow_chats, cq.chat_id)) return null;
            if (!chatlog.isAllowedId(self.config.allow_from, cq.from.id)) return null;
            if (self.config.reply_from.len > 0 and !chatlog.isAllowedId(self.config.reply_from, cq.from.id)) return null;
            if (chatlog.isUserIgnored(
                self.allocator,
                self.io,
                self.config.ignore_file,
                self.config.ignore_exempt,
                cq.from.id,
                now_unix,
            )) return null;

            var arena_state = std.heap.ArenaAllocator.init(self.allocator);
            errdefer arena_state.deinit();
            const arena = arena_state.allocator();

            const sender_name = try formatSenderName(arena, cq.from);
            return .{
                .arena = arena_state,
                .msg = .{
                    .platform = "telegram",
                    .chat_id = cq.chat_id,
                    .message_id = cq.message_id,
                    .thread_id = cq.thread_id,
                    .user_id = cq.from.id,
                    .username = try arena.dupe(u8, cq.from.username),
                    .sender_name = sender_name,
                    .chat_type = try arena.dupe(u8, cq.chat_type),
                    .text = try arena.dupe(u8, cq.data),
                    .is_mention = true,
                    .date_unix = now_unix,
                    .callback_query_id = try arena.dupe(u8, cq.id),
                    .callback_data = try arena.dupe(u8, cq.data),
                },
            };
        }

        // 2. Handle message / edited_message updates
        const msg = update.message orelse return null;
        const from = msg.from orelse return null;

        if (!chatlog.isChatAllowed(self.config.allow_chats, msg.chat.id)) return null;
        if (!chatlog.isAllowedId(self.config.allow_from, from.id)) return null;

        const is_group = std.mem.eql(u8, msg.chat.chat_type, "group") or
            std.mem.eql(u8, msg.chat.chat_type, "supergroup");

        // Regular non-forum groups should not split sessions by thread_id
        const thread_id: i64 = if (msg.chat.is_forum or !is_group) msg.message_thread_id else 0;

        const raw_text = msg.effectiveText();
        const is_mention = self.isMentionOfBot(msg);
        const is_reply = self.isReplyToBot(msg);
        const eph_parsed = chatlog.parseEphemeralCommand(raw_text, self.config.ephemeral_commands, self.bot_username);
        const is_ephemeral = (eph_parsed != null) or (msg.ephemeral_message_id != 0);

        const bot_cmd = chatlog.parseBotCommand(raw_text, self.bot_username);
        const is_directed_cmd = (bot_cmd != null);

        // When `mention_only = true` in a group, wake ONLY on explicit `@mention`,
        // authorized ephemeral commands, or explicit `/cmd@bot` — never on plain replies to the bot.
        const directed = !is_group or !self.config.mention_only or is_mention or is_ephemeral or
            (is_directed_cmd and std.mem.indexOfScalar(u8, raw_text, '@') != null);

        const can_reply = self.config.reply_from.len == 0 or
            chatlog.isAllowedId(self.config.reply_from, from.id);

        // Log every non-ephemeral message in allowed chats (even if not directed or outside reply_from)
        if (!is_ephemeral and self.config.chat_log_dir.len > 0) {
            var date_buf: [24]u8 = undefined;
            const date_str = chatlog.formatUnixRfc3339(&date_buf, if (msg.date > 0) msg.date else now_unix);
            const sender_full = try formatSenderName(self.allocator, from);
            defer self.allocator.free(sender_full);

            chatlog.appendMessage(self.allocator, self.io, self.config.chat_log_dir, msg.chat.id, .{
                .id = msg.message_id,
                .date = date_str,
                .from_id = from.id,
                .from = sender_full,
                .username = from.username,
                .kind = msg.messageKind(),
                .text = raw_text,
                .reply_to = if (msg.reply_to_message) |r| r.message_id else 0,
                .to_bot = directed and can_reply,
            }) catch {};
        }

        if (!directed) return null;
        if (!can_reply) return null;

        // Ephemeral command access control: ephemeral_commands_from falls back to commands_from
        if (eph_parsed != null) {
            const eff_allow = if (self.config.ephemeral_commands_from.len > 0)
                self.config.ephemeral_commands_from
            else
                self.config.commands_from;
            if (eff_allow.len > 0 and !chatlog.isAllowedId(eff_allow, from.id)) {
                return null;
            }
        } else if (bot_cmd != null and self.config.commands_from.len > 0) {
            if (!chatlog.isAllowedId(self.config.commands_from, from.id)) {
                return null;
            }
        }

        // Check dynamic ignore list (respecting ignore_exempt)
        if (chatlog.isUserIgnored(
            self.allocator,
            self.io,
            self.config.ignore_file,
            self.config.ignore_exempt,
            from.id,
            now_unix,
        )) return null;

        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();

        // Collect & optionally download attachments into <data_dir>/attachments/[<project>/]
        // First collect any attachments from reply_to_message (chronologically earlier),
        // then attachments on the incoming message itself.
        var attachments: std.ArrayList(types.Attachment) = .empty;
        if (msg.reply_to_message) |r| {
            try self.collectMediaAttachments(
                arena,
                &attachments,
                msg.chat.id,
                r.message_id,
                r.photo_file_id,
                r.voice,
                r.video_note,
                r.audio,
                r.document,
                download_attachments,
                true,
            );
        }
        try self.collectMediaAttachments(
            arena,
            &attachments,
            msg.chat.id,
            msg.message_id,
            msg.photo_file_id,
            msg.voice,
            msg.video_note,
            msg.audio,
            msg.document,
            download_attachments,
            false,
        );

        const cleaned_text = if (eph_parsed) |ep|
            try arena.dupe(u8, ep.args)
        else
            try stripBotMention(arena, raw_text, self.bot_username);

        const reply_sender: []const u8 = if (msg.reply_to_message) |r| blk: {
            if (r.from_name.len > 0) break :blk try arena.dupe(u8, r.from_name);
            if (r.from_username.len > 0) break :blk try arena.dupe(u8, r.from_username);
            break :blk "";
        } else "";
        const reply_text: []const u8 = if (msg.reply_to_message) |r|
            try arena.dupe(u8, r.effectiveText())
        else
            "";

        return .{
            .arena = arena_state,
            .msg = .{
                .platform = "telegram",
                .chat_id = msg.chat.id,
                .message_id = msg.message_id,
                .reply_to_message_id = if (msg.reply_to_message) |r| r.message_id else 0,
                .reply_to_sender = reply_sender,
                .reply_to_text = reply_text,
                .thread_id = thread_id,
                .user_id = from.id,
                .username = try arena.dupe(u8, from.username),
                .sender_name = try formatSenderName(arena, from),
                .chat_type = try arena.dupe(u8, msg.chat.chat_type),
                .text = cleaned_text,
                .is_mention = is_mention,
                .is_reply_to_bot = is_reply,
                .ephemeral_cmd = if (eph_parsed) |ep| try arena.dupe(u8, ep.cmd) else "",
                .date_unix = msg.date,
                .attachments = try attachments.toOwnedSlice(arena),
            },
        };
    }

    fn collectMediaAttachments(
        self: *TelegramBot,
        arena: Allocator,
        attachments: *std.ArrayList(types.Attachment),
        chat_id: i64,
        source_message_id: i64,
        photo_file_id: []const u8,
        voice: ?api.TgAudioAttachment,
        video_note: ?api.TgAudioAttachment,
        audio: ?api.TgAudioAttachment,
        document: ?api.TgDocumentAttachment,
        download_attachments: bool,
        from_reply: bool,
    ) !void {
        if (photo_file_id.len > 0) {
            const local_path = if (download_attachments)
                try self.downloadAttachment(arena, chat_id, source_message_id, photo_file_id, "", "photo.jpg", ".jpg")
            else
                "";
            try attachments.append(arena, .{
                .kind = .image,
                .path = local_path,
                .mime_type = "image/jpeg",
                .file_name = "photo.jpg",
                .file_id = try arena.dupe(u8, photo_file_id),
                .from_reply = from_reply,
                .source_message_id = source_message_id,
                .download_failed = download_attachments and local_path.len == 0,
            });
        }
        if (voice) |v| {
            const local_path = if (download_attachments)
                try self.downloadAttachment(arena, chat_id, source_message_id, v.file_id, "", "voice.ogg", "")
            else
                "";
            try attachments.append(arena, .{
                .kind = .voice,
                .path = local_path,
                .mime_type = try arena.dupe(u8, if (v.mime_type.len > 0) v.mime_type else "audio/ogg"),
                .file_name = "voice.ogg",
                .file_id = try arena.dupe(u8, v.file_id),
                .duration_sec = v.duration_sec,
                .from_reply = from_reply,
                .source_message_id = source_message_id,
                .download_failed = download_attachments and local_path.len == 0,
            });
        }
        if (video_note) |vn| {
            const local_path = if (download_attachments)
                try self.downloadAttachment(arena, chat_id, source_message_id, vn.file_id, "", "video_note.mp4", "")
            else
                "";
            try attachments.append(arena, .{
                .kind = .video_note,
                .path = local_path,
                .mime_type = "video/mp4",
                .file_name = "video_note.mp4",
                .file_id = try arena.dupe(u8, vn.file_id),
                .duration_sec = vn.duration_sec,
                .from_reply = from_reply,
                .source_message_id = source_message_id,
                .download_failed = download_attachments and local_path.len == 0,
            });
        }
        if (audio) |a| {
            const fname = if (a.file_name.len > 0) a.file_name else "audio.mp3";
            const local_path = if (download_attachments)
                try self.downloadAttachment(arena, chat_id, source_message_id, a.file_id, a.file_name, "audio.mp3", "")
            else
                "";
            try attachments.append(arena, .{
                .kind = .audio,
                .path = local_path,
                .mime_type = try arena.dupe(u8, a.mime_type),
                .file_name = try arena.dupe(u8, fname),
                .file_id = try arena.dupe(u8, a.file_id),
                .duration_sec = a.duration_sec,
                .from_reply = from_reply,
                .source_message_id = source_message_id,
                .download_failed = download_attachments and local_path.len == 0,
            });
        }
        if (document) |d| {
            const fname = if (d.file_name.len > 0) d.file_name else "document.bin";
            const is_img = isImageDocument(d.mime_type, fname);
            const ensure_ext = if (is_img) imageExtensionForMimeOrName(d.mime_type, fname) else "";
            const local_path = if (download_attachments)
                try self.downloadAttachment(arena, chat_id, source_message_id, d.file_id, d.file_name, "document.bin", ensure_ext)
            else
                "";
            try attachments.append(arena, .{
                .kind = if (is_img) .image else .document,
                .path = local_path,
                .mime_type = try arena.dupe(u8, if (is_img) normalizeImageMime(d.mime_type, fname) else d.mime_type),
                .file_name = try arena.dupe(u8, fname),
                .file_id = try arena.dupe(u8, d.file_id),
                .from_reply = from_reply,
                .source_message_id = source_message_id,
                .download_failed = download_attachments and local_path.len == 0,
            });
        }
    }

    fn downloadAttachment(
        self: *TelegramBot,
        arena: Allocator,
        chat_id: i64,
        message_id: i64,
        file_id: []const u8,
        preferred_name: []const u8,
        fallback_name: []const u8,
        ensure_image_ext: []const u8,
    ) ![]const u8 {
        if (self.data_dir.len == 0 or file_id.len == 0) return "";
        const remote_path = self.client.getFile(file_id) catch return "";
        defer self.allocator.free(remote_path);

        const remote_base = std.fs.path.basename(remote_path);
        const chosen_raw = if (preferred_name.len > 0)
            preferred_name
        else if (remote_base.len > 0)
            remote_base
        else
            fallback_name;

        var safe_name_buf: [128]u8 = undefined;
        var safe_name = sanitizeFilename(&safe_name_buf, chosen_raw);
        safe_name = std.mem.trimStart(u8, safe_name, ".");
        if (safe_name.len == 0) safe_name = fallback_name;

        const final_name: []const u8 = if (ensure_image_ext.len > 0 and !hasImageExtension(safe_name))
            try std.fmt.allocPrint(arena, "{s}{s}", .{ safe_name, ensure_image_ext })
        else
            safe_name;

        const dest_path = if (self.project_name.len > 0)
            try std.fmt.allocPrint(
                arena,
                "{s}/attachments/{s}/{d}_{d}_{s}",
                .{ self.data_dir, self.project_name, chat_id, message_id, final_name },
            )
        else
            try std.fmt.allocPrint(
                arena,
                "{s}/attachments/{d}_{d}_{s}",
                .{ self.data_dir, chat_id, message_id, final_name },
            );

        if (Io.Dir.cwd().statFile(self.io, dest_path, .{})) |st| {
            if (st.kind == .file and st.size > 0) return dest_path;
        } else |_| {}

        self.client.downloadFile(remote_path, dest_path) catch return "";
        return dest_path;
    }

    /// Long-polling update loop with automatic exponential backoff (1s .. 30s).
    /// `on_message` signature: `fn (ctx: @TypeOf(ctx), bot: *TelegramBot, msg: *const types.IncomingMessage) void`.
    pub fn pollLoop(self: *TelegramBot, ctx: anytype, on_message: anytype) !void {
        if (self.bot_id == 0) {
            try self.connect();
        }
        self.running.store(true, .release);

        var backoff_sec: i64 = 1;
        while (self.running.load(.acquire)) {
            var res = self.client.getUpdates(self.offset, 25) catch |err| {
                if (!self.running.load(.acquire)) break;
                std.log.warn(
                    "telegram [@{s}] getUpdates error: {s} (retry in {d}s)",
                    .{ self.bot_username, @errorName(err), backoff_sec },
                );
                self.io.sleep(Io.Duration.fromSeconds(backoff_sec), .awake) catch {};
                backoff_sec = @min(backoff_sec * 2, 5);
                continue;
            };
            defer res.deinit();

            backoff_sec = 1;
            const now_unix = Io.Timestamp.now(self.io, .real).toSeconds();

            for (res.updates) |upd| {
                if (upd.update_id >= self.offset) {
                    self.offset = upd.update_id + 1;
                }
                var received = (self.processUpdate(upd, now_unix, true) catch continue) orelse continue;
                defer received.deinit();
                on_message(ctx, self, &received.msg);
            }
        }
    }

    /// Best-effort typing indicator.
    pub fn sendTyping(self: *TelegramBot, chat_id: i64) void {
        self.client.sendChatAction(chat_id, "typing") catch {};
    }

    /// Load recent group chat context formatted for prompt injection.
    pub fn loadContextForChat(self: *TelegramBot, chat_id: i64) !?[]u8 {
        return chatlog.loadRecentContext(
            self.allocator,
            self.io,
            self.config.chat_log_dir,
            chat_id,
            self.config.context_inject_max,
        );
    }

    fn isRichMode(self: *const TelegramBot) bool {
        return std.ascii.eqlIgnoreCase(std.mem.trim(u8, self.config.kind, " \t"), "telegram-rich");
    }

    fn prepareRichBody(self: *TelegramBot, raw_md: []const u8) ![]u8 {
        const shaped = if (self.config.rich_no_details)
            try rich.flattenRichDetails(self.allocator, raw_md)
        else
            try self.allocator.dupe(u8, raw_md);
        defer self.allocator.free(shaped);
        return rich.prepareRichMarkdown(self.allocator, shaped);
    }

    /// Send via Bot API 10.1 `sendRichMessage` (native server-side Markdown: real tables,
    /// headings, math, `<details>`, inline `tg://photo?id=` uploads, 32k limit) when
    /// `type = "telegram-rich"`. Automatically falls back to HTML `sendMessage` on any failure.
    pub fn sendReply(
        self: *TelegramBot,
        chat_id: i64,
        markdown: []const u8,
        reply_to_message_id: ?i64,
        footer: ?[]const u8,
    ) !void {
        if (self.isRichMode()) {
            // Extract optional ```telegram-widget``` blocks in private chats when rich_widgets=true
            var widget_res: ?rich.ExtractedWidgetsResult = null;
            defer if (widget_res) |*wr| wr.deinit(self.allocator);

            var prose_md = markdown;
            if (self.config.rich_widgets and chat_id > 0) {
                const wr = try rich.extractTelegramWidgets(self.allocator, markdown);
                if (wr.widgets.len > 0) {
                    widget_res = wr;
                    prose_md = widget_res.?.markdown;
                } else {
                    var mutable_wr = wr;
                    mutable_wr.deinit(self.allocator);
                }
            }

            var full_md: std.ArrayList(u8) = .empty;
            defer full_md.deinit(self.allocator);
            const trimmed_prose = std.mem.trim(u8, prose_md, " \t\r\n");
            try full_md.appendSlice(self.allocator, trimmed_prose);
            if (footer) |f| {
                const trimmed_footer = std.mem.trim(u8, f, " \t\r\n");
                if (trimmed_footer.len > 0) {
                    if (full_md.items.len > 0) try full_md.appendSlice(self.allocator, "\n\n");
                    try full_md.append(self.allocator, '`');
                    try full_md.appendSlice(self.allocator, trimmed_footer);
                    try full_md.append(self.allocator, '`');
                }
            }

            var sent_prose = false;
            if (full_md.items.len > 0) {
                const prepared = try self.prepareRichBody(full_md.items);
                defer self.allocator.free(prepared);

                var rich_media = try rich.extractRichLocalMedia(
                    self.allocator,
                    self.io,
                    prepared,
                    self.config.rich_local_media_dirs,
                    true,
                );
                defer rich_media.deinit(self.allocator);

                const chunks = try rich.splitRichMarkdownChunks(
                    self.allocator,
                    rich_media.markdown,
                    rich.rich_max_message_len,
                );
                defer {
                    for (chunks) |c| self.allocator.free(c);
                    self.allocator.free(chunks);
                }

                var rich_ok = true;
                for (chunks, 0..) |chunk, idx| {
                    const reply_id: ?i64 = if (idx == 0) reply_to_message_id else null;
                    if (idx == 0 and rich_media.media.len > 0) {
                        var atts = try self.allocator.alloc(api.RichMediaAttachment, rich_media.media.len);
                        defer self.allocator.free(atts);
                        for (rich_media.media, 0..) |m, mi| {
                            atts[mi] = .{ .id = m.id, .path = m.path };
                        }
                        if (self.client.sendRichMessageWithMedia(chat_id, 0, chunk, atts, reply_id)) |_| {
                            sent_prose = true;
                            continue;
                        } else |_| {
                            // Retry without inline uploads before falling back to HTML
                            if (self.client.sendRichMessage(chat_id, 0, chunk, reply_id, false)) |_| {
                                sent_prose = true;
                                continue;
                            } else |_| {
                                rich_ok = false;
                                break;
                            }
                        }
                    } else {
                        if (self.client.sendRichMessage(chat_id, 0, chunk, reply_id, false)) |_| {
                            sent_prose = true;
                        } else |_| {
                            rich_ok = false;
                            break;
                        }
                    }
                }

                if (!rich_ok) {
                    try self.sendReplyHtmlFallback(chat_id, prose_md, reply_to_message_id, footer);
                    sent_prose = true;
                }
            }

            if (widget_res) |wr| {
                for (wr.widgets, 0..) |w, wi| {
                    if (w.html.len == 0) continue;
                    const rid: ?i64 = if (!sent_prose and wi == 0) reply_to_message_id else null;
                    _ = self.client.sendWidget(chat_id, 0, .{
                        .html = w.html,
                        .width = w.width,
                        .height = w.height,
                        .allow_queries = w.allow_queries,
                        .caption = w.caption,
                        .public_data = w.public_data,
                        .chat_data = w.chat_data,
                    }, rid) catch {};
                }
            }
            return;
        }

        try self.sendReplyHtmlFallback(chat_id, markdown, reply_to_message_id, footer);
    }

    fn sendReplyHtmlFallback(
        self: *TelegramBot,
        chat_id: i64,
        markdown: []const u8,
        reply_to_message_id: ?i64,
        footer: ?[]const u8,
    ) !void {
        var extracted = try rich.extractLocalMedia(
            self.allocator,
            self.io,
            markdown,
            self.config.rich_local_media_dirs,
        );
        defer extracted.deinit(self.allocator);

        const body_html = try rich.markdownToHtml(
            self.allocator,
            std.mem.trim(u8, extracted.markdown, " \t\r\n"),
            .{ .no_details = self.config.rich_no_details },
        );
        defer self.allocator.free(body_html);

        var combined: std.ArrayList(u8) = .empty;
        defer combined.deinit(self.allocator);

        try combined.appendSlice(self.allocator, body_html);
        if (footer) |f| {
            const trimmed_footer = std.mem.trim(u8, f, " \t\r\n");
            if (trimmed_footer.len > 0) {
                if (combined.items.len > 0) try combined.appendSlice(self.allocator, "\n\n");
                try combined.appendSlice(self.allocator, "<code>");
                try rich.appendEscapedHtml(self.allocator, &combined, trimmed_footer);
                try combined.appendSlice(self.allocator, "</code>");
            }
        }

        if (combined.items.len > 0) {
            const chunks = try rich.splitHtmlChunks(self.allocator, combined.items, rich.telegram_max_message_len);
            defer {
                for (chunks) |c| self.allocator.free(c);
                self.allocator.free(chunks);
            }

            for (chunks, 0..) |chunk, idx| {
                const reply_id: ?i64 = if (idx == 0) reply_to_message_id else null;
                _ = self.client.sendMessage(chat_id, chunk, "HTML", reply_id, false, null) catch |err| switch (err) {
                    api.ApiError.TelegramHtmlParseError => blk: {
                        break :blk try self.client.sendMessage(chat_id, chunk, null, reply_id, false, null);
                    },
                    else => return err,
                };
            }
        }

        for (extracted.media) |m| {
            const cap_opt: ?[]const u8 = if (m.caption.len > 0) m.caption else null;
            _ = self.client.sendPhotoMultipart(chat_id, m.path, cap_opt, null, reply_to_message_id) catch {};
        }
    }
};

// ============================================================================
// DraftStream — Bot API 10.5 streaming draft + progress card controller
// ============================================================================

pub const ToolStep = struct {
    tool_name: []u8,
    summary: []u8,
    completed: bool = false,
};

pub const DraftStream = struct {
    allocator: Allocator,
    bot: *TelegramBot,
    chat_id: i64,
    reply_to_message_id: ?i64,
    draft_id: i64,
    started_at_ms: i64,
    last_flush_ms: i64 = 0,
    min_interval_ms: i64,
    use_draft: bool,
    use_card: bool,
    preview_message_id: ?i64 = null,
    text_buf: std.ArrayList(u8) = .empty,
    thinking_buf: std.ArrayList(u8) = .empty,
    error_buf: std.ArrayList(u8) = .empty,
    tool_steps: std.ArrayList(ToolStep) = .empty,
    finished: bool = false,

    pub fn init(
        allocator: Allocator,
        bot: *TelegramBot,
        chat_id: i64,
        reply_to_message_id: ?i64,
    ) DraftStream {
        const use_draft = bot.config.rich_draft_stream and chat_id > 0;
        const use_card = std.ascii.eqlIgnoreCase(std.mem.trim(u8, bot.config.progress_style, " \t"), "card");
        const now_ms = Io.Timestamp.now(bot.io, .real).toMilliseconds();
        return .{
            .allocator = allocator,
            .bot = bot,
            .chat_id = chat_id,
            .reply_to_message_id = reply_to_message_id,
            .draft_id = bot.allocateDraftId(),
            .started_at_ms = now_ms,
            .min_interval_ms = if (use_draft) 1000 else 3000,
            .use_draft = use_draft,
            .use_card = use_card,
        };
    }

    pub fn deinit(self: *DraftStream) void {
        self.text_buf.deinit(self.allocator);
        self.thinking_buf.deinit(self.allocator);
        self.error_buf.deinit(self.allocator);
        for (self.tool_steps.items) |step| {
            self.allocator.free(step.tool_name);
            self.allocator.free(step.summary);
        }
        self.tool_steps.deinit(self.allocator);
        self.* = undefined;
    }

    /// Record an incoming `AgentEvent` and flush a throttled draft/card update if due.
    pub fn pushEvent(self: *DraftStream, ev: types.AgentEvent) !void {
        try self.recordEvent(ev);
        try self.flush(false);
    }

    /// Record an `AgentEvent` into internal streaming state without issuing network calls.
    pub fn recordEvent(self: *DraftStream, ev: types.AgentEvent) Allocator.Error!void {
        switch (ev.kind) {
            .thinking => {
                self.thinking_buf.clearRetainingCapacity();
                try self.thinking_buf.appendSlice(self.allocator, std.mem.trim(u8, ev.text, " \t\r\n"));
            },
            .tool_use => {
                const name = try self.allocator.dupe(u8, if (ev.tool_name.len > 0) ev.tool_name else "tool");
                errdefer self.allocator.free(name);
                const summary = try compactOneLine(self.allocator, if (ev.tool_input.len > 0) ev.tool_input else ev.text, 120);
                errdefer self.allocator.free(summary);
                try self.tool_steps.append(self.allocator, .{
                    .tool_name = name,
                    .summary = summary,
                    .completed = false,
                });
            },
            .tool_result => {
                if (self.tool_steps.items.len > 0) {
                    self.tool_steps.items[self.tool_steps.items.len - 1].completed = true;
                }
            },
            .text => {
                try self.text_buf.appendSlice(self.allocator, ev.text);
            },
            .result => {
                if (ev.text.len > 0) {
                    self.text_buf.clearRetainingCapacity();
                    try self.text_buf.appendSlice(self.allocator, ev.text);
                }
            },
            .err => {
                self.error_buf.clearRetainingCapacity();
                try self.error_buf.appendSlice(self.allocator, ev.text);
            },
            .session_id, .done => {},
        }
    }

    /// Render the current streaming preview as Telegram HTML (capped safely under 4096 bytes).
    pub fn renderPreviewHtml(self: *const DraftStream, allocator: Allocator, now_ms: i64) Allocator.Error![]u8 {
        const elapsed_sec: i64 = @max(0, @divTrunc(now_ms - self.started_at_ms, 1000));

        // If assistant text is streaming, render the live Markdown text (with optional compact header)
        const live_text = std.mem.trim(u8, self.text_buf.items, " \t\r\n");
        if (live_text.len > 0) {
            const html = try rich.markdownToHtml(allocator, live_text, .{
                .no_details = self.bot.config.rich_no_details,
            });
            defer allocator.free(html);
            if (html.len <= rich.telegram_max_message_len) {
                return allocator.dupe(u8, html);
            }
            const chunks = try rich.splitHtmlChunks(allocator, html, rich.telegram_max_message_len);
            defer {
                for (chunks) |c| allocator.free(c);
                allocator.free(chunks);
            }
            // Show the latest chunk during streaming so user sees live progress
            return allocator.dupe(u8, chunks[chunks.len - 1]);
        }

        // Otherwise build a clean progress card HTML
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        var hdr_buf: [64]u8 = undefined;
        const hdr = std.fmt.bufPrint(&hdr_buf, "⏳ <b>Выполняю…</b> · {d}s", .{elapsed_sec}) catch "⏳ <b>Выполняю…</b>";
        try out.appendSlice(allocator, hdr);

        // Show up to the last 6 tool steps
        const start_step = if (self.tool_steps.items.len > 6) self.tool_steps.items.len - 6 else 0;
        for (self.tool_steps.items[start_step..]) |step| {
            try out.append(allocator, '\n');
            try out.appendSlice(allocator, toolStepEmoji(step.tool_name));
            try out.appendSlice(allocator, " <b>");
            try rich.appendEscapedHtml(allocator, &out, step.tool_name);
            try out.appendSlice(allocator, "</b>");
            if (step.summary.len > 0) {
                try out.appendSlice(allocator, " <i>");
                try rich.appendEscapedHtml(allocator, &out, step.summary);
                try out.appendSlice(allocator, "</i>");
            }
        }

        if (self.thinking_buf.items.len > 0) {
            const snippet = try compactOneLine(allocator, self.thinking_buf.items, 140);
            defer allocator.free(snippet);
            try out.appendSlice(allocator, "\n💭 ");
            try rich.appendEscapedHtml(allocator, &out, snippet);
        }

        if (self.error_buf.items.len > 0) {
            const err_snip = try compactOneLine(allocator, self.error_buf.items, 160);
            defer allocator.free(err_snip);
            try out.appendSlice(allocator, "\n❌ ");
            try rich.appendEscapedHtml(allocator, &out, err_snip);
        }

        return out.toOwnedSlice(allocator);
    }

    /// Format completed tools into a collapsible `<details><summary>...</summary>...</details>` Markdown block.
    pub fn formatCompletedToolsDetails(self: *const DraftStream, allocator: Allocator, elapsed_sec: i64) Allocator.Error!?[]u8 {
        if (self.tool_steps.items.len == 0) return null;
        if (!self.bot.config.rich_tool_details or self.bot.config.rich_no_details) return null;

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        const summary = try self.formatDetailsSummaryAlloc(allocator, self.tool_steps.items, elapsed_sec);
        defer allocator.free(summary);

        try out.appendSlice(allocator, "<details>\n<summary>");
        try out.appendSlice(allocator, summary);
        try out.appendSlice(allocator, "</summary>\n\n");

        for (self.tool_steps.items, 0..) |step, idx| {
            if (idx > 0) try out.append(allocator, '\n');
            try out.appendSlice(allocator, toolStepEmoji(step.tool_name));
            try out.appendSlice(allocator, " **");
            try appendEscapedAsterisks(allocator, &out, step.tool_name);
            try out.appendSlice(allocator, "**");
            if (step.summary.len > 0) {
                try out.appendSlice(allocator, " *");
                try appendEscapedAsterisks(allocator, &out, step.summary);
                try out.append(allocator, '*');
            }
        }
        try out.appendSlice(allocator, "\n\n</details>");
        return try out.toOwnedSlice(allocator);
    }

    fn formatDetailsSummaryAlloc(self: *const DraftStream, allocator: Allocator, steps: []const ToolStep, elapsed_sec: i64) Allocator.Error![]u8 {
        _ = self;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        var cnt_buf: [64]u8 = undefined;
        const cnt_str = std.fmt.bufPrint(&cnt_buf, "🔧 {d} {s}", .{ steps.len, russianStepWord(steps.len) }) catch "🔧 шаги";
        try out.appendSlice(allocator, cnt_str);

        // Append up to 3 unique tool names in parentheses (matches orig rich_draft.go)
        var unique: [3][]const u8 = undefined;
        var unique_len: usize = 0;
        var more = false;
        for (steps) |st| {
            if (st.tool_name.len == 0) continue;
            var seen = false;
            for (unique[0..unique_len]) |u| {
                if (std.ascii.eqlIgnoreCase(u, st.tool_name)) {
                    seen = true;
                    break;
                }
            }
            if (seen) continue;
            if (unique_len < 3) {
                unique[unique_len] = st.tool_name;
                unique_len += 1;
            } else {
                more = true;
                break;
            }
        }
        if (unique_len > 0) {
            try out.appendSlice(allocator, " (");
            for (unique[0..unique_len], 0..) |u, idx| {
                if (idx > 0) try out.appendSlice(allocator, ", ");
                try out.appendSlice(allocator, u);
            }
            if (more) try out.appendSlice(allocator, ", …");
            try out.append(allocator, ')');
        }

        var sec_buf: [32]u8 = undefined;
        const sec_str = std.fmt.bufPrint(&sec_buf, " · {d}s", .{@max(0, elapsed_sec)}) catch "";
        try out.appendSlice(allocator, sec_str);
        return out.toOwnedSlice(allocator);
    }

    /// Build Bot API 10.5 `sendRichMessageDraft` JSON body matching original `rich_draft.go`.
    fn buildRichDraftJsonAlloc(self: *const DraftStream, allocator: Allocator, now_ms: i64) !?[]u8 {
        const elapsed_sec: i64 = @max(0, @divTrunc(now_ms - self.started_at_ms, 1000));
        const live_text = std.mem.trim(u8, self.text_buf.items, " \t\r\n");

        // When assistant prose is streaming, send rich Markdown draft (with optional collapsed tools)
        if (live_text.len > 0) {
            var md_buf: std.ArrayList(u8) = .empty;
            defer md_buf.deinit(allocator);
            if (try self.formatCompletedToolsDetails(allocator, elapsed_sec)) |details| {
                defer allocator.free(details);
                try md_buf.appendSlice(allocator, details);
                try md_buf.appendSlice(allocator, "\n\n");
            }
            try md_buf.appendSlice(allocator, live_text);

            const shaped = if (self.bot.config.rich_no_details)
                try rich.flattenRichDetails(allocator, md_buf.items)
            else
                try allocator.dupe(u8, md_buf.items);
            defer allocator.free(shaped);

            const prepared = try rich.prepareRichMarkdown(allocator, shaped);
            defer allocator.free(prepared);

            var clean_media = try rich.extractRichLocalMedia(allocator, self.bot.io, prepared, "", false);
            defer clean_media.deinit(allocator);

            const body_slice = if (clean_media.markdown.len > rich.rich_max_message_len)
                clean_media.markdown[clean_media.markdown.len - rich.rich_max_message_len ..]
            else
                clean_media.markdown;

            return try api.serializeSendRichMessageDraftMarkdownBody(
                allocator,
                self.chat_id,
                0,
                self.draft_id,
                body_slice,
                true,
            );
        }

        // Before prose arrives: native Bot API 10.5 `blocks` (collapsed `details` + live `thinking`)
        var step_lines: std.ArrayList([]u8) = .empty;
        defer {
            for (step_lines.items) |l| allocator.free(l);
            step_lines.deinit(allocator);
        }

        var active_line: []u8 = undefined;
        var has_active = false;
        defer if (has_active) allocator.free(active_line);

        var summary_opt: ?[]u8 = null;
        defer if (summary_opt) |s| allocator.free(s);

        if (self.tool_steps.items.len > 0) {
            const last = self.tool_steps.items[self.tool_steps.items.len - 1];
            const earlier = self.tool_steps.items[0 .. self.tool_steps.items.len - 1];
            if (earlier.len > 0) {
                summary_opt = try self.formatDetailsSummaryAlloc(allocator, earlier, elapsed_sec);
                for (earlier) |st| {
                    const line = if (st.summary.len > 0)
                        try std.fmt.allocPrint(allocator, "{s} {s}: {s}", .{ toolStepEmoji(st.tool_name), st.tool_name, st.summary })
                    else
                        try std.fmt.allocPrint(allocator, "{s} {s}", .{ toolStepEmoji(st.tool_name), st.tool_name });
                    try step_lines.append(allocator, line);
                }
            }
            active_line = if (last.summary.len > 0)
                try std.fmt.allocPrint(allocator, "{s} {s}: {s} · {d}s", .{ toolStepEmoji(last.tool_name), last.tool_name, last.summary, elapsed_sec })
            else
                try std.fmt.allocPrint(allocator, "{s} {s} · {d}s", .{ toolStepEmoji(last.tool_name), last.tool_name, elapsed_sec });
            has_active = true;
        } else if (self.thinking_buf.items.len > 0) {
            const snippet = try compactOneLine(allocator, self.thinking_buf.items, 120);
            defer allocator.free(snippet);
            active_line = try std.fmt.allocPrint(allocator, "💭 {s} · {d}s", .{ snippet, elapsed_sec });
            has_active = true;
        } else if (self.error_buf.items.len > 0) {
            const snippet = try compactOneLine(allocator, self.error_buf.items, 160);
            defer allocator.free(snippet);
            active_line = try std.fmt.allocPrint(allocator, "❌ {s}", .{snippet});
            has_active = true;
        } else {
            active_line = try std.fmt.allocPrint(allocator, "💭 Думаю… · {d}s", .{elapsed_sec});
            has_active = true;
        }

        const line_views = try allocator.alloc([]const u8, step_lines.items.len);
        defer allocator.free(line_views);
        for (step_lines.items, 0..) |l, idx| line_views[idx] = l;

        return try api.serializeSendRichMessageDraftBlocksBody(
            allocator,
            self.chat_id,
            0,
            self.draft_id,
            summary_opt,
            line_views,
            active_line,
            true,
        );
    }

    /// Flush throttled draft (`sendRichMessageDraft` on telegram-rich, `sendMessageDraft` otherwise)
    /// or progress card (`sendRichMessage`/`editMessageRich` or HTML fallback).
    pub fn flush(self: *DraftStream, force: bool) !void {
        if (self.finished) return;
        if (!self.use_draft and !self.use_card) return;

        const now_ms = Io.Timestamp.now(self.bot.io, .real).toMilliseconds();
        if (!force and self.last_flush_ms != 0 and (now_ms - self.last_flush_ms) < self.min_interval_ms) {
            return;
        }
        self.last_flush_ms = now_ms;

        if (self.use_draft and self.bot.isRichMode()) {
            if (try self.buildRichDraftJsonAlloc(self.allocator, now_ms)) |draft_json| {
                defer self.allocator.free(draft_json);
                self.bot.client.sendRichMessageDraftJson(draft_json) catch {
                    self.use_draft = false;
                    if (self.use_card) {
                        try self.flushCard(now_ms);
                    }
                };
                return;
            }
        }

        if (self.use_draft) {
            const preview_html = try self.renderPreviewHtml(self.allocator, now_ms);
            defer self.allocator.free(preview_html);
            if (preview_html.len == 0) return;

            self.bot.client.sendMessageDraft(self.chat_id, self.draft_id, preview_html, "HTML") catch {
                self.use_draft = false;
                if (self.use_card) {
                    try self.flushCard(now_ms);
                }
            };
            return;
        }

        if (self.use_card) {
            try self.flushCard(now_ms);
        }
    }

    fn renderPreviewMarkdown(self: *const DraftStream, allocator: Allocator, now_ms: i64) Allocator.Error![]u8 {
        const elapsed_sec: i64 = @max(0, @divTrunc(now_ms - self.started_at_ms, 1000));
        const live_text = std.mem.trim(u8, self.text_buf.items, " \t\r\n");
        if (live_text.len > 0) {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            if (try self.formatCompletedToolsDetails(allocator, elapsed_sec)) |details| {
                defer allocator.free(details);
                try out.appendSlice(allocator, details);
                try out.appendSlice(allocator, "\n\n");
            }
            try out.appendSlice(allocator, live_text);
            return out.toOwnedSlice(allocator);
        }

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        var hdr_buf: [64]u8 = undefined;
        const hdr = std.fmt.bufPrint(&hdr_buf, "⏳ **Выполняю…** · {d}s", .{elapsed_sec}) catch "⏳ **Выполняю…**";
        try out.appendSlice(allocator, hdr);

        const start_step = if (self.tool_steps.items.len > 6) self.tool_steps.items.len - 6 else 0;
        for (self.tool_steps.items[start_step..]) |step| {
            try out.append(allocator, '\n');
            try out.appendSlice(allocator, toolStepEmoji(step.tool_name));
            try out.appendSlice(allocator, " **");
            try appendEscapedAsterisks(allocator, &out, step.tool_name);
            try out.appendSlice(allocator, "**");
            if (step.summary.len > 0) {
                try out.appendSlice(allocator, " *");
                try appendEscapedAsterisks(allocator, &out, step.summary);
                try out.append(allocator, '*');
            }
        }

        if (self.thinking_buf.items.len > 0) {
            const snippet = try compactOneLine(allocator, self.thinking_buf.items, 140);
            defer allocator.free(snippet);
            try out.appendSlice(allocator, "\n💭 ");
            try out.appendSlice(allocator, snippet);
        }

        if (self.error_buf.items.len > 0) {
            const err_snip = try compactOneLine(allocator, self.error_buf.items, 160);
            defer allocator.free(err_snip);
            try out.appendSlice(allocator, "\n❌ ");
            try out.appendSlice(allocator, err_snip);
        }

        return out.toOwnedSlice(allocator);
    }

    fn flushCard(self: *DraftStream, now_ms: i64) !void {
        if (self.bot.isRichMode()) {
            const raw_md = try self.renderPreviewMarkdown(self.allocator, now_ms);
            defer self.allocator.free(raw_md);
            if (raw_md.len > 0) {
                const prepared = try self.bot.prepareRichBody(raw_md);
                defer self.allocator.free(prepared);
                var clean = try rich.extractRichLocalMedia(self.allocator, self.bot.io, prepared, "", false);
                defer clean.deinit(self.allocator);
                const slice = if (clean.markdown.len > rich.rich_max_message_len)
                    clean.markdown[clean.markdown.len - rich.rich_max_message_len ..]
                else
                    clean.markdown;

                if (self.preview_message_id) |mid| {
                    if (self.bot.client.editMessageRich(self.chat_id, mid, slice)) |_| {
                        return;
                    } else |_| {}
                } else {
                    if (self.bot.client.sendRichMessage(self.chat_id, 0, slice, self.reply_to_message_id, true)) |sent_id| {
                        self.preview_message_id = sent_id;
                        return;
                    } else |_| {}
                }
            }
        }

        const preview_html = try self.renderPreviewHtml(self.allocator, now_ms);
        defer self.allocator.free(preview_html);
        if (preview_html.len == 0) return;

        if (self.preview_message_id) |mid| {
            self.bot.client.editMessageText(self.chat_id, mid, preview_html, "HTML", null) catch {};
        } else {
            const sent_id = self.bot.client.sendMessage(
                self.chat_id,
                preview_html,
                "HTML",
                self.reply_to_message_id,
                true,
                null,
            ) catch return;
            self.preview_message_id = sent_id;
        }
    }

    /// Finalize the stream: remove any temporary progress card message, prepend tool details
    /// if configured, and send final chunked HTML + extracted local media photos + footer.
    pub fn finish(self: *DraftStream, final_text: ?[]const u8, footer: ?[]const u8) !void {
        if (self.finished) return;
        self.finished = true;

        if (self.preview_message_id) |mid| {
            self.bot.client.deleteMessage(self.chat_id, mid) catch {};
            self.preview_message_id = null;
        }

        const body = if (final_text) |ft| ft else self.text_buf.items;
        const trimmed_body = std.mem.trim(u8, body, " \t\r\n");

        const now_ms = Io.Timestamp.now(self.bot.io, .real).toMilliseconds();
        const elapsed_sec = @divTrunc(now_ms - self.started_at_ms, 1000);

        var full_md: std.ArrayList(u8) = .empty;
        defer full_md.deinit(self.allocator);

        if (try self.formatCompletedToolsDetails(self.allocator, elapsed_sec)) |details| {
            defer self.allocator.free(details);
            try full_md.appendSlice(self.allocator, details);
            if (trimmed_body.len > 0) try full_md.appendSlice(self.allocator, "\n\n");
        }
        try full_md.appendSlice(self.allocator, trimmed_body);

        if (full_md.items.len == 0 and self.error_buf.items.len > 0) {
            try full_md.appendSlice(self.allocator, "❌ ");
            try full_md.appendSlice(self.allocator, self.error_buf.items);
        }

        if (full_md.items.len > 0 or (footer != null and footer.?.len > 0)) {
            try self.bot.sendReply(self.chat_id, full_md.items, self.reply_to_message_id, footer);
        }
    }
};

// ============================================================================
// Internal Helpers
// ============================================================================

fn formatSenderName(allocator: Allocator, user: api.TgUser) Allocator.Error![]u8 {
    if (user.first_name.len > 0 and user.last_name.len > 0) {
        return std.fmt.allocPrint(allocator, "{s} {s}", .{ user.first_name, user.last_name });
    }
    if (user.first_name.len > 0) return allocator.dupe(u8, user.first_name);
    if (user.username.len > 0) return allocator.dupe(u8, user.username);
    return std.fmt.allocPrint(allocator, "{d}", .{user.id});
}

fn stripBotMention(allocator: Allocator, text: []const u8, bot_username: []const u8) Allocator.Error![]u8 {
    if (bot_username.len == 0) return allocator.dupe(u8, std.mem.trim(u8, text, " \t\r\n"));

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '@' and i + 1 + bot_username.len <= text.len and
            std.ascii.eqlIgnoreCase(text[i + 1 .. i + 1 + bot_username.len], bot_username))
        {
            const after = i + 1 + bot_username.len;
            const boundary_ok = (after == text.len) or
                (!std.ascii.isAlphanumeric(text[after]) and text[after] != '_');
            if (boundary_ok) {
                i = after;
                continue;
            }
        }
        try out.append(allocator, text[i]);
        i += 1;
    }
    const trimmed = std.mem.trim(u8, out.items, " \t\r\n");
    return allocator.dupe(u8, trimmed);
}

fn hasImageExtension(name: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(name, ".jpg") or
        std.ascii.endsWithIgnoreCase(name, ".jpeg") or
        std.ascii.endsWithIgnoreCase(name, ".png") or
        std.ascii.endsWithIgnoreCase(name, ".webp") or
        std.ascii.endsWithIgnoreCase(name, ".gif");
}

fn stripMimeParams(mime: []const u8) []const u8 {
    const semi = std.mem.indexOfScalar(u8, mime, ';') orelse mime.len;
    return std.mem.trim(u8, mime[0..semi], " \t");
}

pub fn isImageDocument(mime_type: []const u8, file_name: []const u8) bool {
    const base_mime = stripMimeParams(mime_type);
    if (std.ascii.eqlIgnoreCase(base_mime, "image/jpeg") or
        std.ascii.eqlIgnoreCase(base_mime, "image/jpg") or
        std.ascii.eqlIgnoreCase(base_mime, "image/png") or
        std.ascii.eqlIgnoreCase(base_mime, "image/webp") or
        std.ascii.eqlIgnoreCase(base_mime, "image/gif"))
    {
        return true;
    }
    if (base_mime.len == 0 or std.ascii.eqlIgnoreCase(base_mime, "application/octet-stream")) {
        return hasImageExtension(file_name);
    }
    return false;
}

fn imageExtensionForMimeOrName(mime_type: []const u8, file_name: []const u8) []const u8 {
    const base_mime = stripMimeParams(mime_type);
    if (std.ascii.eqlIgnoreCase(base_mime, "image/jpeg") or std.ascii.eqlIgnoreCase(base_mime, "image/jpg")) return ".jpg";
    if (std.ascii.eqlIgnoreCase(base_mime, "image/png")) return ".png";
    if (std.ascii.eqlIgnoreCase(base_mime, "image/webp")) return ".webp";
    if (std.ascii.eqlIgnoreCase(base_mime, "image/gif")) return ".gif";
    if (std.ascii.endsWithIgnoreCase(file_name, ".jpg") or std.ascii.endsWithIgnoreCase(file_name, ".jpeg")) return ".jpg";
    if (std.ascii.endsWithIgnoreCase(file_name, ".webp")) return ".webp";
    if (std.ascii.endsWithIgnoreCase(file_name, ".gif")) return ".gif";
    return ".png";
}

fn normalizeImageMime(mime_type: []const u8, file_name: []const u8) []const u8 {
    const base_mime = stripMimeParams(mime_type);
    if (std.ascii.eqlIgnoreCase(base_mime, "image/jpeg") or std.ascii.eqlIgnoreCase(base_mime, "image/jpg")) return "image/jpeg";
    if (std.ascii.eqlIgnoreCase(base_mime, "image/png")) return "image/png";
    if (std.ascii.eqlIgnoreCase(base_mime, "image/webp")) return "image/webp";
    if (std.ascii.eqlIgnoreCase(base_mime, "image/gif")) return "image/gif";
    if (std.ascii.endsWithIgnoreCase(file_name, ".jpg") or std.ascii.endsWithIgnoreCase(file_name, ".jpeg")) return "image/jpeg";
    if (std.ascii.endsWithIgnoreCase(file_name, ".webp")) return "image/webp";
    if (std.ascii.endsWithIgnoreCase(file_name, ".gif")) return "image/gif";
    return "image/png";
}

fn sanitizeFilename(buf: *[128]u8, name: []const u8) []const u8 {
    var len: usize = 0;
    for (name) |c| {
        if (len >= buf.len) break;
        if (std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_') {
            buf[len] = c;
            len += 1;
        } else {
            buf[len] = '_';
            len += 1;
        }
    }
    if (len == 0) return "file.bin";
    return buf[0..len];
}

fn compactOneLine(allocator: Allocator, s: []const u8, max_cp: usize) Allocator.Error![]u8 {
    var collapsed: std.ArrayList(u8) = .empty;
    defer collapsed.deinit(allocator);

    var in_ws = true;
    for (s) |c| {
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
            if (!in_ws) {
                try collapsed.append(allocator, ' ');
                in_ws = true;
            }
        } else {
            try collapsed.append(allocator, c);
            in_ws = false;
        }
    }
    if (collapsed.items.len > 0 and collapsed.items[collapsed.items.len - 1] == ' ') {
        _ = collapsed.pop();
    }
    return chatlog.truncateUtf8(allocator, collapsed.items, max_cp);
}

fn toolStepEmoji(tool_name: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(tool_name, "bash") or
        std.ascii.eqlIgnoreCase(tool_name, "shell") or
        std.ascii.eqlIgnoreCase(tool_name, "exec") or
        std.ascii.eqlIgnoreCase(tool_name, "run_command")) return "⚡";
    if (std.ascii.eqlIgnoreCase(tool_name, "read") or
        std.ascii.eqlIgnoreCase(tool_name, "read_file") or
        std.ascii.eqlIgnoreCase(tool_name, "view_file")) return "📖";
    if (std.ascii.eqlIgnoreCase(tool_name, "edit") or
        std.ascii.eqlIgnoreCase(tool_name, "edit_file") or
        std.ascii.eqlIgnoreCase(tool_name, "write") or
        std.ascii.eqlIgnoreCase(tool_name, "write_file")) return "✏️";
    if (std.ascii.eqlIgnoreCase(tool_name, "grep") or
        std.ascii.eqlIgnoreCase(tool_name, "glob") or
        std.ascii.eqlIgnoreCase(tool_name, "search") or
        std.ascii.eqlIgnoreCase(tool_name, "web_search")) return "🔍";
    if (std.ascii.eqlIgnoreCase(tool_name, "agent") or
        std.ascii.eqlIgnoreCase(tool_name, "subagent") or
        std.ascii.eqlIgnoreCase(tool_name, "delegate_task")) return "🤖";
    if (tool_name.len >= 5 and std.ascii.eqlIgnoreCase(tool_name[0..5], "mcp__")) return "🔌";
    return "🔧";
}

fn appendEscapedAsterisks(allocator: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    for (s) |c| {
        if (c == '*') {
            // UTF-8 U+2217 MATHEMATICAL ASTERISK OPERATOR so tool args don't break bold/italic
            try out.appendSlice(allocator, "\xe2\x88\x97");
        } else {
            try out.append(allocator, c);
        }
    }
}

fn russianStepWord(n: usize) []const u8 {
    const mod10 = n % 10;
    const mod100 = n % 100;
    if (mod10 == 1 and mod100 != 11) return "шаг";
    if (mod10 >= 2 and mod10 <= 4 and (mod100 < 10 or mod100 >= 20)) return "шага";
    return "шагов";
}

// ============================================================================
// Unit Tests
// ============================================================================

test {
    _ = api;
    _ = rich;
    _ = chatlog;
}

test "TelegramBot processUpdate filters allow_chats, allow_from, mention_only, reply_from, ignore_file, ephemeral" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "ignore.json",
        .data = "{\"3003\":{\"until\":\"2099-01-01T00:00:00Z\",\"reason\":\"muted\"}}",
    });

    var base_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &base_buf);
    const base = base_buf[0..base_len];

    const log_dir = try std.fmt.allocPrint(alloc, "{s}/logs", .{base});
    defer alloc.free(log_dir);
    const ignore_path = try std.fmt.allocPrint(alloc, "{s}/ignore.json", .{base});
    defer alloc.free(ignore_path);

    const cfg: types.TelegramPlatformConfig = .{
        .token = "",
        .allow_from = "*",
        .allow_chats = "-100100, 1001",
        .mention_only = true,
        .reply_from = "1001, 3003",
        .ephemeral_commands = "ask, tldr",
        .ephemeral_commands_from = "1001",
        .chat_log_dir = log_dir,
        .context_inject_max = 10,
        .ignore_file = ignore_path,
        .ignore_exempt = "1001",
    };

    var bot = try TelegramBot.init(alloc, io, cfg, base);
    defer bot.deinit();
    try bot.setBotIdentity(999, "mybot");

    const now_unix: i64 = 1797516000;

    // 1. Disallowed chat -> dropped
    const bad_chat: api.ParsedUpdate = .{
        .update_id = 1,
        .message = .{
            .message_id = 1,
            .date = now_unix,
            .chat = .{ .id = -100999, .chat_type = "supergroup" },
            .from = .{ .id = 1001, .first_name = "Admin" },
            .text = "@mybot hi",
        },
    };
    try std.testing.expect((try bot.processUpdate(bad_chat, now_unix, false)) == null);

    // 2. Non-directed group message -> logged to chatlog, not dispatched
    const ambient: api.ParsedUpdate = .{
        .update_id = 2,
        .message = .{
            .message_id = 2,
            .date = now_unix,
            .chat = .{ .id = -100100, .chat_type = "supergroup" },
            .from = .{ .id = 2002, .first_name = "Other", .username = "other" },
            .text = "just chatting here",
        },
    };
    try std.testing.expect((try bot.processUpdate(ambient, now_unix, false)) == null);

    // 3. Ignored user addressing bot -> dropped
    const ignored_upd: api.ParsedUpdate = .{
        .update_id = 3,
        .message = .{
            .message_id = 3,
            .date = now_unix,
            .chat = .{ .id = -100100, .chat_type = "supergroup" },
            .from = .{ .id = 3003, .first_name = "Spammer" },
            .text = "@mybot ping",
        },
    };
    try std.testing.expect((try bot.processUpdate(ignored_upd, now_unix, false)) == null);

    // 4. Directed mention from allowed user -> dispatched with stripped mention
    const good_mention: api.ParsedUpdate = .{
        .update_id = 4,
        .message = .{
            .message_id = 4,
            .date = now_unix,
            .chat = .{ .id = -100100, .chat_type = "supergroup" },
            .from = .{ .id = 1001, .first_name = "Admin", .username = "admin" },
            .text = "@mybot summarize status",
        },
    };
    var rec1 = (try bot.processUpdate(good_mention, now_unix, false)).?;
    defer rec1.deinit();
    try std.testing.expect(rec1.msg.is_mention);
    try std.testing.expectEqualStrings("summarize status", rec1.msg.text);
    try std.testing.expectEqualStrings("Admin", rec1.msg.sender_name);

    // Verify ambient message #2 was logged to chatlog!
    const ctx = (try bot.loadContextForChat(-100100)).?;
    defer alloc.free(ctx);
    try std.testing.expect(std.mem.indexOf(u8, ctx, "just chatting here") != null);

    // 5. Ephemeral /ask@mybot command from authorized user
    const eph_upd: api.ParsedUpdate = .{
        .update_id = 5,
        .message = .{
            .message_id = 5,
            .date = now_unix,
            .chat = .{ .id = -100100, .chat_type = "supergroup" },
            .from = .{ .id = 1001, .first_name = "Admin" },
            .text = "/ask@mybot what did I miss?",
        },
    };
    var rec_eph = (try bot.processUpdate(eph_upd, now_unix, false)).?;
    defer rec_eph.deinit();
    try std.testing.expectEqualStrings("ask", rec_eph.msg.ephemeral_cmd);
    try std.testing.expectEqualStrings("what did I miss?", rec_eph.msg.text);

    // 6. Plain reply to bot in mention_only group (without @mention) -> logged only, NOT dispatched
    const plain_reply_upd: api.ParsedUpdate = .{
        .update_id = 6,
        .message = .{
            .message_id = 6,
            .date = now_unix,
            .chat = .{ .id = -100100, .chat_type = "supergroup" },
            .from = .{ .id = 1001, .first_name = "Admin" },
            .reply_to_message = .{ .message_id = 4, .from_id = 999, .from_is_bot = true, .from_username = "mybot" },
            .text = "just replying without mention",
        },
    };
    try std.testing.expect((try bot.processUpdate(plain_reply_upd, now_unix, false)) == null);

    // 6b. Reply to bot WITH explicit @mention + voice attachment -> dispatched
    const reply_upd: api.ParsedUpdate = .{
        .update_id = 7,
        .message = .{
            .message_id = 7,
            .date = now_unix,
            .chat = .{ .id = -100100, .chat_type = "supergroup" },
            .from = .{ .id = 1001, .first_name = "Admin" },
            .caption = "@mybot check voice",
            .reply_to_message = .{ .message_id = 4, .from_id = 999, .from_is_bot = true, .from_username = "mybot" },
            .voice = .{ .file_id = "VOICE_99", .mime_type = "audio/ogg", .duration_sec = 7 },
        },
    };
    var rec_reply = (try bot.processUpdate(reply_upd, now_unix, false)).?;
    defer rec_reply.deinit();
    try std.testing.expect(rec_reply.msg.is_reply_to_bot);
    try std.testing.expect(rec_reply.msg.is_mention);
    try std.testing.expectEqual(@as(usize, 1), rec_reply.msg.attachments.len);
    try std.testing.expectEqual(types.AttachmentKind.voice, rec_reply.msg.attachments[0].kind);
    try std.testing.expectEqual(@as(u32, 7), rec_reply.msg.attachments[0].duration_sec);

    // 7. Callback query from allowed user
    const cbq_upd: api.ParsedUpdate = .{
        .update_id = 8,
        .callback_query = .{
            .id = "cbq_77",
            .from = .{ .id = 1001, .first_name = "Admin", .username = "admin" },
            .chat_id = 1001,
            .chat_type = "private",
            .message_id = 10,
            .data = "action:approve",
        },
    };
    var rec_cbq = (try bot.processUpdate(cbq_upd, now_unix, false)).?;
    defer rec_cbq.deinit();
    try std.testing.expectEqualStrings("cbq_77", rec_cbq.msg.callback_query_id);
    try std.testing.expectEqualStrings("action:approve", rec_cbq.msg.callback_data);

    // Compile-verify public methods without touching network
    _ = &TelegramBot.connect;
    _ = &TelegramBot.stop;
    _ = &TelegramBot.sendTyping;
    _ = &TelegramBot.sendReply;
}

test "DraftStream records events, builds progress card HTML, and formats completed tool details" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const cfg: types.TelegramPlatformConfig = .{
        .token = "",
        .rich_draft_stream = true,
        .rich_tool_details = true,
        .rich_no_details = false,
        .progress_style = "card",
    };

    var bot = try TelegramBot.init(alloc, io, cfg, "/tmp");
    defer bot.deinit();

    var stream = DraftStream.init(alloc, &bot, 12345, 50);
    defer stream.deinit();

    try std.testing.expect(stream.use_draft);
    try std.testing.expect(stream.use_card);
    try std.testing.expect(stream.draft_id > 0);

    try stream.recordEvent(.{ .kind = .thinking, .text = "Checking files in workspace" });
    try stream.recordEvent(.{ .kind = .tool_use, .tool_name = "bash", .tool_input = "zig test" });
    try stream.recordEvent(.{ .kind = .tool_result, .tool_name = "bash" });
    try stream.recordEvent(.{ .kind = .tool_use, .tool_name = "read_file", .tool_input = "src/types.zig" });

    const card_html = try stream.renderPreviewHtml(alloc, stream.started_at_ms + 4000);
    defer alloc.free(card_html);

    try std.testing.expect(std.mem.indexOf(u8, card_html, "⏳ <b>Выполняю…</b> · 4s") != null);
    try std.testing.expect(std.mem.indexOf(u8, card_html, "⚡ <b>bash</b> <i>zig test</i>") != null);
    try std.testing.expect(std.mem.indexOf(u8, card_html, "📖 <b>read_file</b> <i>src/types.zig</i>") != null);
    try std.testing.expect(std.mem.indexOf(u8, card_html, "💭 Checking files in workspace") != null);

    const details_md = (try stream.formatCompletedToolsDetails(alloc, 4)).?;
    defer alloc.free(details_md);
    try std.testing.expect(std.mem.indexOf(u8, details_md, "<summary>🔧 2 шага (bash, read_file) · 4s</summary>") != null);
    try std.testing.expect(std.mem.indexOf(u8, details_md, "⚡ **bash** *zig test*") != null);

    // Bot API 10.5 draft blocks JSON before prose arrives
    const blocks_json = (try stream.buildRichDraftJsonAlloc(alloc, stream.started_at_ms + 4000)).?;
    defer alloc.free(blocks_json);
    try std.testing.expect(std.mem.indexOf(u8, blocks_json, "\"can_stop\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, blocks_json, "\"type\":\"details\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, blocks_json, "\"is_open\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, blocks_json, "\"type\":\"thinking\"") != null);

    // Once assistant text arrives, preview switches to rendered live HTML & rich Markdown draft
    try stream.recordEvent(.{ .kind = .text, .text = "All **tests** passed!" });
    const text_html = try stream.renderPreviewHtml(alloc, stream.started_at_ms + 5000);
    defer alloc.free(text_html);
    try std.testing.expectEqualStrings("All <b>tests</b> passed!", text_html);

    const md_draft_json = (try stream.buildRichDraftJsonAlloc(alloc, stream.started_at_ms + 5000)).?;
    defer alloc.free(md_draft_json);
    try std.testing.expect(std.mem.indexOf(u8, md_draft_json, "\"markdown\":") != null);
    try std.testing.expect(std.mem.indexOf(u8, md_draft_json, "All **tests** passed!") != null);
    try std.testing.expect(std.mem.indexOf(u8, md_draft_json, "\"can_stop\":true") != null);

    // Compile-verify streaming lifecycle methods without touching network
    _ = &DraftStream.pushEvent;
    _ = &DraftStream.flush;
    _ = &DraftStream.finish;
    const dummyCb = struct {
        fn onMsg(_: void, _: *TelegramBot, _: *const types.IncomingMessage) void {}
    }.onMsg;
    if (false) {
        try bot.pollLoop({}, dummyCb);
    }
}

test "isImageDocument and processUpdate forward reply attachments and classify image documents" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expect(isImageDocument("image/png", "chart.png"));
    try std.testing.expect(isImageDocument("image/jpeg; charset=binary", "file"));
    try std.testing.expect(isImageDocument("application/octet-stream", "shot.WEBP"));
    try std.testing.expect(!isImageDocument("application/pdf", "report.pdf"));
    try std.testing.expect(!isImageDocument("image/svg+xml", "icon.svg"));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const abs_dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(abs_dir);

    // Local loopback HTTP mock serving getFile + file download (extensionless remote path)
    const listen_addr: Io.net.IpAddress = .{ .ip4 = Io.net.Ip4Address.loopback(0) };
    var server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const MockCtx = struct {
        srv: *Io.net.Server,
        io: Io,
    };
    var ctx: MockCtx = .{ .srv = &server, .io = io };
    const th = try std.Thread.spawn(.{}, struct {
        fn run(c: *MockCtx) void {
            for (0..4) |_| {
                const stream = c.srv.accept(c.io) catch return;
                defer stream.close(c.io);
                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var sr = stream.reader(c.io, &rbuf);
                var sw = stream.writer(c.io, &wbuf);
                var hs = std.http.Server.init(&sr.interface, &sw.interface);
                var req = hs.receiveHead() catch return;
                if (std.mem.endsWith(u8, req.head.target, "/getFile")) {
                    req.respond("{\"ok\":true,\"result\":{\"file_path\":\"documents/file_42\"}}", .{ .status = .ok, .keep_alive = false }) catch return;
                } else if (std.mem.endsWith(u8, req.head.target, "/documents/file_42")) {
                    req.respond("\x89PNG\r\n\x1a\nFAKEPNG", .{ .status = .ok, .keep_alive = false }) catch return;
                } else {
                    req.respond("not found", .{ .status = .not_found, .keep_alive = false }) catch return;
                }
            }
        }
    }.run, .{&ctx});
    defer th.join();

    const api_base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}", .{port});
    defer alloc.free(api_base);

    var bot = try TelegramBot.init(alloc, io, .{
        .token = "TEST_TOKEN",
        .api_base = api_base,
        .allow_from = "*",
        .mention_only = true,
    }, abs_dir);
    defer bot.deinit();
    try bot.setBotIdentity(999, "mybot");
    try bot.setProjectName("demo_proj");

    // Reply to a message carrying an uncompressed PNG document + caption
    const upd1: api.ParsedUpdate = .{
        .update_id = 10,
        .message = .{
            .message_id = 397395,
            .date = 1797517000,
            .chat = .{ .id = -100100, .chat_type = "supergroup" },
            .from = .{ .id = 1001, .first_name = "Bob" },
            .text = "@mybot check this",
            .reply_to_message = .{
                .message_id = 397390,
                .from_id = 1002,
                .from_name = "Alice",
                .caption = "Metrics screenshot",
                .document = .{
                    .file_id = "DOC_PNG_1",
                    .file_name = "metrics.png",
                    .mime_type = "image/png",
                },
            },
        },
    };
    var rec1 = (try bot.processUpdate(upd1, 1797517000, true)).?;
    defer rec1.deinit();

    try std.testing.expectEqual(@as(i64, 397390), rec1.msg.reply_to_message_id);
    try std.testing.expectEqualStrings("Alice", rec1.msg.reply_to_sender);
    try std.testing.expectEqualStrings("Metrics screenshot", rec1.msg.reply_to_text);
    try std.testing.expectEqual(@as(usize, 1), rec1.msg.attachments.len);
    const att1 = rec1.msg.attachments[0];
    try std.testing.expectEqual(types.AttachmentKind.image, att1.kind);
    try std.testing.expect(att1.from_reply);
    try std.testing.expectEqual(@as(i64, 397390), att1.source_message_id);
    try std.testing.expect(!att1.download_failed);
    try std.testing.expect(std.mem.indexOf(u8, att1.path, "/attachments/demo_proj/-100100_397390_metrics.png") != null);
    const saved = try Io.Dir.cwd().readFileAlloc(io, att1.path, alloc, .limited(1024));
    defer alloc.free(saved);
    try std.testing.expectEqualStrings("\x89PNG\r\n\x1a\nFAKEPNG", saved);

    // Reply to a non-image PDF document (also verifies PDF stays .document and filename preserved)
    const upd2: api.ParsedUpdate = .{
        .update_id = 11,
        .message = .{
            .message_id = 397396,
            .date = 1797517001,
            .chat = .{ .id = -100100, .chat_type = "supergroup" },
            .from = .{ .id = 1001, .first_name = "Bob" },
            .text = "@mybot read pdf",
            .reply_to_message = .{
                .message_id = 397391,
                .from_id = 1002,
                .from_name = "Alice",
                .document = .{
                    .file_id = "DOC_PDF_1",
                    .file_name = "report.pdf",
                    .mime_type = "application/pdf",
                },
            },
        },
    };
    var rec2 = (try bot.processUpdate(upd2, 1797517001, true)).?;
    defer rec2.deinit();

    try std.testing.expectEqual(@as(usize, 1), rec2.msg.attachments.len);
    const att2 = rec2.msg.attachments[0];
    try std.testing.expectEqual(types.AttachmentKind.document, att2.kind);
    try std.testing.expect(att2.from_reply);
    try std.testing.expect(std.mem.indexOf(u8, att2.path, "/attachments/demo_proj/-100100_397391_report.pdf") != null);
}
