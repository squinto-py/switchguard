{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.programs.switchguard;
  inherit (lib) mkOption types;
  package = pkgs.callPackage ./package.nix {
    nix = config.nix.package;
    systemd = config.systemd.package;
    settings = {
      LEVEL = cfg.level;
      HEALTH_TIMEOUT = cfg.healthTimeout;
      REVERT_AFTER = cfg.revertAfter;
      HEALTH_COMMAND = cfg.healthCommand;
      HEALTH_UNITS = cfg.healthUnits;
      IGNORE_UNITS = cfg.ignoreUnits;
      USERS = cfg.users;
    };
  };
in
{
  options.programs.switchguard = {
    enable = lib.mkEnableOption "switchguard, which checks the next system from the running one";

    level = mkOption {
      type = types.ints.between 0 999999999;
      default = 1;
      description = ''
        The safety level of this configuration. switchguard refuses a system with a lower level than the running one.
        Raise it in the same commit as a change that no later switch or rollback may undo.
      '';
    };

    healthUnits = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [
        "sshd.service"
        "nginx.service"
      ];
      description = "System units that must be active after a switch. If one is not, the old system returns.";
    };

    healthCommand = mkOption {
      type = types.lines;
      default = "";
      example = "ping -c1 -W2 192.0.2.1";
      description = ''
        A Bash command that must succeed after a switch. It runs as root, and at least three times.
        It can use the programs in `environment.systemPackages`.
      '';
    };

    healthTimeout = mkOption {
      type = types.ints.positive;
      default = 60;
      description = ''
        Seconds from the end of the activation until the first good health check. Two more checks confirm it. Each run of
        `healthCommand` can take this long.
      '';
    };

    revertAfter = mkOption {
      type = types.ints.positive;
      default = 300;
      description = ''
        Seconds until the timer returns to the old system, counted from just before the activation starts.
        The activation and three health checks together must finish in this time.
      '';
    };

    ignoreUnits = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "backup-*.timer" ];
      description = "Globs for units that may disappear or fail without stopping a switch.";
    };

    users = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "alice" ];
      description = "Users whose running `systemd.user` units are checked as well, for loss and for failure.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.revertAfter > cfg.healthTimeout;
        message = "programs.switchguard.revertAfter must be greater than healthTimeout.";
      }
    ]
    ++ map (user: {
      assertion = config.users.users ? ${user};
      message = "programs.switchguard.users: there is no user ${user}.";
    }) cfg.users;

    environment.systemPackages = [ package ];
    # The running system reads these three files in the next one.
    environment.etc = {
      "switchguard/level".text = toString cfg.level;
      "switchguard/guard".source = lib.getExe package;
      "switchguard/revision" = lib.mkIf (config.system.configurationRevision != null) {
        text = config.system.configurationRevision;
      };
    };
  };
}
