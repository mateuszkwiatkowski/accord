const std = @import("std");
const builtin = @import("builtin");
const output = @import("output.zig");

// libc bindings for POSIX user/group lookup and stat (requires link_libc)
const c = std.c;

/// Resolve owner specification to UID
/// Accepts: "username" or "1000" (numeric UID)
pub fn resolveUid(owner_spec: []const u8) !u32 {
    // 1. Try parsing as numeric UID
    if (std.fmt.parseInt(u32, owner_spec, 10)) |uid| {
        return uid;
    } else |_| {
        // 2. Not numeric - lookup by username
        const allocator = std.heap.page_allocator;
        const username_z = try allocator.dupeSentinel(u8, owner_spec, 0);
        defer allocator.free(username_z);

        const pwd = c.getpwnam(username_z.ptr) orelse return error.UserNotFound;
        return @intCast(pwd.uid);
    }
}

/// Resolve group specification to GID
/// Accepts: "groupname" or "1000" (numeric GID)
pub fn resolveGid(group_spec: []const u8) !u32 {
    // 1. Try parsing as numeric GID
    if (std.fmt.parseInt(u32, group_spec, 10)) |gid| {
        return gid;
    } else |_| {
        // 2. Not numeric - lookup by groupname
        const allocator = std.heap.page_allocator;
        const groupname_z = try allocator.dupeSentinel(u8, group_spec, 0);
        defer allocator.free(groupname_z);

        const grp = c.getgrnam(groupname_z.ptr) orelse return error.GroupNotFound;
        return @intCast(grp.gid);
    }
}

/// Change file/directory ownership
/// Pass null for uid or gid to leave unchanged (-1 in chown)
/// Uses libc directly: std.Io.Dir.setFileOwner is not implemented in Zig 0.17.1
pub fn chown(path: []const u8, uid: ?u32, gid: ?u32) !void {
    const allocator = std.heap.page_allocator;
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);

    const unchanged = std.math.maxInt(u32); // (uid_t)-1
    const result = c.fchownat(c.AT.FDCWD, path_z.ptr, uid orelse unchanged, gid orelse unchanged, 0);
    if (result != 0) {
        return error.ChownFailed;
    }
}

/// Change file/directory permission bits
pub fn chmod(io: std.Io, path: []const u8, mode: u32) !void {
    std.Io.Dir.cwd().setFilePermissions(io, path, .fromMode(@intCast(mode)), .{}) catch {
        return error.ChmodFailed;
    };
}

/// Get current file/directory ownership
/// (std.Io.File.Stat does not expose uid/gid)
pub fn getFileOwnership(path: []const u8) !struct { uid: u32, gid: u32 } {
    const allocator = std.heap.page_allocator;
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);

    // std.c.Stat is void on Linux (std uses statx there), so do the same
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var stx: linux.Statx = undefined;
        const rc = linux.statx(c.AT.FDCWD, path_z.ptr, 0, .{ .UID = true, .GID = true }, &stx);
        if (linux.errno(rc) != .SUCCESS) {
            return error.StatFailed;
        }
        return .{ .uid = stx.uid, .gid = stx.gid };
    }

    var stat_buf: c.Stat = undefined;
    const result = c.stat(path_z.ptr, &stat_buf);
    if (result != 0) {
        return error.StatFailed;
    }

    return .{
        .uid = @intCast(stat_buf.uid),
        .gid = @intCast(stat_buf.gid),
    };
}

/// Make renames and deletions in `dir` durable
pub fn syncDir(io: std.Io, dir: std.Io.Dir) !void {
    var syncable = try openSyncable(io, dir);
    defer syncable.close(io);
    try fsyncDir(syncable);
}

/// A handle on `dir` that `fsyncDir` accepts. Opening it needs read
/// permission on the directory, so open it before changing anything in it.
pub fn openSyncable(io: std.Io, dir: std.Io.Dir) !std.Io.Dir {
    // Not `dir.handle` itself: Linux and FreeBSD open directories O_PATH
    // unless they are to be iterated, and fsync rejects O_PATH descriptors
    return dir.openDir(io, ".", .{ .iterate = true });
}

/// fsync a directory opened with `openSyncable`. Through libc, not
/// `File.sync`: std treats EINVAL as a bug (a panic in debug builds), but it
/// is how filesystems that cannot sync directories (some FUSE, CIFS, 9p)
/// answer, and there it means there is nothing more to do. Takes no `Io`:
/// the call is a plain syscall, outside Io cancellation.
pub fn fsyncDir(syncable: std.Io.Dir) !void {
    while (true) {
        switch (c.errno(c.fsync(syncable.handle))) {
            .SUCCESS => return,
            .INVAL, .OPNOTSUPP => {
                output.logDebug("directory fsync not supported by this filesystem: skipped");
                return;
            },
            .INTR => continue,
            .IO => return error.InputOutput,
            .NOSPC => return error.NoSpaceLeft,
            .DQUOT => return error.DiskQuota,
            else => |e| return std.posix.unexpectedErrno(e),
        }
    }
}

/// Run a changing command, letting its stderr through; true if it exits 0
pub fn run(io: std.Io, argv: []const []const u8) !bool {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .inherit,
    });
    return (try child.wait(io)).success();
}

// Tests
test "resolveUid - numeric UID" {
    const uid = try resolveUid("0");
    try std.testing.expectEqual(@as(u32, 0), uid);
}

test "resolveGid - numeric GID" {
    const gid = try resolveGid("0");
    try std.testing.expectEqual(@as(u32, 0), gid);
}

test "resolveUid - root username" {
    const uid = try resolveUid("root");
    try std.testing.expectEqual(@as(u32, 0), uid);
}

test "resolveUid - invalid username" {
    const result = resolveUid("thisuserdoesnotexist123456");
    try std.testing.expectError(error.UserNotFound, result);
}

test "getFileOwnership - /tmp" {
    const ownership = try getFileOwnership("/tmp");
    // Just verify it doesn't crash and returns something
    _ = ownership;
}

test "chown - no-op test on owned file" {
    const io = std.testing.io;
    const test_path = "/tmp/accord-test-chown";

    // Create test file
    const f = try std.Io.Dir.createFileAbsolute(io, test_path, .{});
    f.close(io);
    defer std.Io.Dir.deleteFileAbsolute(io, test_path) catch {};

    // Get current ownership
    const ownership = try getFileOwnership(test_path);

    // Set to same ownership (no-op, but tests the function)
    try chown(test_path, ownership.uid, ownership.gid);

    // Verify it worked
    const after = try getFileOwnership(test_path);
    try std.testing.expectEqual(ownership.uid, after.uid);
    try std.testing.expectEqual(ownership.gid, after.gid);
}
