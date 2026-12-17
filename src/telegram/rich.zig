const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const telegram_max_message_len: usize = 4096;
pub const rich_max_message_len: usize = 30000;
pub const rich_local_media_max: usize = 10;
pub const rich_local_media_max_size: u64 = 10 * 1024 * 1024;

pub const RichInlineMedia = struct {
    id: []u8,
    path: []u8,
};

pub const ExtractedRichMedia = struct {
    markdown: []u8,
    media: []RichInlineMedia,

    pub fn deinit(self: *ExtractedRichMedia, allocator: Allocator) void {
        allocator.free(self.markdown);
        for (self.media) |m| {
            allocator.free(m.id);
            allocator.free(m.path);
        }
        allocator.free(self.media);
        self.* = undefined;
    }
};

pub const ExtractedWidget = struct {
    html: []u8,
    width: u32 = 0,
    height: u32 = 0,
    allow_queries: bool = false,
    caption: []u8 = &.{},
    public_data: []u8 = &.{},
    chat_data: []u8 = &.{},

    pub fn deinit(self: *ExtractedWidget, allocator: Allocator) void {
        allocator.free(self.html);
        if (self.caption.len > 0) allocator.free(self.caption);
        if (self.public_data.len > 0) allocator.free(self.public_data);
        if (self.chat_data.len > 0) allocator.free(self.chat_data);
        self.* = undefined;
    }
};

pub const ExtractedWidgetsResult = struct {
    markdown: []u8,
    widgets: []ExtractedWidget,

    pub fn deinit(self: *ExtractedWidgetsResult, allocator: Allocator) void {
        allocator.free(self.markdown);
        for (self.widgets) |*w| w.deinit(allocator);
        allocator.free(self.widgets);
        self.* = undefined;
    }
};

pub const RenderOptions = struct {
    /// When true, <details><summary>Title</summary>Body</details> is flattened into
    /// bold title + body instead of <blockquote expandable>.
    no_details: bool = false,
};

pub const LocalMedia = struct {
    path: []u8,
    caption: []u8,
};

pub const ExtractedMedia = struct {
    markdown: []u8,
    media: []LocalMedia,

    pub fn deinit(self: *ExtractedMedia, allocator: Allocator) void {
        allocator.free(self.markdown);
        for (self.media) |m| {
            allocator.free(m.path);
            allocator.free(m.caption);
        }
        allocator.free(self.media);
        self.* = undefined;
    }
};

/// Escape HTML special characters (&, <, >) for Telegram HTML parse mode.
pub fn escapeHtml(allocator: Allocator, text: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try appendEscapedHtml(allocator, &out, text);
    return out.toOwnedSlice(allocator);
}

pub fn appendEscapedHtml(allocator: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    try out.ensureUnusedCapacity(allocator, text.len);
    for (text) |c| {
        switch (c) {
            '&' => try out.appendSlice(allocator, "&amp;"),
            '<' => try out.appendSlice(allocator, "&lt;"),
            '>' => try out.appendSlice(allocator, "&gt;"),
            else => try out.append(allocator, c),
        }
    }
}

pub fn appendEscapedAttr(allocator: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    try out.ensureUnusedCapacity(allocator, text.len);
    for (text) |c| {
        switch (c) {
            '&' => try out.appendSlice(allocator, "&amp;"),
            '<' => try out.appendSlice(allocator, "&lt;"),
            '>' => try out.appendSlice(allocator, "&gt;"),
            '"' => try out.appendSlice(allocator, "&quot;"),
            else => try out.append(allocator, c),
        }
    }
}

/// Find matching closing delimiter run (exact length, not adjacent to same byte),
/// mirroring matchingRichMarker in rich_math.go.
fn matchingRichMarker(md: []const u8, start: usize, marker: []const u8) ?usize {
    var pos = start;
    while (pos < md.len) {
        const rel = std.mem.indexOf(u8, md[pos..], marker) orelse return null;
        const idx = pos + rel;
        const end = idx + marker.len;
        const prev_ok = (idx == 0) or (md[idx - 1] != marker[0]);
        const next_ok = (end == md.len) or (md[end] != marker[0]);
        if (prev_ok and next_ok) return idx;
        pos = end;
    }
    return null;
}

fn isSpaceByte(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\n' or b == '\r' or b == 0x0b or b == 0x0c;
}

fn isUnicodeSpace(cp: u21) bool {
    return switch (cp) {
        ' ', '\t', '\n', '\r', 0x0b, 0x0c, 0x85, 0xa0, 0x1680, 0x2000...0x200a, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

fn decodeFirstRune(s: []const u8) ?u21 {
    if (s.len == 0) return null;
    const len = std.unicode.utf8ByteSequenceLength(s[0]) catch return s[0];
    if (len > s.len) return s[0];
    return std.unicode.utf8Decode(s[0..len]) catch s[0];
}

fn decodeLastRune(s: []const u8) ?u21 {
    if (s.len == 0) return null;
    var i = s.len - 1;
    while (i > 0 and (s[i] & 0xC0) == 0x80) : (i -= 1) {}
    return decodeFirstRune(s[i..]);
}

/// Mirror of inlineRichMathEnd in rich_math.go:
/// Closing `$` must touch the expression (not preceded by whitespace) and cannot
/// start the next price (not followed by digit or `$`). Cannot cross newlines.
pub fn inlineRichMathEnd(md: []const u8, open: usize) ?usize {
    if (open + 1 >= md.len) return null;
    if (decodeFirstRune(md[open + 1 ..])) |first| {
        if (isUnicodeSpace(first)) return null;
    } else return null;

    var j = open + 1;
    while (j < md.len) : (j += 1) {
        switch (md[j]) {
            '\n', '\r' => return null,
            '\\' => {
                if (j + 1 < md.len and (md[j + 1] == '$' or md[j + 1] == '\\')) {
                    j += 1;
                }
            },
            '$' => {
                if (j == open + 1) return null;
                if (decodeLastRune(md[0..j])) |prev| {
                    if (isUnicodeSpace(prev)) return null;
                }
                if (j + 1 < md.len) {
                    if (decodeFirstRune(md[j + 1 ..])) |next| {
                        if ((next >= '0' and next <= '9') or next == '$') return null;
                    }
                }
                return j;
            },
            else => {},
        }
    }
    return null;
}

/// Port of normalizeRichMath from rich_math.go.
/// Translates `\( ... \)` -> `$...$`, `\[ ... \]` -> ```math fenced block,
/// escapes literal currency `$` (like `$100` or `$15 instead of $30`) to `\$`,
/// and leaves code spans/fences and native math untouched.
pub fn normalizeRichMath(allocator: Allocator, md: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < md.len) {
        // Preserve code spans/fences, including unfinished streaming fences.
        if (md[i] == '`' or (md[i] == '~' and std.mem.startsWith(u8, md[i..], "~~~"))) {
            var j = i + 1;
            while (j < md.len and md[j] == md[i]) : (j += 1) {}
            const marker = md[i..j];
            if (matchingRichMarker(md, j, marker)) |end| {
                try out.appendSlice(allocator, md[i .. end + marker.len]);
                i = end + marker.len;
            } else {
                try out.appendSlice(allocator, md[i..]);
                break;
            }
            continue;
        }
        if (std.mem.startsWith(u8, md[i..], "$$")) {
            if (matchingRichMarker(md, i + 2, "$$")) |end| {
                try out.appendSlice(allocator, md[i .. end + 2]);
                i = end + 2;
            } else {
                try out.appendSlice(allocator, md[i..]);
                break;
            }
            continue;
        }
        if (md[i] == '$') {
            if (inlineRichMathEnd(md, i)) |end| {
                try out.appendSlice(allocator, md[i .. end + 1]);
                i = end + 1;
            } else {
                try out.appendSlice(allocator, "\\$");
                i += 1;
            }
            continue;
        }
        if (md[i] == '\\' and i + 1 < md.len) {
            const close_delim: ?[]const u8 = switch (md[i + 1]) {
                '(' => "\\)",
                '[' => "\\]",
                else => null,
            };
            if (close_delim) |close| {
                if (std.mem.indexOf(u8, md[i + 2 ..], close)) |offset| {
                    const end = i + 2 + offset;
                    const body = std.mem.trim(u8, md[i + 2 .. end], " \t\r\n");
                    if (close[1] == ']') {
                        try out.appendSlice(allocator, "\n```math\n");
                        try out.appendSlice(allocator, body);
                        try out.appendSlice(allocator, "\n```\n");
                    } else {
                        try out.append(allocator, '$');
                        try out.appendSlice(allocator, body);
                        try out.append(allocator, '$');
                    }
                    i = end + 2;
                    continue;
                }
            }
            try out.appendSlice(allocator, md[i .. i + 2]);
            i += 2;
            continue;
        }
        try out.append(allocator, md[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn isHtmlDetailsTagLine(trimmed: []const u8) bool {
    return startsWithIgnoreCase(trimmed, "<details") or
        startsWithIgnoreCase(trimmed, "</details") or
        startsWithIgnoreCase(trimmed, "<summary") or
        startsWithIgnoreCase(trimmed, "</summary");
}

/// Port of markdownHardBreaks from rich.go.
pub fn markdownHardBreaks(allocator: Allocator, md: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);

    var it = std.mem.splitScalar(u8, md, '\n');
    while (it.next()) |line| {
        try lines.append(allocator, line);
    }

    var in_fence = false;
    for (lines.items, 0..) |line, idx| {
        if (idx > 0) try out.append(allocator, '\n');
        try out.appendSlice(allocator, line);

        if (idx + 1 >= lines.items.len) continue;

        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, trimmed, "```") or std.mem.startsWith(u8, trimmed, "~~~")) {
            in_fence = !in_fence;
            continue;
        }
        if (in_fence or trimmed.len == 0) continue;

        const next_trimmed = std.mem.trim(u8, lines.items[idx + 1], " \t\r");
        if (next_trimmed.len == 0) continue;
        if (isHtmlDetailsTagLine(trimmed) or isHtmlDetailsTagLine(next_trimmed)) continue;
        if (std.mem.endsWith(u8, line, "  ") or std.mem.endsWith(u8, line, "\\")) continue;

        try out.appendSlice(allocator, "  ");
    }
    return out.toOwnedSlice(allocator);
}

/// Port of prepareRichMarkdown from rich_math.go.
pub fn prepareRichMarkdown(allocator: Allocator, md: []const u8) Allocator.Error![]u8 {
    const math_norm = try normalizeRichMath(allocator, md);
    defer allocator.free(math_norm);
    return markdownHardBreaks(allocator, math_norm);
}

/// Flatten `<details><summary>Title</summary>Body</details>` into `**Title**\nBody`
/// for chats with `rich_no_details = true` (matches flattenRichDetails in rich.go).
pub fn flattenRichDetails(allocator: Allocator, md: []const u8) Allocator.Error![]u8 {
    if (indexOfIgnoreCase(md, 0, "<details") == null and indexOfIgnoreCase(md, 0, "<summary") == null) {
        return allocator.dupe(u8, md);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < md.len) {
        if (startsWithIgnoreCase(md[i..], "<details")) {
            const gt = std.mem.indexOfScalarPos(u8, md, i, '>') orelse {
                try out.appendSlice(allocator, md[i..]);
                break;
            };
            i = gt + 1;
            // Skip whitespace before optional <summary>
            var j = i;
            while (j < md.len and isSpaceByte(md[j])) : (j += 1) {}
            if (startsWithIgnoreCase(md[j..], "<summary")) {
                if (std.mem.indexOfScalarPos(u8, md, j, '>')) |s_gt| {
                    if (indexOfIgnoreCase(md, s_gt + 1, "</summary>")) |s_close| {
                        const title = std.mem.trim(u8, md[s_gt + 1 .. s_close], " \t\r\n");
                        if (title.len > 0) {
                            try out.appendSlice(allocator, "**");
                            try out.appendSlice(allocator, title);
                            try out.appendSlice(allocator, "**\n");
                        }
                        i = s_close + "</summary>".len;
                        continue;
                    }
                }
            }
            continue;
        }
        if (startsWithIgnoreCase(md[i..], "</details") or startsWithIgnoreCase(md[i..], "<summary") or startsWithIgnoreCase(md[i..], "</summary")) {
            if (std.mem.indexOfScalarPos(u8, md, i, '>')) |gt| {
                i = gt + 1;
                continue;
            }
        }
        try out.append(allocator, md[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

/// Extract local image references for Bot API 10.1 `sendRichMessage`:
/// when `upload` is true and the path is inside `allowed_dirs_csv`, rewrites
/// `![alt](/abs/path.png)` -> `![alt](tg://photo?id=mN)` and records `{id, path}`.
/// Disallowed paths (or when `upload == false`) degrade to `_alt_`.
pub fn extractRichLocalMedia(
    allocator: Allocator,
    io: Io,
    md: []const u8,
    allowed_dirs_csv: []const u8,
    upload: bool,
) Allocator.Error!ExtractedRichMedia {
    var allowed_dirs: std.ArrayList([]u8) = .empty;
    defer {
        for (allowed_dirs.items) |d| allocator.free(d);
        allowed_dirs.deinit(allocator);
    }

    if (upload) {
        var dir_it = std.mem.splitScalar(u8, allowed_dirs_csv, ',');
        while (dir_it.next()) |raw_dir| {
            const trimmed = std.mem.trim(u8, raw_dir, " \t\r\n");
            if (trimmed.len == 0 or trimmed[0] != '/') continue;
            if (hasParentTraversal(trimmed)) continue;
            const canonical: []u8 = blk: {
                if (Io.Dir.realPathFileAbsoluteAlloc(io, trimmed, allocator)) |rp| {
                    const clean = std.mem.trimEnd(u8, rp, "/");
                    const duped = try allocator.dupe(u8, if (clean.len == 0) "/" else clean);
                    allocator.free(rp);
                    break :blk duped;
                } else |_| {
                    const clean = std.mem.trimEnd(u8, trimmed, "/");
                    break :blk try allocator.dupe(u8, if (clean.len == 0) "/" else clean);
                }
            };
            try allowed_dirs.append(allocator, canonical);
        }
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var media_list: std.ArrayList(RichInlineMedia) = .empty;
    errdefer {
        for (media_list.items) |m| {
            allocator.free(m.id);
            allocator.free(m.path);
        }
        media_list.deinit(allocator);
    }

    var i: usize = 0;
    var in_fence = false;
    var at_line_start = true;
    while (i < md.len) {
        if (at_line_start) {
            const line_end = std.mem.indexOfScalarPos(u8, md, i, '\n') orelse md.len;
            const trimmed_line = std.mem.trim(u8, md[i..line_end], " \t\r");
            if (std.mem.startsWith(u8, trimmed_line, "```") or std.mem.startsWith(u8, trimmed_line, "~~~")) {
                in_fence = !in_fence;
                const slice_end = if (line_end < md.len) line_end + 1 else md.len;
                try out.appendSlice(allocator, md[i..slice_end]);
                i = slice_end;
                at_line_start = true;
                continue;
            }
        }
        if (!in_fence and md[i] == '`') {
            var j = i + 1;
            while (j < md.len and md[j] == '`') : (j += 1) {}
            const marker = md[i..j];
            if (matchingRichMarker(md, j, marker)) |end| {
                try out.appendSlice(allocator, md[i .. end + marker.len]);
                at_line_start = (md[end + marker.len - 1] == '\n');
                i = end + marker.len;
                continue;
            }
        }
        if (!in_fence and i + 4 < md.len and md[i] == '!' and md[i + 1] == '[') {
            if (parseLocalImageRef(md, i)) |ref| {
                const alt = std.mem.trim(u8, ref.alt, " \t\r\n");
                if (upload and media_list.items.len < rich_local_media_max) {
                    if (try resolveAllowedLocalMedia(allocator, io, allowed_dirs.items, ref.path)) |resolved_path| {
                        errdefer allocator.free(resolved_path);
                        const id = try std.fmt.allocPrint(allocator, "m{d}", .{media_list.items.len + 1});
                        errdefer allocator.free(id);
                        try media_list.append(allocator, .{ .id = id, .path = resolved_path });
                        try out.appendSlice(allocator, "![");
                        try out.appendSlice(allocator, alt);
                        try out.appendSlice(allocator, "](tg://photo?id=");
                        try out.appendSlice(allocator, id);
                        try out.append(allocator, ')');
                        i = ref.end;
                        at_line_start = false;
                        continue;
                    }
                }
                const fallback_alt = if (alt.len > 0) alt else "изображение";
                try out.append(allocator, '_');
                try out.appendSlice(allocator, fallback_alt);
                try out.append(allocator, '_');
                i = ref.end;
                at_line_start = false;
                continue;
            }
        }
        try out.append(allocator, md[i]);
        at_line_start = (md[i] == '\n');
        i += 1;
    }

    return .{
        .markdown = try out.toOwnedSlice(allocator),
        .media = try media_list.toOwnedSlice(allocator),
    };
}

/// Extract ```telegram-widget ... ``` blocks for Bot API 10.4 `sendWidget`.
pub fn extractTelegramWidgets(allocator: Allocator, md: []const u8) Allocator.Error!ExtractedWidgetsResult {
    if (std.mem.indexOf(u8, md, "telegram-widget") == null) {
        return .{
            .markdown = try allocator.dupe(u8, md),
            .widgets = try allocator.alloc(ExtractedWidget, 0),
        };
    }

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);
    var it = std.mem.splitScalar(u8, md, '\n');
    while (it.next()) |line| {
        const clean = if (line.len > 0 and line[line.len - 1] == '\r') line[0 .. line.len - 1] else line;
        try lines.append(allocator, clean);
    }

    var rem: std.ArrayList(u8) = .empty;
    defer rem.deinit(allocator);
    var widgets: std.ArrayList(ExtractedWidget) = .empty;
    errdefer {
        for (widgets.items) |*w| w.deinit(allocator);
        widgets.deinit(allocator);
    }

    var i: usize = 0;
    while (i < lines.items.len) {
        const trimmed = std.mem.trim(u8, lines.items[i], " \t");
        if (parseFenceOpen(trimmed)) |fence| {
            if (std.mem.eql(u8, fence.lang, "telegram-widget")) {
                var body: std.ArrayList(u8) = .empty;
                defer body.deinit(allocator);
                var j = i + 1;
                var closed = false;
                while (j < lines.items.len) : (j += 1) {
                    if (isFenceClose(std.mem.trim(u8, lines.items[j], " \t"), fence.char, fence.len)) {
                        closed = true;
                        break;
                    }
                    if (body.items.len > 0) try body.append(allocator, '\n');
                    try body.appendSlice(allocator, lines.items[j]);
                }
                if (closed) {
                    const attr_start = std.mem.indexOf(u8, trimmed, "telegram-widget").? + "telegram-widget".len;
                    const attrs = std.mem.trim(u8, trimmed[attr_start..], " \t");
                    var w = ExtractedWidget{
                        .html = try allocator.dupe(u8, std.mem.trim(u8, body.items, " \t\r\n")),
                    };
                    errdefer w.deinit(allocator);
                    try parseWidgetAttrs(allocator, attrs, &w);
                    try widgets.append(allocator, w);
                    i = j + 1;
                    continue;
                }
            }
        }
        if (rem.items.len > 0) try rem.append(allocator, '\n');
        try rem.appendSlice(allocator, lines.items[i]);
        i += 1;
    }

    return .{
        .markdown = try allocator.dupe(u8, std.mem.trim(u8, rem.items, " \t\r\n")),
        .widgets = try widgets.toOwnedSlice(allocator),
    };
}

fn parseWidgetAttrs(allocator: Allocator, s: []const u8, w: *ExtractedWidget) Allocator.Error!void {
    var i: usize = 0;
    while (i < s.len) {
        while (i < s.len and isSpaceByte(s[i])) : (i += 1) {}
        if (i >= s.len) break;
        const ks = i;
        while (i < s.len and s[i] != '=' and !isSpaceByte(s[i])) : (i += 1) {}
        const key = s[ks..i];
        if (i >= s.len or s[i] != '=') continue;
        i += 1;
        if (i >= s.len) break;

        var val_buf: std.ArrayList(u8) = .empty;
        defer val_buf.deinit(allocator);
        if (s[i] == '"' or s[i] == '\'') {
            const q = s[i];
            i += 1;
            while (i < s.len and s[i] != q) : (i += 1) {
                if (s[i] == '\\' and i + 1 < s.len) i += 1;
                try val_buf.append(allocator, s[i]);
            }
            if (i < s.len and s[i] == q) i += 1;
        } else {
            const vs = i;
            while (i < s.len and !isSpaceByte(s[i])) : (i += 1) {}
            try val_buf.appendSlice(allocator, s[vs..i]);
        }

        if (std.ascii.eqlIgnoreCase(key, "width")) {
            w.width = std.fmt.parseInt(u32, val_buf.items, 10) catch w.width;
        } else if (std.ascii.eqlIgnoreCase(key, "height")) {
            w.height = std.fmt.parseInt(u32, val_buf.items, 10) catch w.height;
        } else if (std.ascii.eqlIgnoreCase(key, "allow_queries")) {
            w.allow_queries = std.ascii.eqlIgnoreCase(val_buf.items, "true") or std.mem.eql(u8, val_buf.items, "1");
        } else if (std.ascii.eqlIgnoreCase(key, "caption")) {
            if (w.caption.len > 0) allocator.free(w.caption);
            w.caption = try allocator.dupe(u8, val_buf.items);
        } else if (std.ascii.eqlIgnoreCase(key, "public_data")) {
            if (w.public_data.len > 0) allocator.free(w.public_data);
            w.public_data = try allocator.dupe(u8, val_buf.items);
        } else if (std.ascii.eqlIgnoreCase(key, "chat_data")) {
            if (w.chat_data.len > 0) allocator.free(w.chat_data);
            w.chat_data = try allocator.dupe(u8, val_buf.items);
        }
    }
}

/// Split long Markdown into <= max_len chunks on paragraph/newline boundaries (used only >30k).
pub fn splitRichMarkdownChunks(allocator: Allocator, md: []const u8, max_len: usize) Allocator.Error![][]u8 {
    var chunks: std.ArrayList([]u8) = .empty;
    errdefer {
        for (chunks.items) |c| allocator.free(c);
        chunks.deinit(allocator);
    }
    if (md.len == 0) return chunks.toOwnedSlice(allocator);
    if (md.len <= max_len) {
        try chunks.append(allocator, try allocator.dupe(u8, md));
        return chunks.toOwnedSlice(allocator);
    }
    var rest = md;
    while (rest.len > 0) {
        if (rest.len <= max_len) {
            try chunks.append(allocator, try allocator.dupe(u8, std.mem.trim(u8, rest, "\n")));
            break;
        }
        var cut = max_len;
        while (cut > 0 and (rest[cut] & 0xC0) == 0x80) : (cut -= 1) {}
        const window = rest[0..cut];
        if (std.mem.lastIndexOf(u8, window, "\n\n")) |p| {
            if (p > max_len / 2) cut = p;
        } else if (std.mem.lastIndexOfScalar(u8, window, '\n')) |p| {
            if (p > max_len / 2) cut = p;
        }
        const piece = std.mem.trim(u8, rest[0..cut], "\n");
        if (piece.len > 0) try chunks.append(allocator, try allocator.dupe(u8, piece));
        rest = std.mem.trimStart(u8, rest[cut..], "\n");
    }
    return chunks.toOwnedSlice(allocator);
}

fn startsWithIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (haystack.len < needle.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[0..needle.len], needle);
}

fn indexOfIgnoreCase(haystack: []const u8, start: usize, needle: []const u8) ?usize {
    if (needle.len == 0) return start;
    if (start + needle.len > haystack.len) return null;
    var i = start;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) {
            return i;
        }
    }
    return null;
}

/// Check if a path has any `..` segment lexically.
fn hasParentTraversal(p: []const u8) bool {
    var it = std.mem.splitAny(u8, p, "/\\");
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return true;
    }
    return false;
}

fn isAllowedImageExt(p: []const u8) bool {
    const ext = std.fs.path.extension(p);
    return std.ascii.eqlIgnoreCase(ext, ".png") or
        std.ascii.eqlIgnoreCase(ext, ".jpg") or
        std.ascii.eqlIgnoreCase(ext, ".jpeg") or
        std.ascii.eqlIgnoreCase(ext, ".gif") or
        std.ascii.eqlIgnoreCase(ext, ".webp");
}

fn resolveAllowedLocalMedia(
    allocator: Allocator,
    io: Io,
    allowed_dirs: []const []const u8,
    raw_path: []const u8,
) Allocator.Error!?[]u8 {
    if (allowed_dirs.len == 0) return null;
    if (raw_path.len == 0 or raw_path[0] != '/') return null;
    if (hasParentTraversal(raw_path)) return null;
    if (!isAllowedImageExt(raw_path)) return null;

    const real_path = Io.Dir.realPathFileAbsoluteAlloc(io, raw_path, allocator) catch return null;
    errdefer allocator.free(real_path);

    const st = Io.Dir.cwd().statFile(io, real_path, .{}) catch {
        allocator.free(real_path);
        return null;
    };
    if (st.kind != .file or st.size == 0 or st.size > rich_local_media_max_size) {
        allocator.free(real_path);
        return null;
    }

    for (allowed_dirs) |dir| {
        if (dir.len == 0) continue;
        // Strict directory prefix check: real_path must be `<dir>/<rest>` (or `/<rest>` if dir == "/").
        if (std.mem.eql(u8, dir, "/")) {
            if (real_path.len > 1 and real_path[0] == '/') {
                const owned = try allocator.dupe(u8, real_path);
                allocator.free(real_path);
                return owned;
            }
        } else if (real_path.len > dir.len and
            std.mem.startsWith(u8, real_path, dir) and
            real_path[dir.len] == '/')
        {
            const owned = try allocator.dupe(u8, real_path);
            allocator.free(real_path);
            return owned;
        }
    }

    allocator.free(real_path);
    return null;
}

/// Extract local image references `![caption](/abs/path)` or `![caption](file:///abs/path)`
/// from Markdown. Only regular image files strictly inside one of the comma-separated
/// `allowed_dirs_csv` directories (with symlinks resolved and `..` traversal rejected) are
/// returned in `media`. Disallowed paths are degraded to `_caption_` and never added.
pub fn extractLocalMedia(
    allocator: Allocator,
    io: Io,
    md: []const u8,
    allowed_dirs_csv: []const u8,
) Allocator.Error!ExtractedMedia {
    var allowed_dirs: std.ArrayList([]u8) = .empty;
    defer {
        for (allowed_dirs.items) |d| allocator.free(d);
        allowed_dirs.deinit(allocator);
    }

    var dir_it = std.mem.splitScalar(u8, allowed_dirs_csv, ',');
    while (dir_it.next()) |raw_dir| {
        const trimmed = std.mem.trim(u8, raw_dir, " \t\r\n");
        if (trimmed.len == 0 or trimmed[0] != '/') continue;
        if (hasParentTraversal(trimmed)) continue;

        const canonical: []u8 = blk: {
            if (Io.Dir.realPathFileAbsoluteAlloc(io, trimmed, allocator)) |rp| {
                const clean = std.mem.trimEnd(u8, rp, "/");
                const duped = try allocator.dupe(u8, if (clean.len == 0) "/" else clean);
                allocator.free(rp);
                break :blk duped;
            } else |_| {
                const clean = std.mem.trimEnd(u8, trimmed, "/");
                break :blk try allocator.dupe(u8, if (clean.len == 0) "/" else clean);
            }
        };
        try allowed_dirs.append(allocator, canonical);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var media_list: std.ArrayList(LocalMedia) = .empty;
    errdefer {
        for (media_list.items) |m| {
            allocator.free(m.path);
            allocator.free(m.caption);
        }
        media_list.deinit(allocator);
    }

    var i: usize = 0;
    var in_fence = false;
    var at_line_start = true;
    while (i < md.len) {
        if (at_line_start) {
            const line_end = std.mem.indexOfScalarPos(u8, md, i, '\n') orelse md.len;
            const trimmed_line = std.mem.trim(u8, md[i..line_end], " \t\r");
            if (std.mem.startsWith(u8, trimmed_line, "```") or std.mem.startsWith(u8, trimmed_line, "~~~")) {
                in_fence = !in_fence;
                const slice_end = if (line_end < md.len) line_end + 1 else md.len;
                try out.appendSlice(allocator, md[i..slice_end]);
                i = slice_end;
                at_line_start = true;
                continue;
            }
        }

        if (!in_fence and md[i] == '`' ) {
            var j = i + 1;
            while (j < md.len and md[j] == '`') : (j += 1) {}
            const marker = md[i..j];
            if (matchingRichMarker(md, j, marker)) |end| {
                try out.appendSlice(allocator, md[i .. end + marker.len]);
                at_line_start = (md[end + marker.len - 1] == '\n');
                i = end + marker.len;
                continue;
            }
        }

        if (!in_fence and i + 4 < md.len and md[i] == '!' and md[i + 1] == '[') {
            if (parseLocalImageRef(md, i)) |ref| {
                const alt = std.mem.trim(u8, ref.alt, " \t\r\n");
                if (media_list.items.len < rich_local_media_max) {
                    if (try resolveAllowedLocalMedia(allocator, io, allowed_dirs.items, ref.path)) |resolved_path| {
                        const owned_caption = try allocator.dupe(u8, alt);
                        errdefer allocator.free(owned_caption);
                        try media_list.append(allocator, .{
                            .path = resolved_path,
                            .caption = owned_caption,
                        });
                        i = ref.end;
                        at_line_start = false;
                        continue;
                    }
                }
                // Disallowed or over-limit local path degrades to italic alt text.
                const fallback_alt = if (alt.len > 0) alt else "изображение";
                try out.append(allocator, '_');
                try out.appendSlice(allocator, fallback_alt);
                try out.append(allocator, '_');
                i = ref.end;
                at_line_start = false;
                continue;
            }
        }

        try out.append(allocator, md[i]);
        at_line_start = (md[i] == '\n');
        i += 1;
    }

    return .{
        .markdown = try out.toOwnedSlice(allocator),
        .media = try media_list.toOwnedSlice(allocator),
    };
}

const ImageRef = struct {
    alt: []const u8,
    path: []const u8,
    end: usize,
};

fn parseLocalImageRef(md: []const u8, start: usize) ?ImageRef {
    // Expects md[start..start+2] == "!["
    const close_bracket = std.mem.indexOfScalarPos(u8, md, start + 2, ']') orelse return null;
    if (close_bracket + 1 >= md.len or md[close_bracket + 1] != '(') return null;
    const url_start = close_bracket + 2;
    const close_paren = std.mem.indexOfScalarPos(u8, md, url_start, ')') orelse return null;
    const raw_url = md[url_start..close_paren];
    // Reject whitespace inside path
    for (raw_url) |c| {
        if (isSpaceByte(c)) return null;
    }
    const path = if (std.mem.startsWith(u8, raw_url, "file://"))
        raw_url["file://".len..]
    else
        raw_url;
    if (path.len == 0 or path[0] != '/') return null;
    return .{
        .alt = md[start + 2 .. close_bracket],
        .path = path,
        .end = close_paren + 1,
    };
}

/// Convert Markdown into Telegram-compatible HTML.
/// Supports fenced code blocks, inline code, headings, bold, italic, strikethrough,
/// links, blockquotes, Markdown tables (monospace <pre>), <details>/<summary>, and math/dollar preservation.
pub fn markdownToHtml(allocator: Allocator, md: []const u8, opts: RenderOptions) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(allocator);
    {
        var it = std.mem.splitScalar(u8, md, '\n');
        while (it.next()) |raw_line| {
            // Strip trailing \r for CRLF inputs
            const line = if (raw_line.len > 0 and raw_line[raw_line.len - 1] == '\r')
                raw_line[0 .. raw_line.len - 1]
            else
                raw_line;
            try lines.append(allocator, line);
        }
    }

    try renderBlockLines(allocator, &out, lines.items, opts);
    return out.toOwnedSlice(allocator);
}

fn renderBlockLines(
    allocator: Allocator,
    out: *std.ArrayList(u8),
    lines: []const []const u8,
    opts: RenderOptions,
) Allocator.Error!void {
    var i: usize = 0;
    while (i < lines.len) {
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') {
            try out.append(allocator, '\n');
        }

        const line = lines[i];
        const trimmed = std.mem.trim(u8, line, " \t");

        // 1. Fenced code block: ```lang or ~~~lang
        if (parseFenceOpen(trimmed)) |fence| {
            i += 1;
            var code_buf: std.ArrayList(u8) = .empty;
            defer code_buf.deinit(allocator);
            while (i < lines.len) {
                const cur_trimmed = std.mem.trim(u8, lines[i], " \t");
                if (isFenceClose(cur_trimmed, fence.char, fence.len)) {
                    i += 1;
                    break;
                }
                if (code_buf.items.len > 0) try code_buf.append(allocator, '\n');
                try code_buf.appendSlice(allocator, lines[i]);
                i += 1;
            }
            if (fence.lang.len > 0) {
                try out.appendSlice(allocator, "<pre><code class=\"language-");
                try appendEscapedAttr(allocator, out, fence.lang);
                try out.appendSlice(allocator, "\">");
            } else {
                try out.appendSlice(allocator, "<pre><code>");
            }
            try appendEscapedHtml(allocator, out, code_buf.items);
            try out.appendSlice(allocator, "</code></pre>");
            continue;
        }

        // 2. Display math block: $$ ... $$ or \[ ... \]
        if (std.mem.eql(u8, trimmed, "$$") or std.mem.eql(u8, trimmed, "\\[")) {
            const close_tok: []const u8 = if (trimmed[0] == '$') "$$" else "\\]";
            i += 1;
            var math_buf: std.ArrayList(u8) = .empty;
            defer math_buf.deinit(allocator);
            while (i < lines.len) {
                const cur_trimmed = std.mem.trim(u8, lines[i], " \t");
                if (std.mem.eql(u8, cur_trimmed, close_tok)) {
                    i += 1;
                    break;
                }
                if (math_buf.items.len > 0) try math_buf.append(allocator, '\n');
                try math_buf.appendSlice(allocator, lines[i]);
                i += 1;
            }
            try out.appendSlice(allocator, "<pre><code class=\"language-math\">");
            try appendEscapedHtml(allocator, out, math_buf.items);
            try out.appendSlice(allocator, "</code></pre>");
            continue;
        }

        // Single-line display math: $$formula$$ or \[formula\]
        if ((std.mem.startsWith(u8, trimmed, "$$") and std.mem.endsWith(u8, trimmed, "$$") and trimmed.len > 4) or
            (std.mem.startsWith(u8, trimmed, "\\[") and std.mem.endsWith(u8, trimmed, "\\]") and trimmed.len > 4))
        {
            const inner = std.mem.trim(u8, trimmed[2 .. trimmed.len - 2], " \t");
            try out.appendSlice(allocator, "<pre><code class=\"language-math\">");
            try appendEscapedHtml(allocator, out, inner);
            try out.appendSlice(allocator, "</code></pre>");
            i += 1;
            continue;
        }

        // 3. <details> ... </details> block (single-line or multi-line)
        if (startsWithIgnoreCase(trimmed, "<details")) {
            var block_buf: std.ArrayList(u8) = .empty;
            defer block_buf.deinit(allocator);
            var depth: usize = 0;
            while (i < lines.len) {
                const cur = lines[i];
                if (block_buf.items.len > 0) try block_buf.append(allocator, '\n');
                try block_buf.appendSlice(allocator, cur);
                depth += countTagOccurrences(cur, "<details");
                const closes = countTagOccurrences(cur, "</details");
                if (closes >= depth) {
                    i += 1;
                    break;
                }
                depth -= closes;
                i += 1;
            }
            try renderDetailsBlock(allocator, out, block_buf.items, opts);
            continue;
        }

        // 4. Markdown table: header row with `|` followed by separator row `|---|---|`
        if (i + 1 < lines.len and isTableRow(trimmed) and isTableSeparator(std.mem.trim(u8, lines[i + 1], " \t"))) {
            const start = i;
            i += 2;
            while (i < lines.len and isTableRow(std.mem.trim(u8, lines[i], " \t"))) : (i += 1) {}
            try renderTable(allocator, out, lines[start..i]);
            continue;
        }

        // 5. Blockquote: consecutive lines starting with `>`
        if (trimmed.len > 0 and trimmed[0] == '>') {
            var q_lines: std.ArrayList([]const u8) = .empty;
            defer q_lines.deinit(allocator);
            while (i < lines.len) {
                const qt = std.mem.trim(u8, lines[i], " \t");
                if (qt.len == 0 or qt[0] != '>') break;
                var content = qt[1..];
                if (content.len > 0 and content[0] == ' ') content = content[1..];
                try q_lines.append(allocator, content);
                i += 1;
            }
            try out.appendSlice(allocator, "<blockquote>");
            for (q_lines.items, 0..) |ql, qidx| {
                if (qidx > 0) try out.append(allocator, '\n');
                try renderInline(allocator, out, ql);
            }
            try out.appendSlice(allocator, "</blockquote>");
            continue;
        }

        // 6. Headings: `# .. ###### `
        if (parseHeading(trimmed)) |heading_text| {
            try out.appendSlice(allocator, "<b>");
            try renderInline(allocator, out, heading_text);
            try out.appendSlice(allocator, "</b>");
            i += 1;
            continue;
        }

        // 7. Blank line
        if (trimmed.len == 0) {
            try out.append(allocator, '\n');
            i += 1;
            continue;
        }

        // 8. Normal line (render inline Markdown)
        try renderInline(allocator, out, line);
        i += 1;
    }

    // Trim a single stray trailing newline if the input didn't end with one
    if (lines.len > 0 and lines[lines.len - 1].len > 0) {
        while (out.items.len > 0 and out.items[out.items.len - 1] == '\n') {
            _ = out.pop();
        }
    }
}

const FenceInfo = struct {
    char: u8,
    len: usize,
    lang: []const u8,
};

fn parseFenceOpen(trimmed: []const u8) ?FenceInfo {
    if (trimmed.len < 3) return null;
    const ch = trimmed[0];
    if (ch != '`' and ch != '~') return null;
    var n: usize = 0;
    while (n < trimmed.len and trimmed[n] == ch) : (n += 1) {}
    if (n < 3) return null;
    const rest = std.mem.trim(u8, trimmed[n..], " \t");
    // Info string for backtick fence cannot contain backticks
    if (ch == '`' and std.mem.indexOfScalar(u8, rest, '`') != null) return null;
    // Language is the first whitespace-delimited token
    const lang_end = std.mem.indexOfAny(u8, rest, " \t") orelse rest.len;
    return .{ .char = ch, .len = n, .lang = rest[0..lang_end] };
}

fn isFenceClose(trimmed: []const u8, ch: u8, min_len: usize) bool {
    if (trimmed.len < min_len) return false;
    var n: usize = 0;
    while (n < trimmed.len and trimmed[n] == ch) : (n += 1) {}
    if (n < min_len) return false;
    return std.mem.trim(u8, trimmed[n..], " \t").len == 0;
}

fn countTagOccurrences(s: []const u8, needle: []const u8) usize {
    var count: usize = 0;
    var pos: usize = 0;
    while (indexOfIgnoreCase(s, pos, needle)) |idx| {
        count += 1;
        pos = idx + needle.len;
    }
    return count;
}

fn renderDetailsBlock(
    allocator: Allocator,
    out: *std.ArrayList(u8),
    raw: []const u8,
    opts: RenderOptions,
) Allocator.Error!void {
    // Strip outer <details...> and </details>
    var inner = raw;
    if (indexOfIgnoreCase(inner, 0, "<details")) |open_idx| {
        if (std.mem.indexOfScalarPos(u8, inner, open_idx, '>')) |gt| {
            inner = inner[gt + 1 ..];
        }
    }
    if (lastIndexOfIgnoreCase(inner, "</details")) |close_idx| {
        inner = inner[0..close_idx];
    }

    var title: []const u8 = "";
    var body: []const u8 = inner;

    if (indexOfIgnoreCase(inner, 0, "<summary")) |sum_open| {
        if (std.mem.indexOfScalarPos(u8, inner, sum_open, '>')) |sum_gt| {
            if (indexOfIgnoreCase(inner, sum_gt + 1, "</summary>")) |sum_close| {
                title = std.mem.trim(u8, inner[sum_gt + 1 .. sum_close], " \t\r\n");
                body = inner[sum_close + "</summary>".len ..];
            }
        }
    }

    body = std.mem.trim(u8, body, " \t\r\n");

    const rendered_body = if (body.len > 0)
        try markdownToHtml(allocator, body, opts)
    else
        try allocator.dupe(u8, "");
    defer allocator.free(rendered_body);

    if (opts.no_details) {
        if (title.len > 0) {
            try out.appendSlice(allocator, "<b>");
            try renderInline(allocator, out, title);
            try out.appendSlice(allocator, "</b>");
            if (rendered_body.len > 0) {
                try out.append(allocator, '\n');
                try out.appendSlice(allocator, rendered_body);
            }
        } else {
            try out.appendSlice(allocator, rendered_body);
        }
    } else {
        try out.appendSlice(allocator, "<blockquote expandable>");
        if (title.len > 0) {
            try out.appendSlice(allocator, "<b>");
            try renderInline(allocator, out, title);
            try out.appendSlice(allocator, "</b>");
            if (rendered_body.len > 0) {
                try out.append(allocator, '\n');
                try out.appendSlice(allocator, rendered_body);
            }
        } else {
            try out.appendSlice(allocator, rendered_body);
        }
        try out.appendSlice(allocator, "</blockquote>");
    }
}

fn lastIndexOfIgnoreCase(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or needle.len > haystack.len) return null;
    var i: usize = haystack.len - needle.len;
    while (true) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return i;
        if (i == 0) break;
        i -= 1;
    }
    return null;
}

fn parseHeading(trimmed: []const u8) ?[]const u8 {
    if (trimmed.len < 2 or trimmed[0] != '#') return null;
    var n: usize = 0;
    while (n < trimmed.len and n < 6 and trimmed[n] == '#') : (n += 1) {}
    if (n >= trimmed.len or trimmed[n] != ' ') return null;
    const text = std.mem.trim(u8, trimmed[n + 1 ..], " \t");
    if (text.len == 0) return null;
    return text;
}

fn isTableRow(trimmed: []const u8) bool {
    return trimmed.len >= 3 and std.mem.indexOfScalar(u8, trimmed, '|') != null;
}

fn isTableSeparator(trimmed: []const u8) bool {
    if (trimmed.len < 3) return false;
    var has_dash = false;
    var has_pipe = false;
    for (trimmed) |c| {
        switch (c) {
            '-' => has_dash = true,
            '|' => has_pipe = true,
            ':', ' ', '\t' => {},
            else => return false,
        }
    }
    return has_dash and has_pipe;
}

fn splitTableCells(allocator: Allocator, line: []const u8) Allocator.Error!std.ArrayList([]const u8) {
    var cells: std.ArrayList([]const u8) = .empty;
    errdefer cells.deinit(allocator);
    var s = std.mem.trim(u8, line, " \t");
    if (s.len > 0 and s[0] == '|') s = s[1..];
    if (s.len > 0 and s[s.len - 1] == '|') s = s[0 .. s.len - 1];
    var it = std.mem.splitScalar(u8, s, '|');
    while (it.next()) |cell| {
        try cells.append(allocator, std.mem.trim(u8, cell, " \t"));
    }
    return cells;
}

fn utf8DisplayWidth(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

fn stripInlineMarkdownForPre(allocator: Allocator, raw: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < raw.len) {
        if (i + 1 < raw.len and ((raw[i] == '*' and raw[i + 1] == '*') or (raw[i] == '_' and raw[i + 1] == '_') or (raw[i] == '~' and raw[i + 1] == '~'))) {
            i += 2;
            continue;
        }
        if (raw[i] == '`' or raw[i] == '*') {
            i += 1;
            continue;
        }
        try out.append(allocator, raw[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn renderTable(
    allocator: Allocator,
    out: *std.ArrayList(u8),
    table_lines: []const []const u8,
) Allocator.Error!void {
    var rows: std.ArrayList(std.ArrayList([]u8)) = .empty;
    defer {
        for (rows.items) |*r| {
            for (r.items) |cell| allocator.free(cell);
            r.deinit(allocator);
        }
        rows.deinit(allocator);
    }

    var col_widths: std.ArrayList(usize) = .empty;
    defer col_widths.deinit(allocator);

    for (table_lines, 0..) |line, ridx| {
        if (ridx == 1) continue; // skip separator row
        var raw_cells = try splitTableCells(allocator, line);
        defer raw_cells.deinit(allocator);
        var clean_cells: std.ArrayList([]u8) = .empty;
        errdefer {
            for (clean_cells.items) |c| allocator.free(c);
            clean_cells.deinit(allocator);
        }
        for (raw_cells.items, 0..) |cell, cidx| {
            const stripped = try stripInlineMarkdownForPre(allocator, cell);
            try clean_cells.append(allocator, stripped);
            const w = utf8DisplayWidth(stripped);
            if (cidx >= col_widths.items.len) {
                try col_widths.append(allocator, w);
            } else if (w > col_widths.items[cidx]) {
                col_widths.items[cidx] = w;
            }
        }
        try rows.append(allocator, clean_cells);
    }

    try out.appendSlice(allocator, "<pre>");
    for (rows.items, 0..) |row, ridx| {
        if (ridx > 0) try out.append(allocator, '\n');
        for (col_widths.items, 0..) |cw, cidx| {
            if (cidx > 0) try out.appendSlice(allocator, " | ");
            const cell = if (cidx < row.items.len) row.items[cidx] else "";
            try appendEscapedHtml(allocator, out, cell);
            const w = utf8DisplayWidth(cell);
            if (cw > w and cidx + 1 < col_widths.items.len) {
                var pad: usize = 0;
                while (pad < cw - w) : (pad += 1) {
                    try out.append(allocator, ' ');
                }
            }
        }
        if (ridx == 0 and rows.items.len > 1) {
            try out.append(allocator, '\n');
            for (col_widths.items, 0..) |cw, cidx| {
                if (cidx > 0) try out.appendSlice(allocator, "-+-");
                var k: usize = 0;
                const dashes = @max(cw, 1);
                while (k < dashes) : (k += 1) {
                    try out.append(allocator, '-');
                }
            }
        }
    }
    try out.appendSlice(allocator, "</pre>");
}

fn isWordByte(b: u8) bool {
    return std.ascii.isAlphanumeric(b);
}

fn renderInline(allocator: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    var i: usize = 0;
    while (i < text.len) {
        // 1. Backslash escapes & inline LaTeX \(...\) / \[...\]
        if (text[i] == '\\' and i + 1 < text.len) {
            const next = text[i + 1];
            if (next == '(') {
                if (std.mem.indexOf(u8, text[i + 2 ..], "\\)")) |off| {
                    const formula = std.mem.trim(u8, text[i + 2 .. i + 2 + off], " \t");
                    try out.appendSlice(allocator, "<code>");
                    try appendEscapedHtml(allocator, out, formula);
                    try out.appendSlice(allocator, "</code>");
                    i = i + 2 + off + 2;
                    continue;
                }
            } else if (next == '[') {
                if (std.mem.indexOf(u8, text[i + 2 ..], "\\]")) |off| {
                    const formula = std.mem.trim(u8, text[i + 2 .. i + 2 + off], " \t");
                    try out.appendSlice(allocator, "<code>");
                    try appendEscapedHtml(allocator, out, formula);
                    try out.appendSlice(allocator, "</code>");
                    i = i + 2 + off + 2;
                    continue;
                }
            } else if (std.mem.indexOfScalar(u8, "\\`*_~[]()#$<>", next) != null) {
                try appendEscapedHtml(allocator, out, text[i + 1 .. i + 2]);
                i += 2;
                continue;
            }
        }

        // 2. Inline code `...` or ``...``
        if (text[i] == '`') {
            var j = i + 1;
            while (j < text.len and text[j] == '`') : (j += 1) {}
            const marker = text[i..j];
            if (matchingRichMarker(text, j, marker)) |end| {
                var code = text[j..end];
                if (code.len >= 2 and code[0] == ' ' and code[code.len - 1] == ' ' and marker.len > 1) {
                    code = code[1 .. code.len - 1];
                }
                try out.appendSlice(allocator, "<code>");
                try appendEscapedHtml(allocator, out, code);
                try out.appendSlice(allocator, "</code>");
                i = end + marker.len;
                continue;
            }
            try out.append(allocator, '`');
            i += 1;
            continue;
        }

        // 3. Inline math $$...$$ or $...$ (leaving literal $100 untouched!)
        if (text[i] == '$') {
            if (i + 1 < text.len and text[i + 1] == '$') {
                if (matchingRichMarker(text, i + 2, "$$")) |end| {
                    const formula = std.mem.trim(u8, text[i + 2 .. end], " \t");
                    try out.appendSlice(allocator, "<code>");
                    try appendEscapedHtml(allocator, out, formula);
                    try out.appendSlice(allocator, "</code>");
                    i = end + 2;
                    continue;
                }
            } else if (inlineRichMathEnd(text, i)) |end| {
                const formula = text[i + 1 .. end];
                try out.appendSlice(allocator, "<code>");
                try appendEscapedHtml(allocator, out, formula);
                try out.appendSlice(allocator, "</code>");
                i = end + 1;
                continue;
            }
            try out.append(allocator, '$');
            i += 1;
            continue;
        }

        // 4. Links: [label](url)
        if (text[i] == '[') {
            if (parseMarkdownLink(text, i)) |link| {
                try out.appendSlice(allocator, "<a href=\"");
                try appendEscapedAttr(allocator, out, link.url);
                try out.appendSlice(allocator, "\">");
                try renderInline(allocator, out, link.label);
                try out.appendSlice(allocator, "</a>");
                i = link.end;
                continue;
            }
        }

        // 5. Bold: **...** or __...__
        if (i + 1 < text.len and ((text[i] == '*' and text[i + 1] == '*') or (text[i] == '_' and text[i + 1] == '_'))) {
            const delim = text[i .. i + 2];
            const boundary_ok = (text[i] == '*') or (i == 0 or !isWordByte(text[i - 1]));
            if (boundary_ok) {
                if (findClosingDoubleDelim(text, i + 2, delim)) |end| {
                    try out.appendSlice(allocator, "<b>");
                    try renderInline(allocator, out, text[i + 2 .. end]);
                    try out.appendSlice(allocator, "</b>");
                    i = end + 2;
                    continue;
                }
            }
        }

        // 6. Strikethrough: ~~...~~
        if (i + 1 < text.len and text[i] == '~' and text[i + 1] == '~') {
            if (findClosingDoubleDelim(text, i + 2, "~~")) |end| {
                try out.appendSlice(allocator, "<s>");
                try renderInline(allocator, out, text[i + 2 .. end]);
                try out.appendSlice(allocator, "</s>");
                i = end + 2;
                continue;
            }
        }

        // 7. Italic: *...* or _..._
        if (text[i] == '*' or text[i] == '_') {
            const ch = text[i];
            const prev_ok = (ch == '*') or (i == 0 or !isWordByte(text[i - 1]));
            const next_ok = (i + 1 < text.len and !isSpaceByte(text[i + 1]) and text[i + 1] != ch);
            if (prev_ok and next_ok) {
                if (findClosingSingleDelim(text, i + 1, ch)) |end| {
                    try out.appendSlice(allocator, "<i>");
                    try renderInline(allocator, out, text[i + 1 .. end]);
                    try out.appendSlice(allocator, "</i>");
                    i = end + 1;
                    continue;
                }
            }
        }

        // 8. Ordinary character (HTML-escaped)
        try appendEscapedHtml(allocator, out, text[i .. i + 1]);
        i += 1;
    }
}

const MarkdownLink = struct {
    label: []const u8,
    url: []const u8,
    end: usize,
};

fn parseMarkdownLink(text: []const u8, start: usize) ?MarkdownLink {
    var depth: usize = 0;
    var j = start;
    var close_bracket: ?usize = null;
    while (j < text.len) : (j += 1) {
        if (text[j] == '\\' and j + 1 < text.len) {
            j += 1;
            continue;
        }
        if (text[j] == '[') {
            depth += 1;
        } else if (text[j] == ']') {
            depth -= 1;
            if (depth == 0) {
                close_bracket = j;
                break;
            }
        }
    }
    const cb = close_bracket orelse return null;
    if (cb + 1 >= text.len or text[cb + 1] != '(') return null;

    var pdepth: usize = 1;
    var k = cb + 2;
    while (k < text.len) : (k += 1) {
        if (text[k] == '\\' and k + 1 < text.len) {
            k += 1;
            continue;
        }
        if (text[k] == '(') {
            pdepth += 1;
        } else if (text[k] == ')') {
            pdepth -= 1;
            if (pdepth == 0) break;
        }
    }
    if (pdepth != 0) return null;
    const url = std.mem.trim(u8, text[cb + 2 .. k], " \t");
    if (url.len == 0) return null;
    // Allow http://, https://, tg://, mailto:
    const safe_scheme = startsWithIgnoreCase(url, "https://") or
        startsWithIgnoreCase(url, "http://") or
        startsWithIgnoreCase(url, "tg://") or
        startsWithIgnoreCase(url, "mailto:");
    if (!safe_scheme) return null;
    return .{
        .label = text[start + 1 .. cb],
        .url = url,
        .end = k + 1,
    };
}

fn findClosingDoubleDelim(text: []const u8, start: usize, delim: []const u8) ?usize {
    if (start >= text.len or isSpaceByte(text[start])) return null;
    var j = start;
    while (j + 1 < text.len) : (j += 1) {
        if (text[j] == '\\' and j + 1 < text.len) {
            j += 1;
            continue;
        }
        if (text[j] == '`') {
            var k = j + 1;
            while (k < text.len and text[k] == '`') : (k += 1) {}
            if (matchingRichMarker(text, k, text[j..k])) |end| {
                j = end + (k - j) - 1;
                continue;
            }
        }
        if (text[j] == delim[0] and text[j + 1] == delim[1]) {
            if (j > start and !isSpaceByte(text[j - 1])) {
                if (delim[0] == '_' and j + 2 < text.len and isWordByte(text[j + 2])) {
                    continue;
                }
                return j;
            }
        }
    }
    return null;
}

fn findClosingSingleDelim(text: []const u8, start: usize, ch: u8) ?usize {
    var j = start;
    while (j < text.len) : (j += 1) {
        if (text[j] == '\\' and j + 1 < text.len) {
            j += 1;
            continue;
        }
        if (text[j] == '`') {
            var k = j + 1;
            while (k < text.len and text[k] == '`') : (k += 1) {}
            if (matchingRichMarker(text, k, text[j..k])) |end| {
                j = end + (k - j) - 1;
                continue;
            }
        }
        if (text[j] == ch) {
            // Skip double delimiters (e.g. ** inside *...*)
            if (j + 1 < text.len and text[j + 1] == ch) {
                j += 1;
                continue;
            }
            if (j > start and !isSpaceByte(text[j - 1])) {
                if (ch == '_' and j + 1 < text.len and isWordByte(text[j + 1])) {
                    continue;
                }
                return j;
            }
        }
    }
    return null;
}

const OpenTag = struct {
    name: []const u8, // e.g. "b", "code", "pre", "blockquote", "a"
    open_html: []const u8, // e.g. "<code class=\"language-zig\">"
};

fn parseHtmlTagName(tag_slice: []const u8) ?struct { is_close: bool, name: []const u8 } {
    // Expects tag_slice starting with '<' and ending with '>'
    if (tag_slice.len < 3 or tag_slice[0] != '<' or tag_slice[tag_slice.len - 1] != '>') return null;
    var pos: usize = 1;
    var is_close = false;
    if (tag_slice[pos] == '/') {
        is_close = true;
        pos += 1;
    }
    const name_start = pos;
    while (pos < tag_slice.len - 1 and std.ascii.isAlphabetic(tag_slice[pos])) : (pos += 1) {}
    if (pos == name_start) return null;
    return .{
        .is_close = is_close,
        .name = tag_slice[name_start..pos],
    };
}

fn closingOverhead(stack: []const OpenTag) usize {
    var total: usize = 0;
    for (stack) |t| {
        // "</" + name + ">"
        total += 3 + t.name.len;
    }
    return total;
}

fn updateTagStack(allocator: Allocator, stack: *std.ArrayList(OpenTag), slice: []const u8) Allocator.Error!void {
    var i: usize = 0;
    while (i < slice.len) {
        if (slice[i] == '<') {
            if (std.mem.indexOfScalarPos(u8, slice, i + 1, '>')) |gt| {
                const tag_str = slice[i .. gt + 1];
                // Ignore self-closing tags like <br/>
                if (!(tag_str.len >= 3 and tag_str[tag_str.len - 2] == '/')) {
                    if (parseHtmlTagName(tag_str)) |info| {
                        if (info.is_close) {
                            // Pop matching tag from top
                            var idx = stack.items.len;
                            while (idx > 0) {
                                idx -= 1;
                                if (std.ascii.eqlIgnoreCase(stack.items[idx].name, info.name)) {
                                    _ = stack.orderedRemove(idx);
                                    break;
                                }
                            }
                        } else {
                            try stack.append(allocator, .{
                                .name = info.name,
                                .open_html = tag_str,
                            });
                        }
                    }
                }
                i = gt + 1;
                continue;
            }
        }
        i += 1;
    }
}

/// Safe Telegram HTML chunker: splits HTML into chunks of at most `max_len` bytes
/// (default 4096) on paragraph / newline / word boundaries, never breaking mid-tag,
/// mid-entity, or mid-UTF-8 codepoint, and always closing/re-opening active HTML tags
/// across chunk boundaries.
pub fn splitHtmlChunks(allocator: Allocator, html: []const u8, max_len: usize) Allocator.Error![][]u8 {
    const limit = if (max_len == 0) telegram_max_message_len else max_len;
    if (html.len == 0) {
        return allocator.alloc([]u8, 0);
    }
    if (html.len <= limit) {
        const one = try allocator.alloc([]u8, 1);
        errdefer allocator.free(one);
        one[0] = try allocator.dupe(u8, html);
        return one;
    }
    return splitHtmlChunksImpl(allocator, html, limit);
}

fn splitHtmlChunksImpl(allocator: Allocator, html: []const u8, limit: usize) Allocator.Error![][]u8 {
    var chunks: std.ArrayList([]u8) = .empty;
    errdefer {
        for (chunks.items) |c| allocator.free(c);
        chunks.deinit(allocator);
    }

    var active_tags: std.ArrayList(OpenTag) = .empty;
    defer active_tags.deinit(allocator);

    var pos: usize = 0;
    while (pos < html.len) {
        var prefix_len: usize = 0;
        for (active_tags.items) |t| prefix_len += t.open_html.len;

        if (prefix_len + (html.len - pos) <= limit) {
            var buf: std.ArrayList(u8) = .empty;
            errdefer buf.deinit(allocator);
            for (active_tags.items) |t| try buf.appendSlice(allocator, t.open_html);
            try buf.appendSlice(allocator, html[pos..]);
            try chunks.append(allocator, try buf.toOwnedSlice(allocator));
            break;
        }

        var scan_tags: std.ArrayList(OpenTag) = .empty;
        defer scan_tags.deinit(allocator);
        try scan_tags.appendSlice(allocator, active_tags.items);

        var cur = pos;
        var last_safe = pos;
        var best_para: ?usize = null;
        var best_nl: ?usize = null;
        var best_space: ?usize = null;

        while (cur < html.len) {
            if (html[cur] == '<') {
                if (std.mem.indexOfScalarPos(u8, html, cur + 1, '>')) |gt| {
                    const tag_str = html[cur .. gt + 1];
                    const next_cur = gt + 1;
                    var temp_close = closingOverhead(scan_tags.items);
                    var pushed: ?OpenTag = null;
                    var popped_idx: ?usize = null;
                    if (!(tag_str.len >= 3 and tag_str[tag_str.len - 2] == '/')) {
                        if (parseHtmlTagName(tag_str)) |info| {
                            if (info.is_close) {
                                var idx = scan_tags.items.len;
                                while (idx > 0) {
                                    idx -= 1;
                                    if (std.ascii.eqlIgnoreCase(scan_tags.items[idx].name, info.name)) {
                                        temp_close -= (3 + scan_tags.items[idx].name.len);
                                        popped_idx = idx;
                                        break;
                                    }
                                }
                            } else {
                                pushed = .{ .name = info.name, .open_html = tag_str };
                                temp_close += (3 + info.name.len);
                            }
                        }
                    }
                    if (prefix_len + (next_cur - pos) + temp_close > limit) {
                        break;
                    }
                    if (popped_idx) |pidx| {
                        _ = scan_tags.orderedRemove(pidx);
                    } else if (pushed) |pt| {
                        try scan_tags.append(allocator, pt);
                    }
                    cur = next_cur;
                    last_safe = cur;
                    continue;
                }
            }

            var next_cur = cur + 1;
            if (html[cur] == '&') {
                if (std.mem.indexOfScalarPos(u8, html, cur + 1, ';')) |semi| {
                    if (semi - cur <= 10) {
                        next_cur = semi + 1;
                    }
                }
            } else {
                const cp_len = std.unicode.utf8ByteSequenceLength(html[cur]) catch 1;
                next_cur = @min(cur + cp_len, html.len);
            }

            const close_len = closingOverhead(scan_tags.items);
            if (prefix_len + (next_cur - pos) + close_len > limit) {
                break;
            }

            const slice_len = next_cur - pos;
            if (slice_len * 4 >= limit) {
                if (html[cur] == '\n') {
                    best_nl = next_cur;
                    if (cur > pos and html[cur - 1] == '\n') {
                        best_para = next_cur;
                    }
                } else if (html[cur] == ' ') {
                    best_space = next_cur;
                }
            }

            cur = next_cur;
            last_safe = cur;
        }

        var split_at = best_para orelse best_nl orelse best_space orelse last_safe;
        if (split_at <= pos) {
            const cp_len = std.unicode.utf8ByteSequenceLength(html[pos]) catch 1;
            split_at = @min(pos + cp_len, html.len);
        }

        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(allocator);

        // 1. Re-open tags active at start of this chunk
        for (active_tags.items) |t| try buf.appendSlice(allocator, t.open_html);

        // 2. Append chunk body slice (trim trailing whitespace only if we didn't split inside <pre>)
        const chunk_body = html[pos..split_at];
        try buf.appendSlice(allocator, chunk_body);

        // 3. Update active_tags to reflect tags still open at split_at
        try updateTagStack(allocator, &active_tags, chunk_body);

        // 4. Close all still-open tags in LIFO order
        var idx = active_tags.items.len;
        while (idx > 0) {
            idx -= 1;
            try buf.appendSlice(allocator, "</");
            try buf.appendSlice(allocator, active_tags.items[idx].name);
            try buf.append(allocator, '>');
        }

        try chunks.append(allocator, try buf.toOwnedSlice(allocator));
        pos = split_at;
    }

    return chunks.toOwnedSlice(allocator);
}

// ============================================================================
// Unit Tests
// ============================================================================

test "escapeHtml escapes special characters" {
    const alloc = std.testing.allocator;
    const res = try escapeHtml(alloc, "a < b & c > d \"ok\"");
    defer alloc.free(res);
    try std.testing.expectEqualStrings("a &lt; b &amp; c &gt; d \"ok\"", res);
}

test "markdownToHtml basic formatting" {
    const alloc = std.testing.allocator;
    const input =
        \\# Heading One
        \\## Subheading
        \\Hello **bold**, *italic*, _also italic_, ~~strike~~, and `code <x>`.
        \\snake_case_name stays untouched.
        \\Visit [Zig](https://ziglang.org/?a=1&b=2).
    ;
    const html = try markdownToHtml(alloc, input, .{});
    defer alloc.free(html);

    try std.testing.expect(std.mem.indexOf(u8, html, "<b>Heading One</b>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<b>Subheading</b>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<b>bold</b>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<i>italic</i>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<i>also italic</i>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<s>strike</s>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<code>code &lt;x&gt;</code>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "snake_case_name") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<a href=\"https://ziglang.org/?a=1&amp;b=2\">Zig</a>") != null);
}

test "markdownToHtml fenced code block and blockquote" {
    const alloc = std.testing.allocator;
    const input =
        \\> Line 1 **quoted**
        \\> Line 2
        \\
        \\```zig
        \\const x = a < b && c > d;
        \\```
    ;
    const html = try markdownToHtml(alloc, input, .{});
    defer alloc.free(html);

    try std.testing.expect(std.mem.indexOf(u8, html, "<blockquote>Line 1 <b>quoted</b>\nLine 2</blockquote>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<pre><code class=\"language-zig\">const x = a &lt; b &amp;&amp; c &gt; d;</code></pre>") != null);
}

test "markdownToHtml markdown table renders monospace pre block" {
    const alloc = std.testing.allocator;
    const input =
        \\| Name | Score |
        \\| :--- | ---: |
        \\| Alice | 100 |
        \\| Bob | 42 |
    ;
    const html = try markdownToHtml(alloc, input, .{});
    defer alloc.free(html);

    try std.testing.expect(std.mem.startsWith(u8, html, "<pre>"));
    try std.testing.expect(std.mem.endsWith(u8, html, "</pre>"));
    try std.testing.expect(std.mem.indexOf(u8, html, "Alice | 100") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "Bob   | 42") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "------+------") != null or std.mem.indexOf(u8, html, "-----+-----") != null);
}

test "markdownToHtml details toggle (expandable vs flattened)" {
    const alloc = std.testing.allocator;
    const input =
        \\<details>
        \\<summary>Tool trace</summary>
        \\Ran `ls -la` with **ok**
        \\</details>
    ;

    const collapsed = try markdownToHtml(alloc, input, .{ .no_details = false });
    defer alloc.free(collapsed);
    try std.testing.expectEqualStrings(
        "<blockquote expandable><b>Tool trace</b>\nRan <code>ls -la</code> with <b>ok</b></blockquote>",
        collapsed,
    );

    const flat = try markdownToHtml(alloc, input, .{ .no_details = true });
    defer alloc.free(flat);
    try std.testing.expectEqualStrings(
        "<b>Tool trace</b>\nRan <code>ls -la</code> with <b>ok</b>",
        flat,
    );
}

test "math and currency dollar handling" {
    const alloc = std.testing.allocator;

    // normalizeRichMath parity with rich_math.go
    const norm = try normalizeRichMath(alloc, "Costs $15 instead of $30, formula \\(x^2 + y^2\\) and \\[a = b\\].");
    defer alloc.free(norm);
    try std.testing.expect(std.mem.indexOf(u8, norm, "\\$15 instead of \\$30") != null);
    try std.testing.expect(std.mem.indexOf(u8, norm, "$x^2 + y^2$") != null);
    try std.testing.expect(std.mem.indexOf(u8, norm, "```math\na = b\n```") != null);

    // HTML rendering: literal $100 and $15/$30 stay intact while inline math renders in <code>
    const html = try markdownToHtml(alloc, "Price is $100 or $15 instead of $30, while $x + y = z$ is math.", .{});
    defer alloc.free(html);
    try std.testing.expect(std.mem.indexOf(u8, html, "Price is $100 or $15 instead of $30") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "<code>x + y = z</code>") != null);
}

test "extractLocalMedia allows valid image and rejects path traversal and outside dirs" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Create allowed subdir and secret sibling dir
    try tmp.dir.createDirPath(io, "allowed");
    try tmp.dir.createDirPath(io, "secret");
    try tmp.dir.writeFile(io, .{ .sub_path = "allowed/chart.png", .data = "PNGDATA" });
    try tmp.dir.writeFile(io, .{ .sub_path = "secret/leak.png", .data = "SECRETPNG" });
    try tmp.dir.writeFile(io, .{ .sub_path = "allowed/notes.txt", .data = "NOTANIMAGE" });

    var base_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &base_buf);
    const base_path = base_buf[0..base_len];

    const allowed_dir = try std.fmt.allocPrint(alloc, "{s}/allowed", .{base_path});
    defer alloc.free(allowed_dir);

    const md = try std.fmt.allocPrint(
        alloc,
        "Good: ![Sales Chart]({s}/allowed/chart.png)\n" ++
            "Traversal: ![Hack]({s}/allowed/../secret/leak.png)\n" ++
            "Outside: ![Outside]({s}/secret/leak.png)\n" ++
            "WrongExt: ![Txt]({s}/allowed/notes.txt)\n",
        .{ base_path, base_path, base_path, base_path },
    );
    defer alloc.free(md);

    var extracted = try extractLocalMedia(alloc, io, md, allowed_dir);
    defer extracted.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), extracted.media.len);
    try std.testing.expectEqualStrings("Sales Chart", extracted.media[0].caption);
    try std.testing.expect(std.mem.endsWith(u8, extracted.media[0].path, "/allowed/chart.png"));

    // Disallowed images degraded to italic alt text
    try std.testing.expect(std.mem.indexOf(u8, extracted.markdown, "_Hack_") != null);
    try std.testing.expect(std.mem.indexOf(u8, extracted.markdown, "_Outside_") != null);
    try std.testing.expect(std.mem.indexOf(u8, extracted.markdown, "_Txt_") != null);
    // Allowed image path removed from markdown
    try std.testing.expect(std.mem.indexOf(u8, extracted.markdown, "chart.png") == null);

    // Symlink escape inside allowed dir pointing to secret/leak.png MUST be rejected
    try tmp.dir.symLink(io, "../secret/leak.png", "allowed/escape.png", .{});
    const sym_md = try std.fmt.allocPrint(alloc, "![Sym]({s}/allowed/escape.png)", .{base_path});
    defer alloc.free(sym_md);
    var sym_res = try extractLocalMedia(alloc, io, sym_md, allowed_dir);
    defer sym_res.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), sym_res.media.len);
    try std.testing.expectEqualStrings("_Sym_", sym_res.markdown);
}

test "splitHtmlChunks preserves tag balance and respects max_len" {
    const alloc = std.testing.allocator;
    const html =
        "<b>Important header</b>\n\n" ++
        "<pre><code class=\"language-zig\">const line1 = 1;\nconst line2 = 2;\nconst line3 = 3;\nconst line4 = 4;\nconst line5 = 5;</code></pre>\n\n" ++
        "<blockquote expandable>See <a href=\"https://example.com/docs\">this very detailed documentation link</a> for details.</blockquote>";

    const chunks = try splitHtmlChunks(alloc, html, 110);
    defer {
        for (chunks) |c| alloc.free(c);
        alloc.free(chunks);
    }

    try std.testing.expect(chunks.len >= 3);
    for (chunks) |chunk| {
        try std.testing.expect(chunk.len <= 110);
        // Verify tag stack is completely balanced in every single chunk!
        var stack: std.ArrayList(OpenTag) = .empty;
        defer stack.deinit(alloc);
        try updateTagStack(alloc, &stack, chunk);
        try std.testing.expectEqual(@as(usize, 0), stack.items.len);
    }
}

test "Bot API 10.1 rich helpers: flattenRichDetails, extractTelegramWidgets, splitRichMarkdownChunks, clean table HTML fallback" {
    const alloc = std.testing.allocator;

    const flattened = try flattenRichDetails(alloc, "<details>\n<summary>Steps</summary>\nLine 1\n</details>\nDone");
    defer alloc.free(flattened);
    try std.testing.expect(std.mem.indexOf(u8, flattened, "**Steps**\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, flattened, "<details>") == null);

    const widget_md = "Intro\n\n```telegram-widget width=360 height=200 caption=\"Demo\"\n<h1>Hi</h1>\n```\n\nOutro";
    var wres = try extractTelegramWidgets(alloc, widget_md);
    defer wres.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), wres.widgets.len);
    try std.testing.expectEqual(@as(u32, 360), wres.widgets[0].width);
    try std.testing.expectEqual(@as(u32, 200), wres.widgets[0].height);
    try std.testing.expectEqualStrings("Demo", wres.widgets[0].caption);
    try std.testing.expectEqualStrings("<h1>Hi</h1>", wres.widgets[0].html);
    try std.testing.expect(std.mem.indexOf(u8, wres.markdown, "Intro") != null);
    try std.testing.expect(std.mem.indexOf(u8, wres.markdown, "Outro") != null);
    try std.testing.expect(std.mem.indexOf(u8, wres.markdown, "telegram-widget") == null);

    // HTML fallback table strips raw inline markdown markers instead of printing literal ** or `
    const tbl_md = "| Item | Amount |\n|---|---|\n| **Total** | `56 400` |";
    const tbl_html = try markdownToHtml(alloc, tbl_md, .{});
    defer alloc.free(tbl_html);
    try std.testing.expect(std.mem.indexOf(u8, tbl_html, "**Total**") == null);
    try std.testing.expect(std.mem.indexOf(u8, tbl_html, "`56 400`") == null);
    try std.testing.expect(std.mem.indexOf(u8, tbl_html, "Total") != null);
    try std.testing.expect(std.mem.indexOf(u8, tbl_html, "56 400") != null);

    const md_chunks = try splitRichMarkdownChunks(alloc, "Para 1\n\nPara 2\n\nPara 3", 10);
    defer {
        for (md_chunks) |c| alloc.free(c);
        alloc.free(md_chunks);
    }
    try std.testing.expectEqual(@as(usize, 3), md_chunks.len);
}
