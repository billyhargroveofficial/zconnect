const std = @import("std");
pub const types = @import("types.zig");

pub const ParsedConfig = struct {
    arena: std.heap.ArenaAllocator,
    config: types.Config,

    pub fn deinit(self: *ParsedConfig) void {
        self.arena.deinit();
    }
};

pub const ParseError = error{
    UnexpectedToken,
    UnterminatedString,
    InvalidEscape,
    InvalidNumber,
    InvalidHeader,
    UnsupportedAgentType,
    UnsupportedPlatformType,
    OutOfMemory,
};

pub fn deinitConfig(parsed: *ParsedConfig) void {
    parsed.deinit();
}

pub fn parseConfig(allocator: std.mem.Allocator, source: []const u8) !ParsedConfig {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const cfg = try parseToml(arena.allocator(), source);
    return .{
        .arena = arena,
        .config = cfg,
    };
}

pub fn loadFileParsed(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !ParsedConfig {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const cfg = try loadFile(arena.allocator(), io, path);
    return .{
        .arena = arena,
        .config = cfg,
    };
}

pub fn loadFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !types.Config {
    const content = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(16 * 1024 * 1024));
    defer allocator.free(content);
    return parseToml(allocator, content);
}

pub fn freeConfig(allocator: std.mem.Allocator, cfg: *const types.Config) void {
    freeStr(allocator, cfg.data_dir);
    freeStr(allocator, cfg.log_level);
    freeStr(allocator, cfg.api_socket);
    freeStr(allocator, cfg.speech.provider);
    freeStr(allocator, cfg.speech.language);
    freeStr(allocator, cfg.speech.api_base);
    freeStr(allocator, cfg.speech.api_key);
    freeStr(allocator, cfg.speech.model);

    for (cfg.projects) |proj| {
        freeStr(allocator, proj.name);
        freeStr(allocator, proj.admin_from);
        freeStrSlice(allocator, proj.disabled_commands);
        freeStrSlice(allocator, proj.keep_alive_sessions);
        freeStr(allocator, proj.default_role);
        for (proj.roles) |role| {
            freeStr(allocator, role.name);
            freeStrSlice(allocator, role.user_ids);
            freeStrSlice(allocator, role.disabled_commands);
        }
        if (proj.roles.len > 0) allocator.free(proj.roles);

        freeStr(allocator, proj.display.footer_style);
        freeStr(allocator, proj.display.footer_command);
        freeStr(allocator, proj.speech_model);

        freeStr(allocator, proj.agent.cmd);
        freeStrSlice(allocator, proj.agent.args);
        freeStr(allocator, proj.agent.display_name);
        freeStr(allocator, proj.agent.work_dir);
        freeStr(allocator, proj.agent.model);
        freeStr(allocator, proj.agent.thinking);
        freeStr(allocator, proj.agent.reasoning_effort);
        freeStr(allocator, proj.agent.mode);
        freeStr(allocator, proj.agent.codex_home);
        for (proj.agent.env) |kv| {
            freeStr(allocator, kv.key);
            freeStr(allocator, kv.value);
        }
        if (proj.agent.env.len > 0) allocator.free(proj.agent.env);

        freeStr(allocator, proj.telegram.kind);
        freeStr(allocator, proj.telegram.token);
        freeStr(allocator, proj.telegram.api_base);
        freeStr(allocator, proj.telegram.allow_from);
        freeStr(allocator, proj.telegram.allow_chats);
        freeStr(allocator, proj.telegram.commands_from);
        freeStr(allocator, proj.telegram.progress_style);
        freeStr(allocator, proj.telegram.chat_log_dir);
        freeStr(allocator, proj.telegram.ephemeral_commands);
        freeStr(allocator, proj.telegram.ephemeral_commands_from);
        freeStr(allocator, proj.telegram.rich_local_media_dirs);
        freeStr(allocator, proj.telegram.ignore_file);
        freeStr(allocator, proj.telegram.ignore_exempt);
        freeStr(allocator, proj.telegram.reply_from);
        freeStr(allocator, proj.telegram.receiver_socket);
    }
    if (cfg.projects.len > 0) allocator.free(cfg.projects);
}

fn freeStr(allocator: std.mem.Allocator, s: []const u8) void {
    if (s.len > 0) allocator.free(s);
}

fn freeStrSlice(allocator: std.mem.Allocator, slice: []const []const u8) void {
    for (slice) |s| freeStr(allocator, s);
    if (slice.len > 0) allocator.free(slice);
}

fn dupeOrEmpty(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (s.len == 0) return "";
    return allocator.dupe(u8, s);
}

fn replaceStr(allocator: std.mem.Allocator, slot: *[]const u8, new_val: []const u8) !void {
    const duped = try dupeOrEmpty(allocator, new_val);
    freeStr(allocator, slot.*);
    slot.* = duped;
}

const KvPair = struct {
    key: []u8,
    val: Value,
};

const Value = union(enum) {
    str: []u8,
    boolean: bool,
    integer: i64,
    float: f64,
    array: []Value,
    table: []KvPair,

    fn deinit(self: *Value, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .str => |s| allocator.free(s),
            .array => |arr| {
                for (arr) |*item| item.deinit(allocator);
                allocator.free(arr);
            },
            .table => |tbl| {
                for (tbl) |*kv| {
                    allocator.free(kv.key);
                    kv.val.deinit(allocator);
                }
                allocator.free(tbl);
            },
            .boolean, .integer, .float => {},
        }
    }
};

const RoleBuilder = struct {
    name: []const u8 = "",
    user_ids: std.ArrayList([]const u8) = .empty,
    disabled_commands: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *RoleBuilder, allocator: std.mem.Allocator) void {
        freeStr(allocator, self.name);
        freeStrSlice(allocator, self.user_ids.items);
        self.user_ids.deinit(allocator);
        freeStrSlice(allocator, self.disabled_commands.items);
        self.disabled_commands.deinit(allocator);
    }
};

const GlobalDisplayBuilder = struct {
    reply_footer: ?bool = null,
    show_context_indicator: ?bool = null,
    show_workdir_indicator: ?bool = null,
    footer_style: []const u8 = "",
    has_footer_style: bool = false,
    footer_command: []const u8 = "",
    has_footer_command: bool = false,
    thinking_max_len: ?usize = null,
    tool_max_len: ?usize = null,

    fn deinit(self: *GlobalDisplayBuilder, allocator: std.mem.Allocator) void {
        freeStr(allocator, self.footer_style);
        freeStr(allocator, self.footer_command);
    }
};

const ProjectBuilder = struct {
    name: []const u8 = "",
    admin_from: []const u8 = "",
    inject_sender: bool = false,
    reset_on_idle_mins: u32 = 0,
    agent_session_idle_timeout_mins: u32 = 20,
    idle_compact_mins: u32 = 0,
    idle_compact_min_tokens: u64 = 70000,
    reply_footer: ?bool = null,
    show_context_indicator: ?bool = null,
    show_workdir_indicator: ?bool = null,
    steer_mid_turn: bool = true,
    batch_queued: bool = true,
    disabled_commands: std.ArrayList([]const u8) = .empty,
    keep_alive_sessions: std.ArrayList([]const u8) = .empty,
    default_role: []const u8 = "",
    roles: std.ArrayList(RoleBuilder) = .empty,
    display_footer_style: []const u8 = "",
    has_display_footer_style: bool = false,
    display_footer_command: []const u8 = "",
    has_display_footer_command: bool = false,
    display_thinking_max_len: ?usize = null,
    display_tool_max_len: ?usize = null,
    auto_compress: types.AutoCompressConfig = .{},
    agent_kind: types.AgentType = .acp,
    agent_cmd: []const u8 = "",
    agent_args: std.ArrayList([]const u8) = .empty,
    agent_display_name: []const u8 = "",
    agent_work_dir: []const u8 = "",
    agent_model: []const u8 = "",
    agent_thinking: []const u8 = "",
    agent_reasoning_effort: []const u8 = "",
    agent_mode: []const u8 = "",
    agent_codex_home: []const u8 = "",
    agent_rpc: bool = true,
    agent_env: std.ArrayList(types.KeyValue) = .empty,
    tg_kind: []const u8 = "",
    tg_token: []const u8 = "",
    tg_api_base: []const u8 = "",
    tg_allow_from: []const u8 = "",
    tg_allow_chats: []const u8 = "",
    tg_commands_from: []const u8 = "",
    tg_share_session_in_channel: bool = false,
    tg_mention_only: bool = false,
    tg_command_menu: bool = true,
    tg_progress_style: []const u8 = "",
    tg_rich_draft_stream: bool = true,
    tg_rich_tool_details: bool = true,
    tg_rich_widgets: bool = false,
    tg_rich_no_details: bool = false,
    tg_topic_sidebar: bool = false,
    tg_chat_log_dir: []const u8 = "",
    tg_context_inject_max: usize = 0,
    tg_ephemeral_commands: []const u8 = "",
    tg_ephemeral_commands_from: []const u8 = "",
    tg_rich_local_media_dirs: []const u8 = "",
    tg_ignore_file: []const u8 = "",
    tg_ignore_exempt: []const u8 = "",
    tg_reply_from: []const u8 = "",
    tg_receiver_socket: []const u8 = "",
    speech_model: []const u8 = "",

    fn deinit(self: *ProjectBuilder, allocator: std.mem.Allocator) void {
        freeStr(allocator, self.name);
        freeStr(allocator, self.admin_from);
        freeStrSlice(allocator, self.disabled_commands.items);
        self.disabled_commands.deinit(allocator);
        freeStrSlice(allocator, self.keep_alive_sessions.items);
        self.keep_alive_sessions.deinit(allocator);
        freeStr(allocator, self.default_role);
        for (self.roles.items) |*r| r.deinit(allocator);
        self.roles.deinit(allocator);
        freeStr(allocator, self.display_footer_style);
        freeStr(allocator, self.display_footer_command);
        freeStr(allocator, self.agent_cmd);
        freeStrSlice(allocator, self.agent_args.items);
        self.agent_args.deinit(allocator);
        freeStr(allocator, self.agent_display_name);
        freeStr(allocator, self.agent_work_dir);
        freeStr(allocator, self.agent_model);
        freeStr(allocator, self.agent_thinking);
        freeStr(allocator, self.agent_reasoning_effort);
        freeStr(allocator, self.agent_mode);
        freeStr(allocator, self.agent_codex_home);
        for (self.agent_env.items) |kv| {
            freeStr(allocator, kv.key);
            freeStr(allocator, kv.value);
        }
        self.agent_env.deinit(allocator);
        freeStr(allocator, self.tg_kind);
        freeStr(allocator, self.tg_token);
        freeStr(allocator, self.tg_api_base);
        freeStr(allocator, self.tg_allow_from);
        freeStr(allocator, self.tg_allow_chats);
        freeStr(allocator, self.tg_commands_from);
        freeStr(allocator, self.tg_progress_style);
        freeStr(allocator, self.tg_chat_log_dir);
        freeStr(allocator, self.tg_ephemeral_commands);
        freeStr(allocator, self.tg_ephemeral_commands_from);
        freeStr(allocator, self.tg_rich_local_media_dirs);
        freeStr(allocator, self.tg_ignore_file);
        freeStr(allocator, self.tg_ignore_exempt);
        freeStr(allocator, self.tg_reply_from);
        freeStr(allocator, self.tg_receiver_socket);
        freeStr(allocator, self.speech_model);
    }

    fn getOrCreateRole(self: *ProjectBuilder, allocator: std.mem.Allocator, role_name: []const u8) !*RoleBuilder {
        for (self.roles.items) |*r| {
            if (std.mem.eql(u8, r.name, role_name)) return r;
        }
        const dup_name = try dupeOrEmpty(allocator, role_name);
        errdefer freeStr(allocator, dup_name);
        try self.roles.append(allocator, .{ .name = dup_name });
        return &self.roles.items[self.roles.items.len - 1];
    }

    fn toProjectConfig(
        self: *ProjectBuilder,
        allocator: std.mem.Allocator,
        global_display: *const GlobalDisplayBuilder,
    ) !types.ProjectConfig {
        var roles_out = try allocator.alloc(types.RoleConfig, self.roles.items.len);
        var roles_built: usize = 0;
        errdefer {
            for (roles_out[0..roles_built]) |r| {
                freeStr(allocator, r.name);
                freeStrSlice(allocator, r.user_ids);
                freeStrSlice(allocator, r.disabled_commands);
            }
            allocator.free(roles_out);
        }
        for (self.roles.items) |*rb| {
            roles_out[roles_built] = .{
                .name = rb.name,
                .user_ids = try rb.user_ids.toOwnedSlice(allocator),
                .disabled_commands = try rb.disabled_commands.toOwnedSlice(allocator),
            };
            rb.name = "";
            roles_built += 1;
        }
        self.roles.clearRetainingCapacity();

        const default_role = if (self.default_role.len > 0) blk: {
            const s = self.default_role;
            self.default_role = "";
            break :blk s;
        } else try allocator.dupe(u8, "member");
        errdefer freeStr(allocator, default_role);

        const display_footer_style = if (self.has_display_footer_style)
            takeStr(&self.display_footer_style)
        else if (global_display.has_footer_style)
            try dupeOrEmpty(allocator, global_display.footer_style)
        else
            "";
        errdefer freeStr(allocator, display_footer_style);

        const display_footer_command = if (self.has_display_footer_command)
            takeStr(&self.display_footer_command)
        else if (global_display.has_footer_command)
            try dupeOrEmpty(allocator, global_display.footer_command)
        else
            "";
        errdefer freeStr(allocator, display_footer_command);

        const agent_work_dir = if (self.agent_work_dir.len > 0) blk: {
            const s = self.agent_work_dir;
            self.agent_work_dir = "";
            break :blk s;
        } else try allocator.dupe(u8, ".");
        errdefer freeStr(allocator, agent_work_dir);

        const agent_mode = if (self.agent_mode.len > 0) blk: {
            const s = self.agent_mode;
            self.agent_mode = "";
            break :blk s;
        } else try allocator.dupe(u8, "yolo");
        errdefer freeStr(allocator, agent_mode);

        const tg_kind = if (self.tg_kind.len > 0) blk: {
            const s = self.tg_kind;
            self.tg_kind = "";
            break :blk s;
        } else try allocator.dupe(u8, "telegram-rich");
        errdefer freeStr(allocator, tg_kind);

        const tg_api_base = if (self.tg_api_base.len > 0) blk: {
            const s = self.tg_api_base;
            self.tg_api_base = "";
            break :blk s;
        } else try allocator.dupe(u8, "https://api.telegram.org");
        errdefer freeStr(allocator, tg_api_base);

        const tg_allow_from = if (self.tg_allow_from.len > 0) blk: {
            const s = self.tg_allow_from;
            self.tg_allow_from = "";
            break :blk s;
        } else try allocator.dupe(u8, "*");
        errdefer freeStr(allocator, tg_allow_from);

        const tg_progress_style = if (self.tg_progress_style.len > 0) blk: {
            const s = self.tg_progress_style;
            self.tg_progress_style = "";
            break :blk s;
        } else try allocator.dupe(u8, "card");
        errdefer freeStr(allocator, tg_progress_style);

        const disabled_commands = try self.disabled_commands.toOwnedSlice(allocator);
        errdefer freeStrSlice(allocator, disabled_commands);
        const keep_alive_sessions = try self.keep_alive_sessions.toOwnedSlice(allocator);
        errdefer freeStrSlice(allocator, keep_alive_sessions);
        const agent_args = try self.agent_args.toOwnedSlice(allocator);
        errdefer freeStrSlice(allocator, agent_args);
        const agent_env = try self.agent_env.toOwnedSlice(allocator);

        const proj: types.ProjectConfig = .{
            .name = takeStr(&self.name),
            .admin_from = takeStr(&self.admin_from),
            .inject_sender = self.inject_sender,
            .reset_on_idle_mins = self.reset_on_idle_mins,
            .agent_session_idle_timeout_mins = self.agent_session_idle_timeout_mins,
            .idle_compact_mins = self.idle_compact_mins,
            .idle_compact_min_tokens = self.idle_compact_min_tokens,
            .reply_footer = self.reply_footer orelse global_display.reply_footer orelse true,
            .show_context_indicator = self.show_context_indicator orelse global_display.show_context_indicator orelse true,
            .show_workdir_indicator = self.show_workdir_indicator orelse global_display.show_workdir_indicator orelse false,
            .steer_mid_turn = self.steer_mid_turn,
            .batch_queued = self.batch_queued,
            .disabled_commands = disabled_commands,
            .keep_alive_sessions = keep_alive_sessions,
            .default_role = default_role,
            .roles = roles_out,
            .display = .{
                .footer_style = display_footer_style,
                .footer_command = display_footer_command,
                .thinking_max_len = self.display_thinking_max_len orelse global_display.thinking_max_len orelse 0,
                .tool_max_len = self.display_tool_max_len orelse global_display.tool_max_len orelse 0,
            },
            .auto_compress = self.auto_compress,
            .speech_model = takeStr(&self.speech_model),
            .agent = .{
                .kind = self.agent_kind,
                .cmd = takeStr(&self.agent_cmd),
                .args = agent_args,
                .display_name = takeStr(&self.agent_display_name),
                .work_dir = agent_work_dir,
                .model = takeStr(&self.agent_model),
                .thinking = takeStr(&self.agent_thinking),
                .reasoning_effort = takeStr(&self.agent_reasoning_effort),
                .mode = agent_mode,
                .codex_home = takeStr(&self.agent_codex_home),
                .rpc = self.agent_rpc,
                .env = agent_env,
            },
            .telegram = .{
                .kind = tg_kind,
                .token = takeStr(&self.tg_token),
                .api_base = tg_api_base,
                .allow_from = tg_allow_from,
                .allow_chats = takeStr(&self.tg_allow_chats),
                .commands_from = takeStr(&self.tg_commands_from),
                .share_session_in_channel = self.tg_share_session_in_channel,
                .mention_only = self.tg_mention_only,
                .command_menu = self.tg_command_menu,
                .progress_style = tg_progress_style,
                .rich_draft_stream = self.tg_rich_draft_stream,
                .rich_tool_details = self.tg_rich_tool_details,
                .rich_widgets = self.tg_rich_widgets,
                .rich_no_details = self.tg_rich_no_details,
                .topic_sidebar = self.tg_topic_sidebar,
                .chat_log_dir = takeStr(&self.tg_chat_log_dir),
                .context_inject_max = self.tg_context_inject_max,
                .ephemeral_commands = takeStr(&self.tg_ephemeral_commands),
                .ephemeral_commands_from = takeStr(&self.tg_ephemeral_commands_from),
                .rich_local_media_dirs = takeStr(&self.tg_rich_local_media_dirs),
                .ignore_file = takeStr(&self.tg_ignore_file),
                .ignore_exempt = takeStr(&self.tg_ignore_exempt),
                .reply_from = takeStr(&self.tg_reply_from),
                .receiver_socket = takeStr(&self.tg_receiver_socket),
            },
        };
        return proj;
    }
};

fn takeStr(slot: *[]const u8) []const u8 {
    const val = slot.*;
    slot.* = "";
    return val;
}

const ConfigBuilder = struct {
    allocator: std.mem.Allocator,
    data_dir: []const u8 = "",
    log_level: []const u8 = "",
    api_socket: []const u8 = "",
    max_live_sessions: usize = 8,
    speech_enabled: bool = false,
    speech_provider: []const u8 = "",
    speech_language: []const u8 = "",
    speech_api_base: []const u8 = "",
    speech_api_key: []const u8 = "",
    speech_model: []const u8 = "",
    global_display: GlobalDisplayBuilder = .{},
    projects: std.ArrayList(ProjectBuilder) = .empty,

    fn deinit(self: *ConfigBuilder) void {
        freeStr(self.allocator, self.data_dir);
        freeStr(self.allocator, self.log_level);
        freeStr(self.allocator, self.api_socket);
        freeStr(self.allocator, self.speech_provider);
        freeStr(self.allocator, self.speech_language);
        freeStr(self.allocator, self.speech_api_base);
        freeStr(self.allocator, self.speech_api_key);
        freeStr(self.allocator, self.speech_model);
        self.global_display.deinit(self.allocator);
        for (self.projects.items) |*p| p.deinit(self.allocator);
        self.projects.deinit(self.allocator);
    }

    fn build(self: *ConfigBuilder) !types.Config {
        const log_level = if (self.log_level.len > 0) takeStr(&self.log_level) else try self.allocator.dupe(u8, "info");
        errdefer freeStr(self.allocator, log_level);

        const speech_provider = if (self.speech_provider.len > 0) takeStr(&self.speech_provider) else try self.allocator.dupe(u8, "openai");
        errdefer freeStr(self.allocator, speech_provider);

        const speech_api_base = if (self.speech_api_base.len > 0) takeStr(&self.speech_api_base) else try self.allocator.dupe(u8, "http://127.0.0.1:17432/v1");
        errdefer freeStr(self.allocator, speech_api_base);

        const speech_model = if (self.speech_model.len > 0) takeStr(&self.speech_model) else try self.allocator.dupe(u8, "gemini-3.5-transcribe");
        errdefer freeStr(self.allocator, speech_model);

        var projects_out = try self.allocator.alloc(types.ProjectConfig, self.projects.items.len);
        var built_count: usize = 0;
        errdefer {
            var tmp: types.Config = .{ .projects = projects_out[0..built_count] };
            freeConfig(self.allocator, &tmp);
            if (built_count == 0) self.allocator.free(projects_out);
        }
        for (self.projects.items) |*pb| {
            projects_out[built_count] = try pb.toProjectConfig(self.allocator, &self.global_display);
            built_count += 1;
        }
        self.projects.clearRetainingCapacity();

        return .{
            .data_dir = takeStr(&self.data_dir),
            .log_level = log_level,
            .api_socket = takeStr(&self.api_socket),
            .max_live_sessions = self.max_live_sessions,
            .speech = .{
                .enabled = self.speech_enabled,
                .provider = speech_provider,
                .language = takeStr(&self.speech_language),
                .api_base = speech_api_base,
                .api_key = takeStr(&self.speech_api_key),
                .model = speech_model,
            },
            .projects = projects_out,
        };
    }

    fn apply(self: *ConfigBuilder, table_path: []const []const u8, key_path: []const []const u8, val: *const Value) !void {
        if (key_path.len == 0) return;

        // Combine table_path + key_path[0 .. len-1] into effective section path.
        var full_buf: [16][]const u8 = undefined;
        const prefix_len = key_path.len - 1;
        if (table_path.len + prefix_len > full_buf.len) return; // deep unknown path -> ignore
        @memcpy(full_buf[0..table_path.len], table_path);
        @memcpy(full_buf[table_path.len .. table_path.len + prefix_len], key_path[0..prefix_len]);
        const sec = full_buf[0 .. table_path.len + prefix_len];
        const key = key_path[key_path.len - 1];

        // If value is an inline table, flatten its entries recursively!
        if (val.* == .table) {
            var sub_buf: [16][]const u8 = undefined;
            if (sec.len + 1 > sub_buf.len) return;
            @memcpy(sub_buf[0..sec.len], sec);
            sub_buf[sec.len] = key;
            const sub_sec = sub_buf[0 .. sec.len + 1];
            for (val.table) |*kv| {
                const sub_key = [_][]const u8{kv.key};
                try self.apply(sub_sec, &sub_key, &kv.val);
            }
            return;
        }

        if (sec.len == 0) {
            if (std.mem.eql(u8, key, "data_dir")) {
                if (asString(val)) |s| try replaceStr(self.allocator, &self.data_dir, s);
            } else if (std.mem.eql(u8, key, "log_level")) {
                if (asString(val)) |s| try replaceStr(self.allocator, &self.log_level, s);
            } else if (std.mem.eql(u8, key, "api_socket")) {
                if (asString(val)) |s| try replaceStr(self.allocator, &self.api_socket, s);
            } else if (std.mem.eql(u8, key, "max_live_sessions") or std.mem.eql(u8, key, "max_live_agent_sessions")) {
                if (asUsize(val)) |n| self.max_live_sessions = n;
            }
            return;
        }

        if (std.mem.eql(u8, sec[0], "log")) {
            if (sec.len == 1 and std.mem.eql(u8, key, "level")) {
                if (asString(val)) |s| try replaceStr(self.allocator, &self.log_level, s);
            }
            return;
        }

        if (std.mem.eql(u8, sec[0], "api")) {
            if (sec.len == 1 and (std.mem.eql(u8, key, "socket") or std.mem.eql(u8, key, "api_socket"))) {
                if (asString(val)) |s| try replaceStr(self.allocator, &self.api_socket, s);
            }
            return;
        }

        if (std.mem.eql(u8, sec[0], "display")) {
            if (sec.len == 1) {
                if (std.mem.eql(u8, key, "footer_style")) {
                    if (asString(val)) |s| {
                        try replaceStr(self.allocator, &self.global_display.footer_style, s);
                        self.global_display.has_footer_style = true;
                    }
                } else if (std.mem.eql(u8, key, "footer_command")) {
                    if (asString(val)) |s| {
                        try replaceStr(self.allocator, &self.global_display.footer_command, s);
                        self.global_display.has_footer_command = true;
                    }
                } else if (std.mem.eql(u8, key, "thinking_max_len")) {
                    if (asUsize(val)) |n| self.global_display.thinking_max_len = n;
                } else if (std.mem.eql(u8, key, "tool_max_len")) {
                    if (asUsize(val)) |n| self.global_display.tool_max_len = n;
                } else if (std.mem.eql(u8, key, "reply_footer")) {
                    if (asBool(val)) |b| self.global_display.reply_footer = b;
                } else if (std.mem.eql(u8, key, "show_context_indicator")) {
                    if (asBool(val)) |b| self.global_display.show_context_indicator = b;
                } else if (std.mem.eql(u8, key, "show_workdir_indicator")) {
                    if (asBool(val)) |b| self.global_display.show_workdir_indicator = b;
                }
            }
            return;
        }

        if (std.mem.eql(u8, sec[0], "speech")) {
            if (sec.len == 1) {
                if (std.mem.eql(u8, key, "enabled")) {
                    if (asBool(val)) |b| self.speech_enabled = b;
                } else if (std.mem.eql(u8, key, "provider")) {
                    if (asString(val)) |s| try replaceStr(self.allocator, &self.speech_provider, s);
                } else if (std.mem.eql(u8, key, "language")) {
                    if (asString(val)) |s| try replaceStr(self.allocator, &self.speech_language, s);
                } else if (std.mem.eql(u8, key, "api_base") or std.mem.eql(u8, key, "base_url")) {
                    if (asString(val)) |s| try replaceStr(self.allocator, &self.speech_api_base, s);
                } else if (std.mem.eql(u8, key, "api_key")) {
                    if (asString(val)) |s| try replaceStr(self.allocator, &self.speech_api_key, s);
                } else if (std.mem.eql(u8, key, "model")) {
                    if (asString(val)) |s| try replaceStr(self.allocator, &self.speech_model, s);
                }
            } else if (sec.len == 2) {
                const sub = sec[1];
                const active_provider = if (self.speech_provider.len > 0) self.speech_provider else "openai";
                if (std.mem.eql(u8, sub, active_provider)) {
                    if (std.mem.eql(u8, key, "api_key") and self.speech_api_key.len == 0) {
                        if (asString(val)) |s| try replaceStr(self.allocator, &self.speech_api_key, s);
                    } else if ((std.mem.eql(u8, key, "base_url") or std.mem.eql(u8, key, "api_base")) and self.speech_api_base.len == 0) {
                        if (asString(val)) |s| try replaceStr(self.allocator, &self.speech_api_base, s);
                    } else if (std.mem.eql(u8, key, "model") and self.speech_model.len == 0) {
                        if (asString(val)) |s| try replaceStr(self.allocator, &self.speech_model, s);
                    }
                }
            }
            return;
        }

        if (std.mem.eql(u8, sec[0], "projects")) {
            if (self.projects.items.len == 0) return error.InvalidHeader;
            const proj = &self.projects.items[self.projects.items.len - 1];
            try self.applyProject(proj, sec[1..], key, val);
            return;
        }
    }

    fn applyProject(
        self: *ConfigBuilder,
        proj: *ProjectBuilder,
        sub: []const []const u8,
        key: []const u8,
        val: *const Value,
    ) !void {
        if (sub.len == 0) {
            if (std.mem.eql(u8, key, "name")) {
                if (asString(val)) |s| try replaceStr(self.allocator, &proj.name, s);
            } else if (std.mem.eql(u8, key, "admin_from")) {
                if (asString(val)) |s| try replaceStr(self.allocator, &proj.admin_from, s);
            } else if (std.mem.eql(u8, key, "inject_sender")) {
                if (asBool(val)) |b| proj.inject_sender = b;
            } else if (std.mem.eql(u8, key, "reset_on_idle_mins")) {
                if (asU32(val)) |n| proj.reset_on_idle_mins = n;
            } else if (std.mem.eql(u8, key, "agent_session_idle_timeout_mins")) {
                if (asU32(val)) |n| proj.agent_session_idle_timeout_mins = n;
            } else if (std.mem.eql(u8, key, "idle_compact_mins")) {
                if (asU32(val)) |n| proj.idle_compact_mins = n;
            } else if (std.mem.eql(u8, key, "idle_compact_min_tokens")) {
                if (asU64(val)) |n| proj.idle_compact_min_tokens = n;
            } else if (std.mem.eql(u8, key, "reply_footer")) {
                if (asBool(val)) |b| proj.reply_footer = b;
            } else if (std.mem.eql(u8, key, "show_context_indicator")) {
                if (asBool(val)) |b| proj.show_context_indicator = b;
            } else if (std.mem.eql(u8, key, "show_workdir_indicator")) {
                if (asBool(val)) |b| proj.show_workdir_indicator = b;
            } else if (std.mem.eql(u8, key, "steer_mid_turn")) {
                if (asBool(val)) |b| proj.steer_mid_turn = b;
            } else if (std.mem.eql(u8, key, "batch_queued")) {
                if (asBool(val)) |b| proj.batch_queued = b;
            } else if (std.mem.eql(u8, key, "disabled_commands")) {
                try setStringList(self.allocator, &proj.disabled_commands, val);
            } else if (std.mem.eql(u8, key, "keep_alive_sessions")) {
                try setStringList(self.allocator, &proj.keep_alive_sessions, val);
            } else if (std.mem.eql(u8, key, "speech_model")) {
                if (asString(val)) |s| try replaceStr(self.allocator, &proj.speech_model, s);
            }
            return;
        }

        if (std.mem.eql(u8, sub[0], "speech")) {
            if ((sub.len == 1 or (sub.len == 2 and std.mem.eql(u8, sub[1], "openai"))) and std.mem.eql(u8, key, "model")) {
                if (asString(val)) |s| try replaceStr(self.allocator, &proj.speech_model, s);
            }
            return;
        }

        if (std.mem.eql(u8, sub[0], "display")) {
            if (sub.len == 1) {
                if (std.mem.eql(u8, key, "footer_style")) {
                    if (asString(val)) |s| {
                        try replaceStr(self.allocator, &proj.display_footer_style, s);
                        proj.has_display_footer_style = true;
                    }
                } else if (std.mem.eql(u8, key, "footer_command")) {
                    if (asString(val)) |s| {
                        try replaceStr(self.allocator, &proj.display_footer_command, s);
                        proj.has_display_footer_command = true;
                    }
                } else if (std.mem.eql(u8, key, "thinking_max_len")) {
                    if (asUsize(val)) |n| proj.display_thinking_max_len = n;
                } else if (std.mem.eql(u8, key, "tool_max_len")) {
                    if (asUsize(val)) |n| proj.display_tool_max_len = n;
                } else if (std.mem.eql(u8, key, "reply_footer")) {
                    if (asBool(val)) |b| proj.reply_footer = b;
                } else if (std.mem.eql(u8, key, "show_context_indicator")) {
                    if (asBool(val)) |b| proj.show_context_indicator = b;
                } else if (std.mem.eql(u8, key, "show_workdir_indicator")) {
                    if (asBool(val)) |b| proj.show_workdir_indicator = b;
                }
            }
            return;
        }

        if (std.mem.eql(u8, sub[0], "auto_compress")) {
            if (sub.len == 1) {
                if (std.mem.eql(u8, key, "enabled")) {
                    if (asBool(val)) |b| proj.auto_compress.enabled = b;
                } else if (std.mem.eql(u8, key, "max_tokens")) {
                    if (asU64(val)) |n| proj.auto_compress.max_tokens = n;
                } else if (std.mem.eql(u8, key, "min_gap_mins")) {
                    if (asU32(val)) |n| proj.auto_compress.min_gap_mins = n;
                }
            }
            return;
        }

        if (std.mem.eql(u8, sub[0], "users")) {
            if (sub.len == 1) {
                if (std.mem.eql(u8, key, "default_role")) {
                    if (asString(val)) |s| try replaceStr(self.allocator, &proj.default_role, s);
                }
            } else if (sub.len == 3 and std.mem.eql(u8, sub[1], "roles")) {
                const role = try proj.getOrCreateRole(self.allocator, sub[2]);
                if (std.mem.eql(u8, key, "user_ids")) {
                    try setStringList(self.allocator, &role.user_ids, val);
                } else if (std.mem.eql(u8, key, "disabled_commands")) {
                    try setStringList(self.allocator, &role.disabled_commands, val);
                }
            }
            return;
        }

        if (std.mem.eql(u8, sub[0], "agent")) {
            if (sub.len == 1) {
                if (std.mem.eql(u8, key, "type")) {
                    if (asString(val)) |s| {
                        proj.agent_kind = types.AgentType.fromString(s) orelse return error.UnsupportedAgentType;
                    }
                    return;
                }
            }
            const is_options = (sub.len == 1) or (sub.len == 2 and std.mem.eql(u8, sub[1], "options"));
            const is_env = (sub.len == 2 and std.mem.eql(u8, sub[1], "env")) or
                (sub.len == 3 and std.mem.eql(u8, sub[1], "options") and std.mem.eql(u8, sub[2], "env"));

            if (is_env) {
                try setEnvVar(self.allocator, &proj.agent_env, key, val);
                return;
            }
            if (is_options) {
                if (std.mem.eql(u8, key, "cmd")) {
                    if (asString(val)) |s| try replaceStr(self.allocator, &proj.agent_cmd, s);
                } else if (std.mem.eql(u8, key, "args")) {
                    try setStringList(self.allocator, &proj.agent_args, val);
                } else if (std.mem.eql(u8, key, "display_name")) {
                    if (asString(val)) |s| try replaceStr(self.allocator, &proj.agent_display_name, s);
                } else if (std.mem.eql(u8, key, "work_dir")) {
                    if (asString(val)) |s| try replaceStr(self.allocator, &proj.agent_work_dir, s);
                } else if (std.mem.eql(u8, key, "model")) {
                    if (asString(val)) |s| try replaceStr(self.allocator, &proj.agent_model, s);
                } else if (std.mem.eql(u8, key, "thinking")) {
                    if (asString(val)) |s| try replaceStr(self.allocator, &proj.agent_thinking, s);
                } else if (std.mem.eql(u8, key, "reasoning_effort")) {
                    if (asString(val)) |s| try replaceStr(self.allocator, &proj.agent_reasoning_effort, s);
                } else if (std.mem.eql(u8, key, "mode")) {
                    if (asString(val)) |s| try replaceStr(self.allocator, &proj.agent_mode, s);
                } else if (std.mem.eql(u8, key, "codex_home")) {
                    if (asString(val)) |s| try replaceStr(self.allocator, &proj.agent_codex_home, s);
                } else if (std.mem.eql(u8, key, "rpc")) {
                    if (asBool(val)) |b| proj.agent_rpc = b;
                }
            }
            return;
        }

        if (std.mem.eql(u8, sub[0], "platforms")) {
            if (sub.len == 1 and std.mem.eql(u8, key, "type")) {
                if (asString(val)) |s| {
                    if (!std.mem.eql(u8, s, "telegram") and !std.mem.eql(u8, s, "telegram-rich")) {
                        return error.UnsupportedPlatformType;
                    }
                    try replaceStr(self.allocator, &proj.tg_kind, s);
                }
                return;
            }
            const is_options = (sub.len == 1) or (sub.len == 2 and std.mem.eql(u8, sub[1], "options"));
            if (!is_options) return;

            if (std.mem.eql(u8, key, "token")) {
                if (asString(val)) |s| try replaceStr(self.allocator, &proj.tg_token, s);
            } else if (std.mem.eql(u8, key, "api_base")) {
                if (asString(val)) |s| try replaceStr(self.allocator, &proj.tg_api_base, s);
            } else if (std.mem.eql(u8, key, "allow_from")) {
                try setStringOrJoined(self.allocator, &proj.tg_allow_from, val);
            } else if (std.mem.eql(u8, key, "allow_chats")) {
                try setStringOrJoined(self.allocator, &proj.tg_allow_chats, val);
            } else if (std.mem.eql(u8, key, "commands_from")) {
                try setStringOrJoined(self.allocator, &proj.tg_commands_from, val);
            } else if (std.mem.eql(u8, key, "share_session_in_channel")) {
                if (asBool(val)) |b| proj.tg_share_session_in_channel = b;
            } else if (std.mem.eql(u8, key, "mention_only")) {
                if (asBool(val)) |b| proj.tg_mention_only = b;
            } else if (std.mem.eql(u8, key, "command_menu")) {
                if (asBool(val)) |b| proj.tg_command_menu = b;
            } else if (std.mem.eql(u8, key, "progress_style")) {
                if (asString(val)) |s| try replaceStr(self.allocator, &proj.tg_progress_style, s);
            } else if (std.mem.eql(u8, key, "rich_draft_stream")) {
                if (asBool(val)) |b| proj.tg_rich_draft_stream = b;
            } else if (std.mem.eql(u8, key, "rich_tool_details")) {
                if (asBool(val)) |b| proj.tg_rich_tool_details = b;
            } else if (std.mem.eql(u8, key, "rich_widgets")) {
                if (asBool(val)) |b| proj.tg_rich_widgets = b;
            } else if (std.mem.eql(u8, key, "rich_no_details")) {
                if (asBool(val)) |b| proj.tg_rich_no_details = b;
            } else if (std.mem.eql(u8, key, "topic_sidebar")) {
                if (asBool(val)) |b| proj.tg_topic_sidebar = b;
            } else if (std.mem.eql(u8, key, "chat_log_dir")) {
                if (asString(val)) |s| try replaceStr(self.allocator, &proj.tg_chat_log_dir, s);
            } else if (std.mem.eql(u8, key, "context_inject_max")) {
                if (asUsize(val)) |n| proj.tg_context_inject_max = n;
            } else if (std.mem.eql(u8, key, "ephemeral_commands")) {
                try setStringOrJoined(self.allocator, &proj.tg_ephemeral_commands, val);
            } else if (std.mem.eql(u8, key, "ephemeral_commands_from")) {
                try setStringOrJoined(self.allocator, &proj.tg_ephemeral_commands_from, val);
            } else if (std.mem.eql(u8, key, "rich_local_media_dirs")) {
                try setStringOrJoined(self.allocator, &proj.tg_rich_local_media_dirs, val);
            } else if (std.mem.eql(u8, key, "ignore_file")) {
                if (asString(val)) |s| try replaceStr(self.allocator, &proj.tg_ignore_file, s);
            } else if (std.mem.eql(u8, key, "ignore_exempt")) {
                try setStringOrJoined(self.allocator, &proj.tg_ignore_exempt, val);
            } else if (std.mem.eql(u8, key, "reply_from")) {
                try setStringOrJoined(self.allocator, &proj.tg_reply_from, val);
            } else if (std.mem.eql(u8, key, "receiver_socket")) {
                if (asString(val)) |s| try replaceStr(self.allocator, &proj.tg_receiver_socket, s);
            }
            return;
        }
    }
};

fn asString(val: *const Value) ?[]const u8 {
    return switch (val.*) {
        .str => |s| s,
        else => null,
    };
}

fn asBool(val: *const Value) ?bool {
    return switch (val.*) {
        .boolean => |b| b,
        else => null,
    };
}

fn asUsize(val: *const Value) ?usize {
    return switch (val.*) {
        .integer => |i| if (i >= 0) std.math.cast(usize, i) else null,
        else => null,
    };
}

fn asU32(val: *const Value) ?u32 {
    return switch (val.*) {
        .integer => |i| if (i >= 0) std.math.cast(u32, i) else null,
        else => null,
    };
}

fn asU64(val: *const Value) ?u64 {
    return switch (val.*) {
        .integer => |i| if (i >= 0) std.math.cast(u64, i) else null,
        else => null,
    };
}

fn setStringList(allocator: std.mem.Allocator, list: *std.ArrayList([]const u8), val: *const Value) !void {
    freeStrSlice(allocator, list.items);
    list.clearRetainingCapacity();

    switch (val.*) {
        .array => |arr| {
            for (arr) |item| {
                if (item == .str) {
                    const dup = try dupeOrEmpty(allocator, item.str);
                    try list.append(allocator, dup);
                }
            }
        },
        .str => |s| {
            if (s.len > 0) {
                const dup = try dupeOrEmpty(allocator, s);
                try list.append(allocator, dup);
            }
        },
        else => {},
    }
}

fn setStringOrJoined(allocator: std.mem.Allocator, slot: *[]const u8, val: *const Value) !void {
    switch (val.*) {
        .str => |s| try replaceStr(allocator, slot, s),
        .array => |arr| {
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(allocator);
            var first = true;
            for (arr) |item| {
                if (item == .str) {
                    if (!first) try buf.append(allocator, ',');
                    try buf.appendSlice(allocator, item.str);
                    first = false;
                }
            }
            try replaceStr(allocator, slot, buf.items);
        },
        else => {},
    }
}

fn setEnvVar(allocator: std.mem.Allocator, env_list: *std.ArrayList(types.KeyValue), key: []const u8, val: *const Value) !void {
    var val_buf: [64]u8 = undefined;
    const str_val: []const u8 = switch (val.*) {
        .str => |s| s,
        .integer => |i| try std.fmt.bufPrint(&val_buf, "{d}", .{i}),
        .boolean => |b| if (b) "true" else "false",
        else => return,
    };

    for (env_list.items) |*kv| {
        if (std.mem.eql(u8, kv.key, key)) {
            const dup_val = try dupeOrEmpty(allocator, str_val);
            freeStr(allocator, kv.value);
            kv.value = dup_val;
            return;
        }
    }

    const dup_key = try dupeOrEmpty(allocator, key);
    errdefer freeStr(allocator, dup_key);
    const dup_val = try dupeOrEmpty(allocator, str_val);
    errdefer freeStr(allocator, dup_val);
    try env_list.append(allocator, .{ .key = dup_key, .value = dup_val });
}

const Parser = struct {
    allocator: std.mem.Allocator,
    src: []const u8,
    pos: usize = 0,

    fn eof(self: *const Parser) bool {
        return self.pos >= self.src.len;
    }

    fn peek(self: *const Parser) ?u8 {
        if (self.pos >= self.src.len) return null;
        return self.src[self.pos];
    }

    fn startsWith(self: *const Parser, prefix: []const u8) bool {
        return std.mem.startsWith(u8, self.src[self.pos..], prefix);
    }

    fn skipHorizWs(self: *Parser) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t') {
                self.pos += 1;
            } else {
                break;
            }
        }
    }

    fn skipWsAndComments(self: *Parser) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.pos += 1;
            } else if (c == '#') {
                self.pos += 1;
                while (self.pos < self.src.len and self.src[self.pos] != '\n') {
                    self.pos += 1;
                }
            } else {
                break;
            }
        }
    }

    fn expectLineEnd(self: *Parser) ParseError!void {
        self.skipHorizWs();
        if (self.eof()) return;
        const c = self.src[self.pos];
        if (c == '#') {
            while (self.pos < self.src.len and self.src[self.pos] != '\n') {
                self.pos += 1;
            }
            if (!self.eof()) self.pos += 1;
            return;
        }
        if (c == '\r') {
            self.pos += 1;
            if (!self.eof() and self.src[self.pos] == '\n') self.pos += 1;
            return;
        }
        if (c == '\n') {
            self.pos += 1;
            return;
        }
        return error.UnexpectedToken;
    }

    fn parseKeySegment(self: *Parser) ParseError![]u8 {
        self.skipHorizWs();
        const c = self.peek() orelse return error.UnexpectedToken;
        if (c == '"') return self.parseBasicString(false);
        if (c == '\'') return self.parseLiteralString(false);

        const start = self.pos;
        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-') {
                self.pos += 1;
            } else {
                break;
            }
        }
        if (self.pos == start) return error.UnexpectedToken;
        return self.allocator.dupe(u8, self.src[start..self.pos]);
    }

    fn parseKeyPath(self: *Parser) ParseError![][]u8 {
        var list: std.ArrayList([]u8) = .empty;
        errdefer {
            for (list.items) |k| self.allocator.free(k);
            list.deinit(self.allocator);
        }

        const first = try self.parseKeySegment();
        try list.append(self.allocator, first);

        while (true) {
            self.skipHorizWs();
            if (self.peek() == @as(?u8, '.')) {
                self.pos += 1;
                const seg = try self.parseKeySegment();
                try list.append(self.allocator, seg);
            } else {
                break;
            }
        }

        return list.toOwnedSlice(self.allocator);
    }

    fn freeKeyPath(self: *Parser, path: [][]u8) void {
        for (path) |k| self.allocator.free(k);
        self.allocator.free(path);
    }

    fn parseBasicString(self: *Parser, allow_multiline: bool) ParseError![]u8 {
        if (allow_multiline and self.startsWith("\"\"\"")) {
            self.pos += 3;
            if (self.startsWith("\r\n")) {
                self.pos += 2;
            } else if (self.peek() == @as(?u8, '\n')) {
                self.pos += 1;
            }
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(self.allocator);
            while (!self.eof()) {
                if (self.startsWith("\"\"\"")) {
                    // Handle up to 2 extra quotes before closing """
                    var qcount: usize = 0;
                    while (self.pos + qcount < self.src.len and self.src[self.pos + qcount] == '"' and qcount < 5) : (qcount += 1) {}
                    if (qcount > 3) {
                        const extra = qcount - 3;
                        try out.appendNTimes(self.allocator, '"', extra);
                        self.pos += qcount;
                    } else {
                        self.pos += 3;
                    }
                    return out.toOwnedSlice(self.allocator);
                }
                const c = self.src[self.pos];
                if (c == '\\') {
                    self.pos += 1;
                    if (self.eof()) return error.UnterminatedString;
                    const esc = self.src[self.pos];
                    if (esc == '\r' or esc == '\n' or esc == ' ' or esc == '\t') {
                        // Line-ending backslash trims whitespace/newlines
                        var idx = self.pos;
                        var saw_nl = false;
                        while (idx < self.src.len) : (idx += 1) {
                            const wc = self.src[idx];
                            if (wc == '\n') {
                                saw_nl = true;
                            } else if (wc != ' ' and wc != '\t' and wc != '\r') {
                                break;
                            }
                        }
                        if (saw_nl) {
                            self.pos = idx;
                            continue;
                        }
                    }
                    try self.appendEscape(&out);
                } else {
                    try out.append(self.allocator, c);
                    self.pos += 1;
                }
            }
            return error.UnterminatedString;
        }

        if (self.peek() != @as(?u8, '"')) return error.UnexpectedToken;
        self.pos += 1;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);

        while (!self.eof()) {
            const c = self.src[self.pos];
            if (c == '"') {
                self.pos += 1;
                return out.toOwnedSlice(self.allocator);
            }
            if (c == '\n' or c == '\r') return error.UnterminatedString;
            if (c == '\\') {
                self.pos += 1;
                try self.appendEscape(&out);
            } else {
                try out.append(self.allocator, c);
                self.pos += 1;
            }
        }
        return error.UnterminatedString;
    }

    fn appendEscape(self: *Parser, out: *std.ArrayList(u8)) ParseError!void {
        if (self.eof()) return error.UnterminatedString;
        const esc = self.src[self.pos];
        self.pos += 1;
        switch (esc) {
            'b' => try out.append(self.allocator, 0x08),
            't' => try out.append(self.allocator, '\t'),
            'n' => try out.append(self.allocator, '\n'),
            'f' => try out.append(self.allocator, 0x0c),
            'r' => try out.append(self.allocator, '\r'),
            '"' => try out.append(self.allocator, '"'),
            '\\' => try out.append(self.allocator, '\\'),
            'u' => try self.appendUnicodeEscape(out, 4),
            'U' => try self.appendUnicodeEscape(out, 8),
            else => return error.InvalidEscape,
        }
    }

    fn appendUnicodeEscape(self: *Parser, out: *std.ArrayList(u8), hex_len: usize) ParseError!void {
        if (self.pos + hex_len > self.src.len) return error.InvalidEscape;
        const hex_str = self.src[self.pos .. self.pos + hex_len];
        const cp = std.fmt.parseInt(u21, hex_str, 16) catch return error.InvalidEscape;
        self.pos += hex_len;
        var utf8_buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &utf8_buf) catch return error.InvalidEscape;
        try out.appendSlice(self.allocator, utf8_buf[0..n]);
    }

    fn parseLiteralString(self: *Parser, allow_multiline: bool) ParseError![]u8 {
        if (allow_multiline and self.startsWith("'''")) {
            self.pos += 3;
            if (self.startsWith("\r\n")) {
                self.pos += 2;
            } else if (self.peek() == @as(?u8, '\n')) {
                self.pos += 1;
            }
            const start = self.pos;
            while (!self.eof()) {
                if (self.startsWith("'''")) {
                    const end = self.pos;
                    self.pos += 3;
                    return self.allocator.dupe(u8, self.src[start..end]);
                }
                self.pos += 1;
            }
            return error.UnterminatedString;
        }

        if (self.peek() != @as(?u8, '\'')) return error.UnexpectedToken;
        self.pos += 1;
        const start = self.pos;
        while (!self.eof()) {
            const c = self.src[self.pos];
            if (c == '\'') {
                const end = self.pos;
                self.pos += 1;
                return self.allocator.dupe(u8, self.src[start..end]);
            }
            if (c == '\n' or c == '\r') return error.UnterminatedString;
            self.pos += 1;
        }
        return error.UnterminatedString;
    }

    fn parseValue(self: *Parser) ParseError!Value {
        self.skipHorizWs();
        const c = self.peek() orelse return error.UnexpectedToken;
        if (c == '"') return .{ .str = try self.parseBasicString(true) };
        if (c == '\'') return .{ .str = try self.parseLiteralString(true) };
        if (c == '[') return self.parseArray();
        if (c == '{') return self.parseInlineTable();

        if (self.startsWith("true") and isTokenBoundary(self.src, self.pos + 4)) {
            self.pos += 4;
            return .{ .boolean = true };
        }
        if (self.startsWith("false") and isTokenBoundary(self.src, self.pos + 5)) {
            self.pos += 5;
            return .{ .boolean = false };
        }

        return self.parseNumber();
    }

    fn parseArray(self: *Parser) ParseError!Value {
        self.pos += 1; // '['
        var items: std.ArrayList(Value) = .empty;
        errdefer {
            for (items.items) |*item| item.deinit(self.allocator);
            items.deinit(self.allocator);
        }

        while (true) {
            self.skipWsAndComments();
            if (self.eof()) return error.UnexpectedToken;
            if (self.peek() == @as(?u8, ']')) {
                self.pos += 1;
                return .{ .array = try items.toOwnedSlice(self.allocator) };
            }
            var item = try self.parseValue();
            errdefer item.deinit(self.allocator);
            try items.append(self.allocator, item);

            self.skipWsAndComments();
            if (self.peek() == @as(?u8, ',')) {
                self.pos += 1;
            } else if (self.peek() == @as(?u8, ']')) {
                self.pos += 1;
                return .{ .array = try items.toOwnedSlice(self.allocator) };
            } else {
                return error.UnexpectedToken;
            }
        }
    }

    fn parseInlineTable(self: *Parser) ParseError!Value {
        self.pos += 1; // '{'
        var pairs: std.ArrayList(KvPair) = .empty;
        errdefer {
            for (pairs.items) |*kv| {
                self.allocator.free(kv.key);
                kv.val.deinit(self.allocator);
            }
            pairs.deinit(self.allocator);
        }

        while (true) {
            self.skipWsAndComments();
            if (self.eof()) return error.UnexpectedToken;
            if (self.peek() == @as(?u8, '}')) {
                self.pos += 1;
                return .{ .table = try pairs.toOwnedSlice(self.allocator) };
            }

            const key_path = try self.parseKeyPath();
            defer self.freeKeyPath(key_path);
            if (key_path.len == 0) return error.UnexpectedToken;

            self.skipHorizWs();
            if (self.peek() != @as(?u8, '=')) return error.UnexpectedToken;
            self.pos += 1;

            var val = try self.parseValue();
            errdefer val.deinit(self.allocator);

            // For dotted keys inside inline table, nest or join via key_path
            if (key_path.len == 1) {
                const k = try self.allocator.dupe(u8, key_path[0]);
                errdefer self.allocator.free(k);
                try pairs.append(self.allocator, .{ .key = k, .val = val });
            } else {
                // Build nested table bottom-up
                var nested = val;
                var idx: usize = key_path.len;
                while (idx > 1) {
                    idx -= 1;
                    const k = try self.allocator.dupe(u8, key_path[idx]);
                    errdefer self.allocator.free(k);
                    const tbl = try self.allocator.alloc(KvPair, 1);
                    tbl[0] = .{ .key = k, .val = nested };
                    nested = .{ .table = tbl };
                }
                const top_k = try self.allocator.dupe(u8, key_path[0]);
                errdefer self.allocator.free(top_k);
                try pairs.append(self.allocator, .{ .key = top_k, .val = nested });
            }

            self.skipWsAndComments();
            if (self.peek() == @as(?u8, ',')) {
                self.pos += 1;
            } else if (self.peek() == @as(?u8, '}')) {
                self.pos += 1;
                return .{ .table = try pairs.toOwnedSlice(self.allocator) };
            } else {
                return error.UnexpectedToken;
            }
        }
    }

    fn parseNumber(self: *Parser) ParseError!Value {
        const start = self.pos;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == '#' or c == ',' or c == ']' or c == '}') {
                break;
            }
            self.pos += 1;
        }
        const raw = self.src[start..self.pos];
        if (raw.len == 0) return error.UnexpectedToken;

        // Strip underscores into stack buffer
        var clean_buf: [128]u8 = undefined;
        var clean_len: usize = 0;
        var is_float = false;
        for (raw) |c| {
            if (c == '_') continue;
            if (c == '.' or c == 'e' or c == 'E') {
                if (!(clean_len >= 2 and clean_buf[0] == '0' and (clean_buf[1] == 'x' or clean_buf[1] == 'X'))) {
                    is_float = true;
                }
            }
            if (clean_len >= clean_buf.len) return error.InvalidNumber;
            clean_buf[clean_len] = c;
            clean_len += 1;
        }
        const clean = clean_buf[0..clean_len];

        if (is_float or std.mem.eql(u8, clean, "inf") or std.mem.eql(u8, clean, "+inf") or
            std.mem.eql(u8, clean, "-inf") or std.mem.eql(u8, clean, "nan") or
            std.mem.eql(u8, clean, "+nan") or std.mem.eql(u8, clean, "-nan"))
        {
            const f = std.fmt.parseFloat(f64, clean) catch return error.InvalidNumber;
            return .{ .float = f };
        }

        const int_val = std.fmt.parseInt(i64, clean, 0) catch return error.InvalidNumber;
        return .{ .integer = int_val };
    }
};

fn isTokenBoundary(src: []const u8, pos: usize) bool {
    if (pos >= src.len) return true;
    const c = src[pos];
    return c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == '#' or c == ',' or c == ']' or c == '}';
}

pub fn parseToml(allocator: std.mem.Allocator, source: []const u8) !types.Config {
    var builder: ConfigBuilder = .{ .allocator = allocator };
    defer builder.deinit();

    var parser: Parser = .{
        .allocator = allocator,
        .src = source,
    };

    var current_table: [][]u8 = try allocator.alloc([]u8, 0);
    defer parser.freeKeyPath(current_table);

    while (true) {
        parser.skipWsAndComments();
        if (parser.eof()) break;

        if (parser.peek() == @as(?u8, '[')) {
            const is_array_table = parser.startsWith("[[");
            parser.pos += if (is_array_table) @as(usize, 2) else 1;
            const path = try parser.parseKeyPath();
            errdefer parser.freeKeyPath(path);

            parser.skipHorizWs();
            if (is_array_table) {
                if (!parser.startsWith("]]")) return error.InvalidHeader;
                parser.pos += 2;
            } else {
                if (parser.peek() != @as(?u8, ']')) return error.InvalidHeader;
                parser.pos += 1;
            }
            try parser.expectLineEnd();

            if (path.len == 0) return error.InvalidHeader;

            if (is_array_table) {
                if (path.len == 1 and std.mem.eql(u8, path[0], "projects")) {
                    try builder.projects.append(allocator, .{});
                } else if (path.len == 2 and std.mem.eql(u8, path[0], "projects") and std.mem.eql(u8, path[1], "platforms")) {
                    if (builder.projects.items.len == 0) return error.InvalidHeader;
                }
            }

            parser.freeKeyPath(current_table);
            current_table = path;
        } else {
            const key_path = try parser.parseKeyPath();
            defer parser.freeKeyPath(key_path);

            parser.skipHorizWs();
            if (parser.peek() != @as(?u8, '=')) return error.UnexpectedToken;
            parser.pos += 1;

            var val = try parser.parseValue();
            defer val.deinit(allocator);
            try parser.expectLineEnd();

            var table_slices_buf: [16][]const u8 = undefined;
            if (current_table.len <= table_slices_buf.len) {
                for (current_table, 0..) |seg, i| table_slices_buf[i] = seg;
                var key_slices_buf: [16][]const u8 = undefined;
                if (key_path.len <= key_slices_buf.len) {
                    for (key_path, 0..) |seg, i| key_slices_buf[i] = seg;
                    try builder.apply(
                        table_slices_buf[0..current_table.len],
                        key_slices_buf[0..key_path.len],
                        &val,
                    );
                }
            }
        }
    }

    return builder.build();
}

test "parseToml multi-project with acp, codex, pi, roles, env, telegram-rich" {
    const sample =
        \\# Top-level config
        \\data_dir = "/var/lib/zconnect"
        \\log_level = "debug"
        \\max_live_sessions = 12
        \\
        \\[api]
        \\socket = "/var/run/zconnect.sock"
        \\
        \\[speech]
        \\enabled = true
        \\provider = "openai"
        \\language = "en"
        \\api_base = "http://127.0.0.1:17432/v1"
        \\api_key = "test-speech-key"
        \\model = "gemini-3.5-transcribe"
        \\
        \\[[projects]]
        \\name = "alpha"
        \\admin_from = "1001,1002"
        \\inject_sender = true
        \\reset_on_idle_mins = 60
        \\steer_mid_turn = false
        \\disabled_commands = [
        \\  "restart", # inline comment
        \\  "upgrade",
        \\]
        \\
        \\[projects.display]
        \\footer_style = "statusline"
        \\footer_command = "/usr/local/bin/statusline"
        \\thinking_max_len = 250
        \\tool_max_len = 400
        \\
        \\[projects.auto_compress]
        \\enabled = true
        \\max_tokens = 120000
        \\min_gap_mins = 15
        \\
        \\[projects.users]
        \\default_role = "viewer"
        \\
        \\[projects.users.roles.admin]
        \\user_ids = ["1001"]
        \\disabled_commands = []
        \\
        \\[projects.users.roles.viewer]
        \\user_ids = ["2001", "2002"]
        \\disabled_commands = ["shell", "cron"]
        \\
        \\[projects.agent]
        \\type = "agy"
        \\
        \\[projects.agent.options]
        \\cmd = "/opt/agy/bin/agy"
        \\args = ["--acp", "--stdio"]
        \\display_name = "Antigravity"
        \\work_dir = "/srv/alpha"
        \\model = "gemini-3.5"
        \\mode = "yolo"
        \\rpc = true
        \\
        \\[projects.agent.options.env]
        \\FOO = "bar\nbaz"
        \\RAW_PATH = 'C:\no\escape'
        \\
        \\[[projects.platforms]]
        \\type = "telegram-rich"
        \\
        \\[projects.platforms.options]
        \\token = "000000:TEST_TOKEN_ALPHA"
        \\allow_from = "1001,2001"
        \\progress_style = "compact"
        \\rich_widgets = true
        \\rich_local_media_dirs = ["/tmp/media", "/var/media"]
        \\context_inject_max = 4096
        \\
        \\[[projects]]
        \\name = "beta"
        \\
        \\[projects.agent]
        \\type = "codex"
        \\[projects.agent.options]
        \\work_dir = "/srv/beta"
        \\reasoning_effort = "high"
        \\codex_home = "/srv/codex-home"
        \\
        \\[[projects.platforms]]
        \\type = "telegram"
        \\[projects.platforms.options]
        \\token = "000000:TEST_TOKEN_BETA"
        \\mention_only = true
        \\
        \\[[projects]]
        \\name = "gamma"
        \\
        \\[projects.agent]
        \\type = "pi"
        \\[projects.agent.options]
        \\work_dir = "/srv/gamma"
        \\thinking = "medium"
        \\unknown_future_flag = "ignored-safely"
        \\
        \\[[projects.platforms]]
        \\type = "telegram-rich"
        \\[projects.platforms.options]
        \\token = "000000:TEST_TOKEN_GAMMA"
        \\
        \\[unknown_section]
        \\foo = { nested = [1, 2, 3] }
    ;

    var parsed = try parseConfig(std.testing.allocator, sample);
    defer deinitConfig(&parsed);
    const cfg = parsed.config;

    try std.testing.expectEqualStrings("/var/lib/zconnect", cfg.data_dir);
    try std.testing.expectEqualStrings("debug", cfg.log_level);
    try std.testing.expectEqualStrings("/var/run/zconnect.sock", cfg.api_socket);
    try std.testing.expectEqual(@as(usize, 12), cfg.max_live_sessions);
    try std.testing.expect(cfg.speech.enabled);
    try std.testing.expectEqualStrings("test-speech-key", cfg.speech.api_key);

    try std.testing.expectEqual(@as(usize, 3), cfg.projects.len);

    // Project 0: alpha (agy -> .acp)
    const p0 = cfg.projects[0];
    try std.testing.expectEqualStrings("alpha", p0.name);
    try std.testing.expectEqual(types.AgentType.acp, p0.agent.kind);
    try std.testing.expectEqualStrings("/opt/agy/bin/agy", p0.agent.cmd);
    try std.testing.expectEqual(@as(usize, 2), p0.agent.args.len);
    try std.testing.expectEqualStrings("--acp", p0.agent.args[0]);
    try std.testing.expectEqualStrings("--stdio", p0.agent.args[1]);
    try std.testing.expectEqualStrings("bar\nbaz", p0.agent.env[0].value);
    try std.testing.expectEqualStrings("C:\\no\\escape", p0.agent.env[1].value);
    try std.testing.expectEqualStrings("statusline", p0.display.footer_style);
    try std.testing.expectEqual(@as(usize, 250), p0.display.thinking_max_len);
    try std.testing.expect(p0.auto_compress.enabled);
    try std.testing.expectEqual(@as(u64, 120000), p0.auto_compress.max_tokens);
    try std.testing.expectEqualStrings("viewer", p0.default_role);
    try std.testing.expectEqual(@as(usize, 2), p0.roles.len);
    try std.testing.expectEqualStrings("admin", p0.roles[0].name);
    try std.testing.expectEqualStrings("1001", p0.roles[0].user_ids[0]);
    try std.testing.expectEqualStrings("viewer", p0.roles[1].name);
    try std.testing.expectEqual(@as(usize, 2), p0.roles[1].disabled_commands.len);
    try std.testing.expectEqualStrings("telegram-rich", p0.telegram.kind);
    try std.testing.expectEqualStrings("000000:TEST_TOKEN_ALPHA", p0.telegram.token);
    try std.testing.expect(p0.telegram.rich_widgets);
    try std.testing.expectEqualStrings("/tmp/media,/var/media", p0.telegram.rich_local_media_dirs);
    try std.testing.expectEqual(@as(usize, 4096), p0.telegram.context_inject_max);

    // Project 1: beta (codex)
    const p1 = cfg.projects[1];
    try std.testing.expectEqual(types.AgentType.codex, p1.agent.kind);
    try std.testing.expectEqualStrings("high", p1.agent.reasoning_effort);
    try std.testing.expectEqualStrings("/srv/codex-home", p1.agent.codex_home);
    try std.testing.expectEqualStrings("telegram", p1.telegram.kind);
    try std.testing.expect(p1.telegram.mention_only);

    // Project 2: gamma (pi)
    const p2 = cfg.projects[2];
    try std.testing.expectEqual(types.AgentType.pi, p2.agent.kind);
    try std.testing.expectEqualStrings("medium", p2.agent.thinking);
}

test "parseToml direct allocator + freeConfig and unsupported type errors" {
    const simple =
        \\[log]
        \\level = "warn"
        \\[[projects]]
        \\name = "solo"
        \\[projects.agent]
        \\type = "acp"
        \\[[projects.platforms]]
        \\type = "telegram"
    ;
    var cfg = try parseToml(std.testing.allocator, simple);
    defer freeConfig(std.testing.allocator, &cfg);
    try std.testing.expectEqualStrings("warn", cfg.log_level);

    const bad_agent =
        \\[[projects]]
        \\name = "bad"
        \\[projects.agent]
        \\type = "claudecode"
    ;
    try std.testing.expectError(error.UnsupportedAgentType, parseToml(std.testing.allocator, bad_agent));

    const bad_platform =
        \\[[projects]]
        \\name = "bad"
        \\[projects.agent]
        \\type = "pi"
        \\[[projects.platforms]]
        \\type = "feishu"
    ;
    try std.testing.expectError(error.UnsupportedPlatformType, parseToml(std.testing.allocator, bad_platform));
}

test "loadFile roundtrip" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const content =
        \\data_dir = "/tmp/zc"
        \\[[projects]]
        \\name = "fileproj"
        \\[projects.agent]
        \\type = "codex"
    ;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.toml", .data = content });
    const abs_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(abs_dir);
    const full_path = try std.fs.path.join(std.testing.allocator, &.{ abs_dir, "config.toml" });
    defer std.testing.allocator.free(full_path);

    var parsed = try loadFileParsed(std.testing.allocator, std.testing.io, full_path);
    defer deinitConfig(&parsed);
    try std.testing.expectEqualStrings("/tmp/zc", parsed.config.data_dir);
    try std.testing.expectEqual(@as(usize, 1), parsed.config.projects.len);
    try std.testing.expectEqual(types.AgentType.codex, parsed.config.projects[0].agent.kind);
}

test "parseToml top-level [display] inheritance, keep_alive_sessions, and receiver_socket" {
    const sample =
        \\[display]
        \\reply_footer = false
        \\footer_style = "statusline"
        \\footer_command = "/usr/local/bin/global-statusline"
        \\thinking_max_len = 300
        \\tool_max_len = 500
        \\
        \\[[projects]]
        \\name = "inherited"
        \\keep_alive_sessions = ["telegram:100:100", "wife"]
        \\[projects.agent]
        \\type = "pi"
        \\[projects.agent.options]
        \\rpc = false
        \\[[projects.platforms]]
        \\type = "telegram-rich"
        \\[projects.platforms.options]
        \\token = "tok1"
        \\receiver_socket = "/run/tg-gw.sock"
        \\
        \\[[projects]]
        \\name = "overridden"
        \\reply_footer = true
        \\[projects.display]
        \\footer_style = "compact"
        \\footer_command = "/usr/local/bin/custom-statusline"
        \\thinking_max_len = 0
        \\tool_max_len = 120
        \\[projects.agent]
        \\type = "codex"
        \\[[projects.platforms]]
        \\type = "telegram"
        \\[projects.platforms.options]
        \\token = "tok2"
    ;

    var cfg = try parseToml(std.testing.allocator, sample);
    defer freeConfig(std.testing.allocator, &cfg);

    try std.testing.expectEqual(@as(usize, 2), cfg.projects.len);

    // Project 0 inherits global [display] and sets keep_alive_sessions + receiver_socket + rpc = false
    const p0 = cfg.projects[0];
    try std.testing.expect(!p0.reply_footer);
    try std.testing.expectEqualStrings("statusline", p0.display.footer_style);
    try std.testing.expectEqualStrings("/usr/local/bin/global-statusline", p0.display.footer_command);
    try std.testing.expectEqual(@as(usize, 300), p0.display.thinking_max_len);
    try std.testing.expectEqual(@as(usize, 500), p0.display.tool_max_len);
    try std.testing.expectEqual(@as(usize, 2), p0.keep_alive_sessions.len);
    try std.testing.expectEqualStrings("telegram:100:100", p0.keep_alive_sessions[0]);
    try std.testing.expectEqualStrings("wife", p0.keep_alive_sessions[1]);
    try std.testing.expect(!p0.agent.rpc);
    try std.testing.expectEqualStrings("/run/tg-gw.sock", p0.telegram.receiver_socket);

    // Project 1 overrides global [display] (including reply_footer=true and thinking_max_len=0)
    const p1 = cfg.projects[1];
    try std.testing.expect(p1.reply_footer);
    try std.testing.expectEqualStrings("compact", p1.display.footer_style);
    try std.testing.expectEqualStrings("/usr/local/bin/custom-statusline", p1.display.footer_command);
    try std.testing.expectEqual(@as(usize, 0), p1.display.thinking_max_len);
    try std.testing.expectEqual(@as(usize, 120), p1.display.tool_max_len);
    try std.testing.expectEqual(@as(usize, 0), p1.keep_alive_sessions.len);
    try std.testing.expectEqualStrings("", p1.telegram.receiver_socket);
}
