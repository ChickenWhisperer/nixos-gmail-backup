# Boots a NixOS VM with the module and starts the real, sandboxed
# service with made-up credentials. With no internet in the VM, gyb
# should get as far as trying to reach Google and fail there, not on a
# sandbox restriction. Needs KVM (or --option system-features kvm to run
# it slowly under emulation).
#
#   nix-build tests/vm.nix --argstr nixpkgs /path/to/nixpkgs
{
  nixpkgs ? <nixpkgs>,
  system ? builtins.currentSystem,
}:

let
  pkgs = import (toString nixpkgs) {
    inherit system;
    config = { };
    overlays = [ ];
  };
in
pkgs.testers.runNixOSTest {
  name = "gyb-backup";
  nodes.machine = { ... }: {
    imports = [ ../default.nix ];
    services.gyb.accounts.personal.email = "someone@gmail.com";
    services.gyb.accounts.mounted = {
      email = "other@gmail.com";
      backupDir = "/tank/gmail/other";
      requireMountpoint = "/tank/gmail";
    };
  };
  testScript = ''
    machine.wait_for_unit("multi-user.target")
    machine.succeed("systemctl list-timers | grep gyb-personal")

    # Before the one-time setup: a clear message, unit failed.
    machine.fail("systemctl start gyb-personal.service")
    machine.succeed("journalctl -u gyb-personal | grep 'no /var/lib/gyb/personal/config/client_secrets.json'")
    machine.succeed("test \"$(stat -c '%U %a' /var/lib/gyb/personal/config)\" = 'gyb 700'")
    machine.succeed("test \"$(stat -c '%U %a' /var/lib/gyb/personal/mail)\" = 'gyb 700'")

    # Made-up credentials, so gyb runs inside the sandbox until it
    # needs the network.
    machine.succeed("""
      echo '{"installed":{"client_id":"1-a.apps.googleusercontent.com","client_secret":"x"}}' > /var/lib/gyb/personal/config/client_secrets.json
      echo '{"token":"x","refresh_token":"y","client_id":"1-a","client_secret":"x","token_expiry":"2000-01-01T00:00:00Z"}' > /var/lib/gyb/personal/config/someone@gmail.com.cfg
      chmod 600 /var/lib/gyb/personal/config/*
    """)
    machine.fail("systemctl start gyb-personal.service")
    # Copied in as root; the service hands them to the gyb user first.
    machine.succeed("test \"$(stat -c '%U' /var/lib/gyb/personal/config/client_secrets.json)\" = gyb")
    journal = machine.succeed("journalctl -u gyb-personal -o cat")
    print(journal)
    # gyb read its config and tried to renew the token at Google, which
    # the VM can't reach. (gyb 1.95 then trips over its own missing
    # waitOnFailure helper instead of retrying; the next night retries.)
    assert "Unable to find the server at oauth2.googleapis.com" in journal, "gyb did not get as far as the network"
    for bad in ["Bad system call", "Permission denied", "Read-only file system", "status=31/SYS", "PermissionError"]:
        assert bad not in journal, f"sandbox problem: {bad}"

    # Unmounted backup disk: refuses and writes nothing.
    machine.fail("systemctl start gyb-mounted.service")
    machine.succeed("journalctl -u gyb-mounted | grep 'is not mounted'")
    machine.fail("test -e /tank/gmail/other")

    # The sign-in command needs root.
    machine.fail("runuser -u nobody -- gyb-personal --help")
  '';
}
