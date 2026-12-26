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
exec 9>"$BASE/daemon.lock"
/data/adb/ksu/bin/busybox flock -n 9 || exit 0
if daemon_alive; then exit 0; fi
daemon_detach_groups
umask 077
echo $$ > "$PIDF"
awk '{print $22}' /proc/$$/stat > "$BASE/daemon.start"
notice_tick(){
  # 公告 TTL 6h：只判时间戳，命中就退，零网络开销
  _na=$(cat "$BASE/notice.at" 2>/dev/null); case "$_na" in ''|*[!0-9]*) _na=0;; esac
  [ $(( $(date +%s) - _na )) -lt 1800 ] && return 0
  [ -f "$BASE/notice.lock" ] && return 0
  sh "$MODDIR/scripts/update.sh" notice >/dev/null 2>&1
}
daemon_heartbeat(){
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
  dumpsys -t 2 power 2>/dev/null | grep -m1 'mWakefulness=' | grep -q 'Awake' && echo 1 || echo 0
}
# 每 10 轮用真实电源状态复核一次，避免个别机型熄屏后背光值不为 0 导致长期误判亮屏
screen_awake_hard(){ dumpsys -t 2 power 2>/dev/null | grep -m1 'mWakefulness=' | grep -q 'Awake' && echo 1 || echo 0; }
# 只读取当前焦点窗口包名：grep -m1 提前结束，CPU 开销远低于完整 dumpsys
focus_pkg(){ dumpsys -t 2 window 2>/dev/null | grep -m1 mCurrentFocus | sed -n 's/.* u0 \([^\/ ]*\)\/.*/\1/p'; }
# 息屏刷新率：息屏时把上限压到 SLEEP_FPS，亮屏恢复日常档位。
# 只在状态切换时写一次（幂等），不改 min_refresh_rate，避免触发显示模式切换。
sleep_fps_apply(){ # 1=息屏 0=亮屏恢复
  local v
  case "${SLEEP_FPS:-0}" in ''|*[!0-9]*) return 0;; esac
  [ "$SLEEP_FPS" = 0 ] && return 0
  if [ "$1" = 1 ]; then
    v="$SLEEP_FPS"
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


n=0; last_game=''; miss=0; fg=''; screen_on=0; sleep_applied=0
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
  # 游戏进程轻量探测：pidof 只读 /proc，开销比 dumpsys window 低两个量级。
  # 没有游戏进程在跑时不再每轮 dumpsys，只每 10 轮兜底一次。
  gr=0
  for _gp in $GAME_PKGS; do
    [ -n "$(pidof "$_gp" 2>/dev/null)" ] && { gr=1; break; }
  done
  if [ "$gr" = 1 ] || [ $((n % 10)) = 0 ]; then fg=$(focus_pkg); else fg=''; fi
  # 前台为空时确认屏幕状态；另外每 ~30s 低频校验一次，避免息屏后空转。
  # 复核轮（n%10=0）用 dumpsys 真值，其余轮用背光节点（轻量）。
  if [ -z "$fg" ] || [ $((n % 10)) = 0 ]; then
    if [ $((n % 10)) = 0 ]; then _saw=$(screen_awake_hard); else _saw=$(screen_awake); fi
    if [ "$_saw" != 1 ]; then
      screen_on=0
      if [ -n "$last_game" ]; then
        oldg=$last_game; last_game=''; miss=0
        log "screen off: $oldg -> release cool + game temp protect"
        apply_cool
        game_temp_start "$oldg"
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
    if [ -n "$fg" ] && list_has "$GAME_PKGS" "$fg"; then
      miss=0
      if [ "$fg" != "$last_game" ]; then
        log "game detected: $fg -> lock $(sf_game_max)"
        last_game=$fg
        [ "$F_SF" = 1 ] && apply_sf
        apply_cool
      fi
      if [ "$F_SF" = 1 ]; then
        # 保持设备最高刷新率（自动跟随屏幕支持的最大档，如 120/144）：MIUI 游戏场景
        # 可能把场景 fps 降档（dumpsys display: SceneFps fps=60），此时重新写
        # plugin_refresh_rate 把它拉回最高（不触发 relaunch）
        pl=$(sget system plugin_refresh_rate); tl=$(sget system thermal_limit_refresh_rate)
        gm=$(sf_game_max)
        if [ "$(sf_fps_int)" != "$gm" ] || { [ -n "$pl" ] && [ "$pl" != "$gm" ]; } || { [ -n "$tl" ] && [ "$tl" != "0" ]; }; then
          apply_sf
          log "game relock: $fg now $(sf_fps) Hz"
        fi
      fi
      if [ "$F_COOL" = 1 ]; then
        bg=$(cool_big_now); mg=$(cool_mid_now)
        c=$(cat /sys/devices/system/cpu/cpufreq/policy6/scaling_max_freq 2>/dev/null)
        m=$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq 2>/dev/null)
        need=0
        case "$c" in ''|*[!0-9]*) ;; *) [ "$c" -gt "$bg" ] && need=1;; esac
        case "$m" in ''|*[!0-9]*) ;; *) [ "$m" -gt "$mg" ] && need=1;; esac
        [ "$need" = 1 ] && apply_cool
        # 温度自适应：每 5 轮(15s)检查一次，热了降护档、凉了升宽档
        [ $((n % 5)) = 0 ] && cool_adapt
      fi
    else
      miss=$((miss + 1))
      if [ -n "$last_game" ] && [ "$miss" -ge 3 ]; then
        oldg=$last_game; last_game=''; miss=0
        log "game left: $oldg -> adaptive + game temp protect"
        apply_cool
        [ "$F_SF" = 1 ] && apply_sf
        game_temp_start "$oldg"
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
    if [ "$F_SF" = 1 ]; then
      _pl=$(sget system plugin_refresh_rate); _tl=$(sget system thermal_limit_refresh_rate)
      if [ -n "$fg" ] && list_has "$GAME_PKGS" "$fg"; then
        _gm=$(sf_game_max)
        { [ "$(sf_fps_int)" != "$_gm" ] || { [ -n "$_pl" ] && [ "$_pl" != "$_gm" ]; } || { [ -n "$_tl" ] && [ "$_tl" != "0" ]; }; } && apply_sf
      else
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
      [ "$(cat /sys/devices/system/cpu/cpufreq/policy0/walt/up_rate_limit_us 2>/dev/null)" = "$WALT_UP" ] || apply_walt
    fi
    # 日常上限漂移复核：perfd/perflock 会把 scaling_max_freq 顶回去，每 ~30s 对一次
    if [ "$F_COOL" = 1 ] && [ -z "$last_game" ]; then
      _cb=$(cap_big_now); _cm=$(cap_mid_now)
      _needcap=0
      case "$_cb" in ''|0) ;; *) _cur6=$(cat /sys/devices/system/cpu/cpufreq/policy6/scaling_max_freq 2>/dev/null); case "$_cur6" in ''|*[!0-9]*) ;; *) [ "$_cur6" -gt "$_cb" ] && _needcap=1;; esac;; esac
      case "$_cm" in ''|0) ;; *) _cur0=$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq 2>/dev/null); case "$_cur0" in ''|*[!0-9]*) ;; *) [ "$_cur0" -gt "$_cm" ] && _needcap=1;; esac;; esac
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
  # 游戏中 3s 刷新锁定状态；普通前台（刷视频等）6s 检测一次前台变化
  if [ -n "$last_game" ]; then sleep 3; else sleep "$NAP_FG"; fi
done
