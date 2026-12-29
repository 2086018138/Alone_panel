#!/system/bin/sh
# Alone_panel - uninstall: 只做毫秒级动作 + 布置延迟撤销
#
# 为什么这里不做还原：
#   KSU 在 post-fs-data 阶段执行本脚本（点"卸载"只写 remove 标记，实际在下次开机跑）。
#   此时 system_server 未起，settings / pm / cmd appops / dumpsys 全部不可用，
#   同步执行带重试的还原只会把开机硬拖几分钟，且写入静默失败。
#   能做的只有 resetprop / setprop / sysfs（属性类见到就当场还原）。
#   settings / pm / appops 类必须等 system_server 起来。
#   注意：KernelSU 只执行模块目录内的 post-fs-data.sh 与 service.sh，不会扫描
#   /data/adb/service.d、/data/adb/post-fs-data.d（那是 Magisk 的全局目录）。
#   因此卸载后不存在任何能被自动触发的脚本入口，settings 类只能手动跑或卸载前先还原。

MODDIR=${0%/*}
BASE=/data/adb/Alone_panel
UNDO=/data/adb/alone_undo
LOGD=/data/adb/Alone_panel_uninstall.log
BB=/data/adb/ksu/bin/busybox
RP=/data/adb/ksu/bin/resetprop
TAB=$(printf '\t')
T0=$(date +%s)

ulog(){ printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOGD" 2>/dev/null; }

# step 0：清掉旧日志，避免与上一次卸载记录混在一起
: > "$LOGD" 2>/dev/null
ulog "uninstall: start (module=$MODDIR)"

# ---------- 1) 停掉所有会重写策略的进程（纯 kill，毫秒级） ----------
# 顺序要紧：必须先看门狗、再守护。反过来的话，两次 pkill 之间看门狗会把刚刚杀掉的
# daemon 重新拉起来（watchdog.sh 的职责就是「守护没了就拉起」），结果是卸载后它继续
# 活着写 op.log，用户看到的现象就是「模块显示已删除，但它还在跑」。
for s in watchdog.sh daemon.sh cpulock.sh; do
  "$BB" pkill -9 -f "modules/Alone_panel.*$s" 2>/dev/null
done
# 复核一遍：pkill -f 在部分 busybox 上匹配不全，残留就按 /proc/*/cmdline 兜底再杀
_pi=0
while [ "$_pi" -lt 3 ]; do
  _left=''
  for d in /proc/[0-9]*; do
    _p=${d#/proc/}
    case "$_p" in ''|*[!0-9]*|$$) continue;; esac
    _cm=$(tr '\0' ' ' < "$d/cmdline" 2>/dev/null)
    case "$_cm" in *Alone_panel/scripts/*) _left="$_left $_p";; esac
  done
  [ -z "$_left" ] && break
  for _p in $_left; do kill -9 "$_p" 2>/dev/null; done
  ulog "uninstall: 残留进程已强杀:$_left"
  _pi=$((_pi + 1))
  sleep 1
done
[ -n "$_left" ] && ulog "uninstall: WARN 仍有进程存活:$_left"
# 被 SIGSTOP 冻结的厂商温控必须立刻交还，否则温控会在整个开机周期内一直失效
for p in $("$BB" pidof mi_thermald 2>/dev/null); do kill -CONT "$p" 2>/dev/null; done
ulog "uninstall: processes signalled"

# 强制满帧（F_GAMEFORCE）是一次性兜底开关：卸载时归零，否则配置残留会让下次重装
# 一开机就锁最高刷新率（用户会当成"模块自己乱抬刷新率"）。这一步只改配置文件，毫秒级。
_CF=/data/adb/Alone_panel/config.conf
if [ -f "$_CF" ]; then
  sed -i 's/^F_GAMEFORCE=1$/F_GAMEFORCE=0/' "$_CF" 2>/dev/null || true
  ulog "uninstall: F_GAMEFORCE 已归零"
fi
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

# ---------- 3.5) 当场还原属性类改动 ----------
# post-fs-data 阶段 system_server 未起，settings 写不了；但 resetprop / setprop 可用。
# 所以先把「属性类」改动当场还原（persist.* / ro.* 那批降帧闸、日志 tag 指纹），
# 这部分正是第三方检测最常读的；settings 类留给延迟撤销。
# 尽力而为：失败不阻塞，延迟撤销还会再处理一遍（两边都幂等）。
restore_props_now(){
  local f n=0 k ty v feat
  [ -d "$UNDO/state/snap" ] || { ulog "uninstall: no snapshot, props skip"; return 0; }
  for f in "$UNDO/state/snap"/*.kv; do
    [ -f "$f" ] || continue
    while IFS="$TAB" read -r feat ty k v; do
      [ "$ty" = prop ] || continue
      [ -n "$k" ] || continue
      case "$k" in *[!A-Za-z0-9._-]*) continue;; esac
      if [ -z "$v" ]; then
        "$RP" --delete "$k" >/dev/null 2>&1
      else
        case "$k" in
          persist.*) setprop "$k" "$v" >/dev/null 2>&1;;
          *) "$RP" "$k" "$v" >/dev/null 2>&1;;
        esac
      fi
      n=$((n + 1))
    done < "$f"
  done
  ulog "uninstall: props restored in-place ($n)"
}
restore_props_now

# ---------- 4) 留下手动还原入口（不写无效的全局启动器） ----------
# 历史方案曾写 /data/adb/service.d 与 /data/adb/post-fs-data.d 启动器做延迟还原，
# 实测在 KernelSU 上两个目录都不会被扫描，启动器从未执行、也从未自删。
# 本版删掉这段，改为：把 undo.sh 与快照留在 /data/adb/alone_undo，
# 由日志给出可直接复制的手动命令；桌面端的引导交给 WebUI 横幅。
if [ -x "$UNDO/undo.sh" ]; then
  ulog "uninstall: 属性类改动已当场还原；settings / pm / appops 类需系统就绪后才能还原"
  ulog "uninstall: KernelSU 卸载后没有自动执行入口，请在开机后手动执行下面这条命令完成剩余还原："
  ulog "uninstall:     sh $UNDO/undo.sh"
  ulog "uninstall: 完成后 $UNDO 会自动删除；想直接放弃还原则执行 rm -rf $UNDO"
else
  ulog "uninstall: WARN undo.sh 未就位，无法提供手动还原入口"
fi
ulog "uninstall: done (elapsed $(( $(date +%s) - T0 ))s, fast path)"

exit 0
