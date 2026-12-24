#!/usr/bin/env bash
# switchguard: the running NixOS system decides whether the next one may replace it.
# The installed wrapper starts this script with a clean environment and its own configuration.
set -euo pipefail
trap '' PIPE  # a closed pipe must not kill this process, or a command that it runs, halfway
umask 022

VERSION=0.1.0
ROOT=""  # prefix for every path below; only the tests set it
POLL=2   # seconds between health checks, and between attempts to activate; only the tests change it
# The configuration sets LEVEL, HEALTH_TIMEOUT, REVERT_AFTER, HEALTH_COMMAND, HEALTH_UNITS, IGNORE_UNITS and USERS.
# shellcheck source=/dev/null
. "${SWITCHGUARD_CONF:?use the installed switchguard command}"

SELF=${SWITCHGUARD_SELF:?use the installed switchguard command}
STORE=$ROOT/nix/store
PROFILES=$ROOT/nix/var/nix/profiles
PROFILE=$PROFILES/system
CURRENT=$ROOT/run/current-system
APPROVED=$ROOT/var/lib/switchguard/approved
# Everything about a switch in progress is in /run, so a reboot clears it together with the timer.
RUN=$ROOT/run/switchguard
# Every switch has its own ID. $RUN/pending-ID exists from the moment before the timer is armed until somebody claims
# it, and a revert that claimed it renames it to $RUN/reverting-ID. The systemd units have the ID in their names too.
ID=$(date +%s%N)

help() {
	cat <<-'END' || true
		usage: switchguard check  [--repo DIR] TOPLEVEL   run the checks and change nothing
		       switchguard test   [--repo DIR] TOPLEVEL   activate until the next reboot
		       switchguard switch [--repo DIR] TOPLEVEL   activate and make it the boot default
		       switchguard commit                         make the running system the boot default
		       switchguard approve REVISION|TOPLEVEL      let one system drop running units, once
		       switchguard rollback [--dry-run]           return to the newest older generation that passes
		       switchguard revert                         run a pending auto-revert now
		       switchguard --help | --version
	END
}
usage() { help >&2; exit 2; }
# A closed terminal must not stop a switch, so a message that cannot be written is not an error.
say() { echo "switchguard: $*" 2>/dev/null || true; }
warn() { echo "switchguard: $*" >&2 || true; }
detail() { echo "  $*" >&2 || true; }
die() { warn "$*"; exit 2; }

running() { readlink -f "$CURRENT"; }

# The path must be a store path: anything else could change between the check and the activation.
toplevel() {
	local t
	t=$(readlink -f -- "$1") || die "no such path: $1"
	[[ "${t%/*}" == "$STORE" && -d "$t" ]] || die "not a system in $STORE: $1"
	echo "$t"
}

revision() {
	local r
	r=$(cat "$1/etc/switchguard/revision" 2>/dev/null) || return 0
	if [[ "$r" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then echo "$r"; fi
}

# --- The checks. Each one appends to `problems`. ---

# What every system must have before switchguard activates it, in either direction.
check_floor() {
	local t=$1 level guard
	[ -x "$t/bin/switch-to-configuration" ] || problems+=("not a switchable NixOS system: no bin/switch-to-configuration")
	level=$(cat "$t/etc/switchguard/level" 2>/dev/null) || level=""
	# shellcheck disable=SC2153  # LEVEL comes from the configuration
	if ! [[ "$level" =~ ^(0|[1-9][0-9]{0,8})$ ]]; then
		problems+=("no safety level: etc/switchguard/level is missing or invalid")
	elif [ "$level" -lt "$LEVEL" ]; then
		problems+=("safety level $level is below the running level $LEVEL")
	fi
	guard=$(readlink -f "$t/etc/switchguard/guard" 2>/dev/null) || guard=""
	if ! [ -x "$guard" ] || [ "$(readlink -f "$t/sw/bin/switchguard" 2>/dev/null)" != "$guard" ]; then
		problems+=("does not contain switchguard, so nothing would check the switch after it")
	fi
}

# Is UNIT in the unit directory of a system? An empty unit file, or a link to /dev/null, is a masked unit.
declares() { # TOPLEVEL system|user UNIT
	local dir=$1/etc/systemd/$2 unit=$3
	if [ -e "$dir/$unit" ]; then
		[ -s "$dir/$unit" ]
	elif [[ "$unit" == *@*.* ]]; then
		[ -s "$dir/${unit%%@*}@.${unit##*.}" ]
	else
		return 1
	fi
}

ignored() { # UNIT, or USER:UNIT
	local pattern
	for pattern in "${IGNORE_UNITS[@]}"; do
		# shellcheck disable=SC2053  # the pattern is a glob
		[[ "$1" != $pattern && "${1#*:}" != $pattern ]] || return 0
	done
	return 1
}

list_units() { # STATES [SYSTEMCTL-ARGUMENT...]; prints "UNIT SUB-STATE"
	local states=$1 out
	shift
	out=$(systemctl "$@" list-units --plain --no-legend --no-pager --full --state="$states") || return 1
	awk 'NF { print $1, $4 }' <<<"$out"
}
# The IDs of USERS, from before a switch, because the new system can lack a user.
declare -A uid=()
look_up_users() {
	local user
	for user in "${USERS[@]}"; do uid[$user]=$(id -u -- "$user" 2>/dev/null) || true; done
}
user_manager_runs() { # USER; 1 means that it does not run, and 2 that there is no answer
	local state
	[ -n "${uid[$1]:-}" ] || return 2
	! state=$(systemctl is-active "user@${uid[$1]}.service" 2>/dev/null) || return 0
	[ -n "$state" ] || return 2
	return 1
}

# Units that run now, that the running system declares, and that the new system does not.
check_dropped() {
	local t=$1 user units
	dropped=()
	if units=$(list_units active,reloading,activating); then
		find_dropped "$t" system "" "$units"
	else
		problems+=("could not list the running units")
	fi
	for user in "${USERS[@]}"; do
		user_manager_runs "$user" || {
			[ $? = 1 ] || problems+=("could not find out whether the user manager of $user runs")
			continue
		}
		if units=$(list_units active,reloading,activating --user -M "$user@"); then
			find_dropped "$t" user "$user:" "$units"
		else
			problems+=("could not list the running units of user $user")
		fi
	done
}
find_dropped() { # TOPLEVEL system|user PREFIX UNITS
	local unit _
	while read -r unit _; do
		[[ "$unit" =~ \.(service|socket|timer|path|mount|automount|swap)$ ]] || continue
		if declares "$CURRENT" "$2" "$unit" && ! declares "$1" "$2" "$unit" && ! ignored "$3$unit"; then
			dropped+=("$3$unit")
		fi
	done <<<"$4"
}

# Optional: the new revision must contain the running one.
check_ancestry() { # TOPLEVEL REPOSITORY
	local old new repo owner git rc=0
	old=$(revision "$CURRENT") new=$(revision "$1")
	if [ -z "$old" ] || [ -z "$new" ]; then
		problems+=("--repo needs a revision stamp in both systems: set system.configurationRevision")
		return
	fi
	# Git runs as the owner of the repository, because repository configuration can run commands.
	repo=$(readlink -e -- "$2") || die "no such repository: $2"
	owner=$(stat -c %U -- "$repo")
	git=(git -C "$repo")
	[ "$owner" = "$(id -un)" ] || git=(setsid -w runuser -u "$owner" -- env -i "PATH=$PATH" "${git[@]}")
	"${git[@]}" merge-base --is-ancestor "$old" "$new" </dev/null || rc=$?
	case $rc in
		0) ;;
		1) problems+=("revision $new does not contain the running revision $old") ;;
		*) problems+=("git could not compare $new with the running revision $old in $repo") ;;
	esac
}

gate() { # TOPLEVEL [REPOSITORY]
	local t=$1 rev problem
	problems=() dropped=() approval=""
	say "checking $t against safety level $LEVEL"
	check_floor "$t"
	check_dropped "$t"
	[ -z "${2:-}" ] || check_ancestry "$t" "$2"
	if [ ${#dropped[@]} -gt 0 ]; then
		rev=$(revision "$t")
		if [ -n "$rev" ] && [ -e "$APPROVED/$rev" ]; then
			approval=$APPROVED/$rev
		elif [ -e "$APPROVED/${t##*/}" ]; then
			approval=$APPROVED/${t##*/}
		fi
		if [ -n "$approval" ]; then
			say "drops running units, approved for ${approval##*/}: ${dropped[*]}"
		else
			problems+=("drops running units: ${dropped[*]}")
		fi
	fi
	[ ${#problems[@]} -gt 0 ] || return 0
	warn "REFUSED $t"
	for problem in "${problems[@]}"; do detail "- $problem"; done
	# An approval covers only the units, so do not suggest it when something else is wrong as well.
	if [ ${#dropped[@]} -gt 0 ] && [ -z "$approval" ] && [ ${#problems[@]} = 1 ]; then
		detail "To drop these units on purpose: switchguard approve ${rev:-$t}"
	fi
	exit 3
}

# --- Activation, health and revert ---

exists() { [ -e "$1" ]; }  # for a glob. The Bash in the wrapper has no `compgen`

lock() {
	mkdir -p "$RUN"
	# Commands that can outlive this process close descriptor 9, so that only this process holds the lock.
	exec 9>"$RUN/lock"
	flock -n 9 || die "another switchguard is running"
	if exists "$RUN"/pending-* || exists "$RUN"/reverting-*; then
		die "an auto-revert is pending or did not finish; wait for it, or run: switchguard revert"
	fi
}

# Run switch-to-configuration in its own unit, so that Ctrl-C or a lost connection cannot stop it halfway.
# Its output goes to the journal, because writing to a closed terminal could stop it too.
run_unit() { # NAME TOPLEVEL VERB [SYSTEMD-RUN-ARGUMENT...]
	local name=$1 t=$2 verb=$3 unit rc start tries=0 only_if=()
	shift 3
	# A revert first claims the switch, and then stops the units of the activation. One that starts later finds here that
	# the switch is claimed. The unit checks that itself, because this process can be held up at any point before it.
	# shellcheck disable=SC2016  # the unit expands these
	[ "$armed" != 1 ] || only_if=("$BASH" -c '[ ! -e "$1" ] || exec "${@:2}"' _ "$RUN/pending-$ID")
	while :; do
		rc=0 start=$(date +%s) unit=switchguard-$name-$ID-$tries
		systemd-run --unit="$unit" --collect --no-ask-password --quiet --wait --service-type=exec \
			-E NIXOS_INSTALL_BOOTLOADER=0 "$@" -- "${only_if[@]}" "$t/bin/switch-to-configuration" "$verb" </dev/null 9>&- || rc=$?
		journalctl -q -o cat --no-pager -u "$unit.service" --since "@$start" || true
		# 11 (EAGAIN) means that another switch-to-configuration holds the lock.
		[ "$rc" = 11 ] && [ $((tries += 1)) -lt 60 ] || return "$rc"
		sleep "$POLL"
	done
}

# Did a revert claim the switch that this process has armed? Then this process must not activate anything.
superseded() { [ "$armed" = 1 ] && [ ! -e "$RUN/pending-$ID" ]; }

# Failed units, sorted. The units of USERS look like USER:UNIT.
failed_units() {
	local user units all
	all=$(list_units failed,auto-restart) || return 1
	all=$(awk '{ print $1 }' <<<"$all")
	for user in "${USERS[@]}"; do
		user_manager_runs "$user" || { [ $? = 1 ] || return 1; continue; }
		units=$(list_units failed,auto-restart --user -M "$user@") || return 1
		all+=$'\n'$(awk -v user="$user" 'NF { print user ":" $1 }' <<<"$units")
	done
	sort <<<"$all"
}

# Record what runs now, then arm the timer that returns to it.
arm() {
	local user new=$RUN/new
	rm -rf "$new"
	mkdir -p "$new/users"
	ln -s "$prev" "$new/from"
	nix-store --realise "$prev" --add-root "$RUN/prev" >/dev/null \
		|| die "could not protect $prev from the garbage collector; nothing changed"
	list_units active >"$new/units" || die "could not list the running units; nothing changed"
	for user in "${USERS[@]}"; do
		user_manager_runs "$user" || {
			[ $? = 1 ] || die "could not find out whether the user manager of $user runs; nothing changed"
			continue
		}
		list_units active --user -M "$user@" >"$new/users/$user" \
			|| die "could not list the running units of user $user; nothing changed"
	done
	mv -T "$new" "$RUN/pending-$ID"
	if ! systemd-run --unit="switchguard-revert-$ID" --collect --quiet --on-active="$REVERT_AFTER" \
		--timer-property=AccuracySec=1s --description="Return to $prev" -- "$SELF" revert "$ID" 9>&-; then
		rm -rf "$RUN/pending-$ID"
		die "could not arm the auto-revert; nothing changed"
	fi
	armed=1
}

unhealthy_reasons() { # TOPLEVEL SECONDS-FOR-THE-COMMAND
	local t=$1 unit failed rc=0
	[ "$(running)" = "$t" ] || echo "it is not the running system"
	for unit in "${HEALTH_UNITS[@]}"; do
		# Only an approved drop excuses a health unit.
		[[ " ${dropped[*]} " == *" $unit "* ]] || systemctl is-active -q "$unit" || echo "$unit is not active"
	done
	if failed=$(failed_units); then
		while read -r unit; do
			[ -z "$unit" ] || ignored "$unit" || echo "$unit failed"
		done < <(comm -23 <(echo "$failed") <(echo "$failed_before"))
	else
		echo "could not list the failed units"
	fi
	# The output goes to a file, because writing to a closed terminal would make a good command fail. The output of
	# a root command can be private, so only root can read the file.
	rm -f "$RUN/health.log"
	(umask 077; : >"$RUN/health.log")
	[ -n "$HEALTH_COMMAND" ] || return 0
	env --default-signal=PIPE timeout -k 5 "$2" bash -c "$HEALTH_COMMAND" >"$RUN/health.log" 2>&1 </dev/null 9>&- || rc=$?
	case $rc in
		0) ;;
		124 | 137) echo "healthCommand failed: it did not finish in ${2}s" ;;
		*) echo "healthCommand failed with status $rc" ;;
	esac
}

# Healthy means three good checks in a row, because a crashing service can look active for a moment. The first of them
# must end within HEALTH_TIMEOUT. The other two only confirm it, so each gets that long again. Otherwise a slow command
# could never pass. The timer still limits all of it.
healthy() { # TOPLEVEL
	local good=0 reasons reason left end=$((SECONDS + HEALTH_TIMEOUT))
	while ! superseded; do
		left=$((good > 0 ? HEALTH_TIMEOUT : end - SECONDS))
		reasons=$(unhealthy_reasons "$1" $((left > 0 ? left : 1)))
		! superseded || break
		if [ -z "$reasons" ]; then
			[ $((good += 1)) -lt 3 ] || return 0
		else
			good=0
		fi
		sleep "$POLL"
		if [ $good = 0 ] && [ $SECONDS -ge $end ]; then
			warn "unhealthy after ${HEALTH_TIMEOUT}s:"
			while read -r reason; do detail "- $reason"; done <<<"$reasons"
			[[ "$reasons" != *"healthCommand failed"* ]] \
				|| awk '{ print "    healthCommand: " $0 }' "$RUN/health.log" >&2 || true
			return 1
		fi
	done
	return 1  # a revert has started, and the caller finds out as well
}

# Safe to run again: it activates the old system even if it already looks active, because an interrupted
# activation can leave services stopped.
revert() { # [ID]; without one, whichever switch is pending
	local id="" claimed from user file rc=0
	mkdir -p "$RUN"
	exec 8>"$RUN/revert.lock"
	flock 8
	for file in "$RUN"/pending-${1:-*} "$RUN"/reverting-${1:-*}; do
		[ ! -e "$file" ] || id=${file##*-}
	done
	claimed=$RUN/reverting-$id
	# One rename decides between the commit and the revert, so exactly one of them happens.
	if [ -z "$id" ] || { [ ! -e "$claimed" ] && ! mv -T "$RUN/pending-$id" "$claimed" 2>/dev/null; }; then
		say "nothing to revert"
		return 0
	fi
	from=$(readlink -f "$claimed/from")
	say "returning to $from"
	armed=""
	systemctl stop "switchguard-activate-$id-*.service" 2>/dev/null || true
	# NIXOS_NO_CHECK: a pre-switch check must not stop the way back.
	run_unit return "$from" test -E NIXOS_NO_CHECK=1 || rc=$?
	[ "$(running)" = "$from" ] || die "the revert to $from failed with status $rc; try again: switchguard revert"
	start_missing "$from" system "$claimed/units"
	for file in "$claimed"/users/*; do
		[ -e "$file" ] || continue
		user=${file##*/}
		start_missing "$from" user "$file" --user -M "$user@"
	done
	rm -rf "$claimed"
	systemctl stop "switchguard-revert-$id.timer" 2>/dev/null || true
	say "returned to $from"
}
start_missing() { # TOPLEVEL system|user UNITS-FILE [SYSTEMCTL-ARGUMENT...]
	local t=$1 scope=$2 file=$3 unit sub
	shift 3
	while read -r unit sub; do
		[[ "$unit $sub" =~ \.(service|timer|socket|path)\ (running|waiting|listening)$ ]] || continue
		declares "$t" "$scope" "$unit" || continue
		systemctl "$@" is-active -q "$unit" </dev/null || systemctl "$@" start "$unit" </dev/null \
			|| warn "could not start $unit"
	done <"$file"
}

set_profile() { # NIX-ENV-ARGUMENT...
	local out
	out=$(nix-env -p "$PROFILE" "$@" 2>&1) || { warn "nix-env failed: $out"; return 1; }
}

make_default() {
	local t=$1
	trap '' INT TERM HUP  # an interruption between the two steps would leave the boot loader behind the profile
	if ! set_profile --set "$t" || ! run_unit boot "$t" boot; then
		warn "$t is running, but the boot loader update failed; fix it, then run: switchguard commit"
		exit 4
	fi
	say "$t is the boot default"
}

try() { # test|switch TOPLEVEL [REPOSITORY]
	local verb=$1 t=$2 rc=0
	lock
	prev=$(running)
	gate "$t" "${3:-}"
	failed_before=$(failed_units) || die "could not list the failed units; nothing changed"
	trap '' INT TERM HUP
	arm
	trap 'warn "interrupted; the system returns to $prev within ${REVERT_AFTER}s, or now with: switchguard revert"; exit 130' INT TERM HUP
	say "activating $t; without proof of health, the system returns to $prev in ${REVERT_AFTER}s"
	run_unit activate "$t" test || rc=$?
	# 0 can also mean that a revert stopped the activation, because systemd counts SIGTERM as a clean exit.
	# 4 means that some unit is in a failed state, which can be older than this switch. The health check decides.
	case $rc in
		0 | 4) if healthy "$t"; then rc=0; else rc=1; fi ;;
		*) warn "switch-to-configuration failed with status $rc" ;;
	esac
	trap '' INT TERM HUP  # from here on, finish what was decided
	if [ $rc != 0 ] || ! mv -T "$RUN/pending-$ID" "$RUN/done-$ID" 2>/dev/null; then
		! superseded || warn "the auto-revert has already started; nothing was committed"
		revert "$ID"  # waits for a revert that has started, and does what is left to do
		exit 1
	fi
	armed=""
	rm -rf "$RUN/done-$ID"
	systemctl stop "switchguard-revert-$ID.timer" "switchguard-revert-$ID.service" 2>/dev/null || true
	[ -z "$approval" ] || rm -f "$approval"
	say "$t is healthy"
	if [ "$verb" = switch ]; then
		make_default "$t"
	else
		say "the boot default is unchanged; to keep this system, run: switchguard commit"
	fi
}

commit() {
	local t
	lock
	t=$(running)
	dropped=()
	failed_before=$(failed_units) || die "could not list the failed units; nothing changed"
	healthy "$t" || die "the running system is unhealthy; the boot default is unchanged"
	make_default "$t"
}

# Only generations before the running one are candidates, so a second rollback does not return to the bad system.
rollback() {
	local now n g t generations below problem target="" rc=0
	[ "$1" = 1 ] || lock
	now=$(running)
	n=$(readlink "$PROFILE" 2>/dev/null | sed -n 's/^.*system-\([0-9]\+\)-link$/\1/p') || true
	[ -n "$n" ] || die "cannot read the current generation from $PROFILE"
	generations=$(find "$PROFILES" -maxdepth 1 -name 'system-*-link' | sed -n 's/^.*system-\([0-9]\+\)-link$/\1/p' | sort -rn)
	# After `test`, the running system is no generation yet, and the boot default itself is the first candidate.
	# After an older generation was chosen in the boot menu, the ones between it and the boot default are not older.
	below=$((n + 1))
	for g in $generations; do
		if [ "$g" -le "$n" ] && [ "$(readlink -f "$PROFILES/system-$g-link" 2>/dev/null)" = "$now" ]; then below=$g; break; fi
	done
	for g in $generations; do
		t=$(readlink -f "$PROFILES/system-$g-link" 2>/dev/null) || continue
		# shellcheck disable=SC2015  # continue is meant to run whenever either test fails
		[ "$g" -lt "$below" ] && [ "$t" != "$now" ] || continue
		problems=()
		check_floor "$t"
		if [ ${#problems[@]} = 0 ]; then target=$t; break; fi
		warn "skipping generation $g:"
		for problem in "${problems[@]}"; do detail "- $problem"; done
	done
	[ -n "$target" ] || die "no older generation passes; to override: nixos-rebuild switch --rollback, or the boot menu"
	if [ "$1" = 1 ]; then say "would roll back to generation $g, $target"; else say "rolling back to generation $g, $target"; fi
	check_dropped "$target"
	[ ${#dropped[@]} = 0 ] || say "this stops running units: ${dropped[*]}"
	# A rollback is a way out of trouble, so an incomplete list does not stop it.
	for problem in "${problems[@]}"; do warn "$problem, so this list can be incomplete"; done
	[ "$1" = 0 ] || return 0
	trap '' INT TERM HUP  # if the activation fails, this process must put the profile back
	set_profile --switch-generation "$g" || die "nothing changed"
	run_unit rollback "$target" switch || rc=$?
	if [ "$(running)" != "$target" ]; then
		# The boot loader can already point to the target, so write it again.
		set_profile --switch-generation "$n" || die "the rollback failed with status $rc; check the boot default"
		run_unit boot "$(readlink -f "$PROFILE")" boot -E NIXOS_NO_CHECK=1 || warn "the boot loader update failed"
		die "the rollback failed with status $rc; the profile is back at generation $n"
	fi
	[ $rc = 0 ] || warn "switch-to-configuration exited with status $rc; check: systemctl --failed"
	say "rolled back to generation $g"
}

case "${1:-}" in
	--help | -h) help; exit ;;
	--version) echo "switchguard $VERSION"; exit ;;
esac
armed=""  # 1 while this process has an auto-revert armed
[ -n "$ROOT" ] || [ "$(id -u)" = 0 ] || die "run as root"
verb=${1:-}
[ $# = 0 ] || shift
look_up_users
case "$verb" in
	check | test | switch)
		repo=""
		if [ "${1:-}" = --repo ]; then
			repo=${2:-}
			[ -n "$repo" ] || usage  # an unset variable must not turn the check off
			shift 2
		fi
		[ $# = 1 ] || usage
		t=$(toplevel "$1")
		if [ "$verb" = check ]; then
			gate "$t" "$repo"
			say "$t passes"
		else
			try "$verb" "$t" "$repo"
		fi
		;;
	approve)
		[ $# = 1 ] || usage
		if [[ "$1" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then
			key=$1
		else
			[[ -e "$1" || ! "$1" =~ ^[0-9a-fA-F]{7,64}$ ]] || die "not a full lowercase commit hash of 40 or 64 characters: $1"
			key=$(toplevel "$1") key=${key##*/}
		fi
		mkdir -p "$APPROVED"
		: >"$APPROVED/$key"
		say "$key may drop running units, until its first healthy activation"
		;;
	rollback)
		case "$#:${1:-}" in
			0:) rollback 0 ;;
			1:--dry-run) rollback 1 ;;
			*) usage ;;
		esac
		;;
	commit)
		[ $# = 0 ] || usage
		commit
		;;
	revert)  # the timer passes the ID of its switch, so that it can never end a later one
		[ $# = 0 ] || [[ $# = 1 && "$1" =~ ^[0-9]+$ ]] || usage
		revert "$@"
		;;
	*) usage ;;
esac
