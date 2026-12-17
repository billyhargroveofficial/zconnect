const std = @import("std");
const builtin = @import("builtin");
const zconnect = @import("zconnect");

pub const version = "0.1.0";

var shutdown_requested = std.atomic.Value(bool).init(false);

fn handleTerminationSignal(sig: std.posix.SIG) callconv(.c) void {
    _ = sig;
    shutdown_requested.store(true, .release);
}

fn installSignalHandlers() void {
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return;
    const sa: std.posix.Sigaction = .{
        .handler = .{ .handler = handleTerminationSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &sa, null);
    std.posix.sigaction(.TERM, &sa, null);
}

pub const CliError = error{
    MissingArgument,
    UnknownCommand,
    UnknownFlag,
    InvalidArguments,
    OutOfMemory,
};

pub const CronCommand = union(enum) {
    list: struct {
        data_dir: []const u8 = "",
        project: []const u8 = "",
    },
    add: struct {
        data_dir: []const u8 = "",
        project: []const u8 = "",
        session_key: []const u8 = "",
        cron_expr: []const u8 = "",
        description: []const u8 = "",
        prompt: []const u8 = "",
        exec: []const u8 = "",
        silent: bool = false,
    },
    run: struct {
        data_dir: []const u8 = "",
        id: []const u8 = "",
    },
    del: struct {
        data_dir: []const u8 = "",
        id: []const u8 = "",
    },
    enable: struct {
        data_dir: []const u8 = "",
        id: []const u8 = "",
    },
    disable: struct {
        data_dir: []const u8 = "",
        id: []const u8 = "",
    },
};

pub const SendCommand = struct {
    data_dir: []const u8 = "",
    project: []const u8 = "",
    session_key: []const u8 = "",
    message: []const u8 = "",
    read_stdin: bool = false,
    images: [][]const u8 = &.{},
};

pub const ParsedCli = union(enum) {
    daemon: struct {
        config_path: []const u8 = "",
        data_dir: []const u8 = "",
    },
    send: SendCommand,
    cron: CronCommand,
    status: struct {
        data_dir: []const u8 = "",
    },
    show_version,
    show_help,

    pub fn deinit(self: *ParsedCli, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .send => |*s| {
                if (s.images.len > 0) allocator.free(s.images);
                s.images = &.{};
            },
            else => {},
        }
    }
};

fn nextArg(argv: []const []const u8, idx: *usize) CliError![]const u8 {
    if (idx.* + 1 >= argv.len) return error.MissingArgument;
    idx.* += 1;
    return argv[idx.*];
}

/// Parses CLI arguments (excluding `argv[0]` binary name).
pub fn parseCliArgs(allocator: std.mem.Allocator, argv: []const []const u8) CliError!ParsedCli {
    if (argv.len == 0) {
        return .{ .daemon = .{} };
    }

    const first = argv[0];
    if (std.mem.eql(u8, first, "--help") or std.mem.eql(u8, first, "-h") or std.mem.eql(u8, first, "help")) {
        return .show_help;
    }
    if (std.mem.eql(u8, first, "--version") or std.mem.eql(u8, first, "-v") or std.mem.eql(u8, first, "version")) {
        return .show_version;
    }

    if (std.mem.eql(u8, first, "status")) {
        return parseStatusArgs(argv[1..]);
    }
    if (std.mem.eql(u8, first, "send")) {
        return parseSendArgs(allocator, argv[1..]);
    }
    if (std.mem.eql(u8, first, "cron")) {
        return parseCronArgs(argv[1..]);
    }

    // Default daemon mode (`zconnect --config <path>` / `zconnect -c <path>`)
    var config_path: []const u8 = "";
    var data_dir: []const u8 = "";
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--config") or std.mem.eql(u8, arg, "-c")) {
            config_path = try nextArg(argv, &i);
        } else if (std.mem.eql(u8, arg, "--data-dir") or std.mem.eql(u8, arg, "-d")) {
            data_dir = try nextArg(argv, &i);
        } else if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            return .show_help;
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-v")) {
            return .show_version;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownFlag;
        } else {
            return error.UnknownCommand;
        }
    }

    return .{ .daemon = .{
        .config_path = config_path,
        .data_dir = data_dir,
    } };
}

fn parseStatusArgs(argv: []const []const u8) CliError!ParsedCli {
    var data_dir: []const u8 = "";
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--data-dir")) {
            data_dir = try nextArg(argv, &i);
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            return .show_help;
        } else {
            return error.UnknownFlag;
        }
    }
    return .{ .status = .{ .data_dir = data_dir } };
}

fn parseSendArgs(allocator: std.mem.Allocator, argv: []const []const u8) CliError!ParsedCli {
    var cmd: SendCommand = .{};
    var imgs: std.ArrayList([]const u8) = .empty;
    errdefer imgs.deinit(allocator);

    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--data-dir")) {
            cmd.data_dir = try nextArg(argv, &i);
        } else if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--project")) {
            cmd.project = try nextArg(argv, &i);
        } else if (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "--session") or std.mem.eql(u8, arg, "--session-key")) {
            cmd.session_key = try nextArg(argv, &i);
        } else if (std.mem.eql(u8, arg, "-m") or std.mem.eql(u8, arg, "--message")) {
            cmd.message = try nextArg(argv, &i);
        } else if (std.mem.eql(u8, arg, "--stdin")) {
            cmd.read_stdin = true;
        } else if (std.mem.eql(u8, arg, "-i") or std.mem.eql(u8, arg, "--image")) {
            try imgs.append(allocator, try nextArg(argv, &i));
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            imgs.deinit(allocator);
            return .show_help;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return error.UnknownFlag;
        } else if (cmd.message.len == 0) {
            cmd.message = arg;
        } else {
            return error.InvalidArguments;
        }
    }

    cmd.images = try imgs.toOwnedSlice(allocator);
    return .{ .send = cmd };
}

fn parseCronArgs(argv: []const []const u8) CliError!ParsedCli {
    var pre_data_dir: []const u8 = "";
    var idx: usize = 0;

    // Allow optional `-d/--data-dir` before the cron subcommand
    while (idx < argv.len) {
        const arg = argv[idx];
        if (std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--data-dir")) {
            pre_data_dir = try nextArg(argv, &idx);
            idx += 1;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            return .show_help;
        } else {
            break;
        }
    }

    if (idx >= argv.len) return error.MissingArgument;
    const sub = argv[idx];
    const rest = argv[idx + 1 ..];

    if (std.mem.eql(u8, sub, "list") or std.mem.eql(u8, sub, "ls")) {
        var data_dir = pre_data_dir;
        var project: []const u8 = "";
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const a = rest[i];
            if (std.mem.eql(u8, a, "-d") or std.mem.eql(u8, a, "--data-dir")) {
                data_dir = try nextArg(rest, &i);
            } else if (std.mem.eql(u8, a, "-p") or std.mem.eql(u8, a, "--project")) {
                project = try nextArg(rest, &i);
            } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
                return .show_help;
            } else {
                return error.UnknownFlag;
            }
        }
        return .{ .cron = .{ .list = .{ .data_dir = data_dir, .project = project } } };
    }

    if (std.mem.eql(u8, sub, "add")) {
        var data_dir = pre_data_dir;
        var project: []const u8 = "";
        var session_key: []const u8 = "";
        var cron_expr: []const u8 = "";
        var description: []const u8 = "";
        var prompt: []const u8 = "";
        var exec_cmd: []const u8 = "";
        var silent = false;

        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const a = rest[i];
            if (std.mem.eql(u8, a, "--data-dir")) {
                data_dir = try nextArg(rest, &i);
            } else if (std.mem.eql(u8, a, "-p") or std.mem.eql(u8, a, "--project")) {
                project = try nextArg(rest, &i);
            } else if (std.mem.eql(u8, a, "-s") or std.mem.eql(u8, a, "--session") or std.mem.eql(u8, a, "--session-key")) {
                session_key = try nextArg(rest, &i);
            } else if (std.mem.eql(u8, a, "-c") or std.mem.eql(u8, a, "--cron") or std.mem.eql(u8, a, "--expr")) {
                cron_expr = try nextArg(rest, &i);
            } else if (std.mem.eql(u8, a, "-d") or std.mem.eql(u8, a, "--desc") or std.mem.eql(u8, a, "--description")) {
                description = try nextArg(rest, &i);
            } else if (std.mem.eql(u8, a, "--prompt")) {
                prompt = try nextArg(rest, &i);
            } else if (std.mem.eql(u8, a, "--exec")) {
                exec_cmd = try nextArg(rest, &i);
            } else if (std.mem.eql(u8, a, "--silent")) {
                silent = true;
            } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
                return .show_help;
            } else {
                return error.UnknownFlag;
            }
        }
        return .{ .cron = .{ .add = .{
            .data_dir = data_dir,
            .project = project,
            .session_key = session_key,
            .cron_expr = cron_expr,
            .description = description,
            .prompt = prompt,
            .exec = exec_cmd,
            .silent = silent,
        } } };
    }

    if (std.mem.eql(u8, sub, "run") or
        std.mem.eql(u8, sub, "del") or
        std.mem.eql(u8, sub, "delete") or
        std.mem.eql(u8, sub, "rm") or
        std.mem.eql(u8, sub, "enable") or
        std.mem.eql(u8, sub, "disable"))
    {
        var data_dir = pre_data_dir;
        var id: []const u8 = "";
        var i: usize = 0;
        while (i < rest.len) : (i += 1) {
            const a = rest[i];
            if (std.mem.eql(u8, a, "-d") or std.mem.eql(u8, a, "--data-dir")) {
                data_dir = try nextArg(rest, &i);
            } else if (std.mem.eql(u8, a, "--id")) {
                id = try nextArg(rest, &i);
            } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
                return .show_help;
            } else if (std.mem.startsWith(u8, a, "-")) {
                return error.UnknownFlag;
            } else if (id.len == 0) {
                id = a;
            } else {
                return error.InvalidArguments;
            }
        }
        if (id.len == 0) return error.MissingArgument;

        if (std.mem.eql(u8, sub, "run")) {
            return .{ .cron = .{ .run = .{ .data_dir = data_dir, .id = id } } };
        } else if (std.mem.eql(u8, sub, "enable")) {
            return .{ .cron = .{ .enable = .{ .data_dir = data_dir, .id = id } } };
        } else if (std.mem.eql(u8, sub, "disable")) {
            return .{ .cron = .{ .disable = .{ .data_dir = data_dir, .id = id } } };
        } else {
            return .{ .cron = .{ .del = .{ .data_dir = data_dir, .id = id } } };
        }
    }

    return error.UnknownCommand;
}

fn expandHomePath(allocator: std.mem.Allocator, env: *const std.process.Environ.Map, path: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, path, "~/")) {
        if (env.get("HOME")) |home| {
            const trimmed = std.mem.trimEnd(u8, home, "/");
            if (trimmed.len > 0) {
                return std.fmt.allocPrint(allocator, "{s}/{s}", .{ trimmed, path[2..] });
            }
        }
    }
    return allocator.dupe(u8, path);
}

fn resolveDataDir(
    allocator: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    cli_data_dir: []const u8,
    cfg_data_dir: []const u8,
) ![]u8 {
    if (cli_data_dir.len > 0) return expandHomePath(allocator, env, cli_data_dir);
    if (cfg_data_dir.len > 0) return expandHomePath(allocator, env, cfg_data_dir);
    if (env.get("ZCONNECT_DATA_DIR")) |v| {
        const trimmed = std.mem.trim(u8, v, " \t\r\n");
        if (trimmed.len > 0) return expandHomePath(allocator, env, trimmed);
    }
    if (env.get("HOME")) |home| {
        const trimmed = std.mem.trimEnd(u8, home, "/");
        if (trimmed.len > 0) {
            return std.fmt.allocPrint(allocator, "{s}/.cc-connect", .{trimmed});
        }
    }
    return allocator.dupe(u8, ".cc-connect");
}

fn writeStdout(io: std.Io, data: []const u8) void {
    std.Io.File.stdout().writeStreamingAll(io, data) catch {};
}

fn writeStderr(io: std.Io, data: []const u8) void {
    std.Io.File.stderr().writeStreamingAll(io, data) catch {};
}

fn printUsage(io: std.Io) void {
    const usage =
        \\zconnect — lean Zig Telegram <-> AI Agent hub (acp / codex / pi)
        \\
        \\Usage:
        \\  zconnect --config <path> [-d|--data-dir <dir>]
        \\  zconnect send [-d|--data-dir <dir>] -p <project> -s <session_key> [--message/-m <text> | --stdin] [--image/-i <path>]...
        \\  zconnect cron list [-d|--data-dir <dir>] [-p <project>]
        \\  zconnect cron add [--data-dir <dir>] -p <project> -s <session_key> -c <expr> [-d <desc>] [--silent] (--prompt <text> | --exec <cmd>)
        \\  zconnect cron run [-d|--data-dir <dir>] <id>
        \\  zconnect cron del [-d|--data-dir <dir>] <id>
        \\  zconnect cron enable [-d|--data-dir <dir>] <id>
        \\  zconnect cron disable [-d|--data-dir <dir>] <id>
        \\  zconnect status [-d|--data-dir <dir>]
        \\  zconnect --version | --help
        \\
    ;
    writeStdout(io, usage);
}

fn readStdinAll(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    var buf: [4096]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(io, &buf);
    return reader.interface.allocRemaining(allocator, .limited(4 * 1024 * 1024));
}

fn runDaemon(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    cli_config_path: []const u8,
    cli_data_dir: []const u8,
) !void {
    const default_data_dir = try resolveDataDir(allocator, env, cli_data_dir, "");
    defer allocator.free(default_data_dir);

    const cfg_path = if (cli_config_path.len > 0)
        try expandHomePath(allocator, env, cli_config_path)
    else
        try std.fs.path.join(allocator, &.{ default_data_dir, "config.toml" });
    defer allocator.free(cfg_path);

    var parsed = zconnect.config.loadFileParsed(allocator, io, cfg_path) catch |err| {
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "zconnect: failed to load config '{s}': {s}\n", .{ cfg_path, @errorName(err) }) catch "zconnect: failed to load config\n";
        writeStderr(io, msg);
        return err;
    };
    defer parsed.deinit();

    const effective_data_dir = try resolveDataDir(allocator, env, cli_data_dir, parsed.config.data_dir);
    defer allocator.free(effective_data_dir);

    shutdown_requested.store(false, .release);
    installSignalHandlers();

    const eng = try zconnect.engine.Engine.init(allocator, io, parsed.config, effective_data_dir);
    defer eng.deinit();

    try eng.start();

    {
        var msg_buf: [512]u8 = undefined;
        const banner = std.fmt.bufPrint(
            &msg_buf,
            "zconnect v{s} running (projects={d}, data_dir={s}, socket={s})\n",
            .{ version, eng.projects.items.len, eng.data_dir, eng.sock_path },
        ) catch "zconnect running\n";
        writeStderr(io, banner);
    }

    while (!shutdown_requested.load(.acquire)) {
        io.sleep(std.Io.Duration.fromMilliseconds(200), .awake) catch {};
    }

    writeStderr(io, "zconnect: shutting down cleanly...\n");
    eng.stop();
}

fn printIpcResponse(io: std.Io, resp: zconnect.ipc.ClientResponse) !void {
    writeStdout(io, resp.body);
    if (resp.body.len == 0 or resp.body[resp.body.len - 1] != '\n') {
        writeStdout(io, "\n");
    }
    if (resp.status_code >= 400) {
        return error.IpcCommandFailed;
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var arg_list: std.ArrayList([]const u8) = .empty;
    defer arg_list.deinit(allocator);

    var it = try init.minimal.args.iterateAllocator(allocator);
    defer it.deinit();
    _ = it.skip(); // skip argv[0]
    while (it.next()) |arg| {
        try arg_list.append(allocator, arg);
    }

    var cli = parseCliArgs(allocator, arg_list.items) catch |err| {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "zconnect: argument error: {s}\n\n", .{@errorName(err)}) catch "zconnect: argument error\n";
        writeStderr(io, msg);
        printUsage(io);
        return err;
    };
    defer cli.deinit(allocator);

    switch (cli) {
        .show_help => {
            printUsage(io);
            return;
        },
        .show_version => {
            var buf: [64]u8 = undefined;
            const out = std.fmt.bufPrint(&buf, "zconnect {s}\n", .{version}) catch "zconnect\n";
            writeStdout(io, out);
            return;
        },
        .daemon => |d| {
            try runDaemon(allocator, io, init.environ_map, d.config_path, d.data_dir);
        },
        .status => |st| {
            const data_dir = try resolveDataDir(allocator, init.environ_map, st.data_dir, "");
            defer allocator.free(data_dir);
            const sock = try zconnect.ipc.socketPath(allocator, data_dir);
            defer allocator.free(sock);

            var resp = try zconnect.ipc.clientStatus(allocator, io, sock);
            defer resp.deinit(allocator);
            try printIpcResponse(io, resp);
        },
        .send => |s| {
            const data_dir = try resolveDataDir(allocator, init.environ_map, s.data_dir, "");
            defer allocator.free(data_dir);
            const sock = try zconnect.ipc.socketPath(allocator, data_dir);
            defer allocator.free(sock);

            var stdin_owned: ?[]u8 = null;
            defer if (stdin_owned) |buf| allocator.free(buf);

            const msg_text: []const u8 = if (s.read_stdin) blk: {
                stdin_owned = try readStdinAll(allocator, io);
                break :blk std.mem.trimEnd(u8, stdin_owned.?, "\r\n");
            } else s.message;

            var resp = try zconnect.ipc.clientSend(allocator, io, sock, .{
                .project = s.project,
                .session_key = s.session_key,
                .message = msg_text,
                .images = s.images,
            });
            defer resp.deinit(allocator);
            try printIpcResponse(io, resp);
        },
        .cron => |c| switch (c) {
            .list => |l| {
                const data_dir = try resolveDataDir(allocator, init.environ_map, l.data_dir, "");
                defer allocator.free(data_dir);
                const sock = try zconnect.ipc.socketPath(allocator, data_dir);
                defer allocator.free(sock);

                var resp = try zconnect.ipc.clientCronList(allocator, io, sock);
                defer resp.deinit(allocator);
                try printIpcResponse(io, resp);
            },
            .add => |a| {
                const data_dir = try resolveDataDir(allocator, init.environ_map, a.data_dir, "");
                defer allocator.free(data_dir);
                const sock = try zconnect.ipc.socketPath(allocator, data_dir);
                defer allocator.free(sock);

                var resp = try zconnect.ipc.clientCronAdd(allocator, io, sock, .{
                    .project = a.project,
                    .session_key = a.session_key,
                    .cron_expr = a.cron_expr,
                    .prompt = a.prompt,
                    .exec = a.exec,
                    .description = a.description,
                    .silent = a.silent,
                });
                defer resp.deinit(allocator);
                try printIpcResponse(io, resp);
            },
            .run => |r| {
                const data_dir = try resolveDataDir(allocator, init.environ_map, r.data_dir, "");
                defer allocator.free(data_dir);
                const sock = try zconnect.ipc.socketPath(allocator, data_dir);
                defer allocator.free(sock);

                var resp = try zconnect.ipc.clientCronRun(allocator, io, sock, r.id);
                defer resp.deinit(allocator);
                try printIpcResponse(io, resp);
            },
            .del => |d| {
                const data_dir = try resolveDataDir(allocator, init.environ_map, d.data_dir, "");
                defer allocator.free(data_dir);
                const sock = try zconnect.ipc.socketPath(allocator, data_dir);
                defer allocator.free(sock);

                var resp = try zconnect.ipc.clientCronDelete(allocator, io, sock, d.id);
                defer resp.deinit(allocator);
                try printIpcResponse(io, resp);
            },
            .enable => |e| {
                const data_dir = try resolveDataDir(allocator, init.environ_map, e.data_dir, "");
                defer allocator.free(data_dir);

                var store = try zconnect.cron.CronStore.init(allocator, io, data_dir);
                defer store.deinit();
                try store.load();
                const updated = try store.setEnabled(e.id, true);
                if (!updated) {
                    writeStderr(io, "cron job not found\n");
                    return error.CronJobNotFound;
                }
                const out = try std.fmt.allocPrint(allocator, "{{\"ok\":true,\"id\":\"{s}\",\"enabled\":true}}\n", .{e.id});
                defer allocator.free(out);
                writeStdout(io, out);
            },
            .disable => |d| {
                const data_dir = try resolveDataDir(allocator, init.environ_map, d.data_dir, "");
                defer allocator.free(data_dir);

                var store = try zconnect.cron.CronStore.init(allocator, io, data_dir);
                defer store.deinit();
                try store.load();
                const updated = try store.setEnabled(d.id, false);
                if (!updated) {
                    writeStderr(io, "cron job not found\n");
                    return error.CronJobNotFound;
                }
                const out = try std.fmt.allocPrint(allocator, "{{\"ok\":true,\"id\":\"{s}\",\"enabled\":false}}\n", .{d.id});
                defer allocator.free(out);
                writeStdout(io, out);
            },
        },
    }
}

// ============================================================================
// Unit Tests
// ============================================================================

test "parseCliArgs parses daemon --config and -c flags" {
    const alloc = std.testing.allocator;

    var c1 = try parseCliArgs(alloc, &.{ "--config", "/etc/zconnect/config.toml" });
    defer c1.deinit(alloc);
    try std.testing.expectEqualStrings("/etc/zconnect/config.toml", c1.daemon.config_path);

    var c2 = try parseCliArgs(alloc, &.{ "-c", "./my.toml", "-d", "/var/lib/zc" });
    defer c2.deinit(alloc);
    try std.testing.expectEqualStrings("./my.toml", c2.daemon.config_path);
    try std.testing.expectEqualStrings("/var/lib/zc", c2.daemon.data_dir);

    var c3 = try parseCliArgs(alloc, &.{"--version"});
    defer c3.deinit(alloc);
    try std.testing.expect(c3 == .show_version);

    var c4 = try parseCliArgs(alloc, &.{"--help"});
    defer c4.deinit(alloc);
    try std.testing.expect(c4 == .show_help);
}

test "parseCliArgs parses send with multiple images and --stdin" {
    const alloc = std.testing.allocator;

    var s1 = try parseCliArgs(alloc, &.{
        "send",
        "-d",
        "/tmp/zc",
        "-p",
        "alpha",
        "-s",
        "telegram:100:200",
        "-m",
        "hello world",
        "-i",
        "/tmp/a.png",
        "--image",
        "/tmp/b.jpg",
    });
    defer s1.deinit(alloc);

    try std.testing.expectEqualStrings("/tmp/zc", s1.send.data_dir);
    try std.testing.expectEqualStrings("alpha", s1.send.project);
    try std.testing.expectEqualStrings("telegram:100:200", s1.send.session_key);
    try std.testing.expectEqualStrings("hello world", s1.send.message);
    try std.testing.expect(!s1.send.read_stdin);
    try std.testing.expectEqual(@as(usize, 2), s1.send.images.len);
    try std.testing.expectEqualStrings("/tmp/a.png", s1.send.images[0]);
    try std.testing.expectEqualStrings("/tmp/b.jpg", s1.send.images[1]);

    var s2 = try parseCliArgs(alloc, &.{
        "send",
        "--project",
        "beta",
        "--session",
        "telegram:555",
        "--stdin",
    });
    defer s2.deinit(alloc);
    try std.testing.expect(s2.send.read_stdin);
    try std.testing.expectEqualStrings("beta", s2.send.project);
}

test "parseCliArgs parses cron add --silent, run, del, enable, disable, list" {
    const alloc = std.testing.allocator;

    var c_add = try parseCliArgs(alloc, &.{
        "cron",
        "add",
        "--data-dir",
        "/var/zc",
        "-p",
        "alpha",
        "-s",
        "telegram:1:2",
        "-c",
        "0 9 * * *",
        "-d",
        "Morning report",
        "--silent",
        "--prompt",
        "Summarize status",
    });
    defer c_add.deinit(alloc);
    try std.testing.expectEqualStrings("/var/zc", c_add.cron.add.data_dir);
    try std.testing.expectEqualStrings("alpha", c_add.cron.add.project);
    try std.testing.expectEqualStrings("telegram:1:2", c_add.cron.add.session_key);
    try std.testing.expectEqualStrings("0 9 * * *", c_add.cron.add.cron_expr);
    try std.testing.expectEqualStrings("Morning report", c_add.cron.add.description);
    try std.testing.expect(c_add.cron.add.silent);
    try std.testing.expectEqualStrings("Summarize status", c_add.cron.add.prompt);

    var c_run = try parseCliArgs(alloc, &.{ "cron", "run", "-d", "/var/zc", "job123" });
    defer c_run.deinit(alloc);
    try std.testing.expectEqualStrings("/var/zc", c_run.cron.run.data_dir);
    try std.testing.expectEqualStrings("job123", c_run.cron.run.id);

    var c_del = try parseCliArgs(alloc, &.{ "cron", "del", "job123" });
    defer c_del.deinit(alloc);
    try std.testing.expectEqualStrings("job123", c_del.cron.del.id);

    var c_en = try parseCliArgs(alloc, &.{ "cron", "enable", "job123" });
    defer c_en.deinit(alloc);
    try std.testing.expectEqualStrings("job123", c_en.cron.enable.id);

    var c_dis = try parseCliArgs(alloc, &.{ "cron", "disable", "job123" });
    defer c_dis.deinit(alloc);
    try std.testing.expectEqualStrings("job123", c_dis.cron.disable.id);

    var c_list = try parseCliArgs(alloc, &.{ "cron", "list", "-d", "/var/zc", "-p", "alpha" });
    defer c_list.deinit(alloc);
    try std.testing.expectEqualStrings("/var/zc", c_list.cron.list.data_dir);
    try std.testing.expectEqualStrings("alpha", c_list.cron.list.project);
}

test "parseCliArgs parses status and rejects missing/unknown flags" {
    const alloc = std.testing.allocator;

    var st = try parseCliArgs(alloc, &.{ "status", "--data-dir", "/tmp/d" });
    defer st.deinit(alloc);
    try std.testing.expectEqualStrings("/tmp/d", st.status.data_dir);

    try std.testing.expectError(error.MissingArgument, parseCliArgs(alloc, &.{ "cron", "del" }));
    try std.testing.expectError(error.UnknownFlag, parseCliArgs(alloc, &.{"--bogus"}));
}
