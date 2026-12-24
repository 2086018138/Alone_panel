#!/system/bin/sh
# Alone_panel - uninstall: 先停守护 → 逐项还原并回读校验 → 只在全部通过时清理状态目录
# 注意：本脚本由 KernelSU 在卸载时执行，随后模块目录会被删除，因此不能依赖交互或重启守护。
MODDIR=${0%/*}
BASE=/data/adb/Alone_panel
LOGX="$BASE/uninstall.log"
OUT=/data/adb/Alone_panel_uninstall.log

[ -d "$BASE" ] || mkdir -p "$BASE" 2>/dev/null
ulog(){ printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOGX" 2>/dev/null; }

ulog "uninstall: start (module=$MODDIR)"

# 1) 先停看门狗与守护：否则还原过程中/还原后它们会按旧开关重新下发策略
sh "$MODDIR/scripts/cli.sh" watchdog stop >/dev/null 2>&1
sh "$MODDIR/scripts/cli.sh" daemon stop >/dev/null 2>&1
ulog "uninstall: watchdog/daemon stopped"

# 2) 逐项还原并回读校验（--no-daemon：还原后不再拉起守护，避免与卸载抢时间）
sh "$MODDIR/scripts/cli.sh" restore all --no-daemon >/dev/null 2>&1
RST_RC=$?
ulog "uninstall: restore all rc=$RST_RC"

# 3) 停止重写锁频、恢复厂商温控
sh "$MODDIR/scripts/cpulock.sh" stop >/dev/null 2>&1
sh "$MODDIR/scripts/thermal.sh" thermald resume >/dev/null 2>&1

# 4) 结果落盘：状态目录马上会被删除，另存一份到状态目录之外
{
  printf '=== Alone_panel uninstall %s ===\n' "$(date '+%Y-%m-%d %H:%M:%S')"
  printf 'restore_rc=%s\n' "$RST_RC"
  if [ -f "$BASE/module_status" ]; then
    grep -E '^(ver|restore_ok|restore_skip|restore_unsure|restore_fail)=' "$BASE/module_status" 2>/dev/null
  fi
  if [ -f "$BASE/restore.result.log" ]; then
    printf -- '--- 逐项结果 ---\n'
    cat "$BASE/restore.result.log" 2>/dev/null
  fi
} > "$OUT.tmp" 2>/dev/null && mv "$OUT.tmp" "$OUT" 2>/dev/null
ulog "uninstall: detail saved to $OUT"

RST_FAIL=$(sed -n 's/^restore_fail=//p' "$BASE/module_status" 2>/dev/null | head -1)
case "$RST_FAIL" in ''|*[!0-9]*) RST_FAIL=-1;; esac

# 5) 只有确认全部还原成功才清理状态目录；有失败则保留快照供下次重试
if [ "$RST_RC" = 0 ] && [ "$RST_FAIL" = 0 ]; then
  ulog "uninstall: all items restored, cleaning state dir"
  rm -rf "$BASE"
else
  ulog "uninstall: restore incomplete (rc=$RST_RC fail=$RST_FAIL), state dir kept for retry"
fi
ulog "uninstall: done"
exit 0
