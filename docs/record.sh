#!/usr/bin/env bash
# Records what the real switchguard script does for every choice in docs/explorer.html, and writes it into that page.
# Usage: docs/record.sh
# Like examples/demo.sh, it runs on a pretend host with small stand-ins for systemd and Nix. It needs no root.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
page=$root/docs/explorer.html
work=$(mktemp -d)
trap 'rm -rf "$work"/*/transient; wait 2>/dev/null || true; rm -rf "$work"' EXIT

a=$(printf 'a%.0s' {1..40}) b=$(printf 'b%.0s' {1..40})

state() { # prints RUNNING-SYSTEM BOOT-DEFAULT METRICS-STATE
	local name
	for name in "$ROOT/run/current-system" "$PROFILES/system"; do
		name=$(readlink -f "$name")
		printf '%s ' "${name#"$STORE"/*-}"
	done
	cut -d' ' -f1 "$ROOT/units/system/metrics.service"
}
pretty() { sed -u -e "s|$STORE/[0-9a-f]*-||g" -e "s|$b|bbbbbbb|g"; }
json_lines() { sed -e 's/[\\"]/\\&/g' -e 's/.*/"&"/' | paste -sd, -; }

# scenario LEVEL GUARD DROP APPROVED BREAKS KILLED: each is 0 or 1, but LEVEL is 1, 2 or none.
scenario() {
	local key=$1-$2$3$4$5$6 next units=(web.service metrics.service) rc=0 mid='' pid
	ROOT=$work/$key
	mkdir -p "$ROOT"
	# shellcheck source=tests/fakes/lib.sh
	. "$root/tests/fakes/lib.sh"
	new_host
	printf 'HEALTH_TIMEOUT=1\nREVERT_AFTER=6\n' >>"$ROOT/config"
	boot "$(new_system nixos-main 2 "$a" web.service metrics.service backup.timer)"
	[ "$3" = 1 ] || units+=(backup.timer)
	next=$(new_system nixos-next "$1" "$b" "${units[@]}")
	[ "$1" != none ] || rm "$next/etc/switchguard/level"
	[ "$2" = 1 ] || rm "$next/etc/switchguard/guard" "$next/sw/bin/switchguard"
	[ "$5" = 0 ] || echo fails >>"$next/etc/systemd/system/metrics.service"
	[ "$4" = 0 ] || switchguard approve "$b" >/dev/null
	if [ "$6" = 0 ]; then
		switchguard switch "$next" >"$ROOT/out" 2>&1 || rc=$?
	else
		# A health check that is never satisfied in time keeps switchguard waiting until it is killed.
		printf 'HEALTH_TIMEOUT=30\nHEALTH_COMMAND="sleep 20"\n' >>"$ROOT/config"
		setsid "$here/switchguard" switch "$next" >"$ROOT/out" 2>&1 &
		pid=$!
		until [ -e "$ROOT/run/switchguard/health.log" ]; do sleep 0.1; done  # the activation is over
		kill -KILL -- "-$pid"
		wait "$pid" 2>/dev/null || true
		rc=137
		mid=$(state)
		[[ "$mid" == nixos-next* ]] || { echo "record: this machine is too slow, the timer ended before the kill" >&2; exit 1; }
		until grep -q 'returned to' "$ROOT/revert.log" 2>/dev/null; do sleep 0.2; done
	fi
	{
		printf '"%s": {"exit": %d, "out": [%s]' "$key" "$rc" "$(pretty <"$ROOT/out" | json_lines)"
		[ -z "$mid" ] || printf ', "killed": "%s", "timer": [%s]' "$mid" "$(pretty <"$ROOT/revert.log" | json_lines)"
		printf ', "end": "%s"}\n' "$(state)"
	} >"$ROOT/json"
}

jobs=()
for level in 2 1 none; do
	for flags in {0,1}{0,1}{0,1}; do # GUARD DROP APPROVED
		for run in {0,1}{0,1}; do # BREAKS KILLED
			# A refused system never runs, so what it would do doesn't matter.
			if [ "$level" != 2 ] || [ "${flags:0:1}" = 0 ] || [ "${flags:1}" = 10 ]; then [ "$run" = 00 ] || continue; fi
			(trap - EXIT; scenario "$level" "${flags:0:1}" "${flags:1:1}" "${flags:2:1}" "${run:0:1}" "${run:1:1}") &
			jobs+=($!)
		done
	done
done
for job in "${jobs[@]}"; do wait "$job"; done

{ echo '{'; cat "$work"/*/json | LC_ALL=C sort | sed '$!s/$/,/'; echo '}'; } >"$work/data"
grep -q '^<script type="application/json" id="data">$' "$page"
sed -i -e '/^<script type="application\/json" id="data">$/,/^<\/script>$/{//!d}' \
	-e "/^<script type=\"application\/json\" id=\"data\">\$/r $work/data" "$page"
