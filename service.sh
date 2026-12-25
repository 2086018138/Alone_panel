#!/system/bin/sh
# Alone_panel - late_start service
MODDIR=${0%/*}
until [ "$(getprop sys.boot_completed)" = "1" ]; do sleep 2; done
sleep 5
sh "$MODDIR/scripts/cli.sh" boot-apply >/dev/null 2>&1
