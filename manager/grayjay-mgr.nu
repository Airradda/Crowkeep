#!/usr/bin/env -S nu --no-config-file
source grayjay-paths.nu
# Offline Grayjay Desktop subscription maintenance on Linux.
def check [ok: bool, message: string] {
    if not $ok { error make {msg: $message} }
}

def keyword [label: string, color: string, --stderr] {
    let tty = if $stderr { is-terminal --stderr } else { is-terminal --stdout }
    if not $tty or ($env.NO_COLOR? | is-not-empty) or $env.TERM? == 'dumb' { return $label }
    $"(ansi $color)($label)(ansi reset)"
}

def desktop-running [] {
    let apps = (^flatpak ps --columns=application | complete)
    let proc = (^pgrep -ix Grayjay | complete)
    check ($apps.exit_code == 0 and $proc.exit_code in [0 1]) 'Could not check Grayjay Desktop. Check flatpak and pgrep.'
    $proc.exit_code == 0 or ('app.grayjay.Grayjay' in ($apps.stdout | lines | each { str trim }))
}

def closed [] {
    check (not (desktop-running)) 'Grayjay Desktop reopened during cleanup. Check the backup before retrying.'
}


def identity [platform: string, value: string, plugin: any, url: string] {
    check ($value != '' and $platform != '' and $url != '') 'Incomplete subscription identity'
    # Some Android records lack a plugin ID. Only merge these when the URL proves the Apple ID.
    if $platform == 'Apple Podcasts' {
        check ($value =~ '^\d+$' and $url =~ ('^https://podcasts\.apple\.com/(?:[a-z]{2}/)?podcast/(?:[^/?]+/)?(?:id)?' + $value + '/?(?:[?#].*)?$')) 'Apple ID and URL disagree'
        return ('apple:' + $value)
    }
    [$platform $plugin $value] | to json -r
}

def scan [dir: path] {
    ls -a $dir | sort-by name | each {|f|
        check ($f.type == 'file' and ($f.name | path basename) =~ '^[a-f0-9-]{36}$') $'Unexpected entry ($f.name)'
        subscription-row (open --raw $f.name) ($f.name | path basename) $f.modified
    }
}

def subscription-row [raw: string, file: string, modified: any] {
    let s = ($raw | from json)
    let c = $s.Channel
    let key = (identity $c.ID.Platform $c.ID.Value $c.ID.PluginID? $c.Url)
    {
        key: $key, name: $c.Name, id: $c.ID.Value, platform: $c.ID.Platform, plugin: $c.ID.PluginID?
        url: $c.Url, aliases: ($c.UrlAlternatives? | default []), file: $file
        modified: $modified, hash: ($raw | hash sha256)
        prefs: ($s | select DoNotifications? DoFetchLive? DoFetchStreams? DoFetchVideos? DoFetchPosts? PlaybackSeconds? PlaybackViews?)
    }
}

def from-export [folder: path] {
    let urls = (open --raw ($folder | path join stores Subscriptions) | from json)
    open --raw ($folder | path join cache_channels) | from json | where {|c| $c.url in $urls } | each {|c|
        {
            key: (identity $c.id.platform $c.id.value $c.id.pluginId? $c.url)
            name: $c.name, id: $c.id.value, platform: $c.id.platform, plugin: $c.id.pluginId?
            url: $c.url, aliases: ($c.urlAlternatives? | default [])
        }
    }
}

def aliases [rows: list] {
    let first = ($rows | first)
    let primary = ($rows | get url)
    let extra = ($rows | get aliases | flatten | uniq)
    if $first.platform == 'Apple Podcasts' {
        # Derive numeric URLs only for observed storefronts.
        let observed = ($primary | append $extra | uniq | each {|url|
            let parts = ($url | parse -r '^https://podcasts\.apple\.com/(?<region>(?:[a-zA-Z]{2}/)?)podcast/(?:[^/?]+/id)?(?<id>[0-9]+)$')
            if ($parts | is-not-empty) and $parts.0.id == $first.id {
                [$url ('https://podcasts.apple.com/' + $parts.0.region + 'podcast/' + $first.id)]
            }
        } | flatten)
        return ($primary | append $observed | uniq)
    }
    if $first.platform == 'YouTube' {
        return ($primary | append ('https://www.youtube.com/channel/' + $first.id) | append ($extra | where {|u| $u =~ '^https?://(www\.)?youtube\.com/@[^/?]+$' }) | uniq)
    }
    $primary | uniq
}

def commit-plan [root: path, before: list, files: list, original: string, updated: record, additions: list] {
    let dir = ($root | path join subscriptions)
    let map = ($root | path join subscriptions_removed)
    closed
    let backup = (mktemp -d -p ($root | path dirname) 'Grayjay-subscriptions-backup-XXXXXXXX')
    print $'Backup: ($backup)'
    let moved = ($backup | path join moved)
    mkdir $moved
    cp $map ($backup | path join subscriptions_removed)
    let staged = ($backup | path join updated)
    $updated | to json -r | save --raw $staged
    check ((open --raw $staged | from json) == $updated) 'Failed to verify staged removal map'
    let incoming = ($backup | path join incoming)
    mkdir $incoming
    for row in $additions {
        let raw = if $row.raw? != null { $row.raw } else { open --raw $row.source }
        check (($raw | hash sha256) == $row.hash) 'Backup changed during planning'
        $raw | save --raw ($incoming | path join $row.file)
    }
    let expected = ($before | where {|x| $x.file not-in $files } | append (scan $incoming) | sort-by file)
    {moved: $files, added: ($additions | each {|r| $r.file }), original: ($before | select file hash), updated: (open --raw $staged | hash sha256)} | to json | save --raw ($backup | path join manifest.json)
    check ((scan $dir) == $before and (open --raw $map) == $original) 'Subscriptions changed during planning'
    closed
    try {
        for row in $additions { mv -n ($incoming | path join $row.file) ($dir | path join $row.file) }
        for f in $files { mv -n ($dir | path join $f) ($moved | path join $f) }
        check ((scan $dir) == $expected) 'Unexpected change in active files'
        for row in ($before | where {|x| $x.file in $files }) {
            check ((open --raw ($moved | path join $row.file) | hash sha256) == $row.hash) 'Backup verification failed'
        }
        closed
        check ((open --raw $map) == $original) 'Removal map changed during cleanup'
        if ($original | from json) != $updated { mv -f $staged $map }
    } catch {|err|
        closed
        for row in $additions {
            let dest = ($dir | path join $row.file)
            if ($dest | path exists) and not (($incoming | path join $row.file) | path exists) and (open --raw $dest | hash sha256) == $row.hash {
                mv -n $dest ($incoming | path join $row.file)
            }
        }
        for f in $files {
            let src = ($moved | path join $f)
            if ($src | path exists) { mv -n $src ($dir | path join $f) }
        }
        error make {msg: $err.msg}
    }
    check ((open --raw $map | from json) == $updated) 'Verify the removal map against the backup'
    print $'(keyword Verified green_bold) ($expected | length) active records and ($updated | columns | length) removal timestamps.'
}

# One entry per identity. Remember URLs even if a later sync removes the local record.
def requests [targets: list, catalog: list] {
    let resolved = ($targets | uniq | each {|query|
        let name = ($query | str lowercase)
        let matches = ($catalog | where {|x|
            $x.id == $query or $x.url == $query or ($x.name | str lowercase) == $name
        } | uniq-by key)
        if ($matches | is-empty) {
            print --stderr $'(keyword "Warning:" yellow_bold --stderr) No subscription matches "($query)". Skipping it. Check the full name, ID or primary URL. For a removed channel, use --previous <export-directory>.'
            return null
        }
        if ($matches | length) > 1 {
            print --stderr $'(keyword "Warning:" yellow_bold --stderr) The name or ID "($query)" is ambiguous. Skipping it. Use a channel ID or primary URL.'
            for hit in $matches {
                print --stderr $'  ($hit.platform)  ($hit.name)  ($hit.id)'
                print --stderr $'    ($hit.url)'
            }
            return null
        }
        let rows = ($catalog | where key == $matches.0.key)
        let urls = (aliases $rows)
        for u in $urls {
            check ($catalog | where {|x| $x.url == $u and $x.key != $matches.0.key } | is-empty) $'URL shared by different channels: ($u)'
        }
        let plugins = ($rows | get plugin | compact | uniq)
        check (($plugins | length) <= 1) $'Conflicting plugins for ($query)'
        $rows.0 | select key name id platform | merge {action: unsubscribe, urls: $urls, plugins: $plugins}
    })
    if ($resolved | is-empty) { exit 1 }
    $resolved
}

def combine [items: list] {
    $items | group-by key | values | each {|group|
        let plugins = ($group | get plugins | flatten | uniq)
        check (($plugins | length) <= 1) $'Conflicting plugins for ($group.0.name)'
        $group.0 | merge {urls: ($group | get urls | flatten | uniq), plugins: $plugins}
    }
}

def load-queue [path: path] {
    if not ($path | path exists) { return [] }
    let items = (open --raw $path | from json)
    check (($items | describe) =~ '^(table|list)' and ($items | all {|x| $x.action in [unsubscribe deduplicate] })) 'Invalid queue. Check pending.json.'
    $items
}

def save-queue [path: path, items: list] {
    if ($items | is-empty) {
        if ($path | path exists) { rm $path }
        return
    }
    let dir = ($path | path dirname)
    mkdir $dir
    let tmp = (mktemp -p $dir '.pending-XXXXXXXX')
    $items | to json -r | save -f --raw $tmp
    mv -f $tmp $path
}

def batch [root: path, active: list, items: list, apply: bool, additions: list = []] {
    let original = (open --raw ($root | path join subscriptions_removed))
    let saved = ($original | from json)
    mut updated = $saved
    mut files = []
    let now = (date now | format date '%s' | into int)
    for item in ($items | where action == unsubscribe) {
        let rows = ($active | where key == $item.key)
        let plugins = ($item.plugins | append ($rows | each {|r| $r.plugin }) | compact | uniq)
        check (($plugins | length) <= 1) $'Conflicting plugins for ($item.name)'
        let fresh = if ($rows | is-empty) { [] } else { aliases $rows }
        print $'(keyword Unsubscribe yellow_bold) ($item.name) [($item.platform) ($item.id)], move ($rows | length) files'
        for u in ($item.urls | append $fresh | uniq) {
            check ($active | where {|x| $x.url == $u and $x.key != $item.key } | is-empty) $'URL shared by different channels: ($u)'
            print $'  ($u)'
            $updated = ($updated | merge {($u): ([($saved | get -o $u | default 0) $now] | math max)})
        }
        $files = ($files | append ($rows | each {|x| $x.file }))
    }
    if ($items | any {|x| $x.action == 'deduplicate' }) {
        let remaining = ($active | where {|x| $x.file not-in $files })
        for g in ($remaining | group-by key | values | where {|g| ($g | length) > 1 }) {
            check (($g | get plugin | compact | uniq | length) <= 1) $'Conflicting plugins for ($g.0.name)'
            check (($g | get prefs | uniq | length) == 1) $'Playback or settings differ for ($g.0.name). Review before merging.'
            let ranked = ($g | each {|x| $x | insert richness ($x.aliases | length) } | sort-by -r richness modified)
            print $'(keyword Keep cyan_bold) ($ranked.0.name) [($ranked.0.id)] ($ranked.0.file), move (($g | length) - 1) extras'
            $files = ($files | append ($ranked | skip 1 | get file))
        }
    }
    for row in $additions {
        for url in $row.urls {
            check ($active | append $additions | where {|r| $r.key != $row.key and $url in (aliases [$r]) } | is-empty) $'Shared subscription URL: ($url)'
        }
    }
    print $'($files | length) files to move, (($updated | columns | length) - ($saved | columns | length)) new removal keys'
    let clear = ($additions | each {|r| $r.urls } | flatten)
    if ($clear | is-not-empty) and ($updated | is-not-empty) {
        $updated = ($updated | transpose url stamp | where {|x| $x.url not-in $clear } | reduce -f {} {|x, acc| $acc | insert $x.url $x.stamp })
    }
    if not $apply { print $'(keyword "Preview only." cyan_bold) Add --apply to commit.'; return }
    if ($files | is-empty) and ($additions | is-empty) and $updated == $saved { return }
    commit-plan $root $active $files $original $updated $additions
}

def dispatch [section: string, action: string, data: any, targets: list = [], apply: bool = false, dry_run: bool = false, export: any = null, previous: any = null] {
    let queue = $section == "queue"
    check (if $queue { $action in [list cancel clear watch run] } else { $section == 'subscriptions' and $action in [duplicates deduplicate unsubscribe] }) 'Use subscriptions duplicates|deduplicate|unsubscribe or queue list|cancel|clear|run'
    check (($action in [unsubscribe cancel]) == ($targets | is-not-empty)) 'Only unsubscribe and cancel accept and require targets'
    check (not ($apply and $dry_run)) 'Choose either --apply or --dry-run'
    check (not $queue or not ($apply or $dry_run)) 'Queue commands do not take --apply or --dry-run'
    let live = (grayjay-live)
    let root = ($data | default $live | path expand --strict)
    let dir = ($root | path join subscriptions)
    let map = ($root | path join subscriptions_removed)
    let pending = (grayjay-pending $root $live)

    # Never hold the writer lock while waiting for exit. Cancellation stays available.
    if $action == 'watch' {
        while ($pending | path exists) {
            if not (desktop-running) {
                exec $env.CURRENT_FILE queue run '--data' $root
            }
            sleep 1sec
        }
        return
    }
    if $queue or ($apply and $action != 'duplicates') {
        if $env.GRAYJAY_MGR_LOCK? != $root {
            mut args = [$section $action --data $root]
            if $apply { $args = ($args | append '--apply') }
            if $export != null { $args = ($args | append [--export $export]) }
            if $previous != null { $args = ($args | append [--previous $previous]) }
            $env.GRAYJAY_MGR_LOCK = $root
            exec flock '-F' $root $env.CURRENT_FILE ...$args '--' ...$targets
        }
        hide-env GRAYJAY_MGR_LOCK
    }
    let waiting = if $queue or $apply { load-queue $pending } else { [] }
    # Queues created before native support always targeted Flatpak.
    if $root == $live and ($waiting | is-not-empty) {
        check ($waiting | all {|item| ($item.root? | default (grayjay-flatpak)) == $root }) 'This queue belongs to another installation. Set GRAYJAY_DATA_DIR to the original directory.'
    }
    if $action == 'list' {
        if ($waiting | is-empty) { print 'Queue is empty.'; return }
        return ($waiting | select action name platform id)
    }
    if $action == 'clear' or $action == 'cancel' {
        mut keep = []
        if $action == 'cancel' {
            let keys = ($targets | each {|q|
                let hits = ($waiting | where {|x| $x.id == $q or $x.name == $q or $q in $x.urls })
                check (($hits | length) == 1) $'Missing or ambiguous queued target ($q). Use the ID from queue list.'
                $hits.0.key
            })
            $keep = ($waiting | where {|x| $x.key not-in $keys })
        }
        save-queue $pending $keep
        print $'(keyword Cancelled yellow_bold) (($waiting | length) - ($keep | length)). ($keep | length) (keyword pending cyan_bold).'
        return
    }
    if $action == 'run' and ($waiting | is-empty) {
        save-queue $pending []
        return
    }
    check (($dir | path type) == 'dir' and ($map | path type) == 'file') 'Expected a local subscription directory and removal file'
    let active = (scan $dir)
    if $action == 'duplicates' {
        return ($active | group-by key | values | where {|g| ($g | length) > 1 } | each {|g| {name: $g.0.name, platform: $g.0.platform, id: $g.0.id, copies: ($g | length)} })
    }
    let incoming = if $action == 'unsubscribe' {
        let catalog = ($active | append ([$export $previous] | compact | each {|p| from-export $p } | flatten))
        requests $targets $catalog
    } else if $action == 'deduplicate' {
        [{action: deduplicate, key: deduplicate, id: deduplicate, name: 'Deduplicate subscriptions', platform: all, urls: [], plugins: []}]
    } else { [] }
    let items = (combine ($waiting | append $incoming))
    if not ($apply or $queue) { batch $root $active $items false; return }
    if (desktop-running) {
        if $action == 'run' { print 'Desktop is still running. Queue retained.'; return }
        save-queue $pending ($items | upsert root $root)
        print $'(keyword Queued green_bold) ($incoming | get name | str join ", "). ($items | length) (keyword pending cyan_bold).'
        if $root != $live { print 'Alternate data requires a separate queue watch command.' }
        return
    }
    batch $root $active $items true
    if ($waiting | is-not-empty) { save-queue $pending [] }
}

# Manage Grayjay Desktop subscriptions, pending changes and archived history.
#
# Subscription changes are previews until you add --apply. If Desktop is open,
# requests run together with one backup when it closes. You can close the
# terminal after queuing. If Desktop is closed, changes apply immediately.
@example "Preview removing two channels" { grayjay-mgr subscriptions unsubscribe "Channel A" "Channel B" }
@example "Queue or apply an unsubscribe" { grayjay-mgr subscriptions unsubscribe "Channel A" --apply }
@example "Check pending changes" { grayjay-mgr queue list }
def main [] { help ($env.CURRENT_FILE | path basename) }

# Show help for a section or command.
@example "Show unsubscribe options" { grayjay-mgr help subscriptions unsubscribe }
def "main help" [...command: string] {
    help ($env.CURRENT_FILE | path basename) ...$command
}

# Inspect subscriptions, remove duplicates or unsubscribe.
#
# Add --apply to save changes. While Desktop is running, the queue holds
# requests until it closes. Use queue list to see pending requests.
@example "Inspect duplicate subscriptions" { grayjay-mgr subscriptions duplicates }
@example "Preview removing two channels" { grayjay-mgr subscriptions unsubscribe "Channel A" "Channel B" }
@example "Apply duplicate cleanup or queue it for later" { grayjay-mgr subscriptions deduplicate --apply }
def "main subscriptions" [] { help ($env.CURRENT_FILE | path basename) subscriptions }

# List duplicate channels and their stable IDs.
def "main subscriptions duplicates" [
    --data: path # Alternate Grayjay data directory
] { dispatch subscriptions duplicates $data }

# Keep one record per channel and back up extra copies.
#
# Cleanup stops if playback counts or subscription settings disagree.
@example "Preview changes" { grayjay-mgr subscriptions deduplicate }
@example "Apply now or queue until Desktop closes" { grayjay-mgr subscriptions deduplicate --apply }
def "main subscriptions deduplicate" [
    --apply # Apply now or queue until Desktop closes
    --dry-run # Preview changes without queuing (default)
    --data: path # Alternate data directory with a separate queue
] { dispatch subscriptions deduplicate $data [] $apply $dry_run }

# Remove all copies of each target and record its removal for sync.
#
# Names ignore case. Quote names with spaces. IDs and URLs must match exactly.
# Missing or ambiguous targets are skipped with a warning. If none resolve, the command fails.
# Android exports must be extracted folders containing cache_channels and stores/Subscriptions.
@example "Preview two unsubscribes" { grayjay-mgr subscriptions unsubscribe "Channel A" "Channel B" }
@example "Apply now or add to the persistent queue" { grayjay-mgr subscriptions unsubscribe "Channel A" --apply }
@example "Look up a channel from an older Android export" { grayjay-mgr subscriptions unsubscribe "Channel A" --previous ./backup }
def "main subscriptions unsubscribe" [
    target: string # Full channel name (case-insensitive), stable ID or primary URL
    ...others: string # Additional channels to remove in the same batch
    --apply # Apply now or queue until Desktop closes
    --dry-run # Preview changes without queuing (default)
    --export: path # Include channel URLs from an extracted Android export
    --previous: path # Look up channels missing from the newer export
    --data: path # Alternate data directory with a separate queue
] { dispatch subscriptions unsubscribe $data ([$target] | append $others) $apply $dry_run $export $previous }

# Write a private, portable snapshot of active subscriptions.
def "main subscriptions export" [
    output: path # New file to transfer to another machine
    --pause # Temporarily suspend Grayjay while exporting the live profile
    --data: path # Desktop profile or a full backup's Grayjay directory
] {
    let root = ($data | default (grayjay-live) | path expand --strict)
    if $pause {
        check ($root == (grayjay-live | path expand --strict)) 'Pause is only available for the live profile'
        let helper = ($env.CURRENT_FILE | path dirname | path join pause.py)
        exec flock -F $root python3 -I $helper $env.CURRENT_FILE subscriptions export --data $root -- $output
    }
    let dir = ($root | path join subscriptions)
    let before = (scan $dir)
    # Preserve the original JSON bytes and newest-first order for duplicate records.
    let records = ($before | sort-by -r modified | each {|row|
        let raw = (open --raw ($dir | path join $row.file))
        check (($raw | hash sha256) == $row.hash) 'Subscriptions changed during export. Retry.'
        $raw
    })
    check ((scan $dir) == $before) 'Subscriptions changed during export. Retry.'
    let tmp = (mktemp -p ($output | path dirname | path expand) '.crowkeep-export-XXXXXXXX')
    try {
        {format: 'crowkeep-subscriptions-v1', records: $records} | to json -r | save -f --raw $tmp
        ^ln -T -- $tmp $output
    } catch {|err|
        rm -- $tmp
        error make {msg: $err.msg}
    }
    rm -- $tmp
    print $'Exported ($records | length) subscription records to ($output)'
}

def read-snapshot [source: path] {
    let snapshot = (open --raw $source | from json)
    check ($snapshot.format? == 'crowkeep-subscriptions-v1' and ($snapshot.records? | describe) =~ '^list') 'Expected a Crowkeep subscriptions export'
    $snapshot.records | enumerate | each {|entry|
        let row = (subscription-row $entry.item '' (0 - $entry.index))
        $row | insert raw $entry.item
    }
}

# Compare subscription membership with a Desktop snapshot or cleanup backup.
# Use --apply to select changes interactively, or supply codes for scripted use.
def "main subscriptions diff" [
    backup: path # Subscriptions export, full backup, Desktop profile, subscriptions folder or cleanup backup
    ...codes: string # Change codes from the preview
    --apply # Open a checklist or commit the supplied change codes
    --data: path # Alternate Desktop profile
] {
    let live = (grayjay-live)
    let root = ($data | default $live | path expand --strict)
    let base = ($backup | path expand --strict)
    let interactive = $apply and ($codes | is-empty)
    if $interactive {
        check ((is-terminal --stdin) and (is-terminal --stdout)) 'Specify change codes from the preview or run --apply in a terminal'
    } else if $apply {
        if $env.GRAYJAY_MGR_LOCK? != $root {
            $env.GRAYJAY_MGR_LOCK = $root
            exec flock '-F' $root $env.CURRENT_FILE subscriptions diff --apply --data $root -- $base ...$codes
        }
        closed
        check (load-queue (grayjay-pending $root $live) | is-empty) 'Resolve pending changes first'
    }
    let portable = (($base | path type) == "file")
    let partial = not $portable and (($base | path join moved) | path type) == 'dir'
    let source = if $portable { $base } else if $partial {
        $base | path join moved
    } else if ($base | path basename) == 'subscriptions' {
        $base
    } else if (($base | path join Grayjay subscriptions) | path type) == 'dir' {
        $base | path join Grayjay subscriptions
    } else { $base | path join subscriptions }
    let active = (scan ($root | path join subscriptions))
    check ($portable or ($source | path type) == "dir") "Expected a subscriptions export or backup directory"
    let saved = if $portable { read-snapshot $source } else { scan $source }
    let changes = ([{action: restore, rows: $saved, other: $active} {action: remove, rows: $active, other: $saved}] | each {|side|
        if $partial and $side.action == 'remove' { return [] }
        $side.rows | group-by key | values | each {|rows|
            let row = $rows.0
            let matches = ($side.other | where key == $row.key)
            check (($rows | append $matches | get plugin | compact | uniq | length) <= 1) $'Conflicting plugins for ($row.name)'
            if ($matches | is-empty) {
                let code = ($side.action + '-' + ($rows | get hash | sort | to json -r | hash sha256 | str substring 0..<12))
                {code: $code, action: $side.action, rows: $rows}
            }
        }
    } | flatten)
    if $interactive and ($changes | is-not-empty) {
        let options = ($changes | each {|change|
            let row = $change.rows.0
            let action = if $change.action == 'restore' { '+ Restore' } else { '- Remove' }
            let label = ($'($action)  ($row.name)  [($row.platform) ($row.id) ($row.plugin)]' | ansi strip | str replace -ar '[[:cntrl:]]' ' ')
            {code: $change.code, label: $label}
        })
        let selected = ($options | input list --multi --display label 'Subscriptions  ↑↓ Move   Space Toggle   Enter Review   Esc Cancel')
        if ($selected | is-empty) { print 'No changes applied.'; return }
        for item in $selected { print $item.label }
        if (input 'Apply these changes? [y/N] ' | str trim | str lowercase) not-in [y yes] {
            print 'No changes applied.'
            return
        }
        # Recompute the diff under the writer lock after the user has confirmed.
        exec $env.CURRENT_FILE subscriptions diff --apply --data $root -- $base ...($selected | get code)
    }
    for code in $codes {
        check (($changes | where code == $code | length) == 1) $'Unknown or stale change: ($code). Preview again.'
    }
    mut additions = []
    mut removals = []
    for change in $changes {
        if ($codes | is-not-empty) and $change.code not-in $codes { continue }
        let rows = $change.rows
        let row = $rows.0
        let restore = $change.action == 'restore'
        let color = if $restore { 'green_bold' } else { 'yellow_bold' }
        print $'(keyword $change.code $color)  ($row.name) [($row.platform) ($row.id) ($row.plugin)]'
        if not $apply { continue }
        if $restore {
            check (($rows | get prefs | uniq | length) == 1) $'Conflicting backup settings for ($row.name)'
            let best = ($rows | sort-by -r modified | first)
            $additions = ($additions | append ($best | insert source ($source | path join $best.file) | update file (random uuid) | insert urls (aliases $rows)))
        } else {
            $removals = ($removals | append {action: unsubscribe, key: $row.key, name: $row.name, platform: $row.platform, id: $row.id, plugins: [], urls: []})
        }
    }
    if ($changes | is-empty) { print 'No subscription changes.'; return }
    if $apply { batch $root $active $removals true $additions }
}

# Inspect or cancel pending changes.
#
# The default queue survives reboots and runs automatically when Desktop exits.
# Cancellation takes effect immediately. Alternate data directories require
# a separate watcher or a manual queue run.
@example "List pending requests" { grayjay-mgr queue list }
@example "Cancel an unsubscribe" { grayjay-mgr queue cancel "Channel A" }
@example "Cancel duplicate cleanup" { grayjay-mgr queue cancel deduplicate }
def "main queue" [] { help ($env.CURRENT_FILE | path basename) queue }

# Show pending requests and channel IDs.
def "main queue list" [
    --data: path # Alternate Grayjay data directory
] { dispatch queue list $data }

# Cancel specific requests by name, ID or URL.
@example "Cancel duplicate cleanup" { grayjay-mgr queue cancel deduplicate }
@example "Keep two channels" { grayjay-mgr queue cancel "Channel A" "Channel B" }
def "main queue cancel" [
    target: string # Channel name, ID, URL or deduplicate
    ...others: string # Additional requests to cancel
    --data: path # Alternate Grayjay data directory
] { dispatch queue cancel $data ([$target] | append $others) }

# Cancel all pending requests immediately.
def "main queue clear" [
    --data: path # Alternate Grayjay data directory
] { dispatch queue clear $data }

# Apply pending requests now if Desktop is closed.
def "main queue run" [
    --data: path # Alternate Grayjay data directory
] { dispatch queue run $data }

# Wait for Desktop to close and apply the queue.
@example "Watch a separate data directory" { grayjay-mgr queue watch --data ./Grayjay }
def "main queue watch" [
    --data: path # Alternate Grayjay data directory
] { dispatch queue watch $data }

# Browse collected history without changing the archive.
@example "Show saved observations" { grayjay-mgr history view }
@example "Find a title or author" { grayjay-mgr history search "linux" }
def "main history" [] { help ($env.CURRENT_FILE | path basename) history }

def read-history [archive: any, query: any, json: bool] {
    let state = if ($env.XDG_STATE_HOME? | is-not-empty) {
        $env.XDG_STATE_HOME
    } else { $env.HOME | path join .local state }
    let file = ($archive | default ($state | path join grayjay-history grayjay-history.sqlite) | path expand)
    let hint = $"Run `nu collector.nu init --archive ($file)` or use grayjay-history-collector init with the same path."
    check (($file | path type) == 'file') $"Archive ($file) does not exist. ($hint)"
    let db = open $file
    let columns = ($db | query db 'PRAGMA table_info(history_observation_summary)' | get -o name | default [])
    check ('author_name' in $columns) $"Archive ($file) is missing history_observation_summary or needs migration. ($hint)"
    let sql = 'SELECT id, source, source_history_id, observed_at, url, grayjay_datetime, position, name, author_name FROM history_observation_summary'
    let rows = if $query == null {
        $db | query db ($sql + ' ORDER BY id')
    } else {
        let filter = " WHERE instr(lower(COALESCE(name, '')), lower(?)) > 0 OR instr(lower(COALESCE(author_name, '')), lower(?)) > 0"
        $db | query db ($sql + $filter + ' ORDER BY id') -p [$query $query]
    }
    if $json { $rows | to json --raw } else { $rows }
}

# List saved observations in insertion order.
@example "Read a separate archive" { grayjay-mgr history view --archive ./history.sqlite }
def "main history view" [
    --archive: path # SQLite archive under the XDG state directory by default
    --json # Print JSON for use in pipelines
] {
    read-history $archive null $json
}

# Find a literal substring in archived titles or author names, ignoring ASCII case.
@example "Search for a phrase" { grayjay-mgr history search "new way to build a PC" }
def "main history search" [
    query: string # Title or author text. Quote phrases containing spaces.
    --archive: path # SQLite archive under the XDG state directory by default
    --json # Print JSON for use in pipelines
] {
    check ($query | is-not-empty) 'Search text cannot be empty.'
    read-history $archive $query $json
}

# Never follow links or include nested caches, downloads or local environment files.
def backup-copy [src: path, dest: path] {
    let kind = ($src | path type)
    if $kind == 'file' {
        cp -- $src $dest
    } else if $kind == 'dir' {
        mkdir $dest
        for entry in (ls -a $src) {
            let name = ($entry.name | path basename)
            if $name =~ '(?i)^(?:\.env(?:\..*)?|.*cache.*|download.*|temp_files|tmp|logs?|.*\.log)$' { continue }
            if $entry.type in [dir file] {
                backup-copy $entry.name ($dest | path join $name)
            }
        }
    }
}

def backup-db [src: path, dest: path] {
    # Use a fixed relative destination so user paths never enter sqlite shell commands.
    cd ($dest | path dirname)
    ^sqlite3 -init /dev/null -batch -bail -readonly $src '.timeout 5000' '.backup snapshot.sqlite'
    check ((^sqlite3 -init /dev/null -batch -readonly snapshot.sqlite 'PRAGMA quick_check') == 'ok') 'SQLite backup failed verification'
    mv snapshot.sqlite $dest
}

# Compare local calendar dates without losing a day at DST boundaries.
def prune-daily [parent: path, root: path, today: string] {
    let cutoff = ((($today + 'T00:00:00Z') | into datetime) - 6day | format date '%Y-%m-%d')
    for item in (ls $parent | where type == dir) {
        let name = ($item.name | path basename)
        if $name !~ '^grayjay-daily-[0-9]{4}-[0-9]{2}-[0-9]{2}$' { continue }
        let day = ($name | str substring 14..)
        if $day >= $cutoff { continue }
        let marker = ($item.name | path join .crowkeep-daily)
        if ($marker | path type) != 'file' { continue }
        if (open --raw $marker) == ($root + "|" + $day) {
            rm -r -- $item.name
        }
    }
}

# Back up Grayjay Desktop to a new private directory. Close Desktop first.
#
# Includes sensitive pairing and plugin data. Keep the backup private.
# Downloads, caches, logs, temporary files and symbolic links are excluded.
@example "Install the daily user timer" { grayjay-mgr backup install --enable }
@example "Preview the selected data" { grayjay-mgr backup --dry-run }
@example "Include the separate Crowkeep history archive" { grayjay-mgr backup --output ~/Backups --include-crowkeep-history }
def "main backup" [
    --data: path # Grayjay Desktop data directory
    --output: path # Parent directory for the backup (default $XDG_DATA_HOME/crowkeep/backups, falling back to ~/.local/share/crowkeep/backups)
    --include-crowkeep-history # Add the separate Crowkeep archive. Grayjay history is already in database.db.
    --daily # Wait for Desktop to close and retain seven calendar days of scheduled backups
    --dry-run # List selected entries without writing or requiring Desktop to close
] {
    let live = (grayjay-live)
    let root = ($data | default $live | path expand --strict)
    let xdg = ($env.XDG_DATA_HOME? | default "")
    let base = if ($xdg | str starts-with '/') { $xdg } else { $env.HOME | path join .local share }
    let parent = ($output | default ($base | path join crowkeep backups) | path expand)
    check ($parent != $root and not ($parent | str starts-with ($root + '/'))) 'Choose an output directory outside Grayjay data.'
    let selected = [
        database.db settings.json uiPersistence custom_images enabledClients plugins plugin_scripts
        subscriptions subscriptions_others subscriptions_removed subscription_groups sub_exchange_key
        playlists playlist_removed watchLater watchLaterAdds watchLaterOrder watchLaterRemovals watchLaterReorderTime
        id kr authorizedDevices pinnedDevices rememberedNameStorage lastAddressStorage syncKeyPair syncSessionData
    ] | where {|name| (($root | path join $name) | path type) in [file dir] }
    check ($selected | is-not-empty) 'No recognized Grayjay data found.'
    let state = if ($env.XDG_STATE_HOME? | is-not-empty) { $env.XDG_STATE_HOME } else { $env.HOME | path join .local state }
    let archive = ($state | path join grayjay-history grayjay-history.sqlite)
    if $include_crowkeep_history { check (($archive | path type) == 'file') 'Default Crowkeep history archive not found.' }
    if $dry_run {
        print $"Source: ($root)\nDestination parent: ($parent)"
        for name in $selected { print $name }
        if $include_crowkeep_history { print $archive }
        return
    }
    if $env.GRAYJAY_MGR_LOCK? != $root {
        # Wait outside the subscription lock.
        if $daily { while (desktop-running) { sleep 30sec } }
        mut args = [backup --data $root --output $parent]
        if $daily { $args = ($args | append '--daily') }
        if $include_crowkeep_history { $args = ($args | append '--include-crowkeep-history') }
        $env.GRAYJAY_MGR_LOCK = $root
        exec flock '-F' $root $env.CURRENT_FILE ...$args
    }
    check (not (desktop-running)) 'Close Grayjay Desktop before backing up.'
    mkdir $parent
    let today = (date now | format date '%Y-%m-%d')
    let daily_dir = ($parent | path join ('grayjay-daily-' + $today))
    if $daily and ($daily_dir | path exists) {
        check (($daily_dir | path type) == 'dir' and (open --raw ($daily_dir | path join .crowkeep-daily)) == ($root + "|" + $today)) 'Daily backup destination belongs to another source or is incomplete.'
        prune-daily $parent $root $today
        return
    }
    let stamp = (date now | format date '%Y%m%d-%H%M%S')
    let stage = (mktemp -d -p $parent $'.grayjay-($stamp)-XXXXXXXX')
    let final = if $daily { $daily_dir } else { $parent | path join ($stage | path basename | str substring 1..) }
    try {
        let dest = ($stage | path join Grayjay)
        mkdir $dest
        for name in $selected {
            let src = ($root | path join $name)
            let target = ($dest | path join $name)
            if $name == 'database.db' { backup-db $src $target } else { backup-copy $src $target }
        }
        if $include_crowkeep_history { backup-db $archive ($stage | path join grayjay-history.sqlite) }
        check (not (desktop-running)) 'Desktop reopened during backup. Close it and retry.'
        if $daily { ($root + "|" + $today) | save --raw ($stage | path join .crowkeep-daily) }
        ^mv -T --no-clobber -- $stage $final
        check (not ($stage | path exists)) 'Backup destination already exists.'
        if $daily { prune-daily $parent $root $today }
        print $"Backup: ($final)"
    } catch {|err|
        if ($stage | path exists) { rm -rf $stage }
        error make {msg: $err.msg}
    }
}

def unit-argument [value: string] {
    check ($value !~ '[\r\n]') 'Invalid newline in executable path.'
    let escaped = ($value | str replace -a '\' '\\' | str replace -a '"' '\"' | str replace -a '%' '%%' | str replace -a '$' '$$')
    '"' + $escaped + '"'
}

# Install the daily systemd user timer. Add --enable to load and start it.
@example "Install and enable daily backups" { grayjay-mgr backup install --enable }
def "main backup install" [
    --include-crowkeep-history # Add the separate Crowkeep archive. Grayjay history is already in database.db.
    --enable # Reload user units and enable the timer immediately
] {
    let config = ($env.XDG_CONFIG_HOME? | default '')
    let base = if ($config | str starts-with '/') { $config } else { $env.HOME | path join .config }
    let units = ($base | path join systemd user)
    let script = ($env.CURRENT_FILE | path expand)
    let wrapper = ($script | path dirname | path dirname | path join bin grayjay-mgr)
    let command = if ($script | path basename) == 'grayjay-mgr' and ($wrapper | path exists) {
        unit-argument $wrapper
    } else {
        [(unit-argument $nu.current-exe) '--no-config-file' (unit-argument $script)] | str join ' '
    }
    let extra = if $include_crowkeep_history { ' --include-crowkeep-history' } else { '' }
    let service = $"[Unit]
Description=Back up Grayjay Desktop after it closes

[Service]
Type=oneshot
TimeoutStartSec=infinity
UMask=0077
ExecStart=($command) backup --daily($extra)
"
    let timer = '[Unit]
Description=Back up Grayjay Desktop daily

[Timer]
OnCalendar=daily
Persistent=true

[Install]
WantedBy=timers.target
'
    mkdir $units
    for name in [grayjay-backup.service grayjay-backup.timer] {
        check ((($units | path join $name) | path type) in [null file]) 'Refusing to replace a linked or non-file unit.'
    }
    $service | save --raw -f ($units | path join grayjay-backup.service)
    $timer | save --raw -f ($units | path join grayjay-backup.timer)
    print $"Installed grayjay-backup.service and grayjay-backup.timer in ($units)"
    if $enable {
        ^systemctl --user daemon-reload
        ^systemctl --user enable --now grayjay-backup.timer
    } else {
        print 'To activate, run systemctl --user daemon-reload and then systemctl --user enable --now grayjay-backup.timer'
    }
}
