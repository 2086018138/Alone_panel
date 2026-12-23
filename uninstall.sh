#!/system/bin/sh
# Alone_panel - uninstall: revert everything then clean state
MODDIR=${0%/*}
sh "$MODDIR/scripts/cli.sh" restore all >/dev/null 2>&1
sh "$MODDIR/scripts/cpulock.sh" stop >/dev/null 2>&1
sh "$MODDIR/scripts/thermal.sh" thermald resume >/dev/null 2>&1
sh "$MODDIR/scripts/cli.sh" watchdog stop >/dev/null 2>&1
sh "$MODDIR/scripts/cli.sh" daemon stop >/dev/null 2>&1
rm -rf /data/adb/Alone_panel