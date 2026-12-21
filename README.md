<div align="center">

# 🗄️ capsule-restic

**Encrypted `$HOME` backups to an Apple Time Capsule — and a one-command way back to a working Arch system.**

![Bash](https://img.shields.io/badge/bash-5.x-4EAA25?style=for-the-badge&logo=gnubash&logoColor=white)
![Arch Linux](https://img.shields.io/badge/Arch_Linux-1793D1?style=for-the-badge&logo=archlinux&logoColor=white)
![restic](https://img.shields.io/badge/restic-encrypted-00ADD8?style=for-the-badge)
![AFP](https://img.shields.io/badge/Time_Capsule-AFP-999999?style=for-the-badge&logo=apple&logoColor=white)
![License](https://img.shields.io/badge/license-Giant_Penis_License-ff69b4?style=for-the-badge)

</div>

---

```
 ┌──────────────┐   nas-mount    ┌─────────────────────┐
 │   Arch box   │ ─────────────▶ │  Time Capsule (AFP) │
 │              │                │                     │
 │   ~/  ───────┼── nas-backup ─▶│  arch-backup/       │
 │              │                │   ├── restic/  🔒   │
 │   pacman ────┼────────────────┼─▶ └── packages/     │
 └──────────────┘                └──────────┬──────────┘
        ▲                                   │
        └──────────── pkg-restore ◀─────────┘
                   (fresh install)
```

## ✨ The tools

| Script | What it does |
| :-- | :-- |
| **`nas-mount.sh`** | Mounts Time Capsule shares over AFP (`afpfs-ng`). Detects and clears dead mounts left by a crashed daemon, caps the daemon's fd limit so it can't blow up mid-backup. |
| **`nas-mount-smb.sh`** | Mounts the same shares over SMB1 (`cifs`) instead of AFP. Roughly 20x faster and survives a long restic run — see [SMB instead of AFP](#smb-instead-of-afp). Needs `sudo`. |
| **`nas-backup.sh`** | `restic` snapshot of `$HOME` with a sane exclude list, plus a copy of your pacman/AUR package lists. Watchdog aborts if the AFP daemon dies or the mount stops answering. Interactive menu or subcommands. |
| **`pkg-restore.sh`** | Rebuilds a fresh Arch install from the saved lists. Skips packages that left the repos, installs AUR packages one by one so a single broken PKGBUILD can't stop the rest. |

## 🚀 Install

```bash
git clone https://github.com/ByteMe6/capsule-restic.git
cd capsule-restic
./install.sh              # symlinks into ~/.local/bin, seeds ~/.config/nas/config
$EDITOR ~/.config/nas/config
```

**Dependencies**

```bash
sudo pacman -S restic jq cifs-utils
yay -S afpfs-ng
```

`cifs-utils` is only needed for `nas-mount-smb.sh`; `afpfs-ng` only for `nas-mount.sh`.

## ⚙️ Config

`~/.config/nas/config` — mode `0600`, never committed:

```bash
AFP_HOST="192.168.0.10"
AFP_USER="your-user"
AFP_PASS="your-password"
NAS_BASE="$HOME/nas"
```

The restic password lives in `~/.config/restic/password` and is created on the first backup.

`nas-mount-smb.sh` reads this same file — the `AFP_*` names are historic.

## 🧭 Usage

### `nas-mount.sh`

```text
nas-mount.sh                 interactive prompt
nas-mount.sh status          show what's mounted
nas-mount.sh mount  drive    mount by name, number, or 'all'
nas-mount.sh umount all
nas-mount.sh clean           clear dead mounts
```

### `nas-mount-smb.sh`

The same two shares over SMB1, for when AFP is too slow or keeps dying. Reads
the same `~/.config/nas/config`, so there is nothing new to configure. Mounts
`drive` and `ByteMe6`, clears a dead AFP mount first, and tries `sec=ntlmsspi`,
`ntlmssp`, `ntlmv2`, `ntlm` (override with `SMB_SECS=...`) until the Time
Capsule accepts one. `ntlmsspi` is the raw, non-SPNEGO NTLMSSP mode that old
Time Capsule SMB1 servers need; kernels that still ship `sec=ntlm` are the only
ones where the older flavor works at all. If the kernel log reports
`bad security option: ...`, that flavor has been dropped by the running kernel.

```text
sudo nas-mount-smb.sh mount    mount both shares over cifs
sudo nas-mount-smb.sh umount
nas-mount-smb.sh status        works as a normal user
```

`sudo` is required because `mount.cifs` refuses unprivileged mounts unless
there is an `/etc/fstab` entry. Files are still owned by you (`uid`/`gid` of
the invoking user, mode `0777`), so `nas-backup.sh` needs no changes.

### `nas-backup.sh`

```text
nas-backup.sh                interactive menu
nas-backup.sh backup         snapshot + save package lists
nas-backup.sh snapshots      list snapshots
nas-backup.sh restore        restore into a fresh directory (never over ~ by default)
nas-backup.sh diff           what changed between the last two snapshots
nas-backup.sh forget         retention: last 10 · 12 weekly · 12 monthly (dry run first)
nas-backup.sh check          verify integrity (monthly is a good habit)
nas-backup.sh prune | unlock | pkgs
```

The NAS is mounted automatically when needed.

### `pkg-restore.sh`

```text
pkg-restore.sh [dir]         default: $NAS_BASE/drive/arch-backup/packages
```

Shows a plan (available / gone from repos / AUR), asks once, then installs.
AUR failures end up in `~/pkg-restore-failed.txt`.

## 🔁 Disaster recovery in three steps

```bash
nas-mount.sh mount drive     # 1. reach the NAS
pkg-restore.sh               # 2. get your packages back
nas-backup.sh restore        # 3. get your files back
```

## 🔌 SMB instead of AFP

`afpfs-ng` 0.8.2 is single-threaded and does not cope with restic's write
pattern (many small files, create + rename, a lock refresh every five minutes).
Measured on the same Time Capsule over the same Wi-Fi link:

| Path | Throughput | Behaviour |
| :-- | --: | :-- |
| AFP via `afpfs-ng` | ~225 KiB/s | daemon dies under a long run; one 8 MiB write was enough to wedge the mount |
| SMB1 via kernel `cifs` | one order of magnitude faster | kernel retries on its own, mount survives |

So: mount with `nas-mount-smb.sh` when it matters, keep AFP as the fallback for
short operations.

`nas-backup.sh` no longer trusts the mount to answer just because it is listed
in `/proc/mounts`: before starting, and every 30 s during a backup, it probes
the mount with a hard timeout (`timeout 20 stat`). A missing `afpfsd` aborts at
once; a mount that stops answering aborts after three probes in a row (the
`MOUNT_STALL_LIMIT` / `MOUNT_PROBE_TIMEOUT` knobs). A wedged AFP mount is
cleared and the script refuses to start, telling you to remount over SMB
instead of hanging on restic's first open. All helpers that need to know
whether a path is mounted read `/proc/self/mounts` directly — `mountpoint(1)`
stats the path and blocks forever on a wedged FUSE mount.

**Ethernet beats Wi-Fi here too.** A Time Capsule on 802.11n is the bottleneck
long before the disk is.

## 🛡️ Design notes

- **Manual, not scheduled.** AFP is slow and flaky; backups run when you're watching.
- **Fail loudly.** A failed restic run never refreshes the package lists and never prints "done".
- **Local lock.** `flock` on local disk — file locking over AFP can't be trusted.
- **No overwrite surprises.** Restores go to `~/restic-restore-<date>` unless you type `yes`.

## 📄 License

[Giant Penis License (GPL)](LICENSE) — not *that* GPL.
