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

        if (!replace) {
            // A new, empty file: nothing to stage, link it in exclusively
            var empty = try dir.createFileAtomic(io, name, .{ .permissions = .fromMode(0o600) });
            defer empty.deinit(io);
            try setMetadata(io, empty.file, uid, gid, mode);
            return empty.link(io);
        }

        var staged = try Staged.create(io, dir, name, "", RandomNonce{});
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
        staged.install(io, name) catch |err| {
            var buf: [256]u8 = undefined;
            switch (err) {
                error.DirectoryNotReadable => output.logError("File", self.path, "cannot open its directory for reading, which syncing it needs: file left unchanged"),
                error.InstalledNotSynced => output.logError("File", self.path, std.fmt.bufPrint(
                    &buf,
                    "new content is in place, but the directory sync failed ({s}): it may not survive a crash",
                    .{@errorName(staged.sync_error.?)},
                ) catch "new content is in place, but the directory sync failed: it may not survive a crash"),
                else => {},
            }
            return err;
        };
    }

    /// Human-readable description
    pub fn describe(self: *const FileResource) []const u8 {
        return self.path;
    }
};

/// A file being prepared in its destination's directory, so it can be renamed
/// into place, under a name the loaders of config directories skip:
/// `.<name>.accord-<hex>`. sudo's @includedir ignores names with a dot,
/// cron.d and run-parts ignore dotfiles, and `*.conf` globs do not match it,
/// so a half-written or not yet verified file is never read as config.
pub const Staged = struct {
    dir: std.Io.Dir,
    file: std.Io.File,
    name_buf: [std.Io.Dir.max_name_bytes]u8 = undefined,
    name_len: usize = 0,
    file_open: bool = true,
    file_exists: bool = true,
    /// Why the directory sync failed, after `install` returned
    /// `error.InstalledNotSynced`
    sync_error: ?anyerror = null,

    pub const prefix = ".accord-";
    const attempts = 16;

    /// Create `.<dest>.accord-<kind><hex>` exclusively, mode 0600: never an
    /// existing file or a symlink someone planted. A taken name is retried
    /// with the next nonce from `nonces` (`.next(io) u64`). On a filesystem
    /// whose names are shorter than `max_name_bytes` (eCryptfs: 143), a name
    /// too long falls back to `.accord-<kind><hex>`, without `dest`.
    pub fn create(io: std.Io, dir: std.Io.Dir, dest: []const u8, kind: []const u8, nonces: anytype) !Staged {
        var n = nonces;
        var staged: Staged = .{ .dir = dir, .file = undefined };
        var base = dest;
        for (0..attempts) |_| {
            const candidate = stagedName(&staged.name_buf, base, kind, n.next(io));
            staged.file = dir.createFile(io, candidate, .{
                .exclusive = true,
                .truncate = false,
                .permissions = .fromMode(0o600),
            }) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                error.NameTooLong => if (base.len > 0) {
                    base = "";
                    continue;
                } else return err,
                else => return err,
            };
            staged.name_len = candidate.len;
            return staged;
        }
        return error.PathAlreadyExists;
    }

    /// The staged file's name in its directory
    pub fn name(self: *const Staged) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    /// Rename the staged file over `dest`, durably: its contents are synced
    /// first, the directory after. Every error but `error.InstalledNotSynced`
    /// leaves `dest` as it was; that one means `dest` was replaced, but the
    /// directory sync failed (cause in `sync_error`), so the rename may not
    /// survive a crash.
    pub fn install(self: *Staged, io: std.Io, dest: []const u8) !void {
        try self.file.sync(io);
        self.file.close(io);
        self.file_open = false;
        // Before the rename: in a directory we may write but not read, this
        // is what fails (error.DirectoryNotReadable), and it must fail with
        // `dest` untouched
        var syncable = utils.openSyncable(io, self.dir) catch |err| return switch (err) {
            error.AccessDenied, error.PermissionDenied => error.DirectoryNotReadable,
            else => err,
        };
        defer syncable.close(io);
        try self.dir.rename(self.name(), self.dir, dest, io);
        self.file_exists = false;
        utils.fsyncDir(syncable) catch |err| {
            self.sync_error = err;
            return error.InstalledNotSynced;
        };
    }

    /// Close and, unless installed, delete the staged file
    pub fn deinit(self: *Staged, io: std.Io) void {
        if (self.file_open) self.file.close(io);
        if (self.file_exists) self.dir.deleteFile(io, self.name()) catch {};
        self.file_open = false;
        self.file_exists = false;
    }
};

/// `.<dest>.accord-<kind><16 hex digits>`, with `dest` shortened if needed
/// to fit a file name; `.accord-<kind><16 hex digits>` for an empty `dest`
fn stagedName(buf: []u8, dest: []const u8, kind: []const u8, nonce: u64) []const u8 {
    const room = buf.len - (1 + Staged.prefix.len + kind.len + 16);
    const base = dest[0..@min(dest.len, room)];
    const dot = if (base.len > 0) "." else "";
    return std.fmt.bufPrint(buf, "{s}{s}{s}{s}{x:0>16}", .{ dot, base, Staged.prefix, kind, nonce }) catch unreachable;
}

/// Staging-name nonces from the system's random source
const RandomNonce = struct {
    fn next(_: *RandomNonce, io: std.Io) u64 {
        var bytes: [8]u8 = undefined;
        io.random(&bytes);
        return std.mem.readInt(u64, &bytes, .little);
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

/// Test fixture: a temporary directory and absolute paths in it
const TmpFiles = struct {
    tmp: std.testing.TmpDir,
    buf: [std.fs.max_path_bytes]u8 = undefined,
    path_buf: [std.fs.max_path_bytes]u8 = undefined,
    // A length, not a slice of `buf`: `init` returns a copy, and a slice
    // would still point into the copy on `init`'s stack
    base_len: usize = 0,

    fn init() !TmpFiles {
        var t: TmpFiles = .{ .tmp = std.testing.tmpDir(.{}) };
        t.base_len = try t.tmp.dir.realPath(std.testing.io, &t.buf);
        return t;
    }

    fn path(t: *TmpFiles, name: []const u8) []const u8 {
        return std.fmt.bufPrint(&t.path_buf, "{s}/{s}", .{ t.buf[0..t.base_len], name }) catch unreachable;
    }

    fn write(t: *TmpFiles, name: []const u8, data: []const u8, mode: u32) !void {
        const f = try t.tmp.dir.createFile(std.testing.io, name, .{ .permissions = .fromMode(@intCast(mode)) });
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, data);
        try f.setPermissions(std.testing.io, .fromMode(@intCast(mode)));
    }

    fn read(t: *TmpFiles, name: []const u8) ![]u8 {
        return t.tmp.dir.readFileAlloc(std.testing.io, name, std.testing.allocator, .limited(1 << 20));
    }

    fn stat(t: *TmpFiles, name: []const u8) !std.Io.File.Stat {
        return t.tmp.dir.statFile(std.testing.io, name, .{});
    }

    /// Names in the directory that look like staged files
    fn staged(t: *TmpFiles) !usize {
        var dir = try t.tmp.dir.openDir(std.testing.io, ".", .{ .iterate = true });
        defer dir.close(std.testing.io);
        var it = dir.iterate();
        var n: usize = 0;
        while (try it.next(std.testing.io)) |e| {
            if (std.mem.indexOf(u8, e.name, Staged.prefix) != null) n += 1;
        }
        return n;
    }

    fn deinit(t: *TmpFiles) void {
        t.tmp.cleanup();
    }
};

const test_sys: system.SystemInfo = .{ .os_family = .unknown, .pkg_manager = null, .init_system = null, .io = std.testing.io };

/// Nonces from a fixed list, then the last one forever
const SeqNonce = struct {
    values: []const u64,
    i: usize = 0,
    fn next(self: *SeqNonce, _: std.Io) u64 {
        const v = self.values[@min(self.i, self.values.len - 1)];
        self.i += 1;
        return v;
    }
};

test "staged names are dotfiles that fit a file name" {
    var buf: [std.Io.Dir.max_name_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(".deploy.accord-00000000000000ff", stagedName(&buf, "deploy", "", 0xff));
    try std.testing.expectEqualStrings(".a.conf.accord-prev-0000000000000001", stagedName(&buf, "a.conf", "prev-", 1));

    const long: [std.Io.Dir.max_name_bytes]u8 = @splat('x');
    const name = stagedName(&buf, &long, "prev-", 7);
    try std.testing.expectEqual(std.Io.Dir.max_name_bytes, name.len);
    try std.testing.expect(std.mem.startsWith(u8, name, ".xxx"));
    try std.testing.expect(std.mem.endsWith(u8, name, ".accord-prev-0000000000000007"));

    // The fallback for filesystems with short names
    try std.testing.expectEqualStrings(".accord-prev-0000000000000001", stagedName(&buf, "", "prev-", 1));
}

test "a directory that cannot be synced fails the update before the rename" {
    // Root reads any directory
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const io = std.testing.io;
    var t = try TmpFiles.init();
    defer t.deinit();
    try t.tmp.dir.createDir(io, "d", .fromMode(0o700));
    try t.write("d/app.conf", "old\n", 0o644);
    const before = try t.stat("d/app.conf");

    var d = try t.tmp.dir.openDir(io, "d", .{});
    defer d.close(io);
    var staged = try Staged.create(io, d, "app.conf", "", RandomNonce{});
    defer staged.deinit(io);
    try staged.file.writeStreamingAll(io, "new\n");

    // Writable and searchable, not readable: the file could be renamed, the
    // directory not opened for fsync
    try t.tmp.dir.setFilePermissions(io, "d", .fromMode(0o300), .{});
    const result = staged.install(io, "app.conf");
    staged.deinit(io);
    try t.tmp.dir.setFilePermissions(io, "d", .fromMode(0o700), .{});
    try std.testing.expectError(error.DirectoryNotReadable, result);

    const bytes = try t.read("d/app.conf");
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("old\n", bytes);
    try std.testing.expectEqual(before.inode, (try t.stat("d/app.conf")).inode);
    var listing = try t.tmp.dir.openDir(io, "d", .{ .iterate = true });
    defer listing.close(io);
    var it = listing.iterate();
    while (try it.next(io)) |e| {
        try std.testing.expect(std.mem.indexOf(u8, e.name, Staged.prefix) == null);
    }
}

test "a replaced file is staged as a dotfile and renamed into place" {
    var t = try TmpFiles.init();
    defer t.deinit();
    try t.write("app.conf", "old\n", 0o640);
    const before = try t.stat("app.conf");

    var f: FileResource = .{ .path = t.path("app.conf"), .content = "new\n" };
    _ = try f.apply(&test_sys, false);

    const bytes = try t.read("app.conf");
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("new\n", bytes);
    const after = try t.stat("app.conf");
    // A new inode, renamed over the old one, with its ordinary mode bits
    try std.testing.expect(after.inode != before.inode);
    try std.testing.expectEqual(0o640, after.permissions.toMode() & 0o7777);
    try std.testing.expectEqual(0, try t.staged());
}

test "staging never reuses a taken name, nor follows a planted symlink" {
    var t = try TmpFiles.init();
    defer t.deinit();
    var buf: [std.Io.Dir.max_name_bytes]u8 = undefined;
    // The first two names are taken: a file, and a symlink to a victim
    try t.write(stagedName(&buf, "app.conf", "", 1), "taken", 0o644);
    try t.write("victim", "victim", 0o644);
    try t.tmp.dir.symLink(std.testing.io, t.path("victim"), stagedName(&buf, "app.conf", "", 2), .{});

    var staged = try Staged.create(std.testing.io, t.tmp.dir, "app.conf", "", SeqNonce{ .values = &.{ 1, 2, 3 } });
    try std.testing.expectEqualStrings(stagedName(&buf, "app.conf", "", 3), staged.name());
    try staged.file.writeStreamingAll(std.testing.io, "staged");
    try std.testing.expectEqual(0o600, (try t.stat(staged.name())).permissions.toMode() & 0o777);
    staged.deinit(std.testing.io);

    // Discarded on deinit; the taken names are untouched
    try std.testing.expectError(error.FileNotFound, t.stat(stagedName(&buf, "app.conf", "", 3)));
    const victim = try t.read("victim");
    defer std.testing.allocator.free(victim);
    try std.testing.expectEqualStrings("victim", victim);
    const taken = try t.read(stagedName(&buf, "app.conf", "", 1));
    defer std.testing.allocator.free(taken);
    try std.testing.expectEqualStrings("taken", taken);

    // Every attempt taken: an error, not an overwrite
    try std.testing.expectError(error.PathAlreadyExists, Staged.create(std.testing.io, t.tmp.dir, "app.conf", "", SeqNonce{ .values = &.{1} }));
}

test "a failed write leaves the target as it was, and nothing staged" {
    var t = try TmpFiles.init();
    defer t.deinit();
    try t.write("app.conf", "old\n", 0o644);
    const before = try t.stat("app.conf");

    // The source disappears: reading it fails after the staged file exists
    var f: FileResource = .{ .path = t.path("app.conf"), .source = "/nonexistent/accord-source" };
    try std.testing.expectError(error.FileNotFound, f.apply(&test_sys, false));

    const bytes = try t.read("app.conf");
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("old\n", bytes);
    try std.testing.expectEqual(before.inode, (try t.stat("app.conf")).inode);
    try std.testing.expectEqual(0, try t.staged());
}

test "a failed ownership change leaves the target as it was, and nothing staged" {
    // Only root may give a file away
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    var t = try TmpFiles.init();
    defer t.deinit();
    try t.write("app.conf", "old\n", 0o644);
    const before = try t.stat("app.conf");

    var f: FileResource = .{ .path = t.path("app.conf"), .content = "new\n", .owner = "0" };
    try std.testing.expect(std.meta.isError(f.apply(&test_sys, false)));

    const bytes = try t.read("app.conf");
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("old\n", bytes);
    try std.testing.expectEqual(before.inode, (try t.stat("app.conf")).inode);
    try std.testing.expectEqual(0, try t.staged());
}
