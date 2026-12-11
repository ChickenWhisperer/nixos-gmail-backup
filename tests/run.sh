#!/usr/bin/env bash
# Offline checks for the module, against one or more NixOS releases.
#
#   tests/run.sh                    # nixos-26.05 and nixos-unstable
#   tests/run.sh nixos-25.11 ...    # any channel names
#
# Needs Nix and network access to channels.nixos.org and the binary
# cache. It never contacts Google.
set -euo pipefail
cd "$(dirname "$0")/.."

channels=("$@")
[ ${#channels[@]} -gt 0 ] || channels=(nixos-26.05 nixos-unstable)

fail() { echo "FAIL: $*" >&2; exit 1; }

for ch in "${channels[@]}"; do
  echo "== $ch"
  np=$(nix-prefetch-url --unpack --print-path "https://channels.nixos.org/$ch/nixexprs.tar.xz" 2>/dev/null | tail -1)
  json=$(nix-instantiate --eval --strict --json tests/eval.nix -A report --argstr nixpkgs "$np")
  build() { nix-build --no-out-link tests/eval.nix --argstr nixpkgs "$np" -A "drvs.$1" 2>/dev/null; }
  get() { python3 -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1])[sys.argv[2]]))' "$json" "$1"; }

  [ "$(get failedAssertions)" = "[]" ] || fail "assertions: $(get failedAssertions)"
  [ "$(get services)" = '["gyb-personal"]' ] || fail "services: $(get services)"
  [ "$(get timers)" = '["gyb-personal"]' ] || fail "timers: $(get timers)"
  [ "$(get user)" = '"gyb"' ] || fail "user"
  [ "$(get gybUserExists)" = "true" ] || fail "gyb user not created"
  [ "$(get restartIfChanged)" = "false" ] || fail "restartIfChanged"
  echo "   eval ok, warnings: $(get warnings)"

  unit=$(build unit)/gyb-personal.service
  timer=$(build timer)/gyb-personal.timer
  wrapper=$(build wrapper)
  echo "   built unit, timer and wrapper"

  grep -q '^OnCalendar=\*-\*-\* 01:00:00$' "$timer" || fail "timer OnCalendar"
  grep -q '^Persistent=true$' "$timer" || fail "timer Persistent"

  # The patched gyb: both upstream calls gone, and it still starts.
  script=$(sed -n 's/^ExecStart=//p' "$unit")
  gyb=$(grep -o '/nix/store/[^ ]*/bin/gyb' "$script" | head -1)
  [ -x "$gyb" ] || fail "patched gyb not found"
  # gyb's argparse reads "--search -is:chat" as a new option, so the
  # value has to be attached with "=".
  grep -q -- "'--search=-is:chat'" "$script" || fail "search argument: $(grep -o -- '--search[^ ]*' "$script")"
  py="$(dirname "$gyb")/.gyb-wrapped"; [ -f "$py" ] || py="$gyb"
  grep -q 'def shorten_url' "$py" || fail "not looking at gyb's Python source"
  ! grep -q 'short_url = shorten_url(long_url)' "$py" || fail "URL shortener still called"
  ! grep -q '^  doGYBCheckForUpdates(debug=options.debug)' "$py" || fail "update check still called"
  "$gyb" --help >/dev/null || fail "gyb --help"
  echo "   patched gyb ok: $gyb"

  # The backup script refuses to run without the one-time setup.
  tmp=$(mktemp -d)
  out=$(sed "s#/var/lib/gyb/personal/config#$tmp#g" "$script" | bash 2>&1) && fail "backup ran without credentials"
  echo "$out" | grep -q "client_secrets.json" || fail "unexpected message: $out"
  echo '{"installed":{}}' > "$tmp/client_secrets.json"
  out=$(sed "s#/var/lib/gyb/personal/config#$tmp#g" "$script" | bash 2>&1) && fail "backup ran without sign-in"
  echo "$out" | grep -q "not signed in" || fail "unexpected message: $out"
  rm -rf "$tmp"
  echo "   missing-setup messages ok"

  # The wrapper refuses to run without root, and as root refuses to
  # write while /tank/gmail is not mounted (it isn't, here).
  if [ "$(id -u)" != 0 ]; then
    out=$("$wrapper/bin/gyb-personal" --help 2>&1) && fail "wrapper ran without sudo"
  else
    out=$(runuser -u nobody -- "$wrapper/bin/gyb-personal" --help 2>&1) && fail "wrapper ran without sudo"
  fi
  echo "$out" | grep -q "sudo" || fail "unexpected message: $out"
  if [ "$(id -u)" = 0 ]; then
    out=$("$wrapper/bin/gyb-personal" --help 2>&1) && fail "wrapper ran with /tank/gmail unmounted"
    echo "$out" | grep -q "not mounted" || fail "unexpected message: $out"
  fi
  echo "   wrapper checks ok"

  # systemd's own lint and sandbox score for the unit.
  sa=$(build systemd)/bin/systemd-analyze
  "$sa" security --offline=true --no-pager "$unit" 2>/dev/null | tail -1 | sed 's/^/   /'
done
echo "all checks passed"
