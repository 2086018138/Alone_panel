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
RP=/data/adb/ksu/bin/resetprop
TAB=$(printf '\t')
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

# ---------- 4) 布置延迟执行（service.d 在 late_start service 阶段跑） ----------
mkdir -p "$SD" /data/adb/post-fs-data.d 2>/dev/null
# 启动器双写 service.d 与 post-fs-data.d：不同管理器/分支对这两个目录的支持不一样，
# 而且同一轮开机里枚举时机可能早于本脚本写入，双写 + 每次开机重查能把这两个坑都绕开。
# 幂等：只看 /data/adb/alone_undo 是否还在，不在就自清；在就跑一次。
LAUNCH='#!/system/bin/sh
U=/data/adb/alone_undo
S1=/data/adb/service.d/alone_undo.sh
S2=/data/adb/post-fs-data.d/alone_undo.sh
[ -d "$U" ] || { rm -f "$S1" "$S2" 2>/dev/null; exit 0; }
[ -x "$U/undo.sh" ] || exit 0
P="$U/undo.pid"
o=$(cat "$P" 2>/dev/null)
case "$o" in ""|*[!0-9]*) ;; *) [ -r "/proc/$o/cmdline" ] && exit 0;; esac
setsid sh "$U/undo.sh" >/dev/null 2>&1 &
echo $! > "$P" 2>/dev/null
exit 0'
for d in "$SD" /data/adb/post-fs-data.d; do
  printf '%s\n' "$LAUNCH" > "$d/alone_undo.sh" 2>/dev/null
  chmod 755 "$d/alone_undo.sh" 2>/dev/null
done
ulog "uninstall: undo scheduled at $SD/alone_undo.sh + /data/adb/post-fs-data.d"
ulog "uninstall: 延迟还原已布置；若下次开机 2 分钟后 /data/adb/alone_undo 仍存在，"
ulog "uninstall: 说明自动还原未触发，手动执行 sh /data/adb/alone_undo/undo.sh 即可"
ulog "uninstall: done (elapsed $(( $(date +%s) - T0 ))s, fast path)"

exit 0
