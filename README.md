# nixos-gmail-backup

A small NixOS module that copies your Gmail to a folder on your own
machine every night with [gyb (Got Your Back)](https://github.com/GAM-team/got-your-back).
If you ever lose access to your Google account, the mail is still on
your disk, one `.eml` file per message, readable by any mail program.

It is one file, `module.nix`, and does nothing else: no ZFS setup, no
NAS assumptions. Pair it with NixNAS or any other NixOS machine.

## What it sets up

For each account you list (here called `personal`):

| What | Does |
|---|---|
| `gyb-personal.timer` | starts the backup every night at 01:00 (and at the next boot if a night was missed) |
| `gyb-personal.service` | runs `gyb --action backup` once. Each run only downloads what's new. |
| `gyb-personal` command | the same gyb with the same account and folders, for the one-time sign-in and manual runs. Run it with `sudo`. |
| `gyb` system user | owns the backup and the credentials, both mode 0700 |

Nothing secret ends up in the Nix store. Your Google OAuth client and
gyb's refresh token live in `/var/lib/gyb/personal/config`, which you
fill once by hand (below).

The service is sandboxed (systemd's own score for it is 1.4, "OK"):
it can reach the network and write to its two folders, and nothing
else on the system.

## Add it to your configuration

Like NixNAS, it's fetched from GitHub on every rebuild, so there is no
copy in `/etc/nixos` and no extra channel. On a NixNAS box, give the
mail its own dataset with NixNAS's `datasets` option and point the
backup into it:

```nix
imports = [
  ./hardware-configuration.nix
  (builtins.fetchTarball "https://github.com/ChickenWhisperer/NixNAS/archive/refs/heads/main.tar.gz") # NixNAS
  (builtins.fetchTarball "https://github.com/ChickenWhisperer/nixos-gmail-backup/archive/refs/heads/main.tar.gz") # Gmail backup
];

nixnas.nas.datasets.gmail = { };   # tank/gmail, mounted at /tank/gmail

services.gyb.accounts.personal = {
  email = "you@gmail.com";
  backupDir = "/tank/gmail/personal";
  requireMountpoint = "/tank/gmail";   # don't run if the pool isn't mounted
};
```

NixNAS creates `tank/gmail` at boot (and on the next `nixos-rebuild
switch`) and snapshots it daily and monthly like your laptop backups,
so old versions are under `/tank/gmail/.zfs/snapshot/`. The backup
waits for that step at boot. Don't point `backupDir` into
`/tank/backups` instead: NixNAS keeps that dataset locked for all but a
few minutes a night, so the backup couldn't write there.

The `tank/gmail` dataset is not encrypted, so anyone who takes the
disks can read the mail.

On a machine without NixNAS, leave out the `nixnas` line, and
`backupDir` defaults to `/var/lib/gyb/personal/mail`.

The same rules as NixNAS apply to fetching from GitHub: a rebuild needs
GitHub (Nix reuses a download for an hour), whatever is on `main`
reaches the machine at its next rebuild, and you can pin a commit so it
stays put and works offline:

```nix
(builtins.fetchTarball {
  url = "https://github.com/ChickenWhisperer/nixos-gmail-backup/archive/<commit>.tar.gz";
  sha256 = "<hash>";  # nix-prefetch-url --unpack <that url>
})
```

The NAS reboots at 04:00. A very large first backup may be cut off
there; it simply carries on from where it stopped the next night.

## One-time Google setup (yours to do)

gyb talks to Gmail through Google's API, so it needs an OAuth "app" of
your own in Google Cloud. This is free and takes about ten minutes.
Do every step while signed in to the Gmail account you're backing up.

### 1. Create a Personal OAuth app

Go to <https://console.cloud.google.com/auth/overview/personal> and
create a **Personal** app. If it asks for a client type, choose
**Desktop app**. Download the client's JSON file at the end.

Why Personal: Google lets a Personal app be used only by the account
that created it, and in exchange it skips app verification and the
7-day limit. With an ordinary "External" app left in Testing (which is
what gyb's own instructions lead to), Google cancels the sign-in after
7 days and the nightly backup stops working a week later.

The file you downloaded should start with `{"installed":`. If it
starts with `{"web":`, the client type is wrong: create a Desktop app
client instead.

If your account isn't offered a Personal app, see
[If Personal isn't available](#if-personal-isnt-available).

### 2. Turn on the Gmail API for that project

Open <https://console.cloud.google.com/apis/library/gmail.googleapis.com>,
check that the project picker at the top shows the project from step 1,
and press **Enable**.

### 3. Put the client file on the machine

From your laptop (adjust the file name and the NAS address):

```sh
scp ~/Downloads/client_secret_*.json you@nas:/tmp/client.json
ssh you@nas 'sudo install -D -m 600 -o gyb -g gyb /tmp/client.json /var/lib/gyb/personal/config/client_secrets.json && rm /tmp/client.json'
```

The file has to belong to the `gyb` user, which runs the backup. The
`-o gyb -g gyb` does that, and the next step fixes it too if you copied
it some other way.

### 4. Sign in once

On the machine:

```sh
sudo gyb-personal --action estimate
```

gyb shows a menu of what it may do. The default ticks more than a
backup needs, so type, pressing Enter after each:

1. `1` (Gmail Backup Only, read-only access)
2. `5` (unticks Groups Restore)
3. `6` (unticks Storage Quota)
4. `7` (continue)

It prints a link. Open it in a browser on any computer, sign in to the
Gmail account and allow access. The browser then lands on an address
like `http://127.0.0.1:8080/?state=...&code=...` that won't load, which
is expected. Copy that whole address from the address bar and paste it
into the terminal. (Or connect with `ssh -L 8080:127.0.0.1:8080 you@nas`
first and the browser finishes it by itself.)

gyb then prints how many messages and how much mail there is. The
refresh token is now in `/var/lib/gyb/personal/config/you@gmail.com.cfg`
and gyb renews it by itself.

### 5. Run the first backup

```sh
sudo systemctl start --no-block gyb-personal
journalctl -fu gyb-personal
```

After that the timer takes over. To check on it later:

```sh
systemctl list-timers 'gyb-*'
systemctl status gyb-personal
journalctl -u gyb-personal -n 30
```

## When the sign-in stops working

Google cancels gyb's sign-in when you change your Google password, when
you remove access at <https://myaccount.google.com/permissions>, or if
the token goes unused for six months. The nightly run then fails with
an `invalid_grant` error in `journalctl -u gyb-personal`. Sign in again:

```sh
sudo rm /var/lib/gyb/personal/config/you@gmail.com.cfg
sudo gyb-personal --action estimate
```

A failed run shows as a failed unit (`systemctl --failed`). To be told
about it, add your own `systemd.services.gyb-personal.onFailure`.

## Troubleshooting

**`ERROR: Please configure a project` with `[Errno 13] Permission denied: '.../client_secrets.json'`**

gyb can't read the client file because it belongs to root, so it falls
back to its generic message. Ignore its `create-project` suggestion;
the file is fine. Give it to the `gyb` user and try again:

```sh
sudo chown -R gyb:gyb /var/lib/gyb/personal/config
sudo gyb-personal --action estimate
```

Current versions of this module do that by themselves before every
run, so you should only see this on a NAS that hasn't rebuilt since
December 11, 2026.

**`ERROR: Please configure a project` with `[Errno 2] No such file or directory`**

There's no `client_secrets.json` in the config folder yet. Do
[step 3](#3-put-the-client-file-on-the-machine).

**`invalid_grant` in the nightly log**

Google cancelled the sign-in; see
[When the sign-in stops working](#when-the-sign-in-stops-working).

## If Personal isn't available

Make an ordinary app instead: on the Google Auth Platform pages of a
new project, set the audience to **External**, add your own address as
a test user, and create a **Desktop app** client. Then do steps 2 to 5
above. It works, but while the app is in Testing the sign-in lasts 7
days, so you would repeat step 4 every week. Publishing the app ("In
production") removes that limit; Google then shows an "unverified app"
warning when you sign in, which you can click through for your own app.
Some people have found the Publish button greyed out for personal apps,
so this may not be possible.

gyb's own `gyb --action create-project` shortcut also makes a project
for you, but it signs you in to Google Cloud through gyb's authors'
OAuth client, creates a service account key you don't need for a
personal Gmail, and still leaves you with an External app in Testing.

## Options

Per account, under `services.gyb.accounts.<name>`:

| Option | Default | What it does |
|---|---|---|
| `email` | *required* | the Gmail or Google Workspace address |
| `enable` | `true` | set to `false` to pause this account |
| `backupDir` | `/var/lib/gyb/<name>/mail` | where the `.eml` files and gyb's `msg-db.sqlite` index go |
| `configDir` | `/var/lib/gyb/<name>/config` | `client_secrets.json` and the refresh token |
| `schedule` | `"*-*-* 01:00:00"` | systemd OnCalendar time |
| `search` | `"-is:chat"` | Gmail search limiting what's backed up |
| `spamTrash` | `false` | also back up Spam and Trash |
| `requireMountpoint` | `null` | refuse to run unless this path is mounted |
| `extraArgs` | `[ ]` | more `gyb --action backup` arguments, as `--option=value` |

For all accounts, under `services.gyb`:

| Option | Default | What it does |
|---|---|---|
| `user`, `group` | `"gyb"` | who runs the backup and owns the files. Set your own user to read the backup without `sudo`. |
| `package` | `pkgs.gyb` | the gyb to use |
| `noPhoneHome` | `true` | patches gyb so it doesn't send your sign-in link through its authors' URL shortener (gyb-shortn.jaylee.us) or check GitHub for a new release on every run |

Add more accounts as more entries; each gets its own timer and command.

## Getting mail back

The backup is plain `.eml` files in dated folders, so any mail program
can open them. gyb can also put them back into a Gmail account
(`gyb --action restore`), which needs a sign-in with write access, so
you'd sign in again choosing option `0` in the menu.

## Tests

`tests/run.sh` evaluates the module on several NixOS releases, builds
the units, checks the patched gyb and the setup messages, and scores the
sandbox. `tests/vm.nix` boots a VM and runs the real service with
made-up credentials. Neither talks to Google.

## Licence

MIT, like NixNAS. See `LICENSE`.
