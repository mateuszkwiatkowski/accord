const std = @import("std");
const resource = @import("resources/resource.zig");
const utils = @import("utils.zig");

/// Service actions owed by changes that have been made, or are about to be.
///
/// An action is recorded before the resource that notifies it is changed and
/// cleared only after it has been delivered, so it survives a run that dies
/// in between: the next run sees the config file already correct, but still
/// owes the restart. Delivery is therefore at least once: a run that dies
/// after the restart but before clearing it restarts again.
///
/// Entries are keyed by service name, not by manifest: the obligation is
/// about the host's service, whichever manifest delivers it.
pub const Journal = struct {
    arena: std.mem.Allocator,
    /// The state directory; null keeps changes in memory (dry runs, tests)
    dir: ?std.Io.Dir,
    entries: std.ArrayList(Entry) = .empty,
    /// Services one of whose notifying resources failed in this run. Not
    /// persisted: the entry itself stays until a run delivers it.
    blocked: std.ArrayList([]const u8) = .empty,

    pub const Entry = struct {
        service: []const u8,
        action: resource.NotifyAction,
        /// The notifying resource, as "File /etc/nginx/nginx.conf"
        source: []const u8,
    };

    pub const file_name = "pending.zon";
    const version = 1;
    const Contents = struct { version: u32, pending: []const Entry = &.{} };

    /// An empty journal kept in memory
    pub fn memory(arena: std.mem.Allocator) Journal {
        return .{ .arena = arena, .dir = null };
    }

    /// Read `file_name` from `dir`; a missing file is an empty journal.
    /// Changes are written back only if `writable`. A file that does not
    /// parse is error.CorruptJournal: treating it as empty would drop
    /// actions that are owed.
    pub fn load(arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, writable: bool) !Journal {
        var journal: Journal = .{ .arena = arena, .dir = if (writable) dir else null };
        const text = dir.readFileAllocOptions(io, file_name, arena, .limited(1024 * 1024), .of(u8), 0) catch |err| switch (err) {
            error.FileNotFound => return journal,
            else => return err,
        };
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        const contents = std.zon.parse.fromSlice(Contents, .{
            .gpa = arena,
            .arena = arena,
            .source = text,
            .diagnostics = &diagnostics,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseZon => {
                std.debug.print("{f}\n", .{diagnostics.fmt(file_name)});
                return error.CorruptJournal;
            },
        };
        if (contents.version != version) return error.UnsupportedJournalVersion;
        try journal.entries.appendSlice(arena, contents.pending);
        return journal;
    }

    /// Record that `source_kind source_name` owes each of `notifies`, durably
    /// before returning. On error nothing is recorded, in memory or on disk.
    pub fn record(
        self: *Journal,
        io: std.Io,
        notifies: []const resource.Notify,
        source_kind: []const u8,
        source_name: []const u8,
    ) !void {
        const source = try std.fmt.allocPrint(self.arena, "{s} {s}", .{ source_kind, source_name });
        const before = self.entries.items.len;
        errdefer self.entries.shrinkRetainingCapacity(before);
        for (notifies) |n| {
            if (self.find(n.service, n.action, source)) continue;
            try self.entries.append(self.arena, .{
                .service = try self.arena.dupe(u8, n.service),
                .action = n.action,
                .source = source,
            });
        }
        if (self.entries.items.len != before) try self.save(io, self.entries.items);
    }

    /// The action owed to `service`, merged over all entries
    pub fn owed(self: *const Journal, service: []const u8) ?resource.NotifyAction {
        var action: ?resource.NotifyAction = null;
        for (self.entries.items) |e| {
            if (!std.mem.eql(u8, e.service, service)) continue;
            action = if (action) |a| a.merge(e.action) else e.action;
        }
        return action;
    }

    /// One of the resources that made `service` owe an action, for messages
    pub fn sourceOf(self: *const Journal, service: []const u8) ?[]const u8 {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.service, service)) return e.source;
        }
        return null;
    }

    /// Forget everything owed to `service`, durably. On error nothing changes.
    pub fn clear(self: *Journal, io: std.Io, service: []const u8) !void {
        var kept: std.ArrayList(Entry) = .empty;
        for (self.entries.items) |e| {
            if (!std.mem.eql(u8, e.service, service)) try kept.append(self.arena, e);
        }
        if (kept.items.len == self.entries.items.len) return;
        try self.save(io, kept.items);
        self.entries = kept;
    }

    pub fn block(self: *Journal, service: []const u8) !void {
        if (!self.isBlocked(service)) try self.blocked.append(self.arena, service);
    }

    pub fn isBlocked(self: *const Journal, service: []const u8) bool {
        for (self.blocked.items) |s| {
            if (std.mem.eql(u8, s, service)) return true;
        }
        return false;
    }

    fn find(self: *const Journal, service: []const u8, action: resource.NotifyAction, source: []const u8) bool {
        for (self.entries.items) |e| {
            if (e.action == action and std.mem.eql(u8, e.service, service) and std.mem.eql(u8, e.source, source)) return true;
        }
        return false;
    }

    /// Replace the journal file with `entries`: a synced temporary file
    /// renamed over it, then the directory synced so the rename itself
    /// survives a crash
    fn save(self: *Journal, io: std.Io, entries: []const Entry) !void {
        const dir = self.dir orelse return;
        var text: std.Io.Writer.Allocating = .init(self.arena);
        try std.zon.stringify.serialize(Contents{ .version = version, .pending = entries }, .{}, &text.writer);
        try text.writer.writeByte('\n');

        var staged = try dir.createFileAtomic(io, file_name, .{ .permissions = .fromMode(0o600), .replace = true });
        defer staged.deinit(io);
        try staged.file.writeStreamingAll(io, text.written());
        try staged.file.sync(io);
        try staged.replace(io);
        try syncDir(io, dir);
    }
};

fn syncDir(io: std.Io, dir: std.Io.Dir) !void {
    // Not `dir.handle` itself: Linux and FreeBSD open directories O_PATH
    // unless they are to be iterated, and fsync rejects O_PATH descriptors
    var readable = try dir.openDir(io, ".", .{ .iterate = true });
    defer readable.close(io);
    const file: std.Io.File = .{ .handle = readable.handle, .flags = .{ .nonblocking = false } };
    try file.sync(io);
}

/// The state directory, held for one run
pub const State = struct {
    dir: std.Io.Dir,
    /// Exclusive lock on `lock_name`; null for read-only use
    lock: ?std.Io.File,

    pub const lock_name = "lock";

    /// Open (creating it 0700 if needed) and lock the state directory. Fails
    /// with error.Busy while another run holds it, and with
    /// error.InsecureStateDir if anyone else could rewrite the journal.
    pub fn openLocked(io: std.Io, path: []const u8) !State {
        var dir = try std.Io.Dir.cwd().createDirPathOpen(io, path, .{ .permissions = .fromMode(0o700) });
        errdefer dir.close(io);
        try checkSecure(io, dir, path);
        const lock = dir.createFile(io, lock_name, .{
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .permissions = .fromMode(0o600),
        }) catch |err| switch (err) {
            error.WouldBlock => return error.Busy,
            else => return err,
        };
        return .{ .dir = dir, .lock = lock };
    }

    /// Open the state directory without creating or locking it; null if it
    /// does not exist
    pub fn openReadOnly(io: std.Io, path: []const u8) !?State {
        const dir = std.Io.Dir.cwd().openDir(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        return .{ .dir = dir, .lock = null };
    }

    pub fn close(self: *State, io: std.Io) void {
        if (self.lock) |l| l.close(io);
        self.dir.close(io);
    }

    fn checkSecure(io: std.Io, dir: std.Io.Dir, path: []const u8) !void {
        const mode = (try dir.stat(io)).permissions.toMode();
        if (mode & 0o022 != 0) return error.InsecureStateDir;
        const owner = try utils.getFileOwnership(path);
        if (owner.uid != std.c.geteuid()) return error.InsecureStateDir;
    }
};

// Tests
const testing = std.testing;

fn tmpPath(tmp: *testing.TmpDir, buf: []u8) ![]const u8 {
    const n = try tmp.dir.realPath(testing.io, buf);
    return buf[0..n];
}

test "record, owed and clear; restart wins over reload" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var j = Journal.memory(arena.allocator());

    try j.record(testing.io, &.{.{ .service = "nginx", .action = .reload }}, "File", "/etc/a");
    try testing.expectEqual(.reload, j.owed("nginx").?);
    try j.record(testing.io, &.{ .{ .service = "nginx" }, .{ .service = "cron", .action = .reload } }, "File", "/etc/b");
    try testing.expectEqual(.restart, j.owed("nginx").?);
    try testing.expectEqual(.reload, j.owed("cron").?);
    try testing.expectEqual(null, j.owed("sshd"));
    try testing.expectEqualStrings("File /etc/a", j.sourceOf("nginx").?);

    // The same notification again is not a second entry
    try j.record(testing.io, &.{.{ .service = "nginx", .action = .reload }}, "File", "/etc/a");
    try testing.expectEqual(3, j.entries.items.len);

    try j.clear(testing.io, "nginx");
    try testing.expectEqual(null, j.owed("nginx"));
    try testing.expectEqual(.reload, j.owed("cron").?);
}

test "entries survive a new process: saved, then loaded" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var j = try Journal.load(arena.allocator(), testing.io, tmp.dir, true);
    try testing.expectEqual(0, j.entries.items.len);
    try j.record(testing.io, &.{.{ .service = "nginx" }}, "File", "/etc/nginx/nginx.conf");

    var again = try Journal.load(arena.allocator(), testing.io, tmp.dir, true);
    try testing.expectEqual(.restart, again.owed("nginx").?);
    try testing.expectEqualStrings("File /etc/nginx/nginx.conf", again.sourceOf("nginx").?);

    try again.clear(testing.io, "nginx");
    const cleared = try Journal.load(arena.allocator(), testing.io, tmp.dir, true);
    try testing.expectEqual(0, cleared.entries.items.len);
}

test "a read-only journal changes nothing on disk" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var j = try Journal.load(arena.allocator(), testing.io, tmp.dir, false);
    try j.record(testing.io, &.{.{ .service = "nginx" }}, "File", "/etc/x");
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, Journal.file_name, .{}));
}

test "a corrupt journal is an error, not an empty one" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    try tmp.dir.writeFile(testing.io, .{ .sub_path = Journal.file_name, .data = ".{ .version = 1, .pending = .{ .{ .service = 3 } } }" });
    try testing.expectError(error.CorruptJournal, Journal.load(arena.allocator(), testing.io, tmp.dir, true));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = Journal.file_name, .data = ".{ .version = 2 }" });
    try testing.expectError(error.UnsupportedJournalVersion, Journal.load(arena.allocator(), testing.io, tmp.dir, true));
}

test "state directory: created private, locked against a second run" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = try tmpPath(&tmp, &buf);
    const path = try std.fs.path.join(testing.allocator, &.{ base, "state" });
    defer testing.allocator.free(path);

    try testing.expectEqual(null, try State.openReadOnly(testing.io, path));

    var state = try State.openLocked(testing.io, path);
    const mode = (try state.dir.stat(testing.io)).permissions.toMode() & 0o777;
    try testing.expectEqual(0o700, mode);
    try testing.expectError(error.Busy, State.openLocked(testing.io, path));
    state.close(testing.io);

    var again = try State.openLocked(testing.io, path);
    again.close(testing.io);

    try std.Io.Dir.cwd().setFilePermissions(testing.io, path, .fromMode(0o777), .{});
    try testing.expectError(error.InsecureStateDir, State.openLocked(testing.io, path));
}
