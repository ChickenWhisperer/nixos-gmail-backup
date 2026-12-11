# Evaluates the module inside a small NixOS system and returns what the
# checks in tests/run.sh look at. Nothing here touches Google.
#
#   nix-instantiate --eval --strict --json tests/eval.nix -A report --argstr nixpkgs /path/to/nixpkgs
{
  nixpkgs ? <nixpkgs>,
  system ? builtins.currentSystem,
}:

let
  eval = import "${toString nixpkgs}/nixos/lib/eval-config.nix" {
    inherit system;
    modules = [
      ../default.nix
      ({ ... }: {
        boot.loader.grub.enable = false;
        fileSystems."/" = {
          device = "none";
          fsType = "tmpfs";
        };
        system.stateVersion = "25.11";

        services.gyb.accounts.personal = {
          email = "someone@gmail.com";
          backupDir = "/tank/gmail/personal";
          requireMountpoint = "/tank/gmail";
        };
        services.gyb.accounts.old = {
          email = "other@gmail.com";
          enable = false;
        };
      })
    ];
  };
  cfg = eval.config;
  svc = cfg.systemd.services.gyb-personal;
  failed = builtins.filter (a: !a.assertion) cfg.assertions;
in
{
  report = {
    failedAssertions = map (a: a.message) failed;
    warnings = cfg.warnings;
    services = builtins.filter (n: builtins.match "gyb-.*" n != null) (
      builtins.attrNames cfg.systemd.services
    );
    timers = builtins.filter (n: builtins.match "gyb-.*" n != null) (
      builtins.attrNames cfg.systemd.timers
    );
    onCalendar = cfg.systemd.timers.gyb-personal.timerConfig.OnCalendar;
    user = svc.serviceConfig.User;
    protectHome = svc.serviceConfig.ProtectHome;
    readWritePaths = svc.serviceConfig.ReadWritePaths;
    restartIfChanged = svc.restartIfChanged;
    gybUserExists = cfg.users.users ? gyb;
  };

  # Built by tests/run.sh with nix-build -A drvs.<name>
  drvs = {
    unit = cfg.systemd.units."gyb-personal.service".unit;
    timer = cfg.systemd.units."gyb-personal.timer".unit;
    wrapper = builtins.head (
      builtins.filter (p: (p.name or "") == "gyb-personal") cfg.environment.systemPackages
    );
    systemd = cfg.systemd.package;
  };
}
