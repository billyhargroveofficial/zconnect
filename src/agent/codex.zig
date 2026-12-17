const std = @import("std");
pub const types = @import("../types.zig");
const mod = @import("mod.zig");

const max_line_bytes: usize = 16 * 1024 * 1024;
const max_tool_result_bytes: usize = 800;
const max_stderr_bytes: usize = 32 * 1024;

pub const OwnedArgv = struct {
    args: std.ArrayList([]u8) = .empty,
    views: std.ArrayList([]const u8) = .empty,

    pub fn items(self: *const OwnedArgv) []const []const u8 {
        return self.views.items;
    }

    pub fn appendCopy(self: *OwnedArgv, allocator: std.mem.Allocator, s: []const u8) !void {
        const dup = try allocator.dupe(u8, s);
        errdefer allocator.free(dup);
        try self.args.append(allocator, dup);
        try self.views.append(allocator, dup);
    }

    pub fn appendOwned(self: *OwnedArgv, allocator: std.mem.Allocator, owned: []u8) !void {
        errdefer allocator.free(owned);
        try self.args.append(allocator, owned);
        try self.views.append(allocator, owned);
    }

    pub fn deinit(self: *OwnedArgv, allocator: std.mem.Allocator) void {
        for (self.args.items) |a| allocator.free(a);
        self.args.deinit(allocator);
        self.views.deinit(allocator);
    }
};

const OwnedKeyValue = struct {
    key: []u8,
    value: []u8,
};

pub const CodexSession = struct {
    allocator: std.mem.Allocator,
    io: std.Io,

    cmd: []u8,
    extra_args: std.ArrayList([]u8) = .empty,
    work_dir: []u8,
    model: []u8,
    reasoning_effort: []u8,
    mode: []u8,
    codex_home: []u8,
    env_owned: std.ArrayList(OwnedKeyValue) = .empty,
    env_views: std.ArrayList(types.KeyValue) = .empty,

    on_event_ctx: *anyopaque,
    on_event: mod.EventCallback,

    alive: std.atomic.Value(bool) = .init(false),
    aborted: std.atomic.Value(bool) = .init(false),

    state_mutex: std.Io.Mutex = .init,
    session_id_buf: [256]u8 = undefined,
    session_id_len: std.atomic.Value(usize) = .init(0),

    turn_mutex: std.Io.Mutex = .init,

    active_mutex: std.Io.Mutex = .init,
    active_child: ?*std.process.Child = null,

    pub fn start(
        allocator: std.mem.Allocator,
        io: std.Io,
        cfg: types.AgentConfig,
        resume_session_id: []const u8,
        on_event_ctx: *anyopaque,
        on_event: mod.EventCallback,
    ) !*CodexSession {
        const self = try allocator.create(CodexSession);
        errdefer allocator.destroy(self);

        const cmd_dup = try allocator.dupe(u8, if (cfg.cmd.len > 0) cfg.cmd else "codex");
        errdefer allocator.free(cmd_dup);
        const work_dir_dup = try allocator.dupe(u8, if (cfg.work_dir.len > 0) cfg.work_dir else ".");
        errdefer allocator.free(work_dir_dup);
        const model_dup = try allocator.dupe(u8, cfg.model);
        errdefer allocator.free(model_dup);
        const effort_dup = try allocator.dupe(u8, cfg.reasoning_effort);
        errdefer allocator.free(effort_dup);
        const mode_dup = try allocator.dupe(u8, cfg.mode);
        errdefer allocator.free(mode_dup);
        const codex_home_dup = try allocator.dupe(u8, cfg.codex_home);
        errdefer allocator.free(codex_home_dup);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .cmd = cmd_dup,
            .work_dir = work_dir_dup,
            .model = model_dup,
            .reasoning_effort = effort_dup,
            .mode = mode_dup,
            .codex_home = codex_home_dup,
            .on_event_ctx = on_event_ctx,
            .on_event = on_event,
        };
        errdefer self.freeCollections();

        for (cfg.args) |a| {
            const dup = try allocator.dupe(u8, a);
            errdefer allocator.free(dup);
            try self.extra_args.append(allocator, dup);
        }
        for (cfg.env) |kv| {
            const k = try allocator.dupe(u8, kv.key);
            errdefer allocator.free(k);
            const v = try allocator.dupe(u8, kv.value);
            errdefer allocator.free(v);
            try self.env_owned.append(allocator, .{ .key = k, .value = v });
            try self.env_views.append(allocator, .{ .key = k, .value = v });
        }

        if (resume_session_id.len > 0) {
            self.setSessionId(resume_session_id);
        }
        self.alive.store(true, .release);
        return self;
    }

    fn freeCollections(self: *CodexSession) void {
        for (self.extra_args.items) |a| self.allocator.free(a);
        self.extra_args.deinit(self.allocator);
        for (self.env_owned.items) |kv| {
            self.allocator.free(kv.key);
            self.allocator.free(kv.value);
        }
        self.env_owned.deinit(self.allocator);
        self.env_views.deinit(self.allocator);
    }

    pub fn deinit(self: *CodexSession) void {
        self.alive.store(false, .release);
        self.abort();
        // Wait for any in-flight turn to exit cleanly before freeing memory.
        self.turn_mutex.lockUncancelable(self.io);
        self.turn_mutex.unlock(self.io);

        self.freeCollections();
        self.allocator.free(self.cmd);
        self.allocator.free(self.work_dir);
        self.allocator.free(self.model);
        self.allocator.free(self.reasoning_effort);
        self.allocator.free(self.mode);
        self.allocator.free(self.codex_home);
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    pub fn isAlive(self: *const CodexSession) bool {
        return self.alive.load(.acquire);
    }

    pub fn currentSessionId(self: *const CodexSession) []const u8 {
        const len = self.session_id_len.load(.acquire);
        return self.session_id_buf[0..len];
    }

    fn setSessionId(self: *CodexSession, sid: []const u8) void {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        const n = @min(sid.len, self.session_id_buf.len);
        @memcpy(self.session_id_buf[0..n], sid[0..n]);
        self.session_id_len.store(n, .release);
    }

    pub fn steer(self: *CodexSession, text: []const u8) !bool {
        _ = self;
        _ = text;
        return false;
    }

    pub fn abort(self: *CodexSession) void {
        self.aborted.store(true, .release);
        self.active_mutex.lockUncancelable(self.io);
        defer self.active_mutex.unlock(self.io);
        if (self.active_child) |c| {
            mod.signalChildTerm(c);
        }
    }

    pub fn sendTurn(self: *CodexSession, req: mod.TurnRequest) !void {
        if (!self.isAlive()) return error.SessionClosed;

        self.turn_mutex.lockUncancelable(self.io);
        defer self.turn_mutex.unlock(self.io);

        self.aborted.store(false, .release);

        const effective_sid = if (req.session_id.len > 0) req.session_id else self.currentSessionId();
        const effective_model = if (req.model_override.len > 0) req.model_override else self.model;
        const effective_effort = if (req.effort_override.len > 0) req.effort_override else self.reasoning_effort;

        var extra_views: std.ArrayList([]const u8) = .empty;
        defer extra_views.deinit(self.allocator);
        for (self.extra_args.items) |a| try extra_views.append(self.allocator, a);

        var argv = try buildExecArgs(
            self.allocator,
            self.cmd,
            extra_views.items,
            self.work_dir,
            self.mode,
            effective_model,
            effective_effort,
            effective_sid,
            req.images,
        );
        defer argv.deinit(self.allocator);

        var env_map = try mod.buildChildEnv(self.allocator, self.env_views.items, self.codex_home);
        defer env_map.deinit();

        var child = try std.process.spawn(self.io, .{
            .argv = argv.items(),
            .cwd = mod.childCwd(self.work_dir),
            .environ_map = &env_map,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        });

        // Write full prompt to stdin and close immediately so Codex never blocks waiting for EOF.
        if (child.stdin) |stdin_file| {
            child.stdin = null;
            defer stdin_file.close(self.io);
            if (req.prompt.len > 0) {
                stdin_file.writeStreamingAll(self.io, req.prompt) catch {};
            }
        }

        const stdout_file = child.stdout.?;
        const stderr_file = child.stderr.?;
        child.stdout = null;
        child.stderr = null;

        self.active_mutex.lockUncancelable(self.io);
        self.active_child = &child;
        self.active_mutex.unlock(self.io);

        var stderr_ctx = StderrCollector{
            .io = self.io,
            .file = stderr_file,
        };
        const stderr_thread = std.Thread.spawn(.{}, StderrCollector.run, .{&stderr_ctx}) catch null;
        if (stderr_thread == null) {
            stderr_file.close(self.io);
        }

        var terminal_seen = false;
        {
            defer stdout_file.close(self.io);
            var read_buf: [8192]u8 = undefined;
            var file_reader = stdout_file.readerStreaming(self.io, &read_buf);
            var line_buf = std.Io.Writer.Allocating.init(self.allocator);
            defer line_buf.deinit();

            while (true) {
                const line = mod.readLineAlloc(&file_reader.interface, &line_buf, max_line_bytes) catch |err| switch (err) {
                    error.StreamTooLong => continue,
                    else => break,
                } orelse break;

                const trimmed = std.mem.trim(u8, line, " \t\r\n");
                if (trimmed.len == 0) continue;

                const res = self.handleEventLine(trimmed, effective_model, effective_effort);
                if (res.terminal) terminal_seen = true;
            }
        }

        if (stderr_thread) |t| t.join();

        self.active_mutex.lockUncancelable(self.io);
        self.active_child = null;
        self.active_mutex.unlock(self.io);

        const term = child.wait(self.io) catch |err| {
            if (!terminal_seen) {
                self.on_event(self.on_event_ctx, .{
                    .kind = .err,
                    .text = @errorName(err),
                    .session_id = self.currentSessionId(),
                    .is_final = true,
                });
            }
            return err;
        };

        const exited_ok = switch (term) {
            .exited => |code| code == 0,
            else => false,
        };

        if (!terminal_seen) {
            if (!exited_ok and !self.aborted.load(.acquire)) {
                const stderr_msg = std.mem.trim(u8, stderr_ctx.slice(), " \t\r\n");
                const err_text = if (stderr_msg.len > 0) stderr_msg else "codex process exited with non-zero status";
                self.on_event(self.on_event_ctx, .{
                    .kind = .err,
                    .text = err_text,
                    .session_id = self.currentSessionId(),
                    .model = effective_model,
                    .effort = effective_effort,
                    .is_final = true,
                });
            }
            self.on_event(self.on_event_ctx, .{
                .kind = .done,
                .session_id = self.currentSessionId(),
                .model = effective_model,
                .effort = effective_effort,
                .is_final = true,
            });
        }
    }

    /// Runs a short-lived `codex app-server` RPC session to compact the current thread,
    /// matching `cc-connect/agent/codex/exec_compact.go`.
    pub fn compact(self: *CodexSession) !void {
        if (!self.isAlive()) return error.SessionClosed;
        const tid = self.currentSessionId();
        if (tid.len == 0) return error.NoSessionId;

        self.turn_mutex.lockUncancelable(self.io);
        defer self.turn_mutex.unlock(self.io);

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);
        try argv.append(self.allocator, self.cmd);
        for (self.extra_args.items) |a| try argv.append(self.allocator, a);
        try argv.append(self.allocator, "app-server");

        var env_map = try mod.buildChildEnv(self.allocator, self.env_views.items, self.codex_home);
        defer env_map.deinit();

        var child = try std.process.spawn(self.io, .{
            .argv = argv.items,
            .cwd = mod.childCwd(self.work_dir),
            .environ_map = &env_map,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        defer child.kill(self.io);

        const stdin_file = child.stdin.?;
        const stdout_file = child.stdout.?;
        child.stdin = null;
        child.stdout = null;
        defer stdin_file.close(self.io);
        defer stdout_file.close(self.io);

        var read_buf: [4096]u8 = undefined;
        var file_reader = stdout_file.readerStreaming(self.io, &read_buf);
        var line_buf = std.Io.Writer.Allocating.init(self.allocator);
        defer line_buf.deinit();

        try stdin_file.writeStreamingAll(
            self.io,
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"clientInfo\":{\"name\":\"zconnect-codex-compact\",\"title\":\"zconnect Codex Compact\",\"version\":\"1.0.0\"},\"capabilities\":{\"experimentalApi\":true}}}\n",
        );
        try awaitAppServerResponse(self.allocator, &file_reader.interface, &line_buf, 1);

        try stdin_file.writeStreamingAll(
            self.io,
            "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}\n",
        );

        {
            var req_buf = std.Io.Writer.Allocating.init(self.allocator);
            defer req_buf.deinit();
            var jw: std.json.Stringify = .{ .writer = &req_buf.writer };
            try jw.beginObject();
            try jw.objectField("jsonrpc");
            try jw.write("2.0");
            try jw.objectField("id");
            try jw.write(@as(u64, 2));
            try jw.objectField("method");
            try jw.write("thread/resume");
            try jw.objectField("params");
            try jw.beginObject();
            try jw.objectField("threadId");
            try jw.write(tid);
            try jw.objectField("excludeTurns");
            try jw.write(true);
            try jw.endObject();
            try jw.endObject();
            try req_buf.writer.writeByte('\n');
            try stdin_file.writeStreamingAll(self.io, req_buf.written());
        }
        try awaitAppServerResponse(self.allocator, &file_reader.interface, &line_buf, 2);

        {
            var req_buf = std.Io.Writer.Allocating.init(self.allocator);
            defer req_buf.deinit();
            var jw: std.json.Stringify = .{ .writer = &req_buf.writer };
            try jw.beginObject();
            try jw.objectField("jsonrpc");
            try jw.write("2.0");
            try jw.objectField("id");
            try jw.write(@as(u64, 3));
            try jw.objectField("method");
            try jw.write("thread/compact/start");
            try jw.objectField("params");
            try jw.beginObject();
            try jw.objectField("threadId");
            try jw.write(tid);
            try jw.endObject();
            try jw.endObject();
            try req_buf.writer.writeByte('\n');
            try stdin_file.writeStreamingAll(self.io, req_buf.written());
        }
        try awaitAppServerResponse(self.allocator, &file_reader.interface, &line_buf, 3);

        while (try mod.readLineAlloc(&file_reader.interface, &line_buf, max_line_bytes)) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r\n");
            if (trimmed.len == 0) continue;
            const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, trimmed, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            const method = mod.jsonGetString(parsed.value.object, "method") orelse continue;
            if (std.mem.eql(u8, method, "thread/compacted") or std.mem.eql(u8, method, "turn/completed")) {
                return;
            }
            if (std.mem.eql(u8, method, "turn/failed") or std.mem.eql(u8, method, "error")) {
                return error.CompactFailed;
            }
            if (std.mem.eql(u8, method, "item/completed")) {
                if (mod.jsonGetObject(parsed.value.object, "params")) |p| {
                    if (mod.jsonGetObject(p, "item")) |it| {
                        if (mod.jsonGetString(it, "type")) |t| {
                            if (std.mem.eql(u8, t, "contextCompaction")) return;
                        }
                    }
                }
            }
        }
        return error.CompactFailed;
    }

    /// Parses one NDJSON line from `codex exec --json` and dispatches normalized `AgentEvent`s.
    pub fn handleEventLine(
        self: *CodexSession,
        line: []const u8,
        model: []const u8,
        effort: []const u8,
    ) ParseLineOutcome {
        var new_sid_buf: [256]u8 = undefined;
        var new_sid_len: usize = 0;
        const outcome = parseEventLine(
            self.allocator,
            line,
            self.currentSessionId(),
            model,
            effort,
            &new_sid_buf,
            &new_sid_len,
            self.on_event_ctx,
            self.on_event,
        );
        if (new_sid_len > 0) {
            self.setSessionId(new_sid_buf[0..new_sid_len]);
        }
        return outcome;
    }
};

fn awaitAppServerResponse(
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    line_buf: *std.Io.Writer.Allocating,
    expected_id: i64,
) !void {
    while (try mod.readLineAlloc(reader, line_buf, max_line_bytes)) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) continue;
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch continue;
        defer parsed.deinit();
        if (parsed.value != .object) continue;
        const obj = parsed.value.object;
        if (mod.jsonGetString(obj, "method") != null) continue;
        const id = mod.jsonGetI64(obj, "id") orelse continue;
        if (id != expected_id) continue;
        if (obj.get("error")) |ev| {
            if (ev != .null) return error.CompactFailed;
        }
        return;
    }
    return error.UnexpectedEof;
}

const StderrCollector = struct {
    io: std.Io,
    file: std.Io.File,
    buf: [max_stderr_bytes]u8 = undefined,
    len: usize = 0,

    fn run(self: *StderrCollector) void {
        defer self.file.close(self.io);
        var tmp: [2048]u8 = undefined;
        var file_reader = self.file.readerStreaming(self.io, &.{});
        while (true) {
            const n = file_reader.interface.readSliceShort(&tmp) catch break;
            if (n == 0) break;
            if (self.len < self.buf.len) {
                const space = self.buf.len - self.len;
                const copy_n = @min(space, n);
                @memcpy(self.buf[self.len .. self.len + copy_n], tmp[0..copy_n]);
                self.len += copy_n;
            }
        }
    }

    fn slice(self: *const StderrCollector) []const u8 {
        return self.buf[0..self.len];
    }
};

// ── CLI argv builder & pure NDJSON event parser ──────────────────────────────

pub fn buildExecArgs(
    allocator: std.mem.Allocator,
    cmd: []const u8,
    extra_args: []const []const u8,
    work_dir: []const u8,
    mode: []const u8,
    model: []const u8,
    effort: []const u8,
    resume_session_id: []const u8,
    images: []const []const u8,
) !OwnedArgv {
    var out: OwnedArgv = .{};
    errdefer out.deinit(allocator);

    try out.appendCopy(allocator, if (cmd.len > 0) cmd else "codex");
    for (extra_args) |a| {
        try out.appendCopy(allocator, a);
    }

    const is_resume = resume_session_id.len > 0;
    try out.appendCopy(allocator, "exec");
    if (is_resume) {
        try out.appendCopy(allocator, "resume");
    }
    try out.appendCopy(allocator, "--skip-git-repo-check");

    // Mode -> sandbox + approval flags matching cc-connect/agent/codex/session.go.
    if (std.ascii.eqlIgnoreCase(mode, "yolo")) {
        try out.appendCopy(allocator, "--dangerously-bypass-approvals-and-sandbox");
    } else if (std.ascii.eqlIgnoreCase(mode, "auto-edit") or
        std.ascii.eqlIgnoreCase(mode, "full-auto") or
        std.ascii.eqlIgnoreCase(mode, "auto"))
    {
        if (is_resume) {
            try out.appendCopy(allocator, "-c");
            try out.appendCopy(allocator, "sandbox_mode=\"workspace-write\"");
            try out.appendCopy(allocator, "-c");
            try out.appendCopy(allocator, "approval_policy=\"never\"");
        } else {
            try out.appendCopy(allocator, "--sandbox");
            try out.appendCopy(allocator, "workspace-write");
            try out.appendCopy(allocator, "-c");
            try out.appendCopy(allocator, "approval_policy=\"never\"");
        }
    } else {
        if (is_resume) {
            try out.appendCopy(allocator, "-c");
            try out.appendCopy(allocator, "sandbox_mode=\"read-only\"");
            try out.appendCopy(allocator, "-c");
            try out.appendCopy(allocator, "approval_policy=\"never\"");
        } else {
            try out.appendCopy(allocator, "--sandbox");
            try out.appendCopy(allocator, "read-only");
            try out.appendCopy(allocator, "-c");
            try out.appendCopy(allocator, "approval_policy=\"never\"");
        }
    }

    if (model.len > 0) {
        try out.appendCopy(allocator, "-m");
        try out.appendCopy(allocator, model);
    }
    if (effort.len > 0) {
        try out.appendCopy(allocator, "-c");
        const cfg_str = try std.fmt.allocPrint(allocator, "model_reasoning_effort=\"{s}\"", .{effort});
        try out.appendOwned(allocator, cfg_str);
    }

    if (is_resume) {
        try out.appendCopy(allocator, resume_session_id);
        for (images) |img| {
            try out.appendCopy(allocator, "--image");
            try out.appendCopy(allocator, img);
        }
        try out.appendCopy(allocator, "--json");
        try out.appendCopy(allocator, "-");
    } else {
        for (images) |img| {
            try out.appendCopy(allocator, "--image");
            try out.appendCopy(allocator, img);
        }
        try out.appendCopy(allocator, "--json");
        if (work_dir.len > 0) {
            try out.appendCopy(allocator, "--cd");
            try out.appendCopy(allocator, work_dir);
        }
        try out.appendCopy(allocator, "-");
    }

    return out;
}

pub const ParseLineOutcome = struct {
    terminal: bool = false,
};

pub fn parseEventLine(
    allocator: std.mem.Allocator,
    line: []const u8,
    current_session_id: []const u8,
    model: []const u8,
    effort: []const u8,
    out_new_session_id_buf: ?*[256]u8,
    out_new_session_id_len: ?*usize,
    on_event_ctx: *anyopaque,
    on_event: mod.EventCallback,
) ParseLineOutcome {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, line, .{}) catch return .{};
    defer parsed.deinit();
    if (parsed.value != .object) return .{};
    const obj = parsed.value.object;

    const event_type = mod.jsonGetString(obj, "type") orelse return .{};

    if (std.mem.eql(u8, event_type, "thread.started")) {
        if (mod.jsonGetString(obj, "thread_id")) |tid| {
            if (tid.len > 0) {
                if (out_new_session_id_buf) |buf| {
                    const n = @min(tid.len, buf.len);
                    @memcpy(buf[0..n], tid[0..n]);
                    if (out_new_session_id_len) |l| l.* = n;
                }
                on_event(on_event_ctx, .{
                    .kind = .session_id,
                    .session_id = tid,
                    .model = model,
                    .effort = effort,
                });
            }
        }
        return .{};
    }

    if (std.mem.eql(u8, event_type, "item.started")) {
        if (mod.jsonGetObject(obj, "item")) |item| {
            handleItemStarted(allocator, item, current_session_id, on_event_ctx, on_event);
        }
        return .{};
    }

    if (std.mem.eql(u8, event_type, "item.updated")) {
        if (mod.jsonGetObject(obj, "item")) |item| {
            const item_type = mod.jsonGetString(item, "type") orelse "";
            if (std.mem.eql(u8, item_type, "todo_list")) {
                const summary = formatTodoListSummary(allocator, item) catch &.{};
                defer if (summary.len > 0) allocator.free(summary);
                on_event(on_event_ctx, .{
                    .kind = .tool_use,
                    .tool_name = "UpdatePlan",
                    .tool_input = summary,
                    .tool_call_id = mod.jsonGetString(item, "id") orelse "",
                    .session_id = current_session_id,
                });
            }
        }
        return .{};
    }

    if (std.mem.eql(u8, event_type, "item.completed")) {
        if (mod.jsonGetObject(obj, "item")) |item| {
            handleItemCompleted(allocator, item, current_session_id, on_event_ctx, on_event);
        }
        return .{};
    }

    if (std.mem.eql(u8, event_type, "turn.completed")) {
        var usage: types.UsageStats = .{};
        if (mod.jsonGetObject(obj, "usage")) |uobj| {
            usage.input_tokens = mod.jsonGetU64(uobj, "input_tokens") orelse 0;
            usage.cached_input_tokens = mod.jsonGetU64(uobj, "cached_input_tokens") orelse 0;
            usage.output_tokens = mod.jsonGetU64(uobj, "output_tokens") orelse 0;
            usage.context_window_size = mod.jsonGetU64(uobj, "context_window_size") orelse 0;
        }
        on_event(on_event_ctx, .{
            .kind = .result,
            .session_id = current_session_id,
            .model = model,
            .effort = effort,
            .usage = usage,
            .is_final = true,
        });
        on_event(on_event_ctx, .{
            .kind = .done,
            .session_id = current_session_id,
            .model = model,
            .effort = effort,
            .usage = usage,
            .is_final = true,
        });
        return .{ .terminal = true };
    }

    if (std.mem.eql(u8, event_type, "turn.failed")) {
        var err_msg: []const u8 = "turn failed (no details)";
        if (mod.jsonGetObject(obj, "error")) |eobj| {
            if (mod.jsonGetString(eobj, "message")) |m| {
                if (m.len > 0) err_msg = m;
            }
        } else if (mod.jsonGetString(obj, "message")) |m| {
            if (m.len > 0) err_msg = m;
        }
        on_event(on_event_ctx, .{
            .kind = .err,
            .text = err_msg,
            .session_id = current_session_id,
            .model = model,
            .effort = effort,
            .is_final = true,
        });
        return .{ .terminal = true };
    }

    if (std.mem.eql(u8, event_type, "error")) {
        const msg = mod.jsonGetString(obj, "message") orelse "";
        if (msg.len > 0 and
            std.mem.find(u8, msg, "Reconnecting") == null and
            std.mem.find(u8, msg, "Falling back") == null)
        {
            on_event(on_event_ctx, .{
                .kind = .err,
                .text = msg,
                .session_id = current_session_id,
                .model = model,
                .effort = effort,
            });
        }
        return .{};
    }

    return .{};
}

fn handleItemStarted(
    allocator: std.mem.Allocator,
    item: std.json.ObjectMap,
    session_id: []const u8,
    on_event_ctx: *anyopaque,
    on_event: mod.EventCallback,
) void {
    const item_type = mod.jsonGetString(item, "type") orelse return;
    const call_id = mod.jsonGetString(item, "id") orelse "";

    if (std.mem.eql(u8, item_type, "command_execution")) {
        on_event(on_event_ctx, .{
            .kind = .tool_use,
            .tool_name = "Bash",
            .tool_input = mod.jsonGetString(item, "command") orelse "",
            .tool_call_id = call_id,
            .session_id = session_id,
        });
    } else if (std.mem.eql(u8, item_type, "function_call")) {
        on_event(on_event_ctx, .{
            .kind = .tool_use,
            .tool_name = mod.jsonGetString(item, "name") orelse "function_call",
            .tool_input = mod.jsonGetString(item, "arguments") orelse "",
            .tool_call_id = call_id,
            .session_id = session_id,
        });
    } else if (std.mem.eql(u8, item_type, "mcp_tool_call")) {
        const name = formatMcpToolName(allocator, item) catch &.{};
        defer if (name.len > 0) allocator.free(name);
        const input = formatMcpToolInput(allocator, item) catch &.{};
        defer if (input.len > 0) allocator.free(input);
        on_event(on_event_ctx, .{
            .kind = .tool_use,
            .tool_name = if (name.len > 0) name else "MCP",
            .tool_input = input,
            .tool_call_id = call_id,
            .session_id = session_id,
        });
    } else if (std.mem.eql(u8, item_type, "file_change")) {
        const summary = formatFileChangeSummary(allocator, item) catch &.{};
        defer if (summary.len > 0) allocator.free(summary);
        on_event(on_event_ctx, .{
            .kind = .tool_use,
            .tool_name = "ApplyPatch",
            .tool_input = summary,
            .tool_call_id = call_id,
            .session_id = session_id,
        });
    } else if (std.mem.eql(u8, item_type, "todo_list")) {
        const summary = formatTodoListSummary(allocator, item) catch &.{};
        defer if (summary.len > 0) allocator.free(summary);
        on_event(on_event_ctx, .{
            .kind = .tool_use,
            .tool_name = "UpdatePlan",
            .tool_input = summary,
            .tool_call_id = call_id,
            .session_id = session_id,
        });
    }
}

fn handleItemCompleted(
    allocator: std.mem.Allocator,
    item: std.json.ObjectMap,
    session_id: []const u8,
    on_event_ctx: *anyopaque,
    on_event: mod.EventCallback,
) void {
    const item_type = mod.jsonGetString(item, "type") orelse return;
    const call_id = mod.jsonGetString(item, "id") orelse "";

    if (std.mem.eql(u8, item_type, "reasoning")) {
        const text = extractItemText(allocator, item, "summary") catch &.{};
        defer if (text.len > 0) allocator.free(text);
        if (text.len > 0) {
            on_event(on_event_ctx, .{
                .kind = .thinking,
                .text = text,
                .session_id = session_id,
            });
        }
        return;
    }

    if (std.mem.eql(u8, item_type, "agent_message") or std.mem.eql(u8, item_type, "message")) {
        const text = extractItemText(allocator, item, "content") catch &.{};
        defer if (text.len > 0) allocator.free(text);
        if (text.len > 0) {
            on_event(on_event_ctx, .{
                .kind = .text,
                .text = text,
                .session_id = session_id,
            });
        }
        return;
    }

    if (std.mem.eql(u8, item_type, "command_execution")) {
        const command = mod.jsonGetString(item, "command") orelse "";
        const output = std.mem.trim(u8, mod.jsonGetString(item, "aggregated_output") orelse "", " \t\r\n");
        on_event(on_event_ctx, .{
            .kind = .tool_result,
            .tool_name = "Bash",
            .tool_input = command,
            .tool_call_id = call_id,
            .text = mod.truncateUtf8(output, max_tool_result_bytes),
            .session_id = session_id,
        });
        return;
    }

    if (std.mem.eql(u8, item_type, "function_call")) {
        const name = mod.jsonGetString(item, "name") orelse "function_call";
        const output = std.mem.trim(u8, mod.jsonGetString(item, "output") orelse "", " \t\r\n");
        on_event(on_event_ctx, .{
            .kind = .tool_result,
            .tool_name = name,
            .tool_call_id = call_id,
            .text = mod.truncateUtf8(output, max_tool_result_bytes),
            .session_id = session_id,
        });
        return;
    }

    if (std.mem.eql(u8, item_type, "mcp_tool_call")) {
        const name = formatMcpToolName(allocator, item) catch &.{};
        defer if (name.len > 0) allocator.free(name);
        const result_text = extractMcpResultText(allocator, item) catch &.{};
        defer if (result_text.len > 0) allocator.free(result_text);
        const trimmed = std.mem.trim(u8, result_text, " \t\r\n");
        on_event(on_event_ctx, .{
            .kind = .tool_result,
            .tool_name = if (name.len > 0) name else "MCP",
            .tool_call_id = call_id,
            .text = mod.truncateUtf8(trimmed, max_tool_result_bytes),
            .session_id = session_id,
        });
        return;
    }

    if (std.mem.eql(u8, item_type, "file_change")) {
        const summary = formatFileChangeSummary(allocator, item) catch &.{};
        defer if (summary.len > 0) allocator.free(summary);
        on_event(on_event_ctx, .{
            .kind = .tool_result,
            .tool_name = "ApplyPatch",
            .tool_call_id = call_id,
            .text = mod.truncateUtf8(summary, max_tool_result_bytes),
            .session_id = session_id,
        });
        return;
    }

    if (std.mem.eql(u8, item_type, "error")) {
        const msg = mod.jsonGetString(item, "message") orelse "";
        if (msg.len > 0 and
            std.mem.find(u8, msg, "Falling back") == null and
            !(std.mem.find(u8, msg, "Model metadata for ") != null and std.mem.find(u8, msg, "not found") != null))
        {
            on_event(on_event_ctx, .{
                .kind = .err,
                .text = msg,
                .session_id = session_id,
            });
        }
        return;
    }

    if (knownToolName(item_type)) |tool_name| {
        const input = extractCodexToolInput(allocator, item) catch &.{};
        defer if (input.len > 0) allocator.free(input);
        on_event(on_event_ctx, .{
            .kind = .tool_use,
            .tool_name = tool_name,
            .tool_input = input,
            .tool_call_id = call_id,
            .session_id = session_id,
        });
    }
}

fn knownToolName(item_type: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, item_type, "web_search")) return "WebSearch";
    if (std.mem.eql(u8, item_type, "file_search")) return "FileSearch";
    if (std.mem.eql(u8, item_type, "code_interpreter")) return "CodeInterpreter";
    if (std.mem.eql(u8, item_type, "computer_use")) return "ComputerUse";
    if (std.mem.eql(u8, item_type, "mcp_tool")) return "MCP";
    return null;
}

fn extractItemText(allocator: std.mem.Allocator, item: std.json.ObjectMap, array_key: []const u8) ![]u8 {
    if (mod.jsonGetString(item, "text")) |t| {
        if (t.len > 0) return allocator.dupe(u8, t);
    }
    if (mod.jsonGetArray(item, array_key)) |arr| {
        var out = std.Io.Writer.Allocating.init(allocator);
        errdefer out.deinit();
        for (arr) |elem| {
            if (elem != .object) continue;
            if (mod.jsonGetString(elem.object, "text")) |t| {
                if (t.len > 0) {
                    if (out.written().len > 0) try out.writer.writeByte('\n');
                    try out.writer.writeAll(t);
                }
            }
        }
        return out.toOwnedSlice();
    }
    return allocator.dupe(u8, "");
}

fn formatMcpToolName(allocator: std.mem.Allocator, item: std.json.ObjectMap) ![]u8 {
    const server = mod.jsonGetString(item, "server") orelse "";
    const tool = mod.jsonGetString(item, "tool") orelse "";
    if (server.len > 0 and tool.len > 0) {
        return std.fmt.allocPrint(allocator, "MCP {s}.{s}", .{ server, tool });
    }
    if (tool.len > 0) return std.fmt.allocPrint(allocator, "MCP {s}", .{tool});
    if (server.len > 0) return std.fmt.allocPrint(allocator, "MCP {s}", .{server});
    return allocator.dupe(u8, "MCP");
}

fn formatMcpToolInput(allocator: std.mem.Allocator, item: std.json.ObjectMap) ![]u8 {
    const args_val = item.get("arguments") orelse return allocator.dupe(u8, "");
    return switch (args_val) {
        .null => allocator.dupe(u8, ""),
        .string => |s| allocator.dupe(u8, s),
        else => std.json.Stringify.valueAlloc(allocator, args_val, .{}),
    };
}

fn extractMcpResultText(allocator: std.mem.Allocator, item: std.json.ObjectMap) ![]u8 {
    if (item.get("error")) |ev| {
        switch (ev) {
            .string => |s| if (s.len > 0) return allocator.dupe(u8, s),
            .object => |eo| if (mod.jsonGetString(eo, "message")) |m| {
                if (m.len > 0) return allocator.dupe(u8, m);
            },
            else => {},
        }
    }
    const result_obj = mod.jsonGetObject(item, "result") orelse return allocator.dupe(u8, "");
    const content = mod.jsonGetArray(result_obj, "content") orelse return allocator.dupe(u8, "");
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    for (content) |blk| {
        if (blk != .object) continue;
        if (mod.jsonGetString(blk.object, "text")) |t| {
            if (t.len > 0) {
                if (out.written().len > 0) try out.writer.writeByte('\n');
                try out.writer.writeAll(t);
            }
        }
    }
    return out.toOwnedSlice();
}

fn formatFileChangeSummary(allocator: std.mem.Allocator, item: std.json.ObjectMap) ![]u8 {
    const changes = mod.jsonGetObject(item, "changes") orelse return allocator.dupe(u8, "");
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    var it = changes.iterator();
    while (it.next()) |entry| {
        if (out.written().len > 0) try out.writer.writeAll(", ");
        var kind: []const u8 = "";
        if (entry.value_ptr.* == .object) {
            kind = mod.jsonGetString(entry.value_ptr.object, "type") orelse "";
        }
        if (kind.len > 0) {
            try out.writer.print("{s} {s}", .{ kind, entry.key_ptr.* });
        } else {
            try out.writer.writeAll(entry.key_ptr.*);
        }
    }
    return out.toOwnedSlice();
}

fn formatTodoListSummary(allocator: std.mem.Allocator, item: std.json.ObjectMap) ![]u8 {
    const items = mod.jsonGetArray(item, "items") orelse return allocator.dupe(u8, "");
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    for (items) |entry| {
        if (entry != .object) continue;
        const text = mod.jsonGetString(entry.object, "text") orelse continue;
        if (text.len == 0) continue;
        if (out.written().len > 0) try out.writer.writeAll(" | ");
        const done = mod.jsonGetBool(entry.object, "completed") orelse false;
        try out.writer.print("{s} {s}", .{ if (done) "✔" else "◻", text });
    }
    return out.toOwnedSlice();
}

fn extractCodexToolInput(allocator: std.mem.Allocator, item: std.json.ObjectMap) ![]u8 {
    if (mod.jsonGetObject(item, "action")) |act| {
        if (mod.jsonGetArray(act, "queries")) |queries| {
            var out = std.Io.Writer.Allocating.init(allocator);
            errdefer out.deinit();
            for (queries) |q| {
                if (q == .string and q.string.len > 0) {
                    if (out.written().len > 0) try out.writer.writeByte('\n');
                    try out.writer.writeAll(q.string);
                }
            }
            if (out.written().len > 0) return out.toOwnedSlice();
            out.deinit();
        }
        if (mod.jsonGetString(act, "query")) |q| {
            if (q.len > 0) return allocator.dupe(u8, q);
        }
    }
    if (mod.jsonGetString(item, "query")) |q| {
        if (q.len > 0) return allocator.dupe(u8, q);
    }
    if (mod.jsonGetString(item, "name")) |n| {
        if (n.len > 0) return allocator.dupe(u8, n);
    }
    return allocator.dupe(u8, "");
}

// ── Unit Tests ───────────────────────────────────────────────────────────────

const RecordedEvent = struct {
    kind: types.EventKind,
    text: []u8,
    tool_name: []u8,
    tool_input: []u8,
    session_id: []u8,
    usage: types.UsageStats,
    is_final: bool,

    fn deinit(self: RecordedEvent, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        allocator.free(self.tool_name);
        allocator.free(self.tool_input);
        allocator.free(self.session_id);
    }
};

const EventCollector = struct {
    allocator: std.mem.Allocator,
    events: std.ArrayList(RecordedEvent) = .empty,

    fn deinit(self: *EventCollector) void {
        for (self.events.items) |ev| ev.deinit(self.allocator);
        self.events.deinit(self.allocator);
    }

    fn callback(ctx: *anyopaque, ev: types.AgentEvent) void {
        const self: *EventCollector = @ptrCast(@alignCast(ctx));
        self.events.append(self.allocator, .{
            .kind = ev.kind,
            .text = self.allocator.dupe(u8, ev.text) catch unreachable,
            .tool_name = self.allocator.dupe(u8, ev.tool_name) catch unreachable,
            .tool_input = self.allocator.dupe(u8, ev.tool_input) catch unreachable,
            .session_id = self.allocator.dupe(u8, ev.session_id) catch unreachable,
            .usage = ev.usage,
            .is_final = ev.is_final,
        }) catch unreachable;
    }
};

test "Codex CLI argv building for new session and resume session" {
    const allocator = std.testing.allocator;
    const imgs = [_][]const u8{"/tmp/screen.png"};

    // Fresh session
    {
        var argv = try buildExecArgs(
            allocator,
            "codex",
            &.{},
            "/work/proj",
            "yolo",
            "gpt-5.4",
            "high",
            "",
            &imgs,
        );
        defer argv.deinit(allocator);

        const expected = [_][]const u8{
            "codex",
            "exec",
            "--skip-git-repo-check",
            "--dangerously-bypass-approvals-and-sandbox",
            "-m",
            "gpt-5.4",
            "-c",
            "model_reasoning_effort=\"high\"",
            "--image",
            "/tmp/screen.png",
            "--json",
            "--cd",
            "/work/proj",
            "-",
        };
        try std.testing.expectEqual(expected.len, argv.items().len);
        for (expected, argv.items()) |exp, act| {
            try std.testing.expectEqualStrings(exp, act);
        }
    }

    // Resume session (must NOT pass --sandbox or --cd on resume)
    {
        var argv = try buildExecArgs(
            allocator,
            "codex",
            &.{},
            "/work/proj",
            "full-auto",
            "gpt-5.4",
            "medium",
            "thread-abc-123",
            &.{},
        );
        defer argv.deinit(allocator);

        const expected = [_][]const u8{
            "codex",
            "exec",
            "resume",
            "--skip-git-repo-check",
            "-c",
            "sandbox_mode=\"workspace-write\"",
            "-c",
            "approval_policy=\"never\"",
            "-m",
            "gpt-5.4",
            "-c",
            "model_reasoning_effort=\"medium\"",
            "thread-abc-123",
            "--json",
            "-",
        };
        try std.testing.expectEqual(expected.len, argv.items().len);
        for (expected, argv.items()) |exp, act| {
            try std.testing.expectEqualStrings(exp, act);
        }
    }
}

test "Codex NDJSON parsing: thread.started, item.completed, turn.completed, turn.failed" {
    const allocator = std.testing.allocator;
    var collector = EventCollector{ .allocator = allocator };
    defer collector.deinit();

    const sess = try CodexSession.start(
        allocator,
        std.testing.io,
        .{ .kind = .codex, .model = "gpt-5.4", .reasoning_effort = "high" },
        "",
        @ptrCast(&collector),
        EventCollector.callback,
    );
    defer sess.deinit();

    _ = sess.handleEventLine("{\"type\":\"thread.started\",\"thread_id\":\"th_01XYZ\"}", "gpt-5.4", "high");
    try std.testing.expectEqualStrings("th_01XYZ", sess.currentSessionId());

    _ = sess.handleEventLine("{\"type\":\"item.completed\",\"item\":{\"id\":\"r1\",\"type\":\"reasoning\",\"text\":\"Checking repo\"}}", "gpt-5.4", "high");
    _ = sess.handleEventLine("{\"type\":\"item.started\",\"item\":{\"id\":\"c1\",\"type\":\"command_execution\",\"command\":\"git status\"}}", "gpt-5.4", "high");
    _ = sess.handleEventLine("{\"type\":\"item.completed\",\"item\":{\"id\":\"c1\",\"type\":\"command_execution\",\"command\":\"git status\",\"status\":\"completed\",\"exit_code\":0,\"aggregated_output\":\"clean\"}}", "gpt-5.4", "high");
    _ = sess.handleEventLine("{\"type\":\"item.completed\",\"item\":{\"id\":\"w1\",\"type\":\"web_search\",\"action\":{\"queries\":[\"zig 0.16 std.Io\"]}}}", "gpt-5.4", "high");
    _ = sess.handleEventLine("{\"type\":\"item.completed\",\"item\":{\"id\":\"m1\",\"type\":\"agent_message\",\"text\":\"All set!\"}}", "gpt-5.4", "high");

    const done_out = sess.handleEventLine(
        "{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":5000,\"cached_input_tokens\":3200,\"output_tokens\":420}}",
        "gpt-5.4",
        "high",
    );
    try std.testing.expect(done_out.terminal);

    const fail_out = sess.handleEventLine(
        "{\"type\":\"turn.failed\",\"error\":{\"message\":\"rate limit exceeded\"}}",
        "gpt-5.4",
        "high",
    );
    try std.testing.expect(fail_out.terminal);

    try std.testing.expectEqual(@as(usize, 9), collector.events.items.len);

    try std.testing.expectEqual(types.EventKind.session_id, collector.events.items[0].kind);
    try std.testing.expectEqualStrings("th_01XYZ", collector.events.items[0].session_id);

    try std.testing.expectEqual(types.EventKind.thinking, collector.events.items[1].kind);
    try std.testing.expectEqualStrings("Checking repo", collector.events.items[1].text);

    try std.testing.expectEqual(types.EventKind.tool_use, collector.events.items[2].kind);
    try std.testing.expectEqualStrings("Bash", collector.events.items[2].tool_name);
    try std.testing.expectEqualStrings("git status", collector.events.items[2].tool_input);

    try std.testing.expectEqual(types.EventKind.tool_result, collector.events.items[3].kind);
    try std.testing.expectEqualStrings("clean", collector.events.items[3].text);

    try std.testing.expectEqual(types.EventKind.tool_use, collector.events.items[4].kind);
    try std.testing.expectEqualStrings("WebSearch", collector.events.items[4].tool_name);
    try std.testing.expectEqualStrings("zig 0.16 std.Io", collector.events.items[4].tool_input);

    try std.testing.expectEqual(types.EventKind.text, collector.events.items[5].kind);
    try std.testing.expectEqualStrings("All set!", collector.events.items[5].text);

    try std.testing.expectEqual(types.EventKind.result, collector.events.items[6].kind);
    try std.testing.expectEqual(@as(u64, 5000), collector.events.items[6].usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 3200), collector.events.items[6].usage.cached_input_tokens);
    try std.testing.expectEqual(@as(u64, 420), collector.events.items[6].usage.output_tokens);

    try std.testing.expectEqual(types.EventKind.done, collector.events.items[7].kind);
    try std.testing.expect(collector.events.items[7].is_final);

    try std.testing.expectEqual(types.EventKind.err, collector.events.items[8].kind);
    try std.testing.expectEqualStrings("rate limit exceeded", collector.events.items[8].text);
}

test "Codex end-to-end subprocess sendTurn writes stdin and parses NDJSON" {
    if (@import("builtin").os.tag == .windows) return;
    const allocator = std.testing.allocator;
    var collector = EventCollector{ .allocator = allocator };
    defer collector.deinit();

    const mock_script =
        \\prompt=$(cat)
        \\printf '{"type":"thread.started","thread_id":"th_mock_99"}\n'
        \\printf '{"type":"item.completed","item":{"id":"m1","type":"agent_message","text":"echo:%s"}}\n' "$prompt"
        \\printf '{"type":"turn.completed","usage":{"input_tokens":77,"cached_input_tokens":10,"output_tokens":11}}\n'
    ;

    const args = [_][]const u8{ "-c", mock_script, "--" };
    const sess = try CodexSession.start(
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
        @ptrCast(&collector),
        EventCollector.callback,
    );
    defer sess.deinit();

    try sess.sendTurn(.{ .prompt = "hello-codex" });
    try std.testing.expectEqualStrings("th_mock_99", sess.currentSessionId());

    var saw_echo = false;
    var saw_done = false;
    for (collector.events.items) |ev| {
        if (ev.kind == .text and std.mem.eql(u8, ev.text, "echo:hello-codex")) saw_echo = true;
        if (ev.kind == .done and ev.usage.input_tokens == 77 and ev.usage.output_tokens == 11) saw_done = true;
    }
    try std.testing.expect(saw_echo);
    try std.testing.expect(saw_done);
}

