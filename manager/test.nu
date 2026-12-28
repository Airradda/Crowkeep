use std/assert
let tool = $env.GRAYJAY_MGR
let guide = (^$tool | complete)
assert equal $guide.exit_code 0
assert equal $guide (^$tool --help | complete)
assert equal $guide (^$tool -h | complete)
assert ($guide.stdout =~ 'subscriptions unsubscribe' and $guide.stdout =~ 'queue cancel')
assert equal (^$tool queue) (^$tool queue --help)
assert equal (^$tool subscriptions) (^$tool subscriptions -h)
assert ($guide.stdout =~ 'Subcommands:' and $guide.stdout =~ 'Examples:')
let unsub = (^$tool subscriptions unsubscribe --help)
assert equal $unsub (^$tool help subscriptions unsubscribe)
assert ($unsub =~ 'Parameters:' and $unsub =~ '--previous' and $unsub =~ '--apply')
assert ((^$tool queue list --help) !~ '--apply')
assert ((^$tool subscriptions unsubscribe --apply | complete).exit_code != 0)
assert ((^$tool subscriptions deduplicate --aply | complete).exit_code != 0)
let temp = (mktemp -d)
let root = ($temp | path join Grayjay)
let dir = ($root | path join subscriptions)
let map = ($root | path join subscriptions_removed)
mkdir $dir
for pair in [[flatpak 0] [pgrep 1]] {
    let path = ($temp | path join $pair.0)
    $"#!/bin/sh\nexit ($pair.1)\n" | save $path
    chmod 700 $path
}
$env.PATH = ([$temp] | append $env.PATH)
let url = 'https://podcasts.apple.com/us/podcast/123'
let slug = 'https://podcasts.apple.com/us/podcast/test/id123'
let normal = {Name: Test, ID: {Platform: 'Apple Podcasts', Value: '123', PluginID: a}, Url: $url, UrlAlternatives: [$url $slug]}
let other = {Name: Test, ID: {Platform: YouTube, Value: abc, PluginID: b}, Url: 'https://www.youtube.com/channel/abc'}
for c in [$normal ($normal | update Url $slug | update UrlAlternatives [] | update ID.PluginID null) $other] {
    {Channel: $c} | to json | save --raw ($dir | path join (random uuid))
}
'{"existing":123}' | save --raw $map
let orig = (open --raw $map)
let common = [--data $root]
let bad = (^$tool subscriptions unsubscribe tEsT ...$common --apply | complete)
assert ($bad.exit_code != 0 and $bad.stderr =~ 'ambiguous')
assert ($bad.stderr =~ 'YouTube.*abc' and $bad.stderr =~ 'Apple Podcasts.*123')
assert equal ($bad.stderr | lines | where {|s| $s =~ 'Apple Podcasts' } | length) 1
let missing = (^$tool subscriptions unsubscribe Missing ...$common | complete)
assert ($missing.exit_code != 0 and $missing.stderr =~ 'No subscription matches' and $missing.stderr !~ 'ambiguous')
let preview = (^$tool subscriptions unsubscribe abc Missing Test 123 ...$common | complete)
assert equal $preview.exit_code 0 $preview.stderr
assert ($preview.stderr =~ 'Missing' and $preview.stderr =~ 'ambiguous')
assert equal ($preview.stdout | lines | where {|line| $line =~ 'Unsubscribe Test'} | length) 2
^$tool subscriptions deduplicate ...$common
assert equal (ls $dir | length) 3
^$tool subscriptions deduplicate ...$common --apply
assert equal (ls $dir | length) 2
assert equal (open --raw $map) $orig
^$tool subscriptions deduplicate ...$common --apply
let applied = (^$tool subscriptions unsubscribe Missing Test '123' ...$common --apply | complete)
assert equal $applied.exit_code 0 $applied.stderr
assert ($applied.stderr =~ 'Missing' and $applied.stderr =~ 'ambiguous')
assert equal (ls $dir | length) 1
assert equal (open --raw (ls $dir | first | get name) | from json | get Channel) $other
for invalid in ['ABC' 'https://www.youtube.com/channel/ABC' 'Tes'] {
    assert ((^$tool subscriptions unsubscribe $invalid ...$common | complete).exit_code != 0)
}
assert ((^$tool subscriptions unsubscribe test ...$common) =~ 'Unsubscribe Test')
let updated = (open --raw $map | from json)
assert equal $updated.existing 123
assert equal ($updated | get $url) ($updated | get $slug)
assert equal (glob ($temp | path join 'Grayjay-subscriptions-backup-*/moved/*') | length) 2
print 'Passed'

let sandbox = (mktemp -d -p $temp)
let diffroot = ($sandbox | path join diffroot)
cp -r $root $diffroot
let snapshot = ($temp | path join snapshot Grayjay subscriptions)
mkdir $snapshot
{Channel: $normal} | to json | save ($snapshot | path join (random uuid))
let diff = [subscriptions diff ($temp | path join snapshot) --data $diffroot]
let changes = (^$tool ...$diff | lines)
let portable = ($sandbox | path join subscriptions.json)
^$tool subscriptions export $portable --data ($snapshot | path dirname)
assert ((^$tool subscriptions export $portable --data $diffroot | complete).exit_code != 0)
let portable_diff = [subscriptions diff $portable --data $diffroot]
assert equal (^$tool ...$portable_diff | lines) $changes
assert equal ($changes | length) 2
let restore = ($changes.0 | split row ' ' | first)
let remove = ($changes.1 | split row ' ' | first)
assert ($restore =~ '^restore-' and $remove =~ '^remove-')
assert ((^$tool ...$diff --apply | complete).exit_code != 0)
assert ((^$tool ...$diff $restore invalid --apply | complete).exit_code != 0)
assert equal (ls ($diffroot | path join subscriptions) | length) 1
^$tool ...$portable_diff $restore --apply
assert equal (ls ($diffroot | path join subscriptions) | length) 2
assert equal (open --raw ($diffroot | path join subscriptions_removed) | from json) {existing: 123}
assert ((^$tool ...$diff $restore --apply | complete).exit_code != 0)
^$tool ...$diff $remove --apply
assert equal (ls ($diffroot | path join subscriptions) | length) 1
assert ((^$tool ...$diff) =~ 'No subscription changes')
let cleanup = (glob ($sandbox | path join 'Grayjay-subscriptions-backup-*/moved/*') | where {|f| (open --raw $f | from json).Channel.ID.Value == 'abc' } | first | path dirname | path dirname)
let partial = (^$tool subscriptions diff $cleanup --data $diffroot)
assert ($partial =~ 'restore-' and $partial !~ 'remove-')
# Exercise both process detectors and changes written by Desktop during shutdown.
$env.GRAYJAY_TEST = $temp
let state = ($temp | path join state)
let observed = ($temp | path join observed)
'#!/bin/sh
case "$(cat "$GRAYJAY_TEST/state")" in
    flatpak) echo app.grayjay.Grayjay ;;
    error) exit 2 ;;
esac
' | save -f ($temp | path join flatpak)
'#!/bin/sh
state=$(cat "$GRAYJAY_TEST/state")
echo "$state" >> "$GRAYJAY_TEST/observed"
[ "$state" = process ]
' | save -f ($temp | path join pgrep)
'error' | save --raw $state
let error = (^$tool subscriptions unsubscribe abc ...$common --apply | complete)
assert ($error.exit_code != 0 and $error.stderr =~ 'Could not check')
'flatpak' | save --raw -f $state
^$tool subscriptions unsubscribe abc ...$common --dry-run
assert equal (ls $dir | length) 1
let pending = ($root | path join .grayjay-mgr pending.json)
assert not ($pending | path exists)
let new = ($other | update Name 'Second channel' | update ID.Value def | update Url 'https://www.youtube.com/channel/def')
let newfile = ($dir | path join (random uuid))
{Channel: $new} | to json | save --raw $newfile
^$tool subscriptions unsubscribe abc ...$common --apply
^$tool queue list ...$common
^$tool queue cancel Test ...$common
assert not ($pending | path exists)
let queued = (^$tool subscriptions unsubscribe 'sECOND CHANNEL' Missing ...$common --apply | complete)
assert equal $queued.exit_code 0 $queued.stderr
assert ($queued.stderr =~ 'Missing')
assert equal $queued.stdout ($queued.stdout | ansi strip)
assert equal $queued.stderr ($queued.stderr | ansi strip)
let before = (open --raw $pending)
assert ((^$tool subscriptions unsubscribe Missing ...$common --apply | complete).exit_code != 0)
assert equal (open --raw $pending) $before
assert equal (open $pending | first | get name) 'Second channel'
^$tool queue clear ...$common
assert not ($pending | path exists)
# Independent processes must return while the desktop is still active.
let results = ([abc 'second CHANNEL' TEST] | par-each --threads 3 {|item|
    ^$tool subscriptions unsubscribe $item ...$common --apply | complete
})
for result in $results { assert equal $result.exit_code 0 $result.stderr }
assert equal (open $pending | length) 2
^$tool subscriptions deduplicate ...$common --apply
^$tool subscriptions deduplicate ...$common --apply
assert equal (open $pending | length) 3
^$tool queue list ...$common
assert equal (ls $dir | length) 2
assert equal (open --raw $map | from json) $updated
assert equal (^flock -n $root true | complete).exit_code 0
# Simulate the user session starting later, with only the process visible.
'process' | save --raw -f $state
let results = ([watch simulate] | par-each --threads 2 {|item|
    if $item == 'watch' {
        ^$tool queue watch ...$common | complete
    } else {
        for i in 1..80 {
            if 'process' in (open --raw $observed | lines) { break }
            sleep 50ms
        }
        assert ('process' in (open --raw $observed | lines))
        assert equal (^flock -n $root true | complete).exit_code 0
        {Channel: ($new | update Name 'Renamed')} | to json | save --raw -f $newfile
        for c in [$normal ($normal | update Url $slug)] {
            {Channel: $c} | to json | save --raw ($dir | path join (random uuid))
        }
        ($updated | insert late 42) | to json | save --raw -f $map
        'closed' | save --raw -f $state
    }
})
assert equal $results.0.exit_code 0 $results.0.stderr
let final = (open --raw $map | from json)
assert equal $final.late 42
assert equal (ls $dir | length) 1
assert (($final | get $other.Url) > 0)
assert equal ($final | get $other.Url) ($final | get $new.Url)
assert equal (glob ($temp | path join 'Grayjay-subscriptions-backup-*/manifest.json') | length) 3
assert not ($pending | path exists)
assert equal (^flock -n $root true | complete).exit_code 0
print 'Persistent queue tests passed'

# Native data and state can both be outside HOME.
$env.HOME = ($temp | path join 'different home')
$env.XDG_DATA_HOME = ($temp | path join 'other data')
$env.XDG_STATE_HOME = ($temp | path join 'other state')
let native = ($env.XDG_DATA_HOME | path join Grayjay)
mkdir ($native | path join subscriptions) $env.HOME
'{}' | save --raw ($native | path join subscriptions_removed)
let uk = ($normal | update Url 'https://podcasts.apple.com/gb/podcast/test/id123' | update UrlAlternatives [])
{Channel: $uk} | to json | save --raw ($native | path join subscriptions (random uuid))
'process' | save --raw -f $state
^$tool subscriptions unsubscribe 123 --apply
let queue = ($env.XDG_STATE_HOME | path join grayjay-mgr pending.json)
let entry = (open $queue | first)
assert equal $entry.root $native
assert ('https://podcasts.apple.com/gb/podcast/123' in $entry.urls)
assert ($url not-in $entry.urls)
'closed' | save --raw -f $state
let mismatch = (with-env {GRAYJAY_DATA_DIR: $root} { ^$tool queue run | complete })
assert ($mismatch.exit_code != 0 and $mismatch.stderr =~ 'another installation')
assert ($queue | path exists)
^$tool queue run
assert not ($queue | path exists)

assert equal (^$tool history) (^$tool history --help)
assert equal (^$tool history search --help) (^$tool help history search)
let archive = ($env.XDG_STATE_HOME | path join grayjay-history grayjay-history.sqlite)
mkdir ($archive | path dirname)
[[id source source_history_id observed_at url grayjay_datetime position name author_name]; [1 fixture 1 100 "https://example.org/watch" 99 2 "Demo" "Test Author"]] | into sqlite $archive -t history_observation_summary
assert equal (^$tool history view --json | from json | get 0.url) "https://example.org/watch"
assert equal (^$tool history search "test author" --json | from json | get 0.name) "Demo"
assert equal (^$tool history search "%" --json | from json) []

let source = ($temp | path join 'backup source')
let output = ($temp | path join "user's backups")
mkdir ($source | path join subscriptions) ($source | path join plugins cache) ($source | path join downloads)
'keep' | save ($source | path join subscriptions test)
'omit' | save ($source | path join plugins cache blob)
'omit' | save ($source | path join downloads video)
^ln -s ($source | path join downloads) ($source | path join plugins link)
[[id name]; [1 video]] | into sqlite ($source | path join database.db) -t history
let args = [backup --data $source --output $output --include-crowkeep-history]
'process' | save -f --raw $state
let expected = ($env.XDG_DATA_HOME | path join crowkeep backups)
assert ((^$tool backup --data $source --dry-run) | str contains $expected)
let fallback = ($env.HOME | path join .local share crowkeep backups)
for value in [null '' relative] {
    let plan = (with-env {XDG_DATA_HOME: $value} { ^$tool backup --data $source --dry-run })
    assert ($plan | str contains $fallback)
}
assert not ($expected | path exists)
assert not ($fallback | path exists)
let preview = (^$tool ...$args --dry-run | complete)
assert equal $preview.exit_code 0 $preview.stderr
assert ($preview.stdout =~ 'subscriptions' and $preview.stdout !~ 'downloads')
assert ((^$tool ...$args | complete).exit_code != 0)
assert not ($output | path exists)
'closed' | save -f --raw $state
let result = (^$tool ...$args | complete)
assert equal $result.exit_code 0 $result.stderr
let saved = (ls -a $output | first | get name)
let restored = ($saved | path join Grayjay)
assert equal (open --raw ($restored | path join subscriptions test)) 'keep'
assert (ls -a ($restored | path join plugins) | is-empty)
assert not ($restored | path join downloads | path exists)
assert equal (open ($restored | path join database.db) | query db 'select name from history' | get 0.name) video
assert equal (open ($saved | path join grayjay-history.sqlite) | query db 'select name from history_observation_summary' | get 0.name) Demo
assert ((^$tool backup --data $source --output ($source | path join subscriptions) | complete).exit_code != 0)
'broken' | save -f --raw ($source | path join database.db)
assert ((^$tool ...$args | complete).exit_code != 0)
assert equal (ls -a $output | length) 1

# Prune only completed daily snapshots from this installation after success.
let today = (date now | format date '%Y-%m-%d')
let midnight = (($today + 'T00:00:00Z') | into datetime)
for age in [6 7 8 9] {
    let day = ($midnight - ($age * 1day) | format date '%Y-%m-%d')
    let folder = ($output | path join ('grayjay-daily-' + $day))
    mkdir $folder
    if $age != 8 {
        let owner = if $age == 9 { 'another installation' } else { $source }
        ($owner + "|" + $day) | save --raw ($folder | path join .crowkeep-daily)
    }
}
assert ((^$tool ...$args --daily | complete).exit_code != 0)
assert equal (ls -a $output | length) 5
cp -f ($restored | path join database.db) ($source | path join database.db)
for attempt in [1 2] {
    let result = (^$tool ...$args --daily | complete)
    assert equal $result.exit_code 0 $result.stderr
    assert equal (ls -a $output | length) 5
    assert ($saved | path exists)
    for age in [0 6 7 8 9] {
        let day = ($midnight - ($age * 1day) | format date '%Y-%m-%d')
        assert equal ($output | path join ('grayjay-daily-' + $day) | path exists) ($age != 7)
    }
}
$env.XDG_CONFIG_HOME = ($temp | path join 'test config')
^$tool backup install --include-crowkeep-history
let units = ($env.XDG_CONFIG_HOME | path join systemd user)
let timer = (open --raw ($units | path join grayjay-backup.timer))
let service = (open --raw ($units | path join grayjay-backup.service))
assert ($timer =~ 'OnCalendar=daily' and $timer =~ 'Persistent=true')
assert ($service | str contains ($tool + '" backup --daily --include-crowkeep-history'))
assert ($service =~ 'UMask=0077')

let standard = ($temp | path join standard)
^$tool backup --data $source --output $standard
let sandbox = (mktemp -d -p $temp)
let diffroot = ($sandbox | path join diffroot)
cp -r $root $diffroot
let snapshot = (ls $standard | first | get name)
assert equal (open ($snapshot | path join Grayjay database.db) | query db 'select name from history' | get 0.name) video
assert not ($snapshot | path join grayjay-history.sqlite | path exists)
