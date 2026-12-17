const std = @import("std");

pub const sample_rate: u32 = 16000;
const vad_window_samples: usize = 512;
const vad_context_samples: usize = 64;
const vad_input_samples: usize = vad_context_samples + vad_window_samples; // 576
const vad_state_elems: usize = 2 * 1 * 128; // 256
const max_segment_samples: usize = 20 * sample_rate; // 20s = 320,000 samples
const pred_hidden: usize = 320;
const enc_dim: usize = 768;
const max_tokens_per_step: usize = 3;

// ============================================================================
// ONNX Runtime C ABI (v1/v20+ append-only vtable — zero C headers required)
// ============================================================================

pub const OrtEnv = opaque {};
pub const OrtStatus = opaque {};
pub const OrtMemoryInfo = opaque {};
pub const OrtSession = opaque {};
pub const OrtValue = opaque {};
pub const OrtRunOptions = opaque {};
pub const OrtSessionOptions = opaque {};
pub const OrtTensorTypeAndShapeInfo = opaque {};

pub const ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT: c_int = 1;
pub const ONNX_TENSOR_ELEMENT_DATA_TYPE_INT32: c_int = 6;
pub const ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64: c_int = 7;

pub const ORT_LOGGING_LEVEL_ERROR: c_int = 3;
pub const ORT_ENABLE_ALL: c_int = 99;
pub const ORT_ARENA_ALLOCATOR: c_int = 1;
pub const ORT_MEM_TYPE_DEFAULT: c_int = 0;

pub const OrtApiBase = extern struct {
    GetApi: *const fn (version: u32) callconv(.c) ?*const OrtApi,
    GetVersionString: *const fn () callconv(.c) [*:0]const u8,
};

pub const OrtGetApiBaseFn = *const fn () callconv(.c) *const OrtApiBase;

pub const OrtApi = extern struct {
    // 0..3
    _pad_0_1: [2]?*const anyopaque,
    GetErrorMessage: *const fn (status: *const OrtStatus) callconv(.c) [*:0]const u8,
    CreateEnv: *const fn (log_severity_level: c_int, logid: [*:0]const u8, out: *?*OrtEnv) callconv(.c) ?*OrtStatus,
    // 4..6
    _pad_4_6: [3]?*const anyopaque,
    // 7..10
    CreateSession: *const fn (env: *const OrtEnv, model_path: [*:0]const u8, options: *const OrtSessionOptions, out: *?*OrtSession) callconv(.c) ?*OrtStatus,
    _pad_8: ?*const anyopaque,
    Run: *const fn (
        session: *OrtSession,
        run_options: ?*const OrtRunOptions,
        input_names: [*]const [*:0]const u8,
        inputs: [*]const ?*const OrtValue,
        input_len: usize,
        output_names: [*]const [*:0]const u8,
        output_names_len: usize,
        outputs: [*]?*OrtValue,
    ) callconv(.c) ?*OrtStatus,
    CreateSessionOptions: *const fn (out: *?*OrtSessionOptions) callconv(.c) ?*OrtStatus,
    // 11..22
    _pad_11_22: [12]?*const anyopaque,
    // 23..25
    SetSessionGraphOptimizationLevel: *const fn (options: *OrtSessionOptions, level: c_int) callconv(.c) ?*OrtStatus,
    SetIntraOpNumThreads: *const fn (options: *OrtSessionOptions, intra_op_num_threads: c_int) callconv(.c) ?*OrtStatus,
    SetInterOpNumThreads: *const fn (options: *OrtSessionOptions, inter_op_num_threads: c_int) callconv(.c) ?*OrtStatus,
    // 26..48
    _pad_26_48: [23]?*const anyopaque,
    // 49..51
    CreateTensorWithDataAsOrtValue: *const fn (
        info: *const OrtMemoryInfo,
        p_data: *anyopaque,
        p_data_len: usize,
        shape: ?[*]const i64,
        shape_len: usize,
        elem_type: c_int,
        out: *?*OrtValue,
    ) callconv(.c) ?*OrtStatus,
    _pad_50: ?*const anyopaque,
    GetTensorMutableData: *const fn (value: *OrtValue, out: *?*anyopaque) callconv(.c) ?*OrtStatus,
    // 52..60
    _pad_52_60: [9]?*const anyopaque,
    // 61..62
    GetDimensionsCount: *const fn (info: *const OrtTensorTypeAndShapeInfo, out: *usize) callconv(.c) ?*OrtStatus,
    GetDimensions: *const fn (info: *const OrtTensorTypeAndShapeInfo, dim_values: [*]i64, dim_values_length: usize) callconv(.c) ?*OrtStatus,
    // 63..64
    _pad_63_64: [2]?*const anyopaque,
    // 65
    GetTensorTypeAndShape: *const fn (value: *const OrtValue, out: *?*OrtTensorTypeAndShapeInfo) callconv(.c) ?*OrtStatus,
    // 66..68
    _pad_66_68: [3]?*const anyopaque,
    // 69
    CreateCpuMemoryInfo: *const fn (alloc_type: c_int, mem_type: c_int, out: *?*OrtMemoryInfo) callconv(.c) ?*OrtStatus,
    // 70..91
    _pad_70_91: [22]?*const anyopaque,
    // 92..100
    ReleaseEnv: *const fn (input: ?*OrtEnv) callconv(.c) void,
    ReleaseStatus: *const fn (input: ?*OrtStatus) callconv(.c) void,
    ReleaseMemoryInfo: *const fn (input: ?*OrtMemoryInfo) callconv(.c) void,
    ReleaseSession: *const fn (input: ?*OrtSession) callconv(.c) void,
    ReleaseValue: *const fn (input: ?*OrtValue) callconv(.c) void,
    _pad_97: ?*const anyopaque,
    _pad_98: ?*const anyopaque,
    ReleaseTensorTypeAndShapeInfo: *const fn (input: ?*OrtTensorTypeAndShapeInfo) callconv(.c) void,
    ReleaseSessionOptions: *const fn (input: ?*OrtSessionOptions) callconv(.c) void,
};

comptime {
    const ptr_size = @sizeOf(*const anyopaque);
    if (@offsetOf(OrtApi, "GetErrorMessage") != 2 * ptr_size) @compileError("OrtApi slot 2 mismatch");
    if (@offsetOf(OrtApi, "CreateEnv") != 3 * ptr_size) @compileError("OrtApi slot 3 mismatch");
    if (@offsetOf(OrtApi, "CreateSession") != 7 * ptr_size) @compileError("OrtApi slot 7 mismatch");
    if (@offsetOf(OrtApi, "Run") != 9 * ptr_size) @compileError("OrtApi slot 9 mismatch");
    if (@offsetOf(OrtApi, "CreateSessionOptions") != 10 * ptr_size) @compileError("OrtApi slot 10 mismatch");
    if (@offsetOf(OrtApi, "SetSessionGraphOptimizationLevel") != 23 * ptr_size) @compileError("OrtApi slot 23 mismatch");
    if (@offsetOf(OrtApi, "SetIntraOpNumThreads") != 24 * ptr_size) @compileError("OrtApi slot 24 mismatch");
    if (@offsetOf(OrtApi, "SetInterOpNumThreads") != 25 * ptr_size) @compileError("OrtApi slot 25 mismatch");
    if (@offsetOf(OrtApi, "CreateTensorWithDataAsOrtValue") != 49 * ptr_size) @compileError("OrtApi slot 49 mismatch");
    if (@offsetOf(OrtApi, "GetTensorMutableData") != 51 * ptr_size) @compileError("OrtApi slot 51 mismatch");
    if (@offsetOf(OrtApi, "GetDimensionsCount") != 61 * ptr_size) @compileError("OrtApi slot 61 mismatch");
    if (@offsetOf(OrtApi, "GetDimensions") != 62 * ptr_size) @compileError("OrtApi slot 62 mismatch");
    if (@offsetOf(OrtApi, "GetTensorTypeAndShape") != 65 * ptr_size) @compileError("OrtApi slot 65 mismatch");
    if (@offsetOf(OrtApi, "CreateCpuMemoryInfo") != 69 * ptr_size) @compileError("OrtApi slot 69 mismatch");
    if (@offsetOf(OrtApi, "ReleaseEnv") != 92 * ptr_size) @compileError("OrtApi slot 92 mismatch");
    if (@offsetOf(OrtApi, "ReleaseStatus") != 93 * ptr_size) @compileError("OrtApi slot 93 mismatch");
    if (@offsetOf(OrtApi, "ReleaseMemoryInfo") != 94 * ptr_size) @compileError("OrtApi slot 94 mismatch");
    if (@offsetOf(OrtApi, "ReleaseSession") != 95 * ptr_size) @compileError("OrtApi slot 95 mismatch");
    if (@offsetOf(OrtApi, "ReleaseValue") != 96 * ptr_size) @compileError("OrtApi slot 96 mismatch");
    if (@offsetOf(OrtApi, "ReleaseTensorTypeAndShapeInfo") != 99 * ptr_size) @compileError("OrtApi slot 99 mismatch");
    if (@offsetOf(OrtApi, "ReleaseSessionOptions") != 100 * ptr_size) @compileError("OrtApi slot 100 mismatch");
}

// ============================================================================
// Pure-Zig Vocabulary, Token Decoding, WAV Parsing & VAD Segmenter
// ============================================================================

pub const Vocab = struct {
    tokens: [][]u8,
    blank_id: usize,

    pub fn deinit(self: *Vocab, allocator: std.mem.Allocator) void {
        for (self.tokens) |t| allocator.free(t);
        if (self.tokens.len > 0) allocator.free(self.tokens);
        self.* = undefined;
    }
};

/// Parses `<piece> <id>` lines from `v3_e2e_rnnt_vocab.txt`.
pub fn parseVocabText(allocator: std.mem.Allocator, content: []const u8) !Vocab {
    var max_id: usize = 0;
    var count: usize = 0;

    {
        var it = std.mem.splitScalar(u8, content, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) continue;
            const sp = std.mem.lastIndexOfScalar(u8, line, ' ') orelse continue;
            const id = std.fmt.parseInt(usize, std.mem.trim(u8, line[sp + 1 ..], " \t"), 10) catch continue;
            if (id > max_id) max_id = id;
            count += 1;
        }
    }
    if (count == 0) return error.EmptyVocab;

    const size = max_id + 1;
    var tokens = try allocator.alloc([]u8, size);
    for (tokens) |*slot| slot.* = &.{};
    errdefer {
        for (tokens) |t| if (t.len > 0) allocator.free(t);
        allocator.free(tokens);
    }

    var blank_id: usize = size - 1;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        const sp = std.mem.lastIndexOfScalar(u8, line, ' ') orelse continue;
        const id = std.fmt.parseInt(usize, std.mem.trim(u8, line[sp + 1 ..], " \t"), 10) catch continue;
        const piece = line[0..sp];
        if (tokens[id].len > 0) allocator.free(tokens[id]);
        tokens[id] = try allocator.dupe(u8, piece);
        if (std.mem.eql(u8, piece, "<blk>")) {
            blank_id = id;
        }
    }

    return .{ .tokens = tokens, .blank_id = blank_id };
}

/// Joins decoded SentencePiece token IDs into clean UTF-8 text (replaces U+2581 `▁` with space).
pub fn decodeTokensToText(allocator: std.mem.Allocator, vocab: *const Vocab, token_ids: []const usize) ![]u8 {
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(allocator);

    const sp_mark = "\xe2\x96\x81"; // U+2581 LOWER ONE EIGHTH BLOCK '▁'

    for (token_ids) |id| {
        if (id >= vocab.tokens.len or id == vocab.blank_id) continue;
        const piece = vocab.tokens[id];
        if (piece.len == 0) continue;
        if (std.mem.eql(u8, piece, "<blk>") or std.mem.eql(u8, piece, "<unk>")) continue;

        var i: usize = 0;
        while (i < piece.len) {
            if (i + 3 <= piece.len and std.mem.eql(u8, piece[i .. i + 3], sp_mark)) {
                try raw.append(allocator, ' ');
                i += 3;
            } else {
                try raw.append(allocator, piece[i]);
                i += 1;
            }
        }
    }

    const trimmed = std.mem.trim(u8, raw.items, " \t\r\n");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var prev_space = false;
    for (trimmed) |b| {
        if (b == ' ') {
            if (!prev_space) {
                try out.append(allocator, ' ');
                prev_space = true;
            }
        } else {
            try out.append(allocator, b);
            prev_space = false;
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn argmaxF32(logits: []const f32) usize {
    if (logits.len == 0) return 0;
    var best_idx: usize = 0;
    var best_val: f32 = logits[0];
    for (logits[1..], 1..) |v, idx| {
        if (v > best_val) {
            best_val = v;
            best_idx = idx;
        }
    }
    return best_idx;
}

/// Fast zero-subprocess parser for 16 kHz mono WAV (PCM s16le or IEEE float32).
/// Returns null if the bytes are not a supported 16 kHz mono WAV (caller falls back to ffmpeg).
pub fn tryParseWav16kMono(allocator: std.mem.Allocator, bytes: []const u8) !?[]f32 {
    if (bytes.len < 44) return null;
    if (!std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) {
        return null;
    }

    var audio_format: u16 = 0;
    var channels: u16 = 0;
    var sr: u32 = 0;
    var bits_per_sample: u16 = 0;
    var data_slice: ?[]const u8 = null;

    var off: usize = 12;
    while (off + 8 <= bytes.len) {
        const chunk_id = bytes[off .. off + 4];
        const chunk_size = std.mem.readInt(u32, bytes[off + 4 ..][0..4], .little);
        const body_start = off + 8;
        const body_end = @min(body_start + @as(usize, chunk_size), bytes.len);
        const chunk_body = bytes[body_start..body_end];

        if (std.mem.eql(u8, chunk_id, "fmt ") and chunk_body.len >= 16) {
            audio_format = std.mem.readInt(u16, chunk_body[0..2], .little);
            channels = std.mem.readInt(u16, chunk_body[2..4], .little);
            sr = std.mem.readInt(u32, chunk_body[4..8], .little);
            bits_per_sample = std.mem.readInt(u16, chunk_body[14..16], .little);
        } else if (std.mem.eql(u8, chunk_id, "data")) {
            data_slice = chunk_body;
        }

        const padded = @as(usize, chunk_size) + (chunk_size & 1);
        if (body_start + padded <= off) break;
        off = body_start + padded;
    }

    if (channels != 1 or sr != sample_rate) return null;
    const pcm = data_slice orelse return null;

    if (audio_format == 1 and bits_per_sample == 16) {
        const n = pcm.len / 2;
        const out = try allocator.alloc(f32, n);
        for (0..n) |i| {
            const s = std.mem.readInt(i16, pcm[i * 2 ..][0..2], .little);
            out[i] = @as(f32, @floatFromInt(s)) / 32768.0;
        }
        return out;
    }
    if (audio_format == 3 and bits_per_sample == 32) {
        const n = pcm.len / 4;
        const out = try allocator.alloc(f32, n);
        for (0..n) |i| {
            const bits = std.mem.readInt(u32, pcm[i * 4 ..][0..4], .little);
            out[i] = @bitCast(bits);
        }
        return out;
    }
    return null;
}

pub const SpeechSegment = struct {
    start: usize,
    end: usize,
};

pub const VadConfig = struct {
    threshold: f32 = 0.50,
    neg_threshold: f32 = 0.35,
    min_speech_frames: usize = 8, // ~256 ms
    min_silence_frames: usize = 4, // ~128 ms
    speech_pad_samples: usize = 480, // 30 ms
    max_speech_samples: usize = max_segment_samples,
};

/// Converts per-512-sample-frame Silero VAD probabilities into <=20s speech segments.
pub fn segmentSpeechFrames(
    allocator: std.mem.Allocator,
    probs: []const f32,
    total_samples: usize,
    cfg: VadConfig,
) ![]SpeechSegment {
    if (total_samples == 0 or probs.len == 0) {
        return allocator.alloc(SpeechSegment, 0);
    }

    // Short audio (<= max_speech_samples): check if there is any speech at all; if yes, keep intact.
    if (total_samples <= cfg.max_speech_samples) {
        var max_p: f32 = 0.0;
        for (probs) |p| {
            if (p > max_p) max_p = p;
        }
        if (max_p < cfg.neg_threshold) {
            return allocator.alloc(SpeechSegment, 0);
        }
        const single = try allocator.alloc(SpeechSegment, 1);
        single[0] = .{ .start = 0, .end = total_samples };
        return single;
    }

    const max_frames: usize = @max(1, cfg.max_speech_samples / vad_window_samples);
    var raw_segs: std.ArrayList(SpeechSegment) = .empty;
    defer raw_segs.deinit(allocator);

    var triggered = false;
    var seg_start_frame: usize = 0;
    var silence_frames: usize = 0;

    for (probs, 0..) |p, f| {
        if (!triggered) {
            if (p >= cfg.threshold) {
                triggered = true;
                seg_start_frame = f;
                silence_frames = 0;
            }
            continue;
        }

        if (p < cfg.neg_threshold) {
            silence_frames += 1;
            if (silence_frames >= cfg.min_silence_frames) {
                const seg_end_frame = f + 1 - silence_frames;
                if (seg_end_frame > seg_start_frame and (seg_end_frame - seg_start_frame) >= cfg.min_speech_frames) {
                    try appendSegmentClamped(allocator, &raw_segs, seg_start_frame, seg_end_frame, total_samples, cfg.speech_pad_samples);
                }
                triggered = false;
                silence_frames = 0;
                continue;
            }
        } else {
            silence_frames = 0;
        }

        // Force-split continuous speech before exceeding max_speech_samples.
        if (f + 1 - seg_start_frame >= max_frames) {
            const search_from = seg_start_frame + (max_frames * 4) / 5;
            var split_f = f;
            var min_p: f32 = probs[split_f];
            var k = search_from;
            while (k <= f) : (k += 1) {
                if (probs[k] < min_p) {
                    min_p = probs[k];
                    split_f = k;
                }
            }
            const end_f = if (split_f > seg_start_frame) split_f else f + 1;
            try appendSegmentClamped(allocator, &raw_segs, seg_start_frame, end_f, total_samples, cfg.speech_pad_samples);
            seg_start_frame = end_f;
            silence_frames = 0;
        }
    }

    if (triggered) {
        const end_f = probs.len;
        if (end_f > seg_start_frame and (end_f - seg_start_frame) >= cfg.min_speech_frames) {
            try appendSegmentClamped(allocator, &raw_segs, seg_start_frame, end_f, total_samples, cfg.speech_pad_samples);
        }
    }

    // Merge neighboring segments when their combined span stays within max_speech_samples.
    var merged: std.ArrayList(SpeechSegment) = .empty;
    errdefer merged.deinit(allocator);
    for (raw_segs.items) |seg| {
        if (merged.items.len > 0) {
            const last = &merged.items[merged.items.len - 1];
            if (seg.end > last.start and (seg.end - last.start) <= cfg.max_speech_samples) {
                if (seg.end > last.end) last.end = seg.end;
                continue;
            }
        }
        try merged.append(allocator, seg);
    }

    return merged.toOwnedSlice(allocator);
}

fn appendSegmentClamped(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(SpeechSegment),
    start_frame: usize,
    end_frame: usize,
    total_samples: usize,
    pad: usize,
) !void {
    const raw_start = start_frame * vad_window_samples;
    const raw_end = @min(end_frame * vad_window_samples, total_samples);
    const s = if (raw_start > pad) raw_start - pad else 0;
    const e = @min(raw_end + pad, total_samples);
    if (e > s) {
        try list.append(allocator, .{ .start = s, .end = e });
    }
}

// ============================================================================
// ONNX Runtime Dynamic Wrapper
// ============================================================================

const OrtRuntime = struct {
    lib: std.DynLib,
    api: *const OrtApi,
    env: *OrtEnv,
    mem_info: *OrtMemoryInfo,
    sess_opts: *OrtSessionOptions,

    fn init(ort_lib_path: []const u8, threads: c_int) !OrtRuntime {
        var lib = std.DynLib.open(ort_lib_path) catch |err| {
            std.log.err("zgigaam: dlopen({s}) failed: {s}", .{ ort_lib_path, @errorName(err) });
            return err;
        };
        errdefer lib.close();

        const get_base = lib.lookup(OrtGetApiBaseFn, "OrtGetApiBase") orelse {
            std.log.err("zgigaam: symbol OrtGetApiBase not found in {s}", .{ort_lib_path});
            return error.MissingOrtSymbol;
        };
        const base = get_base();

        const api = base.GetApi(20) orelse base.GetApi(22) orelse base.GetApi(17) orelse base.GetApi(1) orelse {
            std.log.err("zgigaam: OrtApiBase.GetApi returned null", .{});
            return error.UnsupportedOrtVersion;
        };

        var env: ?*OrtEnv = null;
        try checkStatus(api, api.CreateEnv(ORT_LOGGING_LEVEL_ERROR, "zgigaam", &env));
        errdefer api.ReleaseEnv(env);

        var mem_info: ?*OrtMemoryInfo = null;
        try checkStatus(api, api.CreateCpuMemoryInfo(ORT_ARENA_ALLOCATOR, ORT_MEM_TYPE_DEFAULT, &mem_info));
        errdefer api.ReleaseMemoryInfo(mem_info);

        var opts: ?*OrtSessionOptions = null;
        try checkStatus(api, api.CreateSessionOptions(&opts));
        errdefer api.ReleaseSessionOptions(opts);

        try checkStatus(api, api.SetIntraOpNumThreads(opts.?, threads));
        try checkStatus(api, api.SetInterOpNumThreads(opts.?, 1));
        try checkStatus(api, api.SetSessionGraphOptimizationLevel(opts.?, ORT_ENABLE_ALL));

        return .{
            .lib = lib,
            .api = api,
            .env = env.?,
            .mem_info = mem_info.?,
            .sess_opts = opts.?,
        };
    }

    fn deinit(self: *OrtRuntime) void {
        self.api.ReleaseSessionOptions(self.sess_opts);
        self.api.ReleaseMemoryInfo(self.mem_info);
        self.api.ReleaseEnv(self.env);
        self.lib.close();
    }

    fn createSession(self: *const OrtRuntime, allocator: std.mem.Allocator, model_path: []const u8) !*OrtSession {
        const path_z = try allocator.dupeZ(u8, model_path);
        defer allocator.free(path_z);

        var sess: ?*OrtSession = null;
        try checkStatus(self.api, self.api.CreateSession(self.env, path_z.ptr, self.sess_opts, &sess));
        return sess.?;
    }

    fn makeTensorF32(self: *const OrtRuntime, data: []f32, shape: []const i64) !*OrtValue {
        var val: ?*OrtValue = null;
        try checkStatus(self.api, self.api.CreateTensorWithDataAsOrtValue(
            self.mem_info,
            @ptrCast(data.ptr),
            data.len * @sizeOf(f32),
            if (shape.len > 0) shape.ptr else null,
            shape.len,
            ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,
            &val,
        ));
        return val.?;
    }

    fn makeTensorI64(self: *const OrtRuntime, data: []i64, shape: []const i64) !*OrtValue {
        var val: ?*OrtValue = null;
        try checkStatus(self.api, self.api.CreateTensorWithDataAsOrtValue(
            self.mem_info,
            @ptrCast(data.ptr),
            data.len * @sizeOf(i64),
            if (shape.len > 0) shape.ptr else null,
            shape.len,
            ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64,
            &val,
        ));
        return val.?;
    }

    fn getTensorShape(self: *const OrtRuntime, val: *OrtValue, buf: []i64) ![]i64 {
        var info: ?*OrtTensorTypeAndShapeInfo = null;
        try checkStatus(self.api, self.api.GetTensorTypeAndShape(val, &info));
        defer self.api.ReleaseTensorTypeAndShapeInfo(info);

        var ndims: usize = 0;
        try checkStatus(self.api, self.api.GetDimensionsCount(info.?, &ndims));
        if (ndims > buf.len) return error.TooManyTensorDims;
        if (ndims > 0) {
            try checkStatus(self.api, self.api.GetDimensions(info.?, buf.ptr, ndims));
        }
        return buf[0..ndims];
    }

    fn getTensorDataPtr(self: *const OrtRuntime, comptime T: type, val: *OrtValue) ![*]T {
        var raw: ?*anyopaque = null;
        try checkStatus(self.api, self.api.GetTensorMutableData(val, &raw));
        return @ptrCast(@alignCast(raw.?));
    }
};

fn checkStatus(api: *const OrtApi, status: ?*OrtStatus) !void {
    if (status) |st| {
        defer api.ReleaseStatus(st);
        const msg = std.mem.span(api.GetErrorMessage(st));
        std.log.err("zgigaam: ORT error: {s}", .{msg});
        return error.OrtError;
    }
}

// ============================================================================
// GigaAM v3 RNN-T + Silero VAD Pipeline
// ============================================================================

const ModelPaths = struct {
    preprocessor: []u8,
    encoder: []u8,
    decoder: []u8,
    joint: []u8,
    vocab: []u8,
    vad: ?[]u8,

    fn deinit(self: *ModelPaths, allocator: std.mem.Allocator) void {
        allocator.free(self.preprocessor);
        allocator.free(self.encoder);
        allocator.free(self.decoder);
        allocator.free(self.joint);
        allocator.free(self.vocab);
        if (self.vad) |v| allocator.free(v);
    }
};

fn fileExists(io: std.Io, path: []const u8) bool {
    if (path.len == 0) return false;
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

fn findFirstExisting(allocator: std.mem.Allocator, io: std.Io, base: []const u8, candidates: []const []const u8) !?[]u8 {
    for (candidates) |rel| {
        const full = if (std.fs.path.isAbsolute(rel))
            try allocator.dupe(u8, rel)
        else
            try std.fs.path.join(allocator, &.{ base, rel });
        if (fileExists(io, full)) return full;
        allocator.free(full);
    }
    return null;
}

fn resolveModelPaths(allocator: std.mem.Allocator, io: std.Io, models_dir: []const u8) !ModelPaths {
    const pre = (try findFirstExisting(allocator, io, models_dir, &.{
        "gigaam-v3/gigaam_v4.onnx",
        "gigaam-v3/preprocessor.onnx",
        "gigaam_v4.onnx",
        "preprocessor.onnx",
        "../venv/lib/python3.12/site-packages/onnx_asr/preprocessors/data/gigaam_v4.onnx",
        "../venv/lib/python3.11/site-packages/onnx_asr/preprocessors/data/gigaam_v4.onnx",
    })) orelse return error.MissingPreprocessorModel;
    errdefer allocator.free(pre);

    const enc = (try findFirstExisting(allocator, io, models_dir, &.{
        "gigaam-v3/v3_e2e_rnnt_encoder.int8.onnx",
        "gigaam-v3-e2e-rnnt/v3_e2e_rnnt_encoder.int8.onnx",
        "v3_e2e_rnnt_encoder.int8.onnx",
        "gigaam-v3/encoder.int8.onnx",
    })) orelse return error.MissingEncoderModel;
    errdefer allocator.free(enc);

    const dec = (try findFirstExisting(allocator, io, models_dir, &.{
        "gigaam-v3/v3_e2e_rnnt_decoder.int8.onnx",
        "gigaam-v3-e2e-rnnt/v3_e2e_rnnt_decoder.int8.onnx",
        "v3_e2e_rnnt_decoder.int8.onnx",
        "gigaam-v3/decoder.int8.onnx",
    })) orelse return error.MissingDecoderModel;
    errdefer allocator.free(dec);

    const jnt = (try findFirstExisting(allocator, io, models_dir, &.{
        "gigaam-v3/v3_e2e_rnnt_joint.int8.onnx",
        "gigaam-v3-e2e-rnnt/v3_e2e_rnnt_joint.int8.onnx",
        "v3_e2e_rnnt_joint.int8.onnx",
        "gigaam-v3/joint.int8.onnx",
    })) orelse return error.MissingJointModel;
    errdefer allocator.free(jnt);

    const voc = (try findFirstExisting(allocator, io, models_dir, &.{
        "gigaam-v3/v3_e2e_rnnt_vocab.txt",
        "gigaam-v3-e2e-rnnt/v3_e2e_rnnt_vocab.txt",
        "v3_e2e_rnnt_vocab.txt",
        "gigaam-v3/vocab.txt",
    })) orelse return error.MissingVocabFile;
    errdefer allocator.free(voc);

    const vad = try findFirstExisting(allocator, io, models_dir, &.{
        "silero-vad/silero_vad.onnx",
        "silero/silero_vad.onnx",
        "silero_vad.onnx",
    });

    return .{
        .preprocessor = pre,
        .encoder = enc,
        .decoder = dec,
        .joint = jnt,
        .vocab = voc,
        .vad = vad,
    };
}

fn resolveOrtLibPath(allocator: std.mem.Allocator, io: std.Io, explicit: []const u8, models_dir: []const u8) ![]u8 {
    if (explicit.len > 0) {
        return allocator.dupe(u8, explicit);
    }
    if (try findFirstExisting(allocator, io, models_dir, &.{
        "/usr/local/lib/libonnxruntime.so",
        "/usr/local/lib/libonnxruntime.so.1.32.0",
        "/usr/lib/libonnxruntime.so",
        "/usr/lib/aarch64-linux-gnu/libonnxruntime.so",
        "../lib/libonnxruntime.so",
        "../lib/libonnxruntime.so.1.32.0",
        "../venv/lib/python3.12/site-packages/onnxruntime/capi/libonnxruntime.so.1.32.0",
        "../venv/lib/python3.11/site-packages/onnxruntime/capi/libonnxruntime.so.1.32.0",
    })) |found| {
        return found;
    }
    return allocator.dupe(u8, "libonnxruntime.so");
}

fn decodeAudioSamples(allocator: std.mem.Allocator, io: std.Io, ffmpeg_bin: []const u8, audio_path: []const u8) ![]f32 {
    // Fast path: 16 kHz mono WAV read directly without spawning ffmpeg.
    if (std.Io.Dir.cwd().readFileAlloc(io, audio_path, allocator, .limited(64 * 1024 * 1024))) |raw| {
        defer allocator.free(raw);
        if (try tryParseWav16kMono(allocator, raw)) |samples| {
            return samples;
        }
    } else |_| {}

    const res = try std.process.run(allocator, io, .{
        .argv = &.{
            ffmpeg_bin,
            "-nostdin",
            "-hide_banner",
            "-loglevel",
            "error",
            "-i",
            audio_path,
            "-vn",
            "-ac",
            "1",
            "-ar",
            "16000",
            "-f",
            "f32le",
            "pipe:1",
        },
        .stdout_limit = .limited(256 * 1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    defer allocator.free(res.stdout);
    defer allocator.free(res.stderr);

    switch (res.term) {
        .exited => |code| if (code != 0) {
            std.log.err("zgigaam: ffmpeg exited {d}: {s}", .{ code, std.mem.trim(u8, res.stderr, " \t\r\n") });
            return error.FfmpegFailed;
        },
        else => return error.FfmpegFailed,
    }

    const n = res.stdout.len / 4;
    const out = try allocator.alloc(f32, n);
    for (0..n) |i| {
        const bits = std.mem.readInt(u32, res.stdout[i * 4 ..][0..4], .little);
        out[i] = @bitCast(bits);
    }
    return out;
}

fn runSileroVad(
    allocator: std.mem.Allocator,
    ort: *const OrtRuntime,
    vad_path: []const u8,
    samples: []const f32,
) ![]f32 {
    const sess = try ort.createSession(allocator, vad_path);
    defer ort.api.ReleaseSession(sess);

    const n_frames = (samples.len + vad_window_samples - 1) / vad_window_samples;
    var probs = try allocator.alloc(f32, n_frames);
    errdefer allocator.free(probs);

    var input_buf: [vad_input_samples]f32 = @splat(0.0);
    var state_buf: [vad_state_elems]f32 = @splat(0.0);
    var sr_buf: [1]i64 = .{@as(i64, sample_rate)};

    const in_shape = [_]i64{ 1, @intCast(vad_input_samples) };
    const st_shape = [_]i64{ 2, 1, 128 };
    const in_names = [_][*:0]const u8{ "input", "state", "sr" };
    const out_names = [_][*:0]const u8{ "output", "stateN" };

    for (0..n_frames) |f| {
        // Shift trailing 64 context samples into [0..64], then copy next 512 samples.
        if (f == 0) {
            @memset(input_buf[0..vad_context_samples], 0.0);
        } else {
            @memmove(input_buf[0..vad_context_samples], input_buf[vad_window_samples..vad_input_samples]);
        }

        const start = f * vad_window_samples;
        const avail = @min(vad_window_samples, samples.len - start);
        @memcpy(input_buf[vad_context_samples .. vad_context_samples + avail], samples[start .. start + avail]);
        if (avail < vad_window_samples) {
            @memset(input_buf[vad_context_samples + avail .. vad_input_samples], 0.0);
        }

        const in_tensor = try ort.makeTensorF32(&input_buf, &in_shape);
        defer ort.api.ReleaseValue(in_tensor);
        const st_tensor = try ort.makeTensorF32(&state_buf, &st_shape);
        defer ort.api.ReleaseValue(st_tensor);
        const sr_tensor = try ort.makeTensorI64(&sr_buf, &.{});
        defer ort.api.ReleaseValue(sr_tensor);

        const inputs = [_]?*const OrtValue{ in_tensor, st_tensor, sr_tensor };
        var outputs = [_]?*OrtValue{ null, null };

        try checkStatus(ort.api, ort.api.Run(sess, null, &in_names, &inputs, inputs.len, &out_names, out_names.len, &outputs));
        defer {
            if (outputs[0]) |v| ort.api.ReleaseValue(v);
            if (outputs[1]) |v| ort.api.ReleaseValue(v);
        }

        const out_ptr = try ort.getTensorDataPtr(f32, outputs[0].?);
        probs[f] = out_ptr[0];

        const next_st_ptr = try ort.getTensorDataPtr(f32, outputs[1].?);
        @memcpy(&state_buf, next_st_ptr[0..vad_state_elems]);
    }

    return probs;
}

fn transcribeSegment(
    allocator: std.mem.Allocator,
    ort: *const OrtRuntime,
    pre_sess: *OrtSession,
    enc_sess: *OrtSession,
    dec_sess: *OrtSession,
    joint_sess: *OrtSession,
    vocab: *const Vocab,
    segment: []const f32,
) ![]u8 {
    if (segment.len < 400) return allocator.dupe(u8, "");

    // Copy segment to mutable slice for ORT tensor wrapper.
    const wav_buf = try allocator.dupe(f32, segment);
    defer allocator.free(wav_buf);
    var wav_len_buf = [_]i64{@intCast(wav_buf.len)};

    // 1. Preprocessor: waveforms [1, N], waveforms_lens [1] -> features [1, 64, T], features_lens [1]
    const wav_shape = [_]i64{ 1, @intCast(wav_buf.len) };
    const len1_shape = [_]i64{1};
    const wav_tensor = try ort.makeTensorF32(wav_buf, &wav_shape);
    defer ort.api.ReleaseValue(wav_tensor);
    const wav_len_tensor = try ort.makeTensorI64(&wav_len_buf, &len1_shape);
    defer ort.api.ReleaseValue(wav_len_tensor);

    const pre_in_names = [_][*:0]const u8{ "waveforms", "waveforms_lens" };
    const pre_out_names = [_][*:0]const u8{ "features", "features_lens" };
    const pre_inputs = [_]?*const OrtValue{ wav_tensor, wav_len_tensor };
    var pre_outputs = [_]?*OrtValue{ null, null };

    try checkStatus(ort.api, ort.api.Run(pre_sess, null, &pre_in_names, &pre_inputs, pre_inputs.len, &pre_out_names, pre_out_names.len, &pre_outputs));
    defer {
        if (pre_outputs[0]) |v| ort.api.ReleaseValue(v);
        if (pre_outputs[1]) |v| ort.api.ReleaseValue(v);
    }

    // 2. Encoder: audio_signal [1, 64, T], length [1] -> encoded [1, 768, T_enc], encoded_len [1] (int32)
    const enc_in_names = [_][*:0]const u8{ "audio_signal", "length" };
    const enc_out_names = [_][*:0]const u8{ "encoded", "encoded_len" };
    const enc_inputs = [_]?*const OrtValue{ pre_outputs[0], pre_outputs[1] };
    var enc_outputs = [_]?*OrtValue{ null, null };

    try checkStatus(ort.api, ort.api.Run(enc_sess, null, &enc_in_names, &enc_inputs, enc_inputs.len, &enc_out_names, enc_out_names.len, &enc_outputs));
    defer {
        if (enc_outputs[0]) |v| ort.api.ReleaseValue(v);
        if (enc_outputs[1]) |v| ort.api.ReleaseValue(v);
    }

    var enc_shape_buf: [8]i64 = undefined;
    const enc_shape = try ort.getTensorShape(enc_outputs[0].?, &enc_shape_buf);
    if (enc_shape.len != 3 or enc_shape[1] != enc_dim or enc_shape[2] <= 0) {
        return error.UnexpectedEncoderShape;
    }
    const t_cap: usize = @intCast(enc_shape[2]);

    const enc_len_ptr = try ort.getTensorDataPtr(i32, enc_outputs[1].?);
    const enc_len_raw = enc_len_ptr[0];
    const t_enc: usize = if (enc_len_raw > 0) @min(@as(usize, @intCast(enc_len_raw)), t_cap) else 0;
    if (t_enc == 0) return allocator.dupe(u8, "");

    const enc_ptr = try ort.getTensorDataPtr(f32, enc_outputs[0].?);

    // 3. Greedy RNN-T decoding loop (exact match to onnx_asr GigaamV2Rnnt)
    var h_buf: [pred_hidden]f32 = @splat(0.0);
    var c_buf: [pred_hidden]f32 = @splat(0.0);
    var next_h_buf: [pred_hidden]f32 = @splat(0.0);
    var next_c_buf: [pred_hidden]f32 = @splat(0.0);
    var dec_out_buf: [pred_hidden]f32 = @splat(0.0);
    var enc_frame_buf: [enc_dim]f32 = undefined;
    var x_buf: [1]i64 = .{@intCast(vocab.blank_id)};

    const x_shape = [_]i64{ 1, 1 };
    const hc_shape = [_]i64{ 1, 1, pred_hidden };
    const enc_frame_shape = [_]i64{ 1, enc_dim, 1 };
    const dec_frame_shape = [_]i64{ 1, pred_hidden, 1 };

    const dec_in_names = [_][*:0]const u8{ "x", "h.1", "c.1" };
    const dec_out_names = [_][*:0]const u8{ "dec", "h", "c" };
    const joint_in_names = [_][*:0]const u8{ "enc", "dec" };
    const joint_out_names = [_][*:0]const u8{"joint"};

    var tokens: std.ArrayList(usize) = .empty;
    defer tokens.deinit(allocator);

    var dec_cached = false;
    var t: usize = 0;
    var emitted: usize = 0;

    while (t < t_enc) {
        if (!dec_cached) {
            const x_tensor = try ort.makeTensorI64(&x_buf, &x_shape);
            defer ort.api.ReleaseValue(x_tensor);
            const h_tensor = try ort.makeTensorF32(&h_buf, &hc_shape);
            defer ort.api.ReleaseValue(h_tensor);
            const c_tensor = try ort.makeTensorF32(&c_buf, &hc_shape);
            defer ort.api.ReleaseValue(c_tensor);

            const dec_inputs = [_]?*const OrtValue{ x_tensor, h_tensor, c_tensor };
            var dec_outputs = [_]?*OrtValue{ null, null, null };

            try checkStatus(ort.api, ort.api.Run(dec_sess, null, &dec_in_names, &dec_inputs, dec_inputs.len, &dec_out_names, dec_out_names.len, &dec_outputs));
            defer {
                if (dec_outputs[0]) |v| ort.api.ReleaseValue(v);
                if (dec_outputs[1]) |v| ort.api.ReleaseValue(v);
                if (dec_outputs[2]) |v| ort.api.ReleaseValue(v);
            }

            const dec_ptr = try ort.getTensorDataPtr(f32, dec_outputs[0].?);
            const nh_ptr = try ort.getTensorDataPtr(f32, dec_outputs[1].?);
            const nc_ptr = try ort.getTensorDataPtr(f32, dec_outputs[2].?);
            @memcpy(&dec_out_buf, dec_ptr[0..pred_hidden]);
            @memcpy(&next_h_buf, nh_ptr[0..pred_hidden]);
            @memcpy(&next_c_buf, nc_ptr[0..pred_hidden]);
            dec_cached = true;
        }

        // Gather frame t from [1, 768, T_cap] layout: encoded[c * T_cap + t]
        for (0..enc_dim) |ch| {
            enc_frame_buf[ch] = enc_ptr[ch * t_cap + t];
        }

        const enc_f_tensor = try ort.makeTensorF32(&enc_frame_buf, &enc_frame_shape);
        defer ort.api.ReleaseValue(enc_f_tensor);
        const dec_f_tensor = try ort.makeTensorF32(&dec_out_buf, &dec_frame_shape);
        defer ort.api.ReleaseValue(dec_f_tensor);

        const joint_inputs = [_]?*const OrtValue{ enc_f_tensor, dec_f_tensor };
        var joint_outputs = [_]?*OrtValue{null};

        try checkStatus(ort.api, ort.api.Run(joint_sess, null, &joint_in_names, &joint_inputs, joint_inputs.len, &joint_out_names, joint_out_names.len, &joint_outputs));
        defer if (joint_outputs[0]) |v| ort.api.ReleaseValue(v);

        const logits_ptr = try ort.getTensorDataPtr(f32, joint_outputs[0].?);
        const tok = argmaxF32(logits_ptr[0..vocab.tokens.len]);

        if (tok != vocab.blank_id) {
            @memcpy(&h_buf, &next_h_buf);
            @memcpy(&c_buf, &next_c_buf);
            x_buf[0] = @intCast(tok);
            dec_cached = false;
            try tokens.append(allocator, tok);
            emitted += 1;
        }

        if (tok == vocab.blank_id or emitted >= max_tokens_per_step) {
            t += 1;
            emitted = 0;
        }
    }

    return decodeTokensToText(allocator, vocab, tokens.items);
}

// ============================================================================
// CLI Entrypoint
// ============================================================================

const CliOpts = struct {
    audio_path: []const u8 = "",
    models_dir: []const u8 = "",
    ort_lib: []const u8 = "",
    threads: c_int = 4,
    show_help: bool = false,
};

pub fn parseArgs(args: []const []const u8) !CliOpts {
    var opts: CliOpts = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            opts.show_help = true;
            return opts;
        } else if (std.mem.eql(u8, a, "--models-dir")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            opts.models_dir = args[i];
        } else if (std.mem.eql(u8, a, "--ort-lib")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            opts.ort_lib = args[i];
        } else if (std.mem.eql(u8, a, "--threads")) {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            const n = try std.fmt.parseInt(c_int, args[i], 10);
            if (n < 1 or n > 64) return error.InvalidThreads;
            opts.threads = n;
        } else if (std.mem.startsWith(u8, a, "-")) {
            return error.UnknownFlag;
        } else if (opts.audio_path.len == 0) {
            opts.audio_path = a;
        } else {
            return error.UnexpectedArgument;
        }
    }
    return opts;
}

fn writeFileStr(io: std.Io, file: std.Io.File, data: []const u8) void {
    var buf: [4096]u8 = undefined;
    var w = file.writer(io, &buf);
    w.interface.writeAll(data) catch return;
    w.interface.flush() catch {};
}

fn expandHome(allocator: std.mem.Allocator, home: []const u8, path: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, path, "~/") and home.len > 0) {
        return std.fmt.allocPrint(allocator, "{s}/{s}", .{
            std.mem.trimEnd(u8, home, "/"),
            path[2..],
        });
    }
    return allocator.dupe(u8, path);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const env = init.environ_map;

    var arg_list: std.ArrayList([]const u8) = .empty;
    defer arg_list.deinit(allocator);
    var it = try init.minimal.args.iterateAllocator(allocator);
    defer it.deinit();
    _ = it.skip();
    while (it.next()) |a| try arg_list.append(allocator, a);

    var opts = parseArgs(arg_list.items) catch |err| {
        std.log.err("zgigaam: {s}", .{@errorName(err)});
        writeFileStr(io, std.Io.File.stderr(), "usage: zgigaam <audio_path> [--models-dir <dir>] [--ort-lib <path>] [--threads <N>]\n");
        return err;
    };
    if (opts.show_help or opts.audio_path.len == 0) {
        writeFileStr(io, std.Io.File.stderr(), "usage: zgigaam <audio_path> [--models-dir <dir>] [--ort-lib <path>] [--threads <N>]\n");
        if (!opts.show_help) return error.MissingAudioPath;
        return;
    }

    const home = env.get("HOME") orelse "";

    const raw_models_dir = if (opts.models_dir.len > 0)
        opts.models_dir
    else if (env.get("ZGIGAAM_MODELS_DIR")) |v|
        std.mem.trim(u8, v, " \t\r\n")
    else if (env.get("ASR_MODELS_DIR")) |v|
        std.mem.trim(u8, v, " \t\r\n")
    else
        "~/.local/share/asr/models";

    const models_dir = try expandHome(allocator, home, raw_models_dir);
    defer allocator.free(models_dir);

    const raw_ort = if (opts.ort_lib.len > 0)
        opts.ort_lib
    else if (env.get("ZGIGAAM_ORT_LIB")) |v|
        std.mem.trim(u8, v, " \t\r\n")
    else if (env.get("ASR_ORT_LIB")) |v|
        std.mem.trim(u8, v, " \t\r\n")
    else
        "";

    const ort_explicit = if (raw_ort.len > 0) try expandHome(allocator, home, raw_ort) else try allocator.dupe(u8, "");
    defer allocator.free(ort_explicit);

    if (env.get("ZGIGAAM_THREADS")) |v| {
        const trimmed = std.mem.trim(u8, v, " \t\r\n");
        if (std.fmt.parseInt(c_int, trimmed, 10)) |n| {
            if (n >= 1 and n <= 64) opts.threads = n;
        } else |_| {}
    }

    const ffmpeg_bin = blk: {
        if (env.get("ASR_FFMPEG_BIN")) |v| {
            const trimmed = std.mem.trim(u8, v, " \t\r\n");
            if (trimmed.len > 0) break :blk trimmed;
        }
        break :blk "ffmpeg";
    };

    const samples = try decodeAudioSamples(allocator, io, ffmpeg_bin, opts.audio_path);
    defer allocator.free(samples);
    if (samples.len == 0) {
        writeFileStr(io, std.Io.File.stdout(), "\n");
        return;
    }

    var paths = try resolveModelPaths(allocator, io, models_dir);
    defer paths.deinit(allocator);

    const ort_lib_path = try resolveOrtLibPath(allocator, io, ort_explicit, models_dir);
    defer allocator.free(ort_lib_path);

    const vocab_bytes = try std.Io.Dir.cwd().readFileAlloc(io, paths.vocab, allocator, .limited(4 * 1024 * 1024));
    defer allocator.free(vocab_bytes);
    var vocab = try parseVocabText(allocator, vocab_bytes);
    defer vocab.deinit(allocator);

    var ort = try OrtRuntime.init(ort_lib_path, opts.threads);
    defer ort.deinit();

    // Determine speech segments (Silero VAD for >20s or silence filtering when available).
    var segments: []SpeechSegment = &.{};
    defer if (segments.len > 0) allocator.free(segments);

    if (paths.vad) |vad_path| {
        const probs = try runSileroVad(allocator, &ort, vad_path, samples);
        defer allocator.free(probs);
        segments = try segmentSpeechFrames(allocator, probs, samples.len, .{});
    } else {
        // Fallback chunking without VAD
        const n_chunks = (samples.len + max_segment_samples - 1) / max_segment_samples;
        segments = try allocator.alloc(SpeechSegment, n_chunks);
        for (0..n_chunks) |c| {
            const s = c * max_segment_samples;
            const e = @min(s + max_segment_samples, samples.len);
            segments[c] = .{ .start = s, .end = e };
        }
    }

    if (segments.len == 0) {
        writeFileStr(io, std.Io.File.stdout(), "\n");
        return;
    }

    const pre_sess = try ort.createSession(allocator, paths.preprocessor);
    defer ort.api.ReleaseSession(pre_sess);
    const enc_sess = try ort.createSession(allocator, paths.encoder);
    defer ort.api.ReleaseSession(enc_sess);
    const dec_sess = try ort.createSession(allocator, paths.decoder);
    defer ort.api.ReleaseSession(dec_sess);
    const joint_sess = try ort.createSession(allocator, paths.joint);
    defer ort.api.ReleaseSession(joint_sess);

    var full_text: std.ArrayList(u8) = .empty;
    defer full_text.deinit(allocator);

    for (segments) |seg| {
        const part = try transcribeSegment(
            allocator,
            &ort,
            pre_sess,
            enc_sess,
            dec_sess,
            joint_sess,
            &vocab,
            samples[seg.start..seg.end],
        );
        defer allocator.free(part);
        const trimmed = std.mem.trim(u8, part, " \t\r\n");
        if (trimmed.len > 0) {
            if (full_text.items.len > 0) try full_text.append(allocator, ' ');
            try full_text.appendSlice(allocator, trimmed);
        }
    }

    try full_text.append(allocator, '\n');
    writeFileStr(io, std.Io.File.stdout(), full_text.items);
}

// ============================================================================
// Pure-Zig Unit Tests (run under `zig build test` with 0 leaks)
// ============================================================================

test "parseVocabText and decodeTokensToText handle SentencePiece and blank" {
    const alloc = std.testing.allocator;
    const sample =
        \\<unk> 0
        \\▁привет 1
        \\, 2
        \\▁мир 3
        \\! 4
        \\<blk> 5
        \\
    ;
    var vocab = try parseVocabText(alloc, sample);
    defer vocab.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 5), vocab.blank_id);
    try std.testing.expectEqual(@as(usize, 6), vocab.tokens.len);

    const ids = [_]usize{ 1, 2, 5, 0, 3, 4 };
    const text = try decodeTokensToText(alloc, &vocab, &ids);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("привет, мир!", text);
}

test "argmaxF32 finds maximum index" {
    try std.testing.expectEqual(@as(usize, 2), argmaxF32(&.{ -1.5, 0.2, 4.7, 4.6 }));
    try std.testing.expectEqual(@as(usize, 0), argmaxF32(&.{9.0}));
}

test "tryParseWav16kMono parses valid 16kHz mono s16le WAV and rejects others" {
    const alloc = std.testing.allocator;

    // Minimal 44-byte header + 4 bytes (2 samples: 0, 16384 -> 0.0, 0.5)
    var wav: [48]u8 = undefined;
    @memcpy(wav[0..4], "RIFF");
    std.mem.writeInt(u32, wav[4..8], 40, .little);
    @memcpy(wav[8..12], "WAVE");
    @memcpy(wav[12..16], "fmt ");
    std.mem.writeInt(u32, wav[16..20], 16, .little);
    std.mem.writeInt(u16, wav[20..22], 1, .little); // PCM
    std.mem.writeInt(u16, wav[22..24], 1, .little); // mono
    std.mem.writeInt(u32, wav[24..28], 16000, .little);
    std.mem.writeInt(u32, wav[28..32], 32000, .little);
    std.mem.writeInt(u16, wav[32..34], 2, .little);
    std.mem.writeInt(u16, wav[34..36], 16, .little);
    @memcpy(wav[36..40], "data");
    std.mem.writeInt(u32, wav[40..44], 4, .little);
    std.mem.writeInt(i16, wav[44..46], 0, .little);
    std.mem.writeInt(i16, wav[46..48], 16384, .little);

    const samples = (try tryParseWav16kMono(alloc, &wav)).?;
    defer alloc.free(samples);
    try std.testing.expectEqual(@as(usize, 2), samples.len);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), samples[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), samples[1], 1e-5);

    // Non-WAV returns null
    try std.testing.expect((try tryParseWav16kMono(alloc, "OggS\x00\x02dummy")) == null);
}

test "segmentSpeechFrames filters silence and splits continuous long speech" {
    const alloc = std.testing.allocator;

    // 1. Short silence -> 0 segments
    const silent = [_]f32{ 0.05, 0.10, 0.20, 0.12 };
    const s0 = try segmentSpeechFrames(alloc, &silent, 4 * vad_window_samples, .{});
    defer alloc.free(s0);
    try std.testing.expectEqual(@as(usize, 0), s0.len);

    // 2. Short speech -> 1 intact segment
    const short_sp = [_]f32{ 0.1, 0.8, 0.9, 0.1 };
    const s1 = try segmentSpeechFrames(alloc, &short_sp, 4 * vad_window_samples, .{});
    defer alloc.free(s1);
    try std.testing.expectEqual(@as(usize, 1), s1.len);
    try std.testing.expectEqual(@as(usize, 0), s1[0].start);
    try std.testing.expectEqual(@as(usize, 4 * vad_window_samples), s1[0].end);

    // 3. Long continuous speech (45s = 1406 frames) splits into <=20s segments
    const n_long: usize = 1406;
    const long_probs = try alloc.alloc(f32, n_long);
    defer alloc.free(long_probs);
    @memset(long_probs, 0.9);
    long_probs[580] = 0.4; // dip near 18.5s -> preferred split point
    const s2 = try segmentSpeechFrames(alloc, long_probs, n_long * vad_window_samples, .{});
    defer alloc.free(s2);
    try std.testing.expect(s2.len >= 3);
    for (s2) |seg| {
        try std.testing.expect(seg.end > seg.start);
        try std.testing.expect(seg.end - seg.start <= max_segment_samples + 2 * 480);
    }
}

test "parseArgs handles flags and positional audio path" {
    const opts = try parseArgs(&.{ "/tmp/a.ogg", "--models-dir", "/opt/models", "--ort-lib", "/usr/local/lib/libonnxruntime.so", "--threads", "2" });
    try std.testing.expectEqualStrings("/tmp/a.ogg", opts.audio_path);
    try std.testing.expectEqualStrings("/opt/models", opts.models_dir);
    try std.testing.expectEqualStrings("/usr/local/lib/libonnxruntime.so", opts.ort_lib);
    try std.testing.expectEqual(@as(c_int, 2), opts.threads);
}
