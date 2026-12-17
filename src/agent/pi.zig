const std = @import("std");
pub const types = @import("../types.zig");
const mod = @import("mod.zig");

const max_line_bytes: usize = 16 * 1024 * 1024;
const max_tool_result_bytes: usize = 800;
const max_stderr_bytes: usize = 32 * 1024;
const state_probe_id = "zconnect-state-probe";

const OwnedKeyValue = struct {
    key: []u8,
    value: []u8,
};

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

pub const PiSession = struct {
    allocator: std.mem.Allocator,
    io: std.Io,

    rpc: bool = true,
    cmd: []u8 = &.{},
    extra_args: std.ArrayList([]u8) = .empty,
    env_owned: std.ArrayList(OwnedKeyValue) = .empty,
    env_views: std.ArrayList(types.KeyValue) = .empty,

    work_dir: []u8,
    mode: []u8,
    model: []u8,
    thinking: []u8,

    on_event_ctx: *anyopaque,
    on_event: mod.EventCallback,

    child: ?std.process.Child = null,
    stdin: ?std.Io.File = null,
    stdin_mutex: std.Io.Mutex = .init,
    reader_thread: ?std.Thread = null,

    active_mutex: std.Io.Mutex = .init,
    active_child: ?*std.process.Child = null,
    aborted: std.atomic.Value(bool) = .init(false),

    test_write_sink: ?*std.Io.Writer.Allocating = null,

    alive: std.atomic.Value(bool) = .init(false),

    state_mutex: std.Io.Mutex = .init,
    ready_cond: std.Io.Condition = .init,
    ready_done: bool = false,
    session_id_buf: [256]u8 = undefined,
    session_id_len: std.atomic.Value(usize) = .init(0),
    last_model: []u8 = &.{},
    last_usage: types.UsageStats = .{},

    thinking_mutex: std.Io.Mutex = .init,
    thinking_buf: std.Io.Writer.Allocating,

    // Single-threaded readerLoop state (guarded only by reader thread or tests).
    pending_err: []u8 = &.{},
    last_tool_use_id: [128]u8 = undefined,
    last_tool_use_id_len: usize = 0,
    last_tool_result_id: [128]u8 = undefined,
    last_tool_result_id_len: usize = 0,

    turn_mutex: std.Io.Mutex = .init,
    turn_state_mutex: std.Io.Mutex = .init,
    turn_cond: std.Io.Condition = .init,
    turn_active: bool = false,
    turn_done: bool = false,

    pub fn start(
        allocator: std.mem.Allocator,
        io: std.Io,
        cfg: types.AgentConfig,
        resume_session_id: []const u8,
        on_event_ctx: *anyopaque,
        on_event: mod.EventCallback,
    ) !*PiSession {
        const self = try allocator.create(PiSession);
        errdefer allocator.destroy(self);

        const cmd_dup = try allocator.dupe(u8, if (cfg.cmd.len > 0) cfg.cmd else "pi");
        errdefer allocator.free(cmd_dup);
        const work_dir_dup = try allocator.dupe(u8, if (cfg.work_dir.len > 0) cfg.work_dir else ".");
        errdefer allocator.free(work_dir_dup);
        const mode_dup = try allocator.dupe(u8, cfg.mode);
        errdefer allocator.free(mode_dup);
        const model_dup = try allocator.dupe(u8, cfg.model);
        errdefer allocator.free(model_dup);
        const eff_thinking = if (cfg.thinking.len > 0) cfg.thinking else cfg.reasoning_effort;
        const thinking_dup = try allocator.dupe(u8, eff_thinking);
        errdefer allocator.free(thinking_dup);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .rpc = cfg.rpc,
            .cmd = cmd_dup,
            .work_dir = work_dir_dup,
            .mode = mode_dup,
            .model = model_dup,
            .thinking = thinking_dup,
            .on_event_ctx = on_event_ctx,
            .on_event = on_event,
            .thinking_buf = std.Io.Writer.Allocating.init(allocator),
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

        // One-shot JSON mode (`rpc = false`): do NOT spawn a persistent `--mode rpc` process;
        // each `sendTurn` spawns `pi --mode json -p ...` and reaps it on completion.
        if (!cfg.rpc) {
            if (resume_session_id.len > 0) {
                self.setSessionId(resume_session_id);
            }
            self.ready_done = true;
            self.alive.store(true, .release);
            return self;
        }

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);

        try argv.append(allocator, self.cmd);
        for (self.extra_args.items) |a| {
            try argv.append(allocator, a);
        }
        try argv.append(allocator, "--mode");
        try argv.append(allocator, "rpc");

        if (resume_session_id.len > 0) {
            try argv.append(allocator, "--session-id");
            try argv.append(allocator, resume_session_id);
            self.setSessionId(resume_session_id);
        }
        if (self.model.len > 0) {
            try argv.append(allocator, "--model");
            try argv.append(allocator, self.model);
        }
        if (self.thinking.len > 0) {
            try argv.append(allocator, "--thinking");
            try argv.append(allocator, self.thinking);
        }

        var env_map = try mod.buildChildEnv(allocator, self.env_views.items, "");
        defer env_map.deinit();

        var child = try std.process.spawn(io, .{
            .argv = argv.items,
            .cwd = mod.childCwd(self.work_dir),
            .environ_map = &env_map,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });

        const stdin_file = child.stdin.?;
        const stdout_file = child.stdout.?;
        child.stdin = null;
        child.stdout = null;

        self.child = child;
        self.stdin = stdin_file;
        self.alive.store(true, .release);

        self.reader_thread = std.Thread.spawn(.{}, readerLoop, .{ self, stdout_file }) catch |err| {
            stdout_file.close(io);
            self.shutdownChild();
            return err;
        };

        // Probe Pi's state to discover the session ID (Pi RPC does not push a
        // session event on startup until get_state is requested).
        self.writeRawLine(formatGetStateCommand()) catch |err| {
            self.deinit();
            return err;
        };

        self.state_mutex.lockUncancelable(io);
        while (!self.ready_done and self.alive.load(.acquire)) {
            self.ready_cond.waitUncancelable(io, &self.state_mutex);
        }
        const ok = self.alive.load(.acquire) or self.ready_done;
        self.state_mutex.unlock(io);

        if (!ok) {
            self.deinit();
            return error.PiStartupFailed;
        }

        return self;
    }

    pub fn deinit(self: *PiSession) void {
        self.alive.store(false, .release);
        if (self.rpc) {
            self.closeStdin();
            if (self.child) |*c| {
                mod.signalChildTerm(c);
            }
            self.signalReady();
            self.signalTurnDone();

            if (self.reader_thread) |t| {
                t.join();
                self.reader_thread = null;
            }
            self.shutdownChild();
        } else {
            self.abort();
            self.turn_mutex.lockUncancelable(self.io);
            self.turn_mutex.unlock(self.io);
        }
        self.freeOwnedFields();
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    fn shutdownChild(self: *PiSession) void {
        self.closeStdin();
        if (self.child) |*c| {
            if (c.id != null) {
                c.kill(self.io);
            }
            self.child = null;
        }
    }

    fn closeStdin(self: *PiSession) void {
        self.stdin_mutex.lockUncancelable(self.io);
        defer self.stdin_mutex.unlock(self.io);
        if (self.stdin) |f| {
            f.close(self.io);
            self.stdin = null;
        }
    }

    fn freeCollections(self: *PiSession) void {
        const a = self.allocator;
        for (self.extra_args.items) |arg| a.free(arg);
        self.extra_args.deinit(a);
        for (self.env_owned.items) |kv| {
            a.free(kv.key);
            a.free(kv.value);
        }
        self.env_owned.deinit(a);
        self.env_views.deinit(a);
        self.thinking_buf.deinit();
    }

    fn freeOwnedFields(self: *PiSession) void {
        const a = self.allocator;
        self.freeCollections();
        if (self.cmd.len > 0) a.free(self.cmd);
        a.free(self.work_dir);
        a.free(self.mode);
        a.free(self.model);
        a.free(self.thinking);
        if (self.last_model.len > 0) a.free(self.last_model);
        if (self.pending_err.len > 0) a.free(self.pending_err);
    }

    pub fn isAlive(self: *const PiSession) bool {
        return self.alive.load(.acquire);
    }

    pub fn currentSessionId(self: *const PiSession) []const u8 {
        const len = self.session_id_len.load(.acquire);
        return self.session_id_buf[0..len];
    }

    fn setSessionId(self: *PiSession, sid: []const u8) void {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        const n = @min(sid.len, self.session_id_buf.len);
        @memcpy(self.session_id_buf[0..n], sid[0..n]);
        self.session_id_len.store(n, .release);
    }

    fn setLastModel(self: *PiSession, model_id: []const u8) void {
        if (model_id.len == 0) return;
        const dup = self.allocator.dupe(u8, model_id) catch return;
        self.state_mutex.lockUncancelable(self.io);
        const old = self.last_model;
        self.last_model = dup;
        self.state_mutex.unlock(self.io);
        if (old.len > 0) self.allocator.free(old);
    }

    fn getEffectiveModelCopy(self: *PiSession, allocator: std.mem.Allocator) ![]u8 {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        const src = if (self.last_model.len > 0) self.last_model else self.model;
        return allocator.dupe(u8, src);
    }

    fn signalReady(self: *PiSession) void {
        self.state_mutex.lockUncancelable(self.io);
        self.ready_done = true;
        self.ready_cond.broadcast(self.io);
        self.state_mutex.unlock(self.io);
    }

    fn signalTurnDone(self: *PiSession) void {
        self.turn_state_mutex.lockUncancelable(self.io);
        self.turn_done = true;
        self.turn_active = false;
        self.turn_cond.broadcast(self.io);
        self.turn_state_mutex.unlock(self.io);
    }

    pub fn sendTurn(self: *PiSession, req: mod.TurnRequest) !void {
        if (!self.isAlive()) return error.SessionClosed;
        if (!self.rpc) return self.sendTurnJson(req);

        self.turn_mutex.lockUncancelable(self.io);
        defer self.turn_mutex.unlock(self.io);

        if (req.effort_override.len > 0) {
            const set_think = try formatSetThinkingCommand(self.allocator, req.effort_override);
            defer self.allocator.free(set_think);
            self.writeRawLine(set_think) catch {};
        }

        const cmd_line = try formatPromptCommand(self.allocator, req.prompt, req.images);
        defer self.allocator.free(cmd_line);

        self.turn_state_mutex.lockUncancelable(self.io);
        self.turn_active = true;
        self.turn_done = false;
        self.turn_state_mutex.unlock(self.io);

        self.writeRawLine(cmd_line) catch |err| {
            self.signalTurnDone();
            return err;
        };

        self.turn_state_mutex.lockUncancelable(self.io);
        while (!self.turn_done and self.alive.load(.acquire)) {
            self.turn_cond.waitUncancelable(self.io, &self.turn_state_mutex);
        }
        self.turn_active = false;
        self.turn_state_mutex.unlock(self.io);
    }

    fn sendTurnJson(self: *PiSession, req: mod.TurnRequest) !void {
        self.turn_mutex.lockUncancelable(self.io);
        defer self.turn_mutex.unlock(self.io);

        self.aborted.store(false, .release);
        self.clearPendingErr();
        self.last_tool_use_id_len = 0;
        self.last_tool_result_id_len = 0;

        const current_sid = self.currentSessionId();
        const effective_sid = if (current_sid.len > 0) current_sid else req.session_id;
        const effective_model = if (req.model_override.len > 0) req.model_override else self.model;
        const effective_thinking = if (req.effort_override.len > 0) req.effort_override else self.thinking;

        var extra_views: std.ArrayList([]const u8) = .empty;
        defer extra_views.deinit(self.allocator);
        for (self.extra_args.items) |a| try extra_views.append(self.allocator, a);

        var argv = try buildJsonArgs(
            self.allocator,
            self.cmd,
            extra_views.items,
            req.prompt,
            effective_sid,
            effective_model,
            effective_thinking,
            req.images,
        );
        defer argv.deinit(self.allocator);

        var env_map = try mod.buildChildEnv(self.allocator, self.env_views.items, "");
        defer env_map.deinit();

        var child = try std.process.spawn(self.io, .{
            .argv = argv.items(),
            .cwd = mod.childCwd(self.work_dir),
            .environ_map = &env_map,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        });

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
                self.handleIncomingLine(trimmed);
            }
        }

        if (stderr_thread) |t| t.join();

        self.active_mutex.lockUncancelable(self.io);
        self.active_child = null;
        self.active_mutex.unlock(self.io);

        const term = child.wait(self.io) catch |err| {
            self.flushThinking();
            self.on_event(self.on_event_ctx, .{
                .kind = .err,
                .text = @errorName(err),
                .session_id = self.currentSessionId(),
                .is_final = true,
            });
            self.on_event(self.on_event_ctx, .{
                .kind = .done,
                .session_id = self.currentSessionId(),
                .is_final = true,
            });
            return err;
        };

        self.flushThinking();

        const exited_ok = switch (term) {
            .exited => |code| code == 0,
            else => false,
        };

        if (self.pending_err.len > 0) {
            const msg = self.pending_err;
            self.pending_err = &.{};
            defer self.allocator.free(msg);
            self.on_event(self.on_event_ctx, .{
                .kind = .err,
                .text = msg,
                .session_id = self.currentSessionId(),
            });
        } else if (!exited_ok and !self.aborted.load(.acquire)) {
            const stderr_msg = std.mem.trim(u8, stderr_ctx.slice(), " \t\r\n");
            const err_text = if (stderr_msg.len > 0) stderr_msg else "pi process exited with non-zero status";
            self.on_event(self.on_event_ctx, .{
                .kind = .err,
                .text = err_text,
                .session_id = self.currentSessionId(),
            });
        }

        self.state_mutex.lockUncancelable(self.io);
        const usage = self.last_usage;
        self.state_mutex.unlock(self.io);
        const cur_model = self.getEffectiveModelCopy(self.allocator) catch &.{};
        defer if (cur_model.len > 0) self.allocator.free(cur_model);
        const eff_model = if (cur_model.len > 0) cur_model else effective_model;

        self.on_event(self.on_event_ctx, .{
            .kind = .result,
            .session_id = self.currentSessionId(),
            .model = eff_model,
            .effort = effective_thinking,
            .usage = usage,
            .is_final = true,
        });
        self.on_event(self.on_event_ctx, .{
            .kind = .done,
            .session_id = self.currentSessionId(),
            .model = eff_model,
            .effort = effective_thinking,
            .usage = usage,
            .is_final = true,
        });
    }

    pub fn steer(self: *PiSession, text: []const u8) !bool {
        if (!self.isAlive() or !self.rpc) return false;
        const cmd_line = try formatSteerCommand(self.allocator, text);
        defer self.allocator.free(cmd_line);
        try self.writeRawLine(cmd_line);
        return true;
    }

    pub fn abort(self: *PiSession) void {
        if (!self.rpc) {
            self.aborted.store(true, .release);
            self.active_mutex.lockUncancelable(self.io);
            defer self.active_mutex.unlock(self.io);
            if (self.active_child) |c| {
                mod.signalChildTerm(c);
            }
            return;
        }
        if (!self.isAlive()) return;
        self.writeRawLine(formatAbortCommand()) catch {};
    }

    pub fn compact(self: *PiSession) !void {
        if (!self.isAlive()) return error.SessionClosed;
        if (!self.rpc) return error.CompactNotSupported;

        self.turn_mutex.lockUncancelable(self.io);
        defer self.turn_mutex.unlock(self.io);

        self.turn_state_mutex.lockUncancelable(self.io);
        self.turn_active = true;
        self.turn_done = false;
        self.turn_state_mutex.unlock(self.io);

        self.writeRawLine(formatCompactCommand()) catch |err| {
            self.signalTurnDone();
            return err;
        };

        self.turn_state_mutex.lockUncancelable(self.io);
        while (!self.turn_done and self.alive.load(.acquire)) {
            self.turn_cond.waitUncancelable(self.io, &self.turn_state_mutex);
        }
        self.turn_active = false;
        self.turn_state_mutex.unlock(self.io);
    }

    fn writeRawLine(self: *PiSession, line_with_nl: []const u8) !void {
        self.stdin_mutex.lockUncancelable(self.io);
        defer self.stdin_mutex.unlock(self.io);

        if (self.test_write_sink) |sink| {
            try sink.writer.writeAll(line_with_nl);
            return;
        }
        const f = self.stdin orelse return error.StdinClosed;
        try f.writeStreamingAll(self.io, line_with_nl);
    }

    fn readerLoop(self: *PiSession, stdout_file: std.Io.File) void {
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
            self.handleIncomingLine(trimmed);
        }

        self.flushThinking();
        self.alive.store(false, .release);
        self.signalReady();
        self.signalTurnDone();
    }

    /// Parses and dispatches one Pi RPC NDJSON line.
    pub fn handleIncomingLine(self: *PiSession, line: []const u8) void {
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, line, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;

        const event_type = mod.jsonGetString(obj, "type") orelse return;

        if (std.mem.eql(u8, event_type, "session")) {
            if (mod.jsonGetString(obj, "id")) |sid| {
                if (sid.len > 0) {
                    self.setSessionId(sid);
                    self.on_event(self.on_event_ctx, .{
                        .kind = .session_id,
                        .session_id = sid,
                    });
                    self.signalReady();
                }
            }
            return;
        }

        if (std.mem.eql(u8, event_type, "response")) {
            self.handleResponse(obj);
            return;
        }

        if (std.mem.eql(u8, event_type, "message_update")) {
            self.handleMessageUpdate(obj);
            return;
        }

        if (std.mem.eql(u8, event_type, "tool_execution_start")) {
            self.handleToolExecutionStart(obj);
            return;
        }

        if (std.mem.eql(u8, event_type, "tool_execution_end")) {
            self.handleToolExecutionEnd(obj);
            return;
        }

        if (std.mem.eql(u8, event_type, "message_end")) {
            self.handleMessageEnd(obj);
            return;
        }

        if (std.mem.eql(u8, event_type, "turn_end")) {
            self.handleTurnEnd(obj);
            return;
        }

        if (std.mem.eql(u8, event_type, "agent_end")) {
            self.handleAgentEnd(obj);
            return;
        }

        if (std.mem.eql(u8, event_type, "compaction_end")) {
            self.flushThinking();
            if (mod.jsonGetString(obj, "errorMessage")) |emsg| {
                if (emsg.len > 0) {
                    self.on_event(self.on_event_ctx, .{
                        .kind = .err,
                        .text = emsg,
                        .session_id = self.currentSessionId(),
                    });
                }
            }
            self.on_event(self.on_event_ctx, .{
                .kind = .done,
                .session_id = self.currentSessionId(),
                .is_final = true,
            });
            self.signalTurnDone();
            return;
        }

        if (std.mem.eql(u8, event_type, "extension_ui_request")) {
            self.handleExtensionUIRequest(obj);
            return;
        }
    }

    fn handleResponse(self: *PiSession, obj: std.json.ObjectMap) void {
        const req_id = mod.jsonGetString(obj, "id") orelse "";
        const command = mod.jsonGetString(obj, "command") orelse "";
        const success = mod.jsonGetBool(obj, "success") orelse true;

        if (std.mem.eql(u8, req_id, state_probe_id) or std.mem.eql(u8, command, "get_state")) {
            if (success) {
                if (mod.jsonGetObject(obj, "data")) |data| {
                    if (mod.jsonGetString(data, "sessionId")) |sid| {
                        if (sid.len > 0) {
                            self.setSessionId(sid);
                            self.on_event(self.on_event_ctx, .{
                                .kind = .session_id,
                                .session_id = sid,
                            });
                        }
                    }
                    if (mod.jsonGetObject(data, "model")) |mobj| {
                        if (mod.jsonGetString(mobj, "id")) |mid| {
                            self.setLastModel(mid);
                        }
                    }
                }
            }
            self.signalReady();
            return;
        }

        if (!success and (std.mem.eql(u8, command, "prompt") or std.mem.eql(u8, command, "compact"))) {
            const err_msg = mod.jsonGetString(obj, "error") orelse "pi rpc command failed";
            self.on_event(self.on_event_ctx, .{
                .kind = .err,
                .text = err_msg,
                .session_id = self.currentSessionId(),
                .is_final = true,
            });
            self.on_event(self.on_event_ctx, .{
                .kind = .done,
                .session_id = self.currentSessionId(),
                .is_final = true,
            });
            self.signalTurnDone();
        }
    }

    fn flushThinking(self: *PiSession) void {
        self.thinking_mutex.lockUncancelable(self.io);
        if (self.thinking_buf.written().len == 0) {
            self.thinking_mutex.unlock(self.io);
            return;
        }
        const copy = self.allocator.dupe(u8, self.thinking_buf.written()) catch {
            self.thinking_buf.clearRetainingCapacity();
            self.thinking_mutex.unlock(self.io);
            return;
        };
        self.thinking_buf.clearRetainingCapacity();
        self.thinking_mutex.unlock(self.io);
        defer self.allocator.free(copy);

        self.on_event(self.on_event_ctx, .{
            .kind = .thinking,
            .text = copy,
            .session_id = self.currentSessionId(),
        });
    }

    fn handleMessageUpdate(self: *PiSession, obj: std.json.ObjectMap) void {
        const ame = mod.jsonGetObject(obj, "assistantMessageEvent") orelse return;
        const msg_type = mod.jsonGetString(ame, "type") orelse return;

        if (std.mem.eql(u8, msg_type, "thinking_delta")) {
            const delta = mod.jsonGetString(ame, "delta") orelse return;
            if (delta.len == 0) return;
            self.thinking_mutex.lockUncancelable(self.io);
            self.thinking_buf.writer.writeAll(delta) catch {};
            self.thinking_mutex.unlock(self.io);
            return;
        }

        if (std.mem.eql(u8, msg_type, "thinking_end")) {
            self.flushThinking();
            return;
        }

        // Flush buffered thinking BEFORE text/tool events (mirrors cc-connect commit 2c075ec
        // for OpenAI-compatible providers that emit thinking_end after all text_delta events).
        if (std.mem.eql(u8, msg_type, "text_start") or std.mem.eql(u8, msg_type, "toolcall_start")) {
            self.flushThinking();
            return;
        }

        if (std.mem.eql(u8, msg_type, "text_delta")) {
            self.flushThinking();
            const delta = mod.jsonGetString(ame, "delta") orelse return;
            if (delta.len == 0) return;
            self.on_event(self.on_event_ctx, .{
                .kind = .text,
                .text = delta,
                .session_id = self.currentSessionId(),
            });
            return;
        }

        if (std.mem.eql(u8, msg_type, "toolcall_end")) {
            self.flushThinking();
            self.emitToolFromAssistantEvent(ame);
            return;
        }
    }

    fn emitToolFromAssistantEvent(self: *PiSession, ame: std.json.ObjectMap) void {
        var tc_opt: ?std.json.ObjectMap = null;
        if (mod.jsonGetObject(ame, "toolCall")) |tc| {
            const t = mod.jsonGetString(tc, "type") orelse "";
            if (t.len == 0 or std.mem.eql(u8, t, "toolCall")) {
                tc_opt = tc;
            }
        }
        if (tc_opt == null) {
            const msg = mod.jsonGetObject(ame, "message") orelse mod.jsonGetObject(ame, "partial");
            if (msg) |m| {
                if (mod.jsonGetArray(m, "content")) |content| {
                    const idx: usize = @intCast(mod.jsonGetU64(ame, "contentIndex") orelse 0);
                    if (idx < content.len and content[idx] == .object) {
                        const item = content[idx].object;
                        if (std.mem.eql(u8, mod.jsonGetString(item, "type") orelse "", "toolCall")) {
                            tc_opt = item;
                        }
                    }
                }
            }
        }

        const tc = tc_opt orelse return;
        const name = mod.jsonGetString(tc, "name") orelse "tool";
        const call_id = mod.jsonGetString(tc, "id") orelse "";
        if (call_id.len > 0) self.recordToolUseId(call_id);

        const input = extractToolInput(self.allocator, tc) catch &.{};
        defer if (input.len > 0) self.allocator.free(input);

        self.on_event(self.on_event_ctx, .{
            .kind = .tool_use,
            .tool_name = name,
            .tool_input = input,
            .tool_call_id = call_id,
            .session_id = self.currentSessionId(),
        });
    }

    fn handleToolExecutionStart(self: *PiSession, obj: std.json.ObjectMap) void {
        self.flushThinking();
        const call_id = mod.jsonGetString(obj, "toolCallId") orelse "";
        if (call_id.len > 0 and self.isSameToolUseId(call_id)) {
            return;
        }
        if (call_id.len > 0) self.recordToolUseId(call_id);

        const name = mod.firstNonEmptyString(obj, &.{ "toolName", "name" }) orelse "tool";
        const input = extractToolInput(self.allocator, obj) catch &.{};
        defer if (input.len > 0) self.allocator.free(input);

        self.on_event(self.on_event_ctx, .{
            .kind = .tool_use,
            .tool_name = name,
            .tool_input = input,
            .tool_call_id = call_id,
            .session_id = self.currentSessionId(),
        });
    }

    fn handleToolExecutionEnd(self: *PiSession, obj: std.json.ObjectMap) void {
        self.flushThinking();
        const call_id = mod.jsonGetString(obj, "toolCallId") orelse "";
        if (call_id.len > 0) self.recordToolResultId(call_id);

        const name = mod.firstNonEmptyString(obj, &.{ "toolName", "name" }) orelse "tool";
        const result_text = extractToolExecutionResult(self.allocator, obj) catch &.{};
        defer if (result_text.len > 0) self.allocator.free(result_text);

        self.on_event(self.on_event_ctx, .{
            .kind = .tool_result,
            .tool_name = name,
            .tool_call_id = call_id,
            .text = mod.truncateUtf8(result_text, max_tool_result_bytes),
            .session_id = self.currentSessionId(),
        });
    }

    fn handleMessageEnd(self: *PiSession, obj: std.json.ObjectMap) void {
        const msg = mod.jsonGetObject(obj, "message") orelse return;
        const role = mod.jsonGetString(msg, "role") orelse return;

        if (std.mem.eql(u8, role, "toolResult")) {
            const call_id = mod.jsonGetString(msg, "toolCallId") orelse "";
            if (call_id.len > 0 and self.isSameToolResultId(call_id)) {
                return;
            }
            if (call_id.len > 0) self.recordToolResultId(call_id);

            const tool_name = mod.jsonGetString(msg, "toolName") orelse "tool";
            const output = extractToolResultFromMessage(self.allocator, msg) catch &.{};
            defer if (output.len > 0) self.allocator.free(output);

            self.on_event(self.on_event_ctx, .{
                .kind = .tool_result,
                .tool_name = tool_name,
                .tool_call_id = call_id,
                .text = mod.truncateUtf8(output, max_tool_result_bytes),
                .session_id = self.currentSessionId(),
            });
            return;
        }

        if (std.mem.eql(u8, role, "assistant")) {
            _ = self.absorbAssistantUsage(msg);
            if (mod.jsonGetString(msg, "errorMessage")) |emsg| {
                if (emsg.len > 0) {
                    self.setPendingErr(emsg);
                    return;
                }
            }
            self.clearPendingErr();
        }
    }

    fn handleTurnEnd(self: *PiSession, obj: std.json.ObjectMap) void {
        self.flushThinking();
        var got_usage = false;
        if (mod.jsonGetObject(obj, "message")) |msg| {
            got_usage = self.absorbAssistantUsage(msg);
        } else if (mod.jsonGetObject(obj, "usage")) |uobj| {
            got_usage = self.absorbUsageObject(uobj);
        }
        if (got_usage) {
            self.state_mutex.lockUncancelable(self.io);
            const usage = self.last_usage;
            self.state_mutex.unlock(self.io);
            const cur_model = self.getEffectiveModelCopy(self.allocator) catch &.{};
            defer if (cur_model.len > 0) self.allocator.free(cur_model);
            self.on_event(self.on_event_ctx, .{
                .kind = .result,
                .session_id = self.currentSessionId(),
                .model = cur_model,
                .usage = usage,
                .is_final = false,
            });
        }
    }

    fn handleAgentEnd(self: *PiSession, obj: std.json.ObjectMap) void {
        self.flushThinking();

        if (mod.jsonGetArray(obj, "messages")) |msgs| {
            var i: usize = msgs.len;
            while (i > 0) {
                i -= 1;
                if (msgs[i] != .object) continue;
                const m = msgs[i].object;
                if (!std.mem.eql(u8, mod.jsonGetString(m, "role") orelse "", "assistant")) continue;
                if (self.absorbAssistantUsage(m)) break;
            }
        } else if (mod.jsonGetObject(obj, "usage")) |uobj| {
            _ = self.absorbUsageObject(uobj);
        }

        if (mod.jsonGetBool(obj, "willRetry") orelse false) {
            return;
        }

        // In one-shot JSON mode (`rpc = false`), `sendTurnJson` flushes `pending_err`
        // and emits final `.result` + `.done` after reaping the child process.
        if (!self.rpc) {
            return;
        }

        if (self.pending_err.len > 0) {
            const msg = self.pending_err;
            self.pending_err = &.{};
            defer self.allocator.free(msg);
            self.on_event(self.on_event_ctx, .{
                .kind = .err,
                .text = msg,
                .session_id = self.currentSessionId(),
            });
        }

        self.state_mutex.lockUncancelable(self.io);
        const usage = self.last_usage;
        self.state_mutex.unlock(self.io);
        const cur_model = self.getEffectiveModelCopy(self.allocator) catch &.{};
        defer if (cur_model.len > 0) self.allocator.free(cur_model);

        self.on_event(self.on_event_ctx, .{
            .kind = .result,
            .session_id = self.currentSessionId(),
            .model = cur_model,
            .usage = usage,
            .is_final = true,
        });
        self.on_event(self.on_event_ctx, .{
            .kind = .done,
            .session_id = self.currentSessionId(),
            .model = cur_model,
            .usage = usage,
            .is_final = true,
        });
        self.signalTurnDone();
    }

    fn handleExtensionUIRequest(self: *PiSession, obj: std.json.ObjectMap) void {
        const req_id = mod.jsonGetString(obj, "id") orelse return;
        const method = mod.jsonGetString(obj, "method") orelse return;
        if (req_id.len == 0) return;

        var buf = std.Io.Writer.Allocating.init(self.allocator);
        defer buf.deinit();
        var jw: std.json.Stringify = .{ .writer = &buf.writer };
        jw.beginObject() catch return;
        jw.objectField("type") catch return;
        jw.write("extension_ui_response") catch return;
        jw.objectField("id") catch return;
        jw.write(req_id) catch return;

        if (std.mem.eql(u8, method, "confirm")) {
            jw.objectField("confirmed") catch return;
            jw.write(mod.isAutoApproveMode(self.mode)) catch return;
        } else if (std.mem.eql(u8, method, "input") or std.mem.eql(u8, method, "select")) {
            jw.objectField("cancelled") catch return;
            jw.write(true) catch return;
        } else {
            return;
        }
        jw.endObject() catch return;
        buf.writer.writeByte('\n') catch return;
        self.writeRawLine(buf.written()) catch {};
    }

    fn absorbAssistantUsage(self: *PiSession, msg: std.json.ObjectMap) bool {
        if (mod.jsonGetString(msg, "model")) |m| {
            self.setLastModel(m);
        }
        const uobj = mod.jsonGetObject(msg, "usage") orelse return false;
        return self.absorbUsageObject(uobj);
    }

    fn absorbUsageObject(self: *PiSession, uobj: std.json.ObjectMap) bool {
        const input = mod.jsonGetU64(uobj, "input") orelse mod.jsonGetU64(uobj, "input_tokens") orelse 0;
        const output = mod.jsonGetU64(uobj, "output") orelse mod.jsonGetU64(uobj, "output_tokens") orelse 0;
        const cache_read = mod.jsonGetU64(uobj, "cacheRead") orelse mod.jsonGetU64(uobj, "cached_input_tokens") orelse 0;
        const cache_write = mod.jsonGetU64(uobj, "cacheWrite") orelse 0;
        const cw = mod.jsonGetU64(uobj, "contextWindow") orelse mod.jsonGetU64(uobj, "context_window_size") orelse 0;

        if (input == 0 and output == 0 and cache_read == 0 and cache_write == 0) {
            return false;
        }

        self.state_mutex.lockUncancelable(self.io);
        self.last_usage = .{
            .input_tokens = input + cache_read + cache_write,
            .output_tokens = output,
            .cached_input_tokens = cache_read,
            .context_window_size = if (cw > 0) cw else self.last_usage.context_window_size,
        };
        self.state_mutex.unlock(self.io);
        return true;
    }

    fn setPendingErr(self: *PiSession, msg: []const u8) void {
        self.clearPendingErr();
        self.pending_err = self.allocator.dupe(u8, msg) catch &.{};
    }

    fn clearPendingErr(self: *PiSession) void {
        if (self.pending_err.len > 0) {
            self.allocator.free(self.pending_err);
            self.pending_err = &.{};
        }
    }

    fn recordToolUseId(self: *PiSession, id: []const u8) void {
        const n = @min(id.len, self.last_tool_use_id.len);
        @memcpy(self.last_tool_use_id[0..n], id[0..n]);
        self.last_tool_use_id_len = n;
    }

    fn isSameToolUseId(self: *const PiSession, id: []const u8) bool {
        return self.last_tool_use_id_len > 0 and
            std.mem.eql(u8, self.last_tool_use_id[0..self.last_tool_use_id_len], id);
    }

    fn recordToolResultId(self: *PiSession, id: []const u8) void {
        const n = @min(id.len, self.last_tool_result_id.len);
        @memcpy(self.last_tool_result_id[0..n], id[0..n]);
        self.last_tool_result_id_len = n;
    }

    fn isSameToolResultId(self: *const PiSession, id: []const u8) bool {
        return self.last_tool_result_id_len > 0 and
            std.mem.eql(u8, self.last_tool_result_id[0..self.last_tool_result_id_len], id);
    }
};

// ── Pi One-Shot JSON Mode Argv Builder ──────────────────────────────────────

/// Builds argv for one-shot `pi --mode json -p` invocation (`rpc = false`).
pub fn buildJsonArgs(
    allocator: std.mem.Allocator,
    cmd: []const u8,
    extra_args: []const []const u8,
    prompt: []const u8,
    session_id: []const u8,
    model: []const u8,
    thinking: []const u8,
    images: []const []const u8,
) !OwnedArgv {
    var argv: OwnedArgv = .{};
    errdefer argv.deinit(allocator);

    try argv.appendCopy(allocator, if (cmd.len > 0) cmd else "pi");
    for (extra_args) |a| {
        try argv.appendCopy(allocator, a);
    }

    try argv.appendCopy(allocator, "--mode");
    try argv.appendCopy(allocator, "json");
    try argv.appendCopy(allocator, "-p");

    if (session_id.len > 0) {
        if (std.mem.eql(u8, session_id, "__continue__") or std.mem.eql(u8, session_id, "--continue")) {
            try argv.appendCopy(allocator, "--continue");
        } else if (std.mem.indexOfAny(u8, session_id, "/\\") != null or std.mem.endsWith(u8, session_id, ".jsonl")) {
            try argv.appendCopy(allocator, "--session");
            try argv.appendCopy(allocator, session_id);
        } else {
            try argv.appendCopy(allocator, "--session-id");
            try argv.appendCopy(allocator, session_id);
        }
    }
    if (model.len > 0) {
        try argv.appendCopy(allocator, "--model");
        try argv.appendCopy(allocator, model);
    }
    if (thinking.len > 0) {
        try argv.appendCopy(allocator, "--thinking");
        try argv.appendCopy(allocator, thinking);
    }

    if (prompt.len > 0 and prompt[0] == '-') {
        try argv.appendCopy(allocator, "--");
    }
    for (images) |img| {
        if (img.len == 0) continue;
        const at_path = try std.fmt.allocPrint(allocator, "@{s}", .{img});
        try argv.appendOwned(allocator, at_path);
    }
    try argv.appendCopy(allocator, prompt);

    return argv;
}

// ── Pi RPC Command Serialization & Extraction Helpers ────────────────────────

pub fn formatGetStateCommand() []const u8 {
    return "{\"type\":\"get_state\",\"id\":\"" ++ state_probe_id ++ "\"}\n";
}

pub fn formatAbortCommand() []const u8 {
    return "{\"type\":\"abort\"}\n";
}

pub fn formatCompactCommand() []const u8 {
    return "{\"type\":\"compact\"}\n";
}

pub fn formatSteerCommand(allocator: std.mem.Allocator, message: []const u8) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("type");
    try jw.write("steer");
    try jw.objectField("message");
    try jw.write(message);
    try jw.endObject();
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

pub fn formatSetThinkingCommand(allocator: std.mem.Allocator, level: []const u8) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("type");
    try jw.write("set_thinking_level");
    try jw.objectField("level");
    try jw.write(level);
    try jw.endObject();
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

pub fn formatPromptCommand(
    allocator: std.mem.Allocator,
    prompt: []const u8,
    images: []const []const u8,
) ![]u8 {
    var msg_buf = std.Io.Writer.Allocating.init(allocator);
    defer msg_buf.deinit();
    try msg_buf.writer.writeAll(prompt);
    if (images.len > 0) {
        try msg_buf.writer.writeAll("\n\nAttachments:\n");
        for (images) |img| {
            try msg_buf.writer.writeByte('@');
            try msg_buf.writer.writeAll(img);
            try msg_buf.writer.writeByte('\n');
        }
    }

    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("type");
    try jw.write("prompt");
    try jw.objectField("message");
    try jw.write(msg_buf.written());
    try jw.endObject();
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

fn extractToolInput(allocator: std.mem.Allocator, obj: std.json.ObjectMap) ![]u8 {
    const args_obj = mod.jsonGetObject(obj, "arguments") orelse mod.jsonGetObject(obj, "args") orelse obj;
    if (mod.firstNonEmptyString(args_obj, &.{ "description", "command", "file_path", "path", "pattern", "query" })) |s| {
        return allocator.dupe(u8, s);
    }
    if (obj.get("arguments") orelse obj.get("args")) |raw_args| {
        if (raw_args == .string) return allocator.dupe(u8, raw_args.string);
        const s = try std.json.Stringify.valueAlloc(allocator, raw_args, .{});
        if (std.mem.eql(u8, s, "{}")) {
            allocator.free(s);
            return allocator.dupe(u8, "");
        }
        return s;
    }
    return allocator.dupe(u8, "");
}

fn extractToolExecutionResult(allocator: std.mem.Allocator, obj: std.json.ObjectMap) ![]u8 {
    if (obj.get("result")) |res_val| {
        switch (res_val) {
            .string => |s| return allocator.dupe(u8, s),
            .object => |ro| {
                const txt = try extractToolResultFromMessage(allocator, ro);
                if (txt.len > 0) return txt;
                allocator.free(txt);
                if (mod.firstNonEmptyString(ro, &.{ "text", "output", "error" })) |s| {
                    return allocator.dupe(u8, s);
                }
            },
            else => {},
        }
    }
    if (mod.firstNonEmptyString(obj, &.{ "output", "text" })) |s| {
        return allocator.dupe(u8, s);
    }
    return allocator.dupe(u8, "");
}

fn extractToolResultFromMessage(allocator: std.mem.Allocator, msg: std.json.ObjectMap) ![]u8 {
    const content = mod.jsonGetArray(msg, "content") orelse return allocator.dupe(u8, "");
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    for (content) |blk| {
        if (blk != .object) continue;
        if (mod.firstNonEmptyString(blk.object, &.{ "text", "output", "content" })) |t| {
            if (out.written().len > 0) try out.writer.writeByte('\n');
            try out.writer.writeAll(t);
        }
    }
    return out.toOwnedSlice();
}

// ── Unit Tests ───────────────────────────────────────────────────────────────

const RecordedEvent = struct {
    kind: types.EventKind,
    text: []u8,
    tool_name: []u8,
    tool_input: []u8,
    tool_call_id: []u8,
    session_id: []u8,
    model: []u8,
    usage: types.UsageStats,
    is_final: bool,

    fn deinit(self: RecordedEvent, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        allocator.free(self.tool_name);
        allocator.free(self.tool_input);
        allocator.free(self.tool_call_id);
        allocator.free(self.session_id);
        allocator.free(self.model);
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
            .tool_call_id = self.allocator.dupe(u8, ev.tool_call_id) catch unreachable,
            .session_id = self.allocator.dupe(u8, ev.session_id) catch unreachable,
            .model = self.allocator.dupe(u8, ev.model) catch unreachable,
            .usage = ev.usage,
            .is_final = ev.is_final,
        }) catch unreachable;
    }
};

fn makeMockPiSession(
    allocator: std.mem.Allocator,
    collector: *EventCollector,
    sink: *std.Io.Writer.Allocating,
) !*PiSession {
    const s = try allocator.create(PiSession);
    s.* = .{
        .allocator = allocator,
        .io = std.testing.io,
        .work_dir = try allocator.dupe(u8, "."),
        .mode = try allocator.dupe(u8, "yolo"),
        .model = try allocator.dupe(u8, "claude-sonnet-4"),
        .thinking = try allocator.dupe(u8, "medium"),
        .on_event_ctx = @ptrCast(collector),
        .on_event = EventCollector.callback,
        .thinking_buf = std.Io.Writer.Allocating.init(allocator),
        .test_write_sink = sink,
    };
    s.alive.store(true, .release);
    return s;
}

test "Pi RPC command serialization for prompt, images, steer, abort, and compact" {
    const allocator = std.testing.allocator;

    const p1 = try formatPromptCommand(allocator, "hello\nworld", &.{});
    defer allocator.free(p1);
    try std.testing.expectEqualStrings("{\"type\":\"prompt\",\"message\":\"hello\\nworld\"}\n", p1);

    const imgs = [_][]const u8{"/tmp/a.png"};
    const p2 = try formatPromptCommand(allocator, "look", &imgs);
    defer allocator.free(p2);
    try std.testing.expectEqualStrings("{\"type\":\"prompt\",\"message\":\"look\\n\\nAttachments:\\n@/tmp/a.png\\n\"}\n", p2);

    const st = try formatSteerCommand(allocator, "focus on tests");
    defer allocator.free(st);
    try std.testing.expectEqualStrings("{\"type\":\"steer\",\"message\":\"focus on tests\"}\n", st);

    try std.testing.expectEqualStrings("{\"type\":\"abort\"}\n", formatAbortCommand());
    try std.testing.expectEqualStrings("{\"type\":\"compact\"}\n", formatCompactCommand());
}

test "Pi NDJSON parsing flushes thinking before text, handles tools, usage, and steer" {
    const allocator = std.testing.allocator;
    var collector = EventCollector{ .allocator = allocator };
    defer collector.deinit();
    var sink = std.Io.Writer.Allocating.init(allocator);
    defer sink.deinit();

    const sess = try makeMockPiSession(allocator, &collector, &sink);
    defer sess.deinit();

    // 1. State probe response sets session ID
    sess.handleIncomingLine(
        "{\"type\":\"response\",\"id\":\"zconnect-state-probe\",\"command\":\"get_state\",\"success\":true,\"data\":{\"sessionId\":\"pi-sess-42\"}}",
    );
    try std.testing.expectEqualStrings("pi-sess-42", sess.currentSessionId());

    // 2. Streamed thinking deltas followed directly by text_delta (without thinking_end first!)
    //    must flush thinking cleanly before emitting text.
    sess.handleIncomingLine("{\"type\":\"message_update\",\"assistantMessageEvent\":{\"type\":\"thinking_delta\",\"delta\":\"Plan: \"}}");
    sess.handleIncomingLine("{\"type\":\"message_update\",\"assistantMessageEvent\":{\"type\":\"thinking_delta\",\"delta\":\"check tests\"}}");
    sess.handleIncomingLine("{\"type\":\"message_update\",\"assistantMessageEvent\":{\"type\":\"text_delta\",\"delta\":\"Running tests now.\"}}");

    // 3. Tool execution start & end
    sess.handleIncomingLine(
        "{\"type\":\"tool_execution_start\",\"toolCallId\":\"call_1\",\"toolName\":\"bash\",\"args\":{\"command\":\"zig build test\"}}",
    );
    sess.handleIncomingLine(
        "{\"type\":\"tool_execution_end\",\"toolCallId\":\"call_1\",\"toolName\":\"bash\",\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"All tests passed\"}]}}",
    );

    // 4. Mid-turn steer writes steer command to stdin
    try std.testing.expect(try sess.steer("also check leaks"));
    try std.testing.expectEqualStrings("{\"type\":\"steer\",\"message\":\"also check leaks\"}\n", sink.written());

    // 5. agent_end extracts usage and emits final result + done
    sess.handleIncomingLine(
        "{\"type\":\"agent_end\",\"willRetry\":false,\"messages\":[{\"role\":\"assistant\",\"model\":\"claude-sonnet-4\",\"usage\":{\"input\":1000,\"cacheRead\":500,\"cacheWrite\":200,\"output\":350}}]}",
    );

    try std.testing.expectEqual(@as(usize, 7), collector.events.items.len);

    try std.testing.expectEqual(types.EventKind.session_id, collector.events.items[0].kind);
    try std.testing.expectEqualStrings("pi-sess-42", collector.events.items[0].session_id);

    try std.testing.expectEqual(types.EventKind.thinking, collector.events.items[1].kind);
    try std.testing.expectEqualStrings("Plan: check tests", collector.events.items[1].text);

    try std.testing.expectEqual(types.EventKind.text, collector.events.items[2].kind);
    try std.testing.expectEqualStrings("Running tests now.", collector.events.items[2].text);

    try std.testing.expectEqual(types.EventKind.tool_use, collector.events.items[3].kind);
    try std.testing.expectEqualStrings("bash", collector.events.items[3].tool_name);
    try std.testing.expectEqualStrings("zig build test", collector.events.items[3].tool_input);

    try std.testing.expectEqual(types.EventKind.tool_result, collector.events.items[4].kind);
    try std.testing.expectEqualStrings("All tests passed", collector.events.items[4].text);

    try std.testing.expectEqual(types.EventKind.result, collector.events.items[5].kind);
    try std.testing.expectEqual(@as(u64, 1700), collector.events.items[5].usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 500), collector.events.items[5].usage.cached_input_tokens);
    try std.testing.expectEqual(@as(u64, 350), collector.events.items[5].usage.output_tokens);

    try std.testing.expectEqual(types.EventKind.done, collector.events.items[6].kind);
    try std.testing.expect(collector.events.items[6].is_final);
}

test "Pi end-to-end subprocess startup probe, sendTurn, steer, and clean deinit" {
    if (@import("builtin").os.tag == .windows) return;
    const allocator = std.testing.allocator;
    var collector = EventCollector{ .allocator = allocator };
    defer collector.deinit();

    const mock_script =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"type":"get_state"'*)
        \\      printf '{"type":"response","id":"zconnect-state-probe","command":"get_state","success":true,"data":{"sessionId":"mock-pi-7"}}\n'
        \\      ;;
        \\    *'"type":"prompt"'*)
        \\      printf '{"type":"message_update","assistantMessageEvent":{"type":"thinking_delta","delta":"thinking..."}}\n'
        \\      printf '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"pi-reply"}}\n'
        \\      printf '{"type":"agent_end","willRetry":false,"messages":[{"role":"assistant","usage":{"input":50,"output":12}}]}\n'
        \\      ;;
        \\  esac
        \\done
    ;

    const args = [_][]const u8{ "-c", mock_script };
    const sess = try PiSession.start(
        allocator,
        std.testing.io,
        .{
            .kind = .pi,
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

    try std.testing.expect(sess.isAlive());
    try std.testing.expectEqualStrings("mock-pi-7", sess.currentSessionId());

    try sess.sendTurn(.{ .prompt = "hi pi" });
    try std.testing.expect(try sess.steer("keep going"));

    var saw_thinking = false;
    var saw_text = false;
    var saw_done = false;
    for (collector.events.items) |ev| {
        if (ev.kind == .thinking and std.mem.eql(u8, ev.text, "thinking...")) saw_thinking = true;
        if (ev.kind == .text and std.mem.eql(u8, ev.text, "pi-reply")) saw_text = true;
        if (ev.kind == .done and ev.usage.input_tokens == 50 and ev.usage.output_tokens == 12) saw_done = true;
    }
    try std.testing.expect(saw_thinking);
    try std.testing.expect(saw_text);
    try std.testing.expect(saw_done);
}

test "Pi rpc=false buildJsonArgs and end-to-end one-shot --mode json subprocess" {
    if (@import("builtin").os.tag == .windows) return;
    const allocator = std.testing.allocator;

    // 1. Verify buildJsonArgs flag construction (session-id, session path, continue, images, dash prompt)
    {
        const imgs = [_][]const u8{"/tmp/shot.png"};
        var argv1 = try buildJsonArgs(allocator, "pi", &.{}, "hello", "sess-99", "sonnet", "high", &imgs);
        defer argv1.deinit(allocator);
        try std.testing.expectEqualStrings("pi", argv1.items()[0]);
        try std.testing.expectEqualStrings("--mode", argv1.items()[1]);
        try std.testing.expectEqualStrings("json", argv1.items()[2]);
        try std.testing.expectEqualStrings("-p", argv1.items()[3]);
        try std.testing.expectEqualStrings("--session-id", argv1.items()[4]);
        try std.testing.expectEqualStrings("sess-99", argv1.items()[5]);
        try std.testing.expectEqualStrings("--model", argv1.items()[6]);
        try std.testing.expectEqualStrings("sonnet", argv1.items()[7]);
        try std.testing.expectEqualStrings("--thinking", argv1.items()[8]);
        try std.testing.expectEqualStrings("high", argv1.items()[9]);
        try std.testing.expectEqualStrings("@/tmp/shot.png", argv1.items()[10]);
        try std.testing.expectEqualStrings("hello", argv1.items()[11]);

        var argv2 = try buildJsonArgs(allocator, "pi", &.{}, "-dash-prompt", "/var/pi/s1.jsonl", "", "", &.{});
        defer argv2.deinit(allocator);
        try std.testing.expectEqualStrings("--session", argv2.items()[4]);
        try std.testing.expectEqualStrings("/var/pi/s1.jsonl", argv2.items()[5]);
        try std.testing.expectEqualStrings("--", argv2.items()[6]);
        try std.testing.expectEqualStrings("-dash-prompt", argv2.items()[7]);

        var argv3 = try buildJsonArgs(allocator, "pi", &.{}, "next", "__continue__", "", "", &.{});
        defer argv3.deinit(allocator);
        try std.testing.expectEqualStrings("--continue", argv3.items()[4]);
    }

    // 2. End-to-end one-shot `/bin/sh` mock verifying start() spawns nothing, sendTurn() runs per-turn
    //    `--mode json -p`, parses session/thinking/text/tool/turn_end/agent_end, resumes on turn 2, and emits `.done`.
    var collector = EventCollector{ .allocator = allocator };
    defer collector.deinit();

    const mock_script =
        \\args="$*"
        \\case "$args" in
        \\  *"--mode json -p"*) ;;
        \\  *) echo "missing --mode json -p: $args" >&2; exit 2 ;;
        \\esac
        \\case "$args" in
        \\  *"--session-id pi-json-42"*)
        \\    printf '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"turn2-resumed"}}\n'
        \\    printf '{"type":"agent_end","willRetry":false,"messages":[{"role":"assistant","model":"glm-5","usage":{"input":200,"output":40}}]}\n'
        \\    ;;
        \\  *)
        \\    printf '{"type":"session","id":"pi-json-42"}\n'
        \\    printf '{"type":"message_update","assistantMessageEvent":{"type":"thinking_delta","delta":"pondering"}}\n'
        \\    printf '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"hello from json mode"}}\n'
        \\    printf '{"type":"tool_execution_start","toolCallId":"tc_1","toolName":"bash","args":{"command":"echo hi"}}\n'
        \\    printf '{"type":"tool_execution_end","toolCallId":"tc_1","toolName":"bash","result":{"content":[{"type":"text","text":"hi"}]}}\n'
        \\    printf '{"type":"turn_end","message":{"role":"assistant","model":"glm-5","usage":{"input":100,"output":25}}}\n'
        \\    printf '{"type":"agent_end","willRetry":false,"messages":[{"role":"assistant","model":"glm-5","usage":{"input":120,"output":30}}]}\n'
        \\    ;;
        \\esac
    ;

    const args = [_][]const u8{ "-c", mock_script, "--" };
    const sess = try PiSession.start(
        allocator,
        std.testing.io,
        .{
            .kind = .pi,
            .cmd = "/bin/sh",
            .args = &args,
            .work_dir = ".",
            .model = "glm-5",
            .thinking = "medium",
            .mode = "yolo",
            .rpc = false,
        },
        "",
        @ptrCast(&collector),
        EventCollector.callback,
    );
    defer sess.deinit();

    // rpc=false must NOT spawn a persistent process on start()
    try std.testing.expect(sess.isAlive());
    try std.testing.expect(sess.child == null);
    try std.testing.expect(sess.reader_thread == null);
    try std.testing.expect(!try sess.steer("ignored in json mode"));

    // Turn 1
    try sess.sendTurn(.{ .prompt = "first question" });
    try std.testing.expectEqualStrings("pi-json-42", sess.currentSessionId());

    var saw_sid = false;
    var saw_thinking = false;
    var saw_text1 = false;
    var saw_tool_use = false;
    var saw_tool_res = false;
    var done_count: usize = 0;
    for (collector.events.items) |ev| {
        if (ev.kind == .session_id and std.mem.eql(u8, ev.session_id, "pi-json-42")) saw_sid = true;
        if (ev.kind == .thinking and std.mem.eql(u8, ev.text, "pondering")) saw_thinking = true;
        if (ev.kind == .text and std.mem.eql(u8, ev.text, "hello from json mode")) saw_text1 = true;
        if (ev.kind == .tool_use and std.mem.eql(u8, ev.tool_name, "bash")) saw_tool_use = true;
        if (ev.kind == .tool_result and std.mem.eql(u8, ev.text, "hi")) saw_tool_res = true;
        if (ev.kind == .done) {
            done_count += 1;
            try std.testing.expect(ev.is_final);
            try std.testing.expectEqual(@as(u64, 120), ev.usage.input_tokens);
            try std.testing.expectEqual(@as(u64, 30), ev.usage.output_tokens);
        }
    }
    try std.testing.expect(saw_sid);
    try std.testing.expect(saw_thinking);
    try std.testing.expect(saw_text1);
    try std.testing.expect(saw_tool_use);
    try std.testing.expect(saw_tool_res);
    try std.testing.expectEqual(@as(usize, 1), done_count);

    // Turn 2 must automatically pass `--session-id pi-json-42`
    try sess.sendTurn(.{ .prompt = "follow up" });
    var saw_text2 = false;
    var done_count_after: usize = 0;
    for (collector.events.items) |ev| {
        if (ev.kind == .text and std.mem.eql(u8, ev.text, "turn2-resumed")) saw_text2 = true;
        if (ev.kind == .done) done_count_after += 1;
    }
    try std.testing.expect(saw_text2);
    try std.testing.expectEqual(@as(usize, 2), done_count_after);
}

