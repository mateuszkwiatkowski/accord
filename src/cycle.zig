const std = @import("std");
const builtin = @import("builtin");
const output = @import("output.zig");
const system = @import("system.zig");
const parser = @import("parser.zig");
const apply = @import("apply.zig");
const journal_mod = @import("journal.zig");
const Journal = journal_mod.Journal;
const State = journal_mod.State;

/// Where actions owed to services are kept between runs, when run as root
pub const default_state_dir = if (builtin.os.tag == .linux) "/var/lib/accord" else "/var/db/accord";

/// The state directory to use without --state-dir: `default_state_dir` for
/// root, the XDG state directory for anyone else (who cannot write the
/// former). Formatted into `buf`.
pub fn defaultStateDir(environ: *const std.process.Environ.Map, buf: []u8) []const u8 {
    if (std.c.geteuid() == 0) return default_state_dir;
    if (environ.get("XDG_STATE_HOME")) |dir| {
        if (std.fs.path.isAbsolute(dir)) return std.fmt.bufPrint(buf, "{s}/accord", .{dir}) catch default_state_dir;
    }
    if (environ.get("HOME")) |home| {
        return std.fmt.bufPrint(buf, "{s}/.local/state/accord", .{home}) catch default_state_dir;
    }
    return default_state_dir;
}

/// Exit codes, as documented in accord(1)
pub const exit_ok = 0;
pub const exit_error = 1;
pub const exit_invalid_manifest = 2;
pub const exit_failed = 4;

pub const Options = struct {
    manifest_path: []const u8,
    state_dir: []const u8 = default_state_dir,
    dry_run: bool = false,
};

/// One apply: read and validate the manifest, take the state directory's
/// lock, apply, report. Everything it allocates is freed before it returns,
/// so it can be called repeatedly. Returns the exit code.
pub fn applyOnce(gpa: std.mem.Allocator, sys: *const system.SystemInfo, options: Options) u8 {
    const io = sys.io;

    const manifest_content = std.Io.Dir.cwd().readFileAlloc(
        io,
        options.manifest_path,
        gpa,
        .limited(1024 * 1024), // 1MB max
    ) catch |err| {
        std.debug.print("Error: Failed to read manifest file: {s}\n", .{@errorName(err)});
        return exit_invalid_manifest;
    };
    defer gpa.free(manifest_content);

    var parse_message: ?[]u8 = null;
    defer if (parse_message) |m| gpa.free(m);
    var manifest = parser.parseReporting(gpa, manifest_content, options.manifest_path, &parse_message) catch |err| {
        if (parse_message) |m| {
            std.debug.print("{s}\n", .{m});
        } else {
            std.debug.print("Error: Failed to parse manifest: {s}\n", .{@errorName(err)});
        }
        return exit_invalid_manifest;
    };
    defer manifest.deinit();

    // A dry run neither creates the state directory nor waits for the lock;
    // it reads what is owed so it can show it
    var state: ?State = if (options.dry_run)
        State.openReadOnly(io, options.state_dir) catch |err| blk: {
            std.debug.print("Warning: cannot read {s} ({s}); owed service actions are not shown\n", .{ options.state_dir, @errorName(err) });
            break :blk null;
        }
    else
        State.openLocked(io, options.state_dir) catch |err| {
            reportStateError(options.state_dir, err);
            return exit_error;
        };
    defer if (state) |*s| s.close(io);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var journal = if (state) |s|
        Journal.load(arena.allocator(), io, s.dir, !options.dry_run) catch |err| {
            reportJournalError(options.state_dir, err);
            return exit_error;
        }
    else
        Journal.memory(arena.allocator());

    if (options.dry_run) {
        std.debug.print("DRY RUN - no changes will be made\n\n", .{});
    }

    const result = apply.applyManifest(&manifest, sys, &journal, options.dry_run) catch |err| {
        std.debug.print("\nError: Failed to apply manifest: {s}\n", .{@errorName(err)});
        if (journal.entries.items.len > 0) {
            std.debug.print("Owed service actions are kept in {s}/{s}; the next run delivers them\n", .{ options.state_dir, Journal.file_name });
        }
        return exit_failed;
    };

    output.logSummary(result.total, result.satisfied, result.applied, result.failed);
    return if (result.failed > 0) exit_failed else exit_ok;
}

/// `accord pending`: list owed actions, or forget those owed to `cancel`
pub fn pending(gpa: std.mem.Allocator, io: std.Io, state_dir: []const u8, cancel: ?[]const u8) u8 {
    const opened: anyerror!?State = if (cancel != null)
        @as(anyerror!?State, State.openLocked(io, state_dir) catch |err| err)
    else
        State.openReadOnly(io, state_dir);
    var state = opened catch |err| {
        reportStateError(state_dir, err);
        return exit_error;
    } orelse {
        std.debug.print("No pending service actions\n", .{});
        return exit_ok;
    };
    defer state.close(io);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var journal = Journal.load(arena.allocator(), io, state.dir, cancel != null) catch |err| {
        reportJournalError(state_dir, err);
        return exit_error;
    };

    if (cancel) |service| {
        if (journal.owed(service) == null) {
            std.debug.print("Error: nothing is owed to service '{s}'\n", .{service});
            return exit_error;
        }
        journal.clear(io, service) catch |err| {
            std.debug.print("Error: cannot update {s}/{s}: {s}\n", .{ state_dir, Journal.file_name, @errorName(err) });
            return exit_error;
        };
        std.debug.print("Cancelled the actions owed to service '{s}'\n", .{service});
        return exit_ok;
    }

    if (journal.entries.items.len == 0) {
        std.debug.print("No pending service actions\n", .{});
        return exit_ok;
    }
    var buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buf);
    for (journal.entries.items) |e| {
        stdout.interface.print("{s} {t} {s}\n", .{ e.service, e.action, e.source }) catch return exit_error;
    }
    stdout.interface.flush() catch return exit_error;
    return exit_ok;
}

fn reportStateError(state_dir: []const u8, err: anyerror) void {
    switch (err) {
        error.Busy => std.debug.print("Error: another accord run holds {s}/{s}\n", .{ state_dir, State.lock_name }),
        error.InsecureStateDir => std.debug.print(
            "Error: {s} must be owned by the user running accord and writable by nobody else\n",
            .{state_dir},
        ),
        error.AccessDenied, error.PermissionDenied => std.debug.print(
            "Error: cannot use state directory {s}: {s} (run as root, or pass --state-dir=DIR)\n",
            .{ state_dir, @errorName(err) },
        ),
        else => std.debug.print("Error: cannot use state directory {s}: {s}\n", .{ state_dir, @errorName(err) }),
    }
}

fn reportJournalError(state_dir: []const u8, err: anyerror) void {
    std.debug.print(
        "Error: cannot read {s}/{s}: {s}. It lists service restarts accord still owes; " ++
            "fix or remove it once they are done by hand\n",
        .{ state_dir, Journal.file_name, @errorName(err) },
    );
}

// Tests
const testing = std.testing;

test "applyOnce: owed actions persist until delivered, also across runs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    const a = testing.allocator;

    const conf = try std.fs.path.join(a, &.{ base, "app.conf" });
    defer a.free(conf);
    const manifest_path = try std.fs.path.join(a, &.{ base, "m.zon" });
    defer a.free(manifest_path);
    const state_dir = try std.fs.path.join(a, &.{ base, "state" });
    defer a.free(state_dir);

    // No init system here: the service always fails, so what was owed stays
    const manifest = try std.fmt.allocPrint(a,
        \\.{{
        \\    .files = .{{ .@"{s}" = .{{ .content = "B", .notify = .{{.{{ .service = "app" }}}} }} }},
        \\    .services = .{{ .app = .{{ .allow_failure = true }} }},
        \\}}
    , .{conf});
    defer a.free(manifest);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "m.zon", .data = manifest });

    const sys: system.SystemInfo = .{ .os_family = .unknown, .pkg_manager = null, .init_system = null, .io = testing.io };
    const options: Options = .{ .manifest_path = manifest_path, .state_dir = state_dir };

    // A dry run records nothing (it fails too: there is no init system)
    try testing.expectEqual(exit_failed, applyOnce(a, &sys, .{ .manifest_path = manifest_path, .state_dir = state_dir, .dry_run = true }));
    try testing.expectEqual(null, try State.openReadOnly(testing.io, state_dir));

    try testing.expectEqual(exit_failed, applyOnce(a, &sys, options));
    // The second run finds the file already right, but still owes the restart
    try testing.expectEqual(exit_failed, applyOnce(a, &sys, options));

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = (try State.openReadOnly(testing.io, state_dir)).?;
    defer state.close(testing.io);
    const journal = try Journal.load(arena.allocator(), testing.io, state.dir, false);
    try testing.expectEqual(.restart, journal.owed("app").?);

    try testing.expectEqual(exit_ok, pending(a, testing.io, state_dir, "app"));
    try testing.expectEqual(exit_error, pending(a, testing.io, state_dir, "app"));
}

test "applyOnce: a failed input withholds the action it would have notified" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    const a = testing.allocator;

    const manifest_path = try std.fs.path.join(a, &.{ base, "m.zon" });
    defer a.free(manifest_path);
    const state_dir = try std.fs.path.join(a, &.{ base, "state" });
    defer a.free(state_dir);

    // The second file cannot be written: its directory does not exist
    const manifest = try std.fmt.allocPrint(a,
        \\.{{
        \\    .files = .{{
        \\        .@"{s}/ok.conf" = .{{ .content = "x", .notify = .{{.{{ .service = "app" }}}} }},
        \\        .@"{s}/missing/bad.conf" = .{{ .content = "x", .allow_failure = true, .notify = .{{.{{ .service = "app" }}}} }},
        \\    }},
        \\    .services = .{{ .app = .{{}} }},
        \\}}
    , .{ base, base });
    defer a.free(manifest);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "m.zon", .data = manifest });

    // No init system: reaching the service would be a fatal NoInitSystem,
    // so exit 4 with the action still owed means it was withheld instead
    const sys: system.SystemInfo = .{ .os_family = .unknown, .pkg_manager = null, .init_system = null, .io = testing.io };
    try testing.expectEqual(exit_failed, applyOnce(a, &sys, .{ .manifest_path = manifest_path, .state_dir = state_dir }));

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var state = (try State.openReadOnly(testing.io, state_dir)).?;
    defer state.close(testing.io);
    const journal = try Journal.load(arena.allocator(), testing.io, state.dir, false);
    try testing.expectEqual(.restart, journal.owed("app").?);
    try testing.expectEqual(2, journal.entries.items.len);
}

/// A temporary directory with a manifest and a state directory in it
const Fixture = struct {
    tmp: testing.TmpDir,
    base: []const u8,
    manifest_path: []const u8,
    state_dir: []const u8,
    sys: system.SystemInfo = .{ .os_family = .unknown, .pkg_manager = null, .init_system = null, .io = testing.io },
    buf: [std.fs.max_path_bytes]u8 = undefined,

    fn init(f: *Fixture) !void {
        f.tmp = testing.tmpDir(.{});
        f.base = f.buf[0..try f.tmp.dir.realPath(testing.io, &f.buf)];
        f.manifest_path = try std.fs.path.join(testing.allocator, &.{ f.base, "m.zon" });
        f.state_dir = try std.fs.path.join(testing.allocator, &.{ f.base, "state" });
    }

    fn deinit(f: *Fixture) void {
        testing.allocator.free(f.manifest_path);
        testing.allocator.free(f.state_dir);
        f.tmp.cleanup();
    }

    /// Write the manifest; `{s}` in it is the fixture's directory
    fn manifest(f: *Fixture, comptime fmt: []const u8) !void {
        const text = try std.fmt.allocPrint(testing.allocator, fmt, .{f.base});
        defer testing.allocator.free(text);
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "m.zon", .data = text });
    }

    /// Put a journal owing `service` a restart in place, as a killed run would
    fn owe(f: *Fixture, service: []const u8) !void {
        var state = try State.openLocked(testing.io, f.state_dir);
        defer state.close(testing.io);
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var journal = try Journal.load(arena.allocator(), testing.io, state.dir, true);
        try journal.record(testing.io, &.{.{ .service = service }}, "File", "/etc/app.conf");
    }

    fn journalBytes(f: *Fixture) ![]u8 {
        var dir = try f.tmp.dir.openDir(testing.io, "state", .{});
        defer dir.close(testing.io);
        return dir.readFileAlloc(testing.io, Journal.file_name, testing.allocator, .limited(1 << 20));
    }

    fn apply(f: *Fixture, dry_run: bool) u8 {
        return applyOnce(testing.allocator, &f.sys, .{ .manifest_path = f.manifest_path, .state_dir = f.state_dir, .dry_run = dry_run });
    }
};

test "applyOnce: a corrupt journal stops the run and is left as it was" {
    var f: Fixture = .{ .tmp = undefined, .base = undefined, .manifest_path = undefined, .state_dir = undefined };
    try f.init();
    defer f.deinit();
    try f.manifest(".{{ .files = .{{ .@\"{s}/x\" = .{{ .content = \"x\" }} }} }}");
    try f.owe("app");
    var state = try f.tmp.dir.openDir(testing.io, "state", .{});
    defer state.close(testing.io);
    const garbage = ".{ .version = 1, .pending = .{ .{ .service = 3 } } }";
    try state.writeFile(testing.io, .{ .sub_path = Journal.file_name, .data = garbage });

    try testing.expectEqual(exit_error, f.apply(false));
    try testing.expectEqual(exit_error, pending(testing.allocator, testing.io, f.state_dir, null));
    // Nothing applied, nothing rewritten
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, "x", .{}));
    const bytes = try f.journalBytes();
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(garbage, bytes);
}

test "applyOnce: a second apply while one holds the lock exits 1" {
    var f: Fixture = .{ .tmp = undefined, .base = undefined, .manifest_path = undefined, .state_dir = undefined };
    try f.init();
    defer f.deinit();
    try f.manifest(".{{ .files = .{{ .@\"{s}/x\" = .{{ .content = \"x\" }} }} }}");

    var held = try State.openLocked(testing.io, f.state_dir);
    try testing.expectEqual(exit_error, f.apply(false));
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, "x", .{}));
    // A dry run does not wait for the lock
    try testing.expectEqual(exit_ok, f.apply(true));
    held.close(testing.io);

    try testing.expectEqual(exit_ok, f.apply(false));
}

test "applyOnce: an action owed to an undeclared service is kept, and the run succeeds" {
    var f: Fixture = .{ .tmp = undefined, .base = undefined, .manifest_path = undefined, .state_dir = undefined };
    try f.init();
    defer f.deinit();
    try f.manifest(".{{ .files = .{{ .@\"{s}/x\" = .{{ .content = \"x\" }} }} }}");
    try f.owe("app");
    const before = try f.journalBytes();
    defer testing.allocator.free(before);

    try testing.expectEqual(exit_ok, f.apply(false));
    const after = try f.journalBytes();
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);

    try testing.expectEqual(exit_ok, pending(testing.allocator, testing.io, f.state_dir, "app"));
    try testing.expectEqual(exit_ok, pending(testing.allocator, testing.io, f.state_dir, null));
}

test "applyOnce: a dry run neither records nor clears owed actions" {
    var f: Fixture = .{ .tmp = undefined, .base = undefined, .manifest_path = undefined, .state_dir = undefined };
    try f.init();
    defer f.deinit();
    // Another notifying file needs changing, and app is owed a restart
    try f.manifest(
        \\.{{
        \\    .files = .{{ .@"{s}/b.conf" = .{{ .content = "B", .notify = .{{.{{ .service = "other" }}}} }} }},
        \\    .services = .{{ .app = .{{ .allow_failure = true }}, .other = .{{ .allow_failure = true }} }},
        \\}}
    );
    try f.owe("app");
    const before = try f.journalBytes();
    defer testing.allocator.free(before);

    // Fails: no init system to ask about the services
    try testing.expectEqual(exit_failed, f.apply(true));
    const after = try f.journalBytes();
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(before, after);
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, "b.conf", .{}));
}
