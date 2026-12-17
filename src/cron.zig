const std = @import("std");
pub const types = @import("types.zig");

pub const CronError = error{
    InvalidCronExpression,
    InvalidCronField,
    UnknownTimezone,
};

pub const CronExpr = struct {
    minutes: u64, // bits 0..59
    hours: u32, // bits 0..23
    dom: u32, // bits 1..31
    months: u16, // bits 1..12
    dow: u8, // bits 0..6 (0 = Sunday)
    dom_wildcard: bool,
    dow_wildcard: bool,
    tz_offset_secs: ?i32 = null,

    pub fn parse(expr: []const u8) CronError!CronExpr {
        const trimmed = std.mem.trim(u8, expr, " \t\r\n");
        if (trimmed.len == 0) return error.InvalidCronExpression;

        var tokens_buf: [7][]const u8 = undefined;
        var count: usize = 0;
        var it = std.mem.tokenizeAny(u8, trimmed, " \t");
        while (it.next()) |tok| {
            if (count >= tokens_buf.len) return error.InvalidCronExpression;
            tokens_buf[count] = tok;
            count += 1;
        }

        var idx: usize = 0;
        var tz_offset: ?i32 = null;
        if (count == 6) {
            const first = tokens_buf[0];
            if (std.mem.startsWith(u8, first, "CRON_TZ=")) {
                tz_offset = try resolveTimezoneOffset(first["CRON_TZ=".len..]);
                idx = 1;
            } else if (std.mem.startsWith(u8, first, "TZ=")) {
                tz_offset = try resolveTimezoneOffset(first["TZ=".len..]);
                idx = 1;
            } else {
                return error.InvalidCronExpression;
            }
        } else if (count != 5) {
            return error.InvalidCronExpression;
        }

        const min_f = try parseField(u64, tokens_buf[idx + 0], 0, 59, false, null);
        const hour_f = try parseField(u32, tokens_buf[idx + 1], 0, 23, false, null);
        const dom_f = try parseField(u32, tokens_buf[idx + 2], 1, 31, false, null);
        const month_f = try parseField(u16, tokens_buf[idx + 3], 1, 12, false, parseMonthName);
        const dow_f = try parseField(u8, tokens_buf[idx + 4], 0, 6, true, parseDowName);

        return .{
            .minutes = min_f.mask,
            .hours = hour_f.mask,
            .dom = dom_f.mask,
            .months = month_f.mask,
            .dow = dow_f.mask,
            .dom_wildcard = dom_f.is_wildcard,
            .dow_wildcard = dow_f.is_wildcard,
            .tz_offset_secs = tz_offset,
        };
    }

    pub fn matches(self: CronExpr, unix_sec: i64) bool {
        return self.matchesWithFallbackOffset(unix_sec, 0);
    }

    pub fn matchesWithFallbackOffset(self: CronExpr, unix_sec: i64, fallback_offset_secs: i32) bool {
        const offset: i64 = self.tz_offset_secs orelse fallback_offset_secs;
        const local_sec = unix_sec + offset;

        const days_since_epoch = @divFloor(local_sec, 86400);
        const sec_of_day: u32 = @intCast(@mod(local_sec, 86400));

        const minute: u6 = @intCast(@divTrunc(sec_of_day, 60) % 60);
        const hour: u5 = @intCast(@divTrunc(sec_of_day, 3600));

        if ((self.minutes & (@as(u64, 1) << minute)) == 0) return false;
        if ((self.hours & (@as(u32, 1) << hour)) == 0) return false;

        const civil = civilFromEpochDays(days_since_epoch);
        if ((self.months & (@as(u16, 1) << civil.month)) == 0) return false;

        // 1970-01-01 was Thursday (4)
        const dow_val: u3 = @intCast(@mod(days_since_epoch + 4, 7));

        const dom_match = (self.dom & (@as(u32, 1) << civil.day)) != 0;
        const dow_match = (self.dow & (@as(u8, 1) << dow_val)) != 0;

        if (!self.dom_wildcard and !self.dow_wildcard) {
            return dom_match or dow_match;
        }
        return dom_match and dow_match;
    }
};

const CivilDate = struct {
    month: u4, // 1..12
    day: u5, // 1..31
};

fn civilFromEpochDays(days_since_epoch: i64) CivilDate {
    const z = days_since_epoch + 719468;
    const era: i64 = @divFloor(z, 146097);
    const doe: u64 = @intCast(z - era * 146097);
    const yoe: u64 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u64 = (5 * doy + 2) / 153;
    const d: u5 = @intCast(doy - (153 * mp + 2) / 5 + 1);
    const m: u4 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    return .{ .month = m, .day = d };
}

fn FieldResult(comptime MaskT: type) type {
    return struct {
        mask: MaskT,
        is_wildcard: bool,
    };
}

fn parseField(
    comptime MaskT: type,
    raw: []const u8,
    min_val: u8,
    max_val: u8,
    allow_dow_7: bool,
    name_fn: ?*const fn ([]const u8) ?u8,
) CronError!FieldResult(MaskT) {
    if (raw.len == 0) return error.InvalidCronField;

    const ShiftT = std.math.Log2Int(MaskT);
    var mask: MaskT = 0;
    const is_wildcard = std.mem.eql(u8, raw, "*");

    var parts = std.mem.splitScalar(u8, raw, ',');
    while (parts.next()) |part| {
        if (part.len == 0) return error.InvalidCronField;

        var range_str = part;
        var step: u8 = 1;
        if (std.mem.indexOfScalar(u8, part, '/')) |slash_idx| {
            range_str = part[0..slash_idx];
            const step_str = part[slash_idx + 1 ..];
            step = std.fmt.parseInt(u8, step_str, 10) catch return error.InvalidCronField;
            if (step == 0) return error.InvalidCronField;
            if (range_str.len == 0) return error.InvalidCronField;
        }

        var lo: u8 = undefined;
        var hi: u8 = undefined;

        if (std.mem.eql(u8, range_str, "*")) {
            lo = min_val;
            hi = max_val;
        } else if (std.mem.indexOfScalar(u8, range_str, '-')) |dash_idx| {
            const lo_s = range_str[0..dash_idx];
            const hi_s = range_str[dash_idx + 1 ..];
            lo = try parseAtom(lo_s, min_val, max_val, allow_dow_7, name_fn);
            hi = try parseAtom(hi_s, min_val, max_val, allow_dow_7, name_fn);
            if (lo > hi) return error.InvalidCronField;
        } else {
            const v = try parseAtom(range_str, min_val, max_val, allow_dow_7, name_fn);
            lo = v;
            hi = if (std.mem.indexOfScalar(u8, part, '/') != null) max_val else v;
        }

        var cur: u16 = lo;
        while (cur <= hi) : (cur += step) {
            const mapped: u8 = if (allow_dow_7 and cur == 7) 0 else @intCast(cur);
            mask |= (@as(MaskT, 1) << @as(ShiftT, @intCast(mapped)));
        }
    }

    return .{ .mask = mask, .is_wildcard = is_wildcard };
}

fn parseAtom(
    s: []const u8,
    min_val: u8,
    max_val: u8,
    allow_dow_7: bool,
    name_fn: ?*const fn ([]const u8) ?u8,
) CronError!u8 {
    if (name_fn) |f| {
        if (f(s)) |v| return v;
    }
    const v = std.fmt.parseInt(u8, s, 10) catch return error.InvalidCronField;
    if (allow_dow_7 and v == 7) return 0;
    if (v < min_val or v > max_val) return error.InvalidCronField;
    return v;
}

fn parseMonthName(s: []const u8) ?u8 {
    const names = [_][]const u8{
        "jan", "feb", "mar", "apr", "may", "jun",
        "jul", "aug", "sep", "oct", "nov", "dec",
    };
    for (names, 1..) |n, idx| {
        if (std.ascii.eqlIgnoreCase(s, n)) return @intCast(idx);
    }
    return null;
}

fn parseDowName(s: []const u8) ?u8 {
    const names = [_][]const u8{ "sun", "mon", "tue", "wed", "thu", "fri", "sat" };
    for (names, 0..) |n, idx| {
        if (std.ascii.eqlIgnoreCase(s, n)) return @intCast(idx);
    }
    return null;
}

pub fn resolveTimezoneOffset(tz: []const u8) CronError!i32 {
    const trimmed = std.mem.trim(u8, tz, " \t");
    if (trimmed.len == 0) return error.UnknownTimezone;

    if (std.ascii.eqlIgnoreCase(trimmed, "UTC") or
        std.ascii.eqlIgnoreCase(trimmed, "GMT") or
        std.ascii.eqlIgnoreCase(trimmed, "Z") or
        std.ascii.eqlIgnoreCase(trimmed, "Etc/UTC") or
        std.ascii.eqlIgnoreCase(trimmed, "Etc/GMT"))
    {
        return 0;
    }

    // Check fixed offset formats: +03:00, -05:00, +0300, UTC+3, UTC-5, UTC+03:00
    var off_str = trimmed;
    if (std.ascii.startsWithIgnoreCase(trimmed, "UTC") or std.ascii.startsWithIgnoreCase(trimmed, "GMT")) {
        off_str = trimmed[3..];
    }
    if (off_str.len >= 2 and (off_str[0] == '+' or off_str[0] == '-')) {
        if (parseUtcOffsetString(off_str)) |secs| return secs;
    }

    const TableEntry = struct { name: []const u8, offset_secs: i32 };
    const common_zones = [_]TableEntry{
        .{ .name = "Europe/Moscow", .offset_secs = 3 * 3600 },
        .{ .name = "Europe/Minsk", .offset_secs = 3 * 3600 },
        .{ .name = "Europe/Istanbul", .offset_secs = 3 * 3600 },
        .{ .name = "Europe/Samara", .offset_secs = 4 * 3600 },
        .{ .name = "Asia/Dubai", .offset_secs = 4 * 3600 },
        .{ .name = "Asia/Yekaterinburg", .offset_secs = 5 * 3600 },
        .{ .name = "Asia/Kolkata", .offset_secs = 5 * 3600 + 1800 },
        .{ .name = "Asia/Bangkok", .offset_secs = 7 * 3600 },
        .{ .name = "Asia/Shanghai", .offset_secs = 8 * 3600 },
        .{ .name = "Asia/Hong_Kong", .offset_secs = 8 * 3600 },
        .{ .name = "Asia/Singapore", .offset_secs = 8 * 3600 },
        .{ .name = "Asia/Taipei", .offset_secs = 8 * 3600 },
        .{ .name = "Asia/Tokyo", .offset_secs = 9 * 3600 },
        .{ .name = "Asia/Seoul", .offset_secs = 9 * 3600 },
        .{ .name = "Europe/London", .offset_secs = 0 },
        .{ .name = "Europe/Berlin", .offset_secs = 3600 },
        .{ .name = "Europe/Paris", .offset_secs = 3600 },
        .{ .name = "America/New_York", .offset_secs = -5 * 3600 },
        .{ .name = "America/Chicago", .offset_secs = -6 * 3600 },
        .{ .name = "America/Denver", .offset_secs = -7 * 3600 },
        .{ .name = "America/Los_Angeles", .offset_secs = -8 * 3600 },
        .{ .name = "MSK", .offset_secs = 3 * 3600 },
        .{ .name = "EST", .offset_secs = -5 * 3600 },
        .{ .name = "PST", .offset_secs = -8 * 3600 },
        .{ .name = "JST", .offset_secs = 9 * 3600 },
        .{ .name = "CST", .offset_secs = 8 * 3600 },
    };

    for (common_zones) |entry| {
        if (std.mem.eql(u8, trimmed, entry.name)) return entry.offset_secs;
    }

    return error.UnknownTimezone;
}

fn parseUtcOffsetString(s: []const u8) ?i32 {
    if (s.len < 2) return null;
    const sign: i32 = switch (s[0]) {
        '+' => 1,
        '-' => -1,
        else => return null,
    };
    const rest = s[1..];
    var hours: i32 = 0;
    var mins: i32 = 0;
    if (std.mem.indexOfScalar(u8, rest, ':')) |colon| {
        hours = std.fmt.parseInt(i32, rest[0..colon], 10) catch return null;
        mins = std.fmt.parseInt(i32, rest[colon + 1 ..], 10) catch return null;
    } else if (rest.len == 4) {
        hours = std.fmt.parseInt(i32, rest[0..2], 10) catch return null;
        mins = std.fmt.parseInt(i32, rest[2..4], 10) catch return null;
    } else {
        hours = std.fmt.parseInt(i32, rest, 10) catch return null;
    }
    if (hours < 0 or hours > 14 or mins < 0 or mins >= 60) return null;
    return sign * (hours * 3600 + mins * 60);
}

/// Reads `/etc/localtime` (TZif v1/v2/v3) to determine the local UTC offset in seconds at `unix_sec`.
/// Falls back to 0 (UTC) if `/etc/localtime` is unavailable or invalid.
pub fn localUtcOffsetSeconds(allocator: std.mem.Allocator, io: std.Io, unix_sec: i64) i32 {
    const data = std.Io.Dir.cwd().readFileAlloc(io, "/etc/localtime", allocator, .limited(256 * 1024)) catch return 0;
    defer allocator.free(data);
    return parseTzifOffset(data, unix_sec) orelse 0;
}

fn parseTzifOffset(data: []const u8, unix_sec: i64) ?i32 {
    if (data.len < 44 or !std.mem.eql(u8, data[0..4], "TZif")) return null;
    const version = data[4];

    const v1_ttisutcnt = readBeU32(data[20..24]);
    const v1_ttisstdcnt = readBeU32(data[24..28]);
    const v1_leapcnt = readBeU32(data[28..32]);
    const v1_timecnt = readBeU32(data[32..36]);
    const v1_typecnt = readBeU32(data[36..40]);
    const v1_charcnt = readBeU32(data[40..44]);

    if (version == '2' or version == '3') {
        const v1_body: usize = @as(usize, v1_timecnt) * 5 +
            @as(usize, v1_typecnt) * 6 +
            @as(usize, v1_charcnt) +
            @as(usize, v1_leapcnt) * 8 +
            @as(usize, v1_ttisstdcnt) +
            @as(usize, v1_ttisutcnt);
        const h2_off = 44 + v1_body;
        if (h2_off + 44 <= data.len and std.mem.eql(u8, data[h2_off .. h2_off + 4], "TZif")) {
            const timecnt = readBeU32(data[h2_off + 32 .. h2_off + 36]);
            const typecnt = readBeU32(data[h2_off + 36 .. h2_off + 40]);
            if (typecnt == 0) return null;
            const trans_start = h2_off + 44;
            const types_idx_start = trans_start + @as(usize, timecnt) * 8;
            const ttinfo_start = types_idx_start + @as(usize, timecnt);
            if (ttinfo_start + @as(usize, typecnt) * 6 > data.len) return null;

            var chosen_type: u8 = 0;
            var i: usize = 0;
            while (i < timecnt) : (i += 1) {
                const t_off = trans_start + i * 8;
                const t = readBeI64(data[t_off .. t_off + 8]);
                if (t <= unix_sec) {
                    chosen_type = data[types_idx_start + i];
                } else {
                    break;
                }
            }
            if (chosen_type >= typecnt) chosen_type = 0;
            const info_off = ttinfo_start + @as(usize, chosen_type) * 6;
            return readBeI32(data[info_off .. info_off + 4]);
        }
    }

    if (v1_typecnt == 0) return null;
    const trans_start: usize = 44;
    const types_idx_start = trans_start + @as(usize, v1_timecnt) * 4;
    const ttinfo_start = types_idx_start + @as(usize, v1_timecnt);
    if (ttinfo_start + @as(usize, v1_typecnt) * 6 > data.len) return null;

    var chosen_type: u8 = 0;
    var i: usize = 0;
    while (i < v1_timecnt) : (i += 1) {
        const t_off = trans_start + i * 4;
        const t: i64 = readBeI32(data[t_off .. t_off + 4]);
        if (t <= unix_sec) {
            chosen_type = data[types_idx_start + i];
        } else {
            break;
        }
    }
    if (chosen_type >= v1_typecnt) chosen_type = 0;
    const info_off = ttinfo_start + @as(usize, chosen_type) * 6;
    return readBeI32(data[info_off .. info_off + 4]);
}

fn readBeU32(bytes: []const u8) u32 {
    return std.mem.readInt(u32, bytes[0..4], .big);
}

fn readBeI32(bytes: []const u8) i32 {
    return std.mem.readInt(i32, bytes[0..4], .big);
}

fn readBeI64(bytes: []const u8) i64 {
    return std.mem.readInt(i64, bytes[0..8], .big);
}

pub fn formatRfc3339Utc(buf: *[32]u8, unix_sec: i64) []const u8 {
    const clamped: u64 = if (unix_sec < 0) 0 else @intCast(unix_sec);
    const epoch_secs = std.time.epoch.EpochSeconds{ .secs = clamped };
    const epoch_day = epoch_secs.getEpochDay();
    const day_secs = epoch_secs.getDaySeconds();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();

    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        month_day.month.numeric(),
        @as(u8, month_day.day_index) + 1,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
        day_secs.getSecondsIntoMinute(),
    }) catch unreachable;
}

/// Parses RFC3339 timestamp (`YYYY-MM-DDTHH:MM:SS[Z|+HH:MM|-HH:MM]`) into Unix seconds.
pub fn parseRfc3339Unix(ts: []const u8) ?i64 {
    if (ts.len < 19) return null;
    const year = std.fmt.parseInt(i64, ts[0..4], 10) catch return null;
    if (ts[4] != '-' or ts[7] != '-' or (ts[10] != 'T' and ts[10] != ' ')) return null;
    const month = std.fmt.parseInt(u8, ts[5..7], 10) catch return null;
    const day = std.fmt.parseInt(u8, ts[8..10], 10) catch return null;
    if (ts[13] != ':' or ts[16] != ':') return null;
    const hour = std.fmt.parseInt(i64, ts[11..13], 10) catch return null;
    const min = std.fmt.parseInt(i64, ts[14..16], 10) catch return null;
    const sec = std.fmt.parseInt(i64, ts[17..19], 10) catch return null;

    if (month < 1 or month > 12 or day < 1 or day > 31) return null;

    var tz_offset: i64 = 0;
    var rest = ts[19..];
    if (rest.len > 0 and rest[0] == '.') {
        var end: usize = 1;
        while (end < rest.len and std.ascii.isDigit(rest[end])) : (end += 1) {}
        rest = rest[end..];
    }
    if (rest.len > 0) {
        if (rest[0] == 'Z' or rest[0] == 'z') {
            tz_offset = 0;
        } else if (rest[0] == '+' or rest[0] == '-') {
            tz_offset = parseUtcOffsetString(rest) orelse return null;
        }
    }

    const days = daysFromCivil(year, month, day);
    return days * 86400 + hour * 3600 + min * 60 + sec - tz_offset;
}

fn daysFromCivil(year_in: i64, month: u8, day: u8) i64 {
    const y = year_in - @intFromBool(month <= 2);
    const era: i64 = @divFloor(y, 400);
    const yoe: u64 = @intCast(y - era * 400);
    const m: u64 = month;
    const doy: u64 = (153 * (if (m > 2) m - 3 else m + 9) + 2) / 5 + day - 1;
    const doe: u64 = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + @as(i64, @intCast(doe)) - 719468;
}

const CronJobJson = struct {
    id: []const u8 = "",
    project: []const u8 = "",
    session_key: []const u8 = "",
    cron_expr: []const u8 = "",
    prompt: []const u8 = "",
    exec: []const u8 = "",
    description: []const u8 = "",
    enabled: ?bool = null,
    silent: ?bool = null,
    created_at: []const u8 = "",
    last_run: []const u8 = "",
    last_error: []const u8 = "",
};

pub const CronStore = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    store_path: []u8,
    mutex: std.Io.Mutex = .init,
    jobs: std.ArrayList(types.CronJob) = .empty,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, data_dir: []const u8) !CronStore {
        const path = try std.fs.path.join(allocator, &.{ data_dir, "crons", "jobs.json" });
        return .{
            .allocator = allocator,
            .io = io,
            .store_path = path,
        };
    }

    pub fn initWithPath(allocator: std.mem.Allocator, io: std.Io, jobs_path: []const u8) !CronStore {
        return .{
            .allocator = allocator,
            .io = io,
            .store_path = try allocator.dupe(u8, jobs_path),
        };
    }

    pub fn deinit(self: *CronStore) void {
        self.clearLocked();
        self.allocator.free(self.store_path);
    }

    fn clearLocked(self: *CronStore) void {
        for (self.jobs.items) |*j| self.freeJobOwned(j);
        self.jobs.deinit(self.allocator);
        self.jobs = .empty;
    }

    fn freeJobOwned(self: *CronStore, j: *types.CronJob) void {
        freeJobWithAllocator(self.allocator, j);
    }

    fn dupeOrEmpty(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
        if (s.len == 0) return "";
        return allocator.dupe(u8, s);
    }

    fn cloneJob(allocator: std.mem.Allocator, j: types.CronJob) !types.CronJob {
        var out: types.CronJob = .{
            .id = try dupeOrEmpty(allocator, j.id),
            .project = "",
            .session_key = "",
            .cron_expr = "",
            .enabled = j.enabled,
            .silent = j.silent,
        };
        errdefer freeJobWithAllocator(allocator, &out);

        out.project = try dupeOrEmpty(allocator, j.project);
        out.session_key = try dupeOrEmpty(allocator, j.session_key);
        out.cron_expr = try dupeOrEmpty(allocator, j.cron_expr);
        out.prompt = try dupeOrEmpty(allocator, j.prompt);
        out.exec = try dupeOrEmpty(allocator, j.exec);
        out.description = try dupeOrEmpty(allocator, j.description);
        out.created_at = try dupeOrEmpty(allocator, j.created_at);
        out.last_run = try dupeOrEmpty(allocator, j.last_run);
        out.last_error = try dupeOrEmpty(allocator, j.last_error);
        return out;
    }

    pub fn freeJob(allocator: std.mem.Allocator, job: *types.CronJob) void {
        freeJobWithAllocator(allocator, job);
    }

    pub fn freeJobs(allocator: std.mem.Allocator, jobs: []types.CronJob) void {
        for (jobs) |*j| freeJobWithAllocator(allocator, j);
        allocator.free(jobs);
    }

    pub fn load(self: *CronStore) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const data = std.Io.Dir.cwd().readFileAlloc(
            self.io,
            self.store_path,
            self.allocator,
            .limited(16 * 1024 * 1024),
        ) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer self.allocator.free(data);

        const trimmed = std.mem.trim(u8, data, " \t\r\n");
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "null")) {
            self.clearLocked();
            return;
        }

        var parsed = try std.json.parseFromSlice([]CronJobJson, self.allocator, trimmed, .{
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();

        self.clearLocked();
        errdefer self.clearLocked();

        for (parsed.value) |raw| {
            const job = try cloneJob(self.allocator, .{
                .id = raw.id,
                .project = raw.project,
                .session_key = raw.session_key,
                .cron_expr = raw.cron_expr,
                .prompt = raw.prompt,
                .exec = raw.exec,
                .description = raw.description,
                .enabled = raw.enabled orelse true,
                .silent = raw.silent orelse false,
                .created_at = raw.created_at,
                .last_run = raw.last_run,
                .last_error = raw.last_error,
            });
            try self.jobs.append(self.allocator, job);
        }
    }

    pub fn saveAtomic(self: *CronStore) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.saveAtomicLocked();
    }

    fn saveAtomicLocked(self: *CronStore) !void {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();

        var jw: std.json.Stringify = .{
            .writer = &out.writer,
            .options = .{ .whitespace = .indent_2 },
        };
        try jw.write(self.jobs.items);

        if (std.fs.path.dirname(self.store_path)) |parent| {
            if (parent.len > 0) {
                try std.Io.Dir.cwd().createDirPath(self.io, parent);
            }
        }

        const dir_path = std.fs.path.dirname(self.store_path) orelse ".";
        const base_name = std.fs.path.basename(self.store_path);
        var dir = try std.Io.Dir.cwd().openDir(self.io, dir_path, .{});
        defer dir.close(self.io);

        var atomic = try dir.createFileAtomic(self.io, base_name, .{ .replace = true });
        defer atomic.deinit(self.io);

        try atomic.file.writeStreamingAll(self.io, out.written());
        try atomic.replace(self.io);
    }

    pub fn list(self: *CronStore, allocator: std.mem.Allocator) ![]types.CronJob {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var out: std.ArrayList(types.CronJob) = .empty;
        errdefer {
            for (out.items) |*j| freeJobWithAllocator(allocator, j);
            out.deinit(allocator);
        }

        for (self.jobs.items) |j| {
            try out.append(allocator, try cloneJob(allocator, j));
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn add(self: *CronStore, job_in: types.CronJob) ![]u8 {
        _ = try CronExpr.parse(job_in.cron_expr);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var id_buf: [8]u8 = undefined;
        const id_slice: []const u8 = if (job_in.id.len > 0) job_in.id else blk: {
            var rand_bytes: [4]u8 = undefined;
            self.io.random(&rand_bytes);
            id_buf = std.fmt.bytesToHex(rand_bytes, .lower);
            break :blk &id_buf;
        };

        var ts_buf: [32]u8 = undefined;
        const created_at: []const u8 = if (job_in.created_at.len > 0) job_in.created_at else blk: {
            const now_sec = std.Io.Timestamp.now(self.io, .real).toSeconds();
            break :blk formatRfc3339Utc(&ts_buf, now_sec);
        };

        var copy_in = job_in;
        copy_in.id = id_slice;
        copy_in.created_at = created_at;

        var owned = try cloneJob(self.allocator, copy_in);
        errdefer self.freeJobOwned(&owned);

        const ret_id = try self.allocator.dupe(u8, owned.id);
        errdefer self.allocator.free(ret_id);

        try self.jobs.append(self.allocator, owned);
        errdefer {
            var popped = self.jobs.pop().?;
            self.freeJobOwned(&popped);
        }

        try self.saveAtomicLocked();
        return ret_id;
    }

    pub fn delete(self: *CronStore, id: []const u8) !bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        for (self.jobs.items, 0..) |*j, idx| {
            if (std.mem.eql(u8, j.id, id)) {
                var removed = self.jobs.orderedRemove(idx);
                self.freeJobOwned(&removed);
                try self.saveAtomicLocked();
                return true;
            }
        }
        return false;
    }

    pub fn setEnabled(self: *CronStore, id: []const u8, enabled: bool) !bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        for (self.jobs.items) |*j| {
            if (std.mem.eql(u8, j.id, id)) {
                j.enabled = enabled;
                try self.saveAtomicLocked();
                return true;
            }
        }
        return false;
    }

    pub fn markRun(self: *CronStore, id: []const u8, now_unix: i64, err_msg: []const u8) !bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        for (self.jobs.items) |*j| {
            if (std.mem.eql(u8, j.id, id)) {
                var ts_buf: [32]u8 = undefined;
                const ts = formatRfc3339Utc(&ts_buf, now_unix);
                const new_last_run = try self.allocator.dupe(u8, ts);
                errdefer self.allocator.free(new_last_run);
                const new_last_err = try dupeOrEmpty(self.allocator, err_msg);

                if (j.last_run.len > 0) self.allocator.free(j.last_run);
                j.last_run = new_last_run;

                if (j.last_error.len > 0) self.allocator.free(j.last_error);
                j.last_error = new_last_err;

                try self.saveAtomicLocked();
                return true;
            }
        }
        return false;
    }

    pub fn get(self: *CronStore, allocator: std.mem.Allocator, id: []const u8) !?types.CronJob {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        for (self.jobs.items) |j| {
            if (std.mem.eql(u8, j.id, id)) {
                return try cloneJob(allocator, j);
            }
        }
        return null;
    }

    pub fn dueJobs(self: *CronStore, allocator: std.mem.Allocator, now_unix: i64) ![]types.CronJob {
        const local_offset = localUtcOffsetSeconds(self.allocator, self.io, now_unix);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var out: std.ArrayList(types.CronJob) = .empty;
        errdefer {
            for (out.items) |*j| freeJobWithAllocator(allocator, j);
            out.deinit(allocator);
        }

        const now_minute = @divFloor(now_unix, 60);
        for (self.jobs.items) |j| {
            if (!j.enabled) continue;
            const parsed = CronExpr.parse(j.cron_expr) catch continue;
            if (!parsed.matchesWithFallbackOffset(now_unix, local_offset)) continue;

            if (j.last_run.len > 0) {
                if (parseRfc3339Unix(j.last_run)) |last_unix| {
                    if (@divFloor(last_unix, 60) == now_minute) continue;
                }
            }
            try out.append(allocator, try cloneJob(allocator, j));
        }

        return out.toOwnedSlice(allocator);
    }
};

fn freeJobWithAllocator(allocator: std.mem.Allocator, j: *types.CronJob) void {
    if (j.id.len > 0) allocator.free(j.id);
    if (j.project.len > 0) allocator.free(j.project);
    if (j.session_key.len > 0) allocator.free(j.session_key);
    if (j.cron_expr.len > 0) allocator.free(j.cron_expr);
    if (j.prompt.len > 0) allocator.free(j.prompt);
    if (j.exec.len > 0) allocator.free(j.exec);
    if (j.description.len > 0) allocator.free(j.description);
    if (j.created_at.len > 0) allocator.free(j.created_at);
    if (j.last_run.len > 0) allocator.free(j.last_run);
    if (j.last_error.len > 0) allocator.free(j.last_error);
    j.* = undefined;
}

test "CronExpr.parse and matches for CRON_TZ=Europe/Moscow and standard patterns" {
    // 2026-12-17 18:07:00 UTC == 2026-12-17 21:07:00 Europe/Moscow (UTC+3)
    const days_2026_12_17 = daysFromCivil(2026, 12, 17);
    const utc_18_07 = days_2026_12_17 * 86400 + 18 * 3600 + 7 * 60;

    const msk_expr = try CronExpr.parse("CRON_TZ=Europe/Moscow 7 21 * * *");
    try std.testing.expect(msk_expr.matches(utc_18_07));
    try std.testing.expect(!msk_expr.matches(utc_18_07 + 60));
    try std.testing.expect(!msk_expr.matches(utc_18_07 - 3600));

    // 0 15,20 * * *
    const list_expr = try CronExpr.parse("CRON_TZ=UTC 0 15,20 * * *");
    const utc_15_00 = days_2026_12_17 * 86400 + 15 * 3600;
    const utc_20_00 = days_2026_12_17 * 86400 + 20 * 3600;
    const utc_16_00 = days_2026_12_17 * 86400 + 16 * 3600;
    try std.testing.expect(list_expr.matches(utc_15_00));
    try std.testing.expect(list_expr.matches(utc_20_00));
    try std.testing.expect(!list_expr.matches(utc_16_00));

    // 0 11 1,15 * *
    const dom_expr = try CronExpr.parse("0 11 1,15 * *");
    const dec_01_11_00 = daysFromCivil(2026, 12, 1) * 86400 + 11 * 3600;
    const dec_15_11_00 = daysFromCivil(2026, 12, 15) * 86400 + 11 * 3600;
    const dec_16_11_00 = daysFromCivil(2026, 12, 16) * 86400 + 11 * 3600;
    try std.testing.expect(dom_expr.matches(dec_01_11_00));
    try std.testing.expect(dom_expr.matches(dec_15_11_00));
    try std.testing.expect(!dom_expr.matches(dec_16_11_00));

    // */15 * * * *
    const step_expr = try CronExpr.parse("*/15 * * * *");
    try std.testing.expect(step_expr.matches(days_2026_12_17 * 86400 + 0 * 60));
    try std.testing.expect(step_expr.matches(days_2026_12_17 * 86400 + 15 * 60));
    try std.testing.expect(step_expr.matches(days_2026_12_17 * 86400 + 30 * 60));
    try std.testing.expect(step_expr.matches(days_2026_12_17 * 86400 + 45 * 60));
    try std.testing.expect(!step_expr.matches(days_2026_12_17 * 86400 + 14 * 60));

    // Range + weekday: 30 9 * * 1-5 (2026-12-17 is Thursday = 4; 2026-12-19 is Saturday = 6)
    const wd_expr = try CronExpr.parse("30 9 * * 1-5");
    try std.testing.expect(wd_expr.matches(daysFromCivil(2026, 12, 17) * 86400 + 9 * 3600 + 30 * 60));
    try std.testing.expect(!wd_expr.matches(daysFromCivil(2026, 12, 19) * 86400 + 9 * 3600 + 30 * 60));
}

test "CronStore persistence, cc-connect JSON compatibility, dueJobs, delete, setEnabled" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const abs_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(abs_dir);

    // Seed cc-connect crons/jobs.json with extra fields & silent: null
    try tmp.dir.createDirPath(std.testing.io, "crons");
    const seed =
        \\[
        \\  {
        \\    "id": "deadbeef",
        \\    "project": "alpha",
        \\    "session_key": "telegram:123:456",
        \\    "cron_expr": "CRON_TZ=Europe/Moscow 7 21 * * *",
        \\    "prompt": "evening summary",
        \\    "description": "daily",
        \\    "enabled": true,
        \\    "silent": null,
        \\    "mute": false,
        \\    "session_mode": "reuse",
        \\    "created_at": "2026-12-01T10:00:00Z"
        \\  }
        \\]
    ;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "crons/jobs.json", .data = seed });

    var store = try CronStore.init(std.testing.allocator, std.testing.io, abs_dir);
    defer store.deinit();
    try store.load();

    const initial = try store.list(std.testing.allocator);
    defer CronStore.freeJobs(std.testing.allocator, initial);
    try std.testing.expectEqual(@as(usize, 1), initial.len);
    try std.testing.expectEqualStrings("deadbeef", initial[0].id);
    try std.testing.expect(!initial[0].silent);

    // Add a new job (auto-generates 8-hex ID)
    const new_id = try store.add(.{
        .id = "",
        .project = "alpha",
        .session_key = "telegram:123:456",
        .cron_expr = "*/15 * * * *",
        .prompt = "check status",
        .enabled = true,
    });
    defer std.testing.allocator.free(new_id);
    try std.testing.expectEqual(@as(usize, 8), new_id.len);

    // Check dueJobs at 2026-12-17T18:07:00Z (deadbeef due, new_id not due)
    const t_18_07 = daysFromCivil(2026, 12, 17) * 86400 + 18 * 3600 + 7 * 60;
    const due1 = try store.dueJobs(std.testing.allocator, t_18_07);
    defer CronStore.freeJobs(std.testing.allocator, due1);
    try std.testing.expectEqual(@as(usize, 1), due1.len);
    try std.testing.expectEqualStrings("deadbeef", due1[0].id);

    // Mark run at t_18_07 -> shouldn't fire again in same minute
    try std.testing.expect(try store.markRun("deadbeef", t_18_07, ""));
    const due2 = try store.dueJobs(std.testing.allocator, t_18_07 + 30);
    defer CronStore.freeJobs(std.testing.allocator, due2);
    try std.testing.expectEqual(@as(usize, 0), due2.len);

    // Disable new_id, reload in a new store, verify persisted
    try std.testing.expect(try store.setEnabled(new_id, false));

    var reloaded = try CronStore.init(std.testing.allocator, std.testing.io, abs_dir);
    defer reloaded.deinit();
    try reloaded.load();

    var fetched = (try reloaded.get(std.testing.allocator, new_id)).?;
    defer CronStore.freeJob(std.testing.allocator, &fetched);
    try std.testing.expect(!fetched.enabled);

    try std.testing.expect(try reloaded.delete("deadbeef"));
    try std.testing.expect((try reloaded.get(std.testing.allocator, "deadbeef")) == null);
}
