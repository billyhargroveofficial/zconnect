const std = @import("std");
const builtin = @import("builtin");

pub const types = @import("../types.zig");
pub const acp = @import("acp.zig");
pub const codex = @import("codex.zig");
pub const pi = @import("pi.zig");

/// Streaming callback invoked by agent drivers for every normalized `AgentEvent`.
/// Slices inside `ev` are only guaranteed to be valid for the duration of the callback;
/// listeners that retain strings must copy them.
pub const EventCallback = *const fn (ctx: *anyopaque, ev: types.AgentEvent) void;

/// Per-turn prompt payload passed to `AgentSession.sendTurn`.
pub const TurnRequest = struct {
    prompt: []const u8,
    images: []const []const u8 = &.{},
    session_id: []const u8 = "",
    model_override: []const u8 = "",
    effort_override: []const u8 = "",
};

/// Unified handle over the three supported agent backend drivers.
pub const AgentSession = union(types.AgentType) {
    acp: *acp.AcpSession,
    codex: *codex.CodexSession,
    pi: *pi.PiSession,

    pub fn start(
        allocator: std.mem.Allocator,
        io: std.Io,
        cfg: types.AgentConfig,
        resume_session_id: []const u8,
        on_event_ctx: *anyopaque,
        on_event: EventCallback,
    ) !*AgentSession {
        const self = try allocator.create(AgentSession);
        errdefer allocator.destroy(self);

        self.* = switch (cfg.kind) {
            .acp => .{ .acp = try acp.AcpSession.start(allocator, io, cfg, resume_session_id, on_event_ctx, on_event) },
            .codex => .{ .codex = try codex.CodexSession.start(allocator, io, cfg, resume_session_id, on_event_ctx, on_event) },
            .pi => .{ .pi = try pi.PiSession.start(allocator, io, cfg, resume_session_id, on_event_ctx, on_event) },
        };
        return self;
    }

    pub fn sendTurn(self: *AgentSession, req: TurnRequest) !void {
        switch (self.*) {
            .acp => |s| try s.sendTurn(req),
            .codex => |s| try s.sendTurn(req),
            .pi => |s| try s.sendTurn(req),
        }
    }

    pub fn steer(self: *AgentSession, text: []const u8) !bool {
        return switch (self.*) {
            .acp => |s| try s.steer(text),
            .codex => |s| try s.steer(text),
            .pi => |s| try s.steer(text),
        };
    }

    pub fn abort(self: *AgentSession) void {
        switch (self.*) {
            .acp => |s| s.abort(),
            .codex => |s| s.abort(),
            .pi => |s| s.abort(),
        }
    }

    pub fn compact(self: *AgentSession) !void {
        switch (self.*) {
            .acp => |s| try s.compact(),
            .codex => |s| try s.compact(),
            .pi => |s| try s.compact(),
        }
    }

    pub fn currentSessionId(self: *const AgentSession) []const u8 {
        return switch (self.*) {
            .acp => |s| s.currentSessionId(),
            .codex => |s| s.currentSessionId(),
            .pi => |s| s.currentSessionId(),
        };
    }

    pub fn isAlive(self: *const AgentSession) bool {
        return switch (self.*) {
            .acp => |s| s.isAlive(),
            .codex => |s| s.isAlive(),
            .pi => |s| s.isAlive(),
        };
    }

    pub fn deinit(self: *AgentSession) void {
        const allocator = switch (self.*) {
            .acp => |s| s.allocator,
            .codex => |s| s.allocator,
            .pi => |s| s.allocator,
        };
        switch (self.*) {
            .acp => |s| s.deinit(),
            .codex => |s| s.deinit(),
            .pi => |s| s.deinit(),
        }
        allocator.destroy(self);
    }
};

// ── Shared process, environment, line-reading, and JSON helpers ──────────────

/// Builds a child `Environ.Map` by inheriting the current process environment
/// and applying `overrides` (plus optional `CODEX_HOME` when `codex_home` is non-empty).
pub fn buildChildEnv(
    allocator: std.mem.Allocator,
    overrides: []const types.KeyValue,
    codex_home: []const u8,
) !std.process.Environ.Map {
    var env_map = try captureParentEnv(allocator);
    errdefer env_map.deinit();

    for (overrides) |kv| {
        if (kv.key.len == 0) continue;
        if (!std.process.Environ.Map.validateKeyForPut(kv.key)) continue;
        try env_map.put(kv.key, kv.value);
    }
    if (codex_home.len > 0) {
        try env_map.put("CODEX_HOME", codex_home);
    }
    return env_map;
}

fn captureParentEnv(allocator: std.mem.Allocator) !std.process.Environ.Map {
    if (builtin.is_test) {
        return std.testing.environ.createMap(allocator);
    }
    if (std.Options.debug_threaded_io) |t| {
        if (!t.environ.process_environ.block.isEmpty()) {
            return t.environ.process_environ.createMap(allocator);
        }
    }
    if (builtin.link_libc and builtin.os.tag != .windows) {
        var map = std.process.Environ.Map.init(allocator);
        errdefer map.deinit();
        const c_env = std.c.environ;
        var i: usize = 0;
        while (c_env[i]) |entry| : (i += 1) {
            const slice = std.mem.span(entry);
            if (std.mem.findScalar(u8, slice, '=')) |eq| {
                const key = slice[0..eq];
                const val = slice[eq + 1 ..];
                if (std.process.Environ.Map.validateKeyForPut(key)) {
                    try map.put(key, val);
                }
            }
        }
        return map;
    }
    return std.process.Environ.Map.init(allocator);
}

/// Converts `work_dir` into a `std.process.Child.Cwd`.
pub fn childCwd(work_dir: []const u8) std.process.Child.Cwd {
    const trimmed = std.mem.trim(u8, work_dir, " \t\r\n");
    if (trimmed.len == 0) return .inherit;
    return .{ .path = trimmed };
}

/// Sends a best-effort POSIX SIGTERM to a running child process without
/// touching its stdio handles or reaping it.
pub fn signalChildTerm(child: *const std.process.Child) void {
    const id = child.id orelse return;
    if (builtin.os.tag != .windows and builtin.os.tag != .wasi) {
        _ = std.posix.system.kill(id, .TERM);
    }
}

/// Sends a best-effort POSIX SIGKILL to a running child process without
/// touching its stdio handles or reaping it.
pub fn signalChildKill(child: *const std.process.Child) void {
    const id = child.id orelse return;
    if (builtin.os.tag != .windows and builtin.os.tag != .wasi) {
        _ = std.posix.system.kill(id, .KILL);
    }
}

/// Reads one newline-delimited line into `line_buf`, stripping trailing `\r`.
/// Returns `null` on clean EOF with no trailing bytes.
/// If a line exceeds `max_bytes`, drains the remainder of that line and returns
/// `error.StreamTooLong`.
pub fn readLineAlloc(
    reader: *std.Io.Reader,
    line_buf: *std.Io.Writer.Allocating,
    max_bytes: usize,
) error{ ReadFailed, OutOfMemory, StreamTooLong }!?[]const u8 {
    line_buf.clearRetainingCapacity();

    _ = reader.streamDelimiterLimit(&line_buf.writer, '\n', .limited(max_bytes)) catch |err| switch (err) {
        error.ReadFailed => return error.ReadFailed,
        error.WriteFailed => return error.OutOfMemory,
        error.StreamTooLong => {
            _ = reader.discardDelimiterInclusive('\n') catch {};
            return error.StreamTooLong;
        },
    };

    const next_byte = reader.peekByte() catch |err| switch (err) {
        error.EndOfStream => {
            if (line_buf.written().len == 0) return null;
            return stripTrailingCr(line_buf.written());
        },
        error.ReadFailed => return error.ReadFailed,
    };

    if (next_byte == '\n') {
        reader.toss(1);
    }
    return stripTrailingCr(line_buf.written());
}

fn stripTrailingCr(line: []const u8) []const u8 {
    if (line.len > 0 and line[line.len - 1] == '\r') {
        return line[0 .. line.len - 1];
    }
    return line;
}

/// Truncates a UTF-8 slice to at most `max_bytes` bytes without splitting a
/// multi-byte UTF-8 codepoint.
pub fn truncateUtf8(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    while (end > 0 and (s[end] & 0b1100_0000) == 0b1000_0000) {
        end -= 1;
    }
    return s[0..end];
}

/// Case-insensitive ASCII substring check.
pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) {
            return true;
        }
    }
    return false;
}

pub fn isAutoApproveMode(mode: []const u8) bool {
    const trimmed = std.mem.trim(u8, mode, " \t\r\n");
    return std.ascii.eqlIgnoreCase(trimmed, "yolo") or
        std.ascii.eqlIgnoreCase(trimmed, "auto") or
        std.ascii.eqlIgnoreCase(trimmed, "bypass");
}

// ── Dynamic JSON object lookup helpers ───────────────────────────────────────

pub fn jsonGetString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .string => |s| s,
        else => null,
    };
}

pub fn jsonGetObject(obj: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .object => |o| o,
        else => null,
    };
}

pub fn jsonGetArray(obj: std.json.ObjectMap, key: []const u8) ?[]const std.json.Value {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .array => |a| a.items,
        else => null,
    };
}

pub fn jsonGetBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .bool => |b| b,
        else => null,
    };
}

pub fn jsonGetI64(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .integer => |n| n,
        .float => |f| if (std.math.isFinite(f)) @intFromFloat(f) else null,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

pub fn jsonGetU64(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const n = jsonGetI64(obj, key) orelse return null;
    if (n < 0) return null;
    return @intCast(n);
}

pub fn firstNonEmptyString(obj: std.json.ObjectMap, keys: []const []const u8) ?[]const u8 {
    for (keys) |k| {
        if (jsonGetString(obj, k)) |s| {
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            if (trimmed.len > 0) return s;
        }
    }
    return null;
}

pub fn inferImageMimeType(path: []const u8) []const u8 {
    if (std.ascii.endsWithIgnoreCase(path, ".jpg") or std.ascii.endsWithIgnoreCase(path, ".jpeg")) {
        return "image/jpeg";
    }
    if (std.ascii.endsWithIgnoreCase(path, ".gif")) return "image/gif";
    if (std.ascii.endsWithIgnoreCase(path, ".webp")) return "image/webp";
    return "image/png";
}

// ── Tests ────────────────────────────────────────────────────────────────────

test "buildChildEnv inherits parent and applies overrides" {
    const allocator = std.testing.allocator;
    const overrides = [_]types.KeyValue{
        .{ .key = "ZCONNECT_TEST_VAR", .value = "hello_world" },
        .{ .key = "ZCONNECT_EMPTY_KEY_SKIP", .value = "ok" },
        .{ .key = "", .value = "ignored" },
    };

    var env = try buildChildEnv(allocator, &overrides, "/tmp/test-codex-home");
    defer env.deinit();

    try std.testing.expectEqualStrings("hello_world", env.get("ZCONNECT_TEST_VAR").?);
    try std.testing.expectEqualStrings("ok", env.get("ZCONNECT_EMPTY_KEY_SKIP").?);
    try std.testing.expectEqualStrings("/tmp/test-codex-home", env.get("CODEX_HOME").?);
}

test "readLineAlloc handles LF, CRLF, empty lines, and final line without LF" {
    const allocator = std.testing.allocator;
    var reader = std.Io.Reader.fixed("first\r\n\nsecond\nlast");
    var line_buf = std.Io.Writer.Allocating.init(allocator);
    defer line_buf.deinit();

    try std.testing.expectEqualStrings("first", (try readLineAlloc(&reader, &line_buf, 1024)).?);
    try std.testing.expectEqualStrings("", (try readLineAlloc(&reader, &line_buf, 1024)).?);
    try std.testing.expectEqualStrings("second", (try readLineAlloc(&reader, &line_buf, 1024)).?);
    try std.testing.expectEqualStrings("last", (try readLineAlloc(&reader, &line_buf, 1024)).?);
    try std.testing.expect((try readLineAlloc(&reader, &line_buf, 1024)) == null);
}

test "truncateUtf8 preserves UTF-8 codepoint boundaries" {
    const s = "hello мир!";
    // "hello " = 6 bytes, 'м' = 2 bytes (6..8), 'и' = 2 bytes (8..10)
    try std.testing.expectEqualStrings("hello ", truncateUtf8(s, 7));
    try std.testing.expectEqualStrings("hello м", truncateUtf8(s, 8));
    try std.testing.expectEqualStrings(s, truncateUtf8(s, 100));
}

test "AgentSession unified union dispatches across backends" {
    if (builtin.os.tag == .windows) return;
    const allocator = std.testing.allocator;

    const Ctx = struct {
        saw_done: bool = false,
        fn cb(raw: *anyopaque, ev: types.AgentEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (ev.kind == .done) self.saw_done = true;
        }
    };
    var ctx = Ctx{};

    const mock_script =
        \\cat >/dev/null
        \\printf '{"type":"thread.started","thread_id":"th_union_1"}\n'
        \\printf '{"type":"turn.completed","usage":{"input_tokens":1,"output_tokens":2}}\n'
    ;
    const args = [_][]const u8{ "-c", mock_script, "--" };

    const sess = try AgentSession.start(
        allocator,
        std.testing.io,
        .{
            .kind = .codex,
            .cmd = "/bin/sh",
            .args = &args,
            .work_dir = ".",
            .mode = "yolo",
        },
        "",
        @ptrCast(&ctx),
        Ctx.cb,
    );
    defer sess.deinit();

    try std.testing.expect(sess.isAlive());
    try std.testing.expect(!try sess.steer("noop"));
    try sess.sendTurn(.{ .prompt = "test" });
    try std.testing.expectEqualStrings("th_union_1", sess.currentSessionId());
    try std.testing.expect(ctx.saw_done);
}

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(AgentSession);
    std.testing.refAllDecls(acp.AcpSession);
    std.testing.refAllDecls(codex.CodexSession);
    std.testing.refAllDecls(pi.PiSession);
}
