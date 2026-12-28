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
# 面板触发的卸载同样挂在 app cgroup 上：面板切后台会被冻结，还原停半路、op.lock 不放。
# 脱离在 source util.sh 之后用 cg_escape 做（不写多模块共用的 cgroup.procs）。

. "$MODDIR/scripts/util.sh"
cg_escape >/dev/null 2>&1

mkdir -p "$BASE" 2>/dev/null
rm -f "$BASE/uninstall.phase" 2>/dev/null   # 清掉上次残留的阶段，避免弹层一开就显示上一次的「完成」
: > "$LIVE" 2>/dev/null
live(){ printf '%s\n' "$*" >> "$LIVE" 2>/dev/null; }
# 阶段行：唯一来源，面板只认这一行来标标题，不去猜日志内容
PHASE=$BASE/uninstall.phase
phase(){ printf '__PHASE__ %s %s\n' "$1" "$2" > "$PHASE.tmp" 2>/dev/null && mv -f "$PHASE.tmp" "$PHASE" 2>/dev/null; }
cn(){ case "$1" in
  sf) echo "屏幕刷新率";; smart) echo "帧率防护";; game) echo "游戏满帧";;
  cool) echo "游戏降温";; walt) echo "CPU 升降频反应";; services) echo "精简后台服务";;
  debloat) echo "精简性能组件";; dex) echo "后台编译限速";; logs) echo "日志降噪";;
  keep) echo "后台保活";; cpufreq) echo "CPU 频率";; blur) echo "合成省电";; preload) echo "触摸预启动";;
  *) echo "$1";; esac; }
sym(){ case "$1" in ok) echo "✔";; skip) echo "–";; unverified) echo "?";; fail) echo "✖";; *) echo "·";; esac; }
emit(){ # 把 restore.result.log 的新行翻译成人话
  tail -n +$(( $1 + 1 )) "$RSLOG" 2>/dev/null | while IFS="$TAB" read -r _t _st _feat _key _det; do
    [ -n "$_st" ] || continue
    printf '%s %s · %s：%s\n' "$(sym "$_st")" "$(cn "$_feat")" "$_key" "$_det"
  done >> "$LIVE" 2>/dev/null
}

[ -n "${ALONE_CGROUP_FREE:-}" ] || live "! 本机没有可用的非应用 cgroup，面板切后台时流程可能被系统冻结"
live "» Alone_panel 卸载：先还原系统改动，全部通过才标记卸载"
live "» 实际执行顺序：cli.sh restore all --sync --no-daemon → 停进程 → 写 remove 标记"
if [ -f "$MODDIR/remove" ]; then
  live "– 已存在卸载标记：本次不再重复写，重启后模块目录即被系统删除"
  phase done "卸载完成（标记已存在）· 重启后模块目录被系统删除"
  live "__END__ 完成"
  exit 0
fi
phase restore "正在还原：统计快照并逐项回读核对"
live "» 第 1/4 步 · 统计快照"
_n=0
for _f in "$BASE"/snap/*.kv; do
  [ -f "$_f" ] || continue
  _c=$(wc -l < "$_f" 2>/dev/null); _n=$((_n + ${_c:-0}))
done
live "» 快照共 ${_n} 条记录（为空说明本来没改过东西，属正常）"

live "» 第 2/4 步 · 逐项还原并回读核对（settings/pm/appops 此刻可写）"
live "» 实际执行：sh scripts/cli.sh restore all --sync --no-daemon"
phase restore "正在还原：第 2/4 步，逐项写入并回读核对"
sh "$MODDIR/scripts/cli.sh" restore all --sync --no-daemon >/dev/null 2>&1 &
_rpid=$!
_off=0
while kill -0 "$_rpid" 2>/dev/null; do
  if [ -f "$RSLOG" ]; then
    _ln=$(wc -l < "$RSLOG" 2>/dev/null); [ -n "$_ln" ] || _ln=0
    if [ "$_ln" -gt "$_off" ]; then
      emit "$_off"; _off=$_ln
      phase restore "正在还原：已处理 ${_off} 条记录，仍在写入并回读核对"
    fi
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
# 拿不到汇总就不许往下走：宁可留在「未确认」，也不能把没核对过的当通过
if [ -z "$_sum" ] && [ "$_rc" = 0 ]; then
  live "✖ 没拿到还原汇总（restore.job 里没有 summary），无法判断是否全部通过"
  live "» 已中止卸载，模块保持安装；还原日志见 $RSLOG"
  phase abort "已中止：还原结果未回写，无法确认是否通过，模块仍安装"
  live "__END__ 中止"
  exit 2
fi

if [ "$_rc" != 0 ] || [ "$_fail" -gt 0 ] || [ "$_uns" -gt 0 ]; then
  live "✖ 还原没有全部通过：确认 ${_ok} / 跳过 ${_skip} / 待确认 ${_uns} / 失败 ${_fail}"
  # 点名未通过的具体项（最多 8 条），别只给计数
  _fp=$(awk -F"$TAB" '$2=="fail"||$2=="unverified"{print $3"\t"$4"\t"$2}' "$RSLOG" 2>/dev/null | tail -8)
  if [ -n "$_fp" ]; then
    live "» 未通过的项："
    printf '%s\n' "$_fp" | while IFS="$TAB" read -r _ff _fk _fs; do
      live "   $(sym "$_fs") $(cn "$_ff") · ${_fk}"
    done
  fi
  live "» 已中止卸载，模块保持安装；失败项快照仍保留，可处理后重试"
  phase abort "已中止：还原未全通过（失败 ${_fail} · 待确认 ${_uns}），模块仍安装"
  live "__END__ 中止"
  exit 2
fi

live "✔ 还原全部通过：确认 ${_ok} 项，跳过 ${_skip} 项，待确认 0，失败 0"
live "» 跳过的项里若有 ro. / vendor. 属性：模块改的是运行时值，重启后由系统按分区配置自动恢复原值，不需要额外处理"

# ---- 第 3 步：兜底清偿 ----------------------------------------------
# 还原是「按快照逐项写回」。快照缺失（早期版本没记、被剪空）或行被跳过时，
# 系统里仍会留着模块留下的痕迹：被禁用的组件、被静默的日志 tag、探测用的键。
# 这些不依赖快照也能按配置清单和系统真值清掉，所以单独一步做，做过才算卸载完。
# 刷新率不在这里再动：有快照按快照还原，无快照 restore 已调 rst_sf_release 交还系统默认，
# 两步都覆盖了；这里再无条件 delete 只会把用户自己的档位也抹掉。
# 清单在 config.conf 里：这里必须先把配置读进当前进程，否则 DEBLOAT_PKGS /
# SERVICES_PKGS / LOG_TAGS 只是 util.sh 里那份默认文本，会把用户自己加过的组件漏掉。
load_conf >/dev/null 2>&1
live "» 第 3/4 步 · 兜底清偿（按清单与系统真值，不依赖快照）"
phase cleanup "正在兜底清偿：组件、日志 tag、探针"
_warn=0
_dl=$(pm list packages -d 2>/dev/null)
_en=0
for _p in $DEBLOAT_PKGS $SERVICES_PKGS; do
  case "$_dl" in
    *"package:$_p"*)
      pm enable "$_p" >/dev/null 2>&1
      case "$(pm list packages -e 2>/dev/null)" in
        *"package:$_p"*) live "✔ 组件已启用 · $_p"; _en=$((_en + 1)) ;;
        *) live "✖ 组件仍被禁用 · $_p"; _warn=$((_warn + 1)) ;;
      esac ;;
  esac
done
[ "$_en" -gt 0 ] || live "– 没有被禁用的组件残留"
_tg=0
for _t in $LOG_TAGS; do
  _k="persist.log.tag.$_t"
  # 内存态与持久化存储都要看：只清内存的话，值会随下一次开机复活
  if [ -n "$(getprop "$_k" 2>/dev/null)" ] || [ -n "$(persist_read "$_k" 2>/dev/null)" ]; then
    prop_delete "$_k"
    if prop_deleted "$_k"; then
      _tg=$((_tg + 1))
    else
      live "✖ 日志静默 tag 未清干净 · $_t"; _warn=$((_warn + 1))
    fi
  fi
done
[ "$_tg" -gt 0 ] && live "✔ 已清除 ${_tg} 个日志静默 tag（属性与持久化存储）"
_pr2=0
for _ns in system secure global; do
  for _k in alone_undo_probe alone_boot_probe; do
    _v=$(settings get "$_ns" "$_k" 2>/dev/null)
    case "$_v" in
      ''|null) ;;
      *)
        settings delete "$_ns" "$_k" >/dev/null 2>&1
        _v2=$(settings get "$_ns" "$_k" 2>/dev/null)
        case "$_v2" in
          ''|null) _pr2=$((_pr2 + 1)) ;;
          *) live "✖ 探针键未清掉 · ${_ns}:${_k}"; _warn=$((_warn + 1)) ;;
        esac ;;
    esac
  done
done
[ "$_pr2" -gt 0 ] && live "✔ 已清除 ${_pr2} 个探针键（system/secure/global）"
if [ "$_warn" -gt 0 ]; then
  live "! 兜底清偿有 ${_warn} 项没清干净：卸载继续，重启后请按结尾给出的命令再清一遍"
else
  live "✔ 兜底清偿完成：没有残留"
fi

live "» 第 4/4 步 · 停止后台进程并写入卸载标记"
phase uninstall "正在卸载：停止后台进程并写入卸载标记"
for s in daemon.sh watchdog.sh cpulock.sh; do
  if "$BB" pkill -9 -f "modules/Alone_panel.*$s" 2>/dev/null; then
    live "– 已停止 ${s}（pkill -9 -f modules/Alone_panel/${s}）"
  else
    live "– ${s} 本来就没在跑"
  fi
done
for p in $("$BB" pidof mi_thermald 2>/dev/null); do kill -CONT "$p" 2>/dev/null; done
live "– 已交还厂商温控（mi_thermald）"
rm -f "$MODDIR/update" "$MODDIR/disable" 2>/dev/null
live "– 已清理 update / disable 标记"
if : > "$MODDIR/remove" 2>/dev/null; then
  live "✔ 已写入卸载标记 /data/adb/modules/Alone_panel/remove"
  live "» 重启后模块目录由系统删除；重启由你自己操作，面板不会代劳"
  # 数据目录这里不删：面板的实时日志就写在 $BASE/uninstall.live 里，删了弹层就空白。
  # 重启后模块目录已被系统删掉，再执行这一条就把剩下的痕迹全部清空（等同清理包的做法）。
  live "» 数据目录 /data/adb/Alone_panel 保留，只为让你看完这份日志"
  live "» 重启之后想一点不留，执行：rm -rf /data/adb/Alone_panel /data/adb/alone_undo /data/adb/Alone_panel_uninstall.log"
  phase done "卸载完成：重启后模块目录被系统删除（系统改动已还原）"
  log_trim "$LIVE" 2>/dev/null
  live "__END__ 完成"
  exit 0
fi
live "✖ 写卸载标记失败，已中止（模块未被标记）"
phase fail "失败：写卸载标记未成功，模块仍安装"
live "__END__ 失败"
exit 3
