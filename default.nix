# nixos-gmail-backup: nightly Gmail backups with gyb (Got Your Back).
#
# Import this repo as a NixOS module, for example straight from GitHub
# on every rebuild:
#
#   imports = [ (builtins.fetchTarball "https://github.com/ChickenWhisperer/nixos-gmail-backup/archive/refs/heads/main.tar.gz") ];
#   services.gyb.accounts.personal.email = "you@gmail.com";
#
# See README.md for the one-time Google sign-in and every option.
{
  imports = [ ./module.nix ];
}
