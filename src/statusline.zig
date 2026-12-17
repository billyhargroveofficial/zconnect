const std = @import("std");
const builtin = @import("builtin");
pub const types = @import("types.zig");
const agent_mod = @import("agent/mod.zig");

pub const default_timeout_ms: u64 = 5000;
const max_stdout_bytes: usize = 4096;

/// Serializes `StatuslineInput` to JSON matching `cc-connect`'s statusline protocol:
/// `{"model":{"id":"..."},"effort":{"level":"..."},"context_window":{"total_input_tokens":0,"context_window_size":0}}`
pub fn serializeInputJson(allocator: std.mem.Allocator, input: types.StatuslineInput) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();

    var jw: std.json.Stringify = .{
        .writer = &out.writer,
        .options = .{ .whitespace = .minified },
    };

    try jw.beginObject();
    try jw.objectField("model");
    try jw.beginObject();
    try jw.objectField("id");
    try jw.write(input.model_id);
    try jw.endObject();

    try jw.objectField("effort");
    try jw.beginObject();
    try jw.objectField("level");
    try jw.write(input.effort_level);
    try jw.endObject();

    try jw.objectField("context_window");
    try jw.beginObject();
    try jw.objectField("total_input_tokens");
    try jw.write(input.total_input_tokens);
    try jw.objectField("context_window_size");
    try jw.write(input.context_window_size);
    try jw.endObject();
    try jw.endObject();

    return out.toOwnedSlice();
}

/// Formats the fallback footer `<model> <effort> <pct>%` cleanly without extra whitespace.
pub fn formatDefaultFooter(allocator: std.mem.Allocator, input: types.StatuslineInput) ![]u8 {
    const pct: u64 = if (input.context_window_size > 0) blk: {
        const raw: u128 = (@as(u128, input.total_input_tokens) * 100) / @as(u128, input.context_window_size);
        break :blk @intCast(@min(raw, 100));
    } else 0;

    const model = std.mem.trim(u8, input.model_id, " \t\r\n");
    const effort = std.mem.trim(u8, input.effort_level, " \t\r\n");

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (model.len > 0) {
        try out.appendSlice(allocator, model);
        try out.append(allocator, ' ');
    }
    if (effort.len > 0) {
        try out.appendSlice(allocator, effort);
        try out.append(allocator, ' ');
    }

    var pct_buf: [32]u8 = undefined;
    const pct_str = std.fmt.bufPrint(&pct_buf, "{d}%", .{pct}) catch "0%";
    try out.appendSlice(allocator, pct_str);

    return out.toOwnedSlice(allocator);
}

/// Renders the reply footer. When `display.footer_style` is `"statusline"` and
/// `display.footer_command` is non-empty, spawns `footer_command`, writes the JSON
/// payload to stdin, closes stdin, and returns trimmed stdout. On any error, timeout,
/// non-zero exit code, or empty output, falls back to `formatDefaultFooter`.
pub fn renderFooter(
    allocator: std.mem.Allocator,
    io: std.Io,
    display: types.DisplayConfig,
    input: types.StatuslineInput,
) ![]u8 {
    return renderFooterWithTimeout(allocator, io, display, input, default_timeout_ms);
}

pub fn renderFooterWithTimeout(
    allocator: std.mem.Allocator,
    io: std.Io,
    display: types.DisplayConfig,
    input: types.StatuslineInput,
    timeout_ms: u64,
) ![]u8 {
    const style = std.mem.trim(u8, display.footer_style, " \t\r\n");
    const cmd = std.mem.trim(u8, display.footer_command, " \t\r\n");

    if (std.ascii.eqlIgnoreCase(style, "statusline") and cmd.len > 0) {
        if (runStatuslineCommand(allocator, io, cmd, input, timeout_ms)) |rendered| {
            if (rendered.len > 0) return rendered;
            allocator.free(rendered);
        } else |_| {}
    }

    return formatDefaultFooter(allocator, input);
}

const TimeoutWatcher = struct {
    io: std.Io,
    child: *const std.process.Child,
    done_event: *std.Io.Event,
    timed_out: *std.atomic.Value(bool),
    timeout_ms: u64,

    fn run(self: *TimeoutWatcher) void {
        const deadline_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds() + @as(i64, @intCast(self.timeout_ms));
        while (!self.done_event.isSet()) {
            const now_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
            const remaining = deadline_ms - now_ms;
            if (remaining <= 0) break;
            self.done_event.waitTimeout(self.io, .{
                .duration = .{
                    .raw = std.Io.Duration.fromMilliseconds(remaining),
                    .clock = .awake,
                },
            }) catch {};
        }

        if (!self.done_event.isSet()) {
            self.timed_out.store(true, .release);
            agent_mod.signalChildTerm(self.child);
            self.done_event.waitTimeout(self.io, .{
                .duration = .{
                    .raw = std.Io.Duration.fromMilliseconds(200),
                    .clock = .awake,
                },
            }) catch {};
            if (!self.done_event.isSet()) {
                agent_mod.signalChildKill(self.child);
            }
        }
    }
};

fn runStatuslineCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    command: []const u8,
    input: types.StatuslineInput,
    timeout_ms: u64,
) ![]u8 {
    const json_payload = try serializeInputJson(allocator, input);
    defer allocator.free(json_payload);

    var env_map = try agent_mod.buildChildEnv(allocator, &.{}, "");
    defer env_map.deinit();

    const argv: []const []const u8 = if (builtin.os.tag == .windows)
        &.{ "cmd.exe", "/C", command }
    else
        &.{ "/bin/sh", "-c", command };

    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = &env_map,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });

    // Write JSON to stdin and close immediately so script receives EOF.
    if (child.stdin) |stdin_file| {
        child.stdin = null;
        defer stdin_file.close(io);
        stdin_file.writeStreamingAll(io, json_payload) catch {};
    }

    const stdout_file = child.stdout orelse {
        child.kill(io);
        return error.MissingStdout;
    };
    child.stdout = null;

    var done_event: std.Io.Event = .unset;
    var timed_out = std.atomic.Value(bool).init(false);
    var watcher = TimeoutWatcher{
        .io = io,
        .child = &child,
        .done_event = &done_event,
        .timed_out = &timed_out,
        .timeout_ms = if (timeout_ms == 0) default_timeout_ms else timeout_ms,
    };

    const watcher_thread = std.Thread.spawn(.{}, TimeoutWatcher.run, .{&watcher}) catch null;

    var raw_out: std.ArrayList(u8) = .empty;
    defer raw_out.deinit(allocator);

    {
        defer stdout_file.close(io);
        var read_buf: [1024]u8 = undefined;
        var reader = stdout_file.readerStreaming(io, &read_buf);
        const r = &reader.interface;
        while (raw_out.items.len < max_stdout_bytes) {
            const avail = r.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => break,
                else => break,
            };
            const to_take = @min(avail.len, max_stdout_bytes - raw_out.items.len);
            try raw_out.appendSlice(allocator, avail[0..to_take]);
            r.toss(to_take);
        }
    }

    const term = child.wait(io) catch {
        done_event.set(io);
        if (watcher_thread) |t| t.join();
        return error.ChildWaitFailed;
    };

    done_event.set(io);
    if (watcher_thread) |t| t.join();

    if (timed_out.load(.acquire)) return error.StatuslineTimeout;

    switch (term) {
        .exited => |code| if (code != 0) return error.StatuslineFailed,
        else => return error.StatuslineFailed,
    }

    const trimmed = std.mem.trim(u8, raw_out.items, " \t\r\n");
    if (trimmed.len == 0) return error.EmptyOutput;
    return allocator.dupe(u8, trimmed);
}

// ============================================================================
// Unit Tests
// ============================================================================

test "serializeInputJson matches cc-connect statusline protocol" {
    const alloc = std.testing.allocator;
    const json = try serializeInputJson(alloc, .{
        .model_id = "claude-sonnet-4",
        .effort_level = "high",
        .total_input_tokens = 42000,
        .context_window_size = 200000,
    });
    defer alloc.free(json);

    try std.testing.expectEqualStrings(
        "{\"model\":{\"id\":\"claude-sonnet-4\"},\"effort\":{\"level\":\"high\"},\"context_window\":{\"total_input_tokens\":42000,\"context_window_size\":200000}}",
        json,
    );
}

test "formatDefaultFooter handles full, partial, and zero-window inputs" {
    const alloc = std.testing.allocator;

    const f1 = try formatDefaultFooter(alloc, .{
        .model_id = "gpt-5.4",
        .effort_level = "high",
        .total_input_tokens = 50000,
        .context_window_size = 200000,
    });
    defer alloc.free(f1);
    try std.testing.expectEqualStrings("gpt-5.4 high 25%", f1);

    const f2 = try formatDefaultFooter(alloc, .{
        .model_id = "claude-opus-4",
        .effort_level = "",
        .total_input_tokens = 250000,
        .context_window_size = 200000,
    });
    defer alloc.free(f2);
    try std.testing.expectEqualStrings("claude-opus-4 100%", f2);

    const f3 = try formatDefaultFooter(alloc, .{
        .model_id = "",
        .effort_level = "",
        .total_input_tokens = 123,
        .context_window_size = 0,
    });
    defer alloc.free(f3);
    try std.testing.expectEqualStrings("0%", f3);
}

test "renderFooter invokes real /bin/sh statusline script and reads stdin JSON" {
    if (builtin.os.tag == .windows) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const footer = try renderFooter(
        alloc,
        io,
        .{
            .footer_style = "statusline",
            .footer_command = "body=$(cat); printf 'SL:%s\n' \"$body\"",
        },
        .{
            .model_id = "gemini-3",
            .effort_level = "medium",
            .total_input_tokens = 1000,
            .context_window_size = 10000,
        },
    );
    defer alloc.free(footer);

    try std.testing.expect(std.mem.startsWith(u8, footer, "SL:{"));
    try std.testing.expect(std.mem.indexOf(u8, footer, "\"id\":\"gemini-3\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, footer, "\"level\":\"medium\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, footer, "\"total_input_tokens\":1000") != null);
    try std.testing.expect(std.mem.indexOf(u8, footer, "\"context_window_size\":10000") != null);
}

test "renderFooter falls back cleanly on failing command, empty output, or timeout" {
    if (builtin.os.tag == .windows) return;
    const alloc = std.testing.allocator;
    const io = std.testing.io;

    const input: types.StatuslineInput = .{
        .model_id = "codex-mini",
        .effort_level = "low",
        .total_input_tokens = 1500,
        .context_window_size = 3000,
    };

    // Non-zero exit -> fallback
    const f_fail = try renderFooter(alloc, io, .{
        .footer_style = "statusline",
        .footer_command = "exit 1",
    }, input);
    defer alloc.free(f_fail);
    try std.testing.expectEqualStrings("codex-mini low 50%", f_fail);

    // Empty stdout -> fallback
    const f_empty = try renderFooter(alloc, io, .{
        .footer_style = "statusline",
        .footer_command = "cat >/dev/null",
    }, input);
    defer alloc.free(f_empty);
    try std.testing.expectEqualStrings("codex-mini low 50%", f_empty);

    // Non-statusline style -> fallback without spawning
    const f_plain = try renderFooter(alloc, io, .{
        .footer_style = "default",
        .footer_command = "echo SHOULD_NOT_RUN",
    }, input);
    defer alloc.free(f_plain);
    try std.testing.expectEqualStrings("codex-mini low 50%", f_plain);

    // Timeout -> kills hung child and returns fallback
    const f_timeout = try renderFooterWithTimeout(alloc, io, .{
        .footer_style = "statusline",
        .footer_command = "exec sleep 10",
    }, input, 150);
    defer alloc.free(f_timeout);
    try std.testing.expectEqualStrings("codex-mini low 50%", f_timeout);
}
