#!/usr/bin/env bash
# install-linux.sh - installs the Linux host side for the current user: the
# `coder` driver and the .env template, copied out of this checkout. The twin of install-macos.sh, section for section: source,
# install, links, .env, PATH, checks, next. Where the two differ, the comment
# says which Linux fact makes them.
#
#     ~/.local/share/posh-codeWrapper/<version>/
#         bin/coder              the driver (linux/bin/coder)
#         .env.example           the settings template
#         .coder-install.json    where this copy came from
#     ~/.local/bin/coder, killcoder, nukecoder -> <version>/bin/coder
#     ~/.config/coder/.env       your settings - seeded once, never overwritten
#
# NO PowerShell anywhere: the driver is bash, and so is this. Docker Engine,
# bash and openssh-client are the whole prerequisite list.
#
# Nothing is built here: the driver pulls the published image (CODER_IMAGE,
# default docker.io/iflip721/coder) the first time a container is created, and
# `coder pull` updates it. So the install is the driver and the .env template,
# and docs stay behind.
#
# Settings do NOT live in the install folder: every run replaces that folder
# wholesale. The driver reads ~/.config/coder/.env instead, beside its
# state.tsv, and this script seeds it the first time and never again.
#
# Re-running is the upgrade path. The new copy is staged beside the old one and
# swapped in only once it is complete, so a failed run leaves the previous
# install working, and other installed versions are removed.
#
set -euo pipefail

usage() {
    cat <<'EOF'
install-linux.sh [--dry-run] [--force]

Installs coder, killcoder and nukecoder for the current user, or upgrades them.

  --dry-run   show what would be copied, replaced, linked and seeded, and stop
              there (install-windows.ps1 calls this -WhatIf)
  --force     replace an existing ~/.local/bin/coder (or killcoder, nukecoder)
              that this installer did not create
EOF
}

dryrun=0
force=0
while [ $# -gt 0 ]; do
    case "$1" in
        -n|--dry-run|-WhatIf|-whatif) dryrun=1 ;;
        -f|--force|-Force) force=1 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
    shift
done

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_step=$'\033[96m'; C_good=$'\033[32m'; C_say=$'\033[90m'; C_warn=$'\033[93m'; C_off=$'\033[0m'
else
    C_step=''; C_good=''; C_say=''; C_warn=''; C_off=''
fi
step() { printf '\n%s%s%s\n' "$C_step" "$1" "$C_off"; }
good() { printf '  %s%s%s\n' "$C_good" "$1" "$C_off"; }
say()  { printf '  %s%s%s\n' "$C_say" "$1" "$C_off"; }
warn() { printf '%sWARNING: %s%s\n' "$C_warn" "$1" "$C_off" >&2; }
die()  { printf 'install-linux.sh: %s\n' "$1" >&2; exit 1; }
whatif() { say "What if: $1"; }

repo="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
name='posh-codeWrapper'
driver_src="$repo/linux/bin/coder"

# Everything an installed copy needs, as checkout path:installed path. ONE
# list: the copy loop reads it and nothing else decides what ships.
payload=(
    'linux/bin/coder:bin/coder'
    '.env.example:.env.example'
)

# Desktop litter a checkout picks up and an install should not carry.
is_noise() {
    case "$1" in .DS_Store|Thumbs.db|desktop.ini) return 0 ;; esac
    return 1
}

# The driver's $INSTALL_MARKER. It is how an installed copy knows it is one,
# and so reads the per-user .env rather than a checkout's.
marker='.coder-install.json'

copy_payload_item() { # from to
    local from="$1" to="$2" f rel
    if [ -d "$from" ]; then
        while IFS= read -r -d '' f; do
            if is_noise "$(basename "$f")"; then continue; fi
            rel="${f#"$from"/}"
            mkdir -p "$(dirname "$to/$rel")"
            cp -p "$f" "$to/$rel"
        done < <(find "$from" -type f -print0)
    else
        mkdir -p "$(dirname "$to")"
        cp -p "$from" "$to"
    fi
}

json_escape() { # a JSON string body: backslashes, quotes and control characters
    printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr -d '\000-\037'
}

# ------------------------------------------------------------------ source --
step 'source'
for p in "${payload[@]}"; do
    [ -e "$repo/${p%%:*}" ] || die "${p%%:*} is missing from $repo. Run install-linux.sh from a complete checkout."
done
bash -n "$driver_src" || die "linux/bin/coder does not parse under bash."

version="$(sed -n "s/^CODER_VERSION='\([^']*\)'.*/\1/p" "$driver_src" | head -n 1)"
case "$version" in
    ''|*[!0-9.]*) die "cannot read CODER_VERSION from linux/bin/coder (got '$version')" ;;
esac

commit=''
if command -v git >/dev/null 2>&1; then
    if sha="$(git -C "$repo" rev-parse --short HEAD 2>/dev/null)" && [ -n "$sha" ]; then
        commit="$sha"
        # An install from uncommitted changes says so, or the provenance lies.
        if [ -n "$(git -C "$repo" status --porcelain 2>/dev/null)" ]; then commit="$commit+dirty"; fi
    fi
fi
good "$name (Linux) $version from $repo${commit:+ @ $commit}"

# ------------------------------------------------------------- destination --
data_home="${XDG_DATA_HOME:-$HOME/.local/share}"
root="$data_home/$name"
target="$root/$version"
bindir="$HOME/.local/bin"

# Asked of the driver rather than restated here: a seed the driver never reads
# is worse than none. Sourcing it runs no command - it only defines things.
state_dir="$(bash -c 'source "$1" && printf "%s" "$STATE_DIR"' _ "$driver_src")" ||
    die 'could not read STATE_DIR from linux/bin/coder'

# ----------------------------------------------------------------- install --
step 'install'
staging=''
cleanup() { if [ -n "$staging" ] && [ -d "$staging" ]; then rm -rf "$staging"; fi; }
trap cleanup EXIT

if [ -d "$root" ]; then
    # Leftovers from a run that died between staging and swapping.
    for d in "$root"/.staging-* "$root"/.old-*; do
        [ -d "$d" ] || continue
        if [ "$dryrun" = 1 ]; then whatif "remove leftover $d"; else rm -rf "$d"; fi
    done
fi

if [ "$dryrun" = 1 ]; then
    if [ -d "$target" ]; then whatif "replace $target"; else whatif "install $target"; fi
    for p in "${payload[@]}"; do say "    ${p%%:*} -> ${p#*:}"; done
else
    id="$(date +%s)-$$"
    staging="$root/.staging-$id"
    mkdir -p "$staging"
    for p in "${payload[@]}"; do
        copy_payload_item "$repo/${p%%:*}" "$staging/${p#*:}"
    done
    chmod 755 "$staging/bin/coder"
    printf '{\n  "source": "%s",\n  "commit": %s,\n  "version": "%s",\n  "installedAt": "%s",\n  "platform": "linux"\n}\n' \
        "$(json_escape "$repo")" \
        "$(if [ -n "$commit" ]; then printf '"%s"' "$commit"; else printf 'null'; fi)" \
        "$version" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$staging/$marker"

    # The counterpart of install-windows.ps1's Test-ModuleManifest on the
    # staged copy: what is about to go live has to at least parse.
    bash -n "$staging/bin/coder" || die 'the staged bin/coder does not parse'

    # Swap, keeping the previous copy until the new one is in place.
    old=''
    verb='installed'
    if [ -d "$target" ]; then
        old="$root/.old-$id"
        mv "$target" "$old"
        verb='replaced'
    fi
    if ! mv "$staging" "$target"; then
        if [ -n "$old" ]; then mv "$old" "$target"; fi
        die "could not move the new copy into $target"
    fi
    staging=''
    good "$verb $target"
    if [ -n "$old" ]; then
        # The new copy is already live, so a failure here is housekeeping,
        # not a failed install. The next run sweeps it up.
        rm -rf "$old" || warn "could not remove the previous copy at $old"
    fi
fi

# One version at a time. Nothing autoloads here the way PowerShell modules do,
# but a stale folder is clutter nothing reads.
if [ -d "$root" ]; then
    for d in "$root"/*; do
        [ -d "$d" ] || continue
        v="$(basename "$d")"
        if [ "$v" = "$version" ]; then continue; fi
        case "$v" in ''|*[!0-9.]*) continue ;; esac
        [ -f "$d/bin/coder" ] || continue
        if [ "$dryrun" = 1 ]; then whatif "remove other version $d"; else rm -rf "$d"; say "removed version $v"; fi
    done
fi

# ------------------------------------------------------------------- links --
# Symlinks, not copies: the driver finds its install marker by resolving its
# own path through the link, and `ls -l ~/.local/bin/coder` says where the
# code actually lives.
#
# A file that is not OUR link is left alone unless --force: Coder's own CLI
# (coder.com) is also called `coder`, and replacing somebody's tool because it
# shares a name is not an install step.
step 'links'
blocked=0
for n in coder killcoder nukecoder; do
    link="$bindir/$n"
    ours=1
    if [ -L "$link" ]; then
        case "$(readlink "$link")" in "$root"/*) ;; *) ours=0 ;; esac
    elif [ -e "$link" ]; then
        ours=0
    fi
    if [ "$ours" = 0 ] && [ "$force" = 0 ]; then
        warn "$link already exists and was not created by this installer - left alone. Re-run with --force to replace it."
        blocked=1
        continue
    fi
    if [ "$dryrun" = 1 ]; then
        whatif "link $link -> $target/bin/coder"
    else
        mkdir -p "$bindir"
        if [ "$ours" = 0 ]; then rm -f "$link"; fi
        ln -sfn "$target/bin/coder" "$link"
        good "$link -> $target/bin/coder"
    fi
done

# -------------------------------------------------------------------- .env --
step '.env'
env_file="$state_dir/.env"
clone_env="$repo/.env"
if [ ! -f "$env_file" ]; then
    if [ -f "$clone_env" ]; then seed="$clone_env"; else seed="$repo/.env.example"; fi
    if [ "$dryrun" = 1 ]; then
        whatif "seed $env_file from $(basename "$seed")"
    else
        if [ ! -d "$state_dir" ]; then mkdir -p "$state_dir"; chmod 700 "$state_dir"; fi
        cp "$seed" "$env_file"
        # It holds API keys. Owner-only, which is the Unix half of what the
        # Windows installer gets from keeping it out of the OneDrive folder.
        chmod 600 "$env_file"
        good "seeded $env_file from $(basename "$seed")"
        if [ "$seed" != "$clone_env" ]; then
            say 'it is the example file: fill in your provider key before the agent will work'
        fi
    fi
else
    good "$env_file already exists - left as it is"
    # cksum, not the macOS twin's cmp: cmp is diffutils, which minimal Fedora
    # does not install - MEASURED in fedora:latest, where `! cmp` then reported
    # every .env as different. cksum is coreutils.
    if [ -f "$clone_env" ] && [ "$(cksum < "$clone_env")" != "$(cksum < "$env_file")" ]; then
        # Never merged and never overwritten: either file may be the right
        # one. Saying so is the whole fix for "my .env edit did nothing".
        warn "$clone_env differs from $env_file, and the installed coder reads the second one."
        say 'To make the checkout copy the live one:'
        say "    cp '$clone_env' '$env_file'"
    fi
fi

# -------------------------------------------------------------------- PATH --
# Only when ~/.local/bin is not already on PATH. Debian's and Ubuntu's stock
# ~/.profile add it - but only if it EXISTED at login, so on a first install it
# is usually missing until the next login, and this step is what closes that
# gap.
#
# bash gets ~/.bashrc, NOT ~/.bash_profile as on the Mac: a Linux terminal
# emulator starts a non-login interactive shell, which reads only ~/.bashrc,
# and the login files of Debian (~/.profile) and Fedora (~/.bash_profile) both
# source ~/.bashrc anyway. zsh gets ~/.zshenv, which every zsh reads. fish
# keeps its PATH in a universal variable, not a file this could append to, so
# it gets the command to run instead.
step 'PATH'
begin='# >>> coder (install-linux.sh) >>>'
path_edited=0
case ":$PATH:" in
    *":$bindir:"*) good "$bindir is on PATH" ;;
    *)
        shell_name="$(basename "${SHELL:-/bin/bash}")"
        case "$shell_name" in
            zsh)  rc="$HOME/.zshenv" ;;
            bash) rc="$HOME/.bashrc" ;;
            *)    rc='' ;;
        esac
        if [ "$shell_name" = fish ]; then
            warn "$bindir is not on PATH. In fish, run this once:"
            say '    fish_add_path ~/.local/bin'
        elif [ -z "$rc" ]; then
            warn "$bindir is not on PATH, and ${SHELL:-your shell} is not one this installer edits. Add it yourself:"
            say "    export PATH=\"\$HOME/.local/bin:\$PATH\""
        elif [ -f "$rc" ] && grep -qF "$begin" "$rc"; then
            good "$rc already puts $bindir on PATH - open a new terminal"
        elif [ "$dryrun" = 1 ]; then
            whatif "add $bindir to PATH in $rc"
        else
            cat >> "$rc" <<'BLOCK'

# >>> coder (install-linux.sh) >>>
# Puts coder, killcoder and nukecoder on PATH. Delete this block to undo.
case ":$PATH:" in
  *":$HOME/.local/bin:"*) ;;
  *) export PATH="$HOME/.local/bin:$PATH" ;;
esac
# <<< coder (install-linux.sh) <<<
BLOCK
            path_edited=1
            good "added $bindir to PATH in $rc"
        fi ;;
esac

# ------------------------------------------------------------------ checks --
step 'checks'
clean=1

# Docker is checked further than on the Mac, because on Linux the failures
# are ones the user fixes rather than an app to start: a socket they are not
# allowed to open, and project ownership under the image's fixed uid. Both answers
# come from the driver just installed, so the installer and `coder` can never
# disagree about them. A daemon that is merely stopped is not reported here;
# `coder` says so when it is run.
if ! command -v docker >/dev/null 2>&1; then
    clean=0
    warn 'docker is not on PATH. Install Docker Engine before running coder: https://docs.docker.com/engine/install/'
elif docker_err="$(docker version --format '{{.Server.Version}}' 2>&1 >/dev/null)"; then
    drv="$target/bin/coder"
    if [ "$dryrun" = 1 ]; then drv="$driver_src"; fi
    kind="$(bash -c 'source "$1" && engine_kind' _ "$drv" 2>/dev/null || echo unknown)"
    if [ "$kind" != engine ]; then
        clean=0
        warn "this Docker is '$kind', not native Docker Engine; how project ownership maps under '$kind' has not been measured with this tool."
    elif [ "$(id -u)" != 1001 ]; then
        clean=0
        warn "the coder image runs as uid 1001 and you are uid $(id -u), so a container cannot write to a project until uid 1001 may. coder prints the setfacl line to grant it when it creates the container."
    fi
else
    case "$docker_err" in
        *[Pp]ermission\ denied*)
            clean=0
            warn 'docker cannot open its socket: you are not in the docker group. Add yourself, then log out and back in:'
            say '    sudo usermod -aG docker "$USER"' ;;
    esac
fi

if [ "$blocked" = 1 ]; then clean=0; fi

# The name collision, checked where it bites: which `coder` a terminal would
# actually run. Coder's CLI (coder.com) puts its own `coder` in a system bin
# directory, and which one wins is down to the order of PATH, not to us.
case ":$PATH:" in
    *":$bindir:"*)
        first="$(type -P coder 2>/dev/null || true)"
        if [ -n "$first" ] && [ "$first" != "$bindir/coder" ]; then
            clean=0
            warn "'coder' on your PATH resolves to $first, not $bindir/coder:"
            type -a -P coder 2>/dev/null | sed 's/^/      /' >&2 || true
            say "Put $bindir earlier in PATH, or run $bindir/coder by its full path."
        fi ;;
esac

case "$state_dir" in
    *[[:space:]]*)
        clean=0
        warn "$state_dir contains whitespace; ssh cannot use a known_hosts file there. Point XDG_CONFIG_HOME somewhere without a space." ;;
esac

if [ "$clean" = 1 ]; then good 'nothing to report'; fi

# -------------------------------------------------------------------- next --
if [ "$dryrun" = 0 ]; then
    step 'next'
    if [ "$path_edited" = 1 ]; then
        say 'Open a NEW terminal first, so it picks up the PATH change.'
    fi
    cat <<EOF
  In any terminal, from any folder:

      \${EDITOR:-nano} $env_file     # provider key and settings
      cd <your project>
      coder                 # pull the image (first time), start this folder's container, open a shell
      coder pull            # later: fetch a newer image

  A private image repository needs one sign-in first: docker login

  Re-run install-linux.sh after pulling to upgrade. $env_file is never overwritten.
EOF
    bash -c 'source "$1" && show_splash' _ "$target/bin/coder" || true
    echo
fi
