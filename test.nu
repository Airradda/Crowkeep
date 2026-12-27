#!/usr/bin/env nu

use std/assert

def new-database [path: string] {
    [[seed]; [1]] | into sqlite $path -t seed
}

def create-legacy-archive [path: string] {
    new-database $path
    let db = open $path
    $db | query db 'DROP TABLE seed'
    $db | query db 'CREATE TABLE history_observation (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        source TEXT NOT NULL,
        source_history_id INTEGER NOT NULL,
        observed_at INTEGER NOT NULL,
        url TEXT NOT NULL,
        grayjay_datetime NOT NULL,
        position NOT NULL,
        name TEXT,
        serialized BLOB
    )'
    $db | query db r#'CREATE UNIQUE INDEX history_observation_payload_identity
        ON history_observation (
            source,
            source_history_id,
            url,
            typeof(grayjay_datetime),
            grayjay_datetime,
            typeof(position),
            position,
            (name IS NULL),
            COALESCE(name, ''),
            typeof(serialized),
            COALESCE(serialized, X'')
        )'#
    $db | query db r#'CREATE TRIGGER history_observation_no_update
        BEFORE UPDATE ON history_observation
        BEGIN
            SELECT RAISE(ABORT, 'history_observation is append-only');
        END'#
    $db | query db r#'CREATE TRIGGER history_observation_no_delete
        BEFORE DELETE ON history_observation
        BEGIN
            SELECT RAISE(ABORT, 'history_observation is append-only');
        END'#
    $db | query db 'CREATE VIEW history_observation_summary AS
        SELECT id, source, source_history_id, observed_at, url, grayjay_datetime, position, name
        FROM history_observation'
}

def run-collector [collector: string source: string archive: string source_name: string = "fixture source"] {
    ^nu $collector collect --source $source --archive $archive --source-name $source_name | complete
}

def require-success [result: record context: string] {
    if $result.exit_code != 0 {
        error make {msg: $"($context) failed:\n($result.stderr)\n($result.stdout)"}
    }
}

def observation-count [archive: string] {
    open $archive | query db "SELECT COUNT(*) AS count FROM history_observation" | get 0.count
}

const collector = (path self | path dirname | path join "collector.nu")
const manager = (path self | path dirname | path join manager grayjay-mgr.nu)
let scratch = (mktemp -d -t "grayjay-history-test.XXXXXX")

let failure = try {
    let source = ($scratch | path join "Grayjay fixture with spaces.db")
    let archive = ($scratch | path join "archive with spaces.sqlite")
    new-database $source
    let source_db = open $source
    # No Id column on purpose. The collector uses SQLite rowid as the stable
    # source identity and does not guess at Grayjay's ORM primary-key spelling.
    $source_db | query db "CREATE TABLE history (URL TEXT NOT NULL, DateTime, Position, Name TEXT, Serialized BLOB)"
    $source_db | query db "INSERT INTO history VALUES (?, ?, ?, ?, ?)" -p [
        "https://example.test/watch?title=O'Brien"
        "00638847763210000000"
        80
        "O'Brien"
        0x[00 27 ff]
    ]

    let first = run-collector $collector $source $archive
    require-success $first "first collection"
    assert equal (observation-count $archive) 1
    let initial = (open $archive | query db "SELECT source_history_id, url, grayjay_datetime, typeof(grayjay_datetime) AS datetime_type, position, typeof(position) AS position_type, name, author_name, hex(serialized) AS serialized_hex, typeof(serialized) AS serialized_type, typeof(observed_at) AS observed_type FROM history_observation" | get 0)
    assert equal $initial.source_history_id 1
    assert equal $initial.url "https://example.test/watch?title=O'Brien"
    assert equal $initial.grayjay_datetime "00638847763210000000"
    assert equal $initial.datetime_type "text"
    assert equal $initial.position 80
    assert equal $initial.position_type "integer"
    assert equal $initial.name "O'Brien"
    assert equal $initial.author_name null "invalid JSON should produce a null author name"
    assert equal $initial.serialized_hex "0027FF"
    assert equal $initial.serialized_type "blob"
    assert equal $initial.observed_type "integer"

    let summary = open $archive | query db "SELECT * FROM history_observation_summary"
    assert equal ($summary | columns) [id source source_history_id observed_at url grayjay_datetime position name author_name] "new summary view columns"
    assert equal ($summary | get 0.name) "O'Brien"
    let dropped_view_db = open $archive
    $dropped_view_db | query db "DROP VIEW history_observation_summary" | ignore
    let unmigrated_view = (^nu $manager history view --archive $archive | complete)
    assert ($unmigrated_view.exit_code != 0) "view migrated the archive"
    assert ($unmigrated_view.stderr | str contains "history_observation_summary") "unmigrated archive returned the wrong error"
    assert equal ($dropped_view_db | query db "SELECT COUNT(*) AS count FROM sqlite_master WHERE type = 'view' AND name = 'history_observation_summary'" | get 0.count) 0
    require-success (^nu $collector init --archive $archive | complete) "archive init view migration"
    let read_lock = $"($archive).collecting.lock"
    mkdir $read_lock
    # Capture structured output so narrow terminals cannot hide columns.
    let viewed = (^nu $manager history view --archive $archive --json | complete)
    require-success $viewed "summary view command during collection lock"
    assert ($viewed.stdout | str contains "O'Brien") "view omitted the matching row"
    assert (not ($viewed.stdout | str contains "serialized")) "view exposed serialized data"

    let searched = (^nu $manager history search "o'bR" --archive $archive --json | complete)
    require-success $searched "case-insensitive title search during collection lock"
    assert ($searched.stdout | str contains "O'Brien") "search omitted the matching row"
    assert (not ($searched.stdout | str contains "serialized")) "search exposed serialized data"
    let literal_wildcard_search = (^nu $manager history search "%" --archive $archive | complete)
    require-success $literal_wildcard_search "literal wildcard title search"
    assert (not ($literal_wildcard_search.stdout | str contains "O'Brien")) "search treated a literal percent as a wildcard"
    let empty_search = (^nu $manager history search "" --archive $archive | complete)
    assert ($empty_search.exit_code != 0) "empty search succeeded"
    assert ($empty_search.stderr | str contains "Search text cannot be empty") "empty search returned the wrong error"
    rm --recursive --force $read_lock

    let missing_read_parent = ($scratch | path join "missing read parent")
    let missing_read_archive = ($missing_read_parent | path join "archive.sqlite")
    let missing_view = (^nu $manager history view --archive $missing_read_archive | complete)
    assert ($missing_view.exit_code != 0) "view created a missing archive"
    assert ($missing_view.stderr | str contains "Run `nu collector.nu init") "missing archive returned the wrong error"
    assert (not ($missing_read_archive | path exists)) "view left a new archive on disk"
    let missing_search = (^nu $manager history search "title" --archive $missing_read_archive | complete)
    assert ($missing_search.exit_code != 0) "search created a missing archive"
    assert ($missing_search.stderr | str contains "Run `nu collector.nu init") "missing search archive returned the wrong error"
    assert (not ($missing_read_parent | path exists)) "read command created the missing archive directory"

    let unchanged = run-collector $collector $source $archive
    require-success $unchanged "unchanged collection"
    assert equal (observation-count $archive) 1
    assert ($unchanged.stdout | str contains "appended 0 observations")

    $source_db | query db "UPDATE history SET Position = ? WHERE rowid = 1" -p [120]
    require-success (run-collector $collector $source $archive) "progress collection"
    assert equal (observation-count $archive) 2

    $source_db | query db "UPDATE history SET Name = ? WHERE rowid = 1" -p ["Ava's revised title"]
    require-success (run-collector $collector $source $archive) "metadata collection"
    assert equal (observation-count $archive) 3

    $source_db | query db "UPDATE history SET Serialized = ? WHERE rowid = 1" -p [0x[4d 00 ff 27]]
    require-success (run-collector $collector $source $archive) "serialized-only collection"
    assert equal (observation-count $archive) 4
    let latest = (open $archive | query db "SELECT name, hex(serialized) AS serialized_hex FROM history_observation ORDER BY id DESC LIMIT 1" | get 0)
    assert equal $latest.name "Ava's revised title"
    assert equal $latest.serialized_hex "4D00FF27"

    # UPDATE and DELETE attempts leave the evidence table unchanged.
    let archive_db = open $archive
    try { $archive_db | query db "UPDATE history_observation SET name = 'tampered' WHERE id = 1" | ignore } catch { |err| assert ($err.rendered | str contains "append-only") }
    try { $archive_db | query db "UPDATE history_observation SET author_name = 'tampered author' WHERE id = 1" | ignore } catch { |err| assert ($err.rendered | str contains "append-only") }
    try { $archive_db | query db "DELETE FROM history_observation WHERE id = 1" | ignore } catch { |err| assert ($err.rendered | str contains "append-only") }
    assert equal (observation-count $archive) 4
    assert equal ($archive_db | query db "SELECT name FROM history_observation WHERE id = 1" | get 0.name) "O'Brien"
    assert equal ($archive_db | query db "SELECT author_name FROM history_observation WHERE id = 1" | get 0.author_name) null "author name update bypassed append-only trigger"

    # A trigger failure on the second incoming row must roll back the complete
    # INSERT statement. This catches fake transactions spread across query-db calls.
    $source_db | query db "INSERT INTO history VALUES (?, ?, ?, ?, ?)" -p ["allowed-new-row" "time" 1 "good" 0x[02]]
    $source_db | query db "INSERT INTO history VALUES (?, ?, ?, ?, ?)" -p ["reject-me" "time" 1 "bad" 0x[01]]
    $archive_db | query db "CREATE TRIGGER reject_test_row BEFORE INSERT ON history_observation WHEN NEW.url = 'reject-me' BEGIN SELECT RAISE(ROLLBACK, 'fixture rejection'); END"
    let rejected = run-collector $collector $source $archive
    assert ($rejected.exit_code != 0)
    assert equal (observation-count $archive) 4
    $archive_db | query db "DROP TRIGGER reject_test_row" | ignore
    require-success (run-collector $collector $source $archive) "collection after atomic rollback"
    assert equal (observation-count $archive) 6

    # A filesystem lock protects schema initialization and concurrent manual runs.
    let lock = $"($archive).collecting.lock"
    mkdir $lock
    let locked = run-collector $collector $source $archive
    assert ($locked.exit_code != 0)
    assert ($locked.stderr | str contains "Another collector is using archive")
    rm --recursive --force $lock

    # init adds author_name to an old archive, backfills past rows, and replaces
    # the summary view without weakening the append-only triggers.
    let legacy_archive = ($scratch | path join "legacy archive.sqlite")
    create-legacy-archive $legacy_archive
    let legacy_db = open $legacy_archive
    let past_serialized = ({Video: {Author: {Name: "Archive Author"}}} | to json --raw)
    $legacy_db | query db "INSERT INTO history_observation (source, source_history_id, observed_at, url, grayjay_datetime, position, name, serialized) VALUES (?, ?, ?, ?, ?, ?, ?, CAST(? AS BLOB))" -p [
        "legacy source" 1 1000 "legacy-url" 2000 30 "legacy title" $past_serialized
    ]
    $legacy_db | query db "INSERT INTO history_observation (source, source_history_id, observed_at, url, grayjay_datetime, position, name, serialized) VALUES (?, ?, ?, ?, ?, ?, ?, ?)" -p [
        "legacy source" 2 1001 "invalid-json-url" 2001 31 "invalid JSON title" 0x[00 27 ff]
    ]
    let past_serialized_hex = ($legacy_db | query db "SELECT hex(serialized) AS value FROM history_observation WHERE source_history_id = 1" | get 0.value)
    require-success (^nu $collector init --archive $legacy_archive | complete) "legacy author-name migration"
    let migrated_rows = ($legacy_db | query db "SELECT source_history_id, author_name, hex(serialized) AS serialized_hex FROM history_observation ORDER BY source_history_id")
    assert equal ($migrated_rows | get 0.author_name) "Archive Author" "past author name was not backfilled"
    assert equal ($migrated_rows | get 0.serialized_hex) $past_serialized_hex "migration changed valid serialized bytes"
    assert equal ($migrated_rows | get 1.author_name) null "invalid JSON should migrate to a null author name"
    assert equal ($migrated_rows | get 1.serialized_hex) "0027FF" "migration changed invalid serialized bytes"
    assert equal ($legacy_db | query db "SELECT * FROM history_observation_summary LIMIT 1" | columns) [id source source_history_id observed_at url grayjay_datetime position name author_name] "migrated summary view columns"
    let migrated_search = (^nu $manager history search "archive author" --archive $legacy_archive | complete)
    require-success $migrated_search "search migrated author name"
    assert (not ($migrated_search.stdout | str contains "empty list")) "search did not match a migrated author name"
    try { $legacy_db | query db "UPDATE history_observation SET author_name = 'tampered author' WHERE source_history_id = 1" | ignore } catch { |err| assert ($err.rendered | str contains "append-only") }
    assert equal ($legacy_db | query db "SELECT author_name FROM history_observation WHERE source_history_id = 1" | get 0.author_name) "Archive Author" "migrated author name bypassed append-only trigger"
    $legacy_db | query db "DROP TRIGGER history_observation_no_update" | ignore
    require-success (^nu $collector init --archive $legacy_archive | complete) "interrupted author-name migration recovery"
    assert equal ($legacy_db | query db "SELECT COUNT(*) AS count FROM sqlite_master WHERE type = 'trigger' AND name = 'history_observation_no_update'" | get 0.count) 1 "migration did not restore the append-only trigger"
    assert equal ($legacy_db | query db "SELECT COUNT(*) AS count FROM sqlite_master WHERE type = 'trigger' AND name = 'history_observation_author_backfill_guard'" | get 0.count) 0 "migration left its guard trigger behind"

    # Future collection derives author_name from each new Serialized payload.
    let author_source = ($scratch | path join "author source.db")
    new-database $author_source
    let author_source_db = open $author_source
    $author_source_db | query db "CREATE TABLE history (URL TEXT, DateTime, Position, Name TEXT, Serialized BLOB)"
    $author_source_db | query db "INSERT INTO history VALUES (?, ?, ?, ?, CAST(? AS BLOB))" -p ["legacy-url" 2000 30 "legacy title" $past_serialized]
    let unchanged_legacy = run-collector $collector $author_source $legacy_archive "legacy source"
    require-success $unchanged_legacy "unchanged migrated collection"
    assert ($unchanged_legacy.stdout | str contains "appended 0 observations")
    let future_serialized = ({Video: {Author: {Name: "Future Author"}}} | to json --raw)
    $author_source_db | query db "UPDATE history SET Serialized = CAST(? AS BLOB) WHERE rowid = 1" -p [$future_serialized]
    require-success (run-collector $collector $author_source $legacy_archive "legacy source") "future author-name collection"
    let future_row = ($legacy_db | query db "SELECT author_name FROM history_observation WHERE source_history_id = 1 ORDER BY id DESC LIMIT 1" | get 0)
    assert equal $future_row.author_name "Future Author" "future author name was not extracted"
    let future_search = (^nu $manager history search "future author" --archive $legacy_archive | complete)
    require-success $future_search "search future author name"
    assert (not ($future_search.stdout | str contains "empty list")) "search did not match a future author name"

    let bad_source = ($scratch | path join "missing columns.db")
    new-database $bad_source
    open $bad_source | query db "CREATE TABLE history (URL TEXT, Position INTEGER)"
    let bad_archive = ($scratch | path join "bad archive.sqlite")
    let bad = run-collector $collector $bad_source $bad_archive
    assert ($bad.exit_code != 0)
    assert ($bad.stderr | str contains "missing required columns")
    assert (not ($bad_archive | path exists))

    let null_source = ($scratch | path join "null row.db")
    new-database $null_source
    let null_db = open $null_source
    $null_db | query db "CREATE TABLE history (URL TEXT, DateTime, Position, Name TEXT, Serialized BLOB)"
    $null_db | query db "INSERT INTO history VALUES ('url', NULL, 1, 'name', X'00')"
    let null_archive = ($scratch | path join "null archive.sqlite")
    let null_result = run-collector $collector $null_source $null_archive
    assert ($null_result.exit_code != 0)
    assert (not ($null_archive | path exists))

    let same_path = (^nu $collector collect --source $source --archive $source | complete)
    assert ($same_path.exit_code != 0)
    assert ($same_path.stderr | str contains "Source and archive paths must differ")

    # Automatic source resolution follows XDG, local-share, then legacy order.
    let fake_home = ($scratch | path join "fake home")
    let fake_xdg = ($scratch | path join "xdg data")
    let xdg_source = ($fake_xdg | path join "Grayjay" "database.db")
    let local_source = ($fake_home | path join ".local" "share" "Grayjay" "database.db")
    mkdir ($xdg_source | path dirname)
    mkdir ($local_source | path dirname)
    cp $source $xdg_source
    cp $source $local_source
    let resolved_xdg = with-env {HOME: $fake_home XDG_DATA_HOME: $fake_xdg} { ^nu $collector resolve-source | str trim }
    assert equal $resolved_xdg $xdg_source
    rm $xdg_source
    let resolved_local = with-env {HOME: $fake_home XDG_DATA_HOME: $fake_xdg} { ^nu $collector resolve-source | str trim }
    assert equal $resolved_local $local_source

    let help = (^nu $collector | complete)
    require-success $help "collector help"
    assert ($help.stdout | str contains "GrayJay history collector")
    assert ($help.stdout | str contains "Command usage:")
    assert not ($help.stdout | str contains "collector.nu search")
    assert ($help.stdout | str contains "install replaces files at its target paths")

    # Installation writes reviewable units and a standalone script. It never
    # invokes systemctl. Percent signs and spaces survive systemd quoting.
    let install_dir = ($scratch | path join "installed % collector")
    let unit_dir = ($scratch | path join "systemd user")
    let install = (^nu $collector install --source $source --archive $archive --source-name "desktop fixture" --install-dir $install_dir --unit-dir $unit_dir | complete)
    require-success $install "systemd installation"
    let installed_collector = ($install_dir | path join "collector.nu")
    assert ($installed_collector | path exists)
    let service = open --raw ($unit_dir | path join "grayjay-history-collector.service")
    let timer = open --raw ($unit_dir | path join "grayjay-history-collector.timer")
    assert ($service | str contains "Type=oneshot")
    assert ($service | str contains "installed %% collector")
    assert ($service | str contains "--source-name \"desktop fixture\"")
    assert ($timer | str contains "OnStartupSec=30s")
    assert ($timer | str contains "OnUnitActiveSec=30s")
    assert (not ($timer | str contains "OnBootSec=30s"))
    assert (not ($service | str contains "systemctl"))
    "keep" | save ($install_dir | path join "unrelated.txt")
    let uninstall = (^nu $collector uninstall --install-dir $install_dir --unit-dir $unit_dir | complete)
    require-success $uninstall "systemd uninstallation"
    assert (not ($installed_collector | path exists))
    assert (($install_dir | path join "unrelated.txt") | path exists)
    assert ($archive | path exists)

    print "PASS: Grayjay collector behavior verified."
    null
} catch {|problem|
    $problem
}

rm --recursive --force $scratch
if $failure != null {
    error make {msg: $failure.msg}
}
