# cacti-migrate

A single-file Bash script that migrates an Ubuntu-packaged install of
[Cacti](https://www.cacti.net/) (the `cacti` / `cacti-spine` `.deb` packages)
to the latest official source release from
[Cacti/cacti](https://github.com/Cacti/cacti) — or to a specific version you
choose — without losing graph data, RRD files, or configuration.

It backs up the database, RRD files, and configuration first, then deploys
the source release side by side, copies data over, upgrades the database
schema, and repoints Apache and cron at the new install. If any step fails
while Cacti is paused, it automatically rolls back to the packaged install.

## Why this exists

Ubuntu's `cacti` package tends to lag far behind upstream, and distribution
upgrades are an awkward time to also jump several major Cacti versions by
hand. This script automates that jump:

- Package layout (`/usr/share/cacti`, `/var/lib/cacti`, `/etc/cacti/debian.php`, …)
  → upstream source layout (a self-contained directory such as `/var/www/html/cacti`).
- Packaged `cacti-spine` → a freshly built spine binary under `/usr/local/spine`
  (optional).
- Old database schema → current schema, via Cacti's own
  `cli/upgrade_database.php`.
- Old file paths stored *inside* the database (settings, data source paths,
  SNMP XML paths, etc.) are rewritten to match the new layout.

The migration is designed to be safe to attempt and safe to back out of: the
Ubuntu packages are held (not removed) until you explicitly run `cleanup`,
so you can `rollback` to exactly where you started at any point before that.

## Requirements

- Ubuntu/Debian host with the `cacti` package installed and currently running
  Cacti (main poller, not a remote data collector — `poller_id` 1 only).
- Run as root (the script insists on this).
- Network access to `github.com` (to clone the Cacti/spine release tags),
  unless you pass `--tarball`.
- `git`, `php`, `apache2ctl`, `runuser`, `gzip`, `tar`, `pgrep`, and a
  `mysql`/`mariadb` client — the script checks for these and installs the
  rest of what it needs (PHP extensions, `rsync`, `rrdtool`, `snmp`, build
  tools for spine, etc.) via `apt-get`.
- Apache + PHP + MySQL/MariaDB, matching how the Ubuntu `cacti` package set
  things up (this script targets that specific layout, not a from-scratch
  Cacti install or nginx/other stacks).
- PHP 8.1+ if migrating to Cacti 1.2.31 or newer (the script checks this and
  refuses to proceed otherwise).

## Quick start

```bash
# 1. See what would happen. Changes nothing.
sudo ./cacti-migrate.sh check

# 2. Do it. Prompts for confirmation before pausing the service.
sudo ./cacti-migrate.sh migrate

# 3. Once you're satisfied the new install is working, remove the old packages.
sudo ./cacti-migrate.sh cleanup
```

If something looks wrong after `migrate` but before `cleanup`, you can
return to the packaged install:

```bash
sudo ./cacti-migrate.sh rollback
```

## Commands

| Command    | Effect |
|------------|--------|
| `check`    | Preflight only. Verifies prerequisites, disk space, PHP version, etc., and reports warnings. Changes nothing. This is also what runs if you give no command. |
| `migrate`  | Backs up the database, RRD files, cache, and config; deploys the source release; copies data over; upgrades the database; repoints Apache and cron; runs one test poller cycle; resumes service. Rolls itself back automatically if a step fails after the service is paused. |
| `rollback` | Restores the packaged install from the backup taken by `migrate`. Only possible before `cleanup` has run. |
| `cleanup`  | Purges the old `cacti`/`cacti-spine` Debian packages via `apt-get purge`, while preserving the database, logs, `/etc/cacti`, and the cron job. After this, `rollback` is no longer possible. |

## Options

```
--install-dir DIR   Where to put the source install (default: /var/www/html/cacti)
--rra-dir DIR       Keep RRD files here and symlink <install-dir>/rra to it.
                     If they are already there, they are used in place;
                     otherwise they are copied there (DIR must be empty).
                     Default: if the packaged rra directory is a link to
                     other storage, such as /opt/cacti-rrd, keep using that
                     storage in place. If not, copy to <install-dir>/rra.
                     Pass <install-dir>/rra to copy linked files back in.
--backup-root DIR   Where backups go (default: /var/backups/cacti-migration)
--version X.Y.Z     Install this release instead of the newest one
--tarball FILE      Use a local Cacti release tarball instead of GitHub
--tarball-sha256 H  Verify --tarball against this SHA-256 sum before using it
--spine MODE        auto  = build spine if cacti-spine is installed (default)
                     build = always build it
                     skip  = never build it
--poller-wait SECS  How long to wait for a running poller/spine to finish
                     before giving up (default: 900)
--upgrade-plugins   Also upgrade installed plugins (thold, monitor, etc.)
                     to their latest tagged release from Cacti's own GitHub
                     org. Unrecognized or custom plugins are left as they are.
-y, --yes           Do not ask for confirmation
-h, --help          Show help
```

## What `migrate` actually does

1. **Preflight** (`check`'s logic, reused): confirms the `cacti` package is
   installed, Apache's config references the expected paths, this host is
   the main poller (not a remote collector), disk space is sufficient on
   every filesystem involved, PHP meets the minimum version for the target
   release, and `apache2ctl configtest` currently passes. Warns (but does
   not block) about other Apache/cron files that reference the old paths,
   remote data collectors that will also need upgrading, and installed
   plugins that aren't checked for compatibility.
2. **Install dependencies**: installs missing runtime packages (PHP
   extensions, `rrdtool`, `snmp`, `rsync`, …) and, if building spine, the
   toolchain for that. Marks everything as manually installed so a later
   `apt autoremove` won't take Apache or MariaDB with it.
3. **Fetch source**: `git clone`s the chosen `release/X.Y.Z` tag from
   `Cacti/cacti` (or extracts `--tarball`), and `Cacti/spine` if building
   spine.
4. **Build spine** (optional): builds and installs spine to
   `/usr/local/spine`, carrying over `/etc/cacti/spine.conf` if present, or
   generating one from the packaged DB config.
5. **Pause service**: holds the `cacti`/`cacti-spine` packages, removes the
   cron job, blocks web access via a temporary Apache maintenance config,
   and waits for any running poller/spine process to finish.
6. **Backups**: dumps the database (gzip'd `mysqldump`/`mariadb-dump`),
   tars up config/code/logs, and tars up RRD files and cache. Everything is
   checksummed.
7. **Deploy source**: copies the release into `--install-dir`, builds a new
   `include/config.php` from the packaged DB config with paths rewritten,
   and ensures a unique CSRF secret (removing the shipped default so it
   can't be used as a fallback).
8. **Copy custom files**: anything under the package's directories that
   wasn't shipped by the `cacti`/`cacti-spine` `.deb` (plugins, custom
   scripts, themes, templates) is copied into the new install. Files that
   exist in both and differ are left alone and listed in
   `not-copied.txt`; packaged files that were edited locally are listed in
   `locally-modified.txt` — both under the backup directory.
9. **Copy data**: RRD files are either symlinked in place (if they already
   live outside the package's directories) or copied via `rsync`; cache
   files are copied; RRD counts are verified before/after.
10. **Upgrade database**: runs Cacti's own `cli/upgrade_database.php`,
    verifies the resulting schema version, rewrites old on-disk paths
    stored in several tables (settings, data input strings, SNMP XML
    paths, etc.), and rebuilds the poller cache. Scans the rest of the
    dump for any remaining old-path references it doesn't know how to fix
    (e.g. inside a plugin's own tables) and warns about them.
11. **Upgrade plugins** (only with `--upgrade-plugins`): for every plugin
    Cacti knows about (`plugin_config`), checks whether
    `github.com/Cacti/plugin_<directory>` exists; if it does, resolves its
    newest `vX.Y[.Z]` tag, clones it, swaps it in for the old plugin
    directory, and runs `cli/plugin_manage.php --disable`/`--upgrade`/
    `--enable` to finish the DB-side upgrade. See "Plugin upgrades" below.
12. **Update configs**: repoints Apache at the new install root (denying
    web access to directories like `cache`, `cli`, `docs`, `install`,
    `log`, `resource`, `rra`, `scripts`, `service`, `tests` — notably
    including `install`, the setup wizard, which upstream recommends
    restricting or deleting after installation), and rewrites the cron
    job and logrotate config to the new paths.
13. **Test poller**: runs one `poller.php --force` cycle as the web user
    and confirms a poll was recorded.
14. **Resume service**: installs the new cron job, lifts the Apache
    maintenance block, and does a local HTTP sanity check against
    `index.php`.

The Ubuntu packages are **not removed** by `migrate` — they're held in
place (`apt-mark hold`) so `rollback` remains possible until you run
`cleanup`.

## Plugin upgrades (`--upgrade-plugins`)

By default, plugins are only carried over as-is (step 8, "Copy custom
files") — same code, same version, no compatibility check. Passing
`--upgrade-plugins` adds a best-effort extra step (step 11) that tries to
bring each installed plugin up to its latest release too:

1. For each row in Cacti's `plugin_config` table, check whether
   `https://github.com/Cacti/plugin_<directory>` exists. This is the
   standard location for plugins distributed by the Cacti project itself
   (`thold`, `monitor`, `syslog`, `mactrack`, `flowview`, `reportit`, and
   others). A plugin not hosted there — a custom, private, or forked one —
   is simply left alone, exactly like today, with a note in the output.
2. Resolve the newest `vX.Y` / `vX.Y.Z` git tag in that repo and compare it
   to what's currently installed. Already up to date, or no tags at all?
   Skip it, no change made.
3. Otherwise, clone that tag, check its `INFO` file's `compat=` version
   against the Cacti release being migrated to (warning, not blocking, if
   the plugin asks for something newer), and swap the new code in for the
   old plugin directory.
4. Finish the upgrade the same way Cacti's own docs describe doing it by
   hand: `cli/plugin_manage.php --plugin=<dir> --disable`, then `--upgrade`
   (which runs the plugin's own database migration), then `--enable`.

**This step never fails the migration.** Every plugin is handled
independently, and anything that doesn't go cleanly — the repo isn't
found, no tag exists, the clone fails, `--upgrade` isn't supported by the
target release, or re-enabling doesn't stick — produces a warning (printed
at the end, under "Needs your attention") rather than stopping `migrate`
or rolling anything back. Worst case for any single plugin, it's left
either on its old, already-working files, or on the new files but
disabled, with a note telling you to finish it from
**Console > Utilities > Plugin Management**.

## Safety model

- **Everything is backed up before anything is touched**: database dump,
  config/code/logs tarball, RRD/cache tarballs, and a `packages.txt` of
  what was installed — all under `--backup-root` (default
  `/var/backups/cacti-migration/<timestamp>/`), with `SHA256SUMS` verified
  immediately after.
- **Automatic rollback on failure**: once the service is paused
  (`CUTOVER=1`), any failure triggers `restore_packaged_install`, which
  restores the database dump, Apache/cron/logrotate files, sets the new
  install directory aside (root-only, timestamped), and un-holds the
  packages. If the restore itself can't complete cleanly, the script says
  so explicitly and leaves Cacti paused rather than guessing.
- **`cleanup` is reversible mid-way, too**: if the package purge fails
  partway through, the exit handler restores the saved Apache config,
  cron job, logs, and CSRF secret from the saved `cleanup` snapshot.
- **State tracking**: a `state` file in each backup directory (pointed to
  by `--backup-root/latest`) records what was done, so `rollback` and
  `cleanup` know exactly what to act on and refuse to run out of order
  (e.g. `cleanup` before a successful `migrate`, or `rollback` after
  `cleanup`).
- **Guardrails in preflight**: refuses to run if downgrading, if this host
  is a remote data collector, if `--install-dir`/`--rra-dir`/
  `--backup-root` land inside directories the package would purge, if the
  target directory already exists and isn't empty, if a `cactid` systemd
  service is running the poller, or if Apache's config is already broken.
- **Single-instance lock**: uses `flock` on `/run/lock/cacti-migrate.lock`
  so two runs can't collide.
- A full log of every command's output is written to
  `<backup-dir>/migration.log` (or `.../cleanup` activity, as relevant) —
  referenced throughout the script's own messages when something needs
  investigation. `check` logs to `<backup-root>/check.log` (overwritten on
  each run) since it has no backup directory of its own.

## Important notes and caveats

- **Downtime**: the web interface and poller are paused from `pause_service`
  until `resume_service` — i.e., for most of the `migrate` run, dominated by
  however long copying your RRD files takes. Plan for this; large
  installs with many RRDs on slow storage will take longer.
- **Do not run `apt purge cacti` yourself.** It deletes `/etc/cacti`, the
  cron job, and logs — things `cleanup` specifically preserves.
- **Plugins are copied as-is by default**, with no compatibility check
  against the new Cacti version — review the warning `migrate` prints and
  test them afterward, or pass `--upgrade-plugins` (see above) to have it
  try upgrading recognized ones for you. Either way, their original file
  permissions and ownership carry over unchanged from whatever gets copied
  in first; if a plugin directory was ever made group/world-writable under
  the old install, it stays that way in the new, web-exposed tree — review
  this yourself if you aren't sure of a plugin's history.
- **Remote data collectors** (pollers with `id > 1`) are not touched by
  this script and must be upgraded separately; `migrate` only warns that
  they exist.
- **The "other files reference the old paths" preflight warning has limited
  reach.** It only greps `/etc/apache2` and the standard cron locations for
  references to the packaged paths — it won't catch an nginx reverse proxy,
  an Apache include living outside `/etc/apache2`, or anything similarly
  non-standard. In an unusual setup, check for lingering references to
  `/usr/share/cacti` or `/var/lib/cacti` yourself after migrating.
- **Locally-modified packaged files** (tracked via `dpkg -V cacti`) are not
  carried over — upstream's versions win, and the diffs are listed in
  `locally-modified.txt` so you can re-apply anything you need by hand.
- **Spine**: if `cacti-spine` was installed, spine is rebuilt from source
  at the matching version by default (`--spine auto`). `cleanup` refuses to
  purge `cacti-spine` if Cacti is still configured to poll with the old
  `/usr/sbin/spine` binary — build spine from source and repoint Cacti's
  poller settings first. Building spine runs `./bootstrap`, `./configure`,
  and `make install` **as root** against a fresh `git clone` of the
  `Cacti/spine` release tag — the same trust assumption as building any C
  project from source as root. If that's not acceptable in your
  environment, pass `--spine skip` and build/install spine through your own
  trusted process instead.
- **Fetched source has no integrity check beyond HTTPS/GitHub transport.**
  The default `git clone` of a release tag isn't checksum- or
  signature-verified (Cacti doesn't sign its release tags), and a
  `--tarball` is only verified against a checksum if you pass one with
  `--tarball-sha256`. Use that flag whenever you have a known-good sum for
  the tarball you're pointing at.
- **RRD file handling** depends on how they were stored before migrating:
  if the packaged `rra` directory was itself a symlink to separate storage
  (e.g. `/opt/cacti-rrd`), that storage is reused in place with no copying;
  otherwise files are `rsync`-copied into the new install (or to
  `--rra-dir` if given).
- This script manages **one Cacti instance on one host** with the specific
  Ubuntu package layout described below — it is not a generic Cacti
  installer or updater for source-based installs.

## Paths this script knows about

Ubuntu package layout (source of truth before migration):

| Purpose | Path |
|---|---|
| Code | `/usr/share/cacti` (web root at `/usr/share/cacti/site`) |
| Data (RRA/cache) | `/var/lib/cacti` |
| Logs | `/var/log/cacti` |
| PHP config | `/etc/cacti/debian.php` |
| dbconfig-common | `/etc/dbconfig-common/cacti.conf` |
| Apache conf | `/etc/apache2/conf-available/cacti.conf` |
| Cron | `/etc/cron.d/cacti` |
| Logrotate | `/etc/logrotate.d/cacti` |

Defaults after migration:

| Purpose | Path |
|---|---|
| Install dir | `/var/www/html/cacti` (override with `--install-dir`) |
| Spine | `/usr/local/spine` |
| Backups | `/var/backups/cacti-migration` (override with `--backup-root`) |

## Troubleshooting

- **"Another cacti-migrate.sh is already running."** — a previous run holds
  the lock file `/run/lock/cacti-migrate.lock`. Make sure no other instance
  is actually running before investigating further.
- **Migration failed and auto-rollback was incomplete** — the script will
  say so explicitly and tell you Cacti is still paused. Check
  `<backup-dir>/migration.log`, resolve the underlying issue, and either
  retry `rollback` or finish restoring by hand from the backup directory
  it names.
- **"Database is at X, newer than Y. Downgrades are not possible."** — you
  pointed `--version` at a release older than what's already in the
  database; pick a newer (or no) `--version`.
- **No output on the terminal while a step runs** — command output is sent
  to the log file, not the terminal, by design (`run()`); tail the log file
  named in the script's own progress output if you want to watch it live.

## License

GNU General Public License v3.0. See [LICENSE](LICENSE) for the full text.
