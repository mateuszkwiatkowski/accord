#!/bin/sh
#
# Runs inside a test VM, as root, from the directory scripts/vm-test.sh copied
# everything into. One check per invocation; exit status is the verdict and
# stdout/stderr is the check's log.
#
#   sh guest.sh unit|detect|files|packages|services|users|notify|actions|recovery
#
# vm.conf (the OS's test/vm/<os>.conf) supplies EXPECT_DETECT and SERVICE.

# shellcheck disable=SC1091,SC2012
set -u
cd "$(dirname "$0")" || exit 1
. ./vm.conf

ACCORD=./accord

fail() { printf 'FAIL: %s\n' "$*"; exit 1; }
step() { printf '\n==> %s\n' "$*"; }

# Run accord, show its output, and fail the check if it exits non-zero.
accord() {
	printf '$ accord %s\n' "$*"
	"$ACCORD" "$@" > accord.out 2>&1
	rc=$?
	cat accord.out
	[ "$rc" -eq 0 ] || fail "accord $* exited $rc"
}

# The second run of a manifest must change nothing.
assert_idempotent() {
	grep -q 'Summary: .* 0 applied, 0 failed' accord.out ||
		fail "second run of $1 was not a no-op"
}

# "mode owner group" of a path, from ls -ld: portable across GNU, BSD and
# busybox, unlike stat(1). The trailing SELinux/ACL marker (Rocky's ".") is
# dropped.
perms() {
	ls -ld "$1" | awk '{sub(/[.+@]$/, "", $1); print $1, $3, $4}'
}

# $2 is a case pattern
assert_perms() {
	got="$(perms "$1")"
	# shellcheck disable=SC2254
	case "$got" in $2) ;; *) fail "$1: expected '$2', got '$got'" ;; esac
	echo "ok: $1 $got"
}

check_unit() {
	./accord-test
}

check_detect() {
	printf '.{}\n' > empty.zon
	accord --log-level=debug apply empty.zon
	got="$(sed -n 's/^\[DEBUG\] \(os_family=.*\)$/\1/p' accord.out)"
	[ "$got" = "$EXPECT_DETECT" ] || fail "expected '$EXPECT_DETECT', got '$got'"
	echo "ok: $got"
}

check_files() {
	dir=/var/tmp/accord-vm-files
	rm -rf "$dir"

	step "dry run creates nothing"
	accord --dry-run apply files.zon
	[ ! -e "$dir" ] || fail "dry run created $dir"

	step "apply"
	accord apply files.zon
	assert_perms "$dir" "drwxr-x--- daemon daemon"
	assert_perms "$dir/content.txt" "-rw-r----- daemon daemon"
	# No group in the manifest: BSD gives new files the directory's group,
	# Linux the creator's, so only mode and owner are asserted.
	assert_perms "$dir/copied.txt" "-rw------- root *"
	# Exact bytes: the manifest's \n escape must be decoded
	printf 'hello from accord\n' | cmp -s - "$dir/content.txt" || fail "content.txt differs"
	cmp -s source.txt "$dir/copied.txt" || fail "copied.txt differs from its source"

	step "apply again (idempotency)"
	accord apply files.zon
	assert_idempotent files.zon

	step "drift is repaired"
	chmod 0644 "$dir/content.txt"
	echo tampered > "$dir/content.txt"
	accord apply files.zon
	assert_perms "$dir/content.txt" "-rw-r----- daemon daemon"
	printf 'hello from accord\n' | cmp -s - "$dir/content.txt" || fail "content.txt not restored"
	# Updates are staged as .<name>.accord-* and renamed: none may be left
	for f in "$dir"/.*.accord-*; do
		[ ! -e "$f" ] || fail "staged file left behind: $f"
	done
	echo "ok: no staged files left"

	rm -rf "$dir"
}

# Ask the package database directly, independently of accord's own check.
# Not `command -v`: Alpine's busybox has a tree applet of its own.
pkg_installed() {
	if command -v dpkg-query > /dev/null; then
		dpkg-query -W -f='${Status}' "$1" 2> /dev/null | grep -q "install ok installed"
	elif command -v rpm > /dev/null; then
		rpm -q "$1" > /dev/null 2>&1
	elif command -v apk > /dev/null; then
		apk info -e "$1" > /dev/null 2>&1
	else
		pkg info -e "$1" > /dev/null 2>&1
	fi
}

check_packages() {
	step "refresh package cache"
	accord apply package-cache.zon

	step "install tree"
	accord apply packages.zon
	pkg_installed tree || fail "tree is not installed"

	step "install again (idempotency)"
	accord apply packages.zon
	assert_idempotent packages.zon

	step "remove tree"
	accord apply packages-absent.zon
	! pkg_installed tree || fail "tree is still installed"

	step "remove again (idempotency)"
	accord apply packages-absent.zon
	assert_idempotent packages-absent.zon
}

# Ask the init system directly, independently of accord's own check.
# Prints "running|stopped enabled|disabled".
service_state() {
	if command -v systemctl > /dev/null; then
		systemctl is-active --quiet "$1" && r=running || r=stopped
		systemctl is-enabled --quiet "$1" && e=enabled || e=disabled
	elif command -v rc-service > /dev/null; then
		rc-service "$1" status > /dev/null 2>&1 && r=running || r=stopped
		rc-update show default | grep -qw "$1" && e=enabled || e=disabled
	else
		service "$1" status > /dev/null 2>&1 && r=running || r=stopped
		service "$1" enabled > /dev/null 2>&1 && e=enabled || e=disabled
	fi
	echo "$r $e"
}

service_manifest() {
	printf '.{\n    .services = .{\n        .@"%s" = .{ .state = .%s, .enabled = %s },\n    },\n}\n' \
		"$SERVICE" "$1" "$2" > "service-$1.zon"
}

# Apply a service manifest, check the init system agrees, and check a second
# run is a no-op.
service_to() {
	step "$SERVICE -> $1 $2"
	accord apply "service-$1.zon"
	[ "$(service_state "$SERVICE")" = "$1 $2" ] ||
		fail "$SERVICE is '$(service_state "$SERVICE")'"
	accord apply "service-$1.zon"
	assert_idempotent "service-$1.zon"
}

# Start, stop, start: every transition runs at least once, whatever state
# the image ships the service in, and it ends up running.
check_services() {
	echo "$SERVICE before: $(service_state "$SERVICE")"
	service_manifest stopped false
	service_manifest running true

	service_to running enabled
	service_to stopped disabled
	service_to running enabled
}

# Field $2 of $1's line in /etc/passwd or /etc/group ($3), checked without
# accord's own libc lookups.
dbfield() {
	awk -F: -v n="$1" -v f="$2" '$1 == n { print $f }' "$3"
}

# Groups listing $1 as a member, sorted, space-separated. Its primary group
# is left out: busybox adduser -G also lists the user there.
member_of() {
	primary="$(awk -F: -v g="$(dbfield "$1" 4 /etc/passwd)" '$3 == g { print $1 }' /etc/group)"
	awk -F: -v u="$1" -v p="$primary" '$1 != p { n = split($4, m, ","); for (i = 1; i <= n; i++) if (m[i] == u) print $1 }' /etc/group |
		sort | tr '\n' ' ' | sed 's/ $//'
}

assert_eq() {
	[ "$2" = "$3" ] || fail "$1: expected '$3', got '$2'"
	echo "ok: $1 = $2"
}

check_users() {
	user=accord-user
	owned=/var/tmp/accord-vm-owned.txt

	step "dry run creates nothing"
	accord --dry-run apply users.zon
	! grep -q "^$user:" /etc/passwd || fail "dry run created $user"
	! grep -q "^accord-app:" /etc/group || fail "dry run created accord-app"

	step "create groups, user and a file it owns"
	accord apply users.zon
	assert_eq "accord-app gid" "$(dbfield accord-app 3 /etc/group)" 4711
	grep -q "^accord-web:" /etc/group || fail "accord-web was not created"
	assert_eq "$user uid" "$(dbfield $user 3 /etc/passwd)" 4711
	assert_eq "$user gid" "$(dbfield $user 4 /etc/passwd)" 4711
	assert_eq "$user shell" "$(dbfield $user 7 /etc/passwd)" /bin/sh
	assert_eq "$user groups" "$(member_of $user)" "accord-web daemon"
	home="$(dbfield $user 6 /etc/passwd)"
	[ -d "$home" ] || fail "home $home was not created"
	assert_perms "$owned" "-* $user accord-app"

	step "apply again (idempotency)"
	accord apply users.zon
	assert_idempotent users.zon

	step "membership = .exact drops daemon"
	accord apply users-exact.zon
	assert_eq "$user groups" "$(member_of $user)" "accord-web"
	accord apply users-exact.zon
	assert_idempotent users-exact.zon

	step "change the shell"
	case "$EXPECT_DETECT" in
	*user_tool=busybox*)
		"$ACCORD" apply users-shell.zon > accord.out 2>&1 && fail "busybox shell change did not fail"
		cat accord.out
		grep -q "busybox cannot change" accord.out || fail "no unsupported-change message"
		echo "ok: refused on busybox"
		;;
	*)
		accord apply users-shell.zon
		assert_eq "$user shell" "$(dbfield $user 7 /etc/passwd)" /usr/sbin/nologin
		accord apply users-shell.zon
		assert_idempotent users-shell.zon
		;;
	esac

	step "remove the user and its home"
	rm -f "$owned"
	accord apply users-absent.zon
	! grep -q "^$user:" /etc/passwd || fail "$user still exists"
	[ ! -e "$home" ] || fail "home $home still exists"
	assert_eq "memberships left" "$(member_of $user)" ""
	accord apply users-absent.zon
	assert_idempotent users-absent.zon

	step "remove the groups"
	accord apply users-groups-absent.zon
	! grep -qE "^accord-(app|web):" /etc/group || fail "groups still exist"
	accord apply users-groups-absent.zon
	assert_idempotent users-groups-absent.zon
}

# Run accord expecting exit status $1 (not 0), and show its output
accord_exits() {
	want=$1
	shift
	printf '$ accord %s\n' "$*"
	"$ACCORD" "$@" > accord.out 2>&1
	rc=$?
	cat accord.out
	[ "$rc" -eq "$want" ] || fail "accord $* exited $rc, expected $want"
}

# Wait up to a minute for the shell condition $1
wait_for() {
	i=0
	until eval "$1"; do
		i=$((i + 1))
		[ "$i" -lt 60 ] || return 1
		sleep 1
	done
}

# Act on service $2 behind accord's back: start|stop|enable|disable|reset
svc() {
	if command -v systemctl > /dev/null; then
		case "$1" in
		reset) systemctl reset-failed "$2" ;;
		*) systemctl "$1" "$2" ;;
		esac
	elif command -v rc-service > /dev/null; then
		case "$1" in
		enable) rc-update add "$2" default ;;
		disable) rc-update del "$2" default ;;
		reset) rc-service "$2" zap ;;
		*) rc-service "$2" "$1" ;;
		esac
	else
		case "$1" in
		start | stop) service "$2" "one$1" ;;
		reset) ;;
		*) service "$2" "$1" ;;
		esac
	fi
}

NOTIFY_DIR=/var/tmp/accord-vm-notify
STATE=--state-dir=/var/tmp/accord-vm-notify.state

# Install fixture.sh as service $1 for this OS's init system, with a reload
# command unless $2 is "noreload"
install_service() {
	bin="/usr/local/sbin/$1"
	mkdir -p /usr/local/sbin
	install -m 0755 fixture.sh "$bin"
	if command -v systemctl > /dev/null; then
		{
			# No start rate limit: the checks restart it often in a few seconds
			printf '[Unit]\nDescription=accord notify test fixture\nStartLimitIntervalSec=0\n\n'
			printf '[Service]\nType=oneshot\nRemainAfterExit=yes\n'
			printf 'ExecStart=%s start\nExecStop=%s stop\n' "$bin" "$bin"
			[ "${2:-}" = noreload ] || printf 'ExecReload=%s reload\n' "$bin"
			printf '\n[Install]\nWantedBy=multi-user.target\n'
		} > "/etc/systemd/system/$1.service"
		systemctl daemon-reload
	elif command -v rc-service > /dev/null; then
		{
			printf '#!/sbin/openrc-run\n'
			printf 'start() { %s start; }\nstop() { %s stop; }\n' "$bin" "$bin"
			[ "${2:-}" = noreload ] || printf 'extra_started_commands=reload\nreload() { %s reload; }\n' "$bin"
		} > "/etc/init.d/$1"
		chmod 0755 "/etc/init.d/$1"
	else
		{
			printf '#!/bin/sh\n# PROVIDE: %s\n. /etc/rc.subr\n' "$1"
			printf 'name=%s\nrcvar=%s_enable\n' "$1" "$1"
			printf 'start_cmd="%s start"\nstop_cmd="%s stop"\nstatus_cmd="%s status"\n' "$bin" "$bin" "$bin"
			[ "${2:-}" = noreload ] || printf 'extra_commands=reload\nreload_cmd="%s reload"\n' "$bin"
			# shellcheck disable=SC2016
			printf 'load_rc_config $name\nrun_rc_command "$1"\n'
		} > "/usr/local/etc/rc.d/$1"
		chmod 0755 "/usr/local/etc/rc.d/$1"
	fi
}

# A clean slate for a notify check: fixture services installed, stopped and
# disabled, no config, logs or owed actions
notify_setup() {
	for s in accordfixture accordfixture_noreload; do
		if [ -e "/usr/local/sbin/$s" ]; then
			{ svc stop "$s"; svc reset "$s"; svc disable "$s"; } > /dev/null 2>&1
		fi
	done
	rm -rf "$NOTIFY_DIR" /var/tmp/accord-vm-notify.state
	install_service accordfixture
	install_service accordfixture_noreload noreload
}

# What service $1 (default accordfixture) has logged: "start:A reload:B ..."
fixture_log() {
	cat "$NOTIFY_DIR/${1:-accordfixture}.log" 2> /dev/null | tr '\n' ' ' | sed 's/ $//'
}

assert_log() {
	assert_eq "${2:-accordfixture} log" "$(fixture_log "${2:-}")" "$1"
}

# Manifest $1.zon: service $2 running, its config $3 notifying it of a $4
fixture_manifest() {
	cat > "$1.zon" <<-EOF
		.{
		    .directories = .{ .@"$NOTIFY_DIR" = .{ .mode = 0o755 } },
		    .files = .{
		        .@"$NOTIFY_DIR/$2.conf" = .{
		            .content = "$3\n",
		            .notify = .{.{ .service = "$2", .action = .$4 }},
		        },
		    },
		    .services = .{ .$2 = .{} },
		}
	EOF
}

# `accord pending` lists "$1 $2" (service, action)
assert_owed() {
	"$ACCORD" "$STATE" pending > pending.out 2>&1
	grep -q "^$1 $2 " pending.out || { cat pending.out; fail "$2 of $1 is not owed"; }
	echo "ok: $2 of $1 owed"
}

assert_nothing_owed() {
	"$ACCORD" "$STATE" pending > pending.out 2>&1
	grep -q 'No pending' pending.out || { cat pending.out; fail "actions still owed"; }
	echo "ok: nothing owed"
}

# Delivery: the restart owed by a config change survives accord being killed
check_notify() {
	notify_setup

	step "first apply: the new service starts once, with config A"
	accord "$STATE" apply notify-a.zon
	assert_log "start:A"
	accord "$STATE" apply notify-a.zon
	assert_idempotent notify-a.zon
	assert_log "start:A"

	step "accord is killed after writing config B, before the restart"
	mkfifo "$NOTIFY_DIR/blocker"
	"$ACCORD" "$STATE" apply notify-b.zon > accord.out 2>&1 &
	pid=$!
	wait_for "grep -qx B $NOTIFY_DIR/accordfixture.conf 2> /dev/null" ||
		{ kill -9 "$pid"; cat accord.out; fail "accordfixture.conf never became B"; }
	sleep 1
	kill -9 "$pid"
	wait "$pid" 2> /dev/null
	cat accord.out
	assert_log "start:A"
	rm "$NOTIFY_DIR/blocker"
	echo unblocked > "$NOTIFY_DIR/blocker"

	step "pending and dry run show the owed restart, and deliver nothing"
	printf '$ accord pending\n'
	"$ACCORD" "$STATE" pending | tee pending.out
	grep -q "^accordfixture restart File $NOTIFY_DIR/accordfixture.conf\$" pending.out || fail "restart not listed"
	accord "$STATE" --dry-run apply notify-b.zon
	grep -q 'Service accordfixture... would restart' accord.out || fail "dry run does not show the restart"
	assert_log "start:A"
	assert_owed accordfixture restart

	step "the next run delivers it: config B is loaded"
	accord "$STATE" apply notify-b.zon
	assert_log "start:A start:B"
	accord "$STATE" apply notify-b.zon
	assert_idempotent notify-b.zon
	assert_log "start:A start:B"
	assert_nothing_owed

	step "two changed files notify it: one restart"
	accord "$STATE" apply notify-c.zon
	assert_log "start:A start:B start:C"
	accord "$STATE" apply notify-c.zon
	assert_idempotent notify-c.zon
	assert_log "start:A start:B start:C"
}

# Actions: reload, coalescing, start instead of restart, enable is no
# delivery, directories and packages as sources, a service without reload
check_actions() {
	notify_setup
	conf="$NOTIFY_DIR/accordfixture.conf"

	step "a new service is started once, not also restarted"
	fixture_manifest act accordfixture A restart
	accord "$STATE" apply act.zon
	assert_log "start:A"

	step ".reload reloads the running service with the new config"
	fixture_manifest act accordfixture B reload
	accord "$STATE" apply act.zon
	assert_log "start:A reload:B"
	accord "$STATE" apply act.zon
	assert_idempotent act.zon
	assert_log "start:A reload:B"

	step "a reload and a restart owed in one run: one restart"
	cat > both.zon <<-EOF
		.{
		    .files = .{
		        .@"$conf" = .{ .content = "C\n", .notify = .{.{ .service = "accordfixture", .action = .reload }} },
		        .@"$NOTIFY_DIR/extra.conf" = .{ .content = "1\n", .notify = .{.{ .service = "accordfixture" }} },
		    },
		    .services = .{ .accordfixture = .{} },
		}
	EOF
	accord "$STATE" apply both.zon
	assert_log "start:A reload:B start:C"

	step "a service stopped by hand is started once, with the new config"
	svc stop accordfixture
	fixture_manifest act accordfixture D restart
	accord "$STATE" apply act.zon
	assert_log "start:A reload:B start:C start:D"
	assert_eq "state" "$(service_state accordfixture)" "running enabled"

	step "a service only disabled at boot is enabled, not restarted"
	svc disable accordfixture
	accord "$STATE" apply act.zon
	grep -q 'Summary: .* 1 applied, 0 failed' accord.out || fail "enabling was not the one change"
	assert_eq "state" "$(service_state accordfixture)" "running enabled"
	assert_log "start:A reload:B start:C start:D"

	step "a directory notifies when created and when its mode is repaired"
	cat > dir.zon <<-EOF
		.{
		    .directories = .{ .@"$NOTIFY_DIR/sub" = .{ .mode = 0o750, .notify = .{.{ .service = "accordfixture" }} } },
		    .services = .{ .accordfixture = .{} },
		}
	EOF
	accord "$STATE" apply dir.zon
	assert_log "start:A reload:B start:C start:D start:D"
	chmod 0700 "$NOTIFY_DIR/sub"
	accord "$STATE" apply dir.zon
	assert_log "start:A reload:B start:C start:D start:D start:D"
	accord "$STATE" apply dir.zon
	assert_idempotent dir.zon
	log="$(fixture_log)"

	step "a package notifies when installed and when removed"
	! pkg_installed tree || fail "tree must not be installed yet"
	for state in installed absent; do
		cat > "pkg-$state.zon" <<-EOF
			.{
			    .package_cache = .{},
			    .packages = .{ .tree = .{ .state = .$state, .notify = .{.{ .service = "accordfixture" }} } },
			    .services = .{ .accordfixture = .{} },
			}
		EOF
		log="$log start:D"
		accord "$STATE" apply "pkg-$state.zon"
		assert_log "$log"
		# The package cache always refreshes: no idempotency summary
		accord "$STATE" apply "pkg-$state.zon"
		assert_log "$log"
	done
	! pkg_installed tree || fail "tree is still installed"

	step "a service without a reload fails .reload, which stays owed"
	fixture_manifest noreload accordfixture_noreload X reload
	accord "$STATE" apply noreload.zon
	assert_log "start:X" accordfixture_noreload
	fixture_manifest noreload accordfixture_noreload Y reload
	if command -v rc-service > /dev/null; then
		# OpenRC gives every script a reload that, without a supervisor,
		# succeeds doing nothing: accord cannot tell. Documented in
		# accord-resources(7); this pins the behavior down.
		accord "$STATE" apply noreload.zon
		assert_log "start:X" accordfixture_noreload
		assert_nothing_owed
		return
	fi
	accord_exits 4 "$STATE" apply noreload.zon
	grep -q 'reload failed' accord.out || fail "no reload failure reported"
	assert_log "start:X" accordfixture_noreload
	assert_owed accordfixture_noreload reload
	accord "$STATE" pending --cancel=accordfixture_noreload
	assert_nothing_owed
}

# Recovery: failed restarts and inputs, a crash mid-restart, the lock, the
# state directory, actions owed to services the manifest does not run
check_recovery() {
	notify_setup
	conf="$NOTIFY_DIR/accordfixture.conf"
	fixture_manifest rec accordfixture A restart
	accord "$STATE" apply rec.zon
	assert_log "start:A"

	step "a failed restart stays owed; the next run retries it"
	touch "$NOTIFY_DIR/accordfixture.fail"
	fixture_manifest rec accordfixture B restart
	accord_exits 4 "$STATE" apply rec.zon
	assert_log "start:A"
	assert_owed accordfixture restart
	rm "$NOTIFY_DIR/accordfixture.fail"
	accord "$STATE" apply rec.zon
	assert_log "start:A start:B"
	assert_nothing_owed
	accord "$STATE" apply rec.zon
	assert_idempotent rec.zon

	step "a failed input withholds the restart; the next run delivers it"
	cat > partial.zon <<-EOF
		.{
		    .files = .{
		        .@"$conf" = .{ .content = "C\n", .notify = .{.{ .service = "accordfixture" }} },
		        .@"$NOTIFY_DIR/missing/extra.conf" = .{
		            .content = "1\n",
		            .allow_failure = true,
		            .notify = .{.{ .service = "accordfixture" }},
		        },
		    },
		    .services = .{ .accordfixture = .{} },
		}
	EOF
	accord_exits 4 "$STATE" apply partial.zon
	grep -q 'withheld' accord.out || fail "the restart was not withheld"
	grep -qx C "$conf" || fail "accordfixture.conf is not C"
	assert_log "start:A start:B"
	assert_owed accordfixture restart
	mkdir "$NOTIFY_DIR/missing"
	accord "$STATE" apply partial.zon
	assert_log "start:A start:B start:C"
	accord "$STATE" apply partial.zon
	assert_idempotent partial.zon

	step "accord killed during the restart: the next run restarts again"
	fixture_manifest rec accordfixture D restart
	mkfifo "$NOTIFY_DIR/accordfixture.gate"
	"$ACCORD" "$STATE" apply rec.zon > accord.out 2>&1 &
	pid=$!
	# Stopped: the start is waiting at the gate
	wait_for "[ ! -e $NOTIFY_DIR/accordfixture.running ]" ||
		{ kill -9 "$pid"; cat accord.out; fail "the restart never began"; }
	sleep 1
	kill -9 "$pid"
	wait "$pid" 2> /dev/null
	cat accord.out
	echo open > "$NOTIFY_DIR/accordfixture.gate" &
	wait_for "[ -e $NOTIFY_DIR/accordfixture.running ]" || fail "the interrupted start never finished"
	rm "$NOTIFY_DIR/accordfixture.gate"
	assert_log "start:A start:B start:C start:D"
	assert_owed accordfixture restart
	accord "$STATE" apply rec.zon
	assert_log "start:A start:B start:C start:D start:D"
	assert_nothing_owed
	accord "$STATE" apply rec.zon
	assert_idempotent rec.zon

	step "a second apply exits 1 while another holds the lock"
	mkfifo "$NOTIFY_DIR/blocker"
	cat > lock.zon <<-EOF
		.{
		    .files = .{
		        .@"$conf" = .{ .content = "E\n", .notify = .{.{ .service = "accordfixture" }} },
		        .@"$NOTIFY_DIR/copy" = .{ .source = "$NOTIFY_DIR/blocker" },
		    },
		    .services = .{ .accordfixture = .{} },
		}
	EOF
	"$ACCORD" "$STATE" apply lock.zon > first.out 2>&1 &
	pid=$!
	wait_for "grep -q 'copy... needs changes' first.out" ||
		{ kill -9 "$pid"; cat first.out; fail "the first apply never blocked"; }
	accord_exits 1 "$STATE" apply rec.zon
	grep -q 'another accord run holds' accord.out || fail "no lock message"
	kill -9 "$pid"
	wait "$pid" 2> /dev/null
	rm "$NOTIFY_DIR/blocker"
	# Killed after writing E: a restart is owed for the steps below
	assert_owed accordfixture restart

	step "an unsafe state directory stops the run before it changes anything"
	fixture_manifest rec accordfixture F restart
	chmod 0777 /var/tmp/accord-vm-notify.state
	accord_exits 1 "$STATE" apply rec.zon
	grep -q 'writable by nobody else' accord.out || fail "no state directory message"
	grep -qx E "$conf" || fail "applied despite a world-writable state directory"
	chmod 0700 /var/tmp/accord-vm-notify.state
	chown nobody /var/tmp/accord-vm-notify.state
	accord_exits 1 "$STATE" apply rec.zon
	grep -qx E "$conf" || fail "applied despite a state directory owned by nobody"
	chown 0 /var/tmp/accord-vm-notify.state
	assert_owed accordfixture restart

	step "an action owed to a service the manifest does not declare is kept"
	cat > other.zon <<-EOF
		.{ .directories = .{ .@"$NOTIFY_DIR" = .{ .mode = 0o755 } } }
	EOF
	accord "$STATE" apply other.zon
	grep -q 'Service accordfixture... action owed, but not in this manifest' accord.out || fail "not reported"
	assert_owed accordfixture restart

	step "... and not delivered to a service declared stopped"
	cat > stopped.zon <<-EOF
		.{ .services = .{ .accordfixture = .{ .state = .stopped, .enabled = false } } }
	EOF
	accord "$STATE" apply stopped.zon
	grep -q 'declared .stopped here: kept' accord.out || fail "not reported"
	assert_eq "state" "$(service_state accordfixture)" "stopped disabled"
	assert_owed accordfixture restart
	assert_log "start:A start:B start:C start:D start:D"

	step "a manifest that runs the service delivers it"
	fixture_manifest rec accordfixture E restart
	accord "$STATE" apply rec.zon
	assert_log "start:A start:B start:C start:D start:D start:E"
	assert_nothing_owed
	accord "$STATE" apply rec.zon
	assert_idempotent rec.zon
}

case "${1:-}" in
unit | detect | files | packages | services | users | notify | actions | recovery) "check_$1" ;;
*)
	echo "usage: $0 unit|detect|files|packages|services|users|notify|actions|recovery" >&2
	exit 2
	;;
esac
