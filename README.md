# Crowkeep

Run either tool directly from the Flake. The subscription manager previews
changes unless you add `--apply`. The history collector reads Grayjay's SQLite
database and appends changed observations to a separate archive.

```nu
nix run .#grayjay-mgr -- subscriptions duplicates
nix run .#grayjay-mgr -- queue list
nix run .#grayjay-history-collector -- resolve-source
nix run .#grayjay-mgr -- history search "example"
```

## Grayjay Manager

Use `grayjay-mgr` to manage subscriptions, review pending changes and browse
archived history. From a checkout, replace `grayjay-mgr` with
`nu manager/grayjay-mgr.nu`. Run any section without a subcommand for help.

### Subscriptions and queue

Grayjay Desktop can store several subscription records for the same Apple
Podcasts show. We’ve seen duplicates return after syncing with Android.
Some Android records lack a plugin ID, so Crowkeep checks that the numeric
show ID matches the Apple Podcasts URL. A shared title alone is never enough
to merge subscriptions.

Run `subscriptions duplicates` to list repeated records, then
`subscriptions deduplicate` to preview which copy Crowkeep would keep.
Cleanup only affects local records and can’t prevent duplicates from returning.

```nu
grayjay-mgr subscriptions duplicates
grayjay-mgr subscriptions deduplicate
grayjay-mgr subscriptions unsubscribe "Channel A" "Channel B"
grayjay-mgr queue list
```

Deduplication and unsubscribing start as previews. Add `--apply` to make
changes immediately if Desktop is closed or queue them while it is open.
Use `grayjay-mgr queue cancel "Channel A"` to cancel a pending unsubscribe.

When you unsubscribe from several channels, Crowkeep warns about each missing
or ambiguous target and continues with the exact matches. Retry skipped names
with a channel ID or primary URL. If no target resolves, the command exits
with an error and leaves pending requests untouched.

### Compare and restore subscriptions

To move subscriptions between machines, export one file on the source machine.

```nu
grayjay-mgr subscriptions export subscriptions.json
```

If Grayjay is running, use `grayjay-mgr subscriptions export --pause subscriptions.json`
to freeze your user's Grayjay processes during the export. Playback and sync
pause too. Crowkeep resumes them on completion or failure, with a 30-second
export timeout and a separate 35-second watchdog. A pause can catch a write
in progress. If validation fails, close Desktop and retry. This option is
only for the live profile.

Copy that file to the destination machine. Preview the differences, then
open the checklist to select changes.

```nu
grayjay-mgr subscriptions diff subscriptions.json
grayjay-mgr subscriptions diff subscriptions.json --apply
```

The unencrypted file contains active subscription records, including channel
settings and playback counters. Keep it private. Export refuses to overwrite
an existing file. To export from a full backup, add `--data ~/Backups/grayjay-daily-2026-12-20/Grayjay`
with the path to the saved profile.

Run `subscriptions diff` with a full backup or its `Grayjay/subscriptions`
directory. A `restore-` code adds a missing channel. A `remove-` code
unsubscribes a channel found only in the current profile. For a
`Grayjay-subscriptions-backup-*` cleanup backup, pass the backup root.
These partial backups offer restores only.

```nu
let backup = ~/Backups/grayjay-daily-2026-12-20
grayjay-mgr subscriptions diff $backup
grayjay-mgr subscriptions diff $backup --apply
```

With `--apply` and no codes, use ↑/↓ to move and Space to toggle individual
channels. `+ Restore` adds a subscription and `- Remove` unsubscribes it.
Press Enter to review your selection, then type `y` to confirm. Esc cancels.

For scripts, pass codes from the preview instead of opening the checklist.

```nu
grayjay-mgr subscriptions diff $backup restore-123456789abc remove-abcdef123456
grayjay-mgr subscriptions diff $backup restore-123456789abc remove-abcdef123456 --apply
```

Close Desktop and resolve pending requests before applying. Unknown or stale
codes stop the whole selection. Crowkeep backs up removals and the previous
removal timestamps, and clears matching removal timestamps for restored
channels. The comparison uses channel identity and leaves settings and
playback data for already subscribed channels alone.

### Back up Grayjay Desktop

Preview the selection while Desktop is running. Close Desktop before making
a backup. Each run creates a new private directory under
`$XDG_DATA_HOME/crowkeep/backups` and prints its path. If `XDG_DATA_HOME` is
unset, empty or relative, the default is `~/.local/share/crowkeep/backups`.
Use `--output` to choose a different parent directory.

```nu
grayjay-mgr backup --dry-run
grayjay-mgr backup
grayjay-mgr backup --output ~/Backups --include-crowkeep-history
```

The `Grayjay/` directory contains the Desktop database, subscriptions and
removals, groups, playlists, watch-later lists, settings, custom images,
plugins and device pairing data. **Keep this unencrypted backup private.**
It can contain sync keys and plugin credentials.

The manager copies known data only. It skips downloaded media and download
queues, caches, logs, temporary files, symlinks and pending manager actions.
Use `--data` to select another Desktop installation.

Grayjay’s own watch history is included in `database.db` by default. The optional
`--include-crowkeep-history` flag adds the separate default Crowkeep archive as
`grayjay-history.sqlite` alongside `Grayjay/`, regardless of `--data`.
Database snapshots use SQLite's backup API and pass a quick integrity check
before publication. The Nix package includes the required `sqlite3` command.

### Daily backups

Choose either the standalone installer or the NixOS module. Both use the
`grayjay-backup.timer` user timer. It runs at local midnight and catches up
at the next login if it missed a run. If Desktop is open, the service waits
for it to close without holding the subscription queue lock.

The timer runs `grayjay-mgr backup --daily` in the default backup location.
It creates at most one `grayjay-daily-YYYY-MM-DD` directory per local day.
After a successful backup it keeps today and the previous six calendar days.
It only prunes marked daily backups for the same installation. Manual backups
stay in place. A failed backup leaves the previous snapshots intact.

#### Standalone installation

```nu
grayjay-mgr backup install --enable
systemctl --user list-timers grayjay-backup.timer
```

Omit `--enable` to write the units without activating them. Add
`--include-crowkeep-history` when installing to snapshot the separate Crowkeep archive.
Keep the manager installed and rerun the installer after changing its path.
To stop scheduling backups, run `systemctl --user disable --now grayjay-backup.timer`.
If the service is waiting for Desktop to close, stop it separately with
`systemctl --user stop grayjay-backup.service`.

#### NixOS installation

After importing `nixosModules.grayjay`, set the account and enable backups.

```nix
services.grayjay = {
  user = "alice";
  backup.enable = true;
  backup.includeCrowkeepHistory = false;
};
```

This installs the manager without requiring the subscription queue watcher.
Set `backup.includeCrowkeepHistory` to true to add Crowkeep’s separate archive.
Leaving it false still backs up Grayjay’s own history.

### Browse archived history

[Collect history](#standalone-history-collector) before your first search.
Run `grayjay-mgr history` for help. Both commands can read the archive while
the collector is running. They omit the raw `serialized` column.

| Command | What it does |
| --- | --- |
| `grayjay-mgr history view` | List all saved observations in the order they were added. |
| `grayjay-mgr history search "text"` | Find saved observations by part of a title or author name. |

```nu
grayjay-mgr history search "new way to build a PC"
grayjay-mgr history search "linux"
grayjay-mgr history search "linux" --archive '/path/to/history.sqlite'
grayjay-mgr history view
```

Search looks for the entire phrase anywhere in the title or author name.
It ignores ASCII letter case. Characters such as `%` and `_` match literally.
Both commands read the archive without changing it. If you collected with
`--archive`, pass that same path to `history view` and `history search`.

A video may appear several times as its playback position changes. Each
observation has its own `id`. Use `--json | from json` to work with structured rows in Nushell.

```nu
# Show the ten most recently saved observations, newest first.
grayjay-mgr history view --json | from json | last 10 | reverse | select id name author_name position url

# List matching titles and their full URLs.
grayjay-mgr history search "linux" --json | from json | select id name url

# Replace 42 with an observation ID from the results.
grayjay-mgr history view --json | from json | where id == 42 | get url
```

The order reflects when Crowkeep saved each observation. Grayjay's original
timestamp is available separately in `grayjay_datetime`.

### Subscription and queue locations

The manager checks the Flatpak subscription directory first, then Grayjay
under `$XDG_DATA_HOME`, `~/.local/share` and the home directory. Set
`GRAYJAY_DATA_DIR` to the installation directory containing subscriptions
and subscriptions_removed to select a specific installation. Set it in
both the shell and the systemd user environment when using the watcher.
An explicit `--data` directory outside that installation has its own queue.

The default queue lives under `$XDG_STATE_HOME/grayjay-mgr`, falling back
to `~/.local/state/grayjay-mgr`. Finish pending changes before switching
state directories. Queued changes are bound to their original installation.
Older queues without a recorded path belong to Flatpak.

## NixOS

To enable automatic processing, import
`nixosModules.grayjay`, set `services.grayjay.user` and enable any of
`services.grayjay.manager.enable`, `services.grayjay.backup.enable` and
`services.grayjay.history.enable`.
The module installs the selected commands and manages their systemd user units.

- The manager includes Nushell completions. When Desktop is open, the
  `grayjay-mgr.path` watcher processes queued changes after Desktop closes.
  With the standalone package, run `grayjay-mgr queue run` after closing Desktop
  or leave `grayjay-mgr queue watch` running while requests are pending.
- The history timer runs every 30 seconds by default. Set
  `services.grayjay.history.interval` to change it. The timer keeps the
  `desktop-local` source name and the existing archive at
  `~/.local/state/grayjay-history/grayjay-history.sqlite`.

Run `nix flake check` to build both commands and run their isolated tests.

## Standalone history collector

Grayjay sync can lose history. Crowkeep keeps a separate, append-only SQLite
archive so you can find videos even if they disappear from Grayjay. Each
collection saves new or changed rows from Desktop's history. It cannot recover
entries that disappeared before collection or restore them to Grayjay.

Run these commands from the Crowkeep directory with Nushell and its built-in
SQLite support. No separate `sqlite3` executable is required. If you installed
the collector package, replace `nu collector.nu` with `grayjay-history-collector`.

### Quick start

```nu
nu collector.nu resolve-source
nu collector.nu collect
```

The first command prints the Grayjay database path. Check that it belongs to
the installation you want to archive. The second creates the archive if needed
and saves the current history. Repeat it whenever you want to capture changes.

Run `nu collector.nu` for the command list or add `--help` after any command,
for example `nu collector.nu collect --help`.

After collecting history, [browse the archive with Grayjay Manager](#browse-archived-history).

| Command | What it does |
| --- | --- |
| `resolve-source` | Show which live database the collector would read. |
| `collect` | Record new or changed history entries once. |
| `init` | Create an empty archive or update an older archive without reading Grayjay. |
| `install` | Write or replace the standalone collector and systemd user units. |
| `uninstall` | Remove those installed files and keep the archive. |

### Choose a database and archive

These flags are optional. Use separate source names if multiple installations
share one archive. Keep each name stable across runs. The default is
`desktop-local`.

```nu
nu collector.nu collect --source '/path/to/Grayjay/database.db' --archive '/path/to/history.sqlite' --source-name 'desktop-1'
nu collector.nu init --archive '/path/to/history.sqlite'
```

Without `--source`, the collector chooses the first existing database in this order:

1. `$XDG_DATA_HOME/Grayjay/database.db`
2. `$HOME/.local/share/Grayjay/database.db`
3. `$HOME/.var/app/app.grayjay.Grayjay/data/Grayjay/database.db`
4. `$HOME/Grayjay/database.db`

The default archive is `$XDG_STATE_HOME/grayjay-history/grayjay-history.sqlite`. If `XDG_STATE_HOME` is unset, it uses `$HOME/.local/state/grayjay-history/grayjay-history.sqlite`.

### What the archive keeps

Each row in `history_observation` contains the collector timestamp, source name, Grayjay rowid, URL, Grayjay `DateTime`, playback position, video name, author name, and serialized history value. The collector reads the author from `$.Video.Author.Name` when `Serialized` contains valid JSON. Missing or invalid author data produces a null `author_name`. The collector retains the SQLite value and storage class for `DateTime`, `Position`, and `Serialized`. It does not normalize timestamps or turn blobs into text.

The unique index covers the source identity and complete payload. An unchanged poll adds nothing. A change to the URL, timestamp, position, name, serialized bytes, or relevant SQLite storage class adds an observation. `author_name` does not need a separate identity entry because the collector derives it from `serialized`.

SQLite triggers reject `UPDATE` and `DELETE` against `history_observation`. One bulk `INSERT ... ON CONFLICT DO NOTHING` statement handles the complete poll, so SQLite cannot commit half a batch. A lock directory beside the archive serializes initialization and manual collector runs. If a process is killed, confirm no collector is running before removing the specific stale path printed in the error.

The collector queries `database.db` through SQLite. This includes committed rows in Grayjay's WAL. It never issues a write statement against the source database.

The reference DDL is in [schema.sql](schema.sql). The collector owns schema creation and validation.

`init` creates the `history_observation_summary` view and backfills `author_name` in older archives. Run it before browsing an archive that needs migration.

### Install the user timer

Skip this step if the NixOS module already manages history collection. The standalone timer collects every 30 seconds once enabled. Use `--install-dir` and `--unit-dir` to choose custom locations and pass the same flags to `uninstall`.

The installer copies or replaces the script outside the checkout and writes or replaces a user service and timer. It does not call `systemctl`, enable a timer, start a service, or restart anything.

```nu
nu collector.nu install
```

By default, the installed script goes to `$XDG_DATA_HOME/grayjay-history-collector/collector.nu`, or `$HOME/.local/share/grayjay-history-collector/collector.nu`. Units go to `$XDG_CONFIG_HOME/systemd/user`, or `$HOME/.config/systemd/user`. The generated service uses absolute paths and supports spaces and percent signs in paths.

Review the generated files. When you want to activate them, run:

```nu
nu -c 'systemctl --user daemon-reload; systemctl --user enable --now grayjay-history-collector.timer'
```

To remove the installed files, disable an active timer first. The uninstaller leaves the archive and unrelated files alone.

```nu
nu -c 'systemctl --user disable --now grayjay-history-collector.timer'
nu collector.nu uninstall
nu -c 'systemctl --user daemon-reload'
```

## Verify

```nu
nu test.nu
```

The harness uses temporary databases. It checks unchanged polls, progress changes, metadata-only and serialized-only changes, author extraction and migration, quoted text, raw blob bytes, text timestamps, rowid identity, append-only triggers, atomic batch failure, lock contention, malformed sources, path precedence, source/archive separation, and install/uninstall behavior.
