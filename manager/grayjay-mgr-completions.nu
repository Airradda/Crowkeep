# Nushell 0.117+ autoload file. Leave --help to grayjay-mgr's native help.
source grayjay-paths.nu
def grayjay-option [args: list, flag: string] {
    let pos = ($args | enumerate | where item == $flag | get index)
    if ($pos | is-not-empty) {
        let raw = ($args | get -o (($pos | last) + 1))
        if ($raw | is-not-empty) { return ($raw | str trim -c '"' | str trim -c "'" | str trim -c '`' | path expand) }
    }
}

def grayjay-channels [token: record, place: record] {
    if ($token.text | str starts-with '-') { return [] }
    let args = $place.command
    let live = (grayjay-live)
    let root = (grayjay-option $args '--data' | default $live)
    let needle = ($token.text | str trim -c '"' | str trim -c "'" | str trim -c '`' | str lowercase)
    let cancel = ($args.0 | str ends-with 'queue cancel')
    let channels = if $cancel {
        let pending = (grayjay-pending $root $live)
        try { open --raw $pending | from json } catch { [] }
    } else {
        let dir = ($root | path join subscriptions)
        let local = (try { ls $dir } catch { [] } | where type == file | each {|f|
            try {
                let c = (open --raw $f.name | from json | get Channel)
                {name: $c.Name, platform: $c.ID.Platform, id: $c.ID.Value, plugin: $c.ID.PluginID?, url: $c.Url}
            } catch { null }
        })
        let exports = ([--export --previous] | each {|flag|
            let folder = (grayjay-option $args $flag)
            if $folder != null {
                try {
                    let urls = (open --raw ($folder | path join stores Subscriptions) | from json)
                    open --raw ($folder | path join cache_channels) | from json | where {|c| $c.url in $urls } | each {|c|
                        {name: $c.name, platform: $c.id.platform, id: $c.id.value, plugin: $c.id.pluginId?, url: $c.url}
                    }
                } catch { [] }
            }
        } | flatten)
        $local | append $exports | each {|c|
            let plugin = if $c.platform == 'Apple Podcasts' { null } else { $c.plugin }
            $c | insert key ([$c.platform $plugin $c.id] | to json -r)
        } | uniq-by key
    }
    let matches = ($channels | sort-by -i name platform)
    # Match on the name even when Tab must insert a unique ID instead.
    let choices = ($matches | group-by {|c| $c.name | str lowercase } | values | each {|group|
        $group | where {|c|
            ($c.name | str lowercase | str contains $needle) or ($c.id | str lowercase | str contains $needle)
        } | each {|c|
            let target = if $c.key == 'deduplicate' { 'deduplicate' } else if ($group | length) > 1 {
                if ($group | where id == $c.id | length) > 1 { $c.url? | default $c.urls?.0? } else { $c.id }
            } else { $c.name }
            let value = if $target =~ '^[a-zA-Z0-9_][a-zA-Z0-9_-]*$' { $target } else { $target | to json -r }
            let prefix = ($c.name | str lowercase | str starts-with $needle)
            {value: $value, description: $'($c.platform) | ($c.name)', rank: (if $prefix { 0 } else { 1 })}
        }
    } | flatten | sort-by rank | each {|x| $x | reject rank })
    {options: {filter: false, sort: false}, completions: $choices}
}

# Manage Grayjay Desktop subscriptions.
export extern grayjay-mgr []
export extern "grayjay-mgr help" [...command: string]
# Inspect subscriptions or queue changes.
export extern "grayjay-mgr subscriptions" []
export extern "grayjay-mgr subscriptions export" [output: path, --pause, --data: path]
export extern "grayjay-mgr subscriptions diff" [backup: path, ...codes: string, --apply, --data: path]
# List duplicate channels.
export extern "grayjay-mgr subscriptions duplicates" [--data: directory]
# Keep one copy of each channel.
export extern "grayjay-mgr subscriptions deduplicate" [
    --apply # Queue or apply changes
    --dry-run # Preview changes
    --data: directory
]
# Remove one or more channels.
export extern "grayjay-mgr subscriptions unsubscribe" [
    ...targets: string@grayjay-channels
    --apply # Queue or apply changes
    --dry-run # Preview changes
    --export: directory # Extracted Android export
    --previous: directory # Earlier Android export
    --data: directory
]
# Manage pending requests.
export extern "grayjay-mgr queue" []
# Show pending changes.
export extern "grayjay-mgr queue list" [--data: directory]
# Cancel pending requests.
export extern "grayjay-mgr queue cancel" [...targets: string@grayjay-channels --data: directory]
# Cancel all pending requests.
export extern "grayjay-mgr queue clear" [--data: directory]
# Process the queue if Desktop is closed.
export extern "grayjay-mgr queue run" [--data: directory]
# Wait for exit and process the queue.
export extern "grayjay-mgr queue watch" [--data: directory]
# Browse collected history.
export extern "grayjay-mgr history" []
export extern "grayjay-mgr history view" [--archive: path, --json]
export extern "grayjay-mgr history search" [query: string, --archive: path, --json]
# Back up Grayjay Desktop data.
export extern "grayjay-mgr backup" [--data: directory, --output: directory, --include-crowkeep-history, --daily, --dry-run]
export extern "grayjay-mgr backup install" [--include-crowkeep-history, --enable]
