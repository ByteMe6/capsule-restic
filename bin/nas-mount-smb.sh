#!/usr/bin/env bash
#
# nas-mount-smb.sh - mount the Time Capsule shares over SMB1 (cifs), not AFP.
#
# Why: afpfs-ng 0.8.2 is single-threaded. restic's write pattern (many small
# files, create+rename, a lock refresh every 5 minutes) drives it to a few
# hundred KB/s, and under a long run its daemon dies and takes both shares down
# (every operation then returns "Transport endpoint is not connected", which is
# exactly what the backup hit). The kernel's cifs client talks to the same Time
# Capsule over the same link at megabytes per second and retries on its own.
#
# The Time Capsule only speaks SMB1/NTLM, so the mount forces vers=1.0 and tries
# the NTLM flavours in turn. Traffic stays on the LAN.
#
# Must run as root because mount.cifs only allows unprivileged mounts that have
# an /etc/fstab entry. Everything else (paths, uid, gid) comes from the invoking
# user, so the files stay readable and writable by them.
#
#   sudo nas-mount-smb.sh mount
#   sudo nas-mount-smb.sh umount
#   sudo nas-mount-smb.sh status
#
set -euo pipefail

PROG=${0##*/}
RUN_AS=${SUDO_USER:-$(id -un)}

die() { printf '%s: %s\n' "$PROG" "$*" >&2; exit 1; }

require_root() { ((EUID == 0)) || die "run me as root: sudo $0 ${1:-mount}"; }

USER_HOME=$(getent passwd "$RUN_AS" | cut -d: -f6)
[[ -n $USER_HOME ]] || die "cannot resolve home directory for $RUN_AS"
UID_N=$(id -u "$RUN_AS")
GID_N=$(id -g "$RUN_AS")

# Reuse the existing nas config (host, user, password, base dir). The variable
# names are historic - the credentials are the same ones AFP uses.
CONFIG=${NAS_CONFIG:-$USER_HOME/.config/nas/config}
[[ -r $CONFIG ]] || die "no config at $CONFIG"
# shellcheck source=/dev/null
source "$CONFIG"

NAS_BASE=${NAS_BASE:-$USER_HOME/nas}
[[ -n ${AFP_HOST:-} && -n ${AFP_USER:-} && -n ${AFP_PASS:-} ]] ||
    die "config is missing AFP_HOST/AFP_USER/AFP_PASS"

declare -A SHARES=([drive]="$NAS_BASE/drive" [ByteMe6]="$NAS_BASE/byteme6")
SHARE_ORDER=(drive ByteMe6)

# nounix: the Time Capsule's unix extensions are unreliable and restic only needs
# plain read/write. file_mode/dir_mode 0777 match what the AFP mount exposed.
BASE_OPTS="uid=$UID_N,gid=$GID_N,file_mode=0777,dir_mode=0777,iocharset=utf8,nounix,vers=1.0"

# FSTYPE / SOURCE of the mount at $1, or empty if it is not a mount point.
# Reads /proc/self/mounts instead of findmnt/mountpoint: those resolve the path
# with stat(), which blocks forever on the wedged FUSE mount this script is
# often run to replace.
mounted_fs() {
    awk -v mp="$1" '{ gsub(/\\040/, " ", $2) } $2 == mp { print $3; exit }' /proc/self/mounts
}

mount_source() {
    awk -v mp="$1" '{ gsub(/\\040/, " ", $2) } $2 == mp { print $1; exit }' /proc/self/mounts
}

mount_share() {
    local share=$1 mp=${SHARES[$1]} sec err
    mkdir -p "$mp"

    if [[ -n $(mounted_fs "$mp") ]]; then
        printf '%s: already mounted (%s)\n' "$share" "$(mounted_fs "$mp")"
        return 0
    fi

    # A dead afpfs mount still listed in /proc must go first, otherwise cifs
    # stacks on top of it and nothing under it is reachable.
    fusermount -uz "$mp" 2>/dev/null || umount -l "$mp" 2>/dev/null || true

    err=$(mktemp)
    for sec in ${SMB_SECS:-ntlmsspi ntlmssp ntlmv2 ntlm}; do
        if mount -t cifs "//$AFP_HOST/$share" "$mp" \
            -o "$BASE_OPTS,sec=$sec,credentials=$CREDS" 2>"$err"; then
            printf '%s: mounted via cifs (sec=%s) on %s\n' \
                "$share" "$sec" "${mp#"$USER_HOME"/}"
            rm -f "$err"
            return 0
        fi
    done

    printf '%s: cifs mount failed, last error:\n' "$share" >&2
    sed 's/^/  /' "$err" >&2
    cat >&2 <<'HINT'
  If the kernel log says "bad security option", the running kernel has dropped
  that sec= flavor; if it says NT_STATUS_LOGON_FAILURE for every flavor, check
  the credentials. sec=ntlmsspi is the raw (non-SPNEGO) NTLMSSP mode that old
  Time Capsule SMB1 servers need; modern kernels removed sec=ntlm entirely.
  Override the order with SMB_SECS="ntlmssp ntlmv2" if needed.
HINT
    rm -f "$err"
    return 1
}

umount_share() {
    local share=$1 mp=${SHARES[$1]}
    if [[ -z $(mounted_fs "$mp") ]]; then
        # Clear a corpse left by a crashed afpfsd, if there is one.
        fusermount -uz "$mp" 2>/dev/null || true
        printf '%s: not mounted\n' "$share"
        return 0
    fi
    umount "$mp" 2>/dev/null || umount -l "$mp" 2>/dev/null || {
        printf '%s: cannot unmount %s, something holds it:\n' "$share" "$mp" >&2
        fuser -mv "$mp" 2>&1 | head -n 5 >&2
        return 1
    }
    printf '%s: unmounted\n' "$share"
}

status() {
    local share mp fs src
    for share in "${SHARE_ORDER[@]}"; do
        mp=${SHARES[$share]}
        fs=$(mounted_fs "$mp")
        if [[ $fs == cifs ]]; then
            src=$(mount_source "$mp")
            printf '  %-8s mounted  %s  %s\n' "$share" "$src" "${mp#"$USER_HOME"/}"
        elif [[ -n $fs ]]; then
            printf '  %-8s %s (not SMB)  %s\n' "$share" "$fs" "${mp#"$USER_HOME"/}"
        else
            printf '  %-8s not mounted\n' "$share"
        fi
    done
}

CREDS=$(mktemp)
chmod 600 "$CREDS"
trap 'rm -f "$CREDS"' EXIT
printf 'username=%s\npassword=%s\n' "$AFP_USER" "$AFP_PASS" >"$CREDS"

case ${1:-status} in
    mount)
        require_root mount
        rc=0
        for share in "${SHARE_ORDER[@]}"; do
            mount_share "$share" || rc=1
        done
        status
        exit "$rc"
        ;;
    umount)
        require_root umount
        for share in "${SHARE_ORDER[@]}"; do umount_share "$share" || true; done
        ;;
    status) status ;;
    -h|--help|help) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//' ;;
    *) die "unknown command: $1 (mount|umount|status)" ;;
esac
