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
daemon_heartbeat(){
  date +%s > "$BASE/daemon.heartbeat.tmp.$$" && mv "$BASE/daemon.heartbeat.tmp.$$" "$BASE/daemon.heartbeat"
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

# 息屏检测（只在息屏/前台为空/低频校验时调用）
screen_awake(){ dumpsys -t 2 power 2>/dev/null | grep -m1 'mWakefulness=' | grep -q 'Awake' && echo 1 || echo 0; }
# 只读取当前焦点窗口包名：grep -m1 提前结束，CPU 开销远低于完整 dumpsys
focus_pkg(){ dumpsys -t 2 window 2>/dev/null | grep -m1 mCurrentFocus | sed -n 's/.* u0 \([^\/ ]*\)\/.*/\1/p'; }

n=0; last_game=''; miss=0; fg=''; screen_on=0
[ "$(screen_awake)" = 1 ] && screen_on=1
while :; do
  daemon_heartbeat
  load_conf
  # 游戏临时保护到期释放（文件不存在时零开销）
  game_temp_tick
  if [ "$screen_on" != 1 ]; then
    if [ "$(screen_awake)" = 1 ]; then
      screen_on=1
    else
      sleep 10
      continue
    fi
  fi
  fg=$(focus_pkg)
  # 前台为空时确认屏幕状态；另外每 ~30s 低频校验一次，避免息屏后空转
  if [ -z "$fg" ] || [ $((n % 10)) = 0 ]; then
    if [ "$(screen_awake)" != 1 ]; then
      screen_on=0
      if [ -n "$last_game" ]; then
        oldg=$last_game; last_game=''; miss=0
        log "screen off: $oldg -> release cool + game temp protect"
        [ "$F_COOL" = 1 ] && cool_uncap
        game_temp_start "$oldg"
      fi
      sleep 10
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
        [ "$F_COOL" = 1 ] && cool_uncap
        [ "$F_SF" = 1 ] && apply_sf
        game_temp_start "$oldg"
      fi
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
        { [ -z "$last_game" ] && { [ "$_pk" != "$(sf_rate_expect)" ] || { [ -n "$_mn" ] && [ "$_mn" != "null" ]; } || { [ -n "$_pl" ] && [ "$_pl" != "-1" ]; }; }; } && apply_sf
      fi
    fi
    if [ "$F_WALT" = 1 ]; then
      [ "$(cat /sys/devices/system/cpu/cpufreq/policy0/walt/up_rate_limit_us 2>/dev/null)" = "$WALT_UP" ] || apply_walt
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
    # 每 5 分钟检查一次更新（放后台，避免拖慢守护巡检）
    ( exec 9>&-; sh "$MODDIR/scripts/update.sh" notify >/dev/null 2>&1 ) &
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
  # 游戏中 3s 刷新锁定状态；普通前台（刷视频等）6s 检测一次前台变化
  if [ -n "$last_game" ]; then sleep 3; else sleep 6; fi
done
