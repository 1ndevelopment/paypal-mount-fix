#!/bin/sh
set -eu

SRC=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
BASE=${TMPDIR:-/tmp}/paypal-guard-tests.$$
trap 'rm -rf "$BASE"' EXIT
rm -rf "$BASE"
mkdir -p "$BASE"

pass=0
fail=0

setup() {
	name=$1
	T=$BASE/$name
	rm -rf "$T"
	mkdir -p "$T/data/adb/magic_mount" "$T/data/adb/modules/magic_mount_rs" "$T/stubs" "$T/system/bin" "$T/system/etc" "$T/proc/123"
	ln -s "$(command -v sh)" "$T/system/bin/sh"

	cat > "$T/data/adb/modules/magic_mount_rs/module.prop" <<'EOF'
id=magic_mount_rs
name=Magic Mount-rs
EOF
	cat > "$T/data/adb/magic_mount/config.toml" <<'EOF'
mountsource = "KSU"
umount = false
partitions = []
EOF
	cat > "$T/data/adb/magic_mount/umount.list" <<'EOF'
/system/etc/hosts
EOF

	cat > "$T/data/adb/ksud" <<'EOF'
#!/bin/sh
T=${0%/data/adb/ksud}
echo "$*" >> "$T/ksud.log"
case "$1 $2" in
	"debug version")
		cat "$T/ksud_version"
		exit 0
		;;
	"debug info")
		[ -f "$T/ksud_info" ] && cat "$T/ksud_info"
		exit 0
		;;
esac
if [ "$1" = kernel ] && [ "$2" = umount ]; then
	echo "$*" >> "$T/registered.log"
	exit 0
fi
if [ "$1" = kernel ]; then
	[ -f "$T/umount_supported" ] && echo "  umount" || echo "  info"
	exit 0
fi
exit 1
EOF
	chmod +x "$T/data/adb/ksud"
	echo "Kernel Version: 40627" > "$T/ksud_version"
	echo supported > "$T/umount_supported"

	cat > "$T/stubs/id" <<'EOF'
#!/bin/sh
echo 0
EOF
	chmod +x "$T/stubs/id"

	# Point the copy of the script at the temporary fixture tree.
	sed -E -e "s#/data/adb#$T/data/adb#g" -e "s#(^|[^A-Za-z0-9_])/system#\\1$T/system#g" -e "s#(^|[^A-Za-z0-9_])/proc#\\1$T/proc#g" \
		"$SRC/fix-paypal.sh" > "$T/fix.sh"
	# The hosts target is only registered (not accessed) by the outer script; keep its real path for validation.
	sed -i "s#^HOSTS=$T/system/etc/hosts\$#HOSTS=/system/etc/hosts#" "$T/fix.sh"
	echo "127.0.0.1 localhost" > "$T/system/etc/hosts"

	for oh in mount umount; do
		cat > "$T/system/bin/$oh" <<EOF
#!/bin/sh
echo "$oh \$*" >> "$T/mount_ops.log"
[ "$oh" = umount ] && exit 1
exit 0
EOF
		chmod +x "$T/system/bin/$oh"
	done
	cat > "$T/system/bin/nsenter" <<EOF
#!/bin/sh
echo "\$*" >> "$T/nsenter.log"
while [ \$# -gt 0 ]; do
	if [ "\$1" = "-c" ]; then
		shift
		exec "$T/system/bin/sh" -c "\$1"
	fi
	shift
done
exit 0
EOF
	chmod +x "$T/system/bin/nsenter"
	cat > "$T/system/bin/pm" <<EOF
#!/bin/sh
[ -f "$T/paypal_installed" ] || exit 1
echo "package:/data/app/paypal/base.apk"
EOF
	chmod +x "$T/system/bin/pm"
	cat > "$T/system/bin/am" <<EOF
#!/bin/sh
echo "\$*" >> "$T/am.log"
EOF
	chmod +x "$T/system/bin/am"

	# Prefer stubbed id/pidof while keeping host utilities available.
	export PATH="$T/stubs:$PATH"
}

run_fix() {
	set +e
	sh "$T/fix.sh" > "$T/out.log" 2>&1
	rc=$?
	set -e
}

ok() {
	if [ "$1" = "$2" ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL [$CASE]: $3 (got '$1', expected '$2')"; cat "$T/out.log"; fi
}

# 1. Not an active KernelSU kernel.
CASE=not-ksu
setup not-ksu
echo "Kernel Version: 0" > "$T/ksud_version"
run_fix
ok "$rc" 1 "should refuse"
ok "$(cat "$T/data/adb/magic_mount/config.toml")" "$(printf 'mountsource = "KSU"\numount = false\npartitions = []')" "config untouched"
ok "$([ -e "$T/registered.log" ] && echo yes || echo no)" no "no registration"

# 2. KernelSU late-load mode works: the kernel umount API is present and functional.
CASE=late-load
setup late-load
printf 'version: 32687\nlate_load: true\nruntime_mode: late-load\n' > "$T/ksud_info"
run_fix
ok "$rc" 0 "late-load should be supported"
ok "$(grep -c '^umount = true$' "$T/data/adb/magic_mount/config.toml")" 1 "config set"
ok "$(grep -c 'kernel umount add /system/etc/hosts --flags 2' "$T/registered.log")" 1 "safe hosts registered"

# 3. KernelSU without kernel umount API.
CASE=no-umount-api
setup no-umount-api
rm "$T/umount_supported"
run_fix
ok "$rc" 1 "should refuse"
ok "$(grep -c 'umount = true' "$T/data/adb/magic_mount/config.toml" || true)" 0 "config untouched"

# 3. APatch mountsource config is rejected.
CASE=apatch-config
setup apatch-config
sed -i 's/"KSU"/"APatch"/' "$T/data/adb/magic_mount/config.toml"
run_fix
ok "$rc" 1 "should refuse"
ok "$(grep -c 'umount = true' "$T/data/adb/magic_mount/config.toml" || true)" 0 "config untouched"

# 4. Missing/disabled Magic Mount-rs module.
CASE=no-mm-module
setup no-mm-module
rm "$T/data/adb/modules/magic_mount_rs/module.prop"
run_fix
ok "$rc" 1 "should refuse"
CASE=disabled-mm-module
setup disabled-mm-module
touch "$T/data/adb/modules/magic_mount_rs/disable"
run_fix
ok "$rc" 1 "should refuse"

# 5. Malformed config (multiple/unknown umount keys).
CASE=bad-config
setup bad-config
printf 'mountsource = "KSU"\numount = false\numount = true\n' > "$T/data/adb/magic_mount/config.toml"
run_fix
ok "$rc" 1 "should refuse"
CASE=bad-config-value
setup bad-config-value
printf 'mountsource = "KSU"\numount = maybe\n' > "$T/data/adb/magic_mount/config.toml"
run_fix
ok "$rc" 1 "should refuse"

# 6. Supported system: config updated, only safe paths registered, no PayPal.
CASE=safe-paths
setup safe-paths
cat > "$T/data/adb/magic_mount/umount.list" <<'EOF'
# comment

/system/etc/hosts
/vendor/etc/dirty
/system/../data/escape
/system//etc/double
/data/adb/modules/foo
/system
/system/
relative/path
/proc/1/root
EOF
run_fix
ok "$rc" 0 "should succeed"
ok "$(grep -c '^umount = true$' "$T/data/adb/magic_mount/config.toml")" 1 "config set"
ok "$(find "$T/data/adb/magic_mount" -maxdepth 1 -name 'config.toml.bak-*' | wc -l | tr -d ' ')" 1 "backup created"
ok "$(grep -c 'kernel umount add /system/etc/hosts --flags 2' "$T/registered.log")" 1 "safe hosts registered"
ok "$(grep -c 'kernel umount add /vendor/etc/dirty --flags 2' "$T/registered.log")" 1 "safe vendor registered"
ok "$(grep -Ec 'escape|double|/data/adb/modules|/proc/1|relative|umount add /system --' "$T/registered.log" || true)" 0 "unsafe paths skipped"
ok "$(grep -c 'skipping unsupported umount path' "$T/out.log")" 7 "all unsafe paths warned"
ok "$( [ -e "$T/am.log" ] && echo yes || echo no)" no "PayPal not touched when absent"

# 7. bindhosts other mode is ignored, even with stored config true.
CASE=bindhosts-other-mode
setup bindhosts-other-mode
mkdir -p "$T/data/adb/modules/bindhosts/system/etc"
printf 'id=bindhosts\n' > "$T/data/adb/modules/bindhosts/module.prop"
printf 'operating_mode=2\n' > "$T/data/adb/modules/bindhosts/mode.sh"
echo "127.0.0.1 localhost" > "$T/data/adb/modules/bindhosts/system/etc/hosts"
run_fix
ok "$rc" 0 "should succeed"
ok "$([ -e "$T/nsenter.log" ] && echo yes || echo no)" no "zygote untouched"
ok "$(grep -Ec 'umount add .*hosts' "$T/registered.log" || true)" 1 "only umount.list hosts registered"

# 8. bindhosts mode 10: repair runs once, PayPal force-stopped if installed.
CASE=bindhosts-mode10
setup bindhosts-mode10
mkdir -p "$T/data/adb/modules/bindhosts/system/etc"
printf 'id=bindhosts\n' > "$T/data/adb/modules/bindhosts/module.prop"
printf 'operating_mode=10\n' > "$T/data/adb/modules/bindhosts/mode.sh"
echo "127.0.0.1 localhost" > "$T/data/adb/modules/bindhosts/system/etc/hosts"
printf 'zygote64\0' > "$T/proc/123/cmdline"
cat > "$T/stubs/pidof" <<'EOF'
#!/bin/sh
echo 123
EOF
chmod +x "$T/stubs/pidof"
touch "$T/paypal_installed"
run_fix
ok "$rc" 0 "should succeed"
ok "$(grep -c 'umount add /system/etc/hosts --flags 2$' "$T/registered.log")" 2 "hosts registered from list and bindhosts"
ok "$(grep -c 'mount --bind .*/bindhosts/system/etc/hosts .*/system/etc/hosts' "$T/mount_ops.log")" 1 "clean bind restored"
ok "$(grep -c 'force-stop com.paypal.android.p2pmobile' "$T/am.log")" 1 "PayPal force-stopped"

# 8b. Zygote started but cmdline not ready yet (late-load/framework restart): retry and repair.
CASE=zygote-delayed
setup zygote-delayed
mkdir -p "$T/data/adb/modules/bindhosts/system/etc"
printf 'id=bindhosts\n' > "$T/data/adb/modules/bindhosts/module.prop"
printf 'operating_mode=10\n' > "$T/data/adb/modules/bindhosts/mode.sh"
echo "127.0.0.1 localhost" > "$T/data/adb/modules/bindhosts/system/etc/hosts"
: > "$T/proc/123/cmdline"
cat > "$T/stubs/pidof" <<EOF
#!/bin/sh
[ "\$1" = zygote64 ] || exit 0
n=0
[ -f "$T/pidof_calls" ] && n=\$(cat "$T/pidof_calls")
n=\$((n + 1))
echo "\$n" > "$T/pidof_calls"
[ "\$n" -ge 2 ] && printf 'zygote64\0' > "$T/proc/123/cmdline"
echo 123
EOF
chmod +x "$T/stubs/pidof"
run_fix
ok "$rc" 0 "should succeed after waiting for zygote"
ok "$(grep -c 'mount --bind .*/bindhosts/system/etc/hosts .*/system/etc/hosts' "$T/mount_ops.log")" 1 "clean bind restored after retry"
ok "$(grep -c 'no zygote process found' "$T/out.log" || true)" 0 "no false missing-zygote warning"

# 9. Wrong bindhosts module id / disabled module skipped host repair.
CASE=bindhosts-disabled
setup bindhosts-disabled
mkdir -p "$T/data/adb/modules/bindhosts/system/etc"
printf 'id=bindhosts\n' > "$T/data/adb/modules/bindhosts/module.prop"
printf 'operating_mode=10\n' > "$T/data/adb/modules/bindhosts/mode.sh"
echo "127.0.0.1 localhost" > "$T/data/adb/modules/bindhosts/system/etc/hosts"
touch "$T/data/adb/modules/bindhosts/disable"
run_fix
ok "$rc" 0 "should still fix Magic Mount-rs"
ok "$([ -e "$T/nsenter.log" ] && echo yes || echo no)" no "zygote untouched"
ok "$(grep -Ec 'umount add .*hosts' "$T/registered.log" || true)" 1 "only umount.list hosts registered"

# 10. Non-regular config / umount list symlinks rejected or skipped.
CASE=symlink-config
setup symlink-config
mv "$T/data/adb/magic_mount/config.toml" "$T/data/adb/magic_mount/real.toml"
ln -s real.toml "$T/data/adb/magic_mount/config.toml"
run_fix
ok "$rc" 1 "symlink config refused"
ok "$(grep -c 'umount = true' "$T/data/adb/magic_mount/real.toml" || true)" 0 "real config untouched"

CASE=symlink-umount-list
setup symlink-umount-list
mkdir -p "$T/outside"
printf '/system/etc/hosts\n' > "$T/outside/list"
rm "$T/data/adb/magic_mount/umount.list"
ln -s "$T/outside/list" "$T/data/adb/magic_mount/umount.list"
run_fix
ok "$rc" 0 "script continues without umount list"
ok "$( [ -e "$T/registered.log" ] && grep -Ec 'umount add /system/etc/hosts' "$T/registered.log" || echo 0)" 0 "symlink list ignored"
ok "$(grep -c 'not a regular file' "$T/out.log")" 1 "warned"

echo "PASS=$pass FAIL=$fail"
[ "$fail" -eq 0 ]
