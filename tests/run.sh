#!/usr/bin/env bash
# Offline tests of src/switchguard.sh on a pretend host. Every test gets its own temporary directory, and all of
# them run at the same time. Usage: tests/run.sh [NAME...]
# shellcheck disable=SC2016,SC2153,SC2154  # quoted commands for later; variables from setup and fakes/lib.sh
set -uo pipefail
cd "$(dirname "$0")" || exit
tmp=$(mktemp -d)
trap 'until rm -rf "$tmp" 2>/dev/null; do sleep 0.1; done' EXIT  # a last process may still write there

me=$(id -un)
A=$(printf 'a%.0s' {1..40}) B=$(printf 'b%.0s' {1..40}) C=$(printf 'c%.0s' {1..40})

# --- Helpers ---

setup() { # a host that runs `base`, a good successor, and a system from the wrong branch
	. fakes/lib.sh
	new_host
	base=$(new_system base 2 "$A" web.service metrics.service backup.timer getty@.service)
	good=$(new_system good 2 "$B" web.service metrics.service backup.timer getty@.service)
	fewer=$(new_system fewer 2 "$C" web.service)
	wrong=$(new_system wrong 2 "$C" web.service)
	rm -r "$wrong/etc/switchguard" "$wrong/sw"
	boot "$base"
	rm "$ROOT/units/system/getty@.service"
}
config() { echo "$1" >>"$ROOT/config"; }
fault() { mkdir -p "$ROOT/faults"; touch "$ROOT/faults/$1"; }
fail() { echo "line ${BASH_LINENO[1]}: $*"; [ ! -e "$ROOT/out" ] || cat "$ROOT/out"; exit 1; }
# expect STATUS WORD... -- ARGUMENT... runs switchguard and checks its exit status and that it prints every WORD.
expect() {
	local want=$1 words=() word rc=0
	shift
	while [ "$1" != -- ]; do words+=("$1"); shift; done
	shift
	switchguard "$@" >"$ROOT/out" 2>&1 || rc=$?
	[ $rc = "$want" ] || fail "switchguard $*: exit $rc, expected $want"
	for word in "${words[@]}"; do grep -qF -- "$word" "$ROOT/out" || fail "switchguard $*: does not print: $word"; done
}
user_units() { # gives the current user a running service that `base` and `good` declare
	config "USERS=(nobody $me)"  # nobody has no user manager here
	mkdir "$ROOT/units/user.$me"
	echo "[Unit]" | tee "$base/etc/systemd/user/notes.service" >"$good/etc/systemd/user/notes.service"
	set_unit notes.service active running "user.$me"
}
hold_activation_lock() { exec 6>"$ROOT/switch-to-configuration.lock"; flock 6; }
locked_out() { grep -qs "switch-to-configuration: locked" "$ROOT/log"; }
silent_about() { ! grep -qF -- "$1" "$ROOT/out" || fail "prints: $1"; }
runs() { [ "$(readlink -f "$ROOT/run/current-system")" = "$1" ] || fail "${1##*/} is not running"; }
default_is() { [ "$(readlink -f "$PROFILES/system")" = "$1" ] || fail "${1##*/} is not the boot default"; }
active() { [[ "$(cat "$ROOT/units/${2:-system}/$1" 2>/dev/null)" == active* ]] || fail "$1 is not active"; }
wait_for() { for _ in {1..600}; do ! "$@" || return 0; sleep 0.1; done; fail "timed out: $*"; }
kill_during_health_check() { # starts a switch to $good and kills it where only the timer can still act
	config "HEALTH_COMMAND='touch \"\$ROOT/checking\"; sleep 30'"
	config "HEALTH_TIMEOUT=30"
	setsid "$here/switchguard" switch "$good" >/dev/null 2>&1 &
	wait_for test -e "$ROOT/checking"
	kill -KILL -- "-$!"
	wait 2>/dev/null
	runs "$good"
}
end_timer() { touch "$ROOT/timer-ends"; }
returned() { [ -z "$(ls "$ROOT/transient")" ] && ! exists "$ROOT"/run/switchguard/*ing-*; }
reverting() { exists "$ROOT"/run/switchguard/reverting-*; }
exists() { [ -e "$1" ]; }  # for a glob. The Bash in the Nix sandbox has no `compgen`

# --- The gate ---

test_refuses_the_wrong_branch_and_names_the_units() {
	for verb in check test switch; do
		expect 3 "no safety level" "does not contain switchguard" \
			"drops running units: backup.timer metrics.service" -- $verb "$wrong"
		silent_about "switchguard approve"  # it would not help
		runs "$base"
		default_is "$base"
	done
	[ -z "$(ls "$ROOT/transient")" ] || fail "armed a timer for a refused system"
}
test_passes_a_good_system() {
	expect 0 passes -- check "$good"
	runs "$base"
}
test_level_floor() {
	local bad
	for bad in 1 -1 02 2x ""; do
		echo "$bad" >"$good/etc/switchguard/level"
		expect 3 level -- check "$good"
	done
	echo 10 >"$good/etc/switchguard/level"
	expect 0 passes -- check "$good"
}
test_approval_does_not_lower_the_floor() {
	echo 1 >"$fewer/etc/switchguard/level"
	expect 0 -- approve "$C"
	expect 3 "safety level 1 is below the running level 2" -- switch "$fewer"
	runs "$base"
}
test_self_presence() {
	rm "$good/sw/bin/switchguard"
	expect 3 "does not contain switchguard" -- check "$good"
	printf '#!/bin/sh\n' >"$good/sw/bin/switchguard"
	chmod +x "$good/sw/bin/switchguard"
	expect 3 "does not contain switchguard" -- check "$good"
}
test_masked_unit_counts_as_dropped() {
	ln -sf /dev/null "$good/etc/systemd/system/metrics.service"
	expect 3 "drops running units: metrics.service" -- check "$good"
}
test_template_instances() {
	set_unit getty@tty1.service active running
	expect 0 passes -- check "$good"
	rm "$good/etc/systemd/system/getty@.service"
	expect 3 "drops running units: getty@tty1.service" -- check "$good"
}
test_restarting_unit_counts_as_running() {
	set_unit metrics.service activating auto-restart
	expect 3 metrics.service -- check "$fewer"
}
test_stopped_and_foreign_units_may_go() {
	set_unit metrics.service inactive dead
	set_unit backup.timer failed failed
	set_unit run-123.service active running  # transient: the running system does not declare it
	expect 0 passes -- check "$fewer"
}
test_ignore_units() {
	config "IGNORE_UNITS=('metrics.*' 'backup.*')"
	expect 0 passes -- check "$fewer"
}
test_refuses_when_units_cannot_be_listed() {
	fault list-units
	expect 3 "could not list the running units" -- check "$good"
}
test_user_units() {
	user_units
	rm "$good/etc/systemd/user/notes.service"
	expect 3 "drops running units: $me:notes.service" -- check "$good"
	config "IGNORE_UNITS=(notes.service)"
	expect 0 passes -- check "$good"
	config "IGNORE_UNITS=($me:notes.service)"
	expect 0 passes -- check "$good"
}
test_refuses_when_a_user_manager_does_not_answer() {
	user_units
	fault user-manager
	expect 3 "could not find out whether the user manager of $me runs" -- check "$good"
	expect 2 "could not list the failed units" -- commit
	rm "$ROOT/faults/user-manager"
	expect 0 -- check "$good"
	config "USERS=(no-such-user)"
	expect 3 "could not find out whether the user manager of no-such-user runs" -- check "$good"
}
test_only_store_paths() {
	cp -r "$good" "$ROOT/copy"
	expect 2 "not a system in" -- switch "$ROOT/copy"
	expect 2 "not a system in" -- switch "$good/etc"
	expect 2 -- switch "$ROOT/missing"
	ln -s "$good" "$ROOT/result"
	expect 0 passes -- check "$ROOT/result"
}

# --- approve ---

test_approve_a_revision_once() {
	expect 3 "switchguard approve $C" -- test "$fewer"
	expect 0 -- approve "$C"
	expect 0 "approved for $C: backup.timer metrics.service" -- check "$fewer"
	expect 0 -- switch "$fewer"
	runs "$fewer"
	expect 0 -- switch "$good"
	expect 3 "drops running units" -- switch "$fewer"
}
test_approval_is_for_one_revision() {
	expect 0 -- approve "$B"
	expect 3 "drops running units" -- check "$fewer"
}
test_approval_survives_an_unhealthy_switch() {
	expect 0 -- approve "$C"
	echo fails >>"$fewer/etc/systemd/system/web.service"
	expect 1 -- switch "$fewer"
	expect 0 "approved for" -- check "$fewer"
}
test_approve_a_system_without_a_revision() {
	echo "$C-dirty" >"$fewer/etc/switchguard/revision"
	expect 3 "switchguard approve $fewer" -- check "$fewer"
	expect 0 -- approve "$fewer"
	expect 0 "approved for ${fewer##*/}" -- check "$fewer"
}
test_approve_rejects_other_words() {
	expect 2 -- approve main
	expect 2 -- approve ../../x
	expect 2 "not a full lowercase commit hash" -- approve "${C:0:12}"
	expect 2 "not a full lowercase commit hash" -- approve "${C^^}"
}

# --- Switch, health and revert ---

test_switch_commits() {
	expect 0 "is healthy" "is the boot default" -- switch "$good"
	runs "$good"
	default_is "$good"
	[ "$(<"$ROOT/boot-default")" = "$good" ] || fail "no boot loader update"
	returned || fail "the auto-revert is still armed"
}
test_test_leaves_the_default_and_commit_sets_it() {
	expect 0 "the boot default is unchanged" -- test "$good"
	runs "$good"
	default_is "$base"
	expect 0 -- commit
	default_is "$good"
}
test_inactive_health_unit_reverts() {
	echo fails >>"$good/etc/systemd/system/web.service"
	set_unit web.service failed failed  # broken before too, but healthUnits must be active
	expect 1 "web.service is not active" "returned to" -- switch "$good"
	runs "$base"
	default_is "$base"
	returned || fail "the revert left something behind"
}
test_new_failure_reverts_and_old_failure_does_not() {
	set_unit metrics.service failed failed
	expect 0 "is healthy" -- test "$good"
	echo "[Unit]" >"$base/etc/systemd/system/extra.service"
	printf '[Unit]\nfails\n' >"$fewer/etc/systemd/system/extra.service"
	expect 0 -- approve "$C"
	expect 1 "extra.service failed" -- test "$fewer"
	runs "$good"
}
test_health_command() {
	config "HEALTH_COMMAND='printf looking; test ! -e \"\$ROOT/sick\"'"
	touch "$ROOT/sick"
	expect 1 "healthCommand failed" "healthCommand: looking" -- switch "$good"
	runs "$base"
	grep -qx "    healthCommand: looking" "$ROOT/out" || fail "the next message is on the same line"
	[ "$(stat -c %a "$ROOT/run/switchguard/health.log")" = 600 ] || fail "other users can read the output"
	rm "$ROOT/sick"
	config "HEALTH_TIMEOUT=30"  # on a busy machine, one second can be too short
	expect 0 -- switch "$good"
}
test_slow_health_command_passes() {
	config "HEALTH_COMMAND='sleep 3'"
	config "HEALTH_TIMEOUT=8"  # one run fits, and three do not
	expect 0 "is healthy" -- switch "$good"
	default_is "$good"
}
test_health_that_comes_too_late() {
	config "HEALTH_COMMAND='[ -e \"\$ROOT/checked\" ] || { touch \"\$ROOT/checked\"; false; }'"
	config "HEALTH_TIMEOUT=2"
	config "POLL=3"
	expect 1 "unhealthy after 2s" -- switch "$good"
	runs "$base"
}
test_health_command_that_hangs() {
	config "HEALTH_COMMAND='sleep 5'"
	expect 1 "healthCommand failed: it did not finish in 1s" -- switch "$good"
	runs "$base"
}
test_one_good_health_check_is_not_enough() {
	config "HEALTH_COMMAND='[ ! -e \"\$ROOT/checked\" ] && touch \"\$ROOT/checked\"'"
	expect 1 "healthCommand failed" -- switch "$good"
	runs "$base"
}
test_closed_terminal_does_not_stop_a_switch() {
	switchguard switch "$good" >/dev/full 2>&1 || fail "exit $?"
	default_is "$good"
}
test_revert_starts_services_that_the_bad_system_stopped() {
	# The bad system stops metrics, and the return to `base` does not start it by itself.
	set_unit metrics.service active running
	config "HEALTH_TIMEOUT=4"  # the command must get to run, even on a busy machine
	config "HEALTH_COMMAND='rm -f \"\$ROOT/units/system/metrics.service\"; echo inactive dead >\"\$ROOT/units/system/metrics.service\"; false'"
	expect 1 "returned to" -- switch "$good"
	active metrics.service
}
test_revert_ignores_pre_switch_checks() {
	config "HEALTH_TIMEOUT=4"  # the command must get to run, even on a busy machine
	config "HEALTH_COMMAND='mkdir -p \"\$ROOT/faults\"; touch \"\$ROOT/faults/pre-switch-check\"; false'"
	expect 1 "returned to" -- switch "$good"
	runs "$base"
}
test_failed_pre_switch_check_changes_nothing() {
	fault pre-switch-check
	expect 1 "switch-to-configuration failed with status 1" -- switch "$good"
	runs "$base"
	default_is "$base"
}
test_waits_for_another_activation() {
	hold_activation_lock
	(wait_for locked_out; flock -u 6) &
	expect 0 "is healthy" -- switch "$good"
}
attempts() { grep -c "^systemd-run --unit=switchguard-activate" "$ROOT/log"; }
test_does_not_activate_after_a_revert() {
	# The switch waits for the lock when a revert takes over. It must not try to activate its system after that,
	# even if the revert found no activation to stop, because it came between two attempts.
	fault stop
	hold_activation_lock
	switchguard switch "$good" >"$ROOT/out" 2>&1 &
	wait_for locked_out
	switchguard revert >/dev/null 2>&1 &
	wait_for reverting
	local before
	before=$(attempts)
	wait_for grep -q "the auto-revert has already started" "$ROOT/out"
	[ "$(attempts)" -le $((before + 1)) ] || fail "kept trying"  # one can start while the revert does
	flock -u 6
	wait
	runs "$base"
}
test_a_late_activation_does_not_start_after_the_revert() {
	# Something holds up the switch after it armed the timer. Meanwhile the timer returns to the old system.
	fault hold-activation
	switchguard switch "$good" >"$ROOT/out" 2>&1 &
	wait_for grep -q "^systemd-run --unit=switchguard-activate" "$ROOT/log"
	end_timer
	wait_for grep -qs "returned to $base" "$ROOT/revert.log"
	rm "$ROOT/faults/hold-activation"
	wait "$!"
	[ $? = 1 ] || fail "wrong exit status"
	grep -q "the auto-revert has already started" "$ROOT/out" || fail "does not say what happened"
	runs "$base"
	default_is "$base"
}
test_hung_activation_is_stopped_at_the_deadline() {
	touch "$good/hangs"
	(wait_for activation_runs; end_timer) &
	config "HEALTH_COMMAND='touch \"\$ROOT/checked\"'"
	expect 1 "the auto-revert has already started" -- switch "$good"
	runs "$base"
	wait_for returned
	grep -q "returned to $base" "$ROOT/revert.log" || fail "the timer did not do it"
	[ ! -e "$ROOT/checked" ] || fail "ran healthCommand on the old system"
}
activation_runs() { exists "$ROOT"/transient/*activate*.service; }
test_interrupted_switch_keeps_its_timer() {
	touch "$good/hangs"
	setsid "$here/switchguard" switch "$good" >"$ROOT/out" 2>&1 &
	wait_for activation_runs
	kill -TERM -- "-$!"
	wait "$!"
	[ $? = 130 ] || fail "not interrupted"
	grep -q "interrupted; the system returns" "$ROOT/out" || fail "does not say what happens"
	activation_runs || fail "the activation stopped halfway"
	end_timer
	wait_for returned
	runs "$base"
}
test_old_revert_does_not_touch_a_later_switch() {
	kill_during_health_check
	expect 0 "nothing to revert" -- revert 123
	runs "$good"
	! returned || fail "the pending switch is gone"
}
test_reverts_at_the_same_time() {
	kill_during_health_check
	hold_activation_lock  # keeps the first revert busy
	switchguard revert >"$ROOT/one" 2>&1 &
	wait_for reverting
	switchguard revert >"$ROOT/two" 2>&1 &
	for _ in {1..20}; do ! grep -q "returning to" "$ROOT/two" || break; sleep 0.1; done
	flock -u 6
	wait
	runs "$base"
	grep -q "nothing to revert" "$ROOT/two" || fail "both reverted"
}
test_failed_user_unit_reverts() {
	user_units
	echo fails >>"$good/etc/systemd/user/notes.service"
	expect 1 "$me:notes.service failed" -- switch "$good"
	runs "$base"
	active notes.service "user.$me"
	config "IGNORE_UNITS=(notes.service)"
	expect 0 -- switch "$good"
}
test_revert_starts_user_units() {
	user_units
	config "HEALTH_TIMEOUT=4"  # the command must get to run, even on a busy machine
	config "HEALTH_COMMAND='echo inactive dead >\"\$ROOT/units/user.$me/notes.service\"; false'"
	expect 1 -- switch "$good"
	active notes.service "user.$me"
}
test_ignored_unit_may_fail() {
	echo fails >>"$good/etc/systemd/system/metrics.service"
	expect 1 "metrics.service failed" -- switch "$good"
	config "IGNORE_UNITS=('metrics.*')"
	expect 0 -- switch "$good"
}
test_unknown_health_unit_is_not_healthy() {
	config "HEALTH_UNITS=(web.service ssh.service)"
	config "HEALTH_COMMAND='echo looking'"
	expect 1 "ssh.service is not active" -- switch "$good"
	silent_about "looking"  # healthCommand is not the problem
}
test_approved_drop_excuses_a_health_unit() {
	config "HEALTH_UNITS=(web.service metrics.service)"
	expect 0 -- approve "$C"
	expect 0 -- switch "$fewer"
}
test_stops_checking_after_a_revert() {
	config "HEALTH_COMMAND='echo >>\"\$ROOT/checks\"; \"\$SWITCHGUARD_SELF\" revert; sleep 9'"
	config "HEALTH_TIMEOUT=3"
	expect 1 "the auto-revert has already started" -- switch "$good"
	silent_about "unhealthy after"  # that would be about the old system
	[ "$(wc -l <"$ROOT/checks")" = 1 ] || fail "ran healthCommand on the old system"
}
closed_pipe() { # STATUS ARGUMENT...
	local want=$1
	shift
	# The Nix sandbox ignores SIGPIPE, and a login shell does not.
	# shellcheck disable=SC2216  # true closes the pipe on purpose, so switchguard writes into a closed pipe
	(sleep 0.3; env --default-signal=PIPE "$here/switchguard" "$@" 2>&1; echo $? >"$ROOT/status") | true
	[ "$(<"$ROOT/status")" = "$want" ] || fail "switchguard $*: exit $(<"$ROOT/status"), expected $want"
}
test_closed_pipe_does_not_fail_the_health_command() {
	config "HEALTH_COMMAND='set -e; echo looking; echo looking >&2'"
	config "HEALTH_TIMEOUT=30"
	closed_pipe 0 switch "$good"
	default_is "$good"
}
test_closed_pipe() {
	expect 0 -- test "$good"
	expect 0 -- commit
	expect 0 -- approve "$C"
	config "HEALTH_COMMAND='sleep 0.3; false'"
	closed_pipe 1 switch "$fewer"
	runs "$good"
	returned || fail "the revert stopped halfway"
	closed_pipe 3 switch "$wrong"
	closed_pipe 2 frobnicate
	rm "$good/sw/bin/switchguard"
	closed_pipe 0 rollback
	runs "$base"
	default_is "$base"
}
test_nothing_changes_without_a_timer() {
	fault arm
	expect 2 "could not arm the auto-revert; nothing changed" -- switch "$good"
	runs "$base"
	rm "$ROOT/faults/arm"
	expect 0 -- switch "$good"
}
test_dead_man_after_a_kill() {
	kill_during_health_check
	expect 2 "an auto-revert is pending" -- switch "$good"
	expect 2 "an auto-revert is pending" -- commit
	end_timer
	wait_for returned
	runs "$base"
	default_is "$base"
}
test_no_commit_after_the_dead_man_started() {
	# The dead-man runs after the last health check, at the moment of the commit.
	cat >"$ROOT/fakes/mv" <<-END
		#!/usr/bin/env bash
		[[ "\$*" != */done-* ]] || "$here/switchguard" revert
		PATH=$PATH exec mv "\$@"
	END
	chmod +x "$ROOT/fakes/mv"
	expect 1 "the auto-revert has already started; nothing was committed" -- switch "$good"
	runs "$base"
	default_is "$base"
}
test_revert_by_hand() {
	kill_during_health_check
	expect 0 "returned to $base" -- revert
	runs "$base"
	returned || fail "the timer is still armed"
	expect 0 "nothing to revert" -- revert
}
test_one_at_a_time() {
	mkdir -p "$ROOT/run/switchguard"
	exec 7>"$ROOT/run/switchguard/lock"
	flock 7
	expect 2 "another switchguard is running" -- switch "$good"
	runs "$base"
}
test_commit_needs_health() {
	expect 0 -- test "$good"
	set_unit web.service failed failed
	expect 2 unhealthy -- commit
	default_is "$base"
}
test_failed_boot_loader_update() {
	fault boot-loader
	expect 4 "the boot loader update failed" -- switch "$good"
	runs "$good"
	rm "$ROOT/faults/boot-loader"
	expect 0 -- commit
	[ "$(<"$ROOT/boot-default")" = "$good" ] || fail "no boot loader update"
}

# --- rollback ---

test_rollback_skips_generations_below_the_floor() {
	ln -s "$wrong" "$PROFILES/system-2-link"
	ln -s "$good" "$PROFILES/system-3-link"
	ln -sfn system-3-link "$PROFILES/system"
	ln -sfn "$good" "$ROOT/run/current-system"
	expect 0 "skipping generation 2" "no safety level" "generation 1" -- rollback --dry-run
	runs "$good"
	expect 0 "rolled back to generation 1" -- rollback
	runs "$base"
	default_is "$base"
}
test_second_rollback_goes_further_back() {
	expect 0 -- switch "$good"
	expect 0 -- approve "$C"
	expect 0 -- switch "$fewer"
	expect 0 "rolled back to generation 2" -- rollback
	runs "$good"
	expect 0 "rolled back to generation 1" -- rollback
	runs "$base"
	expect 2 "no older generation passes" -- rollback
}
test_rollback_after_test_returns_to_the_default() {
	expect 0 -- test "$good"
	expect 0 "generation 1" -- rollback
	runs "$base"
}
test_rollback_says_what_it_stops() {
	expect 0 -- switch "$good"
	echo "[Unit]" >"$good/etc/systemd/system/extra.service"
	set_unit extra.service active running
	expect 0 "this stops running units: extra.service" -- rollback --dry-run
}
test_rollback_says_when_it_cannot_list_units() {
	expect 0 -- switch "$good"
	fault list-units
	expect 0 "would roll back to generation 1" "could not list the running units, so this list can be incomplete" -- rollback --dry-run
	expect 0 "rolled back to generation 1" -- rollback
	runs "$base"
}
finishes_after_a_signal() { # ARGUMENT... signals switchguard while it waits for the boot loader or the activation
	hold_activation_lock
	setsid "$here/switchguard" "$@" >"$ROOT/out" 2>&1 6>&- &
	wait_for locked_out
	kill -TERM -- "-$!"
	flock -u 6
	wait "$!" || fail "switchguard $*: exit $?"
}
test_signal_does_not_stop_a_rollback_halfway() {
	expect 0 -- switch "$good"
	finishes_after_a_signal rollback
	runs "$base"
	default_is "$base"
}
test_signal_does_not_stop_a_commit_halfway() {
	expect 0 -- test "$good"
	finishes_after_a_signal commit
	default_is "$good"
	[ "$(<"$ROOT/boot-default")" = "$good" ] || fail "no boot loader update"
}
test_failed_rollback_restores_the_profile() {
	expect 0 -- switch "$good"
	fault pre-switch-check
	expect 2 "the profile is back at generation 2" -- rollback
	runs "$good"
	default_is "$good"
}

test_rollback_after_the_boot_menu_goes_to_an_older_generation() {
	expect 0 -- switch "$good"
	expect 0 -- approve "$C"
	expect 0 -- switch "$fewer"
	ln -sfn "$good" "$ROOT/run/current-system"  # generation 2 of 3, chosen in the boot menu
	expect 0 "rolled back to generation 1" -- rollback
	ln -sfn "$good" "$ROOT/run/current-system"
	ln -sfn system-3-link "$PROFILES/system"
	rm "$PROFILES/system-1-link"
	expect 2 "no older generation passes" -- rollback
	runs "$good"
}
test_rollback_without_a_profile() {
	rm "$PROFILES/system"
	expect 2 "cannot read the current generation" -- rollback --dry-run
}
test_failed_rollback_restores_the_boot_loader() {
	expect 0 -- switch "$good"
	fault incompatible-init  # fails after the boot loader update
	expect 2 "failed with status 100" -- rollback
	[ "$(<"$ROOT/boot-default")" = "$good" ] || fail "the boot loader starts the wrong system"
}

# --- --repo ---

test_repo_ancestry() {
	export GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid \
		GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
	local repo=$ROOT/repo
	git init -q -b main "$repo"
	commit() { git -C "$repo" commit -q --allow-empty -m "$1" && git -C "$repo" rev-parse HEAD; }
	commit root >/dev/null
	git -C "$repo" branch side
	commit running >"$base/etc/switchguard/revision"
	commit next >"$good/etc/switchguard/revision"
	expect 0 passes -- check --repo "$repo" "$good"
	git -C "$repo" checkout -q side
	commit elsewhere >"$good/etc/switchguard/revision"
	expect 0 passes -- check "$good"  # not part of the default checks
	expect 3 "does not contain the running revision" -- check --repo "$repo" "$good"
	echo "$B" >"$good/etc/switchguard/revision"  # unknown commit
	expect 3 "git could not compare" -- check --repo "$repo" "$good"
	silent_about "does not contain the running revision"
	expect 2 "no such repository" -- check --repo "$repo/missing" "$good"
	expect 2 usage: -- check --repo "" "$good"
	rm "$good/etc/switchguard/revision"
	expect 3 "needs a revision stamp" -- check --repo "$repo" "$good"
}

test_usage() {
	expect 2 usage: --
	expect 2 usage: -- frobnicate
	expect 2 usage: -- switch
	expect 2 usage: -- switch "$good" "$good"
	expect 2 usage: -- rollback 1
	expect 2 usage: -- commit "$good"
}
test_help_and_version() {
	expect 0 usage: -- --help
	expect 0 "switchguard $(sed -n 's/^\tversion = "\(.*\)";$/\1/p; s/^  version = "\(.*\)";$/\1/p' ../nix/package.nix)" -- --version
	# These two need no root. An empty ROOT turns on the check for root.
	if [ "$(id -u)" != 0 ]; then
		config "ROOT=''"
		expect 0 usage: -- --help
		expect 2 "run as root" -- check "$good"
	fi
}

# --- Runner ---

if [ $# -gt 0 ]; then tests=("$@"); else mapfile -t tests < <(declare -F | awk '$3 ~ /^test_/ { print $3 }'); fi
for t in "${tests[@]}"; do
	(
		export ROOT=$tmp/$t
		mkdir "$ROOT"
		(set -e; setup; set +e; $t) >"$ROOT.result" 2>&1 && touch "$ROOT.ok"
	) &
done
wait
failed=0
for t in "${tests[@]}"; do
	if [ -e "$tmp/$t.ok" ]; then
		[ -n "${QUIET:-}" ] || echo "ok    $t"
	else
		failed=$((failed + 1))
		echo "FAIL  $t"
		sed 's/^/      /' "$tmp/$t.result"
	fi
done
echo "$((${#tests[@]} - failed)) of ${#tests[@]} tests passed"
[ $failed = 0 ]
