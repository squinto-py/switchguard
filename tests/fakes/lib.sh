# Builds a pretend NixOS under $ROOT: two or more toy systems, and stand-ins for systemd and Nix in $ROOT/fakes.
# The tests and the demo use it, so both run without root, Nix or systemd. tests/vm.nix covers the real ones.
# shellcheck shell=bash

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
STORE=$ROOT/nix/store
PROFILES=$ROOT/nix/var/nix/profiles
export ROOT

new_host() {
	mkdir -p "$STORE" "$PROFILES" "$ROOT/run" "$ROOT/units/system" "$ROOT/transient" "$ROOT/fakes"
	local name
	for name in systemctl systemd-run journalctl nix-env nix-store; do
		ln -sf "$here/fake" "$ROOT/fakes/$name"
	done
	cat >"$ROOT/config" <<-END
		ROOT='$ROOT'
		POLL=0.1
		LEVEL=2
		HEALTH_TIMEOUT=1
		REVERT_AFTER=600
		HEALTH_COMMAND=''
		HEALTH_UNITS=(web.service)
		IGNORE_UNITS=()
		USERS=()
	END
}

# new_system NAME LEVEL REVISION UNIT... makes a system that contains switchguard and prints its path.
new_system() {
	local name=$1 level=$2 revision=$3 t unit
	shift 3
	t=$STORE/$(printf '%s' "$name" | sha256sum | cut -c1-32)-$name
	mkdir -p "$t/bin" "$t/sw/bin" "$t/etc/switchguard" "$t/etc/systemd/system" "$t/etc/systemd/user"
	ln -s "$here/fake" "$t/bin/switch-to-configuration"
	ln -s "$here/switchguard" "$t/sw/bin/switchguard"
	ln -s "$here/switchguard" "$t/etc/switchguard/guard"
	echo "$level" >"$t/etc/switchguard/level"
	[ -z "$revision" ] || echo "$revision" >"$t/etc/switchguard/revision"
	for unit; do echo "[Unit]" >"$t/etc/systemd/system/$unit"; done
	echo "$t"
}

# boot SYSTEM makes it generation 1, runs it, and starts its units.
boot() {
	local unit
	ln -s "$1" "$PROFILES/system-1-link"
	ln -s system-1-link "$PROFILES/system"
	ln -s "$1" "$ROOT/run/current-system"
	for unit in "$1"/etc/systemd/system/*; do set_unit "${unit##*/}" active running; done
}

set_unit() { echo "$2 $3" >"$ROOT/units/${4:-system}/$1"; }  # set_unit UNIT ACTIVE SUB [user.NAME]
switchguard() { "$here/switchguard" "$@"; }
