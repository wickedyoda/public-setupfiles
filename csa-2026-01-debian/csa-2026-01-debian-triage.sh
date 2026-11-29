#!/bin/sh
# shellcheck shell=sh disable=SC3043
#
# csa-2026-01-debian-triage.sh - triage a DEBIAN host for the "gl-helper" implant
# (GL.iNet incident, 2026-11-20) and for the older monitord/ulogd backdoor family.
#
# This is a port of GL.iNet's own gl-helper-triage.sh (v2.61, detector
# 1ed406658a7413d8...) to Debian. The indicator set is taken from that script
# unchanged - marker names, the five published SHA-256 hashes, the packer string,
# the command-and-control addresses and the backdoor family - because those are the
# facts, not the platform. What changes is the platform underneath:
#
#   GL.iNet / OpenWrt                     Debian
#   ------------------------------------  --------------------------------------------
#   overlay upper vs read-only /rom       dpkg -V (package checksums) + dpkg -S owner
#   /etc/config, /etc/init.d, procd       /etc (systemd units, cron, PAM, sshd)
#   /etc/crontabs/root, /etc/rc.local     /etc/cron.*, /var/spool/cron/crontabs, timers
#   busybox applets replaced              binaries that belong to no package
#   /etc/sysupgrade.conf keep lists       dpkg conffiles + systemd unit ExecStart
#
# Usage, run as root on the host:
#
#   sh csa-2026-01-debian-triage.sh              read-only check (default)
#   sh csa-2026-01-debian-triage.sh --deep       also hash outside /usr (slower)
#   sh csa-2026-01-debian-triage.sh --archive    write evidence tar.gz to /root
#   sh csa-2026-01-debian-triage.sh --fix        archive, then quarantine what is found
#   sh csa-2026-01-debian-triage.sh --json       machine-readable summary on stdout
#
# From a workstation:
#   ssh root@HOST 'sh -s -- --check' < csa-2026-01-debian-triage.sh
#
# Exit codes: 0 clean | 1 IOC found | 2 fixed, quarantine written | 3 fix incomplete | 4 error
#
# --fix never deletes. It moves marker directories, known-hash binaries and the
# persistence lines that name them into /root/csa-quarantine-<timestamp>/, prints
# every action, and leaves REVIEW items untouched. A reinstall remains the only
# trustworthy answer for a confirmed infection.

VERSION=1.0
RELEASED='2026-11-28'
UPSTREAM='gl-helper-triage.sh v2.61 (GL.iNet, detector 1ed406658a7413d8)'

# ---------------------------------------------------------------- indicators
# Verbatim from the upstream script: the malware's own names and directories.
MARKER_DIRS="/etc/glinet/.cache /etc/config/.gl /etc/gl_nas/.cache /.gl"
MARKER_DIRS_ALT="/tmp/.gl /var/tmp/.gl /dev/shm/.gl"
MARKER_FILES="gl-helper gb watch.sh run.sh wake.sh boot.sh rtty_keep.sh eco eco.tmp node .u .wc install.log .rk1 gl-helper.dl rn wv"

# The programs and the installer, as published on GL.iNet's forum.
GLH_SHAS='795ccb39fe2fc7f96bfe0bd8e1ffaf718382988a77c94d0260e5d11d95f6a347
29d2c70d36b5713d4e6523514ee49d0198a8e8aff4ca02ca86ac429dee908be3
eab746b6dafc69f829ab23c11bcc80cb6b2f9206f159173e52d3e7c2083b0d7f
53ba45b9ef490a0200323d582630fa4eb2dad07c0e9adeaa50071d68f63267ca
36e04e10b4667e59b0a3a25147b032dc038c5a9971a7df88be80f8882e30dd87'

# gl-helper and its downloader are wrapped in a packer that names itself in clear text.
GLH_PACKER='Node hardened executable packer'

IOC_RE='(^|[^-[:alnum:]_.])gl-helper([^-[:alnum:]_.]|$)|/\.gl(/|[^-[:alnum:]_.]|$)|/\.cache/gb|/\.cache/(watch|run|wake|boot|rtty_keep)\.sh|gl_nas/\.cache|glinet/\.cache/(\.rk1|eco(\.tmp)?|node|gl-helper\.dl)([^-[:alnum:]_.]|$)'

# GL.iNet's own quick check for routers, and the remote shell users reported.
PROC_RE='crond -i /tmp/\.log'
SHELL_NET='170\.39\.226\.'
SHELL_RE="170\.39\.226\.|/tmp/f([ ;|>]|\$)"
TOOL_RE='(^|[ /])(nc|netcat|socat) |/bin/sh -i|mkfifo'

# Addresses recorded from a KVM taken over on 2026-11-19, plus the attacker's fallback name.
KVM_IP_RE='65\.20\.71\.131|66\.245\.219\.252|gl-inet\.top'

# Older backdoor family (monitord / ulogd / ujaild), documented on GL-AX1800, GL-X2000,
# GL-MT3000 and on 49 routers managed by RemoteToHome.
BD_RE='monitord|/bin/ulogd|ujaild|adguardns|adsanalypro|lede-openproject|adxinsight|openwrt-project'
BD_FILES="monitord ulogd ujaild"
BD_HOST_RE='adguardns\.(com|org)|adsanalypro\.com|lede-openproject\.org|adxinsight\.com|openwrt-project\.org'

# Debian surfaces where persistence hides.
CRON_PATHS="/etc/crontab /etc/cron.d /etc/cron.hourly /etc/cron.daily /etc/cron.weekly /etc/cron.monthly /var/spool/cron/crontabs"
PROFILE_PATHS="/etc/profile /etc/profile.d /etc/bash.bashrc /etc/environment"
INIT_PATHS="/etc/rc.local /etc/init.d"
UNIT_DIRS="/etc/systemd/system /lib/systemd/system /usr/lib/systemd/system"
SHELL_RC=".bashrc .bash_profile .profile .bash_login .zshrc .config/fish/config.fish"
EXEC_DIRS="/bin /sbin /usr/bin /usr/sbin /usr/local/bin /usr/local/sbin"
TMP_DIRS="/tmp /var/tmp /dev/shm"
DEEP_DIRS="/root /opt /home /srv /var/www"

# ---------------------------------------------------------------- output
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
	B=$(printf '\033[1m') D=$(printf '\033[2m') R=$(printf '\033[0m')
	RED=$(printf '\033[31m') GRN=$(printf '\033[32m') YEL=$(printf '\033[33m') CYA=$(printf '\033[36m')
else
	B= D= R= RED= GRN= YEL= CYA=
fi

IOC_N=0 REVIEW_N=0 TRACE_N=0
JSON=${JSON:-0}

say() { printf '%s\n' "$*"; }
section() { printf '\n%s== %s%s\n' "$B" "$*" "$R"; }
kv() { printf '   %s%-14s%s %s\n' "$D" "$1" "$R" "$2"; }
ioc() { IOC_N=$((IOC_N+1)); printf '   %sIOC%s      %s\n' "$RED" "$R" "$*"; }
review() { REVIEW_N=$((REVIEW_N+1)); printf '   %sREVIEW%s   %s\n' "$YEL" "$R" "$*"; }
trace() { TRACE_N=$((TRACE_N+1)); printf '   %sTRACE%s    %s\n' "$CYA" "$R" "$*"; }
ok() { printf '   %sok%s       %s\n' "$GRN" "$R" "$*"; }
die() { printf '%sERROR:%s %s\n' "$RED" "$R" "$*" >&2; exit 4; }

have() { command -v "$1" >/dev/null 2>&1; }
exists() { [ -e "$1" ] || [ -L "$1" ]; }

# Hash a file, print short sha256.
sha() { sha256sum "$1" 2>/dev/null | cut -c1-64; }
known_sha() { printf '%s\n' "$GLH_SHAS" | grep -qxF "$1"; }

# ---------------------------------------------------------------- host facts
host_facts() {
	section "Host"
	kv hostname "$(hostname 2>/dev/null)"
	if [ -r /etc/os-release ]; then
		kv os "$(. /etc/os-release; printf '%s' "${PRETTY_NAME:-unknown}")"
	fi
	kv kernel "$(uname -sr 2>/dev/null)"
	kv arch "$(uname -m 2>/dev/null)"
	kv uptime "$(uptime -p 2>/dev/null | sed 's/^up //')"
	kv upstream "$UPSTREAM"
	kv detector "csa-2026-01-debian-triage $VERSION ($RELEASED)"
}

# ---------------------------------------------------------------- 1. markers
check_markers() {
	section "Marker files and directories"
	local found=0 d f p u home
	for d in $MARKER_DIRS $MARKER_DIRS_ALT; do
		[ -d "$d" ] || continue
		found=1
		ioc "malware directory present: $d"
		for p in $MARKER_FILES; do
			[ -e "$d/$p" ] || [ -L "$d/$p" ] || continue
			f=$(sha "$d/$p")
			if [ -n "$f" ] && known_sha "$f"; then
				ioc "  $d/$p — published malware hash $f"
			else
				ioc "  $d/$p — ${f:-unhashable}"
			fi
		done
	done
	# Per-user copies the installer writes into a home directory.
	for home in /root /home/*; do
		[ -d "$home" ] || continue
		for p in .cache/gb .cache/watch.sh .cache/run.sh .cache/wake.sh .cache/boot.sh .cache/rtty_keep.sh .gl; do
			[ -e "$home/$p" ] || continue
			found=1
			ioc "malware path in home: $home/$p ($(sha "$home/$p"))"
		done
	done
	[ "$found" = 1 ] || ok "no marker directory or marker file found"
}

# ---------------------------------------------------------------- 2. hashes
# One batched sha256sum pass. Per-file calls cost minutes on a real server and the
# whole point is that this runs on a live host without disturbing it.
check_hashes() {
	section "Published malware hashes"
	local dirs="$EXEC_DIRS $TMP_DIRS" hits=0 n=0 line h f
	[ "$DEEP" = 1 ] && dirs="$dirs $DEEP_DIRS"
	SCAN_LIST=$TMPW/hashes.txt
	: >"$SCAN_LIST"
	for d in $dirs; do
		[ -d "$d" ] || continue
		find "$d" -maxdepth 2 -type f -size -20M 2>/dev/null >>"$SCAN_LIST"
	done
	n=$(wc -l <"$SCAN_LIST" 2>/dev/null || echo 0)
	if [ "$n" -gt 0 ]; then
		# shellcheck disable=SC2046
		tr '\n' '\0' <"$SCAN_LIST" | xargs -0 -r sha256sum 2>/dev/null >"$TMPW/sha.txt"
		while IFS= read -r line; do
			h=${line%% *} f=${line#*  }
			if known_sha "$h"; then
				hits=$((hits+1))
				ioc "published malware hash: $f ($h)"
			fi
		done <"$TMPW/sha.txt"
	fi
	[ "$hits" = 0 ] && ok "no file matches a published hash ($n files hashed)"
}

# ---------------------------------------------------------------- 3. packer
check_packer() {
	section "Packer signature"
	local dirs="$EXEC_DIRS $TMP_DIRS" f hits=0 n=0 list
	[ "$DEEP" = 1 ] && dirs="$dirs $DEEP_DIRS"
	list=$TMPW/packer.txt
	: >"$list"
	for d in $dirs; do
		[ -d "$d" ] || continue
		find "$d" -maxdepth 2 -type f -size -20M -exec grep -laF "$GLH_PACKER" {} + 2>/dev/null >>"$list"
	done
	n=$(wc -l <"$list" 2>/dev/null || echo 0)
	while IFS= read -r f; do
		[ -n "$f" ] || continue
		# only a real program counts: the packer names itself inside ELF files.
		# A note or a text that quotes the name does not.
		[ "$(head -c 4 "$f" 2>/dev/null | od -An -c 2>/dev/null | tr -d ' \n')" = '177ELF' ] || continue
		hits=$((hits+1))
		ioc "packer text '$GLH_PACKER' inside $f ($(sha "$f"))"
	done <"$list"
	[ "$hits" = 0 ] && ok "no ELF carries the malware packer's signature ($n candidate file(s))"
}

# ---------------------------------------------------------------- 4. processes
check_procs() {
	section "Processes"
	local hit=0 line pid comm exe
	if ps -eo args 2>/dev/null | grep -qE "$PROC_RE"; then
		hit=1; ioc "process matching GL.iNet's router check: $(ps -eo pid,args | grep -E "$PROC_RE" | grep -v grep | head -n 3 | tr '\n' ' ')"
	fi
	for pid in /proc/[0-9]*; do
		[ -r "$pid/cmdline" ] || continue
		line=$(tr '\0' ' ' <"$pid/cmdline" 2>/dev/null)
		[ -n "$line" ] || continue
		# The executable path and argv[0] decide, not the whole command line: a shell that
		# merely mentions the name (an editor, a grep, this script) is not the malware.
		exe=$(readlink "$pid/exe" 2>/dev/null)
		argv0=$(tr '\0' '\n' <"$pid/cmdline" 2>/dev/null | head -n 1)
		case "$exe$argv0" in
			*gl-helper* | *"/.gl"* | *"/.cache/gb"* | *"/.cache/watch.sh"* | *"/.cache/run.sh"* | *"/.cache/wake.sh"* | *"/.cache/boot.sh"* | *"/.cache/rtty_keep.sh"*)
				hit=1; ioc "process running from a malware path: ${pid#/proc/} ${exe:-$argv0}" ;;
		esac
		case "$exe$argv0" in
			*monitord* | *ujaild* | */bin/ulogd)
				hit=1; ioc "process from the monitord/ulogd family: ${pid#/proc/} ${exe:-$argv0}" ;;
		esac
		exe=$(readlink "$pid/exe" 2>/dev/null)
		case $exe in
			*" (deleted)") trace "process running a deleted binary: ${pid#/proc/} ${exe% (deleted)}" ;;
		esac
	done
	# A shell or tool holding a socket, as GL.iNet's staff recommends checking.
	if ps -eo pid,args 2>/dev/null | grep -E "$TOOL_RE" | grep -v grep | grep -qvE 'csa-2026-01'; then
		trace "shell/nc/socat/mkfifo processes present — review: $(ps -eo pid,args | grep -E "$TOOL_RE" | grep -v grep | head -n 3 | tr '\n' ' ')"
	fi
	[ "$hit" = 0 ] && ok "no IOC process found"
}

# ---------------------------------------------------------------- 5. network
check_net() {
	section "Network"
	local hit=0 out
	if have ss; then
		out=$(ss -tunap 2>/dev/null | grep -E "$SHELL_NET|65\.20\.71\.131|66\.245\.219\.252")
		if [ -n "$out" ]; then hit=1; ioc "connection to a known attacker address:"; printf '%s\n' "$out" | sed 's/^/              /'; fi
		# A listening shell is a red flag on a server.
		out=$(ss -tlnp 2>/dev/null | grep -E 'users:\(\("(sh|bash|nc|socat|ncat)"')
		if [ -n "$out" ]; then hit=1; ioc "listening socket held by a shell or netcat:"; printf '%s\n' "$out" | sed 's/^/              /'; fi
	fi
	if [ -r /etc/resolv.conf ] && grep -qE "$BD_HOST_RE" /etc/resolv.conf 2>/dev/null; then
		hit=1; ioc "backdoor server name in /etc/resolv.conf"
	fi
	if [ -r /etc/hosts ] && grep -qE "$BD_HOST_RE|$KVM_IP_RE" /etc/hosts 2>/dev/null; then
		hit=1; ioc "attacker name/address in /etc/hosts"
	fi
	[ "$hit" = 0 ] && ok "no connection to a known attacker address, no shell holding a listener"
	# Domain mentions are only worth review: an owner who blocks them names them too.
	if grep -rqlE "$BD_HOST_RE" /etc /var/spool 2>/dev/null | head -n 5 | grep -q .; then
		review "backdoor server names appear in config files: $(grep -rlE "$BD_HOST_RE" /etc /var/spool 2>/dev/null | head -n 5 | tr '\n' ' ')"
	fi
}

# ---------------------------------------------------------------- 6. persistence
check_persist() {
	section "Persistence"
	local hit=0 f line
	# cron
	for f in $CRON_PATHS; do
		[ -e "$f" ] || continue
		if [ -d "$f" ]; then
			line=$(grep -rlE "$IOC_RE" "$f" 2>/dev/null | head -n 5)
		else
			line=$(grep -lE "$IOC_RE" "$f" 2>/dev/null)
		fi
		if [ -n "$line" ]; then hit=1; ioc "cron entry naming the malware: $line"; fi
	done
	# systemd units
	for f in $(printf '%s\n' $UNIT_DIRS | while IFS= read -r d; do readlink -f "$d" 2>/dev/null; done | sort -u); do
		[ -d "$f" ] || continue
		line=$(grep -rlE "$IOC_RE|$BD_RE" "$f" 2>/dev/null | head -n 5)
		if [ -n "$line" ]; then hit=1; ioc "systemd unit naming the malware: $line"; fi
		# Only units no package owns: docker.service and telegraf.service appearing after an
		# install is the package manager doing its job, not a finding.
		line=$(find "$f" -maxdepth 1 -name '*.service' -newermt '2026-11-15' 2>/dev/null)
		for u in $line; do
			have dpkg && dpkg -S "$u" >/dev/null 2>&1 && continue
			# Some packages ship the unit elsewhere and copy it in from postinst
			# (telegraf keeps it at /usr/lib/telegraf/scripts/). A same-named unit
			# under /usr/lib or /usr/share explains the file.
			if find /usr/lib /usr/share -maxdepth 4 -name "${u##*/}" 2>/dev/null | grep -qvF "$u"; then
				continue
			fi
			review "systemd unit written since 2026-11-15 that no package ships: $u"
		done
	done
	# shell rc, profile, environment
	for f in $PROFILE_PATHS $INIT_PATHS; do
		[ -e "$f" ] || continue
		if [ -d "$f" ]; then line=$(grep -rlE "$IOC_RE|$BD_RE" "$f" 2>/dev/null | head -n 5); else line=$(grep -lE "$IOC_RE|$BD_RE" "$f" 2>/dev/null); fi
		[ -n "$line" ] && { hit=1; ioc "profile/init file naming the malware: $line"; }
	done
	for f in $(printf '%s\n' /root "$HOME" /home/* | sort -u); do
		[ -d "$f" ] || continue
		for line in $SHELL_RC; do
			[ -f "$f/$line" ] || continue
			if grep -qE "$IOC_RE|$BD_RE" "$f/$line" 2>/dev/null; then
				hit=1; ioc "shell rc naming the malware: $f/$line"
			fi
		done
		# injected function wrappers are how the implant survives without a file of its own
		if [ -f "$f/.bashrc" ] && grep -qE '(^|[[:space:];&|])(function[[:space:]]+)?(logger|comment)[[:space:]]*\(\)' "$f/.bashrc" 2>/dev/null; then
			review "logger()/comment() redefined in $f/.bashrc — review by hand"
		fi
		# ssh keys added since the incident
		if [ -f "$f/.ssh/authorized_keys" ]; then
			line=$(find "$f/.ssh/authorized_keys" -newermt '2026-11-15' 2>/dev/null)
			[ -n "$line" ] && review "authorized_keys modified since 2026-11-15 — review: $f/.ssh/authorized_keys"
			grep -qE "$IOC_RE" "$f/.ssh/authorized_keys" 2>/dev/null && { hit=1; ioc "malware path referenced in $f/.ssh/authorized_keys"; }
		fi
	done
	# ld.so.preload is a classic, and the content decides
	if [ -s /etc/ld.so.preload ]; then
		review "/etc/ld.so.preload is not empty: $(tr '\n' ' ' </etc/ld.so.preload)"
	fi
	# at jobs
	if have atq; then
		line=$(atq 2>/dev/null | head -n 3)
		[ -n "$line" ] && trace "at jobs queued: $(printf '%s' "$line" | tr '\n' ' ')"
	fi
	[ "$hit" = 0 ] && ok "no persistence entry naming the malware"
}

# ---------------------------------------------------------------- 7. binaries
check_binaries() {
	section "Binaries and package integrity"
	local f owner hits=0 recent
	for f in $EXEC_DIRS; do
		[ -d "$f" ] || continue
		for owner in "$f"/*; do
			[ -f "$owner" ] && [ ! -L "$owner" ] || continue
			case ${owner##*/} in
				monitord|ulogd|ujaild|gl-helper|gb)
					hits=$((hits+1)); ioc "binary with a malware/backdoor name: $owner ($(sha "$owner"))" ;;
			esac
		done
	done
	# A program in a system directory that belongs to no package is worth review. Only
	# files touched since the incident are checked: walking every package owner on a live
	# server costs minutes and proves nothing about a binary from 2019.
	if have dpkg; then
		recent=$(find $EXEC_DIRS -maxdepth 1 -type f -newermt '2026-11-15' ! -path '/usr/local/*' 2>/dev/null)
		for owner in $recent; do
			dpkg -S "$owner" >/dev/null 2>&1 || review "no package owns $owner (written since 2026-11-15)"
		done
		[ -n "$recent" ] || ok "no system binary written since 2026-11-15"
	fi
	# dpkg -V: files whose content no longer matches the package
	if have dpkg; then
		local changed
		local all conf real n
		all=$(timeout 180 dpkg -V 2>/dev/null)
		conf=$(printf '%s\n' "$all" | awk '$2 == "c" { c++ } END { print c+0 }')
		# "c" marks a conffile: an edited /etc file is normal and proves nothing.
		real=$(printf '%s\n' "$all" | awk '$2 != "c" && NF > 1 { print }' | head -n 40)
		if [ -n "$real" ]; then
			n=$(printf '%s\n' "$real" | wc -l)
			review "$n non-conffile package file(s) differ from their checksum (dpkg -V) — top:$(
				printf '%s\n' "$real" | head -n 5 | awk '{print $NF}' | tr '\n' ' ')"
			printf '%s\n' "$real" | head -n 10 | sed 's/^/              /'
		else
			ok "dpkg -V: no non-conffile change ($conf conffile(s) edited, which is normal)"
		fi
	fi
	[ "$hits" = 0 ] || true
}

# ---------------------------------------------------------------- 8. accounts
check_accounts() {
	section "Accounts"
	local hit=0 line
	line=$(awk -F: '$3 == 0 { print $1 }' /etc/passwd 2>/dev/null | grep -vx root)
	[ -n "$line" ] && { hit=1; ioc "additional UID-0 account(s): $(printf '%s' "$line" | tr '\n' ' ')"; }
	line=$(awk -F: '$3 >= 1000 && $7 !~ /(nologin|false)$/ { print $1"("$3")" }' /etc/passwd 2>/dev/null | tr '\n' ' ')
	[ -n "$line" ] && trace "interactive accounts: $line"
	if [ -f /etc/sudoers ]; then
		line=$(grep -hE '^[^#].*NOPASSWD' /etc/sudoers /etc/sudoers.d/* 2>/dev/null | grep -vE '^root[[:space:]]' | head -n 5)
		[ -n "$line" ] && review "NOPASSWD sudo rule(s) — review: $(printf '%s' "$line" | tr '\n' ' ')"
	fi
	line=$(find /etc/passwd /etc/shadow /etc/group -newermt '2026-11-15' 2>/dev/null)
	[ -n "$line" ] && review "account database modified since 2026-11-15 — review: $(printf '%s' "$line" | tr '\n' ' ')"
	[ "$hit" = 0 ] && ok "no additional UID-0 account"
}

# ---------------------------------------------------------------- archive
archive() {
	local out=$1 ts dest
	ts=$(date -u +%Y%m%dT%H%M%SZ)
	[ -n "$out" ] || out=/root
	[ -d "$out" ] || mkdir -p "$out" 2>/dev/null || die "cannot create $out"
	dest=$out/csa-2026-01-debian-$ts
	mkdir -p "$dest" || die "cannot create $dest"
	say ""
	say "Collecting evidence into $dest ..."
	{
		echo "host: $(hostname)"
		echo "date: $(date -u +%FT%TZ)"
		echo "detector: csa-2026-01-debian-triage $VERSION"
		echo "upstream: $UPSTREAM"
	} >"$dest/host.txt"
	ps -eo pid,ppid,user,args >"$dest/ps.txt" 2>/dev/null
	ss -tunap >"$dest/sockets.txt" 2>/dev/null
	ss -tlnp >"$dest/listeners.txt" 2>/dev/null
	cp /etc/passwd /etc/group /etc/hosts /etc/resolv.conf "$dest/" 2>/dev/null
	cp /etc/crontab "$dest/crontab" 2>/dev/null
	[ -d /etc/cron.d ] && ls -la /etc/cron.d >"$dest/cron.d.txt" 2>/dev/null
	[ -d /var/spool/cron/crontabs ] && ls -la /var/spool/cron/crontabs >"$dest/crontabs.txt" 2>/dev/null
	systemctl list-units --type=service --state=running --no-legend >"$dest/services.txt" 2>/dev/null
	systemctl list-timers --all --no-legend >"$dest/timers.txt" 2>/dev/null
	dpkg -l >"$dest/packages.txt" 2>/dev/null
	dpkg -V >"$dest/dpkg-verify.txt" 2>/dev/null
	find /etc/glinet /etc/config/.gl /tmp/.gl -maxdepth 3 -ls >"$dest/markers.txt" 2>/dev/null
	journalctl -q --since '2026-11-15' -o short-iso >"$dest/journal-recent.txt" 2>/dev/null
	tar czf "$out/csa-2026-01-debian-$ts.tar.gz" -C "$out" "csa-2026-01-debian-$ts" 2>/dev/null ||
		die "tar failed"
	sha256sum "$out/csa-2026-01-debian-$ts.tar.gz" >"$out/csa-2026-01-debian-$ts.tar.gz.sha256"
	say "  archive: $out/csa-2026-01-debian-$ts.tar.gz"
	say "  sha256:  $(cut -d' ' -f1 "$out/csa-2026-01-debian-$ts.tar.gz.sha256")"
	ARCHIVE_PATH=$out/csa-2026-01-debian-$ts.tar.gz
}

# ---------------------------------------------------------------- fix
fix() {
	local q f d line changed=0
	q=/root/csa-quarantine-$(date -u +%Y%m%dT%H%M%SZ)
	mkdir -p "$q" || die "cannot create $q"
	say ""
	say "${B}Quarantine${R} into $q (nothing is deleted)"
	mkdir -p "$q/files" "$q/etc"
	# marker directories and files
	for d in $MARKER_DIRS $MARKER_DIRS_ALT; do
		[ -d "$d" ] || continue
		mv "$d" "$q/files/$(printf '%s' "$d" | tr '/' '_')" 2>/dev/null && { say "  moved $d"; changed=1; }
	done
	for f in /root /home/*; do
		[ -d "$f" ] || continue
		for d in .cache/gb .cache/watch.sh .cache/run.sh .cache/wake.sh .cache/boot.sh .cache/rtty_keep.sh .gl; do
			[ -e "$f/$d" ] || continue
			mv "$f/$d" "$q/files/$(printf '%s_%s' "$f" "$d" | tr '/' '_')" 2>/dev/null && { say "  moved $f/$d"; changed=1; }
		done
	done
	# persistence lines that name the malware
	for f in /etc/crontab $(find /etc/cron.d /var/spool/cron/crontabs -type f 2>/dev/null); do
		[ -f "$f" ] || continue
		if grep -qE "$IOC_RE" "$f" 2>/dev/null; then
			cp -a "$f" "$q/etc/$(printf '%s' "$f" | tr '/' '_')" 2>/dev/null
			# grep -v exits 1 when it removes every line, so this must not sit behind &&
			# a failed grep would leave the malware line in place while reporting success.
			grep -vE "$IOC_RE" "$f" >"$f.csa-tmp" 2>/dev/null
			rc=$?
			if [ "$rc" = 0 ] || [ "$rc" = 1 ]; then
				cat "$f.csa-tmp" >"$f"
				rm -f "$f.csa-tmp"
				say "  cleaned malware line(s) from $f (original kept in $q)"
				changed=1
			else
				say "  could not rewrite $f (grep exit $rc) — reported, not changed"
			fi
		fi
	done
	# known-hash binaries and backdoor names
	for d in $EXEC_DIRS $TMP_DIRS; do
		[ -d "$d" ] || continue
		for f in "$d"/*; do
			[ -f "$f" ] && [ ! -L "$f" ] || continue
			case ${f##*/} in monitord|ulogd|ujaild|gl-helper|gb) ;; *) continue ;; esac
			mv "$f" "$q/files/$(printf '%s' "$f" | tr '/' '_')" 2>/dev/null && { say "  moved $f"; changed=1; }
		done
	done
	# Kill processes that run FROM the malware's paths. The test is the resolved
	# executable and argv[0]; a command line that merely contains the name — this script,
	# an editor, a grep — must never be signalled. Self and parent are excluded outright.
	for d in /proc/[0-9]*; do
		pid=${d#/proc/}
		[ "$pid" = "$$" ] && continue
		[ "$pid" = "$PPID" ] && continue
		pex=$(readlink "$d/exe" 2>/dev/null)
		pav=$(tr '\0' '\n' <"$d/cmdline" 2>/dev/null | head -n 1)
		case "$pex$pav" in
			*gl-helper* | *"/.gl"* | *"/.cache/gb"* | *"/.cache/watch.sh"* | *"/.cache/run.sh"*)
				kill -TERM "$pid" 2>/dev/null && { say "  sent TERM to $pid (${pex:-$pav})"; changed=1; }
				;;
		esac
	done
	if [ "$changed" = 0 ]; then
		say "  nothing to quarantine"
		return 0
	fi
	say ""
	say "${YEL}A quarantine is a stopgap, not a cure.${R} The implant runs commands remotely; if it was"
	say "here, assume credentials held on this host were exposed. Rotate keys, then reinstall"
	say "the OS from verified media. $q holds everything that was removed."
	return 2
}

# ---------------------------------------------------------------- summary
summary() {
	section "Result"
	if [ "$IOC_N" -gt 0 ]; then
		printf '   %sINFECTED%s  %s indicator(s), %s for review, %s trace(s)\n' "$RED" "$R" "$IOC_N" "$REVIEW_N" "$TRACE_N"
		say "   Treat the host as compromised: isolate it, collect the archive, then rebuild."
		RC=1
	elif [ "$TRACE_N" -gt 0 ] || [ "$REVIEW_N" -gt 0 ]; then
		printf '   %sREVIEW%s    no IOC, %s item(s) need a human eye, %s trace(s)\n' "$YEL" "$R" "$REVIEW_N" "$TRACE_N"
		RC=0
	else
		printf '   %sCLEAN%s     no indicator of the gl-helper implant or the monitord/ulogd family\n' "$GRN" "$R"
		RC=0
	fi
	if [ "$JSON" = 1 ]; then
		printf '{"host":"%s","version":"%s","ioc":%s,"review":%s,"trace":%s,"verdict":"%s"}\n' \
			"$(hostname)" "$VERSION" "$IOC_N" "$REVIEW_N" "$TRACE_N" \
			"$([ "$IOC_N" -gt 0 ] && echo infected || echo clean)"
	fi
}

usage() {
	cat <<EOF
csa-2026-01-debian-triage.sh $VERSION — gl-helper triage for Debian hosts

  sh $0                 read-only check (default)
  sh $0 --deep          also scan /root /opt /home /srv /var/www for hashes and packer
  sh $0 --archive [DIR] write evidence tar.gz (default /root)
  sh $0 --fix           archive first, then quarantine; never deletes
  sh $0 --json          machine-readable summary
  sh $0 --no-color      plain text
  sh $0 --version

Indicators come from GL.iNet's gl-helper-triage.sh v2.61; this port replaces the
overlay/base-image comparison with dpkg integrity and Debian persistence surfaces.

Exit: 0 clean or review | 1 IOC found | 2 fixed | 3 fix incomplete | 4 error
EOF
}

# ---------------------------------------------------------------- main
DEEP=0 ARCHIVE=0 DO_FIX=0 ARCHIVE_DIR= ARCHIVE_PATH=
while [ $# -gt 0 ]; do
	case $1 in
		--deep) DEEP=1 ;;
		--archive) ARCHIVE=1; [ -n "${2:-}" ] && case $2 in -*) ;; *) ARCHIVE_DIR=$2; shift ;; esac ;;
		--fix) DO_FIX=1; ARCHIVE=1 ;;
		--json) JSON=1 ;;
		--no-color) B= D= R= RED= GRN= YEL= CYA= ;;
		--version) echo "csa-2026-01-debian-triage $VERSION ($RELEASED)"; exit 0 ;;
		--help | -h) usage; exit 0 ;;
		*) die "unknown option: $1 (try --help)" ;;
	esac
	shift
done

[ "$(id -u)" = 0 ] || die "run as root: the indicator paths are not world-readable"

TMPW=$(mktemp -d "${TMPDIR:-/tmp}/csa-triage.XXXXXX") || die "cannot create a temporary directory"
trap 'rm -rf "$TMPW"' EXIT INT TERM HUP

say "${B}csa-2026-01-debian triage $VERSION${R} ${D}(upstream $UPSTREAM)${R}"
say "${D}$(date -u +%FT%TZ) on $(hostname)${R}"

host_facts
check_markers
check_hashes
check_packer
check_procs
check_net
check_persist
check_binaries
check_accounts

RC=0
summary

if [ "$ARCHIVE" = 1 ]; then
	archive "$ARCHIVE_DIR"
fi
if [ "$DO_FIX" = 1 ]; then
	if [ "$IOC_N" -eq 0 ]; then
		say ""
		say "Nothing to fix: no IOC was found."
	else
		fix
		FIXRC=$?
		[ "$FIXRC" = 2 ] && RC=2
	fi
fi

exit "$RC"
