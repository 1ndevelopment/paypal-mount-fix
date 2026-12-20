#!/system/bin/sh
# Fix PayPal anti-tamper crash caused by visible module mounts on KernelSU.
# Targets Magic Mount-rs + bindhosts (ksud kernel umount / mode 10).
# Usage: su -c 'sh fix-paypal.sh'

set -u

PKG=com.paypal.android.p2pmobile
KSUD=/data/adb/ksud
[ -x "$KSUD" ] || KSUD=/data/adb/ksu/bin/ksud

MM_DIR=/data/adb/magic_mount
MM_CONFIG=$MM_DIR/config.toml
UMOUNT_LIST=$MM_DIR/umount.list
MM_MODULE=/data/adb/modules/magic_mount_rs

BH_DIR=/data/adb/modules/bindhosts
BH_HOSTS=$BH_DIR/system/etc/hosts
BH_MODE=$BH_DIR/mode.sh
BH_PROP=$BH_DIR/module.prop
HOSTS=/system/etc/hosts

LOCK_FILE=/data/adb/paypal_mount_fix.lock

die() {
	echo "ERROR: $*" >&2
	exit 1
}

warn() {
	echo "WARN: $*" >&2
}

# Refuse to run on anything other than a live KernelSU kernel with the umount API.
[ "$(id -u)" = 0 ] || die "Run as root: su -c 'sh $0'"
[ -x "$KSUD" ] || die "KernelSU ksud not found"

ksu_ver=$("$KSUD" debug version 2>/dev/null | sed -n 's/^Kernel Version: //p')
case "$ksu_ver" in
	''|*[!0-9]*) die "KernelSU is not active (got '$ksu_ver'); refusing" ;;
esac
[ "$ksu_ver" -gt 0 ] || die "KernelSU is not active (version $ksu_ver); refusing"
if "$KSUD" debug info 2>/dev/null | grep -q '^late_load: true$'; then
	die "KernelSU late-load mode is not supported; refusing"
fi

"$KSUD" kernel 2>&1 | grep -q 'umount' ||
	die "KernelSU kernel umount API not available; refusing"

# Require the supported Magic Mount-rs metamodule and a KSU-backed config.
if ! { [ -f "$MM_MODULE/module.prop" ] && [ ! -L "$MM_MODULE/module.prop" ] &&
	grep -q '^id=magic_mount_rs$' "$MM_MODULE/module.prop"; }; then
	die "Magic Mount-rs module not installed at $MM_MODULE"
fi
[ ! -f "$MM_MODULE/disable" ] && [ ! -f "$MM_MODULE/remove" ] ||
	die "Magic Mount-rs is disabled or marked for removal"
[ -d "$MM_DIR" ] || die "Magic Mount-rs config directory not found: $MM_DIR"
[ -f "$MM_CONFIG" ] && [ ! -L "$MM_CONFIG" ] ||
	die "Magic Mount-rs config missing or not a regular file: $MM_CONFIG"
[ -r "$MM_CONFIG" ] && [ -w "$MM_CONFIG" ] ||
	die "Magic Mount-rs config is not readable/writable: $MM_CONFIG"

if grep -Eq '^[[:space:]]*mountsource[[:space:]]*=' "$MM_CONFIG"; then
	grep -Eq '^[[:space:]]*mountsource[[:space:]]*=[[:space:]]*("KSU"|'\''KSU'\'')([[:space:]]*(#.*)?)?$' "$MM_CONFIG" ||
		die "Magic Mount-rs mountsource is not KSU; refusing to edit config"
fi

umount_entries=$(grep -Ec '^[[:space:]]*umount[[:space:]]*=' "$MM_CONFIG" || true)
[ "$umount_entries" -le 1 ] ||
	die "Magic Mount-rs config has multiple umount keys; refusing to edit"
if [ "$umount_entries" -eq 1 ]; then
	grep -Eq '^[[:space:]]*umount[[:space:]]*=[[:space:]]*(true|false)[[:space:]]*(#.*)?$' "$MM_CONFIG" ||
		die "Magic Mount-rs config has an unexpected umount value; refusing to edit"
fi

# Serialize runs when flock is available so two repairs cannot stack mounts.
if command -v flock >/dev/null 2>&1; then
	exec 9>"$LOCK_FILE" || die "cannot open lock file: $LOCK_FILE"
	flock -n 9 || die "another instance is already running"
fi

# 1. Make Magic Mount-rs register its mounts with KernelSU on future boots.
if grep -Eq '^[[:space:]]*umount[[:space:]]*=[[:space:]]*true([[:space:]]|$)' "$MM_CONFIG"; then
	echo "Magic Mount-rs: umount = true already set"
else
	backup="$MM_CONFIG.bak-$(date +%Y%m%d%H%M%S)"
	cp -p "$MM_CONFIG" "$backup" || die "failed to back up $MM_CONFIG"
	tmp="$MM_CONFIG.tmp.$$"
	cp -p "$MM_CONFIG" "$tmp" || { rm -f "$tmp"; die "failed to prepare config edit"; }
	if [ "$umount_entries" -eq 1 ]; then
		sed -E 's/^[[:space:]]*umount[[:space:]]*=.*/umount = true/' "$MM_CONFIG" > "$tmp" ||
			{ rm -f "$tmp"; die "failed to write updated config"; }
	else
		printf '\numount = true\n' >> "$tmp" ||
			{ rm -f "$tmp"; die "failed to write updated config"; }
	fi
		mv -f "$tmp" "$MM_CONFIG" || { rm -f "$tmp"; die "failed to replace config"; }
	echo "Magic Mount-rs: set umount = true (backup: $backup)"
fi
if ! grep -Eq '^[[:space:]]*umount[[:space:]]*=[[:space:]]*true([[:space:]]|$)' "$MM_CONFIG"; then
	[ -n "${backup:-}" ] && cp -p "$backup" "$MM_CONFIG"
	die "Magic Mount-rs config verification failed"
fi

is_safe_umount_path() {
	case "$1" in
		/*) ;;
		*) return 1 ;;
	esac
	case "$1" in
		*/) return 1 ;;
	esac
	case "$1/" in
		*/../*|*/./*|*//*) return 1 ;;
	esac
	rest=${1#/}
	top=${rest%%/*}
	[ "$top" != "$rest" ] || return 1 # refuse whole-partition mount points
	case "$top" in
		data|dev|proc|sys|mnt|storage|apex|cache|metadata|tmp|sdcard|linkerconfig|debug_ramdisk|second_stage_resources|acct|config|root|persist|efs|modem|firmware)
			return 1 ;;
	esac
	return 0
}

register_umount() {
	p=$1
	if ! is_safe_umount_path "$p"; then
		warn "skipping unsupported umount path: $p"
		return 0
	fi
	out=$("$KSUD" kernel umount add "$p" --flags 2 2>&1)
	rc=$?
	if [ $rc -eq 0 ]; then
		echo "  registered: $p"
	else
		case "$out" in
			*"File exists"*) ;; # already in the kernel list
			*) warn "$p: $out" ;;
		esac
	fi
}

# 2. Register Magic Mount-rs targets for the current boot.
if [ -f "$UMOUNT_LIST" ] && [ ! -L "$UMOUNT_LIST" ]; then
	while IFS= read -r p || [ -n "$p" ]; do
		case "$p" in
			''|\#*) continue ;;
			*) register_umount "$p" ;;
		esac
	done < "$UMOUNT_LIST"
elif [ -e "$UMOUNT_LIST" ] || [ -L "$UMOUNT_LIST" ]; then
	warn "$UMOUNT_LIST is not a regular file; skipping umount list"
else
	warn "$UMOUNT_LIST not found; reboot to apply magic-mount umount=true"
fi

bindhosts_mode10() {
	[ -d "$BH_DIR" ] || return 1
	[ -f "$BH_PROP" ] && [ ! -L "$BH_PROP" ] || return 1
	grep -q '^id=bindhosts$' "$BH_PROP" || return 1
	[ ! -f "$BH_DIR/disable" ] && [ ! -f "$BH_DIR/remove" ] || return 1
	[ -f "$BH_MODE" ] && [ ! -L "$BH_MODE" ] || return 1
	grep -q '^operating_mode=10$' "$BH_MODE" || return 1
	[ -f "$BH_HOSTS" ] && [ ! -L "$BH_HOSTS" ] || return 1
	return 0
}

repair_bindhosts_mounts() {
	if [ ! -x /system/bin/nsenter ] || [ ! -x /system/bin/umount ] ||
		[ ! -x /system/bin/mount ] || ! command -v pidof >/dev/null 2>&1; then
		warn "namespace repair tools missing; reboot to apply"
		return 0
	fi

	found=0
	for zn in zygote64 zygote; do
		for z in $(pidof "$zn" 2>/dev/null); do
			[ -r "/proc/$z/comm" ] && [ "$(cat "/proc/$z/comm" 2>/dev/null)" = "$zn" ] || continue
			found=1
			if /system/bin/nsenter -t "$z" -m -- /system/bin/sh -c '
				src=/data/adb/modules/bindhosts/system/etc/hosts
				dst=/system/etc/hosts
				[ -f "$src" ] || exit 2
				[ -e "$dst" ] || exit 3
				for path in "$dst" "$src"; do
					n=0
					while /system/bin/umount "$path" >/dev/null 2>&1; do
						n=$((n + 1))
						[ "$n" -lt 20 ] || exit 4
					done
				done
				/system/bin/mount --bind "$src" "$dst"
			'; then
				echo "Repaired bindhosts mounts in $zn (pid $z)"
			else
				warn "failed to repair mount namespace for $zn (pid $z)"
			fi
		done
	done
	[ "$found" -eq 1 ] || warn "no zygote process found; reboot to apply"
}

# 3. Repair stacked bindhosts mounts in zygote so new apps inherit one clean bind.
if bindhosts_mode10; then
	register_umount "$HOSTS"
	repair_bindhosts_mounts
else
	echo "bindhosts mode 10 not active; skipped hosts mount cleanup"
fi

# 4. Make sure PayPal picks up a fresh mount namespace next launch.
if [ -x /system/bin/pm ] && [ -x /system/bin/am ] && /system/bin/pm path "$PKG" >/dev/null 2>&1; then
	if /system/bin/am force-stop "$PKG" >/dev/null 2>&1; then
		echo "PayPal force-stopped; open it to verify"
	else
		warn "failed to force-stop PayPal"
	fi
fi

echo "Done."
