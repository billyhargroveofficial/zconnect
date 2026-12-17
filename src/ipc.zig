const std = @import("std");
pub const types = @import("types.zig");

pub const max_body_bytes: usize = 16 * 1024 * 1024;

pub const SendRequest = struct {
    project: []const u8 = "",
    session_key: []const u8 = "",
    message: []const u8 = "",
    images: []const []const u8 = &.{},
};

pub const CronAddRequest = struct {
    project: []const u8 = "",
    session_key: []const u8 = "",
    cron_expr: []const u8 = "",
    prompt: []const u8 = "",
    exec: []const u8 = "",
    description: []const u8 = "",
    silent: ?bool = null,
};

pub const CronRunRequest = struct {
    id: []const u8 = "",
};

pub const Response = struct {
    status_code: u16 = 200,
    body: []const u8 = "{}",
    owned: bool = false,
};

pub const ClientResponse = struct {
    status_code: u16,
    body: []u8,

    pub fn deinit(self: *ClientResponse, allocator: std.mem.Allocator) void {
        allocator.free(self.body);
        self.body = &.{};
    }
};

pub const Handler = struct {
    userdata: ?*anyopaque = null,
    onStatus: ?*const fn (userdata: ?*anyopaque, allocator: std.mem.Allocator) anyerror!Response = null,
    onSend: ?*const fn (userdata: ?*anyopaque, allocator: std.mem.Allocator, req: SendRequest) anyerror!Response = null,
    onCronList: ?*const fn (userdata: ?*anyopaque, allocator: std.mem.Allocator, project_filter: ?[]const u8) anyerror!Response = null,
    onCronAdd: ?*const fn (userdata: ?*anyopaque, allocator: std.mem.Allocator, req: CronAddRequest) anyerror!Response = null,
    onCronRun: ?*const fn (userdata: ?*anyopaque, allocator: std.mem.Allocator, id: []const u8) anyerror!Response = null,
    onCronDelete: ?*const fn (userdata: ?*anyopaque, allocator: std.mem.Allocator, id: []const u8) anyerror!Response = null,
};

pub fn socketPath(allocator: std.mem.Allocator, data_dir: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ data_dir, "run", "api.sock" });
}

pub const Server = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    sock_path: []u8,
    net_server: std.Io.net.Server,
    handler: Handler,
    stopping: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        sock_path: []const u8,
        handler: Handler,
    ) !Server {
        if (std.fs.path.dirname(sock_path)) |parent| {
            if (parent.len > 0) {
                try std.Io.Dir.cwd().createDirPath(io, parent);
            }
        }

        // Remove stale socket file if present.
        std.Io.Dir.cwd().deleteFile(io, sock_path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };

        const addr = try std.Io.net.UnixAddress.init(sock_path);
        const net_server = try addr.listen(io, .{});

        const path_copy = try allocator.dupe(u8, sock_path);
        return .{
            .allocator = allocator,
            .io = io,
            .sock_path = path_copy,
            .net_server = net_server,
            .handler = handler,
        };
    }

    pub fn start(self: *Server) !void {
        if (self.thread != null) return;
        self.stopping.store(false, .release);
        self.thread = try std.Thread.spawn(.{}, serveLoop, .{self});
    }

    pub fn stop(self: *Server) void {
        if (self.thread) |t| {
            self.stopping.store(true, .release);
            // Connect once to unblock accept() cleanly without closing fd mid-syscall.
            if (std.Io.net.UnixAddress.init(self.sock_path)) |addr| {
                if (addr.connect(self.io)) |stream| {
                    stream.close(self.io);
                } else |_| {}
            } else |_| {}
            t.join();
            self.thread = null;
        }
        self.net_server.deinit(self.io);
        std.Io.Dir.cwd().deleteFile(self.io, self.sock_path) catch {};
        self.allocator.free(self.sock_path);
    }

    fn serveLoop(self: *Server) void {
        while (!self.stopping.load(.acquire)) {
            var stream = self.net_server.accept(self.io) catch break;
            if (self.stopping.load(.acquire)) {
                stream.close(self.io);
                break;
            }
            self.handleConnection(&stream) catch {};
            stream.close(self.io);
        }
    }

    fn handleConnection(self: *Server, stream: *std.Io.net.Stream) !void {
        var read_buf: [8192]u8 = undefined;
        var s_reader = stream.reader(self.io, &read_buf);
        const r = &s_reader.interface;

        var write_buf: [4096]u8 = undefined;
        var s_writer = stream.writer(self.io, &write_buf);
        const w = &s_writer.interface;

        const req_line_raw = (r.takeDelimiter('\n') catch return) orelse return;
        const req_line = std.mem.trimEnd(u8, req_line_raw, "\r");
        if (req_line.len == 0) return;

        var parts = std.mem.tokenizeScalar(u8, req_line, ' ');
        const method = parts.next() orelse {
            try writeHttpResponse(w, 400, "{\"error\":\"bad request\"}");
            return;
        };
        const target = parts.next() orelse {
            try writeHttpResponse(w, 400, "{\"error\":\"bad request\"}");
            return;
        };

        const method_copy = try self.allocator.dupe(u8, method);
        defer self.allocator.free(method_copy);
        const target_copy = try self.allocator.dupe(u8, target);
        defer self.allocator.free(target_copy);

        var content_length: usize = 0;
        while (true) {
            const line_raw = (try r.takeDelimiter('\n')) orelse break;
            const line = std.mem.trimEnd(u8, line_raw, "\r");
            if (line.len == 0) break;

            if (std.mem.indexOfScalar(u8, line, ':')) |colon| {
                const name = std.mem.trim(u8, line[0..colon], " \t");
                const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
                if (std.ascii.eqlIgnoreCase(name, "Content-Length")) {
                    content_length = std.fmt.parseInt(usize, val, 10) catch {
                        try writeHttpResponse(w, 400, "{\"error\":\"invalid content-length\"}");
                        return;
                    };
                }
            }
        }

        if (content_length > max_body_bytes) {
            try writeHttpResponse(w, 413, "{\"error\":\"payload too large\"}");
            return;
        }

        var body: []u8 = &.{};
        defer if (body.len > 0) self.allocator.free(body);
        if (content_length > 0) {
            body = try self.allocator.alloc(u8, content_length);
            try r.readSliceAll(body);
        }

        const resp = self.dispatch(method_copy, target_copy, body) catch |err| {
            var err_buf: [256]u8 = undefined;
            const err_json = std.fmt.bufPrint(&err_buf, "{{\"error\":\"{s}\"}}", .{@errorName(err)}) catch "{\"error\":\"internal\"}";
            try writeHttpResponse(w, 500, err_json);
            return;
        };
        defer if (resp.owned and resp.body.len > 0) self.allocator.free(resp.body);

        try writeHttpResponse(w, resp.status_code, resp.body);
    }

    fn dispatch(self: *Server, method: []const u8, target: []const u8, body: []const u8) !Response {
        var path = target;
        var query: []const u8 = "";
        if (std.mem.indexOfScalar(u8, target, '?')) |q_idx| {
            path = target[0..q_idx];
            query = target[q_idx + 1 ..];
        }

        if (std.mem.eql(u8, path, "/api/v1/status")) {
            if (!std.mem.eql(u8, method, "GET")) {
                return .{ .status_code = 405, .body = "{\"error\":\"method not allowed\"}" };
            }
            if (self.handler.onStatus) |cb| {
                return cb(self.handler.userdata, self.allocator);
            }
            return .{ .status_code = 200, .body = "{\"status\":\"ok\"}" };
        }

        if (std.mem.eql(u8, path, "/api/v1/send")) {
            if (!std.mem.eql(u8, method, "POST")) {
                return .{ .status_code = 405, .body = "{\"error\":\"method not allowed\"}" };
            }
            const cb = self.handler.onSend orelse return .{ .status_code = 501, .body = "{\"error\":\"not implemented\"}" };
            var parsed = std.json.parseFromSlice(SendRequest, self.allocator, body, .{
                .ignore_unknown_fields = true,
            }) catch {
                return .{ .status_code = 400, .body = "{\"error\":\"invalid json\"}" };
            };
            defer parsed.deinit();
            return cb(self.handler.userdata, self.allocator, parsed.value);
        }

        if (std.mem.eql(u8, path, "/api/v1/cron")) {
            if (std.mem.eql(u8, method, "GET")) {
                const cb = self.handler.onCronList orelse return .{ .status_code = 501, .body = "{\"error\":\"not implemented\"}" };
                const project_filter = try extractQueryParam(self.allocator, query, "project");
                defer if (project_filter) |p| self.allocator.free(p);
                return cb(self.handler.userdata, self.allocator, project_filter);
            } else if (std.mem.eql(u8, method, "POST")) {
                const cb = self.handler.onCronAdd orelse return .{ .status_code = 501, .body = "{\"error\":\"not implemented\"}" };
                var parsed = std.json.parseFromSlice(CronAddRequest, self.allocator, body, .{
                    .ignore_unknown_fields = true,
                }) catch {
                    return .{ .status_code = 400, .body = "{\"error\":\"invalid json\"}" };
                };
                defer parsed.deinit();
                return cb(self.handler.userdata, self.allocator, parsed.value);
            } else if (std.mem.eql(u8, method, "DELETE")) {
                const cb = self.handler.onCronDelete orelse return .{ .status_code = 501, .body = "{\"error\":\"not implemented\"}" };
                const id_q = try extractQueryParam(self.allocator, query, "id");
                defer if (id_q) |id| self.allocator.free(id);
                if (id_q) |id| {
                    if (id.len > 0) return cb(self.handler.userdata, self.allocator, id);
                }
                if (body.len > 0) {
                    var parsed = std.json.parseFromSlice(CronRunRequest, self.allocator, body, .{
                        .ignore_unknown_fields = true,
                    }) catch {
                        return .{ .status_code = 400, .body = "{\"error\":\"id is required\"}" };
                    };
                    defer parsed.deinit();
                    if (parsed.value.id.len > 0) return cb(self.handler.userdata, self.allocator, parsed.value.id);
                }
                return .{ .status_code = 400, .body = "{\"error\":\"id is required\"}" };
            }
            return .{ .status_code = 405, .body = "{\"error\":\"method not allowed\"}" };
        }

        if (std.mem.eql(u8, path, "/api/v1/cron/run")) {
            if (!std.mem.eql(u8, method, "POST")) {
                return .{ .status_code = 405, .body = "{\"error\":\"method not allowed\"}" };
            }
            const cb = self.handler.onCronRun orelse return .{ .status_code = 501, .body = "{\"error\":\"not implemented\"}" };
            var parsed = std.json.parseFromSlice(CronRunRequest, self.allocator, body, .{
                .ignore_unknown_fields = true,
            }) catch {
                return .{ .status_code = 400, .body = "{\"error\":\"invalid json\"}" };
            };
            defer parsed.deinit();
            if (parsed.value.id.len == 0) {
                return .{ .status_code = 400, .body = "{\"error\":\"id is required\"}" };
            }
            return cb(self.handler.userdata, self.allocator, parsed.value.id);
        }

        return .{ .status_code = 404, .body = "{\"error\":\"not found\"}" };
    }
};

fn reasonPhrase(code: u16) []const u8 {
    return switch (code) {
        200 => "OK",
        201 => "Created",
        202 => "Accepted",
        400 => "Bad Request",
        404 => "Not Found",
        405 => "Method Not Allowed",
        413 => "Payload Too Large",
        500 => "Internal Server Error",
        501 => "Not Implemented",
        else => "OK",
    };
}

fn writeHttpResponse(w: *std.Io.Writer, status_code: u16, body: []const u8) !void {
    try w.print(
        "HTTP/1.1 {d} {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ status_code, reasonPhrase(status_code), body.len },
    );
    if (body.len > 0) {
        try w.writeAll(body);
    }
    try w.flush();
}

fn extractQueryParam(allocator: std.mem.Allocator, query: []const u8, name: []const u8) !?[]u8 {
    if (query.len == 0) return null;
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=');
        const raw_k = if (eq) |i| pair[0..i] else pair;
        const raw_v = if (eq) |i| pair[i + 1 ..] else "";
        if (std.mem.eql(u8, raw_k, name)) {
            return try urlDecodeAlloc(allocator, raw_v);
        }
    }
    return null;
}

fn urlDecodeAlloc(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var i: usize = 0;
    while (i < input.len) {
        const c = input[i];
        if (c == '%' and i + 2 < input.len) {
            if (std.fmt.parseInt(u8, input[i + 1 .. i + 3], 16)) |byte| {
                try out.append(allocator, byte);
                i += 3;
                continue;
            } else |_| {}
        } else if (c == '+') {
            try out.append(allocator, ' ');
            i += 1;
            continue;
        }
        try out.append(allocator, c);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn urlEncodeAppend(allocator: std.mem.Allocator, out: *std.ArrayList(u8), input: []const u8) !void {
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

fn clientRequest(
    allocator: std.mem.Allocator,
    io: std.Io,
    sock_path: []const u8,
    method: []const u8,
    target: []const u8,
    body: []const u8,
) !ClientResponse {
    const addr = try std.Io.net.UnixAddress.init(sock_path);
    const stream = try addr.connect(io);
    defer stream.close(io);

    var write_buf: [4096]u8 = undefined;
    var s_writer = stream.writer(io, &write_buf);
    const w = &s_writer.interface;

    if (body.len > 0) {
        try w.print(
            "{s} {s} HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
            .{ method, target, body.len },
        );
        try w.writeAll(body);
    } else {
        try w.print(
            "{s} {s} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
            .{ method, target },
        );
    }
    try w.flush();

    var read_buf: [8192]u8 = undefined;
    var s_reader = stream.reader(io, &read_buf);
    const r = &s_reader.interface;

    const status_line_raw = (try r.takeDelimiter('\n')) orelse return error.UnexpectedEof;
    const status_line = std.mem.trimEnd(u8, status_line_raw, "\r");
    var sit = std.mem.tokenizeScalar(u8, status_line, ' ');
    _ = sit.next() orelse return error.InvalidHttpResponse;
    const code_str = sit.next() orelse return error.InvalidHttpResponse;
    const status_code = std.fmt.parseInt(u16, code_str, 10) catch return error.InvalidHttpResponse;

    var content_length: ?usize = null;
    while (true) {
        const line_raw = (try r.takeDelimiter('\n')) orelse break;
        const line = std.mem.trimEnd(u8, line_raw, "\r");
        if (line.len == 0) break;

        if (std.mem.indexOfScalar(u8, line, ':')) |colon| {
            const name = std.mem.trim(u8, line[0..colon], " \t");
            const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "Content-Length")) {
                content_length = std.fmt.parseInt(usize, val, 10) catch return error.InvalidHttpResponse;
            }
        }
    }

    const resp_body: []u8 = if (content_length) |clen| blk: {
        if (clen > max_body_bytes) return error.ResponseTooLarge;
        const buf = try allocator.alloc(u8, clen);
        errdefer allocator.free(buf);
        if (clen > 0) try r.readSliceAll(buf);
        break :blk buf;
    } else try r.allocRemaining(allocator, .limited(max_body_bytes));

    return .{
        .status_code = status_code,
        .body = resp_body,
    };
}

fn jsonStringifyAlloc(allocator: std.mem.Allocator, value: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var jw: std.json.Stringify = .{
        .writer = &out.writer,
        .options = .{ .whitespace = .minified },
    };
    try jw.write(value);
    return out.toOwnedSlice();
}

pub fn clientStatus(allocator: std.mem.Allocator, io: std.Io, sock_path: []const u8) !ClientResponse {
    return clientRequest(allocator, io, sock_path, "GET", "/api/v1/status", "");
}

pub fn clientSend(
    allocator: std.mem.Allocator,
    io: std.Io,
    sock_path: []const u8,
    req: SendRequest,
) !ClientResponse {
    const payload = try jsonStringifyAlloc(allocator, req);
    defer allocator.free(payload);
    return clientRequest(allocator, io, sock_path, "POST", "/api/v1/send", payload);
}

pub fn clientCronList(allocator: std.mem.Allocator, io: std.Io, sock_path: []const u8) !ClientResponse {
    return clientRequest(allocator, io, sock_path, "GET", "/api/v1/cron", "");
}

pub fn clientCronAdd(
    allocator: std.mem.Allocator,
    io: std.Io,
    sock_path: []const u8,
    req: CronAddRequest,
) !ClientResponse {
    const payload = try jsonStringifyAlloc(allocator, req);
    defer allocator.free(payload);
    return clientRequest(allocator, io, sock_path, "POST", "/api/v1/cron", payload);
}

pub fn clientCronRun(
    allocator: std.mem.Allocator,
    io: std.Io,
    sock_path: []const u8,
    id: []const u8,
) !ClientResponse {
    const req: CronRunRequest = .{ .id = id };
    const payload = try jsonStringifyAlloc(allocator, req);
    defer allocator.free(payload);
    return clientRequest(allocator, io, sock_path, "POST", "/api/v1/cron/run", payload);
}

pub fn clientCronDelete(
    allocator: std.mem.Allocator,
    io: std.Io,
    sock_path: []const u8,
    id: []const u8,
) !ClientResponse {
    var target: std.ArrayList(u8) = .empty;
    defer target.deinit(allocator);
    try target.appendSlice(allocator, "/api/v1/cron?id=");
    try urlEncodeAppend(allocator, &target, id);
    return clientRequest(allocator, io, sock_path, "DELETE", target.items, "");
}

test "Unix socket IPC server and client full roundtrip" {
    const TestState = struct {
        send_count: usize = 0,
        last_project: [64]u8 = undefined,
        last_project_len: usize = 0,
        last_message: [128]u8 = undefined,
        last_message_len: usize = 0,
        last_run_id: [32]u8 = undefined,
        last_run_id_len: usize = 0,
        last_del_id: [32]u8 = undefined,
        last_del_id_len: usize = 0,
        mutex: std.Io.Mutex = .init,
        io: std.Io,

        fn onStatus(ud: ?*anyopaque, allocator: std.mem.Allocator) !Response {
            _ = ud;
            const body = try allocator.dupe(u8, "{\"status\":\"running\",\"projects\":1}");
            return .{ .status_code = 200, .body = body, .owned = true };
        }

        fn onSend(ud: ?*anyopaque, allocator: std.mem.Allocator, req: SendRequest) !Response {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.send_count += 1;
            const plen = @min(req.project.len, self.last_project.len);
            @memcpy(self.last_project[0..plen], req.project[0..plen]);
            self.last_project_len = plen;
            const mlen = @min(req.message.len, self.last_message.len);
            @memcpy(self.last_message[0..mlen], req.message[0..mlen]);
            self.last_message_len = mlen;

            const body = try std.fmt.allocPrint(allocator, "{{\"ok\":true,\"images\":{d}}}", .{req.images.len});
            return .{ .status_code = 200, .body = body, .owned = true };
        }

        fn onCronList(ud: ?*anyopaque, allocator: std.mem.Allocator, project_filter: ?[]const u8) !Response {
            _ = ud;
            _ = project_filter;
            const body = try allocator.dupe(u8, "[{\"id\":\"abcd1234\",\"project\":\"alpha\"}]");
            return .{ .status_code = 200, .body = body, .owned = true };
        }

        fn onCronAdd(ud: ?*anyopaque, allocator: std.mem.Allocator, req: CronAddRequest) !Response {
            _ = ud;
            const body = try std.fmt.allocPrint(allocator, "{{\"id\":\"new12345\",\"cron_expr\":\"{s}\"}}", .{req.cron_expr});
            return .{ .status_code = 201, .body = body, .owned = true };
        }

        fn onCronRun(ud: ?*anyopaque, allocator: std.mem.Allocator, id: []const u8) !Response {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const len = @min(id.len, self.last_run_id.len);
            @memcpy(self.last_run_id[0..len], id[0..len]);
            self.last_run_id_len = len;
            const body = try std.fmt.allocPrint(allocator, "{{\"id\":\"{s}\",\"status\":\"triggered\"}}", .{id});
            return .{ .status_code = 202, .body = body, .owned = true };
        }

        fn onCronDelete(ud: ?*anyopaque, allocator: std.mem.Allocator, id: []const u8) !Response {
            const self: *@This() = @ptrCast(@alignCast(ud.?));
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const len = @min(id.len, self.last_del_id.len);
            @memcpy(self.last_del_id[0..len], id[0..len]);
            self.last_del_id_len = len;
            const body = try std.fmt.allocPrint(allocator, "{{\"deleted\":\"{s}\"}}", .{id});
            return .{ .status_code = 200, .body = body, .owned = true };
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const abs_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(abs_dir);

    const sock = try socketPath(std.testing.allocator, abs_dir);
    defer std.testing.allocator.free(sock);

    // Pre-create a stale socket file to verify startup unlink works cleanly.
    try tmp.dir.createDirPath(std.testing.io, "run");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "run/api.sock", .data = "stale" });

    var state: TestState = .{ .io = std.testing.io };
    var server = try Server.init(std.testing.allocator, std.testing.io, sock, .{
        .userdata = &state,
        .onStatus = TestState.onStatus,
        .onSend = TestState.onSend,
        .onCronList = TestState.onCronList,
        .onCronAdd = TestState.onCronAdd,
        .onCronRun = TestState.onCronRun,
        .onCronDelete = TestState.onCronDelete,
    });
    try server.start();
    defer server.stop();

    // 1. GET /api/v1/status
    var status_resp = try clientStatus(std.testing.allocator, std.testing.io, sock);
    defer status_resp.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 200), status_resp.status_code);
    try std.testing.expectEqualStrings("{\"status\":\"running\",\"projects\":1}", status_resp.body);

    // 2. POST /api/v1/send
    const imgs = [_][]const u8{"/tmp/a.png"};
    var send_resp = try clientSend(std.testing.allocator, std.testing.io, sock, .{
        .project = "alpha",
        .session_key = "telegram:1:2",
        .message = "hello world",
        .images = &imgs,
    });
    defer send_resp.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 200), send_resp.status_code);
    try std.testing.expectEqualStrings("{\"ok\":true,\"images\":1}", send_resp.body);
    try std.testing.expectEqualStrings("alpha", state.last_project[0..state.last_project_len]);
    try std.testing.expectEqualStrings("hello world", state.last_message[0..state.last_message_len]);

    // 3. GET /api/v1/cron
    var list_resp = try clientCronList(std.testing.allocator, std.testing.io, sock);
    defer list_resp.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 200), list_resp.status_code);
    try std.testing.expect(std.mem.indexOf(u8, list_resp.body, "abcd1234") != null);

    // 4. POST /api/v1/cron
    var add_resp = try clientCronAdd(std.testing.allocator, std.testing.io, sock, .{
        .project = "alpha",
        .session_key = "telegram:1:2",
        .cron_expr = "*/15 * * * *",
        .prompt = "ping",
    });
    defer add_resp.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 201), add_resp.status_code);
    try std.testing.expect(std.mem.indexOf(u8, add_resp.body, "new12345") != null);

    // 5. POST /api/v1/cron/run
    var run_resp = try clientCronRun(std.testing.allocator, std.testing.io, sock, "abcd1234");
    defer run_resp.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 202), run_resp.status_code);
    try std.testing.expectEqualStrings("abcd1234", state.last_run_id[0..state.last_run_id_len]);

    // 6. DELETE /api/v1/cron?id=abcd1234
    var del_resp = try clientCronDelete(std.testing.allocator, std.testing.io, sock, "abcd1234");
    defer del_resp.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u16, 200), del_resp.status_code);
    try std.testing.expectEqualStrings("abcd1234", state.last_del_id[0..state.last_del_id_len]);
}
