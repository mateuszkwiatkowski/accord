const std = @import("std");
const parser = @import("parser.zig");
const system = @import("system.zig");
const output = @import("output.zig");
const resource = @import("resources/resource.zig");
const Journal = @import("journal.zig").Journal;
const ServiceResource = @import("resources/service.zig").ServiceResource;

/// Result of applying resources
pub const ApplyResult = struct {
    total: usize = 0,
    satisfied: usize = 0,
    applied: usize = 0,
    failed: usize = 0,
    /// Services owed an action that this manifest does not declare
    undelivered: usize = 0,
};

/// Apply all resources in a manifest. Sections run in a fixed order, each
/// earlier one providing what later ones need: the package index, then
/// packages (which may create groups and users), groups, users (which may be
/// named as owners), directories, files (which may live in those
/// directories), and services last. Within a section, manifest order.
///
/// Services come last also because they are the targets of `.notify`: the
/// actions owed to them (`journal`) are complete by the time they are
/// reached.
pub fn applyManifest(
    manifest: *parser.Manifest,
    sys: *const system.SystemInfo,
    journal: *Journal,
    dry_run: bool,
) !ApplyResult {
    var run: Run = .{ .sys = sys, .journal = journal, .dry_run = dry_run };

    if (manifest.package_cache) |*cache| try run.one("PackageCache", cache);
    for (manifest.packages) |*pkg| try run.one("Package", pkg);
    for (manifest.groups) |*group| try run.one("Group", group);
    for (manifest.users) |*user| try run.one("User", user);
    for (manifest.directories) |*dir| try run.one("Directory", dir);
    for (manifest.files) |*file| try run.one("File", file);
    for (manifest.services) |*svc| try run.service(svc);

    run.reportUndelivered(manifest.services);
    return run.result;
}

const Run = struct {
    sys: *const system.SystemInfo,
    journal: *Journal,
    dry_run: bool,
    result: ApplyResult = .{},

    /// Check one resource and apply it if needed. An error stops the run
    /// unless the resource has allow_failure set, in which case it is
    /// counted and logged.
    fn one(run: *Run, comptime kind: []const u8, res: anytype) !void {
        run.result.total += 1;
        const name = res.describe();

        const state = res.check(run.sys) catch |err| return run.fail(kind, name, res.base, err);

        output.logCheck(kind, name, switch (state) {
            .satisfied => "already satisfied",
            .needs_change => "needs changes",
            .failed => "check failed",
        });

        if (state == .satisfied) {
            run.result.satisfied += 1;
            return;
        }

        // Record before changing anything: if accord dies after the change,
        // the next run finds the resource satisfied but the action still owed
        if (res.base.notify.len > 0) {
            run.journal.record(run.sys.io, res.base.notify, kind, name) catch |err| return run.fail(kind, name, res.base, err);
            for (res.base.notify) |n| {
                var buf: [256]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "{t} of service {s} owed", .{ n.action, n.service }) catch "action owed";
                output.logNotify(kind, name, msg);
            }
        }

        // The resource logs its own output
        const apply_result = res.apply(run.sys, run.dry_run) catch |err| return run.fail(kind, name, res.base, err);

        if (apply_result.changed) {
            run.result.applied += 1;
        } else {
            run.result.satisfied += 1;
        }
    }

    /// A service also delivers what is owed to it, then forgets it
    fn service(run: *Run, svc: *ServiceResource) !void {
        const owed = run.journal.owed(svc.name);
        if (owed != null and svc.state == .stopped) {
            // Owed by a change an earlier manifest made, while this one
            // wants the service stopped. Stopping it is no delivery, and
            // starting it against this manifest is wrong: keep the action
            // for a manifest that runs the service, or for --cancel.
            run.result.undelivered += 1;
            output.logNotify("Service", svc.name, "action owed, but declared .stopped here: kept (see accord pending)");
            return run.one("Service", svc);
        }
        if (owed) |action| {
            var buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "{t} owed (changed: {s})", .{ action, run.journal.sourceOf(svc.name).? }) catch "action owed";
            output.logNotify("Service", svc.name, msg);

            // Restarting with only part of the new config is worse than
            // leaving the old one running. The action stays owed.
            if (run.journal.isBlocked(svc.name)) {
                run.result.total += 1;
                run.result.failed += 1;
                output.logError("Service", svc.name, "withheld: a resource notifying it failed");
                return;
            }
        }

        svc.owed = owed;
        const failed = run.result.failed;
        try run.one("Service", svc);
        if (owed == null or run.result.failed != failed) return;

        run.journal.clear(run.sys.io, svc.name) catch |err| return run.fail("Service", svc.name, svc.base, err);
    }

    fn fail(run: *Run, kind: []const u8, name: []const u8, base: resource.ResourceBase, err: anyerror) !void {
        for (base.notify) |n| try run.journal.block(n.service);
        if (!base.allow_failure) return err;
        output.logError(kind, name, @errorName(err));
        run.result.failed += 1;
    }

    /// Actions owed to services this manifest does not declare are kept for
    /// a manifest that does, or for `accord pending --cancel`
    fn reportUndelivered(run: *Run, services: []const ServiceResource) void {
        for (run.journal.entries.items, 0..) |e, i| {
            const declared = for (services) |svc| {
                if (std.mem.eql(u8, svc.name, e.service)) break true;
            } else false;
            const seen = for (run.journal.entries.items[0..i]) |prev| {
                if (std.mem.eql(u8, prev.service, e.service)) break true;
            } else false;
            if (declared or seen) continue;

            run.result.undelivered += 1;
            output.logNotify("Service", e.service, "action owed, but not in this manifest (see accord pending)");
        }
    }
};

// Tests
test "apply empty manifest" {
    const allocator = std.testing.allocator;

    var manifest = try parser.parse(allocator, ".{}");
    defer manifest.deinit();

    const sys = system.SystemInfo{
        .os_family = .unknown,
        .pkg_manager = null,
        .init_system = null,
        .io = std.testing.io,
    };
    var journal_arena = std.heap.ArenaAllocator.init(allocator);
    defer journal_arena.deinit();
    var journal = Journal.memory(journal_arena.allocator());

    const result = try applyManifest(&manifest, &sys, &journal, false);

    try std.testing.expect(result.total == 0);
    try std.testing.expect(result.applied == 0);
    try std.testing.expect(result.failed == 0);
}

test "apply manifest with one directory" {
    const allocator = std.testing.allocator;

    const test_path = "/tmp/accord-apply-test";

    // Cleanup first
    std.Io.Dir.deleteDirAbsolute(std.testing.io, test_path) catch {};

    const content =
        \\.{
        \\    .directories = .{
        \\        .@"/tmp/accord-apply-test" = .{
        \\            .mode = 0o755,
        \\        },
        \\    },
        \\}
    ;

    var manifest = try parser.parse(allocator, content);
    defer manifest.deinit();

    const sys = system.SystemInfo{
        .os_family = .unknown,
        .pkg_manager = null,
        .init_system = null,
        .io = std.testing.io,
    };
    var journal_arena = std.heap.ArenaAllocator.init(allocator);
    defer journal_arena.deinit();
    var journal = Journal.memory(journal_arena.allocator());

    const result = try applyManifest(&manifest, &sys, &journal, false);

    try std.testing.expect(result.total == 1);
    try std.testing.expect(result.applied == 1);
    try std.testing.expect(result.failed == 0);

    // Verify directory was created
    var dir = try std.Io.Dir.openDirAbsolute(std.testing.io, test_path, .{});
    dir.close(std.testing.io);

    // Cleanup
    try std.Io.Dir.deleteDirAbsolute(std.testing.io, test_path);
}

test "apply manifest idempotency" {
    const allocator = std.testing.allocator;

    const test_path = "/tmp/accord-apply-idempotent";

    // Cleanup first
    std.Io.Dir.deleteDirAbsolute(std.testing.io, test_path) catch {};

    const content =
        \\.{
        \\    .directories = .{
        \\        .@"/tmp/accord-apply-idempotent" = .{},
        \\    },
        \\}
    ;

    var manifest = try parser.parse(allocator, content);
    defer manifest.deinit();

    const sys = system.SystemInfo{
        .os_family = .unknown,
        .pkg_manager = null,
        .init_system = null,
        .io = std.testing.io,
    };
    var journal_arena = std.heap.ArenaAllocator.init(allocator);
    defer journal_arena.deinit();
    var journal = Journal.memory(journal_arena.allocator());

    // First apply - should create
    const result1 = try applyManifest(&manifest, &sys, &journal, false);
    try std.testing.expect(result1.applied == 1);

    // Second apply - should be satisfied
    const result2 = try applyManifest(&manifest, &sys, &journal, false);
    try std.testing.expect(result2.satisfied == 1);
    try std.testing.expect(result2.applied == 0);

    // Cleanup
    try std.Io.Dir.deleteDirAbsolute(std.testing.io, test_path);
}

test "apply manifest with dry run" {
    const allocator = std.testing.allocator;

    const test_path = "/tmp/accord-apply-dryrun";

    // Ensure doesn't exist
    std.Io.Dir.deleteDirAbsolute(std.testing.io, test_path) catch {};

    const content =
        \\.{
        \\    .directories = .{
        \\        .@"/tmp/accord-apply-dryrun" = .{},
        \\    },
        \\}
    ;

    var manifest = try parser.parse(allocator, content);
    defer manifest.deinit();

    const sys = system.SystemInfo{
        .os_family = .unknown,
        .pkg_manager = null,
        .init_system = null,
        .io = std.testing.io,
    };
    var journal_arena = std.heap.ArenaAllocator.init(allocator);
    defer journal_arena.deinit();
    var journal = Journal.memory(journal_arena.allocator());

    // Apply with dry_run = true
    const result = try applyManifest(&manifest, &sys, &journal, true);
    try std.testing.expect(result.applied == 1);

    // Verify directory was NOT created
    const open_result = std.Io.Dir.openDirAbsolute(std.testing.io, test_path, .{});
    try std.testing.expectError(error.FileNotFound, open_result);
}

test "apply manifest with allow_failure" {
    const allocator = std.testing.allocator;

    // Use a path that will fail (permission denied or doesn't exist)
    const content =
        \\.{
        \\    .directories = .{
        \\        .@"/root/accord-test-fail" = .{
        \\            .allow_failure = true,
        \\        },
        \\        .@"/tmp/accord-test-success" = .{},
        \\    },
        \\}
    ;

    var manifest = try parser.parse(allocator, content);
    defer manifest.deinit();

    const sys = system.SystemInfo{
        .os_family = .unknown,
        .pkg_manager = null,
        .init_system = null,
        .io = std.testing.io,
    };
    var journal_arena = std.heap.ArenaAllocator.init(allocator);
    defer journal_arena.deinit();
    var journal = Journal.memory(journal_arena.allocator());

    // Should not error even though first directory fails
    const result = try applyManifest(&manifest, &sys, &journal, false);
    try std.testing.expect(result.total == 2);

    // Cleanup success directory
    std.Io.Dir.deleteDirAbsolute(std.testing.io, "/tmp/accord-test-success") catch {};
}

test "a notifying resource is not changed if its action cannot be recorded" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const base = buf[0..try tmp.dir.realPath(std.testing.io, &buf)];

    var journal_arena = std.heap.ArenaAllocator.init(a);
    defer journal_arena.deinit();
    var journal = try Journal.load(journal_arena.allocator(), std.testing.io, tmp.dir, true);
    // Saving renames a temporary file over pending.zon: a directory there
    // makes every save fail
    try tmp.dir.createDir(std.testing.io, Journal.file_name, .default_dir);

    const content = try std.fmt.allocPrint(a,
        \\.{{
        \\    .files = .{{ .@"{s}/app.conf" = .{{ .content = "B", .notify = .{{.{{ .service = "app" }}}} }} }},
        \\    .services = .{{ .app = .{{}} }},
        \\}}
    , .{base});
    defer a.free(content);
    var manifest = try parser.parse(a, content);
    defer manifest.deinit();

    const sys: system.SystemInfo = .{ .os_family = .unknown, .pkg_manager = null, .init_system = null, .io = std.testing.io };
    try std.testing.expect(std.meta.isError(applyManifest(&manifest, &sys, &journal, false)));

    // Neither the config nor a record of it: no restart can be lost
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "app.conf", .{}));
    try std.testing.expectEqual(null, journal.owed("app"));
}

test "an owed action for a service that is not declared is kept" {
    const a = std.testing.allocator;
    var journal_arena = std.heap.ArenaAllocator.init(a);
    defer journal_arena.deinit();
    var journal = Journal.memory(journal_arena.allocator());
    try journal.record(std.testing.io, &.{.{ .service = "app" }}, "File", "/etc/app.conf");

    var manifest = try parser.parse(a, ".{}");
    defer manifest.deinit();
    const sys: system.SystemInfo = .{ .os_family = .unknown, .pkg_manager = null, .init_system = null, .io = std.testing.io };
    const result = try applyManifest(&manifest, &sys, &journal, false);

    try std.testing.expectEqual(1, result.undelivered);
    try std.testing.expectEqual(0, result.failed);
    try std.testing.expectEqual(.restart, journal.owed("app").?);
}
