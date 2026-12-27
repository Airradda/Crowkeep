use std/assert
source grayjay-mgr-completions.nu
assert ('grayjay-mgr subscriptions unsubscribe' in ('grayjay-mgr subscriptions un' | commandline complete))
assert ('grayjay-mgr queue cancel' in ('grayjay-mgr queue ca' | commandline complete))
assert ('--apply' in ('grayjay-mgr subscriptions unsubscribe --a' | commandline complete))
assert ('--apply' not-in ('grayjay-mgr queue cancel --' | commandline complete))
let dir = (mktemp -d)
mkdir ($dir | path join subscriptions) ($dir | path join .grayjay-mgr)
for row in [[YouTube abc 'Same Name'] ['Apple Podcasts' '123' 'same name'] ['Apple Podcasts' '123' 'same name'] [YouTube def 'One & Only']] {
    {Channel: {Name: $row.2, ID: {Platform: $row.0, Value: $row.1}, Url: ('https://example.org/' + $row.1)}} | to json | save --raw ($dir | path join subscriptions (random uuid))
}
let prefix = $'grayjay-mgr subscriptions unsubscribe --data ($dir) '
let hits = (($prefix + 'SaMe') | commandline complete -d)
assert equal ($hits | get value | sort) ['123' abc]
assert ($hits | any {|c| $c.description =~ 'YouTube'})
assert equal (($prefix + '12') | commandline complete) ['123']
assert equal (($prefix + 'abc "one') | commandline complete) ['"One & Only"']
let pending = $'grayjay-mgr queue cancel --data ($dir) '
assert equal ($pending | commandline complete) []
[{key: deduplicate, name: 'Deduplicate subscriptions', platform: all, id: deduplicate}] | to json | save ($dir | path join .grayjay-mgr pending.json)
assert equal (($pending + 'ded') | commandline complete) [deduplicate]
print 'Completion tests passed'
assert ('grayjay-mgr history search' in ('grayjay-mgr history se' | commandline complete))
assert ('--archive' in ('grayjay-mgr history view --a' | commandline complete))
assert ('--include-crowkeep-history' in ('grayjay-mgr backup --i' | commandline complete))
assert ('grayjay-mgr backup install' in ('grayjay-mgr backup ins' | commandline complete))
