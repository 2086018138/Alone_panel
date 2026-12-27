#!/system/bin/sh
# Alone_panel - 面板内卸载（先还原、再标记），全过程写进 uninstall.live 供面板实时滚动
#
# 为什么不做「直接删目录」：
#   1) daemon / watchdog / cpulock 还在跑，持有模块目录里的文件；
#   2) KernelSU 只认 /data/adb/modules/<id>/remove 标记，在下次开机早期统一删除；
#   3) 卸载后没有任何自动执行入口，settings 类还原必须趁系统还在线时做完。
MODDIR=${0%/*}; MODDIR=${MODDIR%/*}
BASE=/data/adb/Alone_panel
RJOB=$BASE/restore.job
RSLOG=$BASE/restore.result.log
LIVE=$BASE/uninstall.live
TAB=$(printf '\t')
find_busybox(){
  for p in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox \
           /data/adb/modules/busybox-ndk/system/bin/busybox /system/bin/busybox /system/xbin/busybox; do
    [ -x "$p" ] && { printf '%s' "$p"; return 0; }
  done
  printf 'busybox'
}
BB=$(find_busybox)
. "$MODDIR/scripts/util.sh"

: > "$LIVE" 2>/dev/null
live(){ printf '%s\n' "$*" >> "$LIVE" 2>/dev/null; }
cn(){ case "$1" in
  sf) echo "屏幕刷新率";; smart) echo "智能刷新率";; game) echo "游戏满帧";;
  cool) echo "游戏温控";; walt) echo "CPU 升降频";; services) echo "后台服务";;
  debloat) echo "性能组件";; dex) echo "后台编译限速";; logs) echo "日志降噪";;
  keep) echo "消息白名单";; cpufreq) echo "CPU 频率";; blur) echo "合成省电";;
  *) echo "$1";; esac; }
sym(){ case "$1" in ok) echo "✔";; skip) echo "–";; unverified) echo "?";; fail) echo "✖";; *) echo "·";; esac; }
emit(){ # 把 restore.result.log 的新行翻译成人话
  tail -n +$(( $1 + 1 )) "$RSLOG" 2>/dev/null | while IFS="$TAB" read -r _t _st _feat _key _det; do
    [ -n "$_st" ] || continue
    printf '%s %s · %s：%s\n' "$(sym "$_st")" "$(cn "$_feat")" "$_key" "$_det"
  done >> "$LIVE" 2>/dev/null
}

live "» Alone_panel 卸载：先还原系统改动，全部通过才标记卸载"
live "» 第 1/3 步 · 统计快照"
_n=0
for _f in "$BASE"/snap/*.kv; do
  [ -f "$_f" ] || continue
  _c=$(wc -l < "$_f" 2>/dev/null); _n=$((_n + ${_c:-0}))
done
live "» 快照共 ${_n} 条记录（为空说明本来没改过东西，属正常）"

live "» 第 2/3 步 · 逐项还原并回读核对（settings/pm/appops 此刻可写）"
sh "$MODDIR/scripts/cli.sh" restore all --sync --no-daemon >/dev/null 2>&1 &
_rpid=$!
_off=0
while kill -0 "$_rpid" 2>/dev/null; do
  if [ -f "$RSLOG" ]; then
    _ln=$(wc -l < "$RSLOG" 2>/dev/null); [ -n "$_ln" ] || _ln=0
    if [ "$_ln" -gt "$_off" ]; then emit "$_off"; _off=$_ln; fi
  fi
  sleep 1
done
wait "$_rpid" 2>/dev/null; _rc=$?
if [ -f "$RSLOG" ]; then
  _ln=$(wc -l < "$RSLOG" 2>/dev/null); [ -n "$_ln" ] || _ln=0
  [ "$_ln" -gt "$_off" ] && emit "$_off"
fi

_sum=$(sed -n 's/^summary=//p' "$RJOB" 2>/dev/null | head -1)
_ok=$(printf '%s' "$_sum" | sed -n 's/.*已回读确认 \([0-9][0-9]*\) 项.*/\1/p')
_fail=$(printf '%s' "$_sum" | sed -n 's/.*失败 \([0-9][0-9]*\) 项.*/\1/p')
_uns=$(printf '%s' "$_sum" | sed -n 's/.*未确认 \([0-9][0-9]*\) 项.*/\1/p')
_skip=$(printf '%s' "$_sum" | sed -n 's/.*跳过 \([0-9][0-9]*\) 项.*/\1/p')
[ -n "$_fail" ] || _fail=0; [ -n "$_uns" ] || _uns=0
[ -n "$_ok" ] || _ok=0; [ -n "$_skip" ] || _skip=0

if [ "$_rc" != 0 ] || [ "$_fail" -gt 0 ] || [ "$_uns" -gt 0 ]; then
  live "✖ 还原没有全部通过：确认 ${_ok} / 跳过 ${_skip} / 待确认 ${_uns} / 失败 ${_fail}"
  live "» 已中止卸载，模块保持安装；失败项快照仍保留，可处理后重试"
  live "__END__ 中止"
  exit 2
fi

live "✔ 还原全部通过：确认 ${_ok} 项，跳过 ${_skip} 项，待确认 0，失败 0"
live "» 第 3/3 步 · 停止后台进程并写入卸载标记"
for s in daemon.sh watchdog.sh cpulock.sh; do
  if "$BB" pkill -9 -f "modules/Alone_panel.*$s" 2>/dev/null; then live "– 已停止 ${s}"; fi
done
for p in $("$BB" pidof mi_thermald 2>/dev/null); do kill -CONT "$p" 2>/dev/null; done
live "– 已交还厂商温控（mi_thermald）"
rm -f "$MODDIR/update" "$MODDIR/disable" 2>/dev/null
if : > "$MODDIR/remove" 2>/dev/null; then
  live "✔ 已写入卸载标记 /data/adb/modules/Alone_panel/remove"
  live "» 重启后模块目录由系统删除；重启由你自己操作，面板不会代劳"
  live "» 数据目录 /data/adb/Alone_panel 保留，要彻底清理可手动 rm -rf"
  live "__END__ 完成"
  exit 0
fi
live "✖ 写卸载标记失败，已中止（模块未被标记）"
live "__END__ 失败"
exit 3
