#!/system/bin/sh
# Applies the PayPal mount fix on every boot (late_start service).

MODDIR=${0%/*}
[ "$MODDIR" = "$0" ] && MODDIR=.

BH_DIR=/data/adb/modules/bindhosts

# Wait briefly for bindhosts' service.sh to mount its hosts file before repairing.
if [ -f "$BH_DIR/mode.sh" ] && grep -q '^operating_mode=10$' "$BH_DIR/mode.sh" &&
	[ ! -f "$BH_DIR/disable" ] && [ ! -f "$BH_DIR/remove" ]; then
	i=0
	while [ "$i" -lt 15 ]; do
		if grep ' /system/etc/hosts ' /proc/1/mountinfo 2>/dev/null | grep -q bindhosts; then
			break
		fi
		sleep 1
		i=$((i + 1))
	done
fi

sh "$MODDIR/fix-paypal.sh" > /data/adb/paypal_mount_fix.log 2>&1
