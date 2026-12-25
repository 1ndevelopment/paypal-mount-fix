# PayPal Mount Fix (Magisk / KernelSU module)

Fixes the PayPal `AppVerifier` anti-tamper crash (`ArithmeticException: divide by zero`) on a rooted Android device using **KernelSU + Magic Mount-rs + bindhosts**.

## Cause

PayPal crashes deliberately when it can see module mount artifacts in its process mount table:

- Magic Mount-rs config had `umount = false`, so its module binds were not registered in KernelSU's per-app try-umount list.
- bindhosts had accumulated stacked bind mounts, and KernelSU removes only one layer per registered path, leaving `/adb/modules/...` entries visible.

## Module files

- `module.prop` — module metadata.
- `customize.sh` — runs at install: checks prerequisites, patches the Magic Mount-rs config, and applies the fix immediately.
- `service.sh` — runs each boot: waits for bindhosts to mount, then reapplies the runtime fix. Log: `/data/adb/paypal_mount_fix.log`.
- `fix-paypal.sh` — shared fix script.

## What the fix does

1. Sets `umount = true` in `/data/adb/magic_mount/config.toml` (backup created alongside it). Magic Mount-rs then registers its mount targets with KernelSU on future boots.
2. Registers every target in `/data/adb/magic_mount/umount.list` with `ksud kernel umount add <path> --flags 2`.
3. If bindhosts is active in KernelSU mode 10, waits up to 30 seconds for a live zygote (cmdline match), clears its stacked bind mounts, restores one clean bind of `/data/adb/modules/bindhosts/system/etc/hosts` onto `/system/etc/hosts`, then registers `/system/etc/hosts`.
4. Force-stops PayPal so the next launch gets the cleaned namespace.

## Safety checks

Before changing anything, the script refuses to run unless all of these hold:

- It runs as root on a live KernelSU kernel (`ksud debug version` reports a positive version) whose `ksud kernel` exposes the `umount` API. KernelSU late-load (LKM) mode is supported.
- The Magic Mount-rs module (`/data/adb/modules/magic_mount_rs`) is installed and not disabled/removed.
- The Magic Mount-rs config is a regular file (not a symlink), has no malformed/duplicate `umount` key, and either omits `mountsource` or sets it to `"KSU"` (APatch configs are rejected).

Additional safeguards:

- The config edit is backed up and written atomically via a temp file in the same directory.
- Only normalized child paths outside protected top-level trees (`/data`, `/dev`, `/proc`, `/sys`, `/apex`, `/persist`, etc.), whole-partition paths, and paths containing `.`/`..`/empty components are registered with KernelSU; anything else is skipped with a warning.
- bindhosts cleanup only runs when the module id is `bindhosts`, it is enabled, `mode.sh` says `operating_mode=10`, and its hosts file is a regular file. Zygote PIDs are checked to really be `zygote`/`zygote64` (retrying while zygote starts), and mount/unmount loops are capped rather than stacking further mounts.
- PayPal is only force-stopped when installed.

## Install

Package the module files and install the zip in KernelSU / Magisk, then reboot:

```sh
cd ~/paypal-mount-fix
zip -r ../paypal_mount_fix.zip module.prop customize.sh service.sh fix-paypal.sh
```

Or copy this directory to `/data/adb/modules/paypal_mount_fix` as root and reboot.

## Manual run

```sh
su -c 'sh /data/adb/modules/paypal_mount_fix/fix-paypal.sh'
```

## Tests

The guard checks can be exercised without root using a mocked filesystem:

```sh
sh tests/guardrails.sh
```

## Rollback

- Disable/remove the module and reboot to stop the boot-time fix.
- Runtime changes to the KernelSU try-umount list and zygote mounts are cleared by a reboot.
- Restore the config backup created by the script (if you want to revert the Magic Mount-rs change):

```sh
su -c 'cp /data/adb/magic_mount/config.toml.bak-<timestamp> /data/adb/magic_mount/config.toml'
```

## Notes / limits

- Requires KernelSU, Magic Mount-rs, and bindhosts mode 10 (`operating_mode=10`) for the hosts mount repair.
- If bindhosts hot-installs/restacks mounts within the same boot, rerun `fix-paypal.sh` or reboot.
- `umount = true` makes KernelSU hide module mounts according to its app profiles. If a specific app needs JamesDSP or another module's files inside its own process, adjust that app's "Unmount modules" profile in KernelSU.
