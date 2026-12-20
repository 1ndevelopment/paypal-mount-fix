#!/system/bin/sh
# Runs during module installation with MODPATH set by the root manager.
# All prerequisite checks live in fix-paypal.sh, so a failed check aborts install.
sh "$MODPATH/fix-paypal.sh"
