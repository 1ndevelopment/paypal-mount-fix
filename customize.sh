#!/system/bin/sh
# Runs during module installation with MODPATH set by the root manager.

if [ "${KSU:-}" != true ] || [ -n "${APATCH:-}" ]; then
	echo "ERROR: unsupported root manager; KernelSU is required for this module" >&2
	exit 1
fi
if [ -n "${KSU_LATE_LOAD:-}" ]; then
	echo "ERROR: KernelSU late-load mode is not supported" >&2
	exit 1
fi
if [ ! -x /data/adb/ksud ] && [ ! -x /data/adb/ksu/bin/ksud ]; then
	echo "ERROR: KernelSU is required for this module" >&2
	exit 1
fi
if [ ! -f /data/adb/magic_mount/config.toml ]; then
	echo "ERROR: Magic Mount-rs config not found: /data/adb/magic_mount/config.toml" >&2
	exit 1
fi

sh "$MODPATH/fix-paypal.sh"
