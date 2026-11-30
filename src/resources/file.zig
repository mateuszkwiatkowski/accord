const std = @import("std");
const resource = @import("resource.zig");
const system = @import("../system.zig");
const output = @import("../output.zig");
const utils = @import("../utils.zig");

/// File resource - manage file creation, content, permissions, and ownership
pub const FileResource = struct {
    base: resource.ResourceBase = .{},

    path: []const u8,
    content: ?[]const u8 = null,
    source: ?[]const u8 = null,
    mode: ?u32 = null,
    owner: ?[]const u8 = null,
    group: ?[]const u8 = null,
    state: FileState = .present, // DEFAULT

    pub const FileState = enum { present, absent };

    /// Check if file is in desired state
    pub fn check(self: *FileResource, sys: *const system.SystemInfo) !resource.ResourceState {
        const io = sys.io;

        // Validate: content and source are mutually exclusive
        if (self.content != null and self.source != null) {
            output.logError("File", self.path, "content and source are mutually exclusive");
            return error.ContentAndSourceMutuallyExclusive;
        }

        // Try to open file
        var file = std.Io.Dir.openFileAbsolute(io, self.path, .{}) catch |err| {
            return switch (err) {
                error.FileNotFound => if (self.state == .absent)
                    .satisfied
                else
                    .needs_change,
                else => {
                    output.logError("File", self.path, "Failed to check state");
                    return error.CheckFailed;
                },
            };
        };
        defer file.close(io);

        // File exists
        if (self.state == .absent) {
            return .needs_change;
        }

        // Check content if specified (using hash for efficiency)
        if (self.content) |desired_content| {
            const actual_hash = try hashFileContents(io, file);
            const desired_hash = hashBytes(desired_content);

            if (!std.mem.eql(u8, &actual_hash, &desired_hash)) {
                output.logDebug("File content hash mismatch");
                return .needs_change;
            }
        }

        if (self.source) |src| {
            const source = try std.Io.Dir.cwd().openFile(io, src, .{});
            defer source.close(io);
            if (!std.mem.eql(u8, &try hashFileContents(io, file), &try hashFileContents(io, source)))
                return .needs_change;
        }

        // Check mode if specified
        if (self.mode) |desired_mode| {
            const stat = try file.stat(io);
            const actual_mode = stat.permissions.toMode() & 0o7777;
            if (actual_mode != desired_mode) {
                output.logDebug("File mode mismatch");
                return .needs_change;
            }
        }

        // Check owner/group if specified (optimize: get ownership once)
        if (self.owner != null or self.group != null) {
            const current = utils.getFileOwnership(self.path) catch |err| {
                output.logError("File", self.path, "Failed to get ownership");
                return err;
            };

            // Check owner if specified
            if (self.owner) |owner_spec| {
                const desired_uid = utils.resolveUid(owner_spec) catch |err| {
                    output.logError("File", self.path, "Failed to resolve owner");
                    return err;
                };
                if (current.uid != desired_uid) {
                    output.logDebug("File owner mismatch");
                    return .needs_change;
                }
            }

            // Check group if specified
            if (self.group) |group_spec| {
                const desired_gid = utils.resolveGid(group_spec) catch |err| {
                    output.logError("File", self.path, "Failed to resolve group");
                    return err;
                };
                if (current.gid != desired_gid) {
                    output.logDebug("File group mismatch");
                    return .needs_change;
                }
            }
        }

        return .satisfied;
    }

    /// Apply changes to bring file to desired state
    pub fn apply(self: *FileResource, sys: *const system.SystemInfo, dry_run: bool) !resource.ResourceResult {
        const io = sys.io;

        // Validate: content and source are mutually exclusive
        if (self.content != null and self.source != null) {
            output.logError("File", self.path, "content and source are mutually exclusive");
            return error.ContentAndSourceMutuallyExclusive;
        }

        if (dry_run) {
            const action = if (self.state == .present) "would create/update" else "would remove";
            output.logApply("File", self.path, action);
            return .{
                .state = .needs_change,
                .changed = true,
            };
        }

        switch (self.state) {
            .absent => {
                std.Io.Dir.deleteFileAbsolute(io, self.path) catch |err| {
                    const err_msg = std.fmt.allocPrint(
                        std.heap.page_allocator,
                        "Failed to remove file: {s}",
                        .{@errorName(err)},
                    ) catch "Failed to remove file";
                    output.logError("File", self.path, err_msg);
                    return err;
                };

                output.logApply("File", self.path, "removed");
                return .{
                    .state = .satisfied,
                    .changed = true,
                };
            },
            .present => {
                try self.ensurePresent(io);

                output.logApply("File", self.path, "created/updated");
                return .{
                    .state = .satisfied,
                    .changed = true,
                };
            },
        }
    }

    fn ensurePresent(self: *FileResource, io: std.Io) !void {
        const uid = if (self.owner) |s| try utils.resolveUid(s) else null;
        const gid = if (self.group) |s| try utils.resolveGid(s) else null;
        const dir = try std.Io.Dir.openDirAbsolute(io, std.fs.path.dirname(self.path) orelse return error.InvalidPath, .{});
        defer dir.close(io);
        const name = std.fs.path.basename(self.path);
        const replace = self.content != null or self.source != null;
        var mode = self.mode;
        const existing = dir.openFile(io, name, .{}) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (existing) |file| {
            defer file.close(io);
            if (!replace) return setMetadata(io, file, uid, gid, mode);
            // Never implicitly transfer special bits to a replacement inode.
            if (mode == null) mode = (try file.stat(io)).permissions.toMode() & 0o777;
        }

        var staged = try dir.createFileAtomic(io, name, .{ .permissions = .fromMode(0o600), .replace = replace });
        defer staged.deinit(io);
        if (self.content) |content| {
            try staged.file.writeStreamingAll(io, content);
        } else if (self.source) |src| {
            const source = try std.Io.Dir.cwd().openFile(io, src, .{});
            defer source.close(io);
            var buf: [16384]u8 = undefined;
            var offset: u64 = 0;
            while (true) {
                const n = try source.readPositional(io, &.{&buf}, offset);
                if (n == 0) break;
                try staged.file.writeStreamingAll(io, buf[0..n]);
                offset += n;
            }
        }
        try setMetadata(io, staged.file, uid, gid, mode);
        if (replace) try staged.replace(io) else try staged.link(io);
    }

    /// Human-readable description
    pub fn describe(self: *const FileResource) []const u8 {
        return self.path;
    }
};

/// Hash file contents using SHA256
fn hashFileContents(io: std.Io, file: std.Io.File) ![32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});

    var buf: [4096]u8 = undefined;
    var offset: u64 = 0;

    while (true) {
        const bytes_read = try file.readPositional(io, &.{&buf}, offset);
        if (bytes_read == 0) break;
        hasher.update(buf[0..bytes_read]);
        offset += bytes_read;
    }

    return hasher.finalResult();
}

/// Hash bytes using SHA256
fn hashBytes(data: []const u8) [32]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(data);
    return hasher.finalResult();
}

fn setMetadata(io: std.Io, file: std.Io.File, uid: ?u32, gid: ?u32, mode: ?u32) !void {
    if (uid != null or gid != null) try file.setOwner(io, uid, gid);
    if (mode) |m| try file.setPermissions(io, .fromMode(@intCast(m)));
}

// Tests
test "FileResource has correct defaults" {
    const file = FileResource{
        .path = "/tmp/test.txt",
    };

    try std.testing.expect(file.state == .present);
    try std.testing.expect(file.content == null);
    try std.testing.expect(file.source == null);
    try std.testing.expect(file.mode == null);
    try std.testing.expect(file.owner == null);
    try std.testing.expect(file.group == null);
    try std.testing.expect(file.base.allow_failure == false);
}

test "FileResource check - file missing" {
    const test_path = "/tmp/accord-test-file-missing";

    // Ensure it doesn't exist
    std.Io.Dir.deleteFileAbsolute(std.testing.io, test_path) catch {};

    var file = FileResource{
        .path = test_path,
        .state = .present,
    };

    const sys = system.SystemInfo{
        .os_family = .unknown,
        .pkg_manager = null,
        .init_system = null,
        .io = std.testing.io,
    };

    const state = try file.check(&sys);
    try std.testing.expect(state == .needs_change);
}

test "FileResource check - file exists and matches" {
    const test_path = "/tmp/accord-test-file-matches";
    const test_content = "test content\n";

    // Create file
    const f = try std.Io.Dir.createFileAbsolute(std.testing.io, test_path, .{});
    try f.writeStreamingAll(std.testing.io, test_content);
    f.close(std.testing.io);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, test_path) catch {};

    var file = FileResource{
        .path = test_path,
        .content = test_content,
    };

    const sys = system.SystemInfo{
        .os_family = .unknown,
        .pkg_manager = null,
        .init_system = null,
        .io = std.testing.io,
    };

    const state = try file.check(&sys);
    try std.testing.expect(state == .satisfied);
}

test "FileResource check - content differs" {
    const test_path = "/tmp/accord-test-file-differs";

    // Create file with different content
    const f = try std.Io.Dir.createFileAbsolute(std.testing.io, test_path, .{});
    try f.writeStreamingAll(std.testing.io, "old content");
    f.close(std.testing.io);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, test_path) catch {};

    var file = FileResource{
        .path = test_path,
        .content = "new content",
    };

    const sys = system.SystemInfo{
        .os_family = .unknown,
        .pkg_manager = null,
        .init_system = null,
        .io = std.testing.io,
    };

    const state = try file.check(&sys);
    try std.testing.expect(state == .needs_change);
}

test "FileResource apply - creates file with content" {
    const test_path = "/tmp/accord-test-file-create";
    const test_content = "hello accord!";

    // Ensure it doesn't exist
    std.Io.Dir.deleteFileAbsolute(std.testing.io, test_path) catch {};

    var file = FileResource{
        .path = test_path,
        .content = test_content,
    };

    const sys = system.SystemInfo{
        .os_family = .unknown,
        .pkg_manager = null,
        .init_system = null,
        .io = std.testing.io,
    };

    const result = try file.apply(&sys, false);
    try std.testing.expect(result.changed == true);

    // Verify file exists and has correct content
    const f = try std.Io.Dir.openFileAbsolute(std.testing.io, test_path, .{});
    defer f.close(std.testing.io);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, test_path) catch {};

    var buf: [100]u8 = undefined;
    const bytes_read = try f.readPositionalAll(std.testing.io, &buf, 0);
    try std.testing.expect(std.mem.eql(u8, buf[0..bytes_read], test_content));
}

test "present without content creates an empty file and corrects special bits without truncation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);
    const path = try std.fs.path.join(std.testing.allocator, &.{ dir, "managed" });
    defer std.testing.allocator.free(path);
    const sys: system.SystemInfo = .{ .os_family = .unknown, .pkg_manager = null, .init_system = null, .io = std.testing.io };
    var f: FileResource = .{ .path = path };
    _ = try f.apply(&sys, false);
    f.content = "";
    try std.testing.expectEqual(.satisfied, try f.check(&sys));
    f.content = "keep";
    f.mode = 0o4755;
    _ = try f.apply(&sys, false);
    f.content = null;
    f.mode = 0o755;
    try std.testing.expectEqual(.needs_change, try f.check(&sys));
    _ = try f.apply(&sys, false);
    f.content = "keep";
    try std.testing.expectEqual(.satisfied, try f.check(&sys));
}

test "FileResource apply - removes file" {
    const test_path = "/tmp/accord-test-file-remove";

    // Create file first
    const f = try std.Io.Dir.createFileAbsolute(std.testing.io, test_path, .{});
    f.close(std.testing.io);

    var file = FileResource{
        .path = test_path,
        .state = .absent,
    };

    const sys = system.SystemInfo{
        .os_family = .unknown,
        .pkg_manager = null,
        .init_system = null,
        .io = std.testing.io,
    };

    const result = try file.apply(&sys, false);
    try std.testing.expect(result.changed == true);

    // Verify file doesn't exist
    const open_result = std.Io.Dir.openFileAbsolute(std.testing.io, test_path, .{});
    try std.testing.expectError(error.FileNotFound, open_result);
}

test "FileResource idempotency" {
    const test_path = "/tmp/accord-test-file-idempotent";
    const test_content = "idempotent test";

    // Cleanup first
    std.Io.Dir.deleteFileAbsolute(std.testing.io, test_path) catch {};

    var file = FileResource{
        .path = test_path,
        .content = test_content,
    };

    const sys = system.SystemInfo{
        .os_family = .unknown,
        .pkg_manager = null,
        .init_system = null,
        .io = std.testing.io,
    };

    // First apply - should create
    const result1 = try file.apply(&sys, false);
    try std.testing.expect(result1.changed == true);

    // Second check - should be satisfied
    const check_result = try file.check(&sys);
    try std.testing.expect(check_result == .satisfied);

    // Cleanup
    try std.Io.Dir.deleteFileAbsolute(std.testing.io, test_path);
}

test "FileResource dry run doesn't modify" {
    const test_path = "/tmp/accord-test-file-dryrun";

    var file = FileResource{
        .path = test_path,
        .content = "test",
    };

    const sys = system.SystemInfo{
        .os_family = .unknown,
        .pkg_manager = null,
        .init_system = null,
        .io = std.testing.io,
    };

    // Apply with dry_run = true
    const result = try file.apply(&sys, true);
    try std.testing.expect(result.changed == true);

    // File should not exist
    const open_result = std.Io.Dir.openFileAbsolute(std.testing.io, test_path, .{});
    try std.testing.expectError(error.FileNotFound, open_result);
}

test "FileResource content and source mutually exclusive" {
    const test_path = "/tmp/accord-test-file-exclusive";

    var file = FileResource{
        .path = test_path,
        .content = "content",
        .source = "/some/source",
    };

    const sys = system.SystemInfo{
        .os_family = .unknown,
        .pkg_manager = null,
        .init_system = null,
        .io = std.testing.io,
    };

    // Should error on check
    const check_result = file.check(&sys);
    try std.testing.expectError(error.ContentAndSourceMutuallyExclusive, check_result);

    // Should error on apply
    const apply_result = file.apply(&sys, false);
    try std.testing.expectError(error.ContentAndSourceMutuallyExclusive, apply_result);
}

test "FileResource apply - sets mode" {
    const test_path = "/tmp/accord-test-file-mode";
    const test_content = "mode test";

    std.Io.Dir.deleteFileAbsolute(std.testing.io, test_path) catch {};

    var file = FileResource{
        .path = test_path,
        .content = test_content,
        .mode = 0o600,
    };

    const sys = system.SystemInfo{
        .os_family = .unknown,
        .pkg_manager = null,
        .init_system = null,
        .io = std.testing.io,
    };

    _ = try file.apply(&sys, false);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, test_path) catch {};

    // Verify mode
    const f = try std.Io.Dir.openFileAbsolute(std.testing.io, test_path, .{});
    defer f.close(std.testing.io);
    const stat = try f.stat(std.testing.io);
    const actual_mode = stat.permissions.toMode() & 0o777;
    try std.testing.expectEqual(@as(u32, 0o600), actual_mode);
}

test "FileResource apply - sets owner and group" {
    const test_path = "/tmp/accord-test-file-owner";
    const test_content = "ownership test";

    std.Io.Dir.deleteFileAbsolute(std.testing.io, test_path) catch {};

    // Create file first to get current ownership
    const f = try std.Io.Dir.createFileAbsolute(std.testing.io, test_path, .{});
    f.close(std.testing.io);

    const original = try utils.getFileOwnership(test_path);
    const uid_str = try std.fmt.allocPrint(std.testing.allocator, "{d}", .{original.uid});
    defer std.testing.allocator.free(uid_str);
    const gid_str = try std.fmt.allocPrint(std.testing.allocator, "{d}", .{original.gid});
    defer std.testing.allocator.free(gid_str);

    // Delete and recreate with accord
    std.Io.Dir.deleteFileAbsolute(std.testing.io, test_path) catch {};

    var file = FileResource{
        .path = test_path,
        .content = test_content,
        .owner = uid_str,
        .group = gid_str,
    };

    const sys = system.SystemInfo{
        .os_family = .unknown,
        .pkg_manager = null,
        .init_system = null,
        .io = std.testing.io,
    };

    _ = try file.apply(&sys, false);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, test_path) catch {};

    // Verify ownership (same as original)
    const ownership = try utils.getFileOwnership(test_path);
    try std.testing.expectEqual(original.uid, ownership.uid);
    try std.testing.expectEqual(original.gid, ownership.gid);
}

test "FileResource check - mode differs" {
    const test_path = "/tmp/accord-test-file-mode-diff";

    // Create file with mode 0o644
    const f = try std.Io.Dir.createFileAbsolute(std.testing.io, test_path, .{ .permissions = .fromMode(0o644) });
    f.close(std.testing.io);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, test_path) catch {};

    var file = FileResource{
        .path = test_path,
        .mode = 0o600, // Different mode
    };

    const sys = system.SystemInfo{
        .os_family = .unknown,
        .pkg_manager = null,
        .init_system = null,
        .io = std.testing.io,
    };

    const state = try file.check(&sys);
    try std.testing.expect(state == .needs_change);
}

test "FileResource apply - copy from source" {
    const source_path = "/tmp/accord-test-source-file";
    const dest_path = "/tmp/accord-test-dest-file";
    const test_content = "source file content";

    // Create source file
    const src_file = try std.Io.Dir.createFileAbsolute(std.testing.io, source_path, .{});
    try src_file.writeStreamingAll(std.testing.io, test_content);
    src_file.close(std.testing.io);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, source_path) catch {};

    // Delete dest if exists
    std.Io.Dir.deleteFileAbsolute(std.testing.io, dest_path) catch {};

    var file = FileResource{
        .path = dest_path,
        .source = source_path,
    };

    const sys = system.SystemInfo{
        .os_family = .unknown,
        .pkg_manager = null,
        .init_system = null,
        .io = std.testing.io,
    };

    const result = try file.apply(&sys, false);
    try std.testing.expect(result.changed == true);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, dest_path) catch {};

    // Verify content was copied
    const dest_file = try std.Io.Dir.openFileAbsolute(std.testing.io, dest_path, .{});
    defer dest_file.close(std.testing.io);

    var buf: [100]u8 = undefined;
    const bytes_read = try dest_file.readPositionalAll(std.testing.io, &buf, 0);
    try std.testing.expect(std.mem.eql(u8, buf[0..bytes_read], test_content));
    try std.testing.expectEqual(.satisfied, try file.check(&sys));
    try std.Io.Dir.cwd().writeFile(sys.io, .{ .sub_path = source_path, .data = "changed" });
    try std.testing.expectEqual(.needs_change, try file.check(&sys));
    _ = try file.apply(&sys, false);
    try std.testing.expectEqual(.satisfied, try file.check(&sys));
    try std.Io.Dir.deleteFileAbsolute(sys.io, source_path);
    try std.testing.expectError(error.FileNotFound, file.apply(&sys, false));
    file.source = null;
    file.content = "changed";
    try std.testing.expectEqual(.satisfied, try file.check(&sys));
}
