const std = @import("std");

const inline_audio_limit: usize = 12 * 1024 * 1024;
const max_request_body_bytes: usize = 64 * 1024 * 1024;
const max_vocab_terms: usize = 1000;
const gemini_interactions_url = "https://generativelanguage.googleapis.com/v1beta/interactions";
const gemini_upload_url = "https://generativelanguage.googleapis.com/upload/v1beta/files";

pub const Config = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 17432,
    gemini_api_key: []const u8 = "",
    vocab_file: []const u8 = "",
    gemini_model: []const u8 = "gemini-3.5-transcribe",
    gemini_max_sec: u32 = 180,
    gigaam_bin: []const u8 = "",
    models_dir: []const u8 = "",
    ort_lib: []const u8 = "",
    gigaam_worker: []const u8 = "scripts/gigaam-oneshot.py",
    gigaam_python: []const u8 = "python3",
    state_dir: []const u8 = "/tmp",
    ffmpeg_bin: []const u8 = "ffmpeg",
    owned_strings: std.ArrayList([]u8) = .empty,

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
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

        if (env.get("ASR_HOST")) |v| {
            const trimmed = std.mem.trim(u8, v, " \t\r\n");
            if (trimmed.len > 0) cfg.host = try cfg.dupeOwned(allocator, trimmed);
        }
        if (env.get("ASR_PORT")) |v| {
            const trimmed = std.mem.trim(u8, v, " \t\r\n");
            if (trimmed.len > 0) cfg.port = std.fmt.parseInt(u16, trimmed, 10) catch 17432;
        }
        if (env.get("ASR_GEMINI_MODEL")) |v| {
            const trimmed = std.mem.trim(u8, v, " \t\r\n");
            if (trimmed.len > 0) cfg.gemini_model = try cfg.dupeOwned(allocator, trimmed);
        }
        if (env.get("ASR_GEMINI_MAX_SEC")) |v| {
            const trimmed = std.mem.trim(u8, v, " \t\r\n");
            if (trimmed.len > 0) cfg.gemini_max_sec = std.fmt.parseInt(u32, trimmed, 10) catch 180;
        }
        if (env.get("ASR_GIGAAM_BIN")) |v| {
            const trimmed = std.mem.trim(u8, v, " \t\r\n");
            if (trimmed.len > 0) cfg.gigaam_bin = try cfg.expandHome(allocator, home, trimmed);
        }
        if (env.get("ASR_MODELS_DIR")) |v| {
            const trimmed = std.mem.trim(u8, v, " \t\r\n");
            if (trimmed.len > 0) cfg.models_dir = try cfg.expandHome(allocator, home, trimmed);
        }
        if (env.get("ASR_ORT_LIB")) |v| {
            const trimmed = std.mem.trim(u8, v, " \t\r\n");
            if (trimmed.len > 0) cfg.ort_lib = try cfg.expandHome(allocator, home, trimmed);
        }
        if (env.get("ASR_GIGAAM_WORKER")) |v| {
            const trimmed = std.mem.trim(u8, v, " \t\r\n");
            if (trimmed.len > 0) cfg.gigaam_worker = try cfg.expandHome(allocator, home, trimmed);
        }
        if (env.get("ASR_GIGAAM_PYTHON")) |v| {
            const trimmed = std.mem.trim(u8, v, " \t\r\n");
            if (trimmed.len > 0) cfg.gigaam_python = try cfg.expandHome(allocator, home, trimmed);
        }
        if (env.get("ASR_STATE_DIR")) |v| {
            const trimmed = std.mem.trim(u8, v, " \t\r\n");
            if (trimmed.len > 0) cfg.state_dir = try cfg.expandHome(allocator, home, trimmed);
        }
        if (env.get("ASR_FFMPEG_BIN")) |v| {
            const trimmed = std.mem.trim(u8, v, " \t\r\n");
            if (trimmed.len > 0) cfg.ffmpeg_bin = try cfg.expandHome(allocator, home, trimmed);
        }

        const vocab_raw = env.get("ASR_VOCAB_FILE") orelse "~/.config/asr/vocab.txt";
        cfg.vocab_file = try cfg.expandHome(allocator, home, std.mem.trim(u8, vocab_raw, " \t\r\n"));

        if (env.get("GEMINI_API_KEY")) |v| {
            const trimmed = std.mem.trim(u8, v, " \t\r\n");
            if (trimmed.len > 0) {
                cfg.gemini_api_key = try cfg.dupeOwned(allocator, trimmed);
            }
        }
        if (cfg.gemini_api_key.len == 0) {
            const key_file_raw = env.get("ASR_KEY_FILE") orelse "~/.config/asr/gemini_api_key";
            const key_path = try cfg.expandHome(allocator, home, std.mem.trim(u8, key_file_raw, " \t\r\n"));
            if (readOptionalFile(allocator, io, key_path, 4096)) |key_bytes| {
                defer allocator.free(key_bytes);
                const trimmed = std.mem.trim(u8, key_bytes, " \t\r\n");
                if (trimmed.len > 0) {
                    cfg.gemini_api_key = try cfg.dupeOwned(allocator, trimmed);
                }
            }
        }

        return cfg;
    }
};

fn readOptionalFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8, limit_bytes: usize) ?[]u8 {
    if (path.len == 0) return null;
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(limit_bytes)) catch null;
}

pub const VocabCache = struct {
    mutex: std.Io.Mutex = .init,
    last_mtime_ns: ?i96 = null,
    terms: [][]u8 = &.{},

    pub fn deinit(self: *VocabCache, allocator: std.mem.Allocator) void {
        freeTerms(allocator, self.terms);
        self.terms = &.{};
        self.last_mtime_ns = null;
    }

    /// Hot-reloads `vocab_path` when file mtime changes and returns cloned terms.
    /// Caller owns the returned slice and each string inside it.
    pub fn getTerms(self: *VocabCache, allocator: std.mem.Allocator, io: std.Io, vocab_path: []const u8) ![][]u8 {
        if (vocab_path.len == 0) return allocator.alloc([]u8, 0);

        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const stat = std.Io.Dir.cwd().statFile(io, vocab_path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                if (self.terms.len > 0) {
                    freeTerms(allocator, self.terms);
                    self.terms = &.{};
                }
                self.last_mtime_ns = null;
                return allocator.alloc([]u8, 0);
            },
            else => {
                return cloneTerms(allocator, self.terms);
            },
        };

        const mtime_ns = stat.mtime.nanoseconds;
        if (self.last_mtime_ns == null or self.last_mtime_ns.? != mtime_ns) {
            if (std.Io.Dir.cwd().readFileAlloc(io, vocab_path, allocator, .limited(1024 * 1024))) |contents| {
                defer allocator.free(contents);
                const new_terms = try parseVocab(allocator, contents);
                freeTerms(allocator, self.terms);
                self.terms = new_terms;
                self.last_mtime_ns = mtime_ns;
            } else |_| {}
        }

        return cloneTerms(allocator, self.terms);
    }
};

pub fn freeTerms(allocator: std.mem.Allocator, terms: []const []u8) void {
    for (terms) |t| allocator.free(t);
    if (terms.len > 0) allocator.free(terms);
}

fn cloneTerms(allocator: std.mem.Allocator, terms: []const []const u8) ![][]u8 {
    var out = try allocator.alloc([]u8, terms.len);
    var initialized: usize = 0;
    errdefer {
        for (out[0..initialized]) |t| allocator.free(t);
        allocator.free(out);
    }
    for (terms, 0..) |t, i| {
        out[i] = try allocator.dupe(u8, t);
        initialized += 1;
    }
    return out;
}

/// Parses up to 1000 non-empty, non-comment (`#`) vocabulary lines.
pub fn parseVocab(allocator: std.mem.Allocator, contents: []const u8) ![][]u8 {
    var list: std.ArrayList([]u8) = .empty;
    errdefer {
        for (list.items) |item| allocator.free(item);
        list.deinit(allocator);
    }

    var it = std.mem.splitScalar(u8, contents, '\n');
    while (it.next()) |raw_line| {
        const trimmed = std.mem.trim(u8, raw_line, " \t\r");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        try list.append(allocator, try allocator.dupe(u8, trimmed));
        if (list.items.len >= max_vocab_terms) break;
    }
    return list.toOwnedSlice(allocator);
}

pub const AudioFormat = struct {
    mime_type: []const u8,
    ext: []const u8,
};

/// Magic-byte detection matching asr-server.py: OGG, FLAC, and MP3.
pub fn detectAudioMagic(bytes: []const u8) ?AudioFormat {
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "OggS")) {
        return .{ .mime_type = "audio/ogg", .ext = ".ogg" };
    }
    if (bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "fLaC")) {
        return .{ .mime_type = "audio/flac", .ext = ".flac" };
    }
    if (bytes.len >= 3 and std.mem.eql(u8, bytes[0..3], "ID3")) {
        return .{ .mime_type = "audio/mp3", .ext = ".mp3" };
    }
    if (bytes.len >= 2 and bytes[0] == 0xFF and (bytes[1] & 0xE0) == 0xE0) {
        return .{ .mime_type = "audio/mp3", .ext = ".mp3" };
    }
    return null;
}

/// Estimates duration in seconds for OGG Opus audio by scanning the last `OggS` page granule position.
pub fn estimateOggOpusSeconds(bytes: []const u8) ?u32 {
    if (bytes.len < 27) return null;
    if (!std.mem.eql(u8, bytes[0..4], "OggS")) return null;
    const pos = std.mem.lastIndexOf(u8, bytes, "OggS") orelse return null;
    if (pos + 14 > bytes.len) return null;
    const granule = std.mem.readInt(u64, bytes[pos + 6 ..][0..8], .little);
    if (granule == std.math.maxInt(u64)) return null;
    return @intCast(@min(granule / 48000, std.math.maxInt(u32)));
}

pub const MultipartFields = struct {
    file_bytes: []const u8 = &.{},
    filename: []const u8 = "",
    model: []const u8 = "",
    response_format: []const u8 = "json",
    language: []const u8 = "",
};

pub const MultipartError = error{
    InvalidContentType,
    MissingBoundary,
    InvalidMultipartBody,
    MissingAudioFile,
};

/// Extracts the `boundary` parameter from a `multipart/form-data` Content-Type header.
pub fn extractMultipartBoundary(content_type: []const u8) MultipartError![]const u8 {
    var parts = std.mem.splitScalar(u8, content_type, ';');
    const media_type = std.mem.trim(u8, parts.next() orelse return error.InvalidContentType, " \t");
    if (!std.ascii.eqlIgnoreCase(media_type, "multipart/form-data")) {
        return error.InvalidContentType;
    }

    while (parts.next()) |param_raw| {
        const param = std.mem.trim(u8, param_raw, " \t");
        if (param.len < "boundary=".len) continue;
        if (!std.ascii.eqlIgnoreCase(param[0.."boundary=".len], "boundary=")) continue;
        var val = std.mem.trim(u8, param["boundary=".len..], " \t");
        if (val.len >= 2 and val[0] == '"' and val[val.len - 1] == '"') {
            val = val[1 .. val.len - 1];
        }
        if (val.len == 0) return error.MissingBoundary;
        return val;
    }
    return error.MissingBoundary;
}

fn extractDispositionAttr(header_line: []const u8, attr_name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, header_line, ';');
    while (it.next()) |seg_raw| {
        const seg = std.mem.trim(u8, seg_raw, " \t");
        if (seg.len <= attr_name.len + 1) continue;
        if (!std.ascii.eqlIgnoreCase(seg[0..attr_name.len], attr_name)) continue;
        if (seg[attr_name.len] != '=') continue;
        var val = std.mem.trim(u8, seg[attr_name.len + 1 ..], " \t");
        if (val.len >= 2 and val[0] == '"' and val[val.len - 1] == '"') {
            val = val[1 .. val.len - 1];
        }
        return val;
    }
    return null;
}

/// Zero-copy `multipart/form-data` parser for `/v1/audio/transcriptions`.
pub fn parseMultipartForm(content_type: []const u8, body: []const u8) MultipartError!MultipartFields {
    const boundary = try extractMultipartBoundary(content_type);
    var fields: MultipartFields = .{};

    var dash_boundary_buf: [256]u8 = undefined;
    if (boundary.len + 2 > dash_boundary_buf.len) return error.MissingBoundary;
    dash_boundary_buf[0] = '-';
    dash_boundary_buf[1] = '-';
    @memcpy(dash_boundary_buf[2..][0..boundary.len], boundary);
    const dash_boundary = dash_boundary_buf[0 .. boundary.len + 2];

    const first_idx = std.mem.indexOf(u8, body, dash_boundary) orelse return error.InvalidMultipartBody;
    var cursor = first_idx + dash_boundary.len;

    while (cursor < body.len) {
        if (cursor + 2 <= body.len and std.mem.eql(u8, body[cursor .. cursor + 2], "--")) {
            break;
        }
        if (cursor + 2 <= body.len and std.mem.eql(u8, body[cursor .. cursor + 2], "\r\n")) {
            cursor += 2;
        } else if (cursor < body.len and body[cursor] == '\n') {
            cursor += 1;
        } else {
            return error.InvalidMultipartBody;
        }

        const header_sep_crlf = std.mem.indexOfPos(u8, body, cursor, "\r\n\r\n");
        const header_sep_lf = std.mem.indexOfPos(u8, body, cursor, "\n\n");
        const part_headers_end: usize, const content_start: usize = blk: {
            if (header_sep_crlf) |p| {
                if (header_sep_lf) |q| {
                    if (q < p) break :blk .{ q, q + 2 };
                }
                break :blk .{ p, p + 4 };
            } else if (header_sep_lf) |q| {
                break :blk .{ q, q + 2 };
            } else {
                return error.InvalidMultipartBody;
            }
        };

        const headers_block = body[cursor..part_headers_end];
        var field_name: ?[]const u8 = null;
        var file_name: ?[]const u8 = null;

        var h_it = std.mem.splitScalar(u8, headers_block, '\n');
        while (h_it.next()) |raw_h| {
            const line = std.mem.trimEnd(u8, raw_h, "\r");
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const h_name = std.mem.trim(u8, line[0..colon], " \t");
            const h_val = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(h_name, "content-disposition")) {
                field_name = extractDispositionAttr(h_val, "name");
                file_name = extractDispositionAttr(h_val, "filename");
            }
        }

        const next_boundary = std.mem.indexOfPos(u8, body, content_start, dash_boundary) orelse
            return error.InvalidMultipartBody;

        var content_end = next_boundary;
        if (content_end >= content_start + 2 and std.mem.eql(u8, body[content_end - 2 .. content_end], "\r\n")) {
            content_end -= 2;
        } else if (content_end >= content_start + 1 and body[content_end - 1] == '\n') {
            content_end -= 1;
        }

        const part_data = body[content_start..content_end];
        if (field_name) |name| {
            if (std.mem.eql(u8, name, "file")) {
                fields.file_bytes = part_data;
                if (file_name) |fn_val| fields.filename = fn_val;
            } else if (std.mem.eql(u8, name, "model")) {
                fields.model = std.mem.trim(u8, part_data, " \t\r\n");
            } else if (std.mem.eql(u8, name, "response_format")) {
                fields.response_format = std.mem.trim(u8, part_data, " \t\r\n");
            } else if (std.mem.eql(u8, name, "language")) {
                fields.language = std.mem.trim(u8, part_data, " \t\r\n");
            }
        }

        cursor = next_boundary + dash_boundary.len;
    }

    if (fields.file_bytes.len == 0) return error.MissingAudioFile;
    return fields;
}

/// Extracts transcribed text from a Gemini Interactions JSON response (`steps[].content[].text` or `outputs[].text`).
pub fn extractGeminiText(allocator: std.mem.Allocator, json_bytes: []const u8) ![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, json_bytes, .{}) catch {
        return error.InvalidGeminiResponse;
    };
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidGeminiResponse;
    const root = parsed.value.object;

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const w = &out.writer;

    // 1. Check steps[].content[].text
    if (root.get("steps")) |steps_val| {
        if (steps_val == .array) {
            for (steps_val.array.items) |step| {
                if (step != .object) continue;
                const content_val = step.object.get("content") orelse continue;
                try appendContentArrayText(w, content_val);
            }
        }
    }

    // 2. Check outputs[].text (or outputs[].content[].text)
    if (out.written().len == 0) {
        if (root.get("outputs")) |outputs_val| {
            if (outputs_val == .array) {
                try appendContentArrayText(w, outputs_val);
            }
        }
    }

    // 3. Fallback top-level output_text / text
    if (out.written().len == 0) {
        if (root.get("output_text")) |ot| {
            if (ot == .string) try w.writeAll(ot.string);
        } else if (root.get("text")) |t| {
            if (t == .string) try w.writeAll(t.string);
        }
    }

    const trimmed = std.mem.trim(u8, out.written(), " \t\r\n");
    if (trimmed.len == 0) {
        // Silent audio returns status="completed" with 0 output tokens and no outputs/steps.
        if (root.get("status")) |st| {
            if (st == .string and std.mem.eql(u8, st.string, "completed")) {
                return allocator.dupe(u8, "");
            }
        }
        if (root.get("outputs") != null or root.get("steps") != null) {
            return allocator.dupe(u8, "");
        }
        return error.InvalidGeminiResponse;
    }
    return allocator.dupe(u8, trimmed);
}

fn appendContentArrayText(w: *std.Io.Writer, arr_val: std.json.Value) !void {
    if (arr_val != .array) return;
    for (arr_val.array.items) |item| {
        if (item != .object) continue;
        if (item.object.get("type")) |type_val| {
            if (type_val == .string and !std.mem.eql(u8, type_val.string, "text")) {
                continue;
            }
        }
        if (item.object.get("text")) |text_val| {
            if (text_val == .string and text_val.string.len > 0) {
                if (w.end > 0) try w.writeByte(' ');
                try w.writeAll(text_val.string);
            }
        }
        if (item.object.get("content")) |nested| {
            try appendContentArrayText(w, nested);
        }
    }
}

const ServerContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: Config,
    vocab: VocabCache = .{},
    temp_seq: std.atomic.Value(u64) = .init(0),

    fn nextTempPair(self: *ServerContext, allocator: std.mem.Allocator, in_ext: []const u8, out_ext: []const u8) !struct { in_path: []u8, out_path: []u8 } {
        const seq = self.temp_seq.fetchAdd(1, .monotonic);
        var rand_val: u32 = undefined;
        self.io.random(@ptrCast(&rand_val));
        const base = std.mem.trimEnd(u8, self.cfg.state_dir, "/");
        const prefix = if (base.len > 0) base else "/tmp";
        const in_path = try std.fmt.allocPrint(allocator, "{s}/zasr-{x}-{d}{s}", .{ prefix, rand_val, seq, in_ext });
        errdefer allocator.free(in_path);
        const out_path = try std.fmt.allocPrint(allocator, "{s}/zasr-{x}-{d}{s}", .{ prefix, rand_val, seq, out_ext });
        return .{ .in_path = in_path, .out_path = out_path };
    }
};

const PreparedAudio = struct {
    bytes: []u8,
    mime_type: []const u8,
    ext: []const u8,
    owns_bytes: bool,

    fn deinit(self: PreparedAudio, allocator: std.mem.Allocator) void {
        if (self.owns_bytes) allocator.free(self.bytes);
    }
};

fn prepareAudio(
    ctx: *ServerContext,
    allocator: std.mem.Allocator,
    raw_bytes: []const u8,
    filename: []const u8,
) !PreparedAudio {
    if (detectAudioMagic(raw_bytes)) |fmt_info| {
        return .{
            .bytes = @constCast(raw_bytes),
            .mime_type = fmt_info.mime_type,
            .ext = fmt_info.ext,
            .owns_bytes = false,
        };
    }

    const raw_ext = std.fs.path.extension(filename);
    const in_ext = if (raw_ext.len > 0 and raw_ext.len <= 10) raw_ext else ".bin";
    const paths = try ctx.nextTempPair(allocator, in_ext, ".ogg");
    defer allocator.free(paths.in_path);
    defer allocator.free(paths.out_path);

    try std.Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = paths.in_path,
        .data = raw_bytes,
    });
    defer std.Io.Dir.cwd().deleteFile(ctx.io, paths.in_path) catch {};

    const res = try std.process.run(allocator, ctx.io, .{
        .argv = &.{
            ctx.cfg.ffmpeg_bin,
            "-y",
            "-v",
            "error",
            "-i",
            paths.in_path,
            "-vn",
            "-ac",
            "1",
            "-ar",
            "16000",
            "-c:a",
            "libopus",
            "-b:a",
            "32k",
            paths.out_path,
        },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);
    defer std.Io.Dir.cwd().deleteFile(ctx.io, paths.out_path) catch {};

    switch (res.term) {
        .exited => |code| if (code != 0) return error.FfmpegFailed,
        else => return error.FfmpegFailed,
    }

    const transcoded = try std.Io.Dir.cwd().readFileAlloc(
        ctx.io,
        paths.out_path,
        allocator,
        .limited(max_request_body_bytes),
    );
    return .{
        .bytes = transcoded,
        .mime_type = "audio/ogg",
        .ext = ".ogg",
        .owns_bytes = true,
    };
}

const UploadedGeminiFile = struct {
    name: []u8,
    uri: []u8,

    fn deinit(self: UploadedGeminiFile, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        allocator.free(self.uri);
    }
};

fn uploadGeminiFileRaw(
    allocator: std.mem.Allocator,
    client: *std.http.Client,
    api_key: []const u8,
    audio_bytes: []const u8,
    mime_type: []const u8,
) !UploadedGeminiFile {
    var resp_out: std.Io.Writer.Allocating = .init(allocator);
    defer resp_out.deinit();

    const len_hdr = try std.fmt.allocPrint(allocator, "{d}", .{audio_bytes.len});
    defer allocator.free(len_hdr);

    const extra_headers = [_]std.http.Header{
        .{ .name = "x-goog-api-key", .value = api_key },
        .{ .name = "x-goog-upload-protocol", .value = "raw" },
        .{ .name = "x-goog-upload-header-content-length", .value = len_hdr },
        .{ .name = "x-goog-upload-header-content-type", .value = mime_type },
    };

    const res = try client.fetch(.{
        .location = .{ .url = gemini_upload_url },
        .method = .POST,
        .payload = audio_bytes,
        .response_writer = &resp_out.writer,
        .keep_alive = false,
        .headers = .{
            .content_type = .{ .override = mime_type },
        },
        .extra_headers = &extra_headers,
    });

    if (res.status.class() != .success) return error.GeminiUploadFailed;

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, resp_out.written(), .{}) catch {
        return error.GeminiUploadFailed;
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.GeminiUploadFailed;

    const file_obj = if (parsed.value.object.get("file")) |f|
        (if (f == .object) f.object else parsed.value.object)
    else
        parsed.value.object;

    const uri_val = file_obj.get("uri") orelse return error.GeminiUploadFailed;
    const name_val = file_obj.get("name") orelse return error.GeminiUploadFailed;
    if (uri_val != .string or name_val != .string) return error.GeminiUploadFailed;

    const name = try allocator.dupe(u8, name_val.string);
    errdefer allocator.free(name);
    const uri = try allocator.dupe(u8, uri_val.string);
    return .{ .name = name, .uri = uri };
}

fn deleteGeminiFile(allocator: std.mem.Allocator, client: *std.http.Client, api_key: []const u8, file_name: []const u8) void {
    const clean_name = std.mem.trimStart(u8, file_name, "/");
    const rel = if (std.mem.startsWith(u8, clean_name, "files/")) clean_name else clean_name;
    const url = std.fmt.allocPrint(allocator, "https://generativelanguage.googleapis.com/v1beta/{s}", .{rel}) catch return;
    defer allocator.free(url);

    const extra_headers = [_]std.http.Header{
        .{ .name = "x-goog-api-key", .value = api_key },
    };
    _ = client.fetch(.{
        .location = .{ .url = url },
        .method = .DELETE,
        .keep_alive = false,
        .extra_headers = &extra_headers,
    }) catch {};
}

pub fn buildGeminiInteractionsPayload(
    allocator: std.mem.Allocator,
    model: []const u8,
    mime_type: []const u8,
    inline_b64: ?[]const u8,
    file_uri: ?[]const u8,
    vocab_terms: []const []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("model");
    try jw.write(model);

    try jw.objectField("input");
    try jw.beginArray();
    try jw.beginObject();
    try jw.objectField("type");
    try jw.write("audio");
    if (inline_b64) |b64| {
        try jw.objectField("data");
        try jw.write(b64);
    } else if (file_uri) |uri| {
        try jw.objectField("uri");
        try jw.write(uri);
    }
    try jw.objectField("mime_type");
    try jw.write(mime_type);
    try jw.endObject();
    try jw.endArray();

    if (vocab_terms.len > 0) {
        try jw.objectField("generation_config");
        try jw.beginObject();
        try jw.objectField("transcription_config");
        try jw.beginObject();
        try jw.objectField("custom_vocabulary");
        try jw.beginArray();
        for (vocab_terms) |term| {
            try jw.write(term);
        }
        try jw.endArray();
        try jw.endObject();
        try jw.endObject();
    }

    try jw.endObject();
    return out.toOwnedSlice();
}

fn transcribeWithGeminiOnce(
    allocator: std.mem.Allocator,
    io: std.Io,
    api_key: []const u8,
    model: []const u8,
    audio_bytes: []const u8,
    mime_type: []const u8,
    vocab_terms: []const []const u8,
) !struct { retryable: bool, text: ?[]u8 } {
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    var uploaded: ?UploadedGeminiFile = null;
    defer if (uploaded) |u| {
        deleteGeminiFile(allocator, &client, api_key, u.name);
        u.deinit(allocator);
    };

    var b64_buf: ?[]u8 = null;
    defer if (b64_buf) |b| allocator.free(b);

    if (audio_bytes.len <= inline_audio_limit) {
        const enc_len = std.base64.standard.Encoder.calcSize(audio_bytes.len);
        const buf = try allocator.alloc(u8, enc_len);
        _ = std.base64.standard.Encoder.encode(buf, audio_bytes);
        b64_buf = buf;
    } else {
        uploaded = uploadGeminiFileRaw(allocator, &client, api_key, audio_bytes, mime_type) catch {
            return .{ .retryable = true, .text = null };
        };
    }

    const payload = try buildGeminiInteractionsPayload(
        allocator,
        model,
        mime_type,
        b64_buf,
        if (uploaded) |u| u.uri else null,
        vocab_terms,
    );
    defer allocator.free(payload);

    var resp_out: std.Io.Writer.Allocating = .init(allocator);
    defer resp_out.deinit();

    const extra_headers = [_]std.http.Header{
        .{ .name = "x-goog-api-key", .value = api_key },
    };

    const res = client.fetch(.{
        .location = .{ .url = gemini_interactions_url },
        .method = .POST,
        .payload = payload,
        .response_writer = &resp_out.writer,
        .keep_alive = false,
        .headers = .{
            .content_type = .{ .override = "application/json" },
        },
        .extra_headers = &extra_headers,
    }) catch |err| {
        std.log.err("[gemini] fetch error: {s}", .{@errorName(err)});
        return .{ .retryable = true, .text = null };
    };

    const code = @intFromEnum(res.status);
    if (code == 429 or code >= 500) {
        const snippet = resp_out.written()[0..@min(resp_out.written().len, 300)];
        std.log.err("[gemini] HTTP {d} (retryable): {s}", .{ code, snippet });
        return .{ .retryable = true, .text = null };
    }
    if (res.status.class() != .success) {
        const snippet = resp_out.written()[0..@min(resp_out.written().len, 300)];
        std.log.err("[gemini] HTTP {d}: {s}", .{ code, snippet });
        return .{ .retryable = false, .text = null };
    }

    const text = extractGeminiText(allocator, resp_out.written()) catch |err| {
        const snippet = resp_out.written()[0..@min(resp_out.written().len, 300)];
        std.log.err("[gemini] parse error {s}: {s}", .{ @errorName(err), snippet });
        return .{ .retryable = false, .text = null };
    };
    return .{ .retryable = false, .text = text };
}

fn transcribeWithGemini(
    ctx: *ServerContext,
    allocator: std.mem.Allocator,
    model: []const u8,
    audio_bytes: []const u8,
    mime_type: []const u8,
) ![]u8 {
    if (ctx.cfg.gemini_api_key.len == 0) return error.MissingApiKey;

    const vocab_terms = try ctx.vocab.getTerms(allocator, ctx.io, ctx.cfg.vocab_file);
    defer freeTerms(allocator, vocab_terms);

    const attempt1 = try transcribeWithGeminiOnce(
        allocator,
        ctx.io,
        ctx.cfg.gemini_api_key,
        model,
        audio_bytes,
        mime_type,
        vocab_terms,
    );
    if (attempt1.text) |t| return t;
    if (!attempt1.retryable) return error.GeminiFailed;

    ctx.io.sleep(.fromSeconds(1), .awake) catch {};

    const attempt2 = try transcribeWithGeminiOnce(
        allocator,
        ctx.io,
        ctx.cfg.gemini_api_key,
        model,
        audio_bytes,
        mime_type,
        vocab_terms,
    );
    return attempt2.text orelse error.GeminiFailed;
}

fn transcribeWithGigaam(
    ctx: *ServerContext,
    allocator: std.mem.Allocator,
    audio_bytes: []const u8,
    ext: []const u8,
) ![]u8 {
    const paths = try ctx.nextTempPair(allocator, ext, ".unused");
    defer allocator.free(paths.in_path);
    defer allocator.free(paths.out_path);

    try std.Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = paths.in_path,
        .data = audio_bytes,
    });
    defer std.Io.Dir.cwd().deleteFile(ctx.io, paths.in_path) catch {};

    var argv_list: std.ArrayList([]const u8) = .empty;
    defer argv_list.deinit(allocator);

    if (ctx.cfg.gigaam_bin.len > 0) {
        try argv_list.append(allocator, ctx.cfg.gigaam_bin);
        try argv_list.append(allocator, paths.in_path);
        if (ctx.cfg.models_dir.len > 0) {
            try argv_list.append(allocator, "--models-dir");
            try argv_list.append(allocator, ctx.cfg.models_dir);
        }
        if (ctx.cfg.ort_lib.len > 0) {
            try argv_list.append(allocator, "--ort-lib");
            try argv_list.append(allocator, ctx.cfg.ort_lib);
        }
    } else {
        try argv_list.append(allocator, ctx.cfg.gigaam_python);
        try argv_list.append(allocator, ctx.cfg.gigaam_worker);
        try argv_list.append(allocator, paths.in_path);
    }

    const res = try std.process.run(allocator, ctx.io, .{
        .argv = argv_list.items,
        .stdout_limit = .limited(2 * 1024 * 1024),
        .stderr_limit = .limited(256 * 1024),
    });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);

    switch (res.term) {
        .exited => |code| if (code != 0) {
            const err_snip = res.stderr[0..@min(res.stderr.len, 400)];
            std.log.err("[gigaam] exited {d}: {s}", .{ code, err_snip });
            return error.GigaamFailed;
        },
        else => |t| {
            std.log.err("[gigaam] terminated abnormally: {any}", .{t});
            return error.GigaamFailed;
        },
    }

    const trimmed = std.mem.trim(u8, res.stdout, " \t\r\n");
    return allocator.dupe(u8, trimmed);
}

fn respondJsonError(req: *std.http.Server.Request, allocator: std.mem.Allocator, status: std.http.Status, msg: []const u8) void {
    const payload = std.json.Stringify.valueAlloc(allocator, .{
        .@"error" = .{ .message = msg },
    }, .{}) catch "{\"error\":{\"message\":\"internal error\"}}";
    defer if (!std.mem.eql(u8, payload, "{\"error\":{\"message\":\"internal error\"}}")) allocator.free(payload);

    req.respond(payload, .{
        .status = status,
        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
    }) catch {};
}

pub const BackendHint = enum {
    auto,
    gigaam,
    gemini,
};

pub fn parseQueryBackend(raw_target: []const u8) BackendHint {
    const q_idx = std.mem.indexOfScalar(u8, raw_target, '?') orelse return .auto;
    var it = std.mem.splitScalar(u8, raw_target[q_idx + 1 ..], '&');
    while (it.next()) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        if (!std.ascii.eqlIgnoreCase(kv[0..eq], "backend")) continue;
        const val = kv[eq + 1 ..];
        if (std.ascii.startsWithIgnoreCase(val, "gigaam") or std.ascii.startsWithIgnoreCase(val, "local")) {
            return .gigaam;
        }
        if (std.ascii.startsWithIgnoreCase(val, "gemini")) {
            return .gemini;
        }
    }
    return .auto;
}

pub fn isLocalGigaamModel(model: []const u8) bool {
    const m = std.mem.trim(u8, model, " \t\r\n");
    return std.ascii.startsWithIgnoreCase(m, "gigaam") or std.ascii.startsWithIgnoreCase(m, "local");
}

fn handleTranscription(
    ctx: *ServerContext,
    req: *std.http.Server.Request,
    content_type_opt: ?[]const u8,
    backend_hint: BackendHint,
) void {
    const alloc = ctx.allocator;
    const content_type = content_type_opt orelse {
        respondJsonError(req, alloc, .bad_request, "missing Content-Type header");
        return;
    };

    var body_buf: [16384]u8 = undefined;
    const body_reader = req.readerExpectContinue(&body_buf) catch return;
    const body = body_reader.allocRemaining(alloc, .limited(max_request_body_bytes)) catch {
        respondJsonError(req, alloc, .bad_request, "failed to read request body");
        return;
    };
    defer alloc.free(body);

    const fields = parseMultipartForm(content_type, body) catch |err| {
        const msg = switch (err) {
            error.InvalidContentType => "expected multipart/form-data",
            error.MissingBoundary => "missing multipart boundary",
            error.InvalidMultipartBody => "malformed multipart body",
            error.MissingAudioFile => "missing audio file field",
        };
        respondJsonError(req, alloc, .bad_request, msg);
        return;
    };

    const prefer_gigaam = (backend_hint == .gigaam) or (backend_hint != .gemini and isLocalGigaamModel(fields.model));
    const gemini_model = if (fields.model.len > 0 and std.ascii.startsWithIgnoreCase(fields.model, "gemini"))
        fields.model
    else
        ctx.cfg.gemini_model;

    var text_owned: ?[]u8 = null;
    defer if (text_owned) |t| alloc.free(t);

    if (prefer_gigaam) {
        const ext = blk: {
            const e = std.fs.path.extension(fields.filename);
            if (e.len > 0 and e.len <= 8) break :blk e;
            if (detectAudioMagic(fields.file_bytes)) |fmt| break :blk fmt.ext;
            break :blk ".ogg";
        };
        text_owned = transcribeWithGigaam(ctx, alloc, fields.file_bytes, ext) catch null;
        if (text_owned == null and backend_hint != .gigaam) {
            if (prepareAudio(ctx, alloc, fields.file_bytes, fields.filename)) |prepared| {
                defer prepared.deinit(alloc);
                text_owned = transcribeWithGemini(ctx, alloc, gemini_model, prepared.bytes, prepared.mime_type) catch null;
            } else |_| {}
        }
        if (text_owned == null) {
            respondJsonError(req, alloc, .bad_gateway, "transcription failed on local gigaam and fallback");
            return;
        }
    } else {
        const prepared = prepareAudio(ctx, alloc, fields.file_bytes, fields.filename) catch {
            respondJsonError(req, alloc, .unprocessable_entity, "audio transcode failed");
            return;
        };
        defer prepared.deinit(alloc);

        const over_max_sec = blk: {
            if (ctx.cfg.gemini_max_sec == 0) break :blk false;
            if (estimateOggOpusSeconds(prepared.bytes)) |sec| {
                break :blk sec > ctx.cfg.gemini_max_sec;
            }
            break :blk false;
        };

        if (!over_max_sec) {
            text_owned = transcribeWithGemini(
                ctx,
                alloc,
                gemini_model,
                prepared.bytes,
                prepared.mime_type,
            ) catch null;
        }

        if (text_owned == null and backend_hint != .gemini) {
            text_owned = transcribeWithGigaam(ctx, alloc, prepared.bytes, prepared.ext) catch null;
        }

        if (text_owned == null) {
            respondJsonError(req, alloc, .bad_gateway, "transcription failed on primary and fallback");
            return;
        }
    }

    const text = text_owned.?;
    if (std.ascii.eqlIgnoreCase(fields.response_format, "text")) {
        req.respond(text, .{
            .status = .ok,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
        }) catch {};
        return;
    }

    const json_body = std.json.Stringify.valueAlloc(alloc, .{ .text = text }, .{}) catch {
        respondJsonError(req, alloc, .internal_server_error, "failed to encode response");
        return;
    };
    defer alloc.free(json_body);

    req.respond(json_body, .{
        .status = .ok,
        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
    }) catch {};
}

fn handleConnection(ctx: *ServerContext, stream: std.Io.net.Stream) std.Io.Cancelable!void {
    defer stream.close(ctx.io);

    var in_buf: [16384]u8 = undefined;
    var out_buf: [8192]u8 = undefined;
    var stream_reader = stream.reader(ctx.io, &in_buf);
    var stream_writer = stream.writer(ctx.io, &out_buf);
    var http_server = std.http.Server.init(&stream_reader.interface, &stream_writer.interface);

    while (true) {
        var req = http_server.receiveHead() catch return;

        const method = req.head.method;
        const raw_target = req.head.target;
        const path = if (std.mem.indexOfScalar(u8, raw_target, '?')) |q| raw_target[0..q] else raw_target;
        const backend_hint = parseQueryBackend(raw_target);

        // Copy content_type before readerExpectContinue invalidates head strings.
        var ct_copy: ?[]u8 = null;
        defer if (ct_copy) |c| ctx.allocator.free(c);
        if (req.head.content_type) |ct| {
            ct_copy = ctx.allocator.dupe(u8, ct) catch {
                respondJsonError(&req, ctx.allocator, .internal_server_error, "out of memory");
                return;
            };
        }

        if (method == .GET and std.mem.eql(u8, path, "/health")) {
            req.respond("{\"status\":\"ok\"}", .{
                .status = .ok,
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            }) catch return;
        } else if (method == .POST and std.mem.eql(u8, path, "/v1/audio/transcriptions")) {
            handleTranscription(ctx, &req, ct_copy, backend_hint);
        } else {
            respondJsonError(&req, ctx.allocator, .not_found, "not found");
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var cfg = try Config.loadFromEnv(allocator, io, init.environ_map);
    defer cfg.deinit(allocator);

    const addr = try std.Io.net.IpAddress.resolve(io, cfg.host, cfg.port);
    var tcp_server = try addr.listen(io, .{ .reuse_address = true });
    defer tcp_server.deinit(io);

    var ctx: ServerContext = .{
        .allocator = allocator,
        .io = io,
        .cfg = cfg,
    };
    defer ctx.vocab.deinit(allocator);

    std.debug.print("zasr listening on http://{s}:{d} (model={s})\n", .{
        cfg.host,
        cfg.port,
        cfg.gemini_model,
    });

    var group: std.Io.Group = .init;
    defer group.cancel(io);

    while (true) {
        const stream = tcp_server.accept(io) catch |err| switch (err) {
            error.Canceled => return,
            error.ConnectionAborted => continue,
            else => return err,
        };
        group.concurrent(io, handleConnection, .{ &ctx, stream }) catch {
            handleConnection(&ctx, stream) catch {};
        };
    }
}

test "detectAudioMagic identifies OGG, FLAC, MP3, and rejects MP4" {
    try std.testing.expectEqualStrings("audio/ogg", detectAudioMagic("OggS\x00\x02\x00").?.mime_type);
    try std.testing.expectEqualStrings("audio/flac", detectAudioMagic("fLaC\x00\x00").?.mime_type);
    try std.testing.expectEqualStrings("audio/mp3", detectAudioMagic("ID3\x04\x00").?.mime_type);
    try std.testing.expectEqualStrings("audio/mp3", detectAudioMagic(&.{ 0xFF, 0xFB, 0x90, 0x00 }).?.mime_type);
    try std.testing.expect(detectAudioMagic("\x00\x00\x00\x1cftypmp42") == null);
    try std.testing.expect(detectAudioMagic("RIFF\x00\x00\x00\x00WAVE") == null);
}

test "parseMultipartForm extracts file, filename, model, and response_format" {
    const boundary = "----zasrTestBoundary";
    const ct = "multipart/form-data; boundary=\"----zasrTestBoundary\"; charset=utf-8";
    const body =
        "------zasrTestBoundary\r\n" ++
        "Content-Disposition: form-data; name=\"model\"\r\n\r\n" ++
        "gigaam-local\r\n" ++
        "------zasrTestBoundary\r\n" ++
        "Content-Disposition: form-data; name=\"response_format\"\r\n\r\n" ++
        "text\r\n" ++
        "------zasrTestBoundary\r\n" ++
        "Content-Disposition: form-data; name=\"file\"; filename=\"voice.ogg\"\r\n" ++
        "Content-Type: audio/ogg\r\n\r\n" ++
        "OggS\x00\x02binary\r\ndata\r\n" ++
        "------zasrTestBoundary--\r\n";

    _ = boundary;
    const fields = try parseMultipartForm(ct, body);
    try std.testing.expectEqualStrings("gigaam-local", fields.model);
    try std.testing.expectEqualStrings("text", fields.response_format);
    try std.testing.expectEqualStrings("voice.ogg", fields.filename);
    try std.testing.expectEqualStrings("OggS\x00\x02binary\r\ndata", fields.file_bytes);

    try std.testing.expectError(error.InvalidContentType, parseMultipartForm("application/json", body));
    try std.testing.expectError(error.MissingBoundary, parseMultipartForm("multipart/form-data", body));
}

test "extractGeminiText parses steps and outputs payloads" {
    const alloc = std.testing.allocator;

    const steps_json =
        \\{"steps":[{"type":"model","content":[{"type":"thought","text":"thinking"},{"type":"text","text":"Привет,"},{"type":"text","text":"мир!"}]}]}
    ;
    const t1 = try extractGeminiText(alloc, steps_json);
    defer alloc.free(t1);
    try std.testing.expectEqualStrings("Привет, мир!", t1);

    const outputs_json =
        \\{"outputs":[{"type":"text","text":"  Hello world  "}]}
    ;
    const t2 = try extractGeminiText(alloc, outputs_json);
    defer alloc.free(t2);
    try std.testing.expectEqualStrings("Hello world", t2);

    try std.testing.expectError(error.InvalidGeminiResponse, extractGeminiText(alloc, "{}"));
    try std.testing.expectError(error.InvalidGeminiResponse, extractGeminiText(alloc, "invalid"));
}

test "parseVocab skips comments and blanks and caps at 1000 lines" {
    const alloc = std.testing.allocator;
    const sample =
        \\# comment line
        \\
        \\  zconnect  
        \\  # indented comment
        \\GigaAM
        \\OpenClaw
        \\
    ;
    const terms = try parseVocab(alloc, sample);
    defer freeTerms(alloc, terms);

    try std.testing.expectEqual(@as(usize, 3), terms.len);
    try std.testing.expectEqualStrings("zconnect", terms[0]);
    try std.testing.expectEqualStrings("GigaAM", terms[1]);
    try std.testing.expectEqualStrings("OpenClaw", terms[2]);

    // Verify 1000-line cap
    var big: std.Io.Writer.Allocating = .init(alloc);
    defer big.deinit();
    for (0..1200) |i| {
        try big.writer.print("term-{d}\n", .{i});
    }
    const capped = try parseVocab(alloc, big.written());
    defer freeTerms(alloc, capped);
    try std.testing.expectEqual(@as(usize, 1000), capped.len);
    try std.testing.expectEqualStrings("term-0", capped[0]);
    try std.testing.expectEqualStrings("term-999", capped[999]);
}

test "buildGeminiInteractionsPayload formats inline audio and custom_vocabulary" {
    const alloc = std.testing.allocator;
    const vocab = [_][]const u8{ "zconnect", "GigaAM" };
    const payload = try buildGeminiInteractionsPayload(
        alloc,
        "gemini-3.5-transcribe",
        "audio/ogg",
        "T2dnUw==",
        null,
        &vocab,
    );
    defer alloc.free(payload);

    try std.testing.expect(std.mem.indexOf(u8, payload, "\"model\":\"gemini-3.5-transcribe\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"data\":\"T2dnUw==\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, payload, "\"custom_vocabulary\":[\"zconnect\",\"GigaAM\"]") != null);
}

test "parseQueryBackend and isLocalGigaamModel route properly" {
    try std.testing.expectEqual(BackendHint.auto, parseQueryBackend("/v1/audio/transcriptions"));
    try std.testing.expectEqual(BackendHint.gigaam, parseQueryBackend("/v1/audio/transcriptions?backend=gigaam"));
    try std.testing.expectEqual(BackendHint.gigaam, parseQueryBackend("/v1/audio/transcriptions?foo=1&backend=local"));
    try std.testing.expectEqual(BackendHint.gemini, parseQueryBackend("/v1/audio/transcriptions?backend=gemini"));
    try std.testing.expect(isLocalGigaamModel("gigaam-v3"));
    try std.testing.expect(isLocalGigaamModel("GigaAM-local"));
    try std.testing.expect(isLocalGigaamModel("local"));
    try std.testing.expect(!isLocalGigaamModel("gemini-3.5-transcribe"));
    try std.testing.expect(!isLocalGigaamModel("whisper-1"));
}
