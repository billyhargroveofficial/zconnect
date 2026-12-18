const std = @import("std");

/// Supported agent backends — strictly trimmed to the 3 production drivers.
pub const AgentType = enum {
    acp,
    codex,
    pi,

    pub fn fromString(s: []const u8) ?AgentType {
        if (std.mem.eql(u8, s, "acp") or std.mem.eql(u8, s, "agy")) return .acp;
        if (std.mem.eql(u8, s, "codex")) return .codex;
        if (std.mem.eql(u8, s, "pi")) return .pi;
        return null;
    }

    pub fn toString(self: AgentType) []const u8 {
        return switch (self) {
            .acp => "acp",
            .codex => "codex",
            .pi => "pi",
        };
    }
};

pub const KeyValue = struct {
    key: []const u8,
    value: []const u8,
};

pub const RoleConfig = struct {
    name: []const u8 = "",
    user_ids: []const []const u8 = &.{},
    disabled_commands: []const []const u8 = &.{},
};

pub const DisplayConfig = struct {
    footer_style: []const u8 = "",
    footer_command: []const u8 = "",
    thinking_max_len: usize = 0,
    tool_max_len: usize = 0,
};

pub const AutoCompressConfig = struct {
    enabled: bool = false,
    max_tokens: u64 = 0,
    min_gap_mins: u32 = 10,
};

pub const AgentConfig = struct {
    kind: AgentType = .acp,
    cmd: []const u8 = "",
    args: []const []const u8 = &.{},
    display_name: []const u8 = "",
    work_dir: []const u8 = ".",
    model: []const u8 = "",
    thinking: []const u8 = "",
    reasoning_effort: []const u8 = "",
    mode: []const u8 = "yolo",
    codex_home: []const u8 = "",
    rpc: bool = true,
    env: []const KeyValue = &.{},
};

pub const TelegramPlatformConfig = struct {
    kind: []const u8 = "telegram-rich",
    token: []const u8 = "",
    api_base: []const u8 = "https://api.telegram.org",
    allow_from: []const u8 = "*",
    allow_chats: []const u8 = "",
    commands_from: []const u8 = "",
    share_session_in_channel: bool = false,
    mention_only: bool = false,
    command_menu: bool = true,
    progress_style: []const u8 = "card",
    rich_draft_stream: bool = true,
    rich_tool_details: bool = true,
    rich_widgets: bool = false,
    rich_no_details: bool = false,
    topic_sidebar: bool = false,
    chat_log_dir: []const u8 = "",
    context_inject_max: usize = 0,
    ephemeral_commands: []const u8 = "",
    ephemeral_commands_from: []const u8 = "",
    rich_local_media_dirs: []const u8 = "",
    ignore_file: []const u8 = "",
    ignore_exempt: []const u8 = "",
    reply_from: []const u8 = "",
    receiver_socket: []const u8 = "",
};

pub const ProjectConfig = struct {
    name: []const u8 = "",
    admin_from: []const u8 = "",
    inject_sender: bool = false,
    reset_on_idle_mins: u32 = 0,
    agent_session_idle_timeout_mins: u32 = 20,
    idle_compact_mins: u32 = 0,
    idle_compact_min_tokens: u64 = 70000,
    reply_footer: bool = true,
    show_context_indicator: bool = true,
    show_workdir_indicator: bool = false,
    steer_mid_turn: bool = true,
    batch_queued: bool = true,
    disabled_commands: []const []const u8 = &.{},
    keep_alive_sessions: []const []const u8 = &.{},
    default_role: []const u8 = "member",
    roles: []const RoleConfig = &.{},
    display: DisplayConfig = .{},
    auto_compress: AutoCompressConfig = .{},
    speech_model: []const u8 = "",
    agent: AgentConfig = .{},
    telegram: TelegramPlatformConfig = .{},
};

pub const SpeechConfig = struct {
    enabled: bool = false,
    provider: []const u8 = "openai",
    language: []const u8 = "",
    api_base: []const u8 = "http://127.0.0.1:17432/v1",
    api_key: []const u8 = "",
    model: []const u8 = "gemini-3.5-transcribe",
};

pub const Config = struct {
    data_dir: []const u8 = "",
    log_level: []const u8 = "info",
    api_socket: []const u8 = "",
    max_live_sessions: usize = 8,
    speech: SpeechConfig = .{},
    projects: []const ProjectConfig = &.{},
};

/// Normalized streaming event emitted by any agent driver (acp / codex / pi).
pub const EventKind = enum {
    session_id,
    thinking,
    text,
    tool_use,
    tool_result,
    result,
    err,
    done,
};

pub const UsageStats = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cached_input_tokens: u64 = 0,
    context_window_size: u64 = 0,
};

pub const AgentEvent = struct {
    kind: EventKind,
    text: []const u8 = "",
    tool_name: []const u8 = "",
    tool_input: []const u8 = "",
    tool_call_id: []const u8 = "",
    session_id: []const u8 = "",
    model: []const u8 = "",
    effort: []const u8 = "",
    usage: UsageStats = .{},
    is_final: bool = false,
    unsolicited: bool = false,
};

pub const AttachmentKind = enum {
    image,
    audio,
    voice,
    video_note,
    document,
};

pub const Attachment = struct {
    kind: AttachmentKind,
    path: []const u8 = "",
    mime_type: []const u8 = "",
    file_name: []const u8 = "",
    file_id: []const u8 = "",
    duration_sec: u32 = 0,
    from_reply: bool = false,
    source_message_id: i64 = 0,
    download_failed: bool = false,
};

pub const IncomingMessage = struct {
    platform: []const u8 = "telegram",
    chat_id: i64 = 0,
    message_id: i64 = 0,
    reply_to_message_id: i64 = 0,
    reply_to_sender: []const u8 = "",
    reply_to_text: []const u8 = "",
    thread_id: i64 = 0,
    user_id: i64 = 0,
    username: []const u8 = "",
    sender_name: []const u8 = "",
    chat_type: []const u8 = "private", // "private", "group", "supergroup"
    text: []const u8 = "",
    is_mention: bool = false,
    is_reply_to_bot: bool = false,
    ephemeral_cmd: []const u8 = "", // "ask", "tldr", or ""
    date_unix: i64 = 0,
    attachments: []const Attachment = &.{},
    callback_query_id: []const u8 = "",
    callback_data: []const u8 = "",
};

pub const HistoryEntry = struct {
    role: []const u8,
    content: []const u8,
    timestamp: []const u8,
};

pub const SessionRecord = struct {
    id: []const u8,
    name: []const u8 = "default",
    agent_session_id: []const u8 = "",
    agent_type: []const u8 = "",
    updated_at: []const u8 = "",
    past_agent_session_ids: []const []const u8 = &.{},
    history: []const HistoryEntry = &.{},
};

pub const CronJob = struct {
    id: []const u8,
    project: []const u8,
    session_key: []const u8,
    cron_expr: []const u8,
    prompt: []const u8 = "",
    exec: []const u8 = "",
    description: []const u8 = "",
    enabled: bool = true,
    silent: bool = false,
    created_at: []const u8 = "",
    last_run: []const u8 = "",
    last_error: []const u8 = "",
};

pub const StatuslineInput = struct {
    model_id: []const u8 = "",
    effort_level: []const u8 = "",
    total_input_tokens: u64 = 0,
    context_window_size: u64 = 0,
};

test "AgentType roundtrip" {
    try std.testing.expectEqual(AgentType.acp, AgentType.fromString("acp").?);
    try std.testing.expectEqual(AgentType.acp, AgentType.fromString("agy").?);
    try std.testing.expectEqual(AgentType.codex, AgentType.fromString("codex").?);
    try std.testing.expectEqual(AgentType.pi, AgentType.fromString("pi").?);
    try std.testing.expect(AgentType.fromString("feishu") == null);
}
