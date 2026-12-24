# Drives the machine from vm.nix. SCENARIO in the environment names the one to run, on a fresh machine.
# ruff: noqa: F821
import os

machine.wait_for_unit("multi-user.target")
machine.wait_for_unit("notes.service", "alice")

base = machine.succeed("readlink -f /run/current-system").strip()
names = ["good", "wrong-branch", "low-level", "fewer-units", "unhealthy", "stuck", "broken-notes"]
systems = {n: machine.succeed(f"readlink -f {base}/specialisation/{n}").strip() for n in names}
systems["base"] = base
profile = "/nix/var/nix/profiles/system"
revert_units = "systemctl list-units --plain --no-legend --state=active,activating 'switchguard-*'"
activation_runs = "systemctl list-units --plain --no-legend --state=active 'switchguard-activate-*' | grep -q ."
machine.succeed(f"nix-env -p {profile} --set {base}")


def guard(args, status=0, *words):
    code, out = machine.execute(f"switchguard {args} 2>&1")
    print(out)
    assert code == status, f"switchguard {args}: exit {code}, expected {status}"
    for word in words:
        assert word in out, f"switchguard {args}: no {word!r} in the output"
    return out


def expect(name, default):
    """The system that runs, and the one that the next boot starts."""
    running = machine.succeed("readlink -f /run/current-system").strip()
    assert running == systems[name], f"{running} is running, expected {name}"
    machine.succeed(f"grep -qx {name} /etc/toy-marker")
    assert machine.succeed(f"readlink -f {profile}").strip() == systems[default], f"the profile is not {default}"


def wait_for_return():
    machine.wait_until_succeeds(f"test $(readlink -f /run/current-system) = {base}", timeout=180)
    machine.wait_until_succeeds(f"test -z \"$({revert_units})\"", timeout=180)
    expect("base", "base")
    machine.succeed("systemctl is-active web.service metrics.service backup.timer")
    machine.succeed("systemctl --user -M alice@ is-active notes.service")
    machine.fail("ls /run/switchguard | grep -E '^(pending|reverting)-'")


def gate():
    with subtest("The running system refuses the wrong branch and names what it loses"):
        for verb in ["check", "test", "switch"]:
            guard(f"{verb} {systems['wrong-branch']}", 3, "REFUSED", "no safety level", "does not contain switchguard",
                  "drops running units: ", "metrics.service", "backup.timer", "alice:notes.service")
        expect("base", "base")
        machine.succeed("systemctl is-active metrics.service backup.timer")

    with subtest("A lower level is refused, and an approval does not change that"):
        guard(f"check {systems['low-level']}", 3, "safety level 1 is below the running level 2")
        guard(f"approve {'d' * 40}")
        guard(f"switch {systems['low-level']}", 3, "safety level 1 is below the running level 2")
        expect("base", "base")

    with subtest("Only store paths are accepted, and the caller's environment is ignored"):
        machine.succeed(f"mkdir /tmp/copy && cp -rs {systems['good']}/. /tmp/copy")
        guard("switch /tmp/copy", 2, "not a system in /nix/store")
        machine.succeed("mkdir /tmp/evil && printf '#!/bin/sh\\ntouch /tmp/pwned\\n' | tee /tmp/evil/{systemctl,readlink,id,cat} >/dev/null && chmod +x /tmp/evil/*")
        machine.succeed("echo 'touch /tmp/pwned' > /tmp/bash-env")
        machine.succeed(f"PATH=/tmp/evil:$PATH BASH_ENV=/tmp/bash-env SWITCHGUARD_CONF=/tmp/bash-env $(type -P switchguard) check {systems['good']}")
        machine.succeed("test ! -e /tmp/pwned")

    with subtest("--repo compares the commits, as the owner of the repository"):
        machine.succeed(
            "su - alice -c 'git init -q -b main config && cd config"
            " && export GIT_{AUTHOR,COMMITTER}_NAME=t GIT_{AUTHOR,COMMITTER}_EMAIL=t@example.invalid"
            " GIT_{AUTHOR,COMMITTER}_DATE=2026-01-01T00:00:00Z"
            " && for m in one two; do git commit -q --allow-empty -m $m; done'"
        )
        # Git refuses a repository of another user, so this passes only if it runs as alice.
        machine.succeed("ln -s ~alice/config /root/config")
        guard(f"check --repo /root/config {systems['good']}", 0, "passes")
        guard(f"check --repo /root/config {systems['unhealthy']}", 3, "git could not compare")

    with subtest("A service of a user that breaks brings the old system back"):
        guard(f"switch {systems['broken-notes']}", 1, "alice:notes.service failed", "returned to " + base)
        wait_for_return()

    with subtest("For comparison, switch-to-configuration on its own activates the wrong branch"):
        code, _ = machine.execute(f"{systems['wrong-branch']}/bin/switch-to-configuration test >&2")
        assert code == 4, code  # only because of old-failure.service, which this exit status always reports
        expect("wrong-branch", "base")
        machine.fail("systemctl is-active metrics.service")
        machine.fail("test -e /run/current-system/sw/bin/switchguard")


def health():
    with subtest("An unhealthy system is replaced at once"):
        guard(f"switch {systems['unhealthy']}", 1, "web.service", "returned to " + base)
        wait_for_return()

    with subtest("healthCommand decides too"):
        machine.succeed("touch /run/fail-health")
        guard(f"switch {systems['good']}", 1, "healthCommand failed", "returned to " + base)
        machine.succeed("rm /run/fail-health")
        wait_for_return()


def killed():
    with subtest("The dead-man returns after the switch is killed, even if a pre-switch check now fails"):
        machine.succeed(f"systemd-run --unit=op /run/current-system/sw/bin/switchguard switch {systems['unhealthy']}")
        machine.wait_until_succeeds("grep -qx unhealthy /etc/toy-marker", timeout=60)
        machine.succeed("systemctl kill -s KILL op.service", "touch /run/fail-pre-switch-check")
        machine.wait_until_fails("systemctl is-active op.service")
        guard(f"switch {systems['good']}", 2, "an auto-revert is pending")
        wait_for_return()
        machine.succeed("rm /run/fail-pre-switch-check")


def interrupted():
    with subtest("Ctrl-C does not stop the activation halfway, and the dead-man returns"):
        machine.succeed(f"systemd-run --unit=op /run/current-system/sw/bin/switchguard switch {systems['stuck']}")
        machine.wait_until_succeeds(activation_runs, timeout=60)
        machine.succeed("systemctl kill -s INT op.service")
        machine.wait_until_succeeds("journalctl -u op.service | grep -q 'interrupted; the system returns'", timeout=60)
        # `stuck` never finishes, so the activation is still there after the interruption. The timer has to stop it.
        machine.succeed(activation_runs)
        machine.wait_until_succeeds("grep -qx stuck /etc/toy-marker", timeout=60)
        wait_for_return()


def hung():
    with subtest("The dead-man also returns from an activation that hangs under a live switchguard"):
        guard(f"switch {systems['stuck']}", 1)
        wait_for_return()


def commit():
    with subtest("A healthy switch commits, and a unit that was already failed does not count"):
        machine.succeed("systemctl is-failed old-failure.service")
        guard(f"switch {systems['good']}", 0, "is healthy", "is the boot default")
        expect("good", "good")
        machine.succeed(f"grep -qx {systems['good']} /var/lib/boot-default")
        machine.succeed(f"test -z \"$({revert_units})\"")

    with subtest("An approval lets one system drop units, once"):
        guard(f"test {systems['fewer-units']}", 3, "switchguard approve " + "e" * 40)
        guard(f"approve {'e' * 40}")
        guard(f"test {systems['fewer-units']}", 0, "approved for " + "e" * 40, "the boot default is unchanged")
        expect("fewer-units", "good")
        machine.fail("systemctl is-active metrics.service")
        guard("commit", 0, "is the boot default")
        expect("fewer-units", "fewer-units")
        machine.succeed("test ! -e /var/lib/switchguard/approved/" + "e" * 40)

    with subtest("A failed boot loader update is reported, and commit repeats it"):
        machine.succeed("touch /run/fail-bootloader")
        guard("commit", 4, "the boot loader update failed")
        machine.succeed("rm /run/fail-bootloader")
        guard("commit")
        machine.succeed(f"grep -qx {systems['fewer-units']} /var/lib/boot-default")

    with subtest("Rollback skips a generation below the level and never goes back to the bad one"):
        # Generations: 1 base, 2 good, 3 low-level, 4 fewer-units (running).
        machine.succeed(f"nix-env -p {profile} --switch-generation 2", f"nix-env -p {profile} --delete-generations 3",
                        f"nix-env -p {profile} --set {systems['low-level']}", f"nix-env -p {profile} --set {systems['fewer-units']}")
        guard("rollback --dry-run", 0, "is below the running level 2", systems["good"])
        expect("fewer-units", "fewer-units")
        guard("rollback", 0, "rolled back")
        expect("good", "good")
        machine.succeed("systemctl is-active metrics.service")
        guard("rollback", 0, "rolled back")
        expect("base", "base")


{"gate": gate, "health": health, "killed": killed, "interrupted": interrupted, "hung": hung, "commit": commit}[os.environ["SCENARIO"]]()
