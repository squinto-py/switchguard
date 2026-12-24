#!/usr/bin/env bash
# Replays a bad switch in a temporary directory: switchguard refuses a system from the wrong branch, and returns from
# a system that breaks after its switch was killed. It needs no root, Nix or systemd. The real switchguard script runs
# against small stand-ins for systemd and Nix; `nix flake check` does the same on real NixOS virtual machines.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
cleanup() {
	rm -rf "$tmp/transient"  # stops the timer of the pretend host
	wait 2>/dev/null || true
	rm -rf "$tmp"
}
trap cleanup EXIT

export ROOT=$tmp
. "$root/tests/fakes/lib.sh"
new_host
cat >>"$ROOT/config" <<-END
	HEALTH_TIMEOUT=30
	REVERT_AFTER=6
END

a=$(printf 'a%.0s' {1..40}) b=$(printf 'b%.0s' {1..40})
base=$(new_system nixos-main 2 "$a" web.service metrics.service backup.timer)
wrong=$(new_system nixos-wrong-branch 1 "$b" web.service)
rm -r "$wrong/etc/switchguard" "$wrong/sw/bin"
broken=$(new_system nixos-broken 2 "$b" web.service metrics.service backup.timer)
echo fails >>"$broken/etc/systemd/system/metrics.service"
boot "$base"

pretty() { sed -u -e "s|$STORE/[0-9a-f]*-||g" -e 's/^/    /'; }
show() {
	echo "    running system: $(readlink -f "$ROOT/run/current-system" | pretty | tr -d ' ')"
	echo "    metrics.service: $(cut -d' ' -f1 "$ROOT/units/system/metrics.service")"
}

echo "1. The running system has safety level 2 and three units"
show
echo
echo "2. Switch to a system from a branch that lost two units and switchguard itself"
echo "    \$ switchguard switch ./result"
switchguard switch "$wrong" 2>&1 | pretty || true
show
echo
echo "3. Switch to a system that keeps everything but breaks metrics.service, and kill switchguard halfway"
setsid "$root/tests/fakes/switchguard" switch "$broken" >"$tmp/switch.out" 2>&1 &
switch=$!
until [ "$(readlink -f "$ROOT/run/current-system")" = "$broken" ]; do sleep 0.1; done
sleep 1
kill -KILL -- "-$switch"
wait "$switch" 2>/dev/null || true
pretty <"$tmp/switch.out"
echo "    (killed)"
show
echo
echo "4. Do nothing. The timer still returns to the old system:"
until grep -q 'returned to' "$ROOT/revert.log" 2>/dev/null; do sleep 0.2; done
pretty <"$ROOT/revert.log"
show
