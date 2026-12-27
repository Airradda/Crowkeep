#!/usr/bin/env -S nu --no-config-file

# Append observations from Grayjay Desktop's history table to a separate SQLite
# archive. This script only issues read queries against Grayjay's database.

const collector_script = path self

def fail [message: string] {
    error make { msg: $message }
}

def home-dir [] {
    let home = $env.HOME?
    if $home == null {
        fail "HOME is not set, so Grayjay's fallback data locations cannot be resolved. Pass --source explicitly."
    }
    $home
}

def default-archive-path [] {
    let configured = ($env.XDG_STATE_HOME? | default "")
    let base = if ($configured | is-not-empty) {
        $configured
    } else {
        home-dir | path join ".local" "state"
    }
    $base | path join "grayjay-history" "grayjay-history.sqlite"
}

def source-candidates [] {
    let configured = ($env.XDG_DATA_HOME? | default "")
    let home = home-dir
    let xdg_candidate = if ($configured | is-not-empty) {
        [($configured | path join "Grayjay" "database.db")]
    } else {
        []
    }

    $xdg_candidate ++ [
        ($home | path join ".local" "share" "Grayjay" "database.db")
        ($home | path join ".var" "app" "app.grayjay.Grayjay" "data" "Grayjay" "database.db")
        ($home | path join "Grayjay" "database.db")
    ]
}

def resolve-source-path [source: any] {
    if $source != null {
        let explicit = ($source | path expand)
        if not ($explicit | path exists) {
            fail $"Grayjay source database does not exist: ($explicit)"
        }
        return $explicit
    }

    let candidates = source-candidates
    let existing = ($candidates | where {|candidate| $candidate | path exists })
    if ($existing | is-empty) {
        let checked = ($candidates | each {|candidate| $"  - ($candidate)" } | str join "\n")
        fail $"Could not find Grayjay database.db. Checked:\n($checked)\nPass --source with the database path."
    }

    $existing | first | path expand
}

def resolve-archive-path [archive: any] {
    if $archive == null {
        return (default-archive-path | path expand)
    }
    $archive | path expand
}

def source-required-columns [] {
    ["url" "datetime" "position" "name" "serialized"]
}

def validate-source [source: string] {
    let history_table = (open $source | query db "SELECT name FROM sqlite_master WHERE type = ? AND lower(name) = lower(?)" -p ["table" "history"])
    if ($history_table | is-empty) {
        fail $"Grayjay source ($source) has no history table. Check that --source points to Grayjay's database.db."
    }

    let columns = (open $source | query db 'SELECT name FROM pragma_table_info(?)' -p [($history_table | get 0.name)])
    let actual_columns = ($columns | get name | each {|name| $name | str lowercase })
    let missing = (source-required-columns | where {|required|
        (($actual_columns | any {|actual| $actual == $required }) == false)
    })
    if not ($missing | is-empty) {
        fail $"Grayjay history table in ($source) is missing required columns: ($missing | str join ', '). Expected URL, DateTime, Position, Name, and Serialized."
    }
    {table: ($history_table | get 0.name) columns: $columns}
}

def validate-history-rows [rows: list] {
    let invalid = ($rows | where {|row|
        $row.source_history_id == null or $row.url == null or $row.grayjay_datetime_storage_class == "null" or $row.position_storage_class == "null"
    })
    if not ($invalid | is-empty) {
        let ids = ($invalid | each {|row| $row.source_history_id | default "<NULL>" } | str join ", ")
        fail $"Grayjay history has rows without rowid, URL, DateTime, or Position: ($ids). The collector left the archive unchanged."
    }
}

def sql-identifier [value: string] {
    let escaped = ($value | str replace --all '"' '""')
    $'"($escaped)"'
}

def source-column [columns: table, required: string] {
    $columns
    | where {|column| ($column.name | str lowercase) == $required }
    | get 0.name
}

def read-history [source: string schema: record] {
    let table = sql-identifier $schema.table
    let url = sql-identifier (source-column $schema.columns "url")
    let date_time = sql-identifier (source-column $schema.columns "datetime")
    let position = sql-identifier (source-column $schema.columns "position")
    let name = sql-identifier (source-column $schema.columns "name")
    let serialized = sql-identifier (source-column $schema.columns "serialized")
    let statement = r#'SELECT
        rowid AS source_history_id,
        __URL__ AS url,
        CASE typeof(__DATETIME__) WHEN 'blob' THEN hex(__DATETIME__) ELSE __DATETIME__ END AS grayjay_datetime_value,
        typeof(__DATETIME__) AS grayjay_datetime_storage_class,
        CASE typeof(__POSITION__) WHEN 'blob' THEN hex(__POSITION__) ELSE __POSITION__ END AS position_value,
        typeof(__POSITION__) AS position_storage_class,
        __NAME__ AS name,
        CASE typeof(__SERIALIZED__) WHEN 'blob' THEN hex(__SERIALIZED__) ELSE __SERIALIZED__ END AS serialized_value,
        typeof(__SERIALIZED__) AS serialized_storage_class
    FROM __TABLE__
    ORDER BY rowid'#
    | str replace --all "__URL__" $url
    | str replace --all "__DATETIME__" $date_time
    | str replace --all "__POSITION__" $position
    | str replace --all "__NAME__" $name
    | str replace --all "__SERIALIZED__" $serialized
    | str replace --all "__TABLE__" $table
    try {
        open $source | query db $statement
    } catch {|problem|
        fail $"Could not read Grayjay history rowid values. WITHOUT ROWID history tables are unsupported. Details: ($problem.msg)"
    }
}

def create-archive-shell [archive: string] {
    let parent = ($archive | path dirname)
    if not ($parent | path exists) {
        mkdir $parent
    }

    # Nushell needs a valid SQLite file before `open <db> | query db` can use it.
    # This throwaway table creates that file without depending on sqlite3.
    [[archive_bootstrap]; [1]] | into sqlite $archive -t archive_bootstrap
}

def create-archive-update-trigger [archive: string] {
    open $archive | query db r#'CREATE TRIGGER IF NOT EXISTS history_observation_no_update
        BEFORE UPDATE ON history_observation
        BEGIN
            SELECT RAISE(ABORT, 'history_observation is append-only');
        END'#
}

def create-archive-delete-trigger [archive: string] {
    open $archive | query db r#'CREATE TRIGGER IF NOT EXISTS history_observation_no_delete
        BEFORE DELETE ON history_observation
        BEGIN
            SELECT RAISE(ABORT, 'history_observation is append-only');
        END'#
}

def create-archive-schema [archive: string] {
    open $archive | query db 'CREATE TABLE IF NOT EXISTS history_observation (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        source TEXT NOT NULL,
        source_history_id INTEGER NOT NULL,
        observed_at INTEGER NOT NULL,
        url TEXT NOT NULL,
        grayjay_datetime NOT NULL,
        position NOT NULL,
        name TEXT,
        serialized BLOB,
        author_name TEXT
    )'
    open $archive | query db r#'CREATE UNIQUE INDEX IF NOT EXISTS history_observation_payload_identity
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
    create-archive-update-trigger $archive
    create-archive-delete-trigger $archive
    open $archive | query db 'DROP TABLE IF EXISTS archive_bootstrap'
}

def replace-archive-summary-view [archive: string] {
    open $archive | query db 'DROP VIEW IF EXISTS history_observation_summary'
    open $archive | query db 'CREATE VIEW history_observation_summary AS
        SELECT
            id,
            source,
            source_history_id,
            observed_at,
            url,
            grayjay_datetime,
            position,
            name,
            author_name
        FROM history_observation'
}

def archive-column-names [archive: string table: string] {
    open $archive | query db 'SELECT name FROM pragma_table_info(?)' -p [$table] | get name | each {|name| $name | str lowercase }
}

def migrate-author-name [archive: string] {
    let observation_table = (open $archive | query db "SELECT name FROM sqlite_master WHERE type = ? AND name = ?" -p ["table" "history_observation"])
    if ($observation_table | is-empty) {
        fail $"Archive ($archive) has no history_observation table. Move it aside and run `nu collector.nu init --archive ($archive)`."
    }

    let old_columns = archive-column-names $archive "history_observation"
    let base_columns = ["id" "source" "source_history_id" "observed_at" "url" "grayjay_datetime" "position" "name" "serialized"]
    let missing_base = ($base_columns | where {|required| $required not-in $old_columns })
    if not ($missing_base | is-empty) {
        fail $"Archive ($archive) is not this collector's schema. Missing columns: ($missing_base | str join ', '). Use a new archive path or migrate it deliberately."
    }

    let had_author_name = ("author_name" in $old_columns)
    if not $had_author_name {
        open $archive | query db 'ALTER TABLE history_observation ADD COLUMN author_name TEXT'
    }

    let summary_columns = archive-column-names $archive "history_observation_summary"
    let summary_has_author_name = ("author_name" in $summary_columns)
    let triggers = (open $archive | query db "SELECT name FROM sqlite_master WHERE type = ? AND name IN (?, ?)" -p ["trigger" "history_observation_no_update" "history_observation_author_backfill_guard"] | get name)
    let update_trigger_exists = ("history_observation_no_update" in $triggers)
    let migration_guard_exists = ("history_observation_author_backfill_guard" in $triggers)
    let needs_migration = ((not $had_author_name) or (not $summary_has_author_name) or (not $update_trigger_exists) or $migration_guard_exists)
    if not $needs_migration {
        return
    }

    # If migration is interrupted, this guard permits only the deterministic
    # author-name backfill until the normal append-only trigger is restored.
    open $archive | query db r#'CREATE TRIGGER IF NOT EXISTS history_observation_author_backfill_guard
        BEFORE UPDATE ON history_observation
        WHEN NOT (
            NEW.id IS OLD.id AND typeof(NEW.id) = typeof(OLD.id)
            AND NEW.source IS OLD.source AND typeof(NEW.source) = typeof(OLD.source)
            AND NEW.source_history_id IS OLD.source_history_id AND typeof(NEW.source_history_id) = typeof(OLD.source_history_id)
            AND NEW.observed_at IS OLD.observed_at AND typeof(NEW.observed_at) = typeof(OLD.observed_at)
            AND NEW.url IS OLD.url AND typeof(NEW.url) = typeof(OLD.url)
            AND NEW.grayjay_datetime IS OLD.grayjay_datetime AND typeof(NEW.grayjay_datetime) = typeof(OLD.grayjay_datetime)
            AND NEW.position IS OLD.position AND typeof(NEW.position) = typeof(OLD.position)
            AND NEW.name IS OLD.name AND typeof(NEW.name) = typeof(OLD.name)
            AND NEW.serialized IS OLD.serialized AND typeof(NEW.serialized) = typeof(OLD.serialized)
            AND NEW.author_name IS CASE
                WHEN json_valid(OLD.serialized) THEN CAST(json_extract(OLD.serialized, '$.Video.Author.Name') AS TEXT)
                ELSE NULL
            END
        )
        BEGIN
            SELECT RAISE(ABORT, 'history_observation is append-only during author-name migration');
        END'#
    open $archive | query db 'DROP TRIGGER IF EXISTS history_observation_no_update'
    open $archive | query db r#'UPDATE history_observation
        SET author_name = CASE
            WHEN json_valid(serialized) THEN CAST(json_extract(serialized, '$.Video.Author.Name') AS TEXT)
            ELSE NULL
        END'#
    let missing_author_names = (open $archive | query db r#'SELECT COUNT(*) AS count
        FROM history_observation
        WHERE author_name IS NOT CASE
            WHEN json_valid(serialized) THEN CAST(json_extract(serialized, '$.Video.Author.Name') AS TEXT)
            ELSE NULL
        END'# | get 0.count)
    if $missing_author_names != 0 {
        fail $"Author-name migration left ($missing_author_names) rows incomplete. Retry `nu collector.nu init --archive ($archive)`."
    }
    create-archive-update-trigger $archive
    open $archive | query db 'DROP TRIGGER IF EXISTS history_observation_author_backfill_guard'
    replace-archive-summary-view $archive
}

def archive-required-columns [] {
    [
        "id"
        "source"
        "source_history_id"
        "observed_at"
        "url"
        "grayjay_datetime"
        "position"
        "name"
        "serialized"
        "author_name"
    ]
}

def validate-archive [archive: string] {
    let observation_table = (open $archive | query db "SELECT name FROM sqlite_master WHERE type = ? AND name = ?" -p ["table" "history_observation"])
    if ($observation_table | is-empty) {
        fail $"Archive ($archive) has no history_observation table. Move it aside and run `nu collector.nu init --archive ($archive)`."
    }

    let actual_columns = archive-column-names $archive "history_observation"
    let missing = (archive-required-columns | where {|required|
        (($actual_columns | any {|actual| $actual == $required }) == false)
    })
    if not ($missing | is-empty) {
        if $missing == ["author_name"] {
            fail $"Archive ($archive) needs the author-name migration. Run `nu collector.nu init --archive ($archive)`."
        }
        fail $"Archive ($archive) is not this collector's schema. Missing columns: ($missing | str join ', '). Use a new archive path or migrate it deliberately."
    }

    let triggers = (open $archive | query db "SELECT name FROM sqlite_master WHERE type = ? AND name IN (?, ?)" -p ["trigger" "history_observation_no_update" "history_observation_no_delete"] | get name)
    let required_triggers = ["history_observation_no_update" "history_observation_no_delete"]
    let missing_triggers = ($required_triggers | where {|required|
        (($triggers | any {|actual| $actual == $required }) == false)
    })
    if not ($missing_triggers | is-empty) {
        fail $"Archive ($archive) is missing append-only triggers: ($missing_triggers | str join ', '). The collector will not write to it."
    }

    let unique_index = (open $archive | query db "SELECT name FROM sqlite_master WHERE type = ? AND name = ?" -p ["index" "history_observation_payload_identity"])
    if ($unique_index | is-empty) {
        fail $"Archive ($archive) is missing its payload identity index. The collector will not write to it."
    }

    let summary_view = (open $archive | query db "SELECT name FROM sqlite_master WHERE type = ? AND name = ?" -p ["view" "history_observation_summary"])
    if ($summary_view | is-empty) {
        fail $"Archive ($archive) is missing history_observation_summary. Run `nu collector.nu init --archive ($archive)` to add the read-only projection."
    }
    let summary_columns = archive-column-names $archive "history_observation_summary"
    if "author_name" not-in $summary_columns {
        fail $"Archive ($archive) needs the author-name migration. Run `nu collector.nu init --archive ($archive)`."
    }
}

def ensure-archive [archive: string] {
    if not ($archive | path exists) {
        create-archive-shell $archive
    }
    let bootstrap = (open $archive | query db "SELECT name FROM sqlite_master WHERE type = ? AND name = ?" -p ["table" "archive_bootstrap"])
    if not ($bootstrap | is-empty) {
        create-archive-schema $archive
    }
    migrate-author-name $archive
    validate-archive $archive
}

def acquire-archive-lock [archive: string] {
    let parent = ($archive | path dirname)
    if not ($parent | path exists) {
        mkdir $parent
    }
    let lock = $"($archive).collecting.lock"
    let result = (^mkdir -- $lock | complete)
    if $result.exit_code != 0 {
        fail $"Another collector is using archive ($archive). If no collector is running, remove the stale lock directory ($lock)."
    }
    $lock
}

def release-archive-lock [lock: string] {
    if ($lock | path exists) {
        rm --recursive --force $lock
    }
}

def validate-storage-class [value: string field: string] {
    if $value not-in ["null" "integer" "real" "text" "blob"] {
        fail $"Grayjay ($field) has unsupported SQLite storage class '($value)'. The archive was left unchanged."
    }
}

def to-json-observations [rows: list] {
    $rows | each {|row|
        validate-storage-class $row.grayjay_datetime_storage_class "DateTime"
        validate-storage-class $row.position_storage_class "Position"
        validate-storage-class $row.serialized_storage_class "Serialized"
        {
            source_history_id: $row.source_history_id
            url: $row.url
            grayjay_datetime_value: $row.grayjay_datetime_value
            grayjay_datetime_storage_class: $row.grayjay_datetime_storage_class
            position_value: $row.position_value
            position_storage_class: $row.position_storage_class
            name: $row.name
            serialized_value: $row.serialized_value
            serialized_storage_class: $row.serialized_storage_class
        }
    } | to json --raw
}

def observed-at-ms [] {
    (date now | into int) // 1_000_000
}

def append-observations [archive: string source_name: string rows: list] {
    if ($rows | is-empty) {
        return 0
    }

    let payload = to-json-observations $rows
    let observed_at = observed-at-ms
    # Nushell opens a SQLite connection per query-db call. One INSERT statement
    # is therefore the transaction boundary for the complete poll.
    let insert = r#'WITH incoming AS (
        SELECT
            CAST(json_extract(value, '$.source_history_id') AS INTEGER) AS source_history_id,
            json_extract(value, '$.url') AS url,
            CASE json_extract(value, '$.grayjay_datetime_storage_class')
                WHEN 'blob' THEN unhex(json_extract(value, '$.grayjay_datetime_value'))
                WHEN 'integer' THEN CAST(json_extract(value, '$.grayjay_datetime_value') AS INTEGER)
                WHEN 'real' THEN CAST(json_extract(value, '$.grayjay_datetime_value') AS REAL)
                WHEN 'text' THEN CAST(json_extract(value, '$.grayjay_datetime_value') AS TEXT)
                WHEN 'null' THEN NULL
            END AS grayjay_datetime,
            CASE json_extract(value, '$.position_storage_class')
                WHEN 'blob' THEN unhex(json_extract(value, '$.position_value'))
                WHEN 'integer' THEN CAST(json_extract(value, '$.position_value') AS INTEGER)
                WHEN 'real' THEN CAST(json_extract(value, '$.position_value') AS REAL)
                WHEN 'text' THEN CAST(json_extract(value, '$.position_value') AS TEXT)
                WHEN 'null' THEN NULL
            END AS position,
            json_extract(value, '$.name') AS name,
            CASE json_extract(value, '$.serialized_storage_class')
                WHEN 'blob' THEN unhex(json_extract(value, '$.serialized_value'))
                WHEN 'integer' THEN CAST(json_extract(value, '$.serialized_value') AS INTEGER)
                WHEN 'real' THEN CAST(json_extract(value, '$.serialized_value') AS REAL)
                WHEN 'text' THEN CAST(json_extract(value, '$.serialized_value') AS TEXT)
                WHEN 'null' THEN NULL
            END AS serialized
        FROM json_each(?)
    )
    INSERT INTO history_observation (
        source,
        source_history_id,
        observed_at,
        url,
        grayjay_datetime,
        position,
        name,
        serialized,
        author_name
    )
    SELECT
        ?,
        source_history_id,
        ?,
        url,
        grayjay_datetime,
        position,
        name,
        serialized,
        CASE
            WHEN json_valid(serialized) THEN CAST(json_extract(serialized, '$.Video.Author.Name') AS TEXT)
            ELSE NULL
        END
    FROM incoming
    WHERE true
    ON CONFLICT DO NOTHING
    RETURNING id'#

    let verify = r#'WITH incoming AS (
        SELECT
            CAST(json_extract(value, '$.source_history_id') AS INTEGER) AS source_history_id,
            json_extract(value, '$.url') AS url,
            CASE json_extract(value, '$.grayjay_datetime_storage_class')
                WHEN 'blob' THEN unhex(json_extract(value, '$.grayjay_datetime_value'))
                WHEN 'integer' THEN CAST(json_extract(value, '$.grayjay_datetime_value') AS INTEGER)
                WHEN 'real' THEN CAST(json_extract(value, '$.grayjay_datetime_value') AS REAL)
                WHEN 'text' THEN CAST(json_extract(value, '$.grayjay_datetime_value') AS TEXT)
                WHEN 'null' THEN NULL
            END AS grayjay_datetime,
            CASE json_extract(value, '$.position_storage_class')
                WHEN 'blob' THEN unhex(json_extract(value, '$.position_value'))
                WHEN 'integer' THEN CAST(json_extract(value, '$.position_value') AS INTEGER)
                WHEN 'real' THEN CAST(json_extract(value, '$.position_value') AS REAL)
                WHEN 'text' THEN CAST(json_extract(value, '$.position_value') AS TEXT)
                WHEN 'null' THEN NULL
            END AS position,
            json_extract(value, '$.name') AS name,
            CASE json_extract(value, '$.serialized_storage_class')
                WHEN 'blob' THEN unhex(json_extract(value, '$.serialized_value'))
                WHEN 'integer' THEN CAST(json_extract(value, '$.serialized_value') AS INTEGER)
                WHEN 'real' THEN CAST(json_extract(value, '$.serialized_value') AS REAL)
                WHEN 'text' THEN CAST(json_extract(value, '$.serialized_value') AS TEXT)
                WHEN 'null' THEN NULL
            END AS serialized
        FROM json_each(?)
    )
    SELECT COUNT(*) AS missing
    FROM incoming AS i
    WHERE NOT EXISTS (
        SELECT 1
        FROM history_observation AS h
        WHERE h.source = ?
          AND h.source_history_id = i.source_history_id
          AND h.url = i.url
          AND typeof(h.grayjay_datetime) = typeof(i.grayjay_datetime)
          AND h.grayjay_datetime IS i.grayjay_datetime
          AND typeof(h.position) = typeof(i.position)
          AND h.position IS i.position
          AND h.name IS i.name
          AND typeof(h.serialized) = typeof(i.serialized)
          AND h.serialized IS i.serialized
    )'#

    try {
        let inserted = (open $archive | query db $insert -p [$payload $source_name $observed_at] | length)
        let missing = (open $archive | query db $verify -p [$payload $source_name] | get 0.missing)
        if $missing != 0 {
            fail $"Archive write did not persist ($missing) observations. SQLite committed no partial batch; retry after checking archive triggers and locks."
        }
        $inserted
    } catch {|problem|
        fail $"Archive write failed. SQLite committed no partial observation batch. Retry after any competing collector finishes. Details: ($problem)"
    }
}

def systemd-quote [value: string] {
    $value
    | str replace -a '%' '%%'
    | str replace -a '\\' '\\\\'
    | str replace -a '"' '\\"'
    | $'"($in)"'
}

def user-systemd-dir [] {
    let configured = ($env.XDG_CONFIG_HOME? | default "")
    if ($configured | is-not-empty) {
        return ($configured | path join "systemd" "user")
    }
    home-dir | path join ".config" "systemd" "user"
}

def current-nu-executable [] {
    let matches = (which nu)
    if ($matches | is-empty) {
        fail "Could not locate the Nushell executable for the installed systemd service."
    }
    $matches | get 0.path | path expand
}

def render-service [nu_executable: string installed_script: string archive: string source: any source_name: string] {
    let nu_command = systemd-quote $nu_executable
    let script = systemd-quote $installed_script
    let archive_arg = systemd-quote $archive
    let source_arg = if $source == null { "" } else { $" --source (systemd-quote ($source | path expand))" }
    let source_name_arg = systemd-quote $source_name
    $"[Unit]\nDescription=Append Grayjay history observations\n\n[Service]\nType=oneshot\nExecStart=($nu_command) ($script) collect --archive ($archive_arg) --source-name ($source_name_arg)($source_arg)\n"
}

def default-install-root [] {
    let configured = ($env.XDG_DATA_HOME? | default "")
    let base = if ($configured | is-not-empty) { $configured } else { home-dir | path join ".local" "share" }
    $base | path join "grayjay-history-collector"
}

def render-timer [] {
    "[Unit]\nDescription=Collect Grayjay history every 30 seconds\n\n[Timer]\nOnStartupSec=30s\nOnUnitActiveSec=30s\nAccuracySec=1s\nPersistent=true\n\n[Install]\nWantedBy=timers.target\n"
}

# Archive Grayjay Desktop history without modifying the source database.
export def main [] {
    if ($env.CURRENT_FILE | path basename) == "grayjay-history-collector" {
        return (help ($env.CURRENT_FILE | path basename))
    }
    [
        "GrayJay history collector"
        ""
        "Read GrayJay Desktop history and append changed rows to a SQLite archive."
        ""
        "Usage:"
        "  collector.nu"
        "  collector.nu <COMMAND> [OPTIONS] [ARGS]"
        ""
        "Commands:"
        "  collect         Capture current history rows into the archive"
        "  init            Create or migrate an archive without reading GrayJay"
        "  resolve-source  Print the selected GrayJay database path"
        "  install         Install or replace the collector and systemd units"
        "  uninstall       Remove the installed collector and unit files"
        ""
        "Command usage:"
        "  collector.nu collect [--source PATH] [--archive PATH] [--source-name NAME]"
        "  collector.nu init [--archive PATH]"
        "  collector.nu resolve-source [--source PATH]"
        "  collector.nu install [--source PATH] [--archive PATH]"
        "                      [--source-name NAME] [--install-dir PATH] [--unit-dir PATH]"
        "  collector.nu uninstall [--install-dir PATH] [--unit-dir PATH]"
        ""
        "Options:"
        "  --source PATH       GrayJay database; searches default locations if omitted"
        "  --archive PATH      SQLite archive; defaults to the XDG state directory"
        "  --source-name NAME  Stable GrayJay installation name (default: desktop-local)"
        "  --install-dir PATH  Copied collector directory"
        "  --unit-dir PATH     User systemd unit directory"
        "  -h, --help          Show this help message"
        ""
        "Notes:"
        "  install replaces files at its target paths and does not call systemctl."
    ] | str join "\n" | print
}

# Print the path to the Grayjay source database.
export def "main resolve-source" [
    --source: string # Grayjay database.db path. Omit to detect it automatically.
] {
    resolve-source-path $source | print
}

# Create the archive or migrate its schema.
export def "main init" [
    --archive: string # Separate history archive. Defaults to grayjay-history/grayjay-history.sqlite under the XDG state directory.
] {
    let archive_path = resolve-archive-path $archive
    let lock = acquire-archive-lock $archive_path
    try {
        ensure-archive $archive_path
        release-archive-lock $lock
        print $"Archive ready: ($archive_path)"
    } catch {|problem|
        release-archive-lock $lock
        error make {msg: $problem.msg}
    }
}

# Append new observations from the local history table.
export def "main collect" [
    --source: string # Grayjay database.db path. Omit to detect it automatically.
    --archive: string # Separate history archive. Defaults to grayjay-history/grayjay-history.sqlite under the XDG state directory.
    --source-name: string = "desktop-local" # Stable label for this installation when sharing an archive.
] {
    let source_path = resolve-source-path $source
    let archive_path = resolve-archive-path $archive
    if $source_name == "" {
        fail "--source-name cannot be empty."
    }
    if (($source_path | path expand) == ($archive_path | path expand)) {
        fail "Source and archive paths must differ; the Grayjay database is read-only."
    }
    let schema = validate-source $source_path
    let rows = read-history $source_path $schema
    validate-history-rows $rows
    let lock = acquire-archive-lock $archive_path
    try {
        ensure-archive $archive_path
        let inserted = append-observations $archive_path $source_name $rows
        release-archive-lock $lock
        print $"Collected ($rows | length) Grayjay history rows; appended ($inserted) observations to ($archive_path)."
    } catch {|problem|
        release-archive-lock $lock
        error make {msg: $problem.msg}
    }
}

# Copy the collector and write systemd user units without enabling them.
export def "main install" [
    --source: string # Grayjay database.db path. Omit to detect it automatically.
    --archive: string # Separate history archive. Defaults to grayjay-history/grayjay-history.sqlite under the XDG state directory.
    --source-name: string = "desktop-local" # Stable label for this installation when sharing an archive.
    --install-dir: string # Directory for the installed script. Defaults to grayjay-history-collector under the XDG data directory.
    --unit-dir: string # Directory for the service and timer. Defaults to systemd/user under the XDG config directory.
] {
    let archive_path = resolve-archive-path $archive
    let install_root = (($install_dir | default (default-install-root)) | path expand)
    let installed_script = ($install_root | path join "collector.nu")
    let systemd_dir = (($unit_dir | default (user-systemd-dir)) | path expand)
    let service_path = ($systemd_dir | path join "grayjay-history-collector.service")
    let timer_path = ($systemd_dir | path join "grayjay-history-collector.timer")
    let nu_executable = current-nu-executable

    mkdir $install_root
    mkdir $systemd_dir
    cp -f $collector_script $installed_script
    render-service $nu_executable $installed_script $archive_path $source $source_name | save -f $service_path
    render-timer | save -f $timer_path

    print $"Installed or replaced collector script: ($installed_script)"
    print $"Installed or replaced systemd unit files: ($service_path), ($timer_path)"
    print "No systemd unit was enabled, started, or restarted."
    print "To load and enable the timer yourself, run:"
    print "  nu -c 'systemctl --user daemon-reload; systemctl --user enable --now grayjay-history-collector.timer'"
}

# Remove the installed collector and units while keeping the history archive.
export def "main uninstall" [
    --install-dir: string # Directory for the installed script. Defaults to grayjay-history-collector under the XDG data directory.
    --unit-dir: string # Directory for the service and timer. Defaults to systemd/user under the XDG config directory.
] {
    let install_root = (($install_dir | default (default-install-root)) | path expand)
    let installed_script = ($install_root | path join "collector.nu")
    let systemd_dir = (($unit_dir | default (user-systemd-dir)) | path expand)
    let service_path = ($systemd_dir | path join "grayjay-history-collector.service")
    let timer_path = ($systemd_dir | path join "grayjay-history-collector.timer")

    if ($service_path | path exists) { rm $service_path }
    if ($timer_path | path exists) { rm $timer_path }
    if ($installed_script | path exists) { rm $installed_script }
    print "Removed installed collector and unit files. The archive database was left intact."
    print "If the timer was enabled, disable it yourself before removing its unit files."
}
