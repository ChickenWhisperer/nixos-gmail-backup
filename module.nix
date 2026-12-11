# NixOS module: back up one or more Gmail accounts with gyb on a timer.
#
# For each entry in services.gyb.accounts.<name> you get:
#   gyb-<name>.service  runs `gyb --action backup` once (incremental)
#   gyb-<name>.timer    starts it on `schedule` (nightly by default)
#   gyb-<name>          a command for the one-time sign-in and manual runs
#                       (`sudo gyb-<name> --action estimate`)
#
# Nothing secret goes into the Nix store. gyb's OAuth client file and its
# refresh token live in configDir (mode 0700, owned by the service user),
# which you fill once by hand; see README.md.

{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (lib)
    mkOption
    mkIf
    types
    literalExpression
    escapeShellArg
    escapeShellArgs
    filterAttrs
    mapAttrs'
    nameValuePair
    mapAttrsToList
    hasPrefix
    any
    attrValues
    optional
    unique
    ;

  cfg = config.services.gyb;

  enabledAccounts = filterAttrs (_: a: a.enable) cfg.accounts;

  # gyb sends the Google sign-in link to its author's URL shortener and
  # checks GitHub for a newer release once a week (pausing 15 seconds
  # when one exists). Neither is needed here, so patch both out. If a
  # future gyb release changes those lines, the build only warns and
  # gyb behaves as upstream intends.
  gybPackage =
    if cfg.noPhoneHome then
      cfg.package.overrideAttrs (old: {
        postPatch = (old.postPatch or "") + ''
          substituteInPlace gyb.py \
            --replace-warn "short_url = shorten_url(long_url)" "short_url = long_url" \
            --replace-warn "doGYBCheckForUpdates(debug=options.debug)" "pass  # update check removed by nixos-gmail-backup"
        '';
      })
    else
      cfg.package;

  gybBin = "${gybPackage}/bin/gyb";

  # Sandboxing hides /home and /root unless a directory lives there.
  pathsUnderHome =
    a:
    any (p: hasPrefix "/home/" p || hasPrefix "/root/" p || p == "/home" || p == "/root") [
      a.backupDir
      a.configDir
    ];

  gybArgs = a: [
    "--email"
    a.email
    "--config-folder"
    a.configDir
    "--local-folder"
    a.backupDir
  ];

  backupArgs =
    a:
    [
      "--action"
      "backup"
      "--search=${a.search}"
    ]
    ++ optional a.spamTrash "--spam-trash"
    ++ a.extraArgs;

  # Runs as root, before gyb: refuses to write onto an unmounted disk,
  # then makes both folders (or fixes them) with the right owner and mode.
  prepareScript =
    name: a:
    pkgs.writeShellScript "gyb-${name}-prepare" ''
      set -eu
      ${lib.optionalString (a.requireMountpoint != null) ''
        if ! ${pkgs.util-linux}/bin/mountpoint -q ${escapeShellArg a.requireMountpoint}; then
          echo "gyb-${name}: ${a.requireMountpoint} is not mounted, so the backup would land on the wrong disk. Not running." >&2
          exit 1
        fi
      ''}
      # Also resets owner and mode if the folder was made by hand.
      for d in ${
        escapeShellArgs [
          a.configDir
          a.backupDir
        ]
      }; do
        ${pkgs.coreutils}/bin/install -d -m 0700 -o ${escapeShellArg cfg.user} -g ${escapeShellArg cfg.group} "$d"
      done
      # Files copied in with sudo (client_secrets.json) belong to root;
      # hand everything in the small config folder to the service user.
      ${pkgs.coreutils}/bin/chown -R ${escapeShellArg "${cfg.user}:${cfg.group}"} ${escapeShellArg a.configDir}
      ${pkgs.coreutils}/bin/chmod -R go= ${escapeShellArg a.configDir}
    '';

  # Runs as the service user. Stops with a readable message instead of
  # letting gyb fall into its interactive sign-in with no terminal.
  backupScript =
    name: a:
    pkgs.writeShellScript "gyb-${name}-backup" ''
      set -eu
      if [ ! -s ${escapeShellArg "${a.configDir}/client_secrets.json"} ]; then
        echo "gyb-${name}: no ${a.configDir}/client_secrets.json yet. Do the one-time setup in the README, then run: sudo gyb-${name} --action estimate" >&2
        exit 1
      fi
      if [ ! -s ${escapeShellArg "${a.configDir}/${a.email}.cfg"} ]; then
        echo "gyb-${name}: not signed in to ${a.email} yet. Run once: sudo gyb-${name} --action estimate" >&2
        exit 1
      fi
      exec ${gybBin} ${escapeShellArgs (gybArgs a ++ backupArgs a)}
    '';

  # The command you run by hand: same folders and account as the timer,
  # any gyb arguments you add. Default gyb action is "backup".
  wrapper =
    name: a:
    pkgs.writeShellScriptBin "gyb-${name}" ''
      set -eu
      if [ "$(${pkgs.coreutils}/bin/id -u)" != 0 ]; then
        echo "Run this with sudo: sudo gyb-${name} $*" >&2
        exit 1
      fi
      ${prepareScript name a}
      cd ${escapeShellArg a.configDir}
      exec ${pkgs.util-linux}/bin/runuser -u ${escapeShellArg cfg.user} -- \
        ${pkgs.coreutils}/bin/env HOME=${escapeShellArg a.configDir} \
        ${gybBin} ${escapeShellArgs (gybArgs a)} "$@"
    '';

  accountModule = { name, ... }: {
    options = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Whether to back up this account.";
      };

      email = mkOption {
        type = types.str;
        example = "you@gmail.com";
        description = "The Gmail (or Google Workspace) address to back up.";
      };

      backupDir = mkOption {
        type = types.str;
        default = "/var/lib/gyb/${name}/mail";
        example = "/tank/gmail/personal";
        description = ''
          Where the backup goes: one .eml file per message in dated
          folders, plus gyb's msg-db.sqlite index. Each run only fetches
          what is new since the last one.
        '';
      };

      configDir = mkOption {
        type = types.str;
        default = "/var/lib/gyb/${name}/config";
        description = ''
          Where gyb keeps client_secrets.json (your Google OAuth client)
          and <email>.cfg (the refresh token it renews by itself). Both
          are secrets; this folder is mode 0700 and stays out of the Nix
          store. It must be writable by the service user.
        '';
      };

      schedule = mkOption {
        type = types.str;
        default = "*-*-* 01:00:00";
        example = "daily";
        description = ''
          When to run, in systemd OnCalendar format. A missed run (the
          machine was off) happens at the next boot.
        '';
      };

      search = mkOption {
        type = types.str;
        default = "-is:chat";
        example = "after:2015/01/01 -is:chat";
        description = "Gmail search that limits what is backed up. The default is everything except chats.";
      };

      spamTrash = mkOption {
        type = types.bool;
        default = false;
        description = "Also back up Spam and Trash.";
      };

      extraArgs = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "--fast-incremental" ];
        description = "Extra arguments for the nightly `gyb --action backup`. Write values that start with a dash as `--option=value`.";
      };

      requireMountpoint = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "/tank/gmail";
        description = ''
          If set, the backup refuses to run unless this path is a mounted
          filesystem, so a missing pool never fills the system disk.
        '';
      };
    };
  };
in
{
  options.services.gyb = {
    accounts = mkOption {
      type = types.attrsOf (types.submodule accountModule);
      default = { };
      example = literalExpression ''
        {
          personal = {
            email = "you@gmail.com";
            backupDir = "/tank/gmail/personal";
            requireMountpoint = "/tank/gmail";
          };
        }
      '';
      description = "Gmail accounts to back up, one gyb service and timer each.";
    };

    package = mkOption {
      type = types.package;
      default = pkgs.gyb;
      defaultText = literalExpression "pkgs.gyb";
      description = "The gyb package to use.";
    };

    noPhoneHome = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Patch gyb so it doesn't send your sign-in link through its
        author's URL shortener or check GitHub for updates on each run.
      '';
    };

    user = mkOption {
      type = types.str;
      default = "gyb";
      description = ''
        Account the backups run as. The default "gyb" is created for you.
        Set it to your own user if you want to read the backup without sudo.
      '';
    };

    group = mkOption {
      type = types.str;
      default = "gyb";
      description = "Group of the backup files. The default \"gyb\" is created for you.";
    };
  };

  config = mkIf (enabledAccounts != { }) {
    assertions =
      (mapAttrsToList (name: a: {
        assertion = builtins.match "[^@ ]+@[^@ ]+" a.email != null;
        message = "services.gyb.accounts.${name}.email must be an email address, got \"${a.email}\".";
      }) enabledAccounts)
      ++ (mapAttrsToList (name: a: {
        assertion = hasPrefix "/" a.backupDir && hasPrefix "/" a.configDir && a.backupDir != a.configDir;
        message = "services.gyb.accounts.${name}: backupDir and configDir must be two different absolute paths.";
      }) enabledAccounts)
      ++ [
        {
          assertion =
            let
              emails = map (a: lib.toLower a.email) (attrValues enabledAccounts);
            in
            unique emails == emails;
          message = "services.gyb.accounts: the same email address appears twice.";
        }
      ];

    users.users = mkIf (cfg.user == "gyb") {
      gyb = {
        isSystemUser = true;
        group = cfg.group;
        home = "/var/empty";
        description = "Gmail backups (gyb)";
      };
    };
    users.groups = mkIf (cfg.group == "gyb") { gyb = { }; };

    environment.systemPackages = mapAttrsToList wrapper enabledAccounts;

    systemd.services = mapAttrs' (
      name: a:
      nameValuePair "gyb-${name}" {
        description = "Back up Gmail for ${a.email} with gyb";
        wants = [ "network-online.target" ];
        # nixnas-datasets mounts NixNAS's extra datasets at boot; on
        # machines without NixNAS the name simply matches no unit.
        after = [
          "network-online.target"
          "nixnas-datasets.service"
        ];
        # A rebuild during a long first backup should not kill it.
        restartIfChanged = false;
        environment.HOME = a.configDir;
        serviceConfig = {
          Type = "oneshot";
          User = cfg.user;
          Group = cfg.group;
          ExecStartPre = "+${prepareScript name a}";
          ExecStart = "${backupScript name a}";
          # The first backup of a big mailbox can take many hours.
          TimeoutStartSec = "infinity";
          Nice = 10;
          IOSchedulingClass = "idle";
          UMask = "0077";

          # Sandboxing: gyb only needs the network and its two folders.
          ReadWritePaths = [
            "-${a.backupDir}"
            "-${a.configDir}"
          ];
          ProtectSystem = "strict";
          ProtectHome = if pathsUnderHome a then "read-only" else true;
          PrivateTmp = true;
          PrivateDevices = true;
          NoNewPrivileges = true;
          CapabilityBoundingSet = "";
          AmbientCapabilities = "";
          ProtectKernelTunables = true;
          ProtectKernelModules = true;
          ProtectKernelLogs = true;
          ProtectControlGroups = true;
          ProtectClock = true;
          ProtectHostname = true;
          ProtectProc = "invisible";
          ProcSubset = "pid";
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
            "AF_UNIX"
          ];
          RestrictNamespaces = true;
          RestrictRealtime = true;
          RestrictSUIDSGID = true;
          LockPersonality = true;
          RemoveIPC = true;
          SystemCallArchitectures = "native";
          SystemCallFilter = [
            "@system-service"
            "~@privileged"
          ];
        };
      }
    ) enabledAccounts;

    systemd.timers = mapAttrs' (
      name: a:
      nameValuePair "gyb-${name}" {
        description = "Nightly Gmail backup for ${a.email}";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = a.schedule;
          Persistent = true;
          RandomizedDelaySec = "5min";
        };
      }
    ) enabledAccounts;
  };
}
