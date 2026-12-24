# Boots a real NixOS system and drives the installed switchguard through good, bad and interrupted switches.
# The systems to switch to are specialisations of the booted one, because the VM cannot build a configuration.
# Each scenario in vm.py gets its own machine, so they can run at the same time.
{ pkgs }:
let
  test = pkgs.testers.runNixOSTest {
    name = "switchguard";

    nodes.machine =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      let
        sleep = "${pkgs.coreutils}/bin/sleep";
        system = letter: settings: {
          configuration = {
            toy = settings;
            system.configurationRevision = lib.mkForce (lib.strings.replicate 40 letter);
          };
        };
      in
      {
        imports = [ ../nix/module.nix ];

        options.toy = {
          units = lib.mkEnableOption "the units that a wrong branch loses" // {
            default = true;
          };
          notes = lib.mkOption {
            type = lib.types.str;
            default = "${sleep} infinity";
          };
          web = lib.mkOption {
            type = lib.types.str;
            default = "${sleep} infinity";
          };
          stuck = lib.mkEnableOption "a service that never finishes starting";
          marker = lib.mkOption {
            type = lib.types.str;
            default = "base";
          };
        };

        config = {
          virtualisation.memorySize = 1024;
          virtualisation.cores = 2;

          programs.switchguard = {
            enable = lib.mkDefault true;
            level = lib.mkDefault 2;
            healthUnits = [ "web.service" ];
            healthCommand = "test ! -e /run/fail-health";
            healthTimeout = 10;
            revertAfter = 45;
            users = [ "alice" ];
          };
          # The first of the two commits that `gate` in vm.py makes. `good` has the second.
          system.configurationRevision = "88a71598bb96068abb27a45e5e1b218ee447d358";
          environment.etc."toy-marker".text = config.toy.marker;

          users.users.alice = {
            isNormalUser = true;
            linger = true;
          };

          systemd.services = {
            web = {
              wantedBy = [ "multi-user.target" ];
              serviceConfig.ExecStart = config.toy.web;
            };
            # Failed on every system here. A unit that was broken before the switch must not count against it.
            old-failure = {
              wantedBy = [ "multi-user.target" ];
              serviceConfig.ExecStart = "${pkgs.coreutils}/bin/false";
            };
            metrics = lib.mkIf config.toy.units {
              wantedBy = [ "multi-user.target" ];
              serviceConfig.ExecStart = "${sleep} infinity";
            };
            backup = lib.mkIf config.toy.units { serviceConfig.ExecStart = "${pkgs.coreutils}/bin/true"; };
            stuck = lib.mkIf config.toy.stuck {
              wantedBy = [ "multi-user.target" ];
              serviceConfig = {
                Type = "oneshot";
                TimeoutStartSec = "infinity";
                ExecStart = "${sleep} infinity";
              };
            };
          };
          systemd.timers.backup = lib.mkIf config.toy.units {
            wantedBy = [ "timers.target" ];
            timerConfig.OnCalendar = "yearly";
          };
          systemd.user.services.notes = lib.mkIf config.toy.units {
            wantedBy = [ "default.target" ];
            serviceConfig.ExecStart = config.toy.notes;
          };

          environment.systemPackages = [ pkgs.gitMinimal ];

          # Records the boot default in place of a boot loader, and fails when the test asks for it.
          boot.loader.grub.enable = false;
          system.build.installBootLoader = lib.mkForce (
            pkgs.writeShellScript "record-boot-default" ''
              [ ! -e /run/fail-bootloader ] || exit 1
              echo "$1" > /var/lib/boot-default
            ''
          );
          system.preSwitchChecks.toy = "test ! -e /run/fail-pre-switch-check";

          specialisation = {
            good.configuration = {
              toy.marker = "good";
              system.configurationRevision = lib.mkForce "de14deb7391cb72f23123ab09109e110191a2c17";
            };
            broken-notes = system "8" {
              marker = "broken-notes";
              notes = "${pkgs.coreutils}/bin/false";
            };
            # A commit from a branch without the units, the raised level and switchguard itself.
            wrong-branch = lib.recursiveUpdate (system "c" {
              marker = "wrong-branch";
              units = false;
            }) { configuration.programs.switchguard.enable = false; };
            low-level = lib.recursiveUpdate (system "d" { marker = "low-level"; }) {
              configuration.programs.switchguard.level = 1;
            };
            fewer-units = system "e" {
              marker = "fewer-units";
              units = false;
            };
            unhealthy = system "f" {
              marker = "unhealthy";
              web = "${pkgs.coreutils}/bin/false";
            };
            stuck = system "9" {
              marker = "stuck";
              stuck = true;
            };
          };
        };
      };

    testScript = builtins.readFile ./vm.py;
  };
in
pkgs.lib.genAttrs [ "gate" "health" "killed" "interrupted" "hung" "commit" ] (
  scenario: test.overrideTestDerivation { SCENARIO = scenario; }
)
