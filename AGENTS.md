# AGENTS.md - AI Agent Documentation for accord

## Project Overview

**accord** is a lightweight configuration management system written in Zig, inspired by CFEngine's promise theory. It provides a simple, UNIX-philosophy-driven approach to managing system state through declarative manifests written in Zig Object Notation (ZON).

### Core Principles

1. **Promise Theory**: Declare desired state, accord makes it so
2. **UNIX Philosophy**: Small, focused tool that does one thing well
3. **KISS**: Simple implementation, avoid over-engineering
4. **Lightweight**: Single binary, runs on-demand, clean exit codes
5. **Composable**: Works with other UNIX tools via proper exit codes
6. **Fail-Fast**: Stop on first error (unless `allow_failure = true`)
7. **Verbose by Default**: Clear output about what's happening

### Design Philosophy

- **Sequential Processing**: Resources applied in manifest order (no dependency graph)
- **Idempotent**: Running twice produces same result, no redundant changes
- **Extensible**: Easy to add new resource types and platform support
- **Type Safe**: Leverage Zig's compile-time safety
- **Cross-Platform**: Abstract platform differences behind clean interfaces
- **Sensible Defaults**: Most common operations require minimal configuration

---

## Architecture

### Directory Structure

```
accord/
├── src/
│   ├── main.zig              # Entry point, CLI parsing
│   ├── cycle.zig             # One apply (read, validate, lock, apply, report); `accord pending`
│   ├── journal.zig           # Durable service actions owed by .notify; state dir and lock
│   ├── parser.zig            # ZON manifest parser
│   ├── system.zig            # Platform detection and abstraction
│   ├── apply.zig             # Resource application engine
│   ├── output.zig            # Logging and output formatting
│   └── resources/
│       ├── resource.zig      # Base resource interface and types
│       ├── file.zig          # File resource (content, mode, owner)
│       ├── directory.zig     # Directory resource
│       ├── package.zig       # Package resource (apt/yum/brew/etc)
│       ├── service.zig       # Service resource (systemd/launchd/etc)
│       ├── user.zig          # User resource
│       └── group.zig         # Group resource
├── test/
│   ├── parser_test.zig       # ZON parsing tests
│   ├── system_test.zig       # Platform detection tests
│   ├── resources/            # Per-resource unit tests
│   │   ├── file_test.zig
│   │   ├── directory_test.zig
│   │   ├── package_test.zig
│   │   ├── service_test.zig
│   │   ├── user_test.zig
│   │   └── group_test.zig
│   ├── integration_test.zig  # End-to-end tests
│   ├── fixtures/             # Sample manifests for testing
│   │   ├── webserver.zon
│   │   ├── devenv.zon
│   │   ├── database.zon
│   │   └── invalid.zon
│   └── vm/                   # VM test matrix: per-OS .conf, manifests, guest.sh
├── examples/                 # User-facing example manifests
│   ├── webserver.zon
│   ├── devenv.zon
│   ├── database.zon
│   └── docker-host.zon
├── build.zig                 # Build configuration
├── build.zig.zon             # Package metadata, the version, minimum_zig_version
├── AGENTS.md                 # This file
├── README.md                 # User-facing documentation
├── CHANGELOG.md              # Release notes, one section per version
├── LICENSE                   # MIT license
├── minisign.pub              # Release signing key (added by the maintainer)
├── .github/workflows/        # ci.yml (every push), release.yml (v* tags)
├── tools/stamp_man.zig       # Fills @VERSION@ and @DATE@ into the man pages
├── scripts/
│   ├── release.sh            # Release archives, SHA256SUMS, signature
│   ├── vm-test.sh            # VM test matrix runner (see test/vm/README.md)
│   └── test-docker.sh        # Debian container smoke test
└── doc/                      # Man page sources, installed to share/man/man{1,5,7}
    ├── accord.1              # Main command man page
    ├── accord-manifest.5     # Manifest format specification
    └── accord-resources.7    # Resource types reference
```

### Module Responsibilities

#### `main.zig`
- Parse command-line arguments
- Initialize system detection
- Parse manifest
- Execute resource application
- Handle errors and exit codes
- Manage log level

**Exit Codes**:
- `0` - Success (all resources satisfied or applied)
- `1` - General error
- `2` - Invalid manifest (parse error)
- `4` - Resource operation failed

#### `cycle.zig` and `journal.zig`
- `cycle.applyOnce` is the whole apply (manifest → state lock → journal → `apply.applyManifest` → summary) and returns the exit code; it frees everything, so a future daemon calls it in a loop
- State dir: `/var/lib/accord` (Linux) or `/var/db/accord` as root, XDG state dir otherwise, `--state-dir` overrides. Created 0700, refused if group/other-writable or owned by someone else. `lock` is held (flock, non-blocking: a second apply exits 1) for the whole apply; dry runs read without locking or creating anything
- `.notify` protocol (the guarantee users get, keep it): `Journal.record` is persisted (synced temp file, rename, synced dir) **before** the notifying resource's `apply`; `Journal.clear` only after the service pass succeeds and the service reports running. Delivery is at least once. A failed notifying resource blocks its targets for the run (service skipped, counted failed, action kept)
- Entries are keyed by service name, not manifest; owed actions for services the manifest does not declare, or declares `.stopped`, are reported and kept, exit 0 (`accord pending --cancel` drops them)

#### `parser.zig`
- `std.zig.Ast` + `ZonGen` build the tree; `Parser` walks the top level and each section's keys (paths and names are not known at compile time)
- Each resource body is parsed by `std.zon.parse.fromZoir` into a `*Spec` struct (`DirectorySpec`, ...), which rejects unknown attributes and wrong types and supplies defaults
- Unknown sections, syntax errors and relative paths are `error.InvalidManifest`; `parseReporting` returns a `path:line:col: error:` message (main exits 2)
- Sections are slices in manifest order; strings live in `Manifest.arena`

#### `system.zig`
Platform detection and abstraction layer. This is **critical for extensibility**.

**Key Types**:
```zig
pub const SystemInfo = struct {
    os_family: OsFamily,
    pkg_manager: ?PkgManager,
    init_system: ?InitSystem,
    
    pub fn detect() !SystemInfo;
};

pub const OsFamily = enum {
    debian,      // Current: Debian, Ubuntu
    redhat,      // Future: RHEL, CentOS, Fedora, Rocky
    arch,        // Future: Arch Linux, Manjaro
    alpine,      // Future: Alpine Linux
    macos,       // Future: macOS
    freebsd,     // Future: FreeBSD
    openbsd,     // Future: OpenBSD
    netbsd,      // Future: NetBSD
    unknown,
};

pub const PkgManager = enum {
    apt,         // Supported: Debian/Ubuntu (apt-get)
    yum,         // Supported: Legacy RHEL
    dnf,         // Supported: Modern Fedora/RHEL
    pacman,      // Future: Arch
    apk,         // Supported: Alpine
    brew,        // Future: macOS Homebrew
    pkg,         // Supported: FreeBSD
    pkg_add,     // Future: OpenBSD
    pkgin,       // Future: NetBSD
};

pub const InitSystem = enum {
    systemd,     // Supported: Modern Linux
    sysvinit,    // Future: Legacy init
    launchd,     // Future: macOS
    rc,          // Supported: FreeBSD rc.d
    openrc,      // Supported: Alpine/Gentoo
};
```

**Detection Strategy**:
1. Outside Linux, `builtin.os.tag` (the binary is built for one OS)
2. On Linux, `parseOsRelease` on `/etc/os-release`: `ID` first, then `ID_LIKE`
3. Test for package manager presence (`which apt-get`, etc.)
4. Test for init system (`systemctl --version`, etc.)
5. Pick the user tool set (`pickUserTool`): `pw`, busybox on Alpine, else `useradd`
5. Cache result for duration of run

#### `apply.zig`
Resource application engine.

```zig
pub fn applyResources(
    resources: []const Resource,
    system: *const SystemInfo,
    dry_run: bool,
) !ApplyResult {
    // For each resource in order:
    //   1. Check current state
    //   2. If not satisfied, apply changes
    //   3. If allow_failure=false and error occurs, return immediately
    //   4. If allow_failure=true and error occurs, log and continue
    //   5. Track statistics
    
    // Return summary of applied changes
}

pub const ApplyResult = struct {
    total: usize,
    satisfied: usize,
    applied: usize,
    failed: usize,
    errors: []const Error,
};
```

#### `output.zig`
Logging and output formatting.

```zig
pub const LogLevel = enum {
    quiet,    // Only errors and summary
    normal,   // Changes only (not "already satisfied")
    verbose,  // All checks and changes (DEFAULT)
    debug,    // Internal details for debugging
};

pub fn logCheck(resource_type: []const u8, name: []const u8, state: ResourceState) void;
pub fn logApply(resource_type: []const u8, name: []const u8, action: []const u8) void;
pub fn logError(resource_type: []const u8, name: []const u8, err: anyerror) void;
pub fn logSummary(result: ApplyResult) void;
```

**Output Format** (verbose):
```
[CHECK] Package nginx... not installed
[APPLY] Installing package nginx... done
[CHECK] File /etc/nginx/nginx.conf... content differs
[APPLY] Writing file /etc/nginx/nginx.conf... done
[CHECK] Service nginx... stopped
[APPLY] Starting service nginx... done

Summary: 3 resources checked, 3 changes applied, 0 failed
```

#### `utils.zig`
**Status**: ✅ **IMPLEMENTED**

Shared utility functions for user/group resolution and file ownership management.

```zig
// Resolve username or numeric UID to UID
pub fn resolveUid(owner_spec: []const u8) !u32;

// Resolve groupname or numeric GID to GID
pub fn resolveGid(group_spec: []const u8) !u32;

// Change file/directory ownership (pass null to leave unchanged)
pub fn chown(path: []const u8, uid: ?u32, gid: ?u32) !void;

// Get current file/directory ownership using libc stat
pub fn getFileOwnership(path: []const u8) !struct { uid: u32, gid: u32 };
```

**Key Features**:
- Accepts both names ("www-data") and numeric IDs ("33")
- Uses libc `getpwnam`/`getgrnam` for proper name service support
- Cross-platform stat() implementation via libc
- Error handling for invalid usernames/groups

#### `resources/resource.zig`
Base types and interfaces for all resources.

```zig
pub const ResourceState = enum {
    satisfied,    // Current state matches desired state
    needs_change, // Needs to be modified
    failed,       // Unable to check state
};

pub const ResourceResult = struct {
    state: ResourceState,
    message: []const u8,
    changed: bool,
};

// Common attributes for all resources
pub const ResourceBase = struct {
    allow_failure: bool = false,
};

// Generic resource interface using comptime polymorphism
pub fn Resource(comptime T: type) type {
    return struct {
        // Check if resource is in desired state
        pub fn check(self: *T, system: *const SystemInfo) !ResourceState;
        
        // Apply changes to reach desired state
        pub fn apply(self: *T, system: *const SystemInfo, dry_run: bool) !ResourceResult;
        
        // Human-readable description
        pub fn describe(self: *const T) []const u8;
    };
}
```

---

## Resource Defaults

All resources have sensible defaults to minimize configuration:

### Package Resource
```zig
pub const PackageResource = struct {
    base: ResourceBase = .{},
    name: []const u8,
    state: PackageState = .installed,  // DEFAULT: install
    version: ?[]const u8 = null,
};
```

**Manifest**:
```zig
.packages = .{
    .nginx = .{},  // Uses default: state = .installed
    .apache2 = .{ .state = .absent },  // Explicit removal
}
```

### File Resource
```zig
pub const FileResource = struct {
    base: ResourceBase = .{},
    path: []const u8,
    content: ?[]const u8 = null,
    source: ?[]const u8 = null,
    mode: ?u32 = null,
    owner: ?[]const u8 = null,
    group: ?[]const u8 = null,
    state: FileState = .present,  // DEFAULT: create/ensure present
};
```

**Manifest**:
```zig
.files = .{
    .@"/etc/app.conf" = .{
        .content = "config",  // Uses default: state = .present
    },
    .@"/etc/old.conf" = .{
        .state = .absent,  // Explicit removal
    },
}
```

### Service Resource
```zig
pub const ServiceResource = struct {
    base: ResourceBase = .{},
    name: []const u8,
    state: ServiceState = .running,  // DEFAULT: running
    enabled: bool = true,            // DEFAULT: enabled at boot
};
```

**Manifest**:
```zig
.services = .{
    .nginx = .{},  // Uses defaults: running + enabled
    .old_service = .{
        .state = .stopped,
        .enabled = false,
    },
}
```

### Directory Resource
```zig
pub const DirectoryResource = struct {
    base: ResourceBase = .{},
    path: []const u8,
    mode: ?u32 = null,
    owner: ?[]const u8 = null,
    group: ?[]const u8 = null,
    state: DirState = .present,  // DEFAULT: create/ensure present
};
```

---

## Extensibility Guide

### Adding a New Resource Type

Follow this checklist when implementing a new resource:

#### 1. Create resource file: `src/resources/newresource.zig`

```zig
const std = @import("std");
const resource = @import("resource.zig");
const system = @import("../system.zig");

pub const NewResource = struct {
    base: resource.ResourceBase = .{},
    
    // Resource-specific fields with sensible defaults
    name: []const u8,
    some_attribute: []const u8,
    optional_attribute: ?u32 = null,
    state: NewResourceState = .desired_default,
    
    pub const NewResourceState = enum { desired_default, alternative };
    
    // Implement required interface
    pub fn check(self: *NewResource, sys: *const system.SystemInfo) !resource.ResourceState {
        // 1. Read current system state
        // 2. Compare with desired state (self.*)
        // 3. Return .satisfied or .needs_change
    }
    
    pub fn apply(self: *NewResource, sys: *const system.SystemInfo, dry_run: bool) !resource.ResourceResult {
        // 1. If dry_run, just return what would happen
        // 2. Otherwise, make the actual changes
        // 3. Return result with changed=true/false
    }
    
    pub fn describe(self: *const NewResource) []const u8 {
        // Return human-readable description like "NewResource myname"
        return self.name;
    }
};
```

#### 2. Add to manifest parser (`parser.zig`)

- A `NewResourceSpec` struct: every manifest attribute with its default, plus `allow_failure`, without the key field or `base`
- A `newresources: []NewResource = &.{}` field on `Manifest`
- A branch in `Parser.parseRoot` that calls `p.section(NewResourceSpec, node, paths)` and copies each entry into a `NewResource`
- `notify: []const Notify = &.{}` on the spec (copied into `base` with `p.notifies(e)`) if a change to the resource can call for a service restart; targets are resolved after the whole manifest is read
- The section name in `sections_list`, and tests for the section and a rejected unknown attribute

Without the branch, manifests using the section are rejected as unknown.

#### 3. Add to application loop (`apply.zig`)

```zig
// Add to applyResources function
if (manifest.newresources) |newres_map| {
    var iter = newres_map.iterator();
    while (iter.next()) |entry| {
        try applySingleResource(entry.value_ptr, system, dry_run);
    }
}
```

#### 4. Write unit tests (`test/resources/newresource_test.zig`)

```zig
const std = @import("std");
const testing = std.testing;
const NewResource = @import("../../src/resources/newresource.zig").NewResource;
const system = @import("../../src/system.zig");

test "NewResource check - satisfied" {
    // Test when resource is already in desired state
    var resource = NewResource{
        .name = "test",
        .some_attribute = "value",
    };
    
    // Mock system info
    var sys_info = system.SystemInfo{
        .os_family = .debian,
        .pkg_manager = .apt,
        .init_system = .systemd,
    };
    
    const state = try resource.check(&sys_info);
    try testing.expectEqual(.satisfied, state);
}

test "NewResource check - needs change" {
    // Test when resource needs modification
}

test "NewResource apply - success" {
    // Test successful application
}

test "NewResource apply - dry run" {
    // Test that dry run doesn't modify anything
}

test "NewResource apply - failure" {
    // Test error handling
}
```

#### 5. Document in man page (`doc/accord-resources.7`)

Add section describing the new resource type, its attributes, and examples.

---

### Adding Platform Support

To add support for a new OS or platform:

#### 1. Update `system.zig` enums

```zig
pub const OsFamily = enum {
    // ... existing
    newos,  // Add your OS
};

pub const PkgManager = enum {
    // ... existing
    newpkg,  // Add package manager
};
```

#### 2. Update detection logic

```zig
pub fn detect() !SystemInfo {
    var info: SystemInfo = undefined;
    
    // Detect OS family
    if (try detectNewOs()) {
        info.os_family = .newos;
        info.pkg_manager = .newpkg;
        info.init_system = try detectInitSystem();
        return info;
    }
    
    // ... existing detection
}

fn detectNewOs() !bool {
    // Check for OS-specific files, commands, etc.
    // Example: check /etc/newos-release exists
    const file = std.fs.openFileAbsolute("/etc/newos-release", .{}) catch |err| {
        if (err == error.FileNotFound) return false;
        return err;
    };
    file.close();
    return true;
}
```

#### 3. Implement platform-specific operations in resources

```zig
// In src/resources/package.zig
pub fn apply(self: *PackageResource, sys: *const system.SystemInfo, dry_run: bool) !resource.ResourceResult {
    return switch (sys.pkg_manager orelse return error.NoPkgManager) {
        .apt => try applyApt(self, dry_run),
        .newpkg => try applyNewPkg(self, dry_run),  // ADD THIS
        // ... other package managers
        else => error.UnsupportedPkgManager,
    };
}

fn applyNewPkg(self: *PackageResource, dry_run: bool) !resource.ResourceResult {
    const allocator = std.heap.page_allocator;
    
    const args = switch (self.state) {
        .installed => &[_][]const u8{ "newpkg", "install", self.name },
        .absent => &[_][]const u8{ "newpkg", "remove", self.name },
    };
    
    if (dry_run) {
        return .{
            .state = .needs_change,
            .message = "Would run newpkg",
            .changed = true,
        };
    }
    
    var child = std.ChildProcess.init(args, allocator);
    const result = try child.spawnAndWait();
    
    if (result != .Exited or result.Exited != 0) {
        return error.PackageOperationFailed;
    }
    
    return .{
        .state = .satisfied,
        .message = "Package operation completed",
        .changed = true,
    };
}
```

#### 4. Add platform-specific tests

```zig
test "Package install - newpkg" {
    // Test package operations on new platform
    // May need to skip on other platforms:
    if (builtin.os.tag != .newos) return error.SkipZigTest;
    
    // Test implementation
}
```

#### 5. Update documentation

- README.md: Add to supported platforms list
- doc/accord-resources.7: Note platform-specific behaviors
- AGENTS.md: Update roadmap

---

## Resource Implementation Examples

### Example: File Resource

**Status**: ✅ **IMPLEMENTED** (see `src/resources/file.zig`)

**Key Features**:
- Content management with SHA256 hashing for efficient comparison
- Atomic file writes (write to temp, then rename)
- Owner/group support (names and numeric IDs via libc)
- Mode/permissions setting
- Copy from source file support
- Mutually exclusive content/source validation

**Implementation Notes**:
- Uses SHA256 for content comparison (efficient for large files)
- Atomic writes prevent partial file states
- `ensurePresent` stages new content with `Staged` as `.<name>.accord-<hex>` in the target directory (exclusive create, 0600), sets owner and mode on the staged file, then `install` syncs it, opens the directory for fsync (before the rename, so a write-only directory fails with `error.DirectoryNotReadable` and the target untouched), renames it over the target and syncs the directory (`error.InstalledNotSynced` if only that fails; the cause is in `Staged.sync_error`). `NameTooLong` falls back to `.accord-<hex>`. The leading dot matters: sudo's `@includedir` reads every name without a dot, so Zig's `createFileAtomic` names (bare hex) would be read as sudoers while staged. Only creating an empty file still uses `createFileAtomic` + `link`
- Owner/group resolution via `utils.zig` helper functions
- See actual implementation below (simplified example from design phase):

```zig
// src/resources/file.zig (example/reference - see actual file for complete implementation)
const std = @import("std");
const fs = std.fs;
const resource = @import("resource.zig");
const system = @import("../system.zig");

pub const FileResource = struct {
    base: resource.ResourceBase = .{},
    
    path: []const u8,
    content: ?[]const u8 = null,
    source: ?[]const u8 = null,  // Copy from source file
    mode: ?u32 = null,           // Octal file mode (e.g., 0o644)
    owner: ?[]const u8 = null,
    group: ?[]const u8 = null,
    state: FileState = .present, // DEFAULT
    
    pub const FileState = enum { present, absent };
    
    pub fn check(self: *FileResource, sys: *const system.SystemInfo) !resource.ResourceState {
        _ = sys; // May need for platform-specific checks
        
        const file = fs.openFileAbsolute(self.path, .{}) catch |err| {
            return switch (err) {
                error.FileNotFound => if (self.state == .absent) 
                    .satisfied else .needs_change,
                else => error.CheckFailed,
            };
        };
        defer file.close();
        
        if (self.state == .absent) return .needs_change;
        
        // Check content if specified
        if (self.content) |desired_content| {
            const stat = try file.stat();
            if (stat.size != desired_content.len) return .needs_change;
            
            var buf = try std.heap.page_allocator.alloc(u8, stat.size);
            defer std.heap.page_allocator.free(buf);
            
            const actual_len = try file.readAll(buf);
            if (!std.mem.eql(u8, buf[0..actual_len], desired_content)) {
                return .needs_change;
            }
        }
        
        // Check mode if specified
        if (self.mode) |desired_mode| {
            const stat = try file.stat();
            const actual_mode = stat.mode & 0o777;
            if (actual_mode != desired_mode) {
                return .needs_change;
            }
        }
        
        // TODO: Check owner/group
        
        return .satisfied;
    }
    
    pub fn apply(self: *FileResource, sys: *const system.SystemInfo, dry_run: bool) !resource.ResourceResult {
        _ = sys;
        
        if (dry_run) {
            return .{
                .state = .needs_change,
                .message = "Would modify file",
                .changed = true,
            };
        }
        
        switch (self.state) {
            .absent => {
                try fs.deleteFileAbsolute(self.path);
                return .{
                    .state = .satisfied,
                    .message = "File removed",
                    .changed = true,
                };
            },
            .present => {
                // Write content
                if (self.content) |content| {
                    const file = try fs.createFileAbsolute(self.path, .{});
                    defer file.close();
                    try file.writeAll(content);
                } else if (self.source) |src| {
                    try fs.copyFileAbsolute(src, self.path, .{});
                }
                
                // Set mode
                if (self.mode) |mode| {
                    const file = try fs.openFileAbsolute(self.path, .{});
                    defer file.close();
                    try file.chmod(mode);
                }
                
                // TODO: Set owner/group (chown)
                
                return .{
                    .state = .satisfied,
                    .message = "File created/updated",
                    .changed = true,
                };
            },
        }
    }
    
    pub fn describe(self: *const FileResource) []const u8 {
        return self.path;
    }
};
```

### Example: Package Resource

**Status**: ✅ **IMPLEMENTED** (see `src/resources/package.zig`)

**Key Features**:
- apt, dnf/yum, apk and pkg backends (install/remove), all non-interactive
- Version pinning in each manager's syntax (`name=ver` or `name-ver`)
- Default state = installed

**Implementation Notes**:
- Backends are argv tables, not code paths: `checkArgv` (exits 0 when installed; apt also parses dpkg-query output) and `changeArgv`. A new manager is a new row in each plus a unit test.
- Environment variables are set with `env VAR=value cmd`, not `environ_map`, which would replace the whole environment.
- FreeBSD ships a `pkg` bootstrap stub; until `/usr/local/sbin/pkg` exists nothing counts as installed, and `ASSUME_ALWAYS_YES=yes` answers the bootstrap prompt.

```zig
// src/resources/package.zig (reference example)
const std = @import("std");
const resource = @import("resource.zig");
const system = @import("../system.zig");

pub const PackageResource = struct {
    base: resource.ResourceBase = .{},
    
    name: []const u8,
    state: PackageState = .installed,  // DEFAULT
    version: ?[]const u8 = null,
    
    pub const PackageState = enum { installed, absent };
    
    pub fn check(self: *PackageResource, sys: *const system.SystemInfo) !resource.ResourceState {
        return switch (sys.pkg_manager orelse return error.NoPkgManager) {
            .apt => try checkApt(self),
            else => error.UnsupportedPkgManager,
        };
    }
    
    fn checkApt(self: *PackageResource) !resource.ResourceState {
        // Run: dpkg -s <package> 2>/dev/null
        var child = std.ChildProcess.init(
            &[_][]const u8{ "dpkg", "-s", self.name },
            std.heap.page_allocator,
        );
        child.stderr_behavior = .Ignore;
        
        const result = try child.spawnAndWait();
        
        const is_installed = result == .Exited and result.Exited == 0;
        
        return if (is_installed == (self.state == .installed))
            .satisfied
        else
            .needs_change;
    }
    
    pub fn apply(self: *PackageResource, sys: *const system.SystemInfo, dry_run: bool) !resource.ResourceResult {
        return switch (sys.pkg_manager orelse return error.NoPkgManager) {
            .apt => try applyApt(self, dry_run),
            else => error.UnsupportedPkgManager,
        };
    }
    
    fn applyApt(self: *PackageResource, dry_run: bool) !resource.ResourceResult {
        const allocator = std.heap.page_allocator;
        
        const args = switch (self.state) {
            .installed => &[_][]const u8{
                "apt-get", "install", "-y", self.name,
            },
            .absent => &[_][]const u8{
                "apt-get", "remove", "-y", self.name,
            },
        };
        
        if (dry_run) {
            return .{
                .state = .needs_change,
                .message = "Would run apt-get",
                .changed = true,
            };
        }
        
        var child = std.ChildProcess.init(args, allocator);
        const result = try child.spawnAndWait();
        
        if (result != .Exited or result.Exited != 0) {
            return error.PackageOperationFailed;
        }
        
        return .{
            .state = .satisfied,
            .message = "Package operation completed",
            .changed = true,
        };
    }
    
    pub fn describe(self: *const PackageResource) []const u8 {
        return self.name;
    }
};
```

### Example: Service Resource

**Status**: ✅ **IMPLEMENTED** (see `src/resources/service.zig`)

**Key Features**:
- systemd, OpenRC and FreeBSD rc.d backends (start/stop/enable/disable)
- Default state = running, default enabled = true

**Implementation Notes**:
- Backends are argv tables: `runningArgv`, `enabledArgv`, `stateArgv`, `enableArgv`. OpenRC's enabled state is the `/etc/runlevels/default/<name>` link.
- `apply` re-reads the current state and runs only the commands that differ: rc.d's `onestart` exits 1 on a running service.
- rc.d uses the `one*` verbs, which act whether or not `<name>_enable` is set in rc.conf.

**Manifest Example**:
```zig
.services = .{
    .nginx = .{}, // Default: running + enabled
    .apache2 = .{
        .state = .stopped,
        .enabled = false,
    },
}
```

### Example: User and Group Resources

**Status**: ✅ **IMPLEMENTED** (see `src/resources/user.zig`, `src/resources/group.zig`)

- Tool set is `SystemInfo.user_tool`: `shadow` (useradd & co.), `busybox` (Alpine, always, even with shadow installed: a default Alpine has nothing else) or `pw` (FreeBSD). No extra packages.
- Current state comes from libc (`getpwnam`, `getgrgid`, `getgrent` member lists), never from tool output.
- `plan()` is pure: (tool, desired, current) -> list of argv. `check` is "plan is empty", `apply` runs the plan. Every tool set is unit-tested through it on the Mac.
- `error.UnsupportedChange` (with a logged reason) for uid/gid renumbering everywhere, and for shell/home/primary group changes on busybox, which has no usermod.
- `membership = .exact` removes supplementary groups not listed; the primary group is never added or removed (busybox `adduser -G` also lists the user as a member of it).
- Order: groups run before users, so removing a group that is still a user's primary group needs a separate earlier run for the user.

### Example: PackageCache Resource

**Status**: ✅ **IMPLEMENTED** (see `src/resources/package_cache.zig`)

- Refreshes the index with the system's manager (`refreshArgv`): apt-get update, dnf/yum makecache, apk update, pkg update
- Singular and nameless; runs BEFORE all other resources
- Always returns `.needs_change`: staleness is not portable to detect
- Manifest key `.package_cache`; `.apt_update` is parsed as an alias, so old manifests keep working

**Manifest Example**:
```zig
.{
    .package_cache = .{},  // Nameless pattern
    
    .packages = .{
        .nginx = .{},
    },
}
```

---

## Testing Strategy

### Unit Tests

Each resource and module should have comprehensive unit tests.

**Test File Structure**:
```zig
const std = @import("std");
const testing = std.testing;
const FileResource = @import("../src/resources/file.zig").FileResource;
const system = @import("../src/system.zig");

test "FileResource check - file exists and matches" {
    // Setup: create temp file with known content
    const tmp_path = "/tmp/accord-test-file";
    const test_content = "test content";
    
    const file = try std.fs.createFileAbsolute(tmp_path, .{});
    defer std.fs.deleteFileAbsolute(tmp_path) catch {};
    try file.writeAll(test_content);
    file.close();
    
    // Execute: check()
    var resource = FileResource{
        .path = tmp_path,
        .content = test_content,
    };
    
    var sys_info = system.SystemInfo{
        .os_family = .debian,
        .pkg_manager = .apt,
        .init_system = .systemd,
    };
    
    const state = try resource.check(&sys_info);
    
    // Assert: returns .satisfied
    try testing.expectEqual(.satisfied, state);
}

test "FileResource check - file missing" {
    var resource = FileResource{
        .path = "/tmp/accord-nonexistent-file",
        .content = "test",
    };
    
    var sys_info = system.SystemInfo{
        .os_family = .debian,
        .pkg_manager = .apt,
        .init_system = .systemd,
    };
    
    const state = try resource.check(&sys_info);
    try testing.expectEqual(.needs_change, state);
}

test "FileResource apply - creates file" {
    const tmp_path = "/tmp/accord-test-create";
    defer std.fs.deleteFileAbsolute(tmp_path) catch {};
    
    var resource = FileResource{
        .path = tmp_path,
        .content = "new content",
        .mode = 0o644,
    };
    
    var sys_info = system.SystemInfo{
        .os_family = .debian,
        .pkg_manager = .apt,
        .init_system = .systemd,
    };
    
    const result = try resource.apply(&sys_info, false);
    try testing.expectEqual(true, result.changed);
    
    // Verify file exists
    const file = try std.fs.openFileAbsolute(tmp_path, .{});
    defer file.close();
}

test "FileResource apply - dry run doesn't modify" {
    const tmp_path = "/tmp/accord-test-dryrun";
    
    var resource = FileResource{
        .path = tmp_path,
        .content = "content",
    };
    
    var sys_info = system.SystemInfo{
        .os_family = .debian,
        .pkg_manager = .apt,
        .init_system = .systemd,
    };
    
    _ = try resource.apply(&sys_info, true);
    
    // File should not exist
    const result = std.fs.openFileAbsolute(tmp_path, .{});
    try testing.expectError(error.FileNotFound, result);
}
```

**Run Tests**:
```bash
zig build test
```

### Integration Tests

Test complete manifest parsing and application.

```zig
test "apply manifest - all resources" {
    const manifest_content =
        \\.{
        \\    .files = .{
        \\        .@"/tmp/accord-integration-test.txt" = .{
        \\            .content = "hello accord",
        \\            .mode = 0o644,
        \\        },
        \\    },
        \\}
    ;
    
    // Parse manifest
    const manifest = try parser.parse(manifest_content);
    defer manifest.deinit();
    
    // Apply with dry_run=false
    const result = try apply.applyResources(manifest, &sys_info, false);
    
    try testing.expectEqual(@as(usize, 1), result.applied);
    try testing.expectEqual(@as(usize, 0), result.failed);
    
    // Verify file was created
    const file = try std.fs.openFileAbsolute("/tmp/accord-integration-test.txt", .{});
    defer file.close();
    defer std.fs.deleteFileAbsolute("/tmp/accord-integration-test.txt") catch {};
}
```

### System Tests

Run `scripts/vm-test.sh` before calling a change done if it touches resources, detection, `utils.zig` or anything OS-specific. It boots arm64 VMs of Ubuntu 26.04, Debian 13, Rocky 10, Alpine 3.24 (musl) and FreeBSD 15.1 on the Mac, runs the unit tests and per-resource checks in each as root, and prints an OS × check table. Every cell passes today, so any `FAIL` is a regression; a new OS or resource should arrive with its cells passing (see "Current results" in `test/vm/README.md`). That README covers adding an OS, debugging with `--keep` / `ssh`, and the per-OS gotchas.

`scripts/test-docker.sh` is a quicker Debian-only smoke test in a container (needs a container VM with more than 2 GB RAM, see Toolchain).

**Idempotency Test**:
```bash
# Run twice, second run should show 0 changes
accord apply manifest.zon
accord apply manifest.zon  # Should be all "already satisfied"
```

---

## Toolchain

Zig **0.17.1**, pinned in `mise.toml` (`mise install`), `build.zig.zon` (`minimum_zig_version`) and `docker/Dockerfile.debian` (`ZIG_VERSION` + per-arch SHA-256). Bump all three together. The code snippets elsewhere in this file predate 0.17 and are illustrative; `src/` is the source of truth for current std APIs.

0.17 idioms this codebase relies on:

- **`Io` comes from `SystemInfo`**: `main(init: std.process.Init)` receives `init.io`, stores it in `SystemInfo.io`; resources use `sys.io` for all filesystem (`std.Io.Dir.*Absolute(io, ...)`) and process (`std.process.spawn(io, ...)`, `std.process.run(gpa, io, ...)`) calls.
- **Tests** build `SystemInfo` literals with `.io = std.testing.io` and use `std.testing.io` for fixture file operations.
- **libc via `std.c`**: `@cImport` no longer exists. `utils.zig` calls `std.c.getpwnam`/`getgrnam`/`stat`/`fchownat` directly (`link_libc = true` in `build.zig`). `chown` stays on libc because `std.Io.Dir.setFileOwner` panics with "TODO" in 0.17.1; `std.Io.File.Stat` exposes no uid/gid.
- **Mode bits**: `stat.permissions.toMode()`, `File.Permissions.fromMode(mode)`.
- **Cross-compiling**: `zig build install test-bin -Dtarget=aarch64-linux-gnu|aarch64-linux-musl|aarch64-freebsd` builds `accord` and the unit test binary (`bin/accord-test`) for another OS; `scripts/vm-test.sh` relies on it. Anything using `std.c` types must compile for all three: `std.c.Stat` is `void` on Linux, so `utils.getFileOwnership` uses `statx` there.
- **Version**: `build.zig` imports `.version` from `build.zig.zon` and passes it to the code as `@import("build_options").version` and to the man pages. It is the only place to change it.
- **Man pages**: write `@VERSION@`/`@DATE@` in `.TH`; `zig build install` stamps them (`-Ddate=YYYY-MM-DD`). A content line starting with `.` (ZON examples) must be written `\&.` or mandoc drops it as an unknown macro. CI runs `mandoc -T lint -W warning` on the installed pages.
- **Directory fsync**: open the directory with `.iterate = true` first (`utils.openSyncable`); a plain `openDir` handle is `O_PATH` on Linux/FreeBSD and `fsync` on it panics with BADF. `utils.fsyncDir` calls libc `fsync`, not `File.sync`, which panics in debug builds on the EINVAL that filesystems unable to sync directories return; that EINVAL is treated as success.
- **Detection line**: `--log-level=debug` prints `os_family=… pkg_manager=… init_system=… user_tool=…` from `SystemInfo.detect`; the VM `detect` check asserts on its exact format.

Testing environments:

- On macOS 27+, Zig 0.15.x cannot link its build runner; only 0.17+ builds on the host.
- Building the 0.17 build runner peaks above 1.5 GB RSS; in a 2 GB podman/Docker VM without swap the `zig` process is OOM-killed (looks like a hang, then exit 137). Give the VM more memory.

## Code Patterns and Idioms

### Error Handling

Use Zig's error unions consistently:

```zig
pub fn doSomething() !void {
    // Use try for propagation
    try operationThatMightFail();
    
    // Use catch for handling
    const result = operationThatMightFail() catch |err| {
        std.log.err("Operation failed: {}", .{err});
        return err;
    };
}
```

### Memory Management

Use arena allocator for request-scoped allocations:

```zig
pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();
    
    // Use arena_allocator for temporary allocations
    // Everything freed automatically when arena.deinit() is called
}
```

### Comptime Polymorphism

Use `comptime` for generic resource handling:

```zig
fn applySingleResource(
    comptime T: type,
    resource: *T,
    system_info: *const SystemInfo,
    dry_run: bool,
) !void {
    const state = try resource.check(system_info);
    if (state == .satisfied) return;
    
    _ = try resource.apply(system_info, dry_run);
}
```

### String Formatting

Use `std.fmt` for consistent formatting:

```zig
const msg = try std.fmt.allocPrint(
    allocator,
    "[APPLY] {s} {s}... {s}",
    .{ resource_type, name, status }
);
defer allocator.free(msg);
```

---

## Future Roadmap

### Phase 1: Foundation - NEARLY COMPLETE ✅
- ✓ Project setup and documentation
- ✓ ZON manifest parser (std.zon, strict: unknown sections and attributes are errors)
- ✓ System detection (multi-platform: Linux, macOS, BSD)
- ✓ File resource (content, mode, owner, group) with SHA256 hashing and atomic writes
- ✓ Directory resource (mode, owner, group)
- ✓ Package resource (version pinning, state management)
- ✓ Service resource (state and enabled management)
- ✓ User resource (uid, primary/supplementary groups, membership, shell, home)
- ✓ Group resource (gid, state)
- ✓ Unit and integration tests (149 tests)
- ✓ Notifications: `.notify` restarts/reloads services, durably (journal in the state dir), `accord pending`
- ✓ CLI with proper flags and exit codes

### Phase 2: Platform Expansion
- ✓ Debian/Ubuntu (apt, systemd)
- ✓ RedHat family (dnf/yum, systemd)
- ✓ Alpine (apk, openrc)
- ✓ FreeBSD (pkg, rc)
- Arch Linux (pacman, systemd)
- macOS (brew, launchd)
- OpenBSD (pkg_add, rc)

### Phase 3: Daemon Mode
- Foreground `accord daemon` calling `cycle.applyOnce` periodically, under the host's init system (next)
- Optional background mode for continuous enforcement
- Watch manifest files for changes
- Periodic checks and convergence
- Socket-based control interface

### Phase 4: Advanced Features
- Manifest composition (include other manifests)
- Variables/interpolation (if needed)
- JSON output format for scripting
- Parallel resource application (where safe)
- Resource facts (query system state without applying)
- Rollback support

### Phase 5: Ecosystem
- Package manager integration (apt/yum repos)
- CI/CD examples and integrations
- Migration guides from Chef/Ansible/Salt
- Performance benchmarks
- Community resource library

---

## Common Pitfalls

### 1. Platform Detection
**Problem**: Assuming specific paths or commands exist  
**Solution**: Always check with `sys.pkg_manager` and handle `null` case

### 2. File Permissions
**Problem**: Running as non-root fails silently  
**Solution**: Fail with the underlying error (AccessDenied, ...) so the run exits 4 with the reason logged

### 3. Idempotency
**Problem**: Resource applies change even when not needed  
**Solution**: Always implement `check()` thoroughly, test by running twice

### 4. Error Messages
**Problem**: Generic errors that don't help debugging  
**Solution**: Include context (resource name, operation, system error)

### 5. Memory Leaks
**Problem**: Forgetting to free allocations  
**Solution**: Use arena allocator for request scope, always `defer` cleanup

### 6. Default Values
**Problem**: Not using Zig's default struct initialization  
**Solution**: Set defaults in struct definition, let parser use them

### 7. Sequential Processing
**Problem**: Trying to create dependency graphs  
**Solution**: Trust manifest ordering, keep it simple

---

## Development Workflow

### 1. Create Feature Branch
```bash
git checkout -b feature/new-resource
```

### 2. Implement Feature
- Write resource implementation with defaults
- Add unit tests
- Update parser and apply logic
- Update documentation

### 3. Test
```bash
mise install                           # Pinned Zig toolchain
zig build test                          # Unit tests
zig build -Doptimize=ReleaseSafe       # Build
./zig-out/bin/accord --version         # Smoke test
```

### 4. Integration Test
```bash
scripts/vm-test.sh                     # Every OS in test/vm/, as root, in throwaway VMs
```

### 5. Commit
```bash
git add .
git commit -m "Add new resource type: newresource"
```

## Releasing

Pushing a `vX.Y.Z` tag runs `.github/workflows/release.yml`: the CI checks, then `scripts/release.sh`, which fails unless the tag equals `build.zig.zon`'s version, builds the six archives (aarch64/x86_64 × linux-gnu, linux-musl, freebsd; ReleaseSafe, stripped, glibc 2.34 floor), writes `SHA256SUMS` and signs it with the `MINISIGN_SECRET_KEY` secret, checked against the committed `minisign.pub`. It then attests the archives and publishes a GitHub Release whose notes are the version's `CHANGELOG.md` section (a tag with `-`, like `v0.2.0-rc1`, is a prerelease).

1. Set `.version` in `build.zig.zon`; turn `CHANGELOG.md`'s section into `## [X.Y.Z] - YYYY-MM-DD`
2. `scripts/release.sh X.Y.Z`, then `scripts/vm-test.sh --release` (arm64, ~5 min); for larger changes also `--arch x86_64 --release` (emulated, ~10 min cached). Every cell must pass
3. Commit, `git tag vX.Y.Z`, push the commit and the tag
4. Check the release page: six archives, `SHA256SUMS`, `SHA256SUMS.minisig`

One-time setup, done by the maintainer only: `minisign -G -W -p minisign.pub -s minisign.key` (`-W`: no password, CI cannot type one), commit `minisign.pub`, store the contents of `minisign.key` as the repository secret `MINISIGN_SECRET_KEY`, and keep the key file offline.

---

## Questions for AI Agents

### When implementing a new resource:
1. What is the system state I'm managing?
2. What are sensible defaults for this resource?
3. How do I check if it's already in the desired state?
4. What commands/syscalls do I need to apply changes?
5. Is this operation idempotent?
6. What can fail, and how should I handle it?
7. Is this platform-specific?

### When adding platform support:
1. How do I detect this platform reliably?
2. What package manager(s) does it use?
3. What init system(s) does it use?
4. Are there platform-specific resource behaviors?
5. What testing environment can I use (Docker/VM)?

### When debugging:
1. What does the verbose output show?
2. Does the check() method correctly detect state?
3. Is apply() truly idempotent?
4. Are errors properly propagated?
5. Is the platform correctly detected?
6. Are defaults being applied correctly?

---

## Contact and Contribution

Repository: https://github.com/mateuszkwiatkowski/accord

This project follows UNIX philosophy and simplicity principles. When in doubt:
- Prefer explicit over implicit
- Prefer simple over clever
- Prefer readable over terse
- Use sensible defaults
- Test thoroughly
- Document clearly

Questions? Check README.md or man pages first, then open an issue on GitHub.
