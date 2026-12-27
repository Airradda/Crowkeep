{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.grayjay;
  tools = pkgs.callPackage ./. { };
  forUser = {
    ConditionUser = cfg.user;
  };
in
{
  options.services.grayjay = {
    user = lib.mkOption {
      type = lib.types.str;
      description = "Local user whose Grayjay data the user units manage.";
    };
    manager.enable = lib.mkEnableOption "Grayjay subscription management and automatic queue processing";
    backup.enable = lib.mkEnableOption "daily Grayjay backups with seven days of retention";
    backup.includeCrowkeepHistory = lib.mkEnableOption "including the Crowkeep history archive in daily backups";
    history.enable = lib.mkEnableOption "collection of Grayjay Desktop history into a local SQLite archive";
    history.interval = lib.mkOption {
      type = lib.types.str;
      default = "30s";
      description = "Systemd interval between history collection runs.";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf (cfg.manager.enable || cfg.backup.enable) {
      environment.systemPackages = [ tools.grayjay-mgr ];
      environment.pathsToLink = [ "/share/nushell/vendor/autoload" ];
    })
    (lib.mkIf cfg.manager.enable {
      systemd.user.paths.grayjay-mgr = {
        description = "Watch for queued Grayjay subscription changes";
        wantedBy = [ "default.target" ];
        unitConfig = forUser;
        pathConfig.PathExists = "%S/grayjay-mgr/pending.json";
      };
      systemd.user.services.grayjay-mgr = {
        description = "Apply queued subscription changes when Grayjay exits";
        unitConfig = forUser;
        serviceConfig = {
          Type = "exec";
          ExecStart = "${lib.getExe tools.grayjay-mgr} queue watch";
          Restart = "on-failure";
          RestartSec = 60;
          UMask = "0077";
          StandardOutput = "null";
          StandardError = "journal";
        };
      };
    })
    (lib.mkIf cfg.backup.enable {
      systemd.user.timers.grayjay-backup = {
        description = "Back up Grayjay Desktop daily";
        wantedBy = [ "timers.target" ];
        unitConfig = forUser;
        timerConfig = {
          OnCalendar = "daily";
          Persistent = true;
        };
      };
      systemd.user.services.grayjay-backup = {
        description = "Back up Grayjay Desktop after it closes";
        unitConfig = forUser;
        serviceConfig = {
          Type = "oneshot";
          UMask = "0077";
          TimeoutStartSec = "infinity";
          ExecStart = "${lib.getExe tools.grayjay-mgr} backup --daily${lib.optionalString cfg.backup.includeCrowkeepHistory " --include-crowkeep-history"}";
        };
      };
    })
    (lib.mkIf cfg.history.enable {
      environment.systemPackages = [ tools.grayjay-history-collector ];
      systemd.user.timers.grayjay-history-collector = {
        description = "Periodically archive Grayjay history";
        wantedBy = [ "timers.target" ];
        unitConfig = forUser;
        timerConfig = {
          OnStartupSec = cfg.history.interval;
          OnUnitActiveSec = cfg.history.interval;
          AccuracySec = "1s";
          Persistent = true;
        };
      };
      systemd.user.services.grayjay-history-collector = {
        description = "Append Grayjay history observations";
        unitConfig = forUser;
        serviceConfig = {
          Type = "oneshot";
          ExecCondition = "${lib.getExe tools.grayjay-history-collector} resolve-source";
          ExecStart = "${lib.getExe tools.grayjay-history-collector} collect";
          UMask = "0077";
        };
      };
    })
  ];
}
