#!/usr/bin/env bash
#
# nas-backup.sh - restic backup of $HOME to an Apple Time Capsule
#
# The restic repository lives on the NAS and is reached over AFP (afpfs-ng),
# which is slow and prone to dropping out. Consequences baked into this script:
#
#   - backups are manual, never scheduled;
#   - any restic failure aborts the run, so the package lists are not refreshed
#     and you never get a success message for a backup that did not happen;
#   - 'check' exists and is worth running about once a month.
#
# See --help for usage.

set -euo pipefail

readonly PROG="${0##*/}"
readonly CONFIG="${NAS_CONFIG:-$HOME/.config/nas/config}"

if [[ -t 1 ]]; then
    readonly BOLD=$'\e[1m' DIM=$'\e[2m' RED=$'\e[31m' RESET=$'\e[0m'
else
    readonly BOLD='' DIM='' RED='' RESET=''
fi

info() { printf '%s: %s\n' "$PROG" "$*"; }
err()  { printf '%s%s: error: %s%s\n' "$RED" "$PROG" "$*" "$RESET" >&2; }
die()  { err "$*"; exit 1; }

# Shorten $HOME to ~ for display. $HOME must be quoted inside the pattern,
# otherwise bash 5.2 treats it as a glob and matches nothing.
tilde() { printf '%s' "${1/#"$HOME"/\~}"; }

usage() {
    cat <<EOF
usage: $PROG [command]

Back up \$HOME to the restic repository on the NAS.

commands:
  (none)       interactive prompt
  backup       create a snapshot, then save the package lists
  snapshots    list snapshots
  restore      restore a snapshot into a fresh directory
  forget       apply the retention policy (asks before deleting)
  diff         show what changed between the last two snapshots
  check        verify repository integrity
  prune        reclaim space left behind by interrupted backups
  unlock       clear locks left behind by interrupted runs
  pkgs         save the pacman/AUR package lists only

The NAS share is mounted automatically if needed.
EOF
}

# --- configuration -----------------------------------------------------------

# shellcheck source=/dev/null
[[ -r "$CONFIG" ]] && source "$CONFIG"

NAS_BASE="${NAS_BASE:-$HOME/nas}"
readonly DRIVE_MP="$NAS_BASE/drive"
readonly BACKUP_ROOT="$DRIVE_MP/arch-backup"
readonly PKG_DIR="$BACKUP_ROOT/packages"

# Look for its companion next to this script rather than at a fixed path, so the
# pair keeps working wherever the two are installed.
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
readonly SCRIPT_DIR
readonly MOUNTER="$SCRIPT_DIR/nas-mount.sh"

# The lock lives on local disk: file locking over AFP is not trustworthy.
readonly LOCKFILE="${XDG_CACHE_HOME:-$HOME/.cache}/nas-backup.lock"

export RESTIC_REPOSITORY="$BACKUP_ROOT/restic"
export RESTIC_PASSWORD_FILE="${RESTIC_PASSWORD_FILE:-$HOME/.config/restic/password}"

require() { command -v "$1" >/dev/null || die "$1 not installed (pacman -S $2)"; }
require restic restic

mkdir -p "$(dirname "$LOCKFILE")"

# The lock covers one operation, not the whole process. Taking it at startup meant
# the interactive prompt held it while sitting idle waiting for input, so a menu
# left open blocked every other invocation, including the next backup.
with_lock() {
    local rc=0

    exec 9>"$LOCKFILE"
    if ! flock -n 9; then
        err "another $PROG operation is running (lock: $(tilde "$LOCKFILE"))"
        exec 9>&-
        return 1
    fi

    "$@" || rc=$?
    exec 9>&-
    return "$rc"
}

TMPWORK=''
# Must end in a success: the exit status of the EXIT trap replaces the script's
# own, so a failing last command here would report failure for a good run.
cleanup() {
    [[ -n $TMPWORK ]] && rm -rf "$TMPWORK"
    return 0
}
trap cleanup EXIT

# Paths excluded from the backup. Everything here is either reinstallable from
# the network, a cache, or the NAS itself.
readonly EXCLUDES=(
    --exclude-caches

    # games and wine prefixes
    --exclude "$HOME/Games"
    --exclude "$HOME/.steam"
    --exclude "$HOME/.local/share/Steam"
    --exclude "$HOME/.local/share/lutris"
    --exclude "$HOME/.local/share/bottles"
    --exclude "$HOME/main_bottle"
    --exclude "$HOME/.wine"
    --exclude "$HOME/.local/share/anime-game-launcher"
    --exclude "$HOME/.local/share/honkers-railway-launcher"
    --exclude "$HOME/.paradoxlauncher"
    --exclude "$HOME/VirtualBox"

    # caches and trash
    --exclude "$HOME/.cache"
    --exclude "$HOME/.local/share/Trash"
    --exclude "$HOME/.thumbnails"
    --exclude "$HOME/.var"
    --exclude "$HOME/.zoom"

    # toolchain and package manager caches
    --exclude "$HOME/.cargo/registry"
    --exclude "$HOME/.rustup/toolchains"
    --exclude "$HOME/.gradle"
    --exclude "$HOME/.m2"
    --exclude "$HOME/.nuget"
    --exclude "$HOME/.dotnet"
    --exclude "$HOME/.pub-cache"
    --exclude "$HOME/go/pkg"
    --exclude "node_modules"
    --exclude "__pycache__"
    --exclude "*.pyc"
    --exclude "$HOME/.dotnet"

    # rootless docker: overlayfs layers and images. Reinstallable from a
    # registry, and the subdirectories are root-owned, so restic cannot read
    # them anyway - without this the backup always ends at rc=3.
    --exclude "$HOME/.docker-data"

    # bulky or worthless
    --exclude "*.iso"
    --exclude ".DS_Store"

    # the NAS itself, so the backup does not contain the backup
    --exclude "$NAS_BASE"

        # browser caches
    --exclude "$HOME/.config/chromium/*/Cache"
    --exclude "$HOME/.config/chromium/*/Code Cache"
    --exclude "$HOME/.config/google-chrome/*/Cache"
    --exclude "$HOME/.mozilla/firefox/*/cache2"

    # Discord / Vesktop caches
    --exclude "$HOME/.config/discord/Cache"
    --exclude "$HOME/.config/discord/Code Cache"
    --exclude "$HOME/.config/discord/GPUCache"
    --exclude "$HOME/.config/vesktop/sessionData/Cache"

    # IDE caches
    --exclude "$HOME/.config/Code/Cache"
    --exclude "$HOME/.config/Code/CachedData"
    --exclude "$HOME/.config/JetBrains"

    # build caches
    --exclude "$HOME/.npm"
    --exclude "$HOME/.yarn/cache"
    --exclude "$HOME/.pnpm-store"
    --exclude "$HOME/.cargo/git"
    --exclude "$HOME/.gradle/caches"
    --exclude "$HOME/.local/share/pnpm/store"

    # Python
    --exclude ".pytest_cache"
    --exclude ".mypy_cache"
    --exclude ".ruff_cache"
    --exclude ".tox"
    --exclude ".venv"

    # temporary
    --exclude "*.tmp"
    --exclude "*.temp"
    --exclude "*.log"

    # AI tools and models
    --exclude "$HOME/stable-diffusion-webui-forge"
    --exclude "$HOME/.ollama/models"
    --exclude "$HOME/models"
)

# --- preconditions -----------------------------------------------------------

# A wedged mount is not a slow one. afpfsd can sit on a single request forever
# (the process is alive, the TCP session is up, the kernel never times out a
# FUSE request) while every other call blocks behind it - restic then hangs on
# its very first open without printing anything. The only way to tell is a hard
# timeout on a cheap operation, so a probe gets MOUNT_PROBE_TIMEOUT seconds.
# Both knobs are overridable for slow links and for testing.
readonly MOUNT_PROBE_TIMEOUT=${MOUNT_PROBE_TIMEOUT:-20}
readonly MOUNT_STALL_LIMIT=${MOUNT_STALL_LIMIT:-3}

# True only if the mount answers a stat() within the timeout. timeout(1) exits
# 124 when the call is still blocked, which is the wedged-mount case.
mount_answers() {
    timeout "$MOUNT_PROBE_TIMEOUT" stat -c %i "$DRIVE_MP" >/dev/null 2>&1
}

# True if $1 is a mount point according to /proc/self/mounts. Never touches the
# filesystem: mountpoint(1) stats the path, so on a wedged FUSE mount it blocks
# in the kernel forever - the very hang it is supposed to help diagnose.
is_mounted() {
    awk -v mp="$1" '{ gsub(/\\040/, " ", $2) } $2 == mp { found = 1 } END { exit !found }' \
        /proc/self/mounts
}

# FSTYPE of the mount at $1 (empty if it is not a mount point). Read from
# /proc/self/mounts for the same reason as is_mounted: findmnt --target stats
# the path and would hang on the very mount being inspected.
mount_fstype() {
    awk -v mp="$1" '{ gsub(/\\040/, " ", $2) } $2 == mp { print $3; exit }' /proc/self/mounts
}

# Clear a FUSE mount that is listed in /proc but no longer answering. Lazy
# unmount detaches it immediately even with requests stuck in the kernel; the
# daemon is dead weight at that point and would only interfere with a remount.
clear_dead_mount() {
    local mp=$1 attempt
    fusermount -uz "$mp" 2>/dev/null || umount -l "$mp" 2>/dev/null || true
    # SIGKILL, not the default SIGTERM: afpfsd handles SIGTERM by trying to tear
    # the AFP session down cleanly, which blocks forever on the wedged socket,
    # so the daemon survives a polite kill and keeps the next mount hostage.
    pkill -KILL -x afpfsd 2>/dev/null || true
    for attempt in $(seq 1 10); do
        is_mounted "$mp" || return 0
        sleep 0.2
    done
    return 0
}

ensure_mounted() {
    local fs

    if is_mounted "$DRIVE_MP"; then
        fs=$(mount_fstype "$DRIVE_MP")

        if ! mount_answers; then
            # Listed in /proc but not answering: starting a backup would hang on
            # the first restic call. For AFP there is nothing to save - remounting
            # AFP just wedges again, so send the user to SMB instead.
            if [[ $fs == fuse.* ]]; then
                info "mount $(tilde "$DRIVE_MP") is not answering, clearing it"
                clear_dead_mount "$DRIVE_MP"
                die "the AFP mount was wedged; remount over SMB and retry: sudo ${MOUNTER%/*}/nas-mount-smb.sh mount"
            fi
            die "$(tilde "$DRIVE_MP") did not answer within ${MOUNT_PROBE_TIMEOUT}s, not starting a backup"
        fi

        # AFP is not just slow, it wedges: a single 8 MiB write was enough to
        # make every operation hang until the mount was lazily detached. Say so
        # rather than letting a run die two hours in.
        if [[ $fs == fuse.* ]]; then
            info "warning: AFP mount, expect ~0.2 MB/s and random daemon deaths"
            info "  faster and stable: sudo ${MOUNTER%/*}/nas-mount-smb.sh mount"
        fi
        return 0
    fi

    info "NAS not mounted, mounting"
    [[ -x "$MOUNTER" ]] || die "$MOUNTER not found, mount the drive share yourself"

    # 9>&- closes the lock descriptor for the mounter. mount_afp leaves an afpfsd
    # daemon running, that daemon inherits every open descriptor, and a daemon
    # holding fd 9 keeps this script's flock for as long as it lives - which made
    # every later run abort with "another nas-backup.sh is already running".
    "$MOUNTER" mount drive 9>&- || die "could not mount the NAS"
    is_mounted "$DRIVE_MP" || die "NAS still not mounted"
    mount_answers || {
        clear_dead_mount "$DRIVE_MP"
        die "NAS mounted but does not answer within ${MOUNT_PROBE_TIMEOUT}s (try sudo ${MOUNTER%/*}/nas-mount-smb.sh mount)"
    }
}

ensure_repo() {
    [[ -f "$RESTIC_REPOSITORY/config" ]] && return 0

    info "no repository at $(tilde "$RESTIC_REPOSITORY"), initialising"

    if [[ ! -f "$RESTIC_PASSWORD_FILE" ]]; then
        local pass confirm
        printf 'Encryption password for the backup: '
        read -rs pass; printf '\n'
        printf 'Repeat: '
        read -rs confirm; printf '\n'

        [[ -n $pass ]] || die "empty password"
        [[ $pass == "$confirm" ]] || die "passwords do not match"

        mkdir -p "$(dirname "$RESTIC_PASSWORD_FILE")"
        chmod 700 "$(dirname "$RESTIC_PASSWORD_FILE")"
        # umask before creating the file: a later chmod would leave the password
        # world-readable for a moment.
        (umask 077; printf '%s\n' "$pass" >"$RESTIC_PASSWORD_FILE")
    fi

    mkdir -p "$RESTIC_REPOSITORY"
    restic init || die "restic init failed"
}

# --- commands ----------------------------------------------------------------

cmd_pkgs() {
    ensure_mounted

    # Build the lists locally first: a failed pacman run must not truncate the
    # good copies sitting on the NAS.
    TMPWORK=$(mktemp -d)

    pacman -Qqen >"$TMPWORK/pkgs-native.txt" || die "pacman -Qqen failed"
    pacman -Qqem >"$TMPWORK/pkgs-aur.txt" || die "pacman -Qqem failed"
    [[ -s "$TMPWORK/pkgs-native.txt" ]] || die "native package list came back empty, keeping the old one"

    mkdir -p "$PKG_DIR" || die "cannot create $(tilde "$PKG_DIR")"
    cp "$TMPWORK/pkgs-native.txt" "$TMPWORK/pkgs-aur.txt" "$PKG_DIR/" ||
        die "cannot write the lists to $(tilde "$PKG_DIR")"

    info "saved $(wc -l <"$PKG_DIR/pkgs-native.txt") native and $(wc -l <"$PKG_DIR/pkgs-aur.txt") AUR packages"
}

cmd_backup() {
    ensure_mounted
    ensure_repo

    info "starting backup"

    # The mount can die mid-run in two ways, and restic survives neither:
    #
    #   - afpfsd crashes: every call returns "Transport endpoint is not connected"
    #     and restic retries with exponential backoff for the better part of an
    #     hour;
    #   - afpfsd stays alive but wedges on one request: restic's call blocks in
    #     the kernel, no error is ever returned, and it waits forever.
    #
    # The first is detected by watching the daemon process. The second cannot be
    # detected that way - the process is alive - so the mount itself is probed
    # with a hard timeout. Every probe of a healthy-but-busy FUSE mount queues
    # behind the operation in progress, so a single miss means nothing; only
    # MOUNT_STALL_LIMIT consecutive failures (MOUNT_PROBE_TIMEOUT seconds each)
    # abort the run. 9>&- keeps the watchdog off this script's lock, which afpfsd
    # would otherwise inherit and hold forever.
    #
    # The afpfsd check only applies while the share is served by afpfsd. Over SMB
    # (cifs) there is no daemon to watch, and only the mount probe runs.
    local rc=0 restic_pid watchdog_pid mountfs
    mountfs=$(mount_fstype "$DRIVE_MP")
    # 128 MiB packs instead of the 16 MiB default. afpfs-ng is single-threaded and
    # touches every pack several times (create, write, rename, lock), so the number
    # of round trips is what kills the run: 8x larger packs mean 8x fewer of them.
    # Nothing is lost if a run is interrupted - the pack is simply discarded and
    # the data is rewritten next time.
    restic backup "$HOME" "${EXCLUDES[@]}" --pack-size 128 --tag arch --verbose &
    restic_pid=$!

    (
        misses=0
        while kill -0 "$restic_pid" 2>/dev/null; do
            sleep 30

            if [[ $mountfs == fuse.* ]] && ! pgrep -x afpfsd >/dev/null; then
                err "the afpfs daemon died, aborting the backup"
                break
            fi

            if mount_answers; then
                misses=0
                continue
            fi

            misses=$((misses + 1))
            info "NAS mount did not answer ($misses/$MOUNT_STALL_LIMIT)"
            ((misses >= MOUNT_STALL_LIMIT)) || continue

            err "the NAS mount stopped answering, aborting the backup"
            break
        done

        # A clean exit means restic finished on its own; only signal it if the
        # watchdog is breaking out early.
        kill -0 "$restic_pid" 2>/dev/null || exit 0

        kill -TERM "$restic_pid" 2>/dev/null || true
        sleep 5
        kill -KILL "$restic_pid" 2>/dev/null || true
        exit 0
    ) 9>&- &
    watchdog_pid=$!

    wait "$restic_pid" || rc=$?
    kill "$watchdog_pid" 2>/dev/null || true
    wait "$watchdog_pid" 2>/dev/null || true

    case $rc in
        0) info "backup complete" ;;
        3) info "backup complete, but some files could not be read (restic rc=3)" ;;
        *) die "backup FAILED (restic rc=$rc), not touching the package lists" ;;
    esac

    cmd_pkgs
}

cmd_snapshots() {
    ensure_mounted
    restic snapshots
}

cmd_restore() {
    ensure_mounted
    restic snapshots
    printf '\n'

    local snapshot target default_target answer
    printf 'Snapshot id [latest]: '
    read -r snapshot
    snapshot=${snapshot:-latest}

    # Deliberately not $HOME by default: restoring over a live home directory
    # overwrites newer files with older ones and gives no warning while doing it.
    default_target="$HOME/restic-restore-$(date '+%Y%m%d-%H%M')"
    printf 'Restore into [%s]: ' "$(tilde "$default_target")"
    read -r target
    target=${target:-$default_target}

    if [[ $(readlink -m "$target") == "$(readlink -m "$HOME")" ]]; then
        printf '%sThis restores on top of your live home directory.%s\n' "$BOLD" "$RESET"
        printf "Type 'yes' to continue: "
        read -r answer
        [[ $answer == yes ]] || die "cancelled"
    fi

    restic restore "$snapshot" --target "$target" || die "restore failed"
    info "restored into $(tilde "$target")"
}

cmd_forget() {
    ensure_mounted

    # Group by host and tags rather than the default host+paths: the backup path
    # changed from /home/byteme to /home/samedy during a username change, which
    # split the history into two groups and meant retention never expired the
    # older half.
    local policy=(--group-by host,tags --keep-last 10 --keep-weekly 12 --keep-monthly 12)
    local answer

    info "dry run, nothing is deleted yet"
    restic forget "${policy[@]}" --dry-run || die "forget --dry-run failed"

    printf '\nApply this policy and prune? [y/N] '
    read -r answer
    [[ $answer == [yY] ]] || { info "cancelled"; return 0; }

    restic forget "${policy[@]}" --prune || die "forget failed"
}

cmd_diff() {
    # Only this command needs jq, so a machine without it can still take backups.
    require jq jq
    ensure_mounted

    # Two steps, so a restic failure is reported as such instead of surfacing as
    # "need at least two snapshots": pipefail does not cover a process substitution.
    local json ids
    json=$(restic snapshots --json) || die "cannot list snapshots"
    mapfile -t ids < <(printf '%s' "$json" | jq -r 'sort_by(.time) | .[-2:] | .[].id')
    ((${#ids[@]} >= 2)) || die "need at least two snapshots"

    restic diff "${ids[0]}" "${ids[1]}"
}

cmd_check() {
    ensure_mounted

    info "checking repository structure"
    if ! restic check; then
        err "check found problems"
        printf '  if it refused because the repository is locked, run: %s unlock\n' "$PROG" >&2
        return 1
    fi

    local answer
    printf 'Also verify 5%% of the actual data? Slow over AFP. [y/N] '
    read -r answer
    if [[ $answer == [yY] ]]; then
        restic check --read-data-subset=5% || die "data verification found problems"
    fi
}

# An interrupted run leaves its lock behind, and an exclusive one blocks 'check'
# and 'forget --prune' until it is cleared. Plain 'restic unlock' only removes
# locks whose owning process is gone, so it cannot disturb a live backup.
cmd_unlock() {
    ensure_mounted
    restic unlock || die "unlock failed"
    info "stale locks removed"
}

# Interrupted backups leave packs behind that hold data nothing references any
# more; 'check' reports them as "additional files ... duplicate data". This
# reclaims the space without deleting any snapshot.
cmd_prune() {
    ensure_mounted
    restic prune || die "prune failed"
}

dispatch() {
    case $1 in
        b|backup)    cmd_backup ;;
        s|snapshots) cmd_snapshots ;;
        r|restore)   cmd_restore ;;
        f|forget)    cmd_forget ;;
        d|diff)      cmd_diff ;;
        c|check)     cmd_check ;;
        u|unlock)    cmd_unlock ;;
        prune)       cmd_prune ;;
        p|pkgs)      cmd_pkgs ;;
        *)           return 127 ;;
    esac
}

# --- entry point -------------------------------------------------------------

if (($# > 0)); then
    case $1 in
        -h|--help|help)
            usage
            exit 0
            ;;
    esac

    rc=0
    with_lock dispatch "$1" || rc=$?
    if ((rc == 127)); then
        err "unknown command: $1"
        usage >&2
        exit 2
    fi
    exit "$rc"
fi

# menu_row <name> <description> [name] [description] - one or two columns. The
# column padding is trimmed off the end so no line ends in whitespace.
menu_row() {
    local line
    line=$(printf '  %s%-10s%s %-22s %s%-8s%s %s' \
        "$BOLD" "$1" "$RESET" "$2" "$BOLD" "${3:-}" "$RESET" "${4:-}")

    while [[ $line == *' ' ]]; do
        line=${line% }
    done
    printf '%s\n' "$line"
}

printf '%srepository%s %s\n' "$DIM" "$RESET" "$(tilde "$RESTIC_REPOSITORY")"

while true; do
    printf '\n'
    menu_row backup    'create a snapshot'  forget 'apply retention policy'
    menu_row snapshots 'list snapshots'     check  'verify integrity'
    menu_row restore   'restore a snapshot' prune  'reclaim wasted space'
    menu_row diff      'last two snapshots' unlock 'clear stale repo locks'
    menu_row pkgs      'save package lists' quit
    printf '\n> '
    read -r choice || exit 0
    printf '\n'

    case $choice in
        q|quit|exit|'')
            exit 0
            ;;
        *)
            # Subshell: a failing command must not kill the prompt, and die()
            # inside a command should only abort that command.
            rc=0
            (with_lock dispatch "$choice") || rc=$?
            ((rc == 127)) && err "unknown command: $choice"
            ;;
    esac
done
