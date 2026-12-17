const std = @import("std");
pub const types = @import("types.zig");

pub const max_history_entries: usize = 100;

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

fn currentTimestampAlloc(io: std.Io, allocator: std.mem.Allocator) ![]const u8 {
    const ts = std.Io.Timestamp.now(io, .real);
    var buf: [32]u8 = undefined;
    const formatted = formatRfc3339Utc(&buf, ts.toSeconds());
    return allocator.dupe(u8, formatted);
}

fn sanitizeProjectName(allocator: std.mem.Allocator, project_name: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, project_name, " \t\r\n");
    const src = if (trimmed.len == 0) "default" else trimmed;
    var out = try allocator.alloc(u8, src.len);
    for (src, 0..) |c, i| {
        out[i] = switch (c) {
            '\\', '/', ':', '*', '?', '"', '<', '>', '|' => '_',
            else => c,
        };
    }
    return out;
}

/// Builds `<data_dir>/sessions/<project_name>_<8hex>.json` using SHA-256 of `project_name`.
pub fn projectSessionPath(allocator: std.mem.Allocator, data_dir: []const u8, project_name: []const u8) ![]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(project_name, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..4], .lower);

    const safe_name = try sanitizeProjectName(allocator, project_name);
    defer allocator.free(safe_name);

    const filename = try std.fmt.allocPrint(allocator, "{s}_{s}.json", .{ safe_name, hex[0..] });
    defer allocator.free(filename);

    return std.fs.path.join(allocator, &.{ data_dir, "sessions", filename });
}

/// Builds `<data_dir>/sessions/<project_name>_<8hex>.json` using SHA-256 of `work_dir`
/// (matching cc-connect's `sessionStorePath` layout).
pub fn projectSessionPathForWorkDir(
    allocator: std.mem.Allocator,
    data_dir: []const u8,
    project_name: []const u8,
    work_dir: []const u8,
) ![]u8 {
    const safe_name = try sanitizeProjectName(allocator, project_name);
    defer allocator.free(safe_name);

    if (work_dir.len == 0) {
        const filename = try std.fmt.allocPrint(allocator, "{s}.json", .{safe_name});
        defer allocator.free(filename);
        return std.fs.path.join(allocator, &.{ data_dir, "sessions", filename });
    }

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(work_dir, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..4], .lower);

    const filename = try std.fmt.allocPrint(allocator, "{s}_{s}.json", .{ safe_name, hex[0..] });
    defer allocator.free(filename);

    return std.fs.path.join(allocator, &.{ data_dir, "sessions", filename });
}

pub const SessionStore = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    store_path: []u8,
    mutex: std.Io.Mutex = .init,
    sessions: std.StringHashMapUnmanaged(*types.SessionRecord) = .empty,
    active_sessions: std.StringHashMapUnmanaged([]const u8) = .empty,
    user_sessions: std.StringHashMapUnmanaged(std.ArrayList([]const u8)) = .empty,
    counter: u64 = 0,
    max_history: usize = max_history_entries,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, store_path: []const u8) !SessionStore {
        return .{
            .allocator = allocator,
            .io = io,
            .store_path = try allocator.dupe(u8, store_path),
        };
    }

    pub fn deinit(self: *SessionStore) void {
        self.clearLocked();
        self.allocator.free(self.store_path);
    }

    fn clearLocked(self: *SessionStore) void {
        var sit = self.sessions.iterator();
        while (sit.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.freeRecord(entry.value_ptr.*);
        }
        self.sessions.deinit(self.allocator);
        self.sessions = .empty;

        var ait = self.active_sessions.iterator();
        while (ait.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.active_sessions.deinit(self.allocator);
        self.active_sessions = .empty;

        var uit = self.user_sessions.iterator();
        while (uit.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            for (entry.value_ptr.items) |sid| {
                self.allocator.free(sid);
            }
            entry.value_ptr.deinit(self.allocator);
        }
        self.user_sessions.deinit(self.allocator);
        self.user_sessions = .empty;
        self.counter = 0;
    }

    fn freeRecord(self: *SessionStore, rec: *types.SessionRecord) void {
        if (rec.id.len > 0) self.allocator.free(rec.id);
        if (rec.name.len > 0) self.allocator.free(rec.name);
        if (rec.agent_session_id.len > 0) self.allocator.free(rec.agent_session_id);
        if (rec.agent_type.len > 0) self.allocator.free(rec.agent_type);
        if (rec.updated_at.len > 0) self.allocator.free(rec.updated_at);
        for (rec.past_agent_session_ids) |id| {
            if (id.len > 0) self.allocator.free(id);
        }
        if (rec.past_agent_session_ids.len > 0) self.allocator.free(rec.past_agent_session_ids);
        for (rec.history) |h| {
            if (h.role.len > 0) self.allocator.free(h.role);
            if (h.content.len > 0) self.allocator.free(h.content);
            if (h.timestamp.len > 0) self.allocator.free(h.timestamp);
        }
        if (rec.history.len > 0) self.allocator.free(rec.history);
        self.allocator.destroy(rec);
    }

    fn dupeOrEmpty(self: *SessionStore, s: []const u8) ![]const u8 {
        if (s.len == 0) return "";
        return self.allocator.dupe(u8, s);
    }

    pub fn load(self: *SessionStore) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.store_path.len == 0) return;

        const data = std.Io.Dir.cwd().readFileAlloc(
            self.io,
            self.store_path,
            self.allocator,
            .limited(64 * 1024 * 1024),
        ) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer self.allocator.free(data);

        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, data, .{});
        defer parsed.deinit();

        if (parsed.value != .object) return error.InvalidSessionJson;
        const root = parsed.value.object;

        self.clearLocked();
        errdefer self.clearLocked();

        var max_seen_id: u64 = 0;

        if (root.get("sessions")) |sessions_val| {
            if (sessions_val != .object) return error.InvalidSessionJson;
            var it = sessions_val.object.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.* != .object) continue;
                const obj = entry.value_ptr.object;

                const rec = try self.allocator.create(types.SessionRecord);
                rec.* = .{ .id = "" };
                var rec_owned = false;
                errdefer if (!rec_owned) self.freeRecord(rec);

                const id_src = jsonGetString(obj, "id") orelse entry.key_ptr.*;
                rec.id = try self.dupeOrEmpty(id_src);
                rec.name = try self.dupeOrEmpty(jsonGetString(obj, "name") orelse "default");
                rec.agent_session_id = blk: {
                    const aid = jsonGetString(obj, "agent_session_id") orelse "";
                    if (std.mem.eql(u8, aid, "__continue__")) break :blk "";
                    break :blk try self.dupeOrEmpty(aid);
                };
                rec.agent_type = try self.dupeOrEmpty(jsonGetString(obj, "agent_type") orelse "");
                rec.updated_at = try self.dupeOrEmpty(jsonGetString(obj, "updated_at") orelse "");

                if (obj.get("past_agent_session_ids")) |past_val| {
                    if (past_val == .array) {
                        var past_list: std.ArrayList([]const u8) = .empty;
                        errdefer {
                            for (past_list.items) |s| if (s.len > 0) self.allocator.free(s);
                            past_list.deinit(self.allocator);
                        }
                        for (past_val.array.items) |item| {
                            if (item == .string and item.string.len > 0) {
                                try past_list.append(self.allocator, try self.allocator.dupe(u8, item.string));
                            }
                        }
                        rec.past_agent_session_ids = try past_list.toOwnedSlice(self.allocator);
                    }
                }

                if (obj.get("history")) |hist_val| {
                    if (hist_val == .array) {
                        const items = hist_val.array.items;
                        const start_idx = if (items.len > self.max_history) items.len - self.max_history else 0;
                        var hist_list: std.ArrayList(types.HistoryEntry) = .empty;
                        errdefer {
                            for (hist_list.items) |h| {
                                if (h.role.len > 0) self.allocator.free(h.role);
                                if (h.content.len > 0) self.allocator.free(h.content);
                                if (h.timestamp.len > 0) self.allocator.free(h.timestamp);
                            }
                            hist_list.deinit(self.allocator);
                        }
                        for (items[start_idx..]) |hval| {
                            if (hval != .object) continue;
                            const hobj = hval.object;
                            const role = try self.dupeOrEmpty(jsonGetString(hobj, "role") orelse "");
                            errdefer if (role.len > 0) self.allocator.free(role);
                            const content = try self.dupeOrEmpty(jsonGetString(hobj, "content") orelse "");
                            errdefer if (content.len > 0) self.allocator.free(content);
                            const ts = try self.dupeOrEmpty(jsonGetString(hobj, "timestamp") orelse "");
                            errdefer if (ts.len > 0) self.allocator.free(ts);
                            try hist_list.append(self.allocator, .{
                                .role = role,
                                .content = content,
                                .timestamp = ts,
                            });
                        }
                        rec.history = try hist_list.toOwnedSlice(self.allocator);
                    }
                }

                if (parseSessionNum(rec.id)) |num| {
                    if (num > max_seen_id) max_seen_id = num;
                }

                const map_key = try self.allocator.dupe(u8, rec.id);
                errdefer self.allocator.free(map_key);
                try self.sessions.put(self.allocator, map_key, rec);
                rec_owned = true;
            }
        }

        const active_obj_val = root.get("active_session") orelse root.get("active_sessions");
        if (active_obj_val) |active_val| {
            if (active_val == .object) {
                var it = active_val.object.iterator();
                while (it.next()) |entry| {
                    if (entry.value_ptr.* != .string) continue;
                    const k = try self.allocator.dupe(u8, entry.key_ptr.*);
                    errdefer self.allocator.free(k);
                    const v = try self.allocator.dupe(u8, entry.value_ptr.string);
                    errdefer self.allocator.free(v);
                    try self.active_sessions.put(self.allocator, k, v);
                }
            }
        }

        if (root.get("user_sessions")) |us_val| {
            if (us_val == .object) {
                var it = us_val.object.iterator();
                while (it.next()) |entry| {
                    if (entry.value_ptr.* != .array) continue;
                    const k = try self.allocator.dupe(u8, entry.key_ptr.*);
                    errdefer self.allocator.free(k);
                    var list: std.ArrayList([]const u8) = .empty;
                    errdefer {
                        for (list.items) |s| self.allocator.free(s);
                        list.deinit(self.allocator);
                    }
                    for (entry.value_ptr.array.items) |item| {
                        if (item == .string) {
                            try list.append(self.allocator, try self.allocator.dupe(u8, item.string));
                        }
                    }
                    try self.user_sessions.put(self.allocator, k, list);
                }
            }
        } else {
            // Reconstruct user_sessions from active_sessions if omitted in simplified JSON.
            var ait = self.active_sessions.iterator();
            while (ait.next()) |entry| {
                try self.appendUserSessionLocked(entry.key_ptr.*, entry.value_ptr.*);
            }
        }

        if (root.get("counter")) |cval| {
            if (cval == .integer and cval.integer >= 0) {
                self.counter = @intCast(cval.integer);
            }
        }
        if (self.counter < max_seen_id) {
            self.counter = max_seen_id;
        }
    }

    pub fn saveAtomic(self: *SessionStore) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.saveAtomicLocked();
    }

    fn saveAtomicLocked(self: *SessionStore) !void {
        if (self.store_path.len == 0) return;

        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();

        var jw: std.json.Stringify = .{
            .writer = &out.writer,
            .options = .{ .whitespace = .indent_2 },
        };

        try jw.beginObject();

        // sessions
        try jw.objectField("sessions");
        try jw.beginObject();
        var sit = self.sessions.iterator();
        while (sit.next()) |entry| {
            try jw.objectField(entry.key_ptr.*);
            const rec = entry.value_ptr.*;
            try jw.beginObject();
            try jw.objectField("id");
            try jw.write(rec.id);
            try jw.objectField("name");
            try jw.write(rec.name);
            try jw.objectField("agent_session_id");
            try jw.write(rec.agent_session_id);
            if (rec.agent_type.len > 0) {
                try jw.objectField("agent_type");
                try jw.write(rec.agent_type);
            }
            if (rec.past_agent_session_ids.len > 0) {
                try jw.objectField("past_agent_session_ids");
                try jw.write(rec.past_agent_session_ids);
            }
            try jw.objectField("history");
            try jw.write(rec.history);
            if (rec.updated_at.len > 0) {
                try jw.objectField("updated_at");
                try jw.write(rec.updated_at);
            }
            try jw.endObject();
        }
        try jw.endObject();

        // active_session (cc-connect compatible)
        try jw.objectField("active_session");
        try jw.beginObject();
        var ait = self.active_sessions.iterator();
        while (ait.next()) |entry| {
            try jw.objectField(entry.key_ptr.*);
            try jw.write(entry.value_ptr.*);
        }
        try jw.endObject();

        // user_sessions
        try jw.objectField("user_sessions");
        try jw.beginObject();
        var uit = self.user_sessions.iterator();
        while (uit.next()) |entry| {
            try jw.objectField(entry.key_ptr.*);
            try jw.write(entry.value_ptr.items);
        }
        try jw.endObject();

        try jw.objectField("counter");
        try jw.write(self.counter);

        try jw.objectField("past_id_tracking");
        try jw.write(true);

        try jw.objectField("version");
        try jw.write(@as(u32, 1));

        try jw.endObject();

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

    pub fn getOrCreateActive(self: *SessionStore, session_key: []const u8) !*types.SessionRecord {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.active_sessions.get(session_key)) |sid| {
            if (self.sessions.get(sid)) |rec| {
                return rec;
            }
        }
        return self.createSessionLocked(session_key, "default");
    }

    pub fn newSession(self: *SessionStore, session_key: []const u8, name: []const u8) !*types.SessionRecord {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const actual_name = if (name.len == 0) "default" else name;
        return self.createSessionLocked(session_key, actual_name);
    }

    pub fn switchSession(self: *SessionStore, session_key: []const u8, target: []const u8) !*types.SessionRecord {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.user_sessions.get(session_key)) |list| {
            for (list.items) |sid| {
                if (self.sessions.get(sid)) |rec| {
                    if (std.mem.eql(u8, rec.id, target) or std.mem.eql(u8, rec.name, target)) {
                        try self.setActiveSessionLocked(session_key, rec.id);
                        return rec;
                    }
                }
            }
        }
        return error.SessionNotFound;
    }

    pub fn setAgentSessionId(
        self: *SessionStore,
        session_id_or_key: []const u8,
        agent_session_id: []const u8,
        agent_type: []const u8,
    ) !void {
        if (std.mem.eql(u8, agent_session_id, "__continue__")) return;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const rec = self.resolveSessionLocked(session_id_or_key) orelse return error.SessionNotFound;

        if (!std.mem.eql(u8, rec.agent_session_id, agent_session_id) and rec.agent_session_id.len > 0) {
            try self.recordPastAgentSessionIdLocked(rec, rec.agent_session_id);
        }

        const new_aid = try self.dupeOrEmpty(agent_session_id);
        errdefer if (new_aid.len > 0) self.allocator.free(new_aid);

        const new_type = try self.dupeOrEmpty(agent_type);
        errdefer if (new_type.len > 0) self.allocator.free(new_type);

        const new_ts = try currentTimestampAlloc(self.io, self.allocator);

        if (rec.agent_session_id.len > 0) self.allocator.free(rec.agent_session_id);
        rec.agent_session_id = new_aid;

        if (rec.agent_type.len > 0) self.allocator.free(rec.agent_type);
        rec.agent_type = new_type;

        if (rec.updated_at.len > 0) self.allocator.free(rec.updated_at);
        rec.updated_at = new_ts;
    }

    pub fn listSessions(
        self: *SessionStore,
        allocator: std.mem.Allocator,
        session_key: []const u8,
    ) ![]*types.SessionRecord {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const list = self.user_sessions.get(session_key) orelse return allocator.alloc(*types.SessionRecord, 0);
        var out: std.ArrayList(*types.SessionRecord) = .empty;
        errdefer out.deinit(allocator);

        for (list.items) |sid| {
            if (self.sessions.get(sid)) |rec| {
                try out.append(allocator, rec);
            }
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn getSession(self: *SessionStore, session_id: []const u8) ?*types.SessionRecord {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.sessions.get(session_id);
    }

    pub fn activeSessionId(self: *SessionStore, session_key: []const u8) ?[]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.active_sessions.get(session_key);
    }

    pub fn appendHistory(
        self: *SessionStore,
        session_id_or_key: []const u8,
        role: []const u8,
        content: []const u8,
        timestamp: []const u8,
    ) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const rec = self.resolveSessionLocked(session_id_or_key) orelse return error.SessionNotFound;

        const dup_role = try self.dupeOrEmpty(role);
        errdefer if (dup_role.len > 0) self.allocator.free(dup_role);

        const dup_content = try self.dupeOrEmpty(content);
        errdefer if (dup_content.len > 0) self.allocator.free(dup_content);

        const dup_ts = if (timestamp.len > 0)
            try self.allocator.dupe(u8, timestamp)
        else
            try currentTimestampAlloc(self.io, self.allocator);
        errdefer if (dup_ts.len > 0) self.allocator.free(dup_ts);

        const new_entry: types.HistoryEntry = .{
            .role = dup_role,
            .content = dup_content,
            .timestamp = dup_ts,
        };

        const old_len = rec.history.len;
        const cap = if (self.max_history == 0) 1 else self.max_history;
        const drop_count = if (old_len >= cap) (old_len - cap + 1) else 0;
        const keep_count = old_len - drop_count;

        const new_slice = try self.allocator.alloc(types.HistoryEntry, keep_count + 1);
        if (keep_count > 0) {
            @memcpy(new_slice[0..keep_count], rec.history[drop_count..old_len]);
        }
        new_slice[keep_count] = new_entry;

        for (rec.history[0..drop_count]) |evicted| {
            if (evicted.role.len > 0) self.allocator.free(evicted.role);
            if (evicted.content.len > 0) self.allocator.free(evicted.content);
            if (evicted.timestamp.len > 0) self.allocator.free(evicted.timestamp);
        }
        if (rec.history.len > 0) self.allocator.free(rec.history);
        rec.history = new_slice;

        const updated_ts = try currentTimestampAlloc(self.io, self.allocator);
        if (rec.updated_at.len > 0) self.allocator.free(rec.updated_at);
        rec.updated_at = updated_ts;
    }

    fn resolveSessionLocked(self: *SessionStore, session_id_or_key: []const u8) ?*types.SessionRecord {
        if (self.sessions.get(session_id_or_key)) |rec| return rec;
        if (self.active_sessions.get(session_id_or_key)) |sid| {
            return self.sessions.get(sid);
        }
        return null;
    }

    fn createSessionLocked(self: *SessionStore, session_key: []const u8, name: []const u8) !*types.SessionRecord {
        self.counter += 1;
        const id = try std.fmt.allocPrint(self.allocator, "s{d}", .{self.counter});
        errdefer self.allocator.free(id);

        const rec = try self.allocator.create(types.SessionRecord);
        rec.* = .{ .id = "" };
        var rec_owned = false;
        errdefer if (!rec_owned) self.freeRecord(rec);

        rec.id = id;
        rec.name = try self.dupeOrEmpty(name);
        rec.updated_at = try currentTimestampAlloc(self.io, self.allocator);

        const map_key = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(map_key);
        try self.sessions.put(self.allocator, map_key, rec);
        rec_owned = true;

        try self.setActiveSessionLocked(session_key, rec.id);
        try self.appendUserSessionLocked(session_key, rec.id);
        return rec;
    }

    fn setActiveSessionLocked(self: *SessionStore, session_key: []const u8, session_id: []const u8) !void {
        const val = try self.allocator.dupe(u8, session_id);
        errdefer self.allocator.free(val);

        if (self.active_sessions.getPtr(session_key)) |existing| {
            self.allocator.free(existing.*);
            existing.* = val;
        } else {
            const key = try self.allocator.dupe(u8, session_key);
            errdefer self.allocator.free(key);
            try self.active_sessions.put(self.allocator, key, val);
        }
    }

    fn appendUserSessionLocked(self: *SessionStore, session_key: []const u8, session_id: []const u8) !void {
        const sid_dup = try self.allocator.dupe(u8, session_id);
        errdefer self.allocator.free(sid_dup);

        if (self.user_sessions.getPtr(session_key)) |list| {
            for (list.items) |existing| {
                if (std.mem.eql(u8, existing, session_id)) {
                    self.allocator.free(sid_dup);
                    return;
                }
            }
            try list.append(self.allocator, sid_dup);
        } else {
            const key = try self.allocator.dupe(u8, session_key);
            errdefer self.allocator.free(key);
            var list: std.ArrayList([]const u8) = .empty;
            errdefer list.deinit(self.allocator);
            try list.append(self.allocator, sid_dup);
            try self.user_sessions.put(self.allocator, key, list);
        }
    }

    fn recordPastAgentSessionIdLocked(self: *SessionStore, rec: *types.SessionRecord, old_id: []const u8) !void {
        for (rec.past_agent_session_ids) |past| {
            if (std.mem.eql(u8, past, old_id)) return;
        }
        const dup = try self.allocator.dupe(u8, old_id);
        errdefer self.allocator.free(dup);

        const new_slice = try self.allocator.alloc([]const u8, rec.past_agent_session_ids.len + 1);
        if (rec.past_agent_session_ids.len > 0) {
            @memcpy(new_slice[0..rec.past_agent_session_ids.len], rec.past_agent_session_ids);
            self.allocator.free(rec.past_agent_session_ids);
        }
        new_slice[new_slice.len - 1] = dup;
        rec.past_agent_session_ids = new_slice;
    }
};

fn jsonGetString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn parseSessionNum(id: []const u8) ?u64 {
    if (id.len < 2 or id[0] != 's') return null;
    return std.fmt.parseInt(u64, id[1..], 10) catch null;
}

test "projectSessionPath format" {
    const p = try projectSessionPath(std.testing.allocator, "/var/lib/zconnect", "myproj");
    defer std.testing.allocator.free(p);
    try std.testing.expect(std.mem.startsWith(u8, p, "/var/lib/zconnect/sessions/myproj_"));
    try std.testing.expect(std.mem.endsWith(u8, p, ".json"));
}

test "SessionStore load cc-connect JSON, mutate, saveAtomic, reload roundtrip" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const abs_dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(abs_dir);

    const store_path = try projectSessionPath(std.testing.allocator, abs_dir, "demo");
    defer std.testing.allocator.free(store_path);

    // Seed with real cc-connect JSON structure
    const seed_json =
        \\{
        \\  "sessions": {
        \\    "s1": {
        \\      "id": "s1",
        \\      "name": "default",
        \\      "agent_session_id": "agent-uuid-1",
        \\      "agent_type": "codex",
        \\      "past_agent_session_ids": ["agent-uuid-0"],
        \\      "active_provider": "openai",
        \\      "history": [
        \\        {"role": "user", "content": "hello", "timestamp": "2026-12-17T10:00:00Z"},
        \\        {"role": "assistant", "content": "world", "timestamp": "2026-12-17T10:00:02Z"}
        \\      ],
        \\      "created_at": "2026-12-17T10:00:00Z",
        \\      "updated_at": "2026-12-17T10:00:02Z"
        \\    }
        \\  },
        \\  "active_session": {
        \\    "telegram:100:200": "s1"
        \\  },
        \\  "user_sessions": {
        \\    "telegram:100:200": ["s1"]
        \\  },
        \\  "counter": 1,
        \\  "past_id_tracking": true,
        \\  "version": 1
        \\}
    ;

    try tmp.dir.createDirPath(std.testing.io, "sessions");
    const base_name = std.fs.path.basename(store_path);
    const seed_rel = try std.fs.path.join(std.testing.allocator, &.{ "sessions", base_name });
    defer std.testing.allocator.free(seed_rel);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = seed_rel, .data = seed_json });

    var store = try SessionStore.init(std.testing.allocator, std.testing.io, store_path);
    defer store.deinit();
    try store.load();

    const active = try store.getOrCreateActive("telegram:100:200");
    try std.testing.expectEqualStrings("s1", active.id);
    try std.testing.expectEqualStrings("agent-uuid-1", active.agent_session_id);
    try std.testing.expectEqual(@as(usize, 2), active.history.len);

    // Replace agent_session_id and verify past_agent_session_ids records old one
    try store.setAgentSessionId("s1", "agent-uuid-2", "codex");
    try std.testing.expectEqualStrings("agent-uuid-2", active.agent_session_id);
    try std.testing.expectEqual(@as(usize, 2), active.past_agent_session_ids.len);
    try std.testing.expectEqualStrings("agent-uuid-1", active.past_agent_session_ids[1]);

    // Create a second session
    const s2 = try store.newSession("telegram:100:200", "debug-branch");
    try std.testing.expectEqualStrings("s2", s2.id);
    try std.testing.expectEqualStrings("debug-branch", s2.name);
    try std.testing.expectEqualStrings("s2", store.activeSessionId("telegram:100:200").?);

    const list = try store.listSessions(std.testing.allocator, "telegram:100:200");
    defer std.testing.allocator.free(list);
    try std.testing.expectEqual(@as(usize, 2), list.len);

    // Test bounded history (cap = 100)
    var i: usize = 0;
    while (i < 105) : (i += 1) {
        var msg_buf: [32]u8 = undefined;
        const msg = try std.fmt.bufPrint(&msg_buf, "msg-{d}", .{i});
        try store.appendHistory("s2", "user", msg, "2026-12-17T12:00:00Z");
    }
    try std.testing.expectEqual(@as(usize, max_history_entries), s2.history.len);
    try std.testing.expectEqualStrings("msg-5", s2.history[0].content);
    try std.testing.expectEqualStrings("msg-104", s2.history[99].content);

    try store.saveAtomic();

    // Reload in fresh SessionStore
    var reloaded = try SessionStore.init(std.testing.allocator, std.testing.io, store_path);
    defer reloaded.deinit();
    try reloaded.load();

    const r_s1 = reloaded.getSession("s1").?;
    try std.testing.expectEqualStrings("agent-uuid-2", r_s1.agent_session_id);
    try std.testing.expectEqual(@as(usize, 2), r_s1.past_agent_session_ids.len);

    const r_s2 = try reloaded.getOrCreateActive("telegram:100:200");
    try std.testing.expectEqualStrings("s2", r_s2.id);
    try std.testing.expectEqual(@as(usize, max_history_entries), r_s2.history.len);
    try std.testing.expectEqualStrings("msg-5", r_s2.history[0].content);
}
