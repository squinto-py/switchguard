#!/usr/bin/env bash
# Proves that the tests notice when a fix is undone. Each line of the table names a test, the text of a safeguard in
# src/switchguard.sh, and what replaces it. The named test must fail against the changed script.
# shellcheck disable=SC2016  # the table quotes shell code
set -uo pipefail
cd "$(dirname "$0")/.." || exit
tmp=$(mktemp -d)
trap 'until rm -rf "$tmp" 2>/dev/null; do sleep 0.1; done' EXIT

mutant() { # TEST TEXT REPLACEMENT
	n=$((${n:-0} + 1))
	local script=$tmp/$n.sh source
	source=$(<src/switchguard.sh)
	if [[ "$source" != *"$2"* ]]; then
		echo "STALE    $1: the script no longer contains: $2" >"$tmp/$n.result"
		return
	fi
	printf '%s\n' "${source/"$2"/"$3"}" >"$script"
	mkdir "$tmp/$n"
	(
		rc=0
		TMPDIR=$tmp/$n SWITCHGUARD_SCRIPT=$script QUIET=1 timeout 60 tests/run.sh "$1" >/dev/null 2>&1 || rc=$?
		case $rc in
			0) echo "SURVIVED $1: without $2" ;;
			124) echo "HUNG     $1: without $2" ;;
			*) echo "caught   $1" ;;
		esac >"$tmp/$n.result"
	) &
}

# The gate
mutant test_level_floor '"$level" -lt "$LEVEL"' '"$level" -lt 0'
mutant test_self_presence '!= "$guard"' '= ""'
mutant test_masked_unit_counts_as_dropped '[ -s "$dir/$unit" ]' 'true'
mutant test_template_instances '"$unit" == *@*.*' '"$unit" == ""'
mutant test_restarting_unit_counts_as_running 'units=$(list_units active,reloading,activating);' 'units=$(list_units active);'
mutant test_refuses_when_units_cannot_be_listed 'problems+=("could not list the running units")' ':'
mutant test_refuses_when_a_user_manager_does_not_answer '[ -n "${uid[$1]:-}" ] || return 2' ''
mutant test_refuses_when_a_user_manager_does_not_answer '[ -n "$state" ] || return 2' ''
mutant test_refuses_when_a_user_manager_does_not_answer '[ $? = 1 ] || return 1; ' ''
mutant test_only_store_paths '"${t%/*}" == "$STORE"' '-n "$t"'
mutant test_approval_does_not_lower_the_floor 'if [ -n "$approval" ]; then' 'if [ -n "$approval" ]; then problems=()'
mutant test_approve_a_revision_once '[ -z "$approval" ] || rm -f "$approval"' ':'
mutant test_repo_ancestry '[ -z "${2:-}" ] || check_ancestry' 'true || check_ancestry'
mutant test_repo_ancestry '[ -n "$repo" ] || usage' ':'
mutant test_repo_ancestry '		1) problems+=' '		*) problems+='
# Activation, health and revert
mutant test_new_failure_reverts_and_old_failure_does_not 'comm -23 <(echo "$failed") <(echo "$failed_before")' 'echo "$failed"'
mutant test_revert_ignores_pre_switch_checks '-E NIXOS_NO_CHECK=1' ''
mutant test_revert_starts_services_that_the_bad_system_stopped 'start_missing "$from" system "$claimed/units"' ':'
mutant test_waits_for_another_activation '[ "$rc" = 11 ]' 'false'
mutant test_a_late_activation_does_not_start_after_the_revert '[ ! -e "$1" ] ||' ''
mutant test_slow_health_command_passes 'good > 0 ? HEALTH_TIMEOUT : end' 'end'
mutant test_health_that_comes_too_late '[ $good = 0 ] && [ $SECONDS -ge $end ]' '[ $good = 0 ] && [ $SECONDS -ge $((end + 9)) ]'
mutant test_signal_does_not_stop_a_commit_halfway "trap '' INT TERM HUP  # an interruption" ': #'
mutant test_no_commit_after_the_dead_man_started '|| ! mv -T "$RUN/pending-$ID" "$RUN/done-$ID" 2>/dev/null' ''
mutant test_dead_man_after_a_kill '>"$RUN/health.log" 2>&1 </dev/null 9>&-' '>"$RUN/health.log" 2>&1 </dev/null'
mutant test_dead_man_after_a_kill 'if exists "$RUN"/pending-*' 'if false'
mutant test_health_command_that_hangs 'timeout -k 5 "$2" bash' 'bash'
mutant test_one_good_health_check_is_not_enough '-lt 3 ] || return 0' '-lt 1 ] || return 0'
mutant test_closed_terminal_does_not_stop_a_switch 'say() { echo "switchguard: $*" 2>/dev/null || true; }' 'say() { echo "switchguard: $*"; }'
mutant test_nothing_changes_without_a_timer '		rm -rf "$RUN/pending-$ID"
' ''
mutant test_old_revert_does_not_touch_a_later_switch '"$RUN"/pending-${1:-*}' '"$RUN"/pending-*'
mutant test_reverts_at_the_same_time 'flock 8' ':'
mutant test_does_not_activate_after_a_revert '[ ! -e "$1" ] ||' ''
mutant test_hung_activation_is_stopped_at_the_deadline 'systemctl stop "switchguard-activate-$id-*.service" 2>/dev/null || true' ':'
mutant test_stops_checking_after_a_revert '! superseded || break' ':'
mutant test_hung_activation_is_stopped_at_the_deadline 'while ! superseded; do' 'while :; do'
mutant test_closed_pipe_does_not_fail_the_health_command '>"$RUN/health.log" 2>&1 </dev/null' '>&2 </dev/null'
mutant test_health_command '(umask 077; : >"$RUN/health.log")' ':'
mutant test_health_command "awk '{ print \"    healthCommand: \" \$0 }'" "sed 's/^/    healthCommand: /'"
mutant test_unknown_health_unit_is_not_healthy '[[ "$reasons" != *"healthCommand failed"* ]]' 'false'
mutant test_failed_user_unit_reverts 'all+=' 'ignored_units+='
mutant test_revert_starts_user_units 'start_missing "$from" user "$file"' ': "$file"'
mutant test_ignored_unit_may_fail '[ -z "$unit" ] || ignored "$unit" ||' '[ -z "$unit" ] ||'
mutant test_unknown_health_unit_is_not_healthy '[[ " ${dropped[*]} " == *" $unit "* ]]' '! declares "$t" system "$unit"'
mutant test_approved_drop_excuses_a_health_unit '[[ " ${dropped[*]} " == *" $unit "* ]]' 'false'
mutant test_commit_needs_health 'healthy "$t" || die' 'true || die'
mutant test_closed_pipe "trap '' PIPE" ':'
mutant test_closed_pipe 'detail() { echo "  $*" >&2 || true; }' 'detail() { echo "  $*" >&2; }'
mutant test_user_units '! ignored "$3$unit"' '! ignored "$unit"'
# rollback
mutant test_signal_does_not_stop_a_rollback_halfway "trap '' INT TERM HUP  # if the activation" ': #'
mutant test_rollback_says_when_it_cannot_list_units 'for problem in "${problems[@]}"; do warn' 'for problem in; do warn'
mutant test_second_rollback_goes_further_back '[ "$g" -lt "$below" ] && ' ''
mutant test_rollback_after_the_boot_menu_goes_to_an_older_generation 'below=$g; break' 'break'
mutant test_rollback_after_test_returns_to_the_default 'below=$((n + 1))' 'below=$n'
mutant test_rollback_skips_generations_below_the_floor '		check_floor "$t"
' ''
mutant test_rollback_without_a_profile '-link$/\1/p'"'"') || true' '-link$/\1/p'"'"')'
mutant test_failed_rollback_restores_the_boot_loader 'run_unit boot "$(readlink -f "$PROFILE")" boot' 'true'
mutant test_second_rollback_goes_further_back 'set_profile --switch-generation "$g"' 'set_profile --set "$target"'
mutant test_failed_rollback_restores_the_profile 'set_profile --switch-generation "$n"' ':'

wait
cat "$tmp"/*.result
! grep -q -e SURVIVED -e HUNG -e STALE "$tmp"/*.result || exit 1
echo "all $n mutants caught"
