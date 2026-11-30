#!/bin/sh
#
# VM test: a "service" for the notify checks, installed under several names
# (accordfixture, accordfixture-noreload). Like most daemons it reads its
# config only when it starts or reloads, and it logs each time it does:
#
#   $dir/NAME.conf   its config
#   $dir/NAME.log    "start:<config>" or "reload:<config>", one per line
#   $dir/NAME.fail   if present, start fails
#   $dir/NAME.gate   if a FIFO, start blocks until something writes to it
#
#   NAME start|stop|status|reload

name="$(basename "$0")"
dir=/var/tmp/accord-vm-notify

case "${1:-}" in
start)
	[ ! -e "$dir/$name.fail" ] || exit 1
	[ ! -p "$dir/$name.gate" ] || cat "$dir/$name.gate" > /dev/null
	echo "start:$(cat "$dir/$name.conf")" >> "$dir/$name.log" && touch "$dir/$name.running"
	;;
stop) rm -f "$dir/$name.running" ;;
status) [ -e "$dir/$name.running" ] ;;
reload) echo "reload:$(cat "$dir/$name.conf")" >> "$dir/$name.log" ;;
*) exit 2 ;;
esac
