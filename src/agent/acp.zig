const std = @import("std");
pub const types = @import("../types.zig");
const mod = @import("mod.zig");

const max_line_bytes: usize = 16 * 1024 * 1024;
const max_tool_result_bytes: usize = 800;

const PendingCall = struct {
    done: bool = false,
    result_json: ?[]u8 = null,
    error_msg: ?[]u8 = null,
};

const ModelMeta = struct {
    model_id: []u8,
    name: []u8,
    context_window: u64 = 0,
};

const ModeMeta = struct {
    id: []u8,
    name: []u8,
};

pub const AcpSession = struct {
    allocator: std.mem.Allocator,
    io: std.Io,

    work_dir: []u8,
    mode: []u8,
    model: []u8,
    reasoning_effort: []u8,

    on_event_ctx: *anyopaque,
    on_event: mod.EventCallback,

    child: ?std.process.Child = null,
    stdin: ?std.Io.File = null,
    stdin_mutex: std.Io.Mutex = .init,
    reader_thread: ?std.Thread = null,

    // Optional sink used in unit tests to capture outbound JSON-RPC lines without a subprocess.
    test_write_sink: ?*std.Io.Writer.Allocating = null,

    alive: std.atomic.Value(bool) = .init(false),
    replaying: std.atomic.Value(bool) = .init(false),
    turn_active: std.atomic.Value(bool) = .init(false),
    supports_image: std.atomic.Value(bool) = .init(false),

    next_id: std.atomic.Value(u64) = .init(1),

    state_mutex: std.Io.Mutex = .init,
    session_id_buf: [256]u8 = undefined,
    session_id_len: std.atomic.Value(usize) = .init(0),
    current_model: []u8 = &.{},
    available_models: std.ArrayList(ModelMeta) = .empty,
    available_modes: std.ArrayList(ModeMeta) = .empty,
    last_usage: types.UsageStats = .{},

    turn_mutex: std.Io.Mutex = .init,

    pending_mutex: std.Io.Mutex = .init,
    pending_cond: std.Io.Condition = .init,
    pending: std.AutoHashMapUnmanaged(u64, *PendingCall) = .{},

    pub fn start(
        allocator: std.mem.Allocator,
        io: std.Io,
        cfg: types.AgentConfig,
        resume_session_id: []const u8,
        on_event_ctx: *anyopaque,
        on_event: mod.EventCallback,
    ) !*AcpSession {
        const self = try allocator.create(AcpSession);
        errdefer allocator.destroy(self);

        const work_dir_dup = try allocator.dupe(u8, if (cfg.work_dir.len > 0) cfg.work_dir else ".");
        errdefer allocator.free(work_dir_dup);
        const mode_dup = try allocator.dupe(u8, cfg.mode);
        errdefer allocator.free(mode_dup);
        const model_dup = try allocator.dupe(u8, cfg.model);
        errdefer allocator.free(model_dup);
        const effort_dup = try allocator.dupe(u8, cfg.reasoning_effort);
        errdefer allocator.free(effort_dup);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .work_dir = work_dir_dup,
            .mode = mode_dup,
            .model = model_dup,
            .reasoning_effort = effort_dup,
            .on_event_ctx = on_event_ctx,
            .on_event = on_event,
        };

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);

        if (cfg.cmd.len == 0) {
            try argv.append(allocator, "agy");
            if (cfg.args.len == 0) {
                try argv.append(allocator, "acp");
            }
        } else {
            try argv.append(allocator, cfg.cmd);
        }
        for (cfg.args) |a| {
            try argv.append(allocator, a);
        }

        var env_map = try mod.buildChildEnv(allocator, cfg.env, "");
        defer env_map.deinit();

        var child = try std.process.spawn(io, .{
            .argv = argv.items,
            .cwd = mod.childCwd(self.work_dir),
            .environ_map = &env_map,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });

        // Transfer pipe ownership out of Child so reader thread and stdin writer
        // never race with child.kill / child.wait.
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
            self.freeOwnedFields();
            return err;
        };

        self.handshake(resume_session_id) catch |err| {
            self.deinit();
            return err;
        };

        if (self.mode.len > 0) {
            _ = self.applyMode(self.mode);
        }
        if (self.model.len > 0) {
            _ = self.applyModel(self.model);
        }
        if (self.reasoning_effort.len > 0) {
            _ = self.applyReasoningEffort(self.reasoning_effort);
        }

        return self;
    }

    pub fn deinit(self: *AcpSession) void {
        self.alive.store(false, .release);
        self.closeStdin();
        if (self.child) |*c| {
            mod.signalChildTerm(c);
        }
        self.cancelAllPending("acp: session closed");

        if (self.reader_thread) |t| {
            t.join();
            self.reader_thread = null;
        }
        self.shutdownChild();
        self.freeOwnedFields();
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    fn shutdownChild(self: *AcpSession) void {
        self.closeStdin();
        if (self.child) |*c| {
            if (c.id != null) {
                c.kill(self.io);
            }
            self.child = null;
        }
    }

    fn closeStdin(self: *AcpSession) void {
        self.stdin_mutex.lockUncancelable(self.io);
        defer self.stdin_mutex.unlock(self.io);
        if (self.stdin) |f| {
            f.close(self.io);
            self.stdin = null;
        }
    }

    fn freeOwnedFields(self: *AcpSession) void {
        const a = self.allocator;
        a.free(self.work_dir);
        a.free(self.mode);
        a.free(self.model);
        a.free(self.reasoning_effort);
        if (self.current_model.len > 0) a.free(self.current_model);
        for (self.available_models.items) |m| {
            a.free(m.model_id);
            a.free(m.name);
        }
        self.available_models.deinit(a);
        for (self.available_modes.items) |m| {
            a.free(m.id);
            a.free(m.name);
        }
        self.available_modes.deinit(a);
        self.pending.deinit(a);
    }

    pub fn isAlive(self: *const AcpSession) bool {
        return self.alive.load(.acquire);
    }

    pub fn currentSessionId(self: *const AcpSession) []const u8 {
        const len = self.session_id_len.load(.acquire);
        return self.session_id_buf[0..len];
    }

    fn setSessionId(self: *AcpSession, sid: []const u8) void {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        const n = @min(sid.len, self.session_id_buf.len);
        @memcpy(self.session_id_buf[0..n], sid[0..n]);
        self.session_id_len.store(n, .release);
    }

    fn getCurrentModelCopy(self: *AcpSession, allocator: std.mem.Allocator) ![]u8 {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        return allocator.dupe(u8, self.current_model);
    }

    fn setCurrentModel(self: *AcpSession, model_id: []const u8) void {
        if (model_id.len == 0) return;
        const dup = self.allocator.dupe(u8, model_id) catch return;
        self.state_mutex.lockUncancelable(self.io);
        const old = self.current_model;
        self.current_model = dup;
        self.state_mutex.unlock(self.io);
        if (old.len > 0) self.allocator.free(old);
    }

    fn currentContextWindow(self: *AcpSession) u64 {
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);
        for (self.available_models.items) |m| {
            if (m.context_window > 0 and std.ascii.eqlIgnoreCase(m.model_id, self.current_model)) {
                return m.context_window;
            }
        }
        for (self.available_models.items) |m| {
            if (m.context_window > 0) return m.context_window;
        }
        return 0;
    }

    pub fn steer(self: *AcpSession, text: []const u8) !bool {
        _ = self;
        _ = text;
        return false;
    }

    pub fn abort(self: *AcpSession) void {
        if (!self.isAlive()) return;
        const sid = self.currentSessionId();
        if (sid.len == 0) return;

        var buf = std.Io.Writer.Allocating.init(self.allocator);
        defer buf.deinit();
        writeSessionIdParams(&buf.writer, sid) catch return;
        self.sendNotification("session/cancel", buf.written()) catch {};
    }

    pub fn compact(self: *AcpSession) !void {
        try self.sendTurn(.{ .prompt = "/compact" });
    }

    pub fn sendTurn(self: *AcpSession, req: mod.TurnRequest) !void {
        if (!self.isAlive()) return error.SessionClosed;

        self.turn_mutex.lockUncancelable(self.io);
        defer self.turn_mutex.unlock(self.io);

        if (req.model_override.len > 0) {
            _ = self.applyModel(req.model_override);
        }
        if (req.effort_override.len > 0) {
            _ = self.applyReasoningEffort(req.effort_override);
        }

        const sid = if (req.session_id.len > 0) req.session_id else self.currentSessionId();
        if (sid.len == 0) return error.NoSessionId;

        const params_json = try self.buildPromptParamsJson(sid, req.prompt, req.images);
        defer self.allocator.free(params_json);

        self.turn_active.store(true, .release);
        defer self.turn_active.store(false, .release);

        var err_msg_buf: ?[]u8 = null;
        defer if (err_msg_buf) |m| self.allocator.free(m);

        const res_json = self.callRpc("session/prompt", params_json, &err_msg_buf) catch |err| {
            const msg = err_msg_buf orelse @errorName(err);
            self.emitEvent(.{
                .kind = .err,
                .text = msg,
                .session_id = sid,
                .is_final = true,
            });
            return err;
        };
        defer self.allocator.free(res_json);

        const usage = self.extractPromptResponseUsage(res_json);
        const cur_model = self.getCurrentModelCopy(self.allocator) catch &.{};
        defer if (cur_model.len > 0) self.allocator.free(cur_model);

        self.emitEvent(.{
            .kind = .result,
            .session_id = sid,
            .model = cur_model,
            .usage = usage,
            .is_final = true,
        });
        self.emitEvent(.{
            .kind = .done,
            .session_id = sid,
            .model = cur_model,
            .usage = usage,
            .is_final = true,
        });
    }

    fn buildPromptParamsJson(
        self: *AcpSession,
        sid: []const u8,
        prompt: []const u8,
        images: []const []const u8,
    ) ![]u8 {
        var out = std.Io.Writer.Allocating.init(self.allocator);
        errdefer out.deinit();

        const supports_img = self.supports_image.load(.acquire);

        var text_buf = std.Io.Writer.Allocating.init(self.allocator);
        defer text_buf.deinit();
        try text_buf.writer.writeAll(prompt);

        if (images.len > 0 and !supports_img) {
            if (text_buf.written().len == 0) {
                try text_buf.writer.writeAll("User sent image(s).");
            }
            try text_buf.writer.writeAll("\n\n[attached image files: ");
            for (images, 0..) |img_path, idx| {
                if (idx > 0) try text_buf.writer.writeAll(", ");
                try text_buf.writer.writeAll(img_path);
            }
            try text_buf.writer.writeByte(']');
        }

        var jw: std.json.Stringify = .{ .writer = &out.writer };
        try jw.beginObject();
        try jw.objectField("sessionId");
        try jw.write(sid);
        try jw.objectField("prompt");
        try jw.beginArray();

        try jw.beginObject();
        try jw.objectField("type");
        try jw.write("text");
        try jw.objectField("text");
        try jw.write(text_buf.written());
        try jw.endObject();

        if (supports_img and images.len > 0) {
            for (images) |img_path| {
                const raw_bytes = std.Io.Dir.cwd().readFileAlloc(
                    self.io,
                    img_path,
                    self.allocator,
                    .limited(16 * 1024 * 1024),
                ) catch continue;
                defer self.allocator.free(raw_bytes);

                const enc_len = std.base64.standard.Encoder.calcSize(raw_bytes.len);
                const b64 = try self.allocator.alloc(u8, enc_len);
                defer self.allocator.free(b64);
                _ = std.base64.standard.Encoder.encode(b64, raw_bytes);

                try jw.beginObject();
                try jw.objectField("type");
                try jw.write("image");
                try jw.objectField("data");
                try jw.write(b64);
                try jw.objectField("mimeType");
                try jw.write(mod.inferImageMimeType(img_path));
                try jw.endObject();
            }
        }

        try jw.endArray();
        try jw.endObject();
        return out.toOwnedSlice();
    }

    fn handshake(self: *AcpSession, resume_session_id: []const u8) !void {
        const init_params =
            "{\"protocolVersion\":1,\"clientCapabilities\":{\"fs\":{\"readTextFile\":false,\"writeTextFile\":false},\"terminal\":false},\"clientInfo\":{\"name\":\"zconnect\",\"version\":\"1.0.0\"}}";

        const init_res = try self.callRpc("initialize", init_params, null);
        defer self.allocator.free(init_res);

        var load_supported = false;
        if (std.json.parseFromSlice(std.json.Value, self.allocator, init_res, .{})) |parsed| {
            defer parsed.deinit();
            if (parsed.value == .object) {
                if (mod.jsonGetObject(parsed.value.object, "agentCapabilities")) |caps| {
                    if (mod.jsonGetBool(caps, "loadSession")) |ls| {
                        load_supported = ls;
                    }
                    if (mod.jsonGetObject(caps, "promptCapabilities")) |pc| {
                        if (mod.jsonGetBool(pc, "image")) |img| {
                            self.supports_image.store(img, .release);
                        }
                    }
                }
            }
        } else |_| {}

        if (resume_session_id.len > 0 and load_supported) {
            var load_buf = std.Io.Writer.Allocating.init(self.allocator);
            defer load_buf.deinit();
            var jw: std.json.Stringify = .{ .writer = &load_buf.writer };
            try jw.beginObject();
            try jw.objectField("sessionId");
            try jw.write(resume_session_id);
            try jw.objectField("cwd");
            try jw.write(self.work_dir);
            try jw.objectField("mcpServers");
            try jw.beginArray();
            try jw.endArray();
            try jw.endObject();

            self.replaying.store(true, .release);
            const load_res = self.callRpc("session/load", load_buf.written(), null);
            self.replaying.store(false, .release);

            if (load_res) |res_bytes| {
                defer self.allocator.free(res_bytes);
                if (self.absorbSessionStartResult(res_bytes, resume_session_id)) {
                    self.emitEvent(.{
                        .kind = .session_id,
                        .session_id = self.currentSessionId(),
                    });
                    return;
                }
            } else |_| {}
        }

        var new_buf = std.Io.Writer.Allocating.init(self.allocator);
        defer new_buf.deinit();
        var jw: std.json.Stringify = .{ .writer = &new_buf.writer };
        try jw.beginObject();
        try jw.objectField("cwd");
        try jw.write(self.work_dir);
        try jw.objectField("mcpServers");
        try jw.beginArray();
        try jw.endArray();
        try jw.endObject();

        const new_res = try self.callRpc("session/new", new_buf.written(), null);
        defer self.allocator.free(new_res);

        if (!self.absorbSessionStartResult(new_res, "")) {
            return error.EmptySessionId;
        }
        self.emitEvent(.{
            .kind = .session_id,
            .session_id = self.currentSessionId(),
        });
    }

    fn absorbSessionStartResult(self: *AcpSession, res_bytes: []const u8, fallback_sid: []const u8) bool {
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, res_bytes, .{}) catch return false;
        defer parsed.deinit();
        if (parsed.value != .object) return false;
        const obj = parsed.value.object;

        const sid = mod.jsonGetString(obj, "sessionId") orelse fallback_sid;
        if (sid.len == 0) return false;
        self.setSessionId(sid);

        if (mod.jsonGetObject(obj, "models")) |models_obj| {
            self.absorbModels(models_obj);
        }
        if (mod.jsonGetObject(obj, "modes")) |modes_obj| {
            self.absorbModes(modes_obj);
        }
        return true;
    }

    fn absorbModels(self: *AcpSession, obj: std.json.ObjectMap) void {
        if (mod.jsonGetString(obj, "currentModelId")) |cur| {
            self.setCurrentModel(cur);
        }
        const avail = mod.jsonGetArray(obj, "availableModels") orelse return;
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);

        for (self.available_models.items) |m| {
            self.allocator.free(m.model_id);
            self.allocator.free(m.name);
        }
        self.available_models.clearRetainingCapacity();

        for (avail) |item| {
            if (item != .object) continue;
            const id = mod.jsonGetString(item.object, "modelId") orelse continue;
            const name = mod.jsonGetString(item.object, "name") orelse "";
            var cw: u64 = 0;
            if (mod.jsonGetObject(item.object, "_meta")) |meta| {
                cw = mod.jsonGetU64(meta, "totalContextTokens") orelse 0;
            }
            const id_dup = self.allocator.dupe(u8, id) catch continue;
            const name_dup = self.allocator.dupe(u8, name) catch {
                self.allocator.free(id_dup);
                continue;
            };
            self.available_models.append(self.allocator, .{
                .model_id = id_dup,
                .name = name_dup,
                .context_window = cw,
            }) catch {
                self.allocator.free(id_dup);
                self.allocator.free(name_dup);
            };
        }
    }

    fn absorbModes(self: *AcpSession, obj: std.json.ObjectMap) void {
        const avail = mod.jsonGetArray(obj, "availableModes") orelse return;
        self.state_mutex.lockUncancelable(self.io);
        defer self.state_mutex.unlock(self.io);

        for (self.available_modes.items) |m| {
            self.allocator.free(m.id);
            self.allocator.free(m.name);
        }
        self.available_modes.clearRetainingCapacity();

        for (avail) |item| {
            if (item != .object) continue;
            const id = mod.jsonGetString(item.object, "id") orelse continue;
            const name = mod.jsonGetString(item.object, "name") orelse "";
            const id_dup = self.allocator.dupe(u8, id) catch continue;
            const name_dup = self.allocator.dupe(u8, name) catch {
                self.allocator.free(id_dup);
                continue;
            };
            self.available_modes.append(self.allocator, .{
                .id = id_dup,
                .name = name_dup,
            }) catch {
                self.allocator.free(id_dup);
                self.allocator.free(name_dup);
            };
        }
    }

    fn applyMode(self: *AcpSession, input: []const u8) bool {
        const sid = self.currentSessionId();
        if (sid.len == 0) return false;
        const trimmed = std.mem.trim(u8, input, " \t\r\n");
        if (trimmed.len == 0) return false;

        var matched_id: ?[]u8 = null;
        defer if (matched_id) |m| self.allocator.free(m);

        self.state_mutex.lockUncancelable(self.io);
        for (self.available_modes.items) |m| {
            if (std.ascii.eqlIgnoreCase(m.id, trimmed) or std.ascii.eqlIgnoreCase(m.name, trimmed)) {
                matched_id = self.allocator.dupe(u8, m.id) catch null;
                break;
            }
        }
        self.state_mutex.unlock(self.io);

        const mode_id = matched_id orelse return false;

        var buf = std.Io.Writer.Allocating.init(self.allocator);
        defer buf.deinit();
        var jw: std.json.Stringify = .{ .writer = &buf.writer };
        jw.beginObject() catch return false;
        jw.objectField("sessionId") catch return false;
        jw.write(sid) catch return false;
        jw.objectField("modeId") catch return false;
        jw.write(mode_id) catch return false;
        jw.endObject() catch return false;

        const res = self.callRpc("session/set_mode", buf.written(), null) catch return false;
        self.allocator.free(res);
        return true;
    }

    fn applyModel(self: *AcpSession, input: []const u8) bool {
        const sid = self.currentSessionId();
        const trimmed = std.mem.trim(u8, input, " \t\r\n");
        if (sid.len == 0 or trimmed.len == 0) return false;

        var resolved_buf: ?[]u8 = null;
        defer if (resolved_buf) |b| self.allocator.free(b);

        self.state_mutex.lockUncancelable(self.io);
        for (self.available_models.items) |m| {
            if (std.ascii.eqlIgnoreCase(m.model_id, trimmed) or std.ascii.eqlIgnoreCase(m.name, trimmed)) {
                resolved_buf = self.allocator.dupe(u8, m.model_id) catch null;
                break;
            }
        }
        const already_same = std.ascii.eqlIgnoreCase(self.current_model, resolved_buf orelse trimmed);
        self.state_mutex.unlock(self.io);

        const model_id = resolved_buf orelse trimmed;
        if (already_same) return true;

        // 1. Prefer session/set_model (ACP unstable models API supported by agy acp).
        {
            var buf = std.Io.Writer.Allocating.init(self.allocator);
            defer buf.deinit();
            var jw: std.json.Stringify = .{ .writer = &buf.writer };
            jw.beginObject() catch return false;
            jw.objectField("sessionId") catch return false;
            jw.write(sid) catch return false;
            jw.objectField("modelId") catch return false;
            jw.write(model_id) catch return false;
            jw.endObject() catch return false;

            if (self.callRpc("session/set_model", buf.written(), null)) |res| {
                self.allocator.free(res);
                self.setCurrentModel(model_id);
                return true;
            } else |_| {}
        }

        // 2. Fallback: session/set_config_option(model) + optional thought_level.
        const split = splitModelThoughtLevel(model_id);
        if (!self.setConfigOption(sid, "model", split.base)) return false;
        if (split.level.len > 0) {
            _ = self.setConfigOption(sid, "thought_level", split.level);
        }
        self.setCurrentModel(model_id);
        return true;
    }

    fn applyReasoningEffort(self: *AcpSession, effort: []const u8) bool {
        const sid = self.currentSessionId();
        const trimmed = std.mem.trim(u8, effort, " \t\r\n");
        if (sid.len == 0 or trimmed.len == 0) return false;
        return self.setConfigOption(sid, "reasoning_effort", trimmed);
    }

    fn setConfigOption(self: *AcpSession, sid: []const u8, config_id: []const u8, value: []const u8) bool {
        var buf = std.Io.Writer.Allocating.init(self.allocator);
        defer buf.deinit();
        var jw: std.json.Stringify = .{ .writer = &buf.writer };
        jw.beginObject() catch return false;
        jw.objectField("sessionId") catch return false;
        jw.write(sid) catch return false;
        jw.objectField("configId") catch return false;
        jw.write(config_id) catch return false;
        jw.objectField("value") catch return false;
        jw.write(value) catch return false;
        jw.endObject() catch return false;

        const res = self.callRpc("session/set_config_option", buf.written(), null) catch return false;
        self.allocator.free(res);
        return true;
    }

    fn extractPromptResponseUsage(self: *AcpSession, res_bytes: []const u8) types.UsageStats {
        self.state_mutex.lockUncancelable(self.io);
        var stats = self.last_usage;
        self.state_mutex.unlock(self.io);

        if (stats.context_window_size == 0) {
            stats.context_window_size = self.currentContextWindow();
        }

        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, res_bytes, .{}) catch return stats;
        defer parsed.deinit();
        if (parsed.value != .object) return stats;

        const meta = mod.jsonGetObject(parsed.value.object, "_meta") orelse return stats;
        if (mod.jsonGetString(meta, "modelId")) |mid| {
            self.setCurrentModel(mid);
        }
        const total = mod.jsonGetU64(meta, "totalTokens") orelse 0;
        const input = mod.jsonGetU64(meta, "inputTokens") orelse 0;
        const output = mod.jsonGetU64(meta, "outputTokens") orelse 0;
        const cached = mod.jsonGetU64(meta, "cachedReadTokens") orelse 0;

        if (total > 0 or input > 0 or output > 0 or cached > 0) {
            stats.input_tokens = if (total > 0) total else input;
            stats.output_tokens = output;
            stats.cached_input_tokens = cached;
            if (stats.context_window_size == 0) {
                stats.context_window_size = self.currentContextWindow();
            }
            self.state_mutex.lockUncancelable(self.io);
            self.last_usage = stats;
            self.state_mutex.unlock(self.io);
        }
        return stats;
    }

    // ── JSON-RPC 2.0 transport ───────────────────────────────────────────────

    fn callRpc(
        self: *AcpSession,
        method: []const u8,
        params_json: []const u8,
        out_error_msg: ?*?[]u8,
    ) ![]u8 {
        const id = self.next_id.fetchAdd(1, .monotonic);
        const frame = try formatJsonRpcRequest(self.allocator, id, method, params_json);
        defer self.allocator.free(frame);

        var slot: PendingCall = .{};

        self.pending_mutex.lockUncancelable(self.io);
        self.pending.put(self.allocator, id, &slot) catch |err| {
            self.pending_mutex.unlock(self.io);
            return err;
        };
        self.pending_mutex.unlock(self.io);

        self.writeRawLine(frame) catch |err| {
            self.pending_mutex.lockUncancelable(self.io);
            _ = self.pending.remove(id);
            self.pending_mutex.unlock(self.io);
            return err;
        };

        self.pending_mutex.lockUncancelable(self.io);
        while (!slot.done) {
            self.pending_cond.waitUncancelable(self.io, &self.pending_mutex);
        }
        self.pending_mutex.unlock(self.io);

        if (slot.error_msg) |emsg| {
            if (out_error_msg) |dst| {
                dst.* = emsg;
            } else {
                self.allocator.free(emsg);
            }
            if (slot.result_json) |r| self.allocator.free(r);
            return error.JsonRpcError;
        }

        return slot.result_json orelse try self.allocator.dupe(u8, "{}");
    }

    fn sendNotification(self: *AcpSession, method: []const u8, params_json: []const u8) !void {
        const frame = try formatJsonRpcNotification(self.allocator, method, params_json);
        defer self.allocator.free(frame);
        try self.writeRawLine(frame);
    }

    fn writeRawLine(self: *AcpSession, line_with_nl: []const u8) !void {
        self.stdin_mutex.lockUncancelable(self.io);
        defer self.stdin_mutex.unlock(self.io);

        if (self.test_write_sink) |sink| {
            try sink.writer.writeAll(line_with_nl);
            return;
        }
        const f = self.stdin orelse return error.StdinClosed;
        try f.writeStreamingAll(self.io, line_with_nl);
    }

    fn readerLoop(self: *AcpSession, stdout_file: std.Io.File) void {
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

        self.alive.store(false, .release);
        self.cancelAllPending("acp: read closed");
    }

    /// Parses and dispatches one newline-delimited JSON-RPC 2.0 frame.
    pub fn handleIncomingLine(self: *AcpSession, line: []const u8) void {
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, line, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const obj = parsed.value.object;

        const method = mod.jsonGetString(obj, "method");
        const id_val = obj.get("id");
        const has_id = if (id_val) |v| v != .null else false;

        if (method) |m| {
            if (m.len > 0) {
                if (!has_id) {
                    self.handleNotification(m, obj.get("params"));
                } else {
                    self.handleServerRequest(m, id_val.?, obj.get("params"));
                }
                return;
            }
        }

        if (has_id) {
            self.completePendingResponse(id_val.?, obj.get("result"), obj.get("error"));
        }
    }

    fn handleNotification(self: *AcpSession, method: []const u8, params_val: ?std.json.Value) void {
        if (!std.mem.eql(u8, method, "session/update")) return;
        const pv = params_val orelse return;
        if (pv != .object) return;

        if (self.replaying.load(.acquire)) return;

        const unsolicited = !self.turn_active.load(.acquire);
        var usage_copy: types.UsageStats = .{};
        self.state_mutex.lockUncancelable(self.io);
        usage_copy = self.last_usage;
        self.state_mutex.unlock(self.io);

        const prev_input = usage_copy.input_tokens;
        const prev_output = usage_copy.output_tokens;
        const prev_cached = usage_copy.cached_input_tokens;
        const prev_cw = usage_copy.context_window_size;

        processSessionUpdate(
            self.allocator,
            self.currentSessionId(),
            pv.object,
            unsolicited,
            &usage_copy,
            self.on_event_ctx,
            self.on_event,
        );

        if (usage_copy.input_tokens != prev_input or
            usage_copy.output_tokens != prev_output or
            usage_copy.cached_input_tokens != prev_cached or
            usage_copy.context_window_size != prev_cw)
        {
            self.state_mutex.lockUncancelable(self.io);
            self.last_usage = usage_copy;
            self.state_mutex.unlock(self.io);
        }
    }

    fn handleServerRequest(self: *AcpSession, method: []const u8, id_val: std.json.Value, params_val: ?std.json.Value) void {
        const raw_id = std.json.Stringify.valueAlloc(self.allocator, id_val, .{}) catch return;
        defer self.allocator.free(raw_id);

        if (std.mem.eql(u8, method, "session/request_permission")) {
            if (params_val) |pv| {
                if (pv == .object) {
                    const auto_approve = mod.isAutoApproveMode(self.mode);
                    const resp = buildPermissionResponseJson(self.allocator, raw_id, pv.object, auto_approve) catch return;
                    defer self.allocator.free(resp);
                    self.writeRawLine(resp) catch {};
                    return;
                }
            }
            const err_resp = formatJsonRpcErrorResponse(self.allocator, raw_id, -32602, "invalid params") catch return;
            defer self.allocator.free(err_resp);
            self.writeRawLine(err_resp) catch {};
            return;
        }

        if (std.mem.startsWith(u8, method, "cursor/")) {
            const ok_resp = formatJsonRpcResponse(self.allocator, raw_id, "{}") catch return;
            defer self.allocator.free(ok_resp);
            self.writeRawLine(ok_resp) catch {};
            return;
        }

        const err_resp = formatJsonRpcErrorResponse(self.allocator, raw_id, -32601, "method not implemented") catch return;
        defer self.allocator.free(err_resp);
        self.writeRawLine(err_resp) catch {};
    }

    fn completePendingResponse(
        self: *AcpSession,
        id_val: std.json.Value,
        result_val: ?std.json.Value,
        error_val: ?std.json.Value,
    ) void {
        const id: u64 = switch (id_val) {
            .integer => |n| if (n >= 0) @intCast(n) else return,
            .string => |s| std.fmt.parseInt(u64, s, 10) catch return,
            else => return,
        };

        self.pending_mutex.lockUncancelable(self.io);
        const removed = self.pending.fetchRemove(id);
        if (removed) |entry| {
            const slot = entry.value;
            if (error_val) |ev| {
                if (ev != .null) {
                    slot.error_msg = formatRpcErrorValue(self.allocator, ev) catch null;
                }
            }
            if (slot.error_msg == null) {
                if (result_val) |rv| {
                    slot.result_json = std.json.Stringify.valueAlloc(self.allocator, rv, .{}) catch null;
                } else {
                    slot.result_json = self.allocator.dupe(u8, "{}") catch null;
                }
            }
            slot.done = true;
            self.pending_cond.broadcast(self.io);
        }
        self.pending_mutex.unlock(self.io);
    }

    fn cancelAllPending(self: *AcpSession, msg: []const u8) void {
        self.pending_mutex.lockUncancelable(self.io);
        var it = self.pending.iterator();
        while (it.next()) |entry| {
            const slot = entry.value_ptr.*;
            if (!slot.done) {
                slot.error_msg = self.allocator.dupe(u8, msg) catch null;
                slot.done = true;
            }
        }
        self.pending.clearRetainingCapacity();
        self.pending_cond.broadcast(self.io);
        self.pending_mutex.unlock(self.io);
    }

    fn emitEvent(self: *AcpSession, ev: types.AgentEvent) void {
        self.on_event(self.on_event_ctx, ev);
    }
};

// ── Pure JSON-RPC & ACP mapping helpers ──────────────────────────────────────

fn writeSessionIdParams(w: *std.Io.Writer, sid: []const u8) !void {
    var jw: std.json.Stringify = .{ .writer = w };
    try jw.beginObject();
    try jw.objectField("sessionId");
    try jw.write(sid);
    try jw.endObject();
}

pub fn formatJsonRpcRequest(
    allocator: std.mem.Allocator,
    id: u64,
    method: []const u8,
    params_json: []const u8,
) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write("2.0");
    try jw.objectField("id");
    try jw.write(id);
    try jw.objectField("method");
    try jw.write(method);
    try jw.objectField("params");
    try jw.beginWriteRaw();
    try out.writer.writeAll(params_json);
    jw.endWriteRaw();
    try jw.endObject();
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

pub fn formatJsonRpcNotification(
    allocator: std.mem.Allocator,
    method: []const u8,
    params_json: []const u8,
) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write("2.0");
    try jw.objectField("method");
    try jw.write(method);
    try jw.objectField("params");
    try jw.beginWriteRaw();
    try out.writer.writeAll(params_json);
    jw.endWriteRaw();
    try jw.endObject();
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

pub fn formatJsonRpcResponse(
    allocator: std.mem.Allocator,
    raw_id_json: []const u8,
    result_json: []const u8,
) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write("2.0");
    try jw.objectField("id");
    try jw.beginWriteRaw();
    try out.writer.writeAll(raw_id_json);
    jw.endWriteRaw();
    try jw.objectField("result");
    try jw.beginWriteRaw();
    try out.writer.writeAll(result_json);
    jw.endWriteRaw();
    try jw.endObject();
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

pub fn formatJsonRpcErrorResponse(
    allocator: std.mem.Allocator,
    raw_id_json: []const u8,
    code: i32,
    message: []const u8,
) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{ .writer = &out.writer };
    try jw.beginObject();
    try jw.objectField("jsonrpc");
    try jw.write("2.0");
    try jw.objectField("id");
    try jw.beginWriteRaw();
    try out.writer.writeAll(raw_id_json);
    jw.endWriteRaw();
    try jw.objectField("error");
    try jw.beginObject();
    try jw.objectField("code");
    try jw.write(code);
    try jw.objectField("message");
    try jw.write(message);
    try jw.endObject();
    try jw.endObject();
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

fn formatRpcErrorValue(allocator: std.mem.Allocator, err_val: std.json.Value) ![]u8 {
    if (err_val != .object) {
        return std.json.Stringify.valueAlloc(allocator, err_val, .{});
    }
    const obj = err_val.object;
    const code = mod.jsonGetI64(obj, "code") orelse -32000;
    const msg = mod.jsonGetString(obj, "message") orelse "json-rpc error";
    var detail: []const u8 = "";
    if (obj.get("data")) |data_val| {
        switch (data_val) {
            .string => |s| detail = std.mem.trim(u8, s, " \t\r\n"),
            .object => |dobj| {
                detail = mod.firstNonEmptyString(dobj, &.{ "message", "error", "details" }) orelse "";
            },
            else => {},
        }
    }
    if (detail.len > 0 and std.mem.find(u8, msg, detail) == null) {
        return std.fmt.allocPrint(allocator, "json-rpc {d}: {s}: {s}", .{ code, msg, detail });
    }
    return std.fmt.allocPrint(allocator, "json-rpc {d}: {s}", .{ code, msg });
}

pub fn splitModelThoughtLevel(model_id: []const u8) struct { base: []const u8, level: []const u8 } {
    const suffixes = [_][]const u8{ "-xhigh", "-high", "-medium", "-low" };
    for (suffixes) |suf| {
        if (model_id.len > suf.len and std.ascii.endsWithIgnoreCase(model_id, suf)) {
            return .{
                .base = model_id[0 .. model_id.len - suf.len],
                .level = suf[1..],
            };
        }
    }
    return .{ .base = model_id, .level = "" };
}

/// Picks the best optionId from `session/request_permission` options matching `cc-connect/agent/acp/mapping.go`.
pub fn buildPermissionResponseJson(
    allocator: std.mem.Allocator,
    raw_id_json: []const u8,
    params_obj: std.json.ObjectMap,
    auto_approve: bool,
) ![]u8 {
    const options = mod.jsonGetArray(params_obj, "options") orelse &.{};

    var chosen: ?[]const u8 = null;
    if (auto_approve) {
        for (options) |opt| {
            if (opt != .object) continue;
            const kind = mod.jsonGetString(opt.object, "kind") orelse "";
            if (mod.containsIgnoreCase(kind, "allow")) {
                chosen = mod.jsonGetString(opt.object, "optionId");
                if (chosen != null) break;
            }
        }
        if (chosen == null) {
            for (options) |opt| {
                if (opt != .object) continue;
                const name = mod.jsonGetString(opt.object, "name") orelse "";
                if (mod.containsIgnoreCase(name, "allow")) {
                    chosen = mod.jsonGetString(opt.object, "optionId");
                    if (chosen != null) break;
                }
            }
        }
        if (chosen == null and options.len > 0 and options[0] == .object) {
            chosen = mod.jsonGetString(options[0].object, "optionId");
        }
        if (chosen == null) {
            return formatJsonRpcErrorResponse(allocator, raw_id_json, -32603, "no permission options from agent");
        }
    } else {
        for (options) |opt| {
            if (opt != .object) continue;
            const kind = mod.jsonGetString(opt.object, "kind") orelse "";
            if (mod.containsIgnoreCase(kind, "reject") or mod.containsIgnoreCase(kind, "deny")) {
                chosen = mod.jsonGetString(opt.object, "optionId");
                if (chosen != null) break;
            }
        }
        if (chosen == null) {
            for (options) |opt| {
                if (opt != .object) continue;
                const name = mod.jsonGetString(opt.object, "name") orelse "";
                if (mod.containsIgnoreCase(name, "reject") or mod.containsIgnoreCase(name, "deny")) {
                    chosen = mod.jsonGetString(opt.object, "optionId");
                    if (chosen != null) break;
                }
            }
        }
    }

    var res_buf = std.Io.Writer.Allocating.init(allocator);
    defer res_buf.deinit();
    var jw: std.json.Stringify = .{ .writer = &res_buf.writer };
    try jw.beginObject();
    try jw.objectField("outcome");
    try jw.beginObject();
    if (chosen) |opt_id| {
        try jw.objectField("outcome");
        try jw.write("selected");
        try jw.objectField("optionId");
        try jw.write(opt_id);
    } else {
        try jw.objectField("outcome");
        try jw.write("cancelled");
    }
    try jw.endObject();
    try jw.endObject();

    return formatJsonRpcResponse(allocator, raw_id_json, res_buf.written());
}

/// Maps an ACP `session/update` params object into zero or more normalized `AgentEvent` callbacks.
pub fn processSessionUpdate(
    allocator: std.mem.Allocator,
    fallback_session_id: []const u8,
    params_obj: std.json.ObjectMap,
    unsolicited: bool,
    last_usage: ?*types.UsageStats,
    on_event_ctx: *anyopaque,
    on_event: mod.EventCallback,
) void {
    const update_obj = mod.jsonGetObject(params_obj, "update") orelse return;
    const sid = mod.jsonGetString(params_obj, "sessionId") orelse fallback_session_id;
    const kind = mod.jsonGetString(update_obj, "sessionUpdate") orelse return;

    if (std.mem.eql(u8, kind, "agent_message_chunk")) {
        if (extractChunkText(update_obj)) |txt| {
            on_event(on_event_ctx, .{
                .kind = .text,
                .text = txt,
                .session_id = sid,
                .unsolicited = unsolicited,
            });
        }
        return;
    }

    if (std.ascii.eqlIgnoreCase(kind, "agent_thought_chunk") or
        std.ascii.eqlIgnoreCase(kind, "agent_thinking_chunk") or
        std.ascii.eqlIgnoreCase(kind, "reasoning") or
        std.ascii.eqlIgnoreCase(kind, "reasoning_chunk") or
        std.ascii.eqlIgnoreCase(kind, "thinking"))
    {
        if (extractChunkText(update_obj)) |txt| {
            on_event(on_event_ctx, .{
                .kind = .thinking,
                .text = txt,
                .session_id = sid,
                .unsolicited = unsolicited,
            });
        }
        return;
    }

    if (std.mem.eql(u8, kind, "tool_call")) {
        emitToolCall(allocator, sid, update_obj, unsolicited, on_event_ctx, on_event);
        return;
    }

    if (std.mem.eql(u8, kind, "tool_call_update")) {
        emitToolCallUpdate(allocator, sid, update_obj, unsolicited, on_event_ctx, on_event);
        return;
    }

    if (std.mem.eql(u8, kind, "plan")) {
        emitPlan(allocator, sid, update_obj, unsolicited, on_event_ctx, on_event);
        return;
    }

    if (std.mem.eql(u8, kind, "usage_update")) {
        emitUsageUpdate(sid, update_obj, unsolicited, last_usage, on_event_ctx, on_event);
        return;
    }

    // History replay / metadata updates carry no user-visible reply text.
    if (std.mem.eql(u8, kind, "user_message_chunk") or
        std.mem.eql(u8, kind, "session_info_update") or
        std.mem.eql(u8, kind, "available_commands_update") or
        std.mem.eql(u8, kind, "current_mode_update") or
        std.mem.eql(u8, kind, "config_option_update"))
    {
        return;
    }

    // Best-effort vendor fallback for unknown text-bearing update kinds.
    if (extractChunkText(update_obj)) |txt| {
        on_event(on_event_ctx, .{
            .kind = .text,
            .text = txt,
            .session_id = sid,
            .unsolicited = unsolicited,
        });
    }
}

fn extractChunkText(update_obj: std.json.ObjectMap) ?[]const u8 {
    if (update_obj.get("content")) |content_val| {
        switch (content_val) {
            .object => |co| {
                if (mod.jsonGetString(co, "text")) |t| {
                    if (t.len > 0) return t;
                }
            },
            .string => |s| {
                if (s.len > 0) return s;
            },
            else => {},
        }
    }
    if (mod.jsonGetString(update_obj, "text")) |t| {
        if (t.len > 0) return t;
    }
    if (mod.jsonGetString(update_obj, "message")) |m| {
        if (m.len > 0) return m;
    }
    return null;
}

fn titleLooksLikeArgument(title: []const u8) bool {
    if (title.len > 32) return true;
    return std.mem.findAny(u8, title, "\n\r/\\;&|`$\"'=") != null;
}

fn canonicalToolNameForKind(kind: []const u8, raw_input: ?std.json.Value) []const u8 {
    const trimmed = std.mem.trim(u8, kind, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(trimmed, "execute") or
        std.ascii.eqlIgnoreCase(trimmed, "bash") or
        std.ascii.eqlIgnoreCase(trimmed, "shell") or
        std.ascii.eqlIgnoreCase(trimmed, "terminal"))
    {
        return "bash";
    }
    if (std.ascii.eqlIgnoreCase(trimmed, "read")) return "read";
    if (std.ascii.eqlIgnoreCase(trimmed, "edit")) return "edit";
    if (std.ascii.eqlIgnoreCase(trimmed, "write")) return "write";
    if (std.ascii.eqlIgnoreCase(trimmed, "fetch")) return "web_fetch";
    if (std.ascii.eqlIgnoreCase(trimmed, "search")) {
        if (raw_input) |ri| {
            if (ri == .object) {
                if (mod.firstNonEmptyString(ri.object, &.{ "pattern", "Pattern" }) != null) return "grep";
                if (mod.firstNonEmptyString(ri.object, &.{ "query", "Query" }) != null) return "web_search";
            }
        }
        return "search";
    }
    if (trimmed.len == 0 or std.ascii.eqlIgnoreCase(trimmed, "other")) return "tool";
    return trimmed;
}

pub fn summarizeToolInput(allocator: std.mem.Allocator, kind: []const u8, raw_input: ?std.json.Value) ![]u8 {
    const val = raw_input orelse return allocator.dupe(u8, "");
    if (val != .object) {
        if (val == .null) return allocator.dupe(u8, "");
        if (val == .string) return allocator.dupe(u8, val.string);
        return std.json.Stringify.valueAlloc(allocator, val, .{});
    }
    const obj = val.object;
    if (obj.count() == 0) return allocator.dupe(u8, "");

    if (std.ascii.eqlIgnoreCase(kind, "bash") or
        std.ascii.eqlIgnoreCase(kind, "shell") or
        std.ascii.eqlIgnoreCase(kind, "terminal") or
        std.ascii.eqlIgnoreCase(kind, "execute"))
    {
        if (try extractCmdSummary(allocator, obj)) |s| return s;
    } else if (std.ascii.eqlIgnoreCase(kind, "read") or
        std.ascii.eqlIgnoreCase(kind, "write") or
        std.ascii.eqlIgnoreCase(kind, "edit"))
    {
        if (mod.firstNonEmptyString(obj, &.{ "file_path", "path", "Path", "TargetFile", "AbsolutePath", "FilePath" })) |fp| {
            return allocator.dupe(u8, fp);
        }
    } else if (std.ascii.eqlIgnoreCase(kind, "search")) {
        if (mod.firstNonEmptyString(obj, &.{ "query", "Query" })) |q| return allocator.dupe(u8, q);
        if (try extractPatternSummary(allocator, obj)) |s| return s;
    } else if (std.ascii.eqlIgnoreCase(kind, "fetch")) {
        if (mod.firstNonEmptyString(obj, &.{ "url", "Url", "URL" })) |u| return allocator.dupe(u8, u);
    }

    if (try extractCmdSummary(allocator, obj)) |s| return s;
    if (mod.firstNonEmptyString(obj, &.{ "query", "Query" })) |q| return allocator.dupe(u8, q);
    if (try extractPatternSummary(allocator, obj)) |s| return s;
    if (mod.firstNonEmptyString(obj, &.{ "file_path", "path", "Path", "TargetFile", "AbsolutePath", "FilePath" })) |fp| {
        return allocator.dupe(u8, fp);
    }
    if (mod.firstNonEmptyString(obj, &.{ "url", "Url", "URL" })) |u| return allocator.dupe(u8, u);
    if (mod.firstNonEmptyString(obj, &.{ "Action", "action" })) |act| {
        if (mod.firstNonEmptyString(obj, &.{ "TaskId", "task_id" })) |tid| {
            return std.fmt.allocPrint(allocator, "{s} {s}", .{ act, tid });
        }
        return allocator.dupe(u8, act);
    }
    if (mod.jsonGetBool(obj, "backend") orelse false) {
        return allocator.dupe(u8, "");
    }
    return std.json.Stringify.valueAlloc(allocator, val, .{});
}

fn extractCmdSummary(allocator: std.mem.Allocator, obj: std.json.ObjectMap) !?[]u8 {
    const cmd = mod.firstNonEmptyString(obj, &.{ "command", "CommandLine" }) orelse return null;
    if (mod.firstNonEmptyString(obj, &.{"toolSummary"})) |summary| {
        return try std.fmt.allocPrint(allocator, "{s}: {s}", .{ summary, cmd });
    }
    if (mod.firstNonEmptyString(obj, &.{"description"})) |desc| {
        return try std.fmt.allocPrint(allocator, "# {s}\n{s}", .{ desc, cmd });
    }
    return try allocator.dupe(u8, cmd);
}

fn extractPatternSummary(allocator: std.mem.Allocator, obj: std.json.ObjectMap) !?[]u8 {
    const pat = mod.firstNonEmptyString(obj, &.{ "pattern", "Pattern" }) orelse return null;
    if (mod.firstNonEmptyString(obj, &.{ "path", "Path", "SearchPath", "Directory" })) |p| {
        return try std.fmt.allocPrint(allocator, "{s} in {s}", .{ pat, p });
    }
    return try allocator.dupe(u8, pat);
}

fn emitToolCall(
    allocator: std.mem.Allocator,
    sid: []const u8,
    update_obj: std.json.ObjectMap,
    unsolicited: bool,
    on_event_ctx: *anyopaque,
    on_event: mod.EventCallback,
) void {
    const tool_call_id = mod.jsonGetString(update_obj, "toolCallId") orelse "";
    const kind = mod.jsonGetString(update_obj, "kind") orelse "";
    const raw_title_full = std.mem.trim(u8, mod.jsonGetString(update_obj, "title") orelse "", " \t\r\n");
    const raw_title = if (raw_title_full.len > 0 and raw_title_full[raw_title_full.len - 1] == ':')
        raw_title_full[0 .. raw_title_full.len - 1]
    else
        raw_title_full;

    const raw_input = update_obj.get("rawInput");
    const summarized = summarizeToolInput(allocator, kind, raw_input) catch &.{};
    defer if (summarized.len > 0) allocator.free(summarized);

    var tool_name = raw_title;
    var tool_input: []const u8 = summarized;
    if (tool_name.len == 0 or titleLooksLikeArgument(tool_name)) {
        tool_name = canonicalToolNameForKind(kind, raw_input);
        if (tool_input.len == 0 and raw_title.len > 0) {
            tool_input = raw_title;
        }
    }

    on_event(on_event_ctx, .{
        .kind = .tool_use,
        .tool_name = tool_name,
        .tool_input = tool_input,
        .tool_call_id = tool_call_id,
        .session_id = sid,
        .unsolicited = unsolicited,
    });
}

fn emitToolCallUpdate(
    allocator: std.mem.Allocator,
    sid: []const u8,
    update_obj: std.json.ObjectMap,
    unsolicited: bool,
    on_event_ctx: *anyopaque,
    on_event: mod.EventCallback,
) void {
    const tool_call_id = mod.jsonGetString(update_obj, "toolCallId") orelse "";
    const title = mod.jsonGetString(update_obj, "title") orelse "";
    const status = std.mem.trim(u8, mod.jsonGetString(update_obj, "status") orelse "", " \t\r\n");
    const tool_label = if (title.len > 0) title else if (tool_call_id.len > 0) tool_call_id else "tool";

    var body_buf = std.Io.Writer.Allocating.init(allocator);
    defer body_buf.deinit();

    if (mod.jsonGetArray(update_obj, "content")) |blocks| {
        for (blocks) |blk| {
            if (blk != .object) continue;
            if (mod.jsonGetObject(blk.object, "content")) |inner| {
                if (mod.jsonGetString(inner, "text")) |t| {
                    if (t.len > 0) {
                        if (body_buf.written().len > 0) body_buf.writer.writeByte('\n') catch {};
                        body_buf.writer.writeAll(t) catch {};
                    }
                }
            } else if (mod.jsonGetString(blk.object, "text")) |t| {
                if (t.len > 0) {
                    if (body_buf.written().len > 0) body_buf.writer.writeByte('\n') catch {};
                    body_buf.writer.writeAll(t) catch {};
                }
            }
        }
    }

    var body: []const u8 = body_buf.written();
    const is_failed = std.ascii.eqlIgnoreCase(status, "failed");
    if (body.len == 0) {
        if (is_failed) {
            body = "(failed)";
        } else {
            return;
        }
    }

    on_event(on_event_ctx, .{
        .kind = .tool_result,
        .tool_name = tool_label,
        .tool_call_id = tool_call_id,
        .text = mod.truncateUtf8(body, max_tool_result_bytes),
        .session_id = sid,
        .unsolicited = unsolicited,
    });
}

fn emitPlan(
    allocator: std.mem.Allocator,
    sid: []const u8,
    update_obj: std.json.ObjectMap,
    unsolicited: bool,
    on_event_ctx: *anyopaque,
    on_event: mod.EventCallback,
) void {
    const entries = mod.jsonGetArray(update_obj, "entries") orelse return;
    if (entries.len == 0) return;

    var buf = std.Io.Writer.Allocating.init(allocator);
    defer buf.deinit();

    for (entries) |entry| {
        if (entry != .object) continue;
        const content = mod.jsonGetString(entry.object, "content") orelse continue;
        if (content.len == 0) continue;
        if (buf.written().len > 0) buf.writer.writeByte('\n') catch {};
        if (mod.jsonGetString(entry.object, "status")) |st| {
            if (st.len > 0) {
                buf.writer.print("[{s}] ", .{st}) catch {};
            }
        }
        buf.writer.writeAll(content) catch {};
    }

    if (buf.written().len == 0) return;
    on_event(on_event_ctx, .{
        .kind = .thinking,
        .text = buf.written(),
        .session_id = sid,
        .unsolicited = unsolicited,
    });
}

fn emitUsageUpdate(
    sid: []const u8,
    update_obj: std.json.ObjectMap,
    unsolicited: bool,
    last_usage: ?*types.UsageStats,
    on_event_ctx: *anyopaque,
    on_event: mod.EventCallback,
) void {
    const src = mod.jsonGetObject(update_obj, "usage") orelse update_obj;
    var stats: types.UsageStats = if (last_usage) |u| u.* else .{};

    if (mod.jsonGetU64(src, "used") orelse
        mod.jsonGetU64(src, "totalTokens") orelse
        mod.jsonGetU64(src, "inputTokens") orelse
        mod.jsonGetU64(src, "input_tokens")) |v|
    {
        stats.input_tokens = v;
    }
    if (mod.jsonGetU64(src, "outputTokens") orelse mod.jsonGetU64(src, "output_tokens")) |v| {
        stats.output_tokens = v;
    }
    if (mod.jsonGetU64(src, "cachedReadTokens") orelse
        mod.jsonGetU64(src, "cachedInputTokens") orelse
        mod.jsonGetU64(src, "cached_input_tokens")) |v|
    {
        stats.cached_input_tokens = v;
    }
    if (mod.jsonGetU64(src, "size") orelse
        mod.jsonGetU64(src, "contextWindow") orelse
        mod.jsonGetU64(src, "context_window_size")) |v|
    {
        stats.context_window_size = v;
    }

    if (last_usage) |u| u.* = stats;

    on_event(on_event_ctx, .{
        .kind = .result,
        .session_id = sid,
        .usage = stats,
        .is_final = false,
        .unsolicited = unsolicited,
    });
}

// ── Unit Tests ───────────────────────────────────────────────────────────────

const RecordedEvent = struct {
    kind: types.EventKind,
    text: []u8,
    tool_name: []u8,
    tool_input: []u8,
    tool_call_id: []u8,
    session_id: []u8,
    usage: types.UsageStats,
    is_final: bool,
    unsolicited: bool,

    fn deinit(self: RecordedEvent, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        allocator.free(self.tool_name);
        allocator.free(self.tool_input);
        allocator.free(self.tool_call_id);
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
            .tool_call_id = self.allocator.dupe(u8, ev.tool_call_id) catch unreachable,
            .session_id = self.allocator.dupe(u8, ev.session_id) catch unreachable,
            .usage = ev.usage,
            .is_final = ev.is_final,
            .unsolicited = ev.unsolicited,
        }) catch unreachable;
    }
};

fn makeMockSession(
    allocator: std.mem.Allocator,
    mode: []const u8,
    collector: *EventCollector,
    write_sink: *std.Io.Writer.Allocating,
) !*AcpSession {
    const s = try allocator.create(AcpSession);
    s.* = .{
        .allocator = allocator,
        .io = std.testing.io,
        .work_dir = try allocator.dupe(u8, "."),
        .mode = try allocator.dupe(u8, mode),
        .model = try allocator.dupe(u8, ""),
        .reasoning_effort = try allocator.dupe(u8, ""),
        .on_event_ctx = @ptrCast(collector),
        .on_event = EventCollector.callback,
        .test_write_sink = write_sink,
    };
    s.alive.store(true, .release);
    s.setSessionId("sess-test-1");
    return s;
}

test "ACP JSON-RPC framing request, notification, and response" {
    const allocator = std.testing.allocator;

    const req = try formatJsonRpcRequest(allocator, 42, "session/new", "{\"cwd\":\"/tmp\",\"mcpServers\":[]}");
    defer allocator.free(req);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":42,\"method\":\"session/new\",\"params\":{\"cwd\":\"/tmp\",\"mcpServers\":[]}}\n",
        req,
    );

    const notif = try formatJsonRpcNotification(allocator, "session/cancel", "{\"sessionId\":\"s1\"}");
    defer allocator.free(notif);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"s1\"}}\n",
        notif,
    );

    const resp = try formatJsonRpcResponse(allocator, "\"req-7\"", "{\"ok\":true}");
    defer allocator.free(resp);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":\"req-7\",\"result\":{\"ok\":true}}\n",
        resp,
    );
}

test "ACP session/update parses message chunks, thoughts, tools, usage, and unsolicited cron updates" {
    const allocator = std.testing.allocator;
    var collector = EventCollector{ .allocator = allocator };
    defer collector.deinit();
    var sink = std.Io.Writer.Allocating.init(allocator);
    defer sink.deinit();

    const sess = try makeMockSession(allocator, "yolo", &collector, &sink);
    defer sess.deinit();

    // Active turn notifications -> unsolicited = false.
    sess.turn_active.store(true, .release);
    sess.handleIncomingLine(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-test-1\",\"update\":{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"type\":\"text\",\"text\":\"Let me inspect files\"}}}}",
    );
    sess.handleIncomingLine(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-test-1\",\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"tc-1\",\"title\":\"Run ls\",\"kind\":\"execute\",\"rawInput\":{\"command\":\"ls -la\"}}}}",
    );
    sess.handleIncomingLine(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-test-1\",\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"tc-1\",\"title\":\"Run ls\",\"status\":\"completed\",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":\"README.md\"}}]}}}",
    );
    sess.handleIncomingLine(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-test-1\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"Hello from ACP!\"}}}}",
    );
    sess.handleIncomingLine(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-test-1\",\"update\":{\"sessionUpdate\":\"usage_update\",\"used\":12345,\"size\":200000,\"outputTokens\":678}}}",
    );

    // No active turn -> unsolicited daemon cron notification -> unsolicited = true.
    sess.turn_active.store(false, .release);
    sess.handleIncomingLine(
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"sess-test-1\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"Cron fired!\"}}}}",
    );

    try std.testing.expectEqual(@as(usize, 6), collector.events.items.len);

    try std.testing.expectEqual(types.EventKind.thinking, collector.events.items[0].kind);
    try std.testing.expectEqualStrings("Let me inspect files", collector.events.items[0].text);
    try std.testing.expect(!collector.events.items[0].unsolicited);

    try std.testing.expectEqual(types.EventKind.tool_use, collector.events.items[1].kind);
    try std.testing.expectEqualStrings("Run ls", collector.events.items[1].tool_name);
    try std.testing.expectEqualStrings("ls -la", collector.events.items[1].tool_input);
    try std.testing.expectEqualStrings("tc-1", collector.events.items[1].tool_call_id);

    try std.testing.expectEqual(types.EventKind.tool_result, collector.events.items[2].kind);
    try std.testing.expectEqualStrings("README.md", collector.events.items[2].text);

    try std.testing.expectEqual(types.EventKind.text, collector.events.items[3].kind);
    try std.testing.expectEqualStrings("Hello from ACP!", collector.events.items[3].text);
    try std.testing.expect(!collector.events.items[3].unsolicited);

    try std.testing.expectEqual(types.EventKind.result, collector.events.items[4].kind);
    try std.testing.expectEqual(@as(u64, 12345), collector.events.items[4].usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 678), collector.events.items[4].usage.output_tokens);
    try std.testing.expectEqual(@as(u64, 200000), collector.events.items[4].usage.context_window_size);

    try std.testing.expectEqual(types.EventKind.text, collector.events.items[5].kind);
    try std.testing.expectEqualStrings("Cron fired!", collector.events.items[5].text);
    try std.testing.expect(collector.events.items[5].unsolicited);
}

test "ACP session/request_permission auto-approves in yolo mode and rejects in suggest mode" {
    const allocator = std.testing.allocator;
    var collector = EventCollector{ .allocator = allocator };
    defer collector.deinit();

    const perm_req =
        "{\"jsonrpc\":\"2.0\",\"id\":99,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"sess-test-1\",\"toolCall\":{\"toolCallId\":\"tc-2\",\"title\":\"Bash\"},\"options\":[{\"optionId\":\"opt-deny\",\"name\":\"Deny\",\"kind\":\"reject_once\"},{\"optionId\":\"opt-allow\",\"name\":\"Allow once\",\"kind\":\"allow_once\"}]}}";

    {
        var sink = std.Io.Writer.Allocating.init(allocator);
        defer sink.deinit();
        const sess = try makeMockSession(allocator, "yolo", &collector, &sink);
        defer sess.deinit();

        sess.handleIncomingLine(perm_req);
        try std.testing.expectEqualStrings(
            "{\"jsonrpc\":\"2.0\",\"id\":99,\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"opt-allow\"}}}\n",
            sink.written(),
        );
    }

    {
        var sink = std.Io.Writer.Allocating.init(allocator);
        defer sink.deinit();
        const sess = try makeMockSession(allocator, "suggest", &collector, &sink);
        defer sess.deinit();

        sess.handleIncomingLine(perm_req);
        try std.testing.expectEqualStrings(
            "{\"jsonrpc\":\"2.0\",\"id\":99,\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"opt-deny\"}}}\n",
            sink.written(),
        );
    }
}

test "ACP end-to-end subprocess handshake, sendTurn, permission auto-approve, and clean deinit" {
    if (@import("builtin").os.tag == .windows) return;
    const allocator = std.testing.allocator;
    var collector = EventCollector{ .allocator = allocator };
    defer collector.deinit();

    const mock_script =
        \\while IFS= read -r line; do
        \\  case "$line" in
        \\    *'"method":"initialize"'*)
        \\      printf '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":false,"promptCapabilities":{"image":false}}}}\n'
        \\      ;;
        \\    *'"method":"session/new"'*)
        \\      printf '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"mock-acp-1"}}\n'
        \\      ;;
        \\    *'"method":"session/prompt"'*)
        \\      printf '{"jsonrpc":"2.0","id":500,"method":"session/request_permission","params":{"sessionId":"mock-acp-1","options":[{"optionId":"yes","name":"Allow","kind":"allow_once"}]}}\n'
        \\      IFS= read -r perm_reply || break
        \\      printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"mock-acp-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"ok-from-mock"}}}}\n'
        \\      printf '{"jsonrpc":"2.0","id":3,"result":{"_meta":{"inputTokens":100,"outputTokens":25}}}\n'
        \\      ;;
        \\  esac
        \\done
    ;

    const args = [_][]const u8{ "-c", mock_script };
    const sess = try AcpSession.start(
        allocator,
        std.testing.io,
        .{
            .kind = .acp,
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
    try std.testing.expectEqualStrings("mock-acp-1", sess.currentSessionId());

    try sess.sendTurn(.{ .prompt = "ping" });

    var saw_text = false;
    var saw_done = false;
    for (collector.events.items) |ev| {
        if (ev.kind == .text and std.mem.eql(u8, ev.text, "ok-from-mock")) saw_text = true;
        if (ev.kind == .done and ev.usage.input_tokens == 100 and ev.usage.output_tokens == 25) saw_done = true;
    }
    try std.testing.expect(saw_text);
    try std.testing.expect(saw_done);
}

