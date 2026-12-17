const std = @import("std");
pub const types = @import("types.zig");

const default_boundary = "----zconnectSpeechBoundary7f9a3c2e1d";
const max_audio_bytes: usize = 64 * 1024 * 1024;

pub const SpeechError = error{
    MissingEndpoint,
    HttpError,
    InvalidResponse,
    EmptyTranscription,
};

/// Transcribes an audio file at `file_path` using the configured OpenAI-compatible ASR endpoint.
/// Caller owns the returned UTF-8 slice.
pub fn transcribeFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: types.SpeechConfig,
    file_path: []const u8,
) ![]u8 {
    const audio_bytes = try std.Io.Dir.cwd().readFileAlloc(
        io,
        file_path,
        allocator,
        .limited(max_audio_bytes),
    );
    defer allocator.free(audio_bytes);

    const base = std.fs.path.basename(file_path);
    const filename = if (base.len > 0) base else "audio.ogg";
    return transcribeBytes(allocator, io, cfg, audio_bytes, filename);
}

/// Transcribes in-memory audio bytes via `<cfg.api_base>/audio/transcriptions`.
/// Caller owns the returned UTF-8 slice.
pub fn transcribeBytes(
    allocator: std.mem.Allocator,
    io: std.Io,
    cfg: types.SpeechConfig,
    audio_bytes: []const u8,
    filename: []const u8,
) ![]u8 {
    const url = try buildTranscriptionsUrl(allocator, cfg.api_base);
    defer allocator.free(url);

    const effective_name = if (filename.len > 0) filename else "audio.ogg";
    const model = if (cfg.model.len > 0) cfg.model else "gemini-3.5-transcribe";

    const body = try buildMultipartBody(
        allocator,
        default_boundary,
        audio_bytes,
        effective_name,
        model,
        cfg.language,
    );
    defer allocator.free(body);

    const content_type = try std.fmt.allocPrint(
        allocator,
        "multipart/form-data; boundary={s}",
        .{default_boundary},
    );
    defer allocator.free(content_type);

    var auth_header: ?[]u8 = null;
    defer if (auth_header) |h| allocator.free(h);
    if (cfg.api_key.len > 0) {
        auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{cfg.api_key});
    }

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();

    var resp_writer: std.Io.Writer.Allocating = .init(allocator);
    defer resp_writer.deinit();

    const result = try client.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = body,
        .response_writer = &resp_writer.writer,
        .keep_alive = false,
        .headers = .{
            .content_type = .{ .override = content_type },
            .authorization = if (auth_header) |h| .{ .override = h } else .default,
        },
    });

    if (result.status.class() != .success) {
        return error.HttpError;
    }

    return parseTranscriptionResponse(allocator, resp_writer.written());
}

/// Builds `<api_base>/audio/transcriptions`, trimming any trailing slashes on `api_base`.
pub fn buildTranscriptionsUrl(allocator: std.mem.Allocator, api_base: []const u8) ![]u8 {
    const trimmed = std.mem.trimEnd(u8, api_base, "/");
    if (trimmed.len == 0) return error.MissingEndpoint;
    return std.fmt.allocPrint(allocator, "{s}/audio/transcriptions", .{trimmed});
}

/// Guesses a MIME content type for multipart upload based on filename extension.
pub fn guessAudioContentType(filename: []const u8) []const u8 {
    const ext = std.fs.path.extension(filename);
    if (std.ascii.eqlIgnoreCase(ext, ".ogg") or std.ascii.eqlIgnoreCase(ext, ".oga") or std.ascii.eqlIgnoreCase(ext, ".opus")) {
        return "audio/ogg";
    } else if (std.ascii.eqlIgnoreCase(ext, ".mp3")) {
        return "audio/mpeg";
    } else if (std.ascii.eqlIgnoreCase(ext, ".mp4") or std.ascii.eqlIgnoreCase(ext, ".m4a")) {
        return "audio/mp4";
    } else if (std.ascii.eqlIgnoreCase(ext, ".wav")) {
        return "audio/wav";
    } else if (std.ascii.eqlIgnoreCase(ext, ".flac")) {
        return "audio/flac";
    } else if (std.ascii.eqlIgnoreCase(ext, ".webm")) {
        return "audio/webm";
    }
    return "application/octet-stream";
}

fn appendSanitizedHeaderValue(writer: *std.Io.Writer, raw: []const u8) !void {
    for (raw) |c| {
        if (c == '"' or c == '\r' or c == '\n') {
            try writer.writeByte('_');
        } else {
            try writer.writeByte(c);
        }
    }
}

/// Builds a `multipart/form-data` payload with `file`, `model`, and optional `language`.
pub fn buildMultipartBody(
    allocator: std.mem.Allocator,
    boundary: []const u8,
    audio_bytes: []const u8,
    filename: []const u8,
    model: []const u8,
    language: []const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;

    // file part
    try w.print("--{s}\r\n", .{boundary});
    try w.writeAll("Content-Disposition: form-data; name=\"file\"; filename=\"");
    try appendSanitizedHeaderValue(w, filename);
    try w.writeAll("\"\r\n");
    try w.print("Content-Type: {s}\r\n\r\n", .{guessAudioContentType(filename)});
    try w.writeAll(audio_bytes);
    try w.writeAll("\r\n");

    // model part
    if (model.len > 0) {
        try w.print("--{s}\r\n", .{boundary});
        try w.writeAll("Content-Disposition: form-data; name=\"model\"\r\n\r\n");
        try w.writeAll(model);
        try w.writeAll("\r\n");
    }

    // language part (optional)
    if (language.len > 0) {
        try w.print("--{s}\r\n", .{boundary});
        try w.writeAll("Content-Disposition: form-data; name=\"language\"\r\n\r\n");
        try w.writeAll(language);
        try w.writeAll("\r\n");
    }

    try w.print("--{s}--\r\n", .{boundary});
    return out.toOwnedSlice();
}

/// Extracts the `"text"` string from an OpenAI-compatible transcription JSON response.
/// Caller owns the returned slice.
pub fn parseTranscriptionResponse(allocator: std.mem.Allocator, body: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidResponse;

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch {
        return error.InvalidResponse;
    };
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidResponse;
    const text_val = parsed.value.object.get("text") orelse return error.InvalidResponse;
    if (text_val != .string) return error.InvalidResponse;

    const text = std.mem.trim(u8, text_val.string, " \t\r\n");
    return allocator.dupe(u8, text);
}

test "buildTranscriptionsUrl trims trailing slash" {
    const alloc = std.testing.allocator;
    const url1 = try buildTranscriptionsUrl(alloc, "http://127.0.0.1:17432/v1");
    defer alloc.free(url1);
    try std.testing.expectEqualStrings("http://127.0.0.1:17432/v1/audio/transcriptions", url1);

    const url2 = try buildTranscriptionsUrl(alloc, "http://127.0.0.1:17432/v1///");
    defer alloc.free(url2);
    try std.testing.expectEqualStrings("http://127.0.0.1:17432/v1/audio/transcriptions", url2);

    try std.testing.expectError(error.MissingEndpoint, buildTranscriptionsUrl(alloc, ""));
}

test "buildMultipartBody includes file, model, and optional language" {
    const alloc = std.testing.allocator;
    const audio = "OggS\x00\x02fake-opus-payload";
    const body = try buildMultipartBody(
        alloc,
        "test-boundary-123",
        audio,
        "voice\"note.ogg",
        "gemini-3.5-transcribe",
        "ru",
    );
    defer alloc.free(body);

    try std.testing.expect(std.mem.indexOf(u8, body, "--test-boundary-123\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "filename=\"voice_note.ogg\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "Content-Type: audio/ogg\r\n\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, audio) != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "name=\"model\"\r\n\r\ngemini-3.5-transcribe\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "name=\"language\"\r\n\r\nru\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, body, "--test-boundary-123--\r\n"));
}

test "buildMultipartBody omits language when empty" {
    const alloc = std.testing.allocator;
    const body = try buildMultipartBody(alloc, "b", "abc", "clip.mp4", "gigaam-local", "");
    defer alloc.free(body);

    try std.testing.expect(std.mem.indexOf(u8, body, "Content-Type: audio/mp4\r\n\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "name=\"language\"") == null);
}

test "parseTranscriptionResponse extracts and trims text" {
    const alloc = std.testing.allocator;

    const text1 = try parseTranscriptionResponse(alloc, "{\"text\":\"  Привет, мир! \\n\"}");
    defer alloc.free(text1);
    try std.testing.expectEqualStrings("Привет, мир!", text1);

    const text2 = try parseTranscriptionResponse(alloc, "{\"text\":\"\"}");
    defer alloc.free(text2);
    try std.testing.expectEqualStrings("", text2);

    try std.testing.expectError(error.InvalidResponse, parseTranscriptionResponse(alloc, "{}"));
    try std.testing.expectError(error.InvalidResponse, parseTranscriptionResponse(alloc, "not json"));
    try std.testing.expectError(error.InvalidResponse, parseTranscriptionResponse(alloc, ""));
}

test "transcribeBytes roundtrip against local mock server" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var tcp_server = try addr.listen(io, .{ .reuse_address = true });
    defer tcp_server.deinit(io);

    const port = tcp_server.socket.address.getPort();
    const ServerCtx = struct {
        fn run(srv: *std.Io.net.Server, server_io: std.Io) !void {
            var stream = try srv.accept(server_io);
            defer stream.close(server_io);

            var in_buf: [8192]u8 = undefined;
            var out_buf: [4096]u8 = undefined;
            var sr = stream.reader(server_io, &in_buf);
            var sw = stream.writer(server_io, &out_buf);
            var http_srv = std.http.Server.init(&sr.interface, &sw.interface);

            var req = try http_srv.receiveHead();
            const is_transcriptions = std.mem.eql(u8, req.head.target, "/v1/audio/transcriptions");
            var body_buf: [4096]u8 = undefined;
            const br = try req.readerExpectContinue(&body_buf);
            const body = try br.allocRemaining(std.testing.allocator, .limited(65536));
            defer std.testing.allocator.free(body);

            if (!is_transcriptions or
                std.mem.indexOf(u8, body, "OggS-mock") == null or
                std.mem.indexOf(u8, body, "gemini-3.5-transcribe") == null)
            {
                try req.respond("{\"error\":\"bad request\"}", .{ .status = .bad_request });
                return;
            }
            try req.respond("{\"text\":\"mock ok\"}", .{
                .status = .ok,
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            });
        }
    };

    var future = try io.concurrent(ServerCtx.run, .{ &tcp_server, io });
    defer _ = future.await(io) catch {};

    const api_base = try std.fmt.allocPrint(alloc, "http://127.0.0.1:{d}/v1", .{port});
    defer alloc.free(api_base);

    const cfg: types.SpeechConfig = .{
        .enabled = true,
        .api_base = api_base,
        .api_key = "test-secret",
        .model = "gemini-3.5-transcribe",
        .language = "ru",
    };

    const out = try transcribeBytes(alloc, io, cfg, "OggS-mock", "voice.ogg");
    defer alloc.free(out);
    try std.testing.expectEqualStrings("mock ok", out);
}
