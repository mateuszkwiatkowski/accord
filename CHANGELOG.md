# Changelog

All notable changes to accord. Versions follow [Semantic Versioning](https://semver.org);
the release workflow publishes the section of the tagged version as its release notes.

## [Unreleased]

### Changed
- File updates are staged as `.<name>.accord-<random>` in the target directory (created exclusively, 0600) and renamed into place, with the contents and the directory synced. The dot keeps half-written files out of `/etc/sudoers.d` (sudo skips names with a dot), `cron.d` and `*.conf` globs; before, the temporary name had no dot and was read by sudo for as long as it existed. On filesystems with short names (eCryptfs) the name falls back to `.accord-<random>`. If the directory sync fails after the rename, the error says the new content is in place, and why the sync failed
- Replacing a file's content needs read permission on its directory, to sync it. Before, a directory that was writable but not readable (`-wx`) was enough; now the update fails with the file left unchanged and an error saying the directory cannot be read

### Fixed
- Saving the journal of owed service actions failed (`Unexpected`) on filesystems that cannot sync directories and answer `EINVAL` (some FUSE, CIFS and 9p mounts), so no resource with `.notify` could be applied with its state directory there. Such a directory sync is now skipped, with a debug log line

## [0.2.0] - 2026-11-30

### Added
- `.notify` on packages, groups, users, directories and files: restart or reload a declared service when the resource changes. Requests coalesce (`.restart` wins over `.reload`); a stopped service is started instead
- Owed actions are durable: recorded in the state directory before the change and cleared only once the service reports running, so an interrupted run or a failed restart is retried by the next run (at least once)
- `accord pending` lists owed actions; `--cancel=SERVICE` forgets them. Actions owed to a service the manifest omits or declares `.stopped` are kept and reported, not dropped
- `--state-dir=DIR`; a lock in it keeps two applies from running at once

### Changed
- `apply` (not `--dry-run`) needs a usable state directory: `/var/lib/accord` (Linux) or `/var/db/accord` as root, `~/.local/state/accord` otherwise. It is created 0700, and refused if another user owns or can write it (exit 1)
- File replacements are staged privately and get their mode and ownership before being renamed into place; new files without a mode are 0600
- File checks compare `source` contents; mode checks include setuid, setgid and sticky bits; pinned package versions are checked
- A `.present` file without content or source is created empty if missing

## [0.1.0] - 2026-11-26

First release.

### Resources
- `directories` and `files`: mode, owner and group (names or numeric ids), content or a source file, atomic writes, removal
- `packages`: apt, dnf/yum, apk and pkg, with version pinning
- `services`: systemd, OpenRC and FreeBSD rc.d, running/stopped and enabled at boot
- `package_cache`: refresh the package index before installing (`apt_update` is accepted as an alias)
- `groups` and `users`: gid, uid, primary and supplementary groups (`membership = .append` or `.exact`), shell, home, removal; with only the tools each OS ships (useradd & co., busybox, pw)

### Manifests
- Parsed with Zig's ZON parser; unknown sections or attributes, wrong types and syntax errors stop accord before anything is applied (exit 2, with file:line:column)
- Sections apply in a fixed order: package cache, packages, groups, users, directories, files, services; resources within a section in manifest order

### Platforms
- Debian, Ubuntu, RHEL family (Rocky, Alma, Fedora), Alpine Linux and FreeBSD, on aarch64 and x86_64
- Release archives for Linux (glibc 2.34+ or static musl) and FreeBSD 14+, with signed checksums
