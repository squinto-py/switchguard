# switchguard

[![CI](https://github.com/squinto-py/switchguard/actions/workflows/ci.yml/badge.svg)](https://github.com/squinto-py/switchguard/actions/workflows/ci.yml)

**Build NixOS from an old branch, and `nixos-rebuild switch` stops your backup timer without asking.**
switchguard lets the running system decide whether the next one may replace it, and returns to the running one if the next one breaks.

![switchguard refuses a system from the wrong branch. A second system passes the checks, then a service fails and switchguard is killed. The timer ends and the old system runs again.](docs/overview.svg)

It is one Bash script and one NixOS module. It adds no packages that NixOS doesn't already have.

## Quickstart

Try it on any Linux, without NixOS and without root:

```sh
git clone https://github.com/squinto-py/switchguard
cd switchguard
examples/demo.sh
```

On NixOS, [add the module](#install), and then let the running system do every switch:

```sh
nixos-rebuild build --flake .#myhost
sudo switchguard switch ./result
```

## Why the check must be in the running system

NixOS builds the next system from whatever tree you give it. If that tree is an old branch, the next system can lack your firewall rules, your backup timer, and also the check that would have refused it. A check in the incoming tree can't protect you from a tree that doesn't contain it.

switchguard runs from the system that is active now. The incoming system is only data to it.

| | `nixos-rebuild switch` | `system.preSwitchChecks` | deploy-rs | switchguard |
| --- | --- | --- | --- | --- |
| Where the check lives | No check for lost units | In the incoming system | In the incoming flake | In the running system |
| Incoming tree lost the check | Switches | Switches | Switches | Refuses |
| Incoming system drops a running unit | Stops the unit | Stops the unit, unless you write a check | Stops the unit | Refuses and names the unit |
| New system breaks a service | Reports it and stays there | Reports it and stays there | Returns if the activation fails | Returns if the activation or the health check fails |
| The switch process is killed | Nothing returns to the old system | Nothing returns to the old system | Returns without a confirmation over SSH | Returns when the timer ends |
| Rollback | To the previous generation, whatever it is | Not applicable | To the previous generation | To the newest older generation that contains switchguard and has the level |

deploy-rs deploys to remote machines and proves that you can still connect. switchguard does neither. [switch-fix.nix](https://discourse.nixos.org/t/dead-man-switch-for-nixos-rebuild-switch-boot/63988) is an earlier timer for a local switch that you cancel by hand.

## See it work in 10 seconds

```sh
examples/demo.sh
```

The demo runs on any Linux with Bash. It switches a pretend host to a system from the wrong branch, which switchguard refuses. Then it kills a bad switch halfway and waits for the timer:

```text
$ switchguard switch ./result
switchguard: checking nixos-wrong-branch against safety level 2
switchguard: REFUSED nixos-wrong-branch
  - no safety level: etc/switchguard/level is missing or invalid
  - does not contain switchguard, so nothing would check the switch after it
  - drops running units: backup.timer metrics.service
```

The demo runs the real script against small stand-ins for systemd and Nix, in a temporary directory that it removes. To see the same on real NixOS virtual machines, run `nix flake check -L`. That needs KVM.

To try other bad systems, open `docs/explorer.html` from your clone in a browser. You choose what is wrong with the next system, and it shows what switchguard does. It is one file and works offline.

## Install

Add the module to your flake.

```nix
{
	inputs.switchguard.url = "github:squinto-py/switchguard";
	inputs.switchguard.inputs.nixpkgs.follows = "nixpkgs";

	outputs = { self, nixpkgs, switchguard }: {
		nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
			modules = [
				./configuration.nix
				switchguard.nixosModules.default
				{
					# Lets you approve a commit by its hash.
					system.configurationRevision = self.rev or null;
					programs.switchguard = {
						enable = true;
						healthUnits = [ "sshd.service" ];
					};
				}
			];
		};
	};
}
```

Without flakes, import `nix/module.nix`.

Switch once with `nixos-rebuild switch`. From then on, the running system contains switchguard.

## Use

Build as usual, then let the running system do the switch:

```sh
nixos-rebuild build --flake .#myhost
sudo switchguard switch ./result
```

| Command | What it does |
| --- | --- |
| `check TOPLEVEL` | Runs the checks and changes nothing |
| `test TOPLEVEL` | Checks and activates. The boot default stays the same |
| `switch TOPLEVEL` | Checks, activates, and makes the system the boot default if it is healthy |
| `commit` | Makes the running system the boot default, for example after `test`. It checks `healthUnits` and `healthCommand` first |
| `approve REVISION\|TOPLEVEL` | Lets one system drop running units, once |
| `rollback [--dry-run]` | Returns to the newest older generation that passes checks 1 and 3 below. It names the units that it stops |
| `revert` | Runs a pending auto-revert now |

`TOPLEVEL` is a built system, such as `./result`. Every command needs root, except `--help` and `--version`.

| Exit status | Meaning |
| --- | --- |
| 0 | Done |
| 1 | The new system was unhealthy or ran out of time, and the old one is back |
| 2 | Wrong usage, or an error. The message says what state the system is in |
| 3 | Refused. Nothing changed |
| 4 | The new system runs, but it did not become the boot default |
| 130 | Interrupted. The timer returns to the old system |

### What it checks

1. **Safety level.** The new system must have at least the level of the running one. Raise `level` in the same commit as a change that must stay, such as SSH hardening. A branch without that commit then can't replace the system.
2. **Lost units.** Every unit that runs now and that the running configuration declares must also be in the new system. A masked unit counts as lost.
3. **switchguard itself.** The new system must contain it, or nothing would check the switch after this one.

`approve` covers only the lost units. Nothing overrides the other two checks. If you want to remove switchguard or lower the level, use `nixos-rebuild switch`.

An approval is for one commit, or for one store path if the system has no revision. It ends after the first healthy activation of that system. Until then it is a file in `/var/lib/switchguard/approved`. Delete the file to take the approval back.

### How the auto-revert works

1. switchguard records the running system and its running services in `/run`.
2. It starts a systemd timer, separate from your terminal, that returns to that system after `revertAfter` seconds.
3. It activates the new system in its own systemd unit. Ctrl-C or a lost SSH connection doesn't stop that unit halfway.
4. It waits until three health checks in a row pass, then cancels the timer. `switch` changes the boot default only now, so a reboot before this point starts the old system.

If the new system isn't healthy, switchguard returns at once. If switchguard itself is interrupted, killed or stuck, the timer returns. The way back also starts the services that ran before and don't run now.

A system is healthy if no unit has newly failed, every unit in `healthUnits` is active, and `healthCommand` succeeds. A unit that had already failed before the switch doesn't count against the new system, unless it is in `healthUnits`. `healthTimeout` limits the time to the first good check. The two checks after it only confirm the first, so a `healthCommand` that takes 40 of 60 seconds can pass. Each of these two can take up to `healthTimeout` again. Set `revertAfter` high enough for the activation and all three checks, because the timer ends the switch in any case.

The list of `healthUnits` comes from the running system, so add a new service there one switch after you add the service.

### Check the Git history as well

```sh
sudo switchguard switch --repo ~/nixos-config ./result
```

`--repo` also refuses a system whose commit doesn't contain the commit of the running system. Both systems need `system.configurationRevision`, and `git` must be in `environment.systemPackages`. Git runs as the owner of the repository.

## Options

All options are under `programs.switchguard`.

| Option | Default | Meaning |
| --- | --- | --- |
| `enable` | `false` | Installs switchguard |
| `level` | `1` | The safety level of this configuration |
| `healthUnits` | `[ ]` | System units that must be active after a switch |
| `healthCommand` | `""` | A Bash command that must succeed after a switch. It runs as root, and at least three times |
| `healthTimeout` | `60` | Seconds until the first good health check, counted from the end of the activation. It also limits each run of `healthCommand` |
| `revertAfter` | `300` | Seconds until the timer returns, counted from the start. The activation and three health checks must all fit |
| `ignoreUnits` | `[ ]` | Globs for units that may disappear or fail |
| `users` | `[ ]` | Users whose `systemd.user` units are checked too, for loss and for failure |

## Limits

- **It is not a security boundary.** Root can still run `nixos-rebuild switch`, and nothing in the running system can intercept that. switchguard prevents accidents. It finds a missing guard, not a sabotaged one.
- It sees units in the NixOS unit directories only. It doesn't see mounts from `fileSystems`, Home Manager units, or containers that another program started.
- It compares running units. A stopped service, or a unit that still exists but no longer starts at boot, isn't reported.
- It can't prove that you can still log in. Use `healthCommand` for a network check.
- It doesn't undo what a new service did to its data, such as a database migration.
- It doesn't cover a reboot. For a new kernel, or when NixOS asks you to use `nixos-rebuild boot`, run `switchguard check` first. A bad boot needs the boot menu.
- The timer needs a working systemd. It isn't a hardware watchdog.
- `rollback` has no timer and no health check. If the older system is broken too, use the boot menu.
- `rollback` finds nothing until a second generation with switchguard exists.
- It switches the machine it runs on. It doesn't deploy to others.

## Development

| Command | What it runs | Needs |
| --- | --- | --- |
| `tests/run.sh` | 68 tests of the script on a pretend host | Bash, Git, util-linux |
| `tests/mutants.sh` | Undoes 59 safeguards one at a time, and checks that a test fails for each | The same |
| `nix flake check -L` | Both of these, the demo, and six scenarios on NixOS virtual machines | Nix, KVM |

`tests/fakes/` holds the stand-ins for systemd and Nix.

`docs/record.sh` records the results in `docs/explorer.html` again. Run it after you change what switchguard prints.

## License

[MIT](LICENSE)
