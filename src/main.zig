const std = @import("std");
const output = @import("output.zig");
const system = @import("system.zig");
const cycle = @import("cycle.zig");

const VERSION = @import("build_options").version;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    // Initialize output
    output.init(init.environ_map);

    // Parse command-line arguments
    var args = try init.minimal.args.iterateAllocator(allocator);
    defer args.deinit();

    // Skip program name
    _ = args.skip();

    const Command = enum { apply, pending };
    var command: ?Command = null;
    var manifest_path: ?[]const u8 = null;
    var dry_run = false;
    var log_level: ?output.LogLevel = null;
    var state_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var state_dir = cycle.defaultStateDir(init.environ_map, &state_dir_buf);
    var cancel: ?[]const u8 = null;

    // Simple argument parsing
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            printHelp();
            return;
        } else if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
            printVersion();
            return;
        } else if (std.mem.eql(u8, arg, "--dry-run") or std.mem.eql(u8, arg, "-n")) {
            dry_run = true;
        } else if (std.mem.startsWith(u8, arg, "--log-level=")) {
            const level_str = arg["--log-level=".len..];
            log_level = parseLogLevel(level_str);
        } else if (std.mem.startsWith(u8, arg, "--state-dir=") and arg.len > "--state-dir=".len) {
            state_dir = arg["--state-dir=".len..];
        } else if (std.mem.startsWith(u8, arg, "--cancel=") and arg.len > "--cancel=".len) {
            cancel = arg["--cancel=".len..];
        } else if (command == null and manifest_path == null and std.meta.stringToEnum(Command, arg) != null) {
            // Options may come before or after the command
            command = std.meta.stringToEnum(Command, arg);
        } else if (std.mem.startsWith(u8, arg, "-")) {
            // Never take an option for a manifest path: a misspelled
            // --dry-run would otherwise apply for real
            std.debug.print("Error: Unknown option '{s}'\n\n", .{arg});
            printUsage();
            std.process.exit(1);
        } else if (manifest_path == null and command != .pending) {
            manifest_path = arg;
        } else {
            std.debug.print("Error: Unexpected argument '{s}'\n\n", .{arg});
            printUsage();
            std.process.exit(1);
        }
    }

    // Set log level if specified
    if (log_level) |level| {
        output.setLogLevel(level);
    }

    if (command == .pending) {
        if (dry_run) {
            std.debug.print("Error: --dry-run applies to apply only\n\n", .{});
            printUsage();
            std.process.exit(1);
        }
        std.process.exit(cycle.pending(allocator, io, state_dir, cancel));
    }
    if (cancel != null) {
        std.debug.print("Error: --cancel applies to pending only\n\n", .{});
        printUsage();
        std.process.exit(1);
    }

    // Require manifest path
    if (manifest_path == null) {
        std.debug.print("Error: No manifest specified\n\n", .{});
        printUsage();
        std.process.exit(1);
    }

    // Detect system
    output.logDebug("Detecting system...");
    const sys = try system.SystemInfo.detect(allocator, io);
    output.logDebug("System detection complete");

    const code = cycle.applyOnce(allocator, &sys, .{
        .manifest_path = manifest_path.?,
        .state_dir = state_dir,
        .dry_run = dry_run,
    });
    if (code != cycle.exit_ok) std.process.exit(code);
}

fn printVersion() void {
    std.debug.print("accord version {s}\n", .{VERSION});
}

fn printUsage() void {
    std.debug.print("Usage: accord apply [OPTIONS] MANIFEST\n", .{});
    std.debug.print("       accord pending [--cancel=SERVICE] [--state-dir=DIR]\n", .{});
    std.debug.print("Try 'accord --help' for more information.\n", .{});
}

fn printHelp() void {
    std.debug.print(
        \\accord - Lightweight configuration management
        \\
        \\USAGE:
        \\    accord apply [OPTIONS] MANIFEST
        \\    accord pending [--cancel=SERVICE] [--state-dir=DIR]
        \\
        \\COMMANDS:
        \\    apply                      Bring the system to the state the manifest describes
        \\    pending                    List service restarts/reloads owed by earlier changes
        \\
        \\OPTIONS:
        \\    -n, --dry-run              Show what would change without modifying anything
        \\    --state-dir=DIR            Where owed service actions are kept
        \\                               (default: {s}; ~/.local/state/accord if not root)
        \\    --cancel=SERVICE           With pending: forget the actions owed to SERVICE
        \\    --log-level=LEVEL          Set logging verbosity: quiet, normal, verbose (default), debug
        \\    -V, --version              Show version information
        \\    -h, --help                 Show this help message
        \\
        \\EXAMPLES:
        \\    accord apply manifest.zon
        \\    accord apply --dry-run manifest.zon
        \\    accord apply --log-level=debug manifest.zon
        \\    accord pending
        \\
        \\EXIT CODES:
        \\    0    Success
        \\    1    General error
        \\    2    Invalid manifest
        \\    4    Resource operation failed
        \\
    , .{cycle.default_state_dir});
}

fn parseLogLevel(level_str: []const u8) output.LogLevel {
    if (std.mem.eql(u8, level_str, "quiet")) {
        return .quiet;
    } else if (std.mem.eql(u8, level_str, "normal")) {
        return .normal;
    } else if (std.mem.eql(u8, level_str, "verbose")) {
        return .verbose;
    } else if (std.mem.eql(u8, level_str, "debug")) {
        return .debug;
    }
    return .verbose; // default
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("output.zig");
    _ = @import("system.zig");
    _ = @import("resources/resource.zig");
    _ = @import("resources/directory.zig");
    _ = @import("resources/file.zig");
    _ = @import("resources/package.zig");
    _ = @import("resources/package_cache.zig");
    _ = @import("resources/service.zig");
    _ = @import("resources/group.zig");
    _ = @import("resources/user.zig");
    _ = @import("utils.zig");
    _ = @import("parser.zig");
    _ = @import("apply.zig");
    _ = @import("journal.zig");
    _ = @import("cycle.zig");
}
