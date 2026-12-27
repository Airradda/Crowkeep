# Shared by the command and its Nushell completions.
def grayjay-flatpak [] {
    $env.HOME | path join .var app app.grayjay.Grayjay data Grayjay | path expand
}

def grayjay-live [] {
    if ($env.GRAYJAY_DATA_DIR? | is-not-empty) {
        return ($env.GRAYJAY_DATA_DIR | path expand)
    }
    let flatpak = (grayjay-flatpak)
    let candidates = [
        $flatpak
        (if ($env.XDG_DATA_HOME? | is-not-empty) { $env.XDG_DATA_HOME | path join Grayjay })
        ($env.HOME | path join .local share Grayjay)
        ($env.HOME | path join Grayjay)
    ]
    $candidates | compact | where {|p| ($p | path join subscriptions | path type) == 'dir' } | get -o 0 | default $flatpak | path expand
}

def grayjay-pending [root: path, live: path] {
    if $root != $live { return ($root | path join .grayjay-mgr pending.json) }
    let state = if ($env.XDG_STATE_HOME? | is-not-empty) {
        $env.XDG_STATE_HOME
    } else { $env.HOME | path join .local state }
    $state | path join grayjay-mgr pending.json
}
