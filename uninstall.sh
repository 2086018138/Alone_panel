#!/system/bin/sh
# Alone_panel - uninstall: 只做毫秒级动作 + 布置延迟撤销
#
# 为什么这里不做还原：
#   KSU 在 post-fs-data 阶段执行本脚本（点"卸载"只写 remove 标记，实际在下次开机跑）。
#   此时 system_server 未起，settings / pm / cmd appops / dumpsys 全部不可用，
#   同步执行带重试的还原只会把开机硬拖几分钟，且写入静默失败。
#   → 撤销挪到 service.d，在 activity 服务就绪后再跑（见 scripts/undo.sh）。

MODDIR=${0%/*}
BASE=/data/adb/Alone_panel
UNDO=/data/adb/alone_undo
SD=/data/adb/service.d
LOGD=/data/adb/Alone_panel_uninstall.log
BB=/data/adb/ksu/bin/busybox
T0=$(date +%s)

ulog(){ printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOGD" 2>/dev/null; }

# step 0：清掉旧日志，避免与上一次卸载记录混在一起
: > "$LOGD" 2>/dev/null
ulog "uninstall: start (module=$MODDIR)"

# ---------- 1) 停掉所有会重写策略的进程（纯 kill，毫秒级） ----------
for s in daemon.sh watchdog.sh cpulock.sh; do
  "$BB" pkill -9 -f "modules/Alone_panel.*$s" 2>/dev/null
done
# 被 SIGSTOP 冻结的厂商温控必须立刻交还，否则温控会在整个开机周期内一直失效
for p in $("$BB" pidof mi_thermald 2>/dev/null); do kill -CONT "$p" 2>/dev/null; done
ulog "uninstall: processes signalled"

# ---------- 2) 把状态目录搬出 KSU 管辖范围 ----------
# KSU 只删 /data/adb/modules/<id>，不会碰 alone_undo；搬到这儿快照才活得下去
rm -rf "$UNDO" 2>/dev/null
mkdir -p "$UNDO" 2>/dev/null
if [ -d "$BASE" ]; then
  if mv "$BASE" "$UNDO/state" 2>/dev/null; then
    ulog "uninstall: state moved to $UNDO/state"
  elif cp -a "$BASE" "$UNDO/state" 2>/dev/null; then
    rm -rf "$BASE" 2>/dev/null
    ulog "uninstall: state copied to $UNDO/state (mv failed)"
  else
    ulog "uninstall: ERROR 状态目录搬迁失败，快照未保留"
  fi
else
  ulog "uninstall: no state dir (already clean)"
fi

# ---------- 3) 把撤销脚本一起搬走（模块目录马上会被删） ----------
if [ -f "$MODDIR/scripts/undo.sh" ]; then
  cp -f "$MODDIR/scripts/undo.sh" "$UNDO/undo.sh" 2>/dev/null
  ulog "uninstall: undo.sh staged"
else
  ulog "uninstall: ERROR undo.sh missing"
fi
chmod 755 "$UNDO/undo.sh" 2>/dev/null

# ---------- 4) 布置延迟执行（service.d 在 late_start service 阶段跑） ----------
mkdir -p "$SD" 2>/dev/null
cat > "$SD/alone_undo.sh" <<EOF
#!/system/bin/sh
# Alone_panel 延迟撤销（卸载时生成）
# 必须后台跑：ksud 在开机约 6s 就遍历 service.d，那时 activity 未起，
# undo.sh 要轮询等几十秒；前台执行会把后面的 service.d 脚本一起堵住。
# 本启动器不自删 —— undo.sh 成功时删掉 \$UNDO，下次开机本脚本检测不到即自清；
# undo.sh 失败时保留 \$UNDO，下次开机自动重试，最多 3 次。
[ -x $UNDO/undo.sh ] || { rm -f $SD/alone_undo.sh; exit 0; }
setsid sh $UNDO/undo.sh >/dev/null 2>&1 &
exit 0
EOF
chmod 755 "$SD/alone_undo.sh" 2>/dev/null
ulog "uninstall: undo scheduled at $SD/alone_undo.sh"
ulog "uninstall: done (elapsed $(( $(date +%s) - T0 ))s, fast path)"

exit 0
