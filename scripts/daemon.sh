#!/system/bin/sh
# Alone_panel - guard daemon: heartbeat + game detect + lightweight drift check
# 不再预热 status.cache / 不再扫描 usagestats；面板状态只在打开面板或手动刷新时生成
# Android mksh closes manually opened descriptors for external commands.
if [ -n "${KSH_VERSION:-}" ] && [ -x /data/adb/ksu/bin/busybox ]; then
  exec /data/adb/ksu/bin/busybox ash "$0" "$@"
fi
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
. "$MODDIR/scripts/util.sh"
# 不持有调用方继承来的锁 fd（7 受理锁 / 8 操作锁 / 9 实例锁）：
# 常驻进程持着其中之一会让对应 flock 永久不释放。
{ exec 7>&- 8>&- 9>&-; } 2>/dev/null
. "$MODDIR/scripts/apply.sh"
. "$MODDIR/scripts/restore.sh"
load_conf

# 漂移重放的逐项明细单独落 apply.daemon.log：不写 oplog、不进 apply.last、
# 不参与 UI 的 apply_* 计数（30s 轮询会把 cli 证据挤掉，等于没有证据链）。
AP_SRC=daemon
export AP_SRC

# A lock prevents two concurrent WebUI start requests from creating two loops.
# 静默 exit 0 会让人以为"脚本崩溃/没跑"（面板显示 Done、日志无行）：退出原因必须落盘。
exec 9>"$BASE/daemon.lock"
if ! /data/adb/ksu/bin/busybox flock -n 9; then
  log "daemon: daemon.lock 被其它实例持有，本次不启动（exit 0）"
  exit 0
fi
if daemon_alive; then
  log "daemon: daemon_alive 判为存活（pid=$(cat "$PIDF" 2>/dev/null)），本次不启动（exit 0）"
  exit 0
fi
daemon_detach_groups
umask 077
mkdir -p "$BASE" 2>/dev/null
echo $$ > "$PIDF"
awk '{print $22}' /proc/$$/stat > "$BASE/daemon.start"
# 心跳先落：下面 fg_probe 要跑 dumpsys，慢起来几秒；调用方按心跳判启动，
# 心跳要是排在它后面，就会出现「进程其实起来了、面板报重启失败」。
date +%s > "$BASE/daemon.heartbeat" 2>/dev/null
# 启动即预热一份 status 缓存：面板第一次打开就有东西可读，不用等 WebUI 那次 exec
# （WebUI 侧 12s 预算内跑不完全量采集就会判 timeout，用户看到的就是「状态读取失败」）。
# fd 9 是 daemon.lock，子进程必须关掉，否则锁被后台进程一直占着。
# 启动时探一次前台字段并落日志：以后换任何机型，看日志一行就知道这台机器
# 走的是 mCurrentFocus 还是 mResumedActivity，不用再让用户跑 dumpsys 猜格式。
log "$(fg_probe 2>/dev/null)"
if [ ! -s "$BASE/status.cache" ]; then
  log "daemon: status.cache 缺失，后台预热一份"
  ( exec 9>&-; _wt="$BASE/status.cache.tmp.$$"
    setsid sh "$MODDIR/scripts/status.sh" --emit > "$_wt" 2>/dev/null
    if [ -s "$_wt" ]; then mv -f "$_wt" "$BASE/status.cache" 2>/dev/null; else rm -f "$_wt" 2>/dev/null; fi
  ) >/dev/null 2>&1 &
fi
# 面板「实时状态」每秒跳动的数据源：独立子循环，每秒写一份 live.out。
# 采样全部用 shell 内建 read 读 /proc（不 fork），面板侧只 cat 这个文件，
# 所以"每秒刷新"不会给系统带来采集压力，也不会卡面板。
live_loop(){
  _pt=0; _pidle=0; _cf=0; _rate=''; _rl=0; _fg=''; _rr=''; _rrl=0; _pio=0; _iw=0; _mt=0; _ma=0; _mp=''; _bt=''; _pw=''
  while :; do
    _dp=''
    read -r _dp < "$PIDF" 2>/dev/null
    if [ -n "$_dp" ]; then
      kill -0 "$_dp" 2>/dev/null || break
    fi
    _pc=0; _pm=0; _pi=0
    read -r _x _pc _y < /proc/pressure/cpu 2>/dev/null
    read -r _x2 _pm _y2 < /proc/pressure/memory 2>/dev/null
    read -r _x3 _pi _y3 < /proc/pressure/io 2>/dev/null
    _pc=${_pc#avg10=}; _pm=${_pm#avg10=}; _pi=${_pi#avg10=}
    case "$_pc" in ''|*[!0-9.]*) _pc=0;; esac
    case "$_pm" in ''|*[!0-9.]*) _pm=0;; esac
    case "$_pi" in ''|*[!0-9.]*) _pi=0;; esac
    read -r _c _u _n _s _idle _iow _irq _sirq _steal _rst < /proc/stat 2>/dev/null
    _tot=0
    for _v in "$_u" "$_n" "$_s" "$_idle" "$_iow" "$_irq" "$_sirq" "$_steal"; do
      case "$_v" in ''|*[!0-9]*) _v=0;; esac
      _tot=$((_tot + _v))
    done
    _idleall=$(( ${_idle:-0} + ${_iow:-0} ))
    _iowv=${_iow:-0}
    if [ "$_pt" -gt 0 ] && [ "$_tot" -gt "$_pt" ]; then
      _dtt=$(( _tot - _pt ))
      _dbi=$(( (_tot - _idleall) - (_pt - _pidle) ))
      [ "$_dbi" -lt 0 ] && _dbi=0
      _cf=$(( _dbi * 100 / _dtt ))
      # IO 等待占比：iowait 增量/总增量。比 PSI 的 io avg10 稳定得多，
      # 很多内核 PSI 常年 0.00，面板上就永远是个不会动的 0.0%。
      if [ "$_iowv" -ge "$_pio" ]; then
        _iw=$(( (_iowv - _pio) * 100 / _dtt ))
      fi
    fi
    _pt=$_tot; _pidle=$_idleall; _pio=$_iowv
    _now=$(date +%s)
    if [ $((_now - _rl)) -ge 2 ]; then
      _rl=$_now
      _r2=$(settings get secure user_refresh_rate 2>/dev/null)
      case "$_r2" in ''|*[!0-9]*) ;; *) _rate=$_r2;; esac
    fi
    read -r _fg < "$BASE/fg.last" 2>/dev/null
    [ -n "$_fg" ] || _fg=''
    # 其余实时量：温度/双簇上限与当前频率/可用内存/守护心跳，全部 read 内建，零 fork
    _tp=$(cpu_temp_max 2>/dev/null)
    case "$_tp" in ''|*[!0-9]*) _tp='';; esac
    _mb=''; _cb=''
    read -r _mb < "$CPUD_BIG/scaling_max_freq" 2>/dev/null
    read -r _cb < "$CPUD_BIG/scaling_cur_freq" 2>/dev/null
    _mm=''; _cm=''
    read -r _mm < "$CPUD_MID/scaling_max_freq" 2>/dev/null
    read -r _cm < "$CPUD_MID/scaling_cur_freq" 2>/dev/null
    _ma=''; _mta=''
    while read -r _k _v _u; do
      case "$_k" in
        MemTotal:) _mta=$_v;;
        MemAvailable:) _ma=$_v; break;;
      esac
    done < /proc/meminfo 2>/dev/null
    # 内存占用率：已用/总量，按整数百分比算，不需要浮点
    _mt=${_mta:-0}; _mv=${_ma:-0}
    _mp=''
    if [ "$_mt" -gt 0 ] && [ "$_mv" -ge 0 ] && [ "$_mv" -le "$_mt" ]; then
      _mp=$(( (_mt - _mv) * 1000 / _mt ))
      _mp=$(( _mp / 10 )).$(( _mp % 10 ))
    fi
    # 电池温度：power_supply 的 temp 单位是 0.1℃，有些机型放在 bms 下
    _bt=''
    for _bf in /sys/class/power_supply/battery/temp /sys/class/power_supply/bms/temp; do
      if [ -r "$_bf" ]; then read -r _bt < "$_bf" 2>/dev/null; break; fi
    done
    case "$_bt" in ''|*[!0-9-]*) _bt='';; esac
    # 实时功耗：优先 power_now（µW），没有就用 current_now(µA)×voltage_now(µV)
    # 换算成毫瓦整数存起来，面板再除 1000 显示成 W。
    _pw=''
    _pwf=/sys/class/power_supply/battery/power_now
    if [ -r "$_pwf" ]; then
      read -r _pwu < "$_pwf" 2>/dev/null
      case "$_pwu" in ''|*[!0-9-]*) _pwu='';; esac
      if [ -n "$_pwu" ]; then
        _pwn=${_pwu#-}
        _pw=$(( _pwn / 1000 ))
      fi
    fi
    # power_now 有的机型充电时返回 0（驱动没实现），不能当成"功耗 0W"直接显示，
    # 这种情况回退到 current_now×voltage_now；两条路都拿不到才留空显示"—"。
    if [ -z "$_pw" ] || [ "$_pw" = 0 ]; then
      read -r _pc1 < /sys/class/power_supply/battery/current_now 2>/dev/null
      read -r _pv1 < /sys/class/power_supply/battery/voltage_now 2>/dev/null
      case "$_pc1" in ''|*[!0-9-]*) _pc1='';; esac
      case "$_pv1" in ''|*[!0-9-]*) _pv1='';; esac
      if [ -n "$_pc1" ] && [ -n "$_pv1" ]; then
        _pc1=${_pc1#-}; _pv1=${_pv1#-}
        # µA×µV/1e9 得到 mW
        _pw=$(( _pc1 * _pv1 / 1000000000 ))
      fi
    fi
    # 单位兜底：个别机型把 current_now 报成 mA、voltage_now 报成 mV，
    # 乘出来会大三个数量级（>200W 明显不可能），按 1/1000 折回。
    case "$_pw" in ''|*[!0-9]*) _pw='';; esac
    if [ -n "$_pw" ] && [ "$_pw" -gt 200000 ]; then _pw=$(( _pw / 1000 )); fi
    _hb=''
    read -r _hb < "$BASE/daemon.heartbeat" 2>/dev/null
    # 屏幕真实生效刷新率（不是 settings 里的配置值）：向 SurfaceFlinger 要 vsyncRate，
    # grep -m1 命中即停，dumpsys 会提前退出，成本远低于整份输出；3 秒取一次。
    if [ $((_now - _rrl)) -ge 3 ]; then
      _rrl=$_now
      _rrn=$(dumpsys SurfaceFlinger 2>/dev/null | grep -m1 -o 'vsyncRate=[0-9.]*' 2>/dev/null | head -1)
      _rrn=${_rrn#vsyncRate=}
      case "$_rrn" in ''|*[!0-9.]*) ;; *) _rr=$_rrn;; esac
    fi
    printf '{"ts":%s,"cpu":%s,"psi_cpu":%s,"psi_mem":%s,"psi_io":%s,"rate":"%s","fg":"%s","temp":"%s","max_big":"%s","cur_big":"%s","max_mid":"%s","cur_mid":"%s","mem":"%s","mempct":"%s","iow":%s,"btemp":"%s","pw":"%s","hb":"%s","rr":"%s"}\n' \
      "$_now" "$_cf" "$_pc" "$_pm" "$_pi" "$_rate" "$_fg" "$_tp" "${_mb:-}" "${_cb:-}" "${_mm:-}" "${_cm:-}" "${_ma:-}" "${_mp:-}" "${_iw:-0}" "${_bt:-}" "${_pw:-}" "${_hb:-}" "${_rr:-}" > "$BASE/live.out" 2>/dev/null
    sleep 1
  done
}

# 实时采样循环必须在函数定义之后才能起：shell 自顶向下执行，前面 fork 出去时
# 函数还不存在，子进程会直接 "command not found" 退出，表现为 live.out 永远没有文件。
# 旧采样进程先停掉，避免热装/重启后两个循环同时写同一份 live.out。
if [ -f "$BASE/live.pid" ]; then
  read -r _oldlp < "$BASE/live.pid" 2>/dev/null
  [ -n "$_oldlp" ] && kill "$_oldlp" 2>/dev/null
fi
( live_loop ) >/dev/null 2>&1 &
echo $! > "$BASE/live.pid" 2>/dev/null

notice_tick(){
  # 公告 TTL 6h：只判时间戳，命中就退，零网络开销
  _na=$(cat "$BASE/notice.at" 2>/dev/null); case "$_na" in ''|*[!0-9]*) _na=0;; esac
  [ $(( $(date +%s) - _na )) -lt 1800 ] && return 0
  [ -f "$BASE/notice.lock" ] && return 0
  sh "$MODDIR/scripts/update.sh" notice >/dev/null 2>&1
}
# 采样循环若是被系统/清理器杀掉，心跳里自愈拉起，避免面板"实时状态"永远空着
live_ensure(){
  local _lp
  read -r _lp < "$BASE/live.pid" 2>/dev/null
  if [ -n "$_lp" ] && kill -0 "$_lp" 2>/dev/null; then return 0; fi
  ( live_loop ) >/dev/null 2>&1 &
  echo $! > "$BASE/live.pid" 2>/dev/null
  log "live: 采样循环缺失，已重新拉起 pid=$(cat "$BASE/live.pid" 2>/dev/null)"
}
daemon_heartbeat(){
  live_ensure
  date +%s > "$BASE/daemon.heartbeat.tmp.$$" && mv "$BASE/daemon.heartbeat.tmp.$$" "$BASE/daemon.heartbeat"
  notice_tick
  log_trim
  # pid/start 文件可能被外部清理或丢失：守护每轮自愈补写，
  # 避免 status 显示"未运行"、看门狗误判后反复拉起失败。
  [ "$(cat "$PIDF" 2>/dev/null)" = "$$" ] || echo $$ > "$PIDF"
  [ -s "$BASE/daemon.start" ] || awk '{print $22}' /proc/$$/stat > "$BASE/daemon.start"
}
daemon_cleanup(){
  local dc_rc=$?
  trap - 0
  log "daemon exit pid=$$ rc=$dc_rc"
  RST_OK=; RST_SKIP=; RST_FAIL=
  module_status_write exit
  if [ "$(cat "$PIDF" 2>/dev/null)" = "$$" ]; then rm -f "$PIDF" "$BASE/daemon.start" "$BASE/daemon.heartbeat"; fi
  exit "$dc_rc"
}
trap daemon_cleanup 0
trap 'log "daemon signal TERM pid=$$"; exit 143' TERM
trap 'log "daemon signal INT pid=$$"; exit 130' INT
trap '' HUP
daemon_heartbeat
log "daemon started pid=$$"
module_status_write start

# 开机应用未确认时补执行一次。boot-apply 的结论落在 boot.apply.state：
#   applied + verdict=1  有失败项
#   skipped reason=lock  开机没拿到操作锁
#   applied + ready=0    写路径未就绪就下发了
# 这三种情况开机那一次本来就没写全，这里立刻补一遍，不必等到 30s/5min 的常规复核。
# 同一份结论只补一次（boot.repair.done 记指纹），失败也不反复刷。
daemon_boot_repair(){
  [ -f "$BASE/boot.apply.state" ] || return 0
  local bs bd fp
  bs=$(sed -n 's/^state=//p' "$BASE/boot.apply.state" 2>/dev/null | head -1)
  bd=$(sed -n 's/^detail=//p' "$BASE/boot.apply.state" 2>/dev/null | head -1)
  case "$bs" in
    applied) case "$bd" in *verdict=1*|*ready=0*) ;; *) return 0;; esac;;
    skipped) ;;
    *) return 0;;
  esac
  fp="$bs|$bd"
  [ "$(cat "$BASE/boot.repair.done" 2>/dev/null)" = "$fp" ] && return 0
  printf '%s' "$fp" > "$BASE/boot.repair.done" 2>/dev/null
  log "boot repair: state=$bs detail=$bd -> waiting for writable services"
  # 守护在后台等写路径可用：真机实测开机早期写路径到 1~3 分钟才全通，
  # 这里立刻重发只会再失败一次。等待不阻塞开机（守护本身是后台进程）。
  _brw=${REPAIR_READY_WAIT:-180}
  case "$_brw" in ''|*[!0-9]*) _brw=180;; esac
  _bi=0; _bh=0
  while [ "$_bi" -lt "$_brw" ]; do
    # 等待期间必须继续心跳：看门狗按 WD_STALE(默认120s) 判死，静默等待会被杀掉重启。
    daemon_heartbeat
    if svc_write_ready; then
      _bh=$((_bh + 1))
      [ "$_bh" -ge 2 ] && break
    else
      _bh=0
    fi
    sleep 5
    _bi=$((_bi + 5))
  done
  if [ "$_bh" -lt 2 ]; then
    log "boot repair: write path still not ready after ${_brw}s, skip this round (drift check will retry)"
    return 0
  fi
  log "boot repair: writable after ${_bi}s, re-applying"
  if op_lock_acquire_wait daemon-boot-repair 10; then
    ap_result_reset
    apply_enabled_all >/dev/null 2>&1
    log "boot repair done rc=$?"
    op_lock_release
  else
    log "boot repair skipped: operation lock busy"
  fi
}
daemon_boot_repair

# 息屏检测（只在息屏/前台为空/低频校验时调用）
# 亮屏判断：优先读背光节点（一次 cat，微秒级）；节点缺失/读不到才回落 dumpsys power
screen_awake(){
  local b v
  for b in /sys/class/backlight/*/brightness; do
    [ -e "$b" ] || continue
    v=$(cat "$b" 2>/dev/null)
    case "$v" in
      ''|*[!0-9]*) ;;
      0) echo 0; return;;
      *) echo 1; return;;
    esac
  done
  dumpsys -t 4 power 2>/dev/null | grep -m1 'mWakefulness=' | grep -q 'Awake' && echo 1 || echo 0
}
# 每 10 轮用真实电源状态复核一次，避免个别机型熄屏后背光值不为 0 导致长期误判亮屏
screen_awake_hard(){ dumpsys -t 4 power 2>/dev/null | grep -m1 'mWakefulness=' | grep -q 'Awake' && echo 1 || echo 0; }
# 只读取当前焦点窗口包名：grep -m1 提前结束，CPU 开销远低于完整 dumpsys
focus_pkg(){ fg_pkg; }
# 息屏刷新率：息屏时把上限压到 SLEEP_FPS，亮屏恢复日常档位。
# 只在状态切换时写一次（幂等），不改 min_refresh_rate，避免触发显示模式切换。
sleep_fps_apply(){ # 1=息屏 0=亮屏恢复
  local v
  case "${SLEEP_FPS:-0}" in ''|*[!0-9]*) return 0;; esac
  [ "$SLEEP_FPS" = 0 ] && return 0
  # 游戏在前台时息屏不压帧：压完亮屏要重新拉回设备最高档，中间容易掉帧/被系统记成省电态
  [ "$1" = 1 ] && [ "$(in_game)" = 1 ] && return 0
  if [ "$1" = 1 ]; then
    v="$SLEEP_FPS"
  elif [ "$(in_game)" = 1 ]; then
    # 游戏里亮屏：恢复成设备最高档，不要写回日常档位值，否则会把游戏刷新率压住
    v=$(sf_game_max)
  else
    if [ "${SF_RATE:-auto}" = auto ]; then v=$(sf_game_max); else v="$SF_RATE"; fi
  fi
  case "$v" in ''|*[!0-9]*) return 0;; esac
  settings put system peak_refresh_rate "$v" >/dev/null 2>&1
  settings put secure user_refresh_rate "$v" >/dev/null 2>&1
  settings put secure miui_refresh_rate "$v" >/dev/null 2>&1
  log "sleep fps: screen=$1 peak=$v"
  return 0
}


n=0; last_game=''; miss=0; miss_fg=''; vis_keep_fg=''; fg=''; screen_on=0; sleep_applied=0; lag=0
[ "$(screen_awake)" = 1 ] && screen_on=1
while :; do
  daemon_heartbeat
  load_conf
  # 巡检节奏跟随模式档位：eco 息屏 30s / 前台 10s，日用 10s / 6s
  NAP_FG=${DAEMON_FG_NAP:-6}; case "$NAP_FG" in ''|*[!0-9]*|0) NAP_FG=6;; esac
  NAP_IDLE=${DAEMON_IDLE_NAP:-10}; case "$NAP_IDLE" in ''|*[!0-9]*|0) NAP_IDLE=10;; esac
  # 游戏临时保护到期释放（文件不存在时零开销）
  game_temp_tick
  if [ "$screen_on" != 1 ]; then
    if [ "$(screen_awake)" = 1 ]; then
      screen_on=1
      if [ "$sleep_applied" = 1 ]; then sleep_fps_apply 0; sleep_applied=0; fi
    else
      sleep "$NAP_IDLE"
      continue
    fi
  fi
  # 前台包名每轮都采：真机实测"点了游戏 5 分钟才识别"就是被下面的 10 轮门控拖出来的。
  # dmpg 只取一次焦点行、grep -m1 命中即停，几十毫秒量级，每轮一次可以接受。
  fg=$(focus_pkg)
  printf '%s\n' "$fg" > "$BASE/fg.last" 2>/dev/null
  # 呼出面板/终端会抢前台：这一类样本直接丢弃，保持上一轮的游戏状态，
  # 避免"看一眼面板就切回日常 90Hz"
  if [ -n "$fg" ] && fg_is_panel "$fg"; then
    [ -n "$last_game" ] && fg="$last_game" || fg=''
    _panel_seen=1
  else
    _panel_seen=0
  fi
  # 焦点与上一轮的游戏不一致时，回落 Resumed 再判一次：应用侧边栏、游戏内"连接丢失"
  # 这类弹窗会抢 mCurrentFocus，但 Resumed Activity 仍是游戏。不加这一步，弹窗一出现
  # 就会被当成"退出游戏"，游戏里刚写的 120Hz 立刻被改回日常档。
  if [ -n "$last_game" ] && [ "$fg" != "$last_game" ]; then
    _ra=$(resumed_pkg)
    [ -n "$_ra" ] && game_known "$_ra" && fg="$_ra"
  fi
  # 前台为空时确认屏幕状态；另外每 ~30s 低频校验一次，避免息屏后空转。
  # 复核轮（n%10=0）用 dumpsys 真值，其余轮用背光节点（轻量）。
  if [ -z "$fg" ] || [ $((n % 10)) = 0 ]; then
    if [ $((n % 10)) = 0 ]; then _saw=$(screen_awake_hard); else _saw=$(screen_awake); fi
    if [ "$_saw" != 1 ]; then
      screen_on=0
      if [ -n "$last_game" ]; then
        oldg=$last_game; last_game=''; miss=0
        log "screen off: $oldg -> release cool, game temp released"
        apply_cool
        if [ "$F_SF" = 1 ] || [ "${F_GAMEFORCE:-0}" = 1 ]; then apply_sf; elif [ "$F_GAME" = 1 ]; then sf_peak_restore; fi
        # 语义改为「只在游戏运行时保护」：熄屏/切走立即释放，不留 10 分钟尾巴
        game_temp_release
      fi
      if [ "$sleep_applied" != 1 ]; then sleep_fps_apply 1; sleep_applied=1; fi
      sleep "$NAP_IDLE"
      continue
    fi
  fi
  # 临时保护的完整游戏回到前台：取消临时保护
  if [ -f "$GAME_TEMP_PKG" ]; then
    _gtp=$(cat "$GAME_TEMP_PKG" 2>/dev/null)
    [ -n "$fg" ] && [ "$fg" = "$_gtp" ] && game_temp_release
  fi
  # --- game detect / lock ---
  if [ "$F_GAME" = 1 ]; then
    if [ -n "$fg" ] && game_known "$fg"; then
      miss=0
      if [ "$fg" != "$last_game" ]; then
        log "game detected: $fg -> lock $(sf_game_max)"
        printf '%s %s\n' "$fg" "$(date +%s)" > "$BASE/daemon.game.tmp" 2>/dev/null \
          && mv -f "$BASE/daemon.game.tmp" "$BASE/daemon.game" 2>/dev/null
        last_game=$fg; vis_keep_fg=''
        sf_game_lock_on && apply_sf
        apply_cool
      fi
      if sf_game_lock_on; then
        # 保持设备最高刷新率（自动跟随屏幕支持的最大档，如 120/144）：只写上限与落点三项，
        # 不碰 MIUI 场景 fps 通道 plugin_refresh_rate（写它会把游戏前台钉在 90）。
        # 真机实测：只在"值不相等"时补写会被 MIUI 游戏场景/前后台切换打回——
        # settings 里明明已经是 120，实际 activeMode 却是 90（那 120 只在外那一刻生效）。
        # 所以游戏内改成每秒无条件重写一遍（开销仅 3 次 settings put），和系统对顶。
        gm=$(sf_game_max)
        settings put system peak_refresh_rate "$gm" >/dev/null 2>&1
        settings put secure user_refresh_rate "$gm" >/dev/null 2>&1
        settings put secure miui_refresh_rate "$gm" >/dev/null 2>&1
        tl=$(sget system thermal_limit_refresh_rate)
        [ -n "$tl" ] && [ "$tl" != "0" ] && settings put system thermal_limit_refresh_rate 0 >/dev/null 2>&1
        # 生效核对：连写 5 轮实际刷新率还没到最高档，就记一条带真值的诊断日志，
        # 便于区分"写入没落地"和"落地了但被显示服务按回去"。
        _now=$(sf_fps_int)
        if [ -n "$_now" ] && [ "$_now" != "$gm" ]; then
          lag=$((lag + 1))
          if [ "$lag" -ge 5 ]; then
            lag=0
            log "game rate stuck: want ${gm}Hz actual $(sf_fps) (peak=$(sget system peak_refresh_rate) secure=$(sget secure user_refresh_rate)/$(sget secure miui_refresh_rate))"
          fi
        else
          lag=0
        fi
      fi
      if [ "$F_COOL" = 1 ]; then
        bg=$(cool_big_now); mg=$(cool_mid_now)
        c=$(cat "$CPUD_BIG"/scaling_max_freq 2>/dev/null)
        m=$(cat "$CPUD_MID"/scaling_max_freq 2>/dev/null)
        need=0
        case "$c" in ''|*[!0-9]*) ;; *) [ "$c" -gt "$bg" ] && need=1;; esac
        case "$m" in ''|*[!0-9]*) ;; *) [ "$m" -gt "$mg" ] && need=1;; esac
        [ "$need" = 1 ] && apply_cool
        # 温度自适应：每 5 轮(15s)检查一次，热了降护档、凉了升宽档
        [ $((n % 5)) = 0 ] && cool_adapt
      fi
    else
      # 前台不是游戏，但游戏窗口还 visible（小窗/浮层/侧边栏盖在上面）时不算退出：
      # 之前把这类宿主包名写死进忽略名单，全屏用那个应用时游戏后台也会一直锁最高档。
      # 这里按"游戏窗口是否仍可见"判，遮挡保持 120、真正切走才回日常。
      if [ -n "$last_game" ] && [ "$fg" != "$last_game" ] && game_visible "$last_game"; then
        if [ "$fg" != "$vis_keep_fg" ]; then
          vis_keep_fg=$fg
          log "game occluded: $last_game 仍可见（前台=$fg）-> 保持锁帧，不判退出"
        fi
        miss=0; miss_fg=''
      else
      # fg 为空 = 本轮没采到样本（例如 dumpsys 被系统限流），绝不能当成"游戏已退出"。
      # 只有连续采到同一个非游戏前台才累计：单次采样抖动（切换动画、浮层抢焦点）
      # 会把阈值在 1 秒内打满，游戏里刚写的 120Hz 就被自己改回日常 90Hz。
      if [ -n "$fg" ]; then
        if [ "$fg" = "$miss_fg" ]; then miss=$((miss + 1)); else miss_fg=$fg; miss=1; fi
        if [ -n "$last_game" ] && [ "$miss" -ge 5 ]; then
          oldg=$last_game; _m=$miss; last_game=''; miss=0; miss_fg=''; vis_keep_fg=''
          log "game left: $oldg (foreground=$fg 连续 ${_m} 轮) -> adaptive, game temp released"
          apply_cool
          if [ "$F_SF" = 1 ] || [ "${F_GAMEFORCE:-0}" = 1 ]; then apply_sf; elif [ "$F_GAME" = 1 ]; then sf_peak_restore; fi
          # 退出游戏立即释放临时保护（不再保留 10 分钟），把后台交回系统
          game_temp_release
        fi
      fi
      fi
    fi
  fi
  # --- 更新检查：每 6 小时一次（原来每 ~10 分钟联网探测，最坏 5×6s curl，
  #     属于持续的射频/网络唤醒源；这里用时间戳守卫，首次运行会立即查一次） ---
  if [ $((n % 10)) = 0 ]; then
    _ulk="$BASE/update.notify.at"
    _ula=$(cat "$_ulk" 2>/dev/null)
    case "$_ula" in ''|*[!0-9]*) _ula=0;; esac
    if [ $(( $(date +%s) - _ula )) -ge 21600 ]; then
      echo "$(date +%s)" > "$_ulk.tmp" 2>/dev/null && mv "$_ulk.tmp" "$_ulk" 2>/dev/null
      ( exec 9>&-; sh "$MODDIR/scripts/update.sh" notify >/dev/null 2>&1 ) &
    fi
  fi
  # --- slow path: drift checks every ~30s（不再生成 status / 不再扫描 usagestats） ---
  if [ $((n % 10)) = 0 ]; then
    if sf_game_lock_on; then
      _tl=$(sget system thermal_limit_refresh_rate)
      if [ -n "$fg" ] && game_known "$fg"; then
        _gm=$(sf_game_max); _pk=$(sget system peak_refresh_rate)
        _ur=$(sget secure user_refresh_rate); _mr=$(sget secure miui_refresh_rate)
        { [ "$(sf_fps_int)" != "$_gm" ] || { [ -n "$_tl" ] && [ "$_tl" != "0" ]; } || { [ -n "$_pk" ] && [ "$_pk" != "$_gm" ]; } || { [ -n "$_ur" ] && [ "$_ur" != "$_gm" ]; } || { [ -n "$_mr" ] && [ "$_mr" != "$_gm" ]; }; } && apply_sf
      elif [ "${F_GAMEFORCE:-0}" = 1 ]; then
        # 强制满帧：不看前台是谁，按"游戏档已到最高"判漂移。它不参与 min 期望
        # （开的时候会把 min 下限放开），所以不能落到下面按档位比 min 的分支——
        # 否则每 30 秒都会被判一次"漂移"并重放 apply_sf。
        _gm=$(sf_game_max); _pk=$(sget system peak_refresh_rate)
        _ur=$(sget secure user_refresh_rate); _mr=$(sget secure miui_refresh_rate)
        { [ "$(sf_fps_int)" != "$_gm" ] || { [ -n "$_pk" ] && [ "$_pk" != "$_gm" ]; } || { [ -n "$_ur" ] && [ "$_ur" != "$_gm" ]; } || { [ -n "$_mr" ] && [ "$_mr" != "$_gm" ]; }; } && apply_sf
      elif [ "$F_SF" = 1 ]; then
        _mn=$(sget system min_refresh_rate); _pk=$(sget system peak_refresh_rate)
        # min 的期望值随档位走：锁了具体档位就该等于该档，自适应才该是 null。
        # 旧写法一律当「min 非空即漂移」，锁档时每 30s 都会重放 apply_sf（且旧代码顺带删掉 min）。
        _mne=$(sf_min_expect); _mnd=0
        if [ -z "$_mne" ]; then
          { [ -n "$_mn" ] && [ "$_mn" != "null" ]; } && _mnd=1
        else
          [ "$_mn" != "$_mne" ] && _mnd=1
        fi
        { [ -z "$last_game" ] && { [ "$_pk" != "$(sf_rate_expect)" ] || [ "$_mnd" = 1 ] || { [ -n "$_pl" ] && [ "$_pl" != "-1" ]; }; }; } && apply_sf
      fi
    fi
    if [ "$F_WALT" = 1 ]; then
      [ "$(cat "$CPUD_MID"/walt/up_rate_limit_us 2>/dev/null)" = "$WALT_UP" ] || apply_walt
    fi
    # 日常上限漂移复核：perfd/perflock 会把 scaling_max_freq 顶回去，每 ~30s 对一次
    if [ "$F_COOL" = 1 ] && [ -z "$last_game" ]; then
      _cb=$(cap_big_now); _cm=$(cap_mid_now)
      _needcap=0
      case "$_cb" in ''|0) ;; *) _cur6=$(cat "$CPUD_BIG"/scaling_max_freq 2>/dev/null); case "$_cur6" in ''|*[!0-9]*) ;; *) [ "$_cur6" -gt "$_cb" ] && _needcap=1;; esac;; esac
      case "$_cm" in ''|0) ;; *) _cur0=$(cat "$CPUD_MID"/scaling_max_freq 2>/dev/null); case "$_cur0" in ''|*[!0-9]*) ;; *) [ "$_cur0" -gt "$_cm" ] && _needcap=1;; esac;; esac
      [ "$_needcap" = 1 ] && apply_cool
    fi
    if [ "$F_DEX2OAT" = 1 ]; then
      di=$(cat /dev/cpuctl/dex2oat/cpu.idle 2>/dev/null)
      ds=$(cat /dev/cpuctl/dex2oat/cpu.shares 2>/dev/null)
      if [ "$di" != "$DEX_IDLE" ] || { [ "$DEX_IDLE" != "1" ] && [ "$ds" != "$DEX_SHARES" ]; }; then apply_dex; fi
    fi
  fi
  # --- message whitelist / disable re-assert every 5min ---
  if [ $((n % 100)) = 0 ]; then
    # 每 5 分钟刷新一次运行状态文件（很轻：只写一个小文件）
    RST_OK=; RST_SKIP=; RST_FAIL=
    module_status_write periodic
    if [ "$F_KEEPALIVE" = 1 ]; then
      for p in $MSG_WHITELIST; do
        pkg_installed "$p" || continue
        # 重新下发前先写快照，保证"一键还原"一定能还原这些项
        [ "$(wl_has "$p")" = 1 ] || wl_grant_one "$p"
        b=$(bucket_of "$p")
        case "$b" in ''|*[!0-9]*) ;; *) [ "$b" -gt 20 ] && { snap_add keep bucket "$p" "$b"; am set-standby-bucket "$p" active >/dev/null 2>&1; };; esac
      done
    fi
    for f in debloat services; do
      [ "$f" = debloat ] && { [ "$F_DEBLOAT" = 1 ] || continue; list=$DEBLOAT_PKGS; }
      [ "$f" = services ] && { [ "$F_SERVICES" = 1 ] || continue; list=$SERVICES_PKGS; }
      for p in $list; do
        [ "$(pkg_enabled "$p")" = 0 ] || {
          snap_add "$f" pm "$p" "$(pkg_enabled "$p")"
          pm disable-user --user 0 "$p" >/dev/null 2>&1; log "$f: re-disabled $p"
        }
      done
    done
  fi
  n=$((n + 1))
  if [ -f "$LOG" ] && [ "$(wc -c < "$LOG")" -gt 65536 ]; then
    tail -n 100 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
  fi
  # 面板打开时缓存过期会留 status.want 标记：由本进程重建缓存（面板那边直接用旧数据秒开）。
  # 限流：缓存 30s 内刚写过就不再重算，避免面板反复打开把守护进程拖成高频采集。
  if [ -f "$BASE/status.want" ]; then
    _cache_age=99999
    [ -f "$BASE/status.cache" ] && _cache_age=$(( $(date +%s) - $(stat -c %Y "$BASE/status.cache" 2>/dev/null || echo 0) ))
    rm -f "$BASE/status.want" 2>/dev/null
    if [ "$_cache_age" -ge 30 ]; then
      sh "$MODDIR/scripts/status.sh" --emit > "$BASE/status.cache.tmp.$$" 2>/dev/null \
        && mv "$BASE/status.cache.tmp.$$" "$BASE/status.cache"
    fi
  fi
  # 面板活跃期间保持 status.out 新鲜（面板只 cat 文件，慢采集全在守护侧后台做）。
  # status.hit 由 status.sh 每次响应时 touch：60 秒内请求过才算"面板在看着"，
  # 闲置时不生成，避免 1 分钟几次的 pm list / getprop 全量白白耗电。
  if [ -f "$BASE/status.hit" ]; then
    _ha=$(( $(date +%s) - $(stat -c %Y "$BASE/status.hit" 2>/dev/null || echo 0) ))
    _oa=$(( $(date +%s) - $(stat -c %Y "$BASE/status.out" 2>/dev/null || echo 0) ))
    _bl=$(( $(date +%s) - $(stat -c %Y "$BASE/status.build" 2>/dev/null || echo 0) ))
    if [ "$_ha" -lt 60 ] && [ "$_oa" -ge 8 ] && [ "$_bl" -ge 8 ]; then
      date +%s > "$BASE/status.build" 2>/dev/null
      ( exec 9>&-; MODDIR="$MODDIR" CACHE="$BASE/status.cache" setsid sh -c \
          'T="$CACHE.tmp.$$"; sh "$MODDIR/scripts/status.sh" --emit > "$T" 2>/dev/null && mv -f "$T" "$CACHE" && STATUS_NO_FAST=1 sh "$MODDIR/scripts/status.sh" >/dev/null 2>&1' ) >/dev/null 2>&1 &
    fi
  fi
  # 游戏中 1s 复核：系统显示服务会把 secure 两项异步改回，慢了会被追上。
  # 非游戏态但开了游戏锁帧/刷新率功能时用 2s：保证"点开游戏很快就识别"；
  # 其它情况仍用档位节奏，避免无谓唤醒。
  if [ -n "$last_game" ]; then sleep 1
  elif [ "$F_GAME" = 1 ] || [ "$F_SF" = 1 ]; then sleep 2
  else sleep "$NAP_FG"; fi
done
