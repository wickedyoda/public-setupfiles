# CSA-2026-01 — Debian triage for the gl-helper implant

A Debian port of GL.iNet's `gl-helper-triage.sh` (v2.61, detector `1ed406658a7413d8…`).
It answers one question on a Debian server: **has the GL.iNet "gl-helper" implant, or the older
monitord/ulogd backdoor family, touched this machine — and if so, where?**

```bash
# read-only check, the default
sudo sh csa-2026-01-debian-triage.sh

# from a workstation, without copying anything to the host
ssh root@HOST 'sh -s -- --check' < csa-2026-01-debian-triage.sh
```

## Why a port, and what changed

The indicator set is not Debian-specific — malware does not care which distribution it lands on —
so the names, the five published SHA-256 hashes, the packer signature, the command-and-control
addresses and the backdoor family are taken from the upstream script verbatim. What had to change
is the platform underneath:

| GL.iNet / OpenWrt | Debian |
|---|---|
| overlay `upper` vs read-only `/rom` | `dpkg -V` (package checksums) and `dpkg -S` (file ownership) |
| `/etc/config`, procd init scripts | systemd units, `/etc/cron.*`, `/var/spool/cron/crontabs`, systemd timers |
| `/etc/crontabs/root`, `/etc/rc.local` | `/etc/crontab`, `/etc/cron.d`, `/etc/rc.local`, per-user crontabs |
| busybox applets replaced | binaries in `/usr/sbin` that no package ships |
| `/etc/sysupgrade.conf` keep lists | dpkg conffiles, unit `ExecStart` targets |

The overlay comparison is the one thing that cannot be reproduced: a Debian host has no
read-only base image to diff against, so package checksums take its place. That is weaker —
a tampered binary from an unowned path is invisible to `dpkg -V` — which is why the script also
checks ownership, hashes by content, and the process table.

## What it checks

1. **Marker files and directories** — `gl-helper`, `gb`, `watch.sh`, `run.sh`, `wake.sh`,
   `boot.sh`, `rtty_keep.sh`, `eco`, `eco.tmp`, `node`, `.rk1`, `gl-helper.dl`, `install.log`,
   `rn`, `wv` under `/etc/glinet/.cache`, `/etc/config/.gl`, `/etc/gl_nas/.cache`, `/.gl`,
   `/tmp/.gl`, `/var/tmp/.gl`, `/dev/shm/.gl`, and the per-user `~/.cache/gb` copies.
2. **Published hashes** — batched `sha256sum` over `/bin`, `/sbin`, `/usr/bin`, `/usr/sbin`,
   `/usr/local/{bin,sbin}`, `/tmp`, `/var/tmp`, `/dev/shm` (`--deep` adds `/root`, `/opt`,
   `/home`, `/srv`, `/var/www`).
3. **Packer signature** — the text `Node hardened executable packer` inside a real ELF. A note
   or a script that merely quotes the name does not count.
4. **Processes** — GL.iNet's own router check (`crond -i /tmp/.log`), anything executing *from* a
   malware path, the monitord/ulogd family, deleted-binary processes, and shells or netcat
   holding sockets. Matching is on the resolved executable and `argv[0]`, never on the whole
   command line: a shell that mentions the name is not the malware.
5. **Network** — live connections to `170.39.226.0/24`, `65.20.71.131`, `66.245.219.252`;
   listeners held by `sh`, `bash`, `nc` or `socat`; attacker names in `/etc/hosts` and
   `/etc/resolv.conf`.
6. **Persistence** — cron (system, `/etc/cron.d`, per-user), systemd units naming the malware or
   written since 2026-11-15 that no package ships, `rc.local`, `/etc/init.d`, `/etc/profile*`,
   shell rc files, redefined `logger()`/`comment()` wrappers, `authorized_keys`, `ld.so.preload`,
   queued `at` jobs.
7. **Binaries and package integrity** — binaries named after the malware, unowned executables
   written since the incident, and `dpkg -V` (conffiles are expected to differ and are reported
   separately from real content changes).
8. **Accounts** — extra UID-0 accounts, NOPASSWD sudo rules (root's own excluded), recent changes
   to `/etc/passwd`, `/etc/shadow`, `/etc/group`.

## Output and exit codes

Findings are labelled `IOC` (the malware is here), `REVIEW` (a human should look) and `TRACE`
(context that is not by itself suspicious).

```
0  clean, or REVIEW items only
1  IOC found — treat the host as compromised
2  --fix ran and quarantine was written
3  --fix ran but something could not be handled
4  error
```

## Options

```
--deep              also hash /root /opt /home /srv /var/www
--archive [DIR]     write evidence tar.gz to DIR (default /root)
--fix               archive first, then quarantine what is found
--json              machine-readable one-line summary on stdout
--no-color          plain text
--version, --help
```

## `--fix` never deletes

It moves marker directories, malware-named binaries and the persistence lines that name them into
`/root/csa-quarantine-<UTC>/`, keeps the original of every file it rewrites, prints each action,
and terminates processes that execute from a malware path. REVIEW items are never touched.

A quarantine is a stopgap. The implant runs commands remotely: if it was present, assume every
credential held on that host was exposed, rotate them, and rebuild the OS from verified media.

## Field notes

- **Run time is about 40 seconds** on a normal server, dominated by `dpkg -V`. Nothing is written
  outside the quarantine unless `--fix` is used.
- **REVIEW noise is real and expected** on hosts whose dpkg database has drifted (an unowned
  `/usr/sbin` helper, a vendor-modified conffile). It is a prompt to look, not a verdict; only
  `IOC` sets exit code 1.
- **`dpkg -V` cannot see an implant in an unowned path.** That is the gap the hash, packer,
  process and persistence checks exist to cover.
- Tested on Debian 12 (bookworm) and Debian 13 (trixie), amd64 and arm64, local and over
  `ssh 'sh -s -- --check'`.

## Credit

Indicators, hashes and the packer signature come from GL.iNet's `gl-helper-triage.sh` v2.61 and
the forum threads it cites. This port only changes how the platform is inspected.
