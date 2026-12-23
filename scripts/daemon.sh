#!/system/bin/sh
# Alone_panel - guard daemon: game auto-detect (3s) + drift re-assert (30s)
# Android mksh closes manually opened descriptors for external commands.
if [ -n "${KSH_VERSION:-}" ] && [ -x /data/adb/ksu/bin/busybox ]; then
  exec /data/adb/ksu/bin/busybox ash "$0" "$@"
fi
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
. "$MODDIR/scripts/util.sh"
. "$MODDIR/scripts/apply.sh"
load_conf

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
  if [ "$(cat "$PIDF" 2>/dev/null)" = "$$" ]; then rm -f "$PIDF" "$BASE/daemon.start" "$BASE/daemon.heartbeat"; fi
  exit "$dc_rc"
}
trap daemon_cleanup 0
trap 'log "daemon signal TERM pid=$$"; exit 143' TERM
trap 'log "daemon signal INT pid=$$"; exit 130' INT
trap '' HUP
daemon_heartbeat
log "daemon started pid=$$"

fg_pkg(){ dumpsys -t 2 window 2>/dev/null | grep -m1 mCurrentFocus | sed -n 's/.* u0 \([^\/ ]*\)\/.*/\1/p'; }
screen_awake(){ dumpsys -t 2 power 2>/dev/null | grep -m1 'mWakefulness=' | grep -q 'Awake' && echo 1 || echo 0; }

n=0; last_game=''; miss=0
while :; do
  daemon_heartbeat
  load_conf
  # 熄屏省电：不做任何 dumpsys 轮询，只在每 10 秒检查一次是否亮屏
  if [ "$(screen_awake)" != 1 ]; then
    if [ -n "$last_game" ]; then
      miss=$((miss + 1))
      if [ "$miss" -ge 2 ]; then
        log "screen off: $last_game -> release cool"
        last_game=''; miss=0
        [ "$F_COOL" = 1 ] && cool_uncap
      fi
    fi
    sleep 10
    continue
  fi
  # --- fast path: game foreground auto-lock, every 3s ---
  if [ "$F_GAME" = 1 ] && [ "$F_SF" = 1 ]; then
    fg=$(fg_pkg)
    if [ -n "$fg" ] && list_has "$GAME_PKGS" "$fg"; then
      miss=0
      if [ "$fg" != "$last_game" ]; then
        log "game detected: $fg -> lock 120"
        last_game=$fg
        apply_sf
      fi
      # 保持 120：MIUI 游戏场景可能把场景 fps 降到 60（dumpsys display: SceneFps fps=60），
      # 此时重新写 plugin_refresh_rate=120 把它拉回 120（不触发 relaunch）
      pl=$(sget system plugin_refresh_rate); tl=$(sget system thermal_limit_refresh_rate)
      if [ "$(sf_fps_int)" != "120" ] || { [ -n "$pl" ] && [ "$pl" != "120" ]; } || { [ -n "$tl" ] && [ "$tl" != "0" ]; }; then
        apply_sf
        log "game relock: $fg now $(sf_fps) Hz"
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
        log "game left: $last_game -> adaptive"
        last_game=''
        miss=0
        [ "$F_COOL" = 1 ] && cool_uncap
        [ "$F_SF" = 1 ] && apply_sf
      fi
    fi
  fi
  # --- slow path: drift checks every 30s ---
  if [ $((n % 5)) = 0 ]; then
    # 后台预热常用应用缓存（usagestats 扫描较慢，不能放前台）
    ( exec 9>&-; common_refresh >/dev/null 2>&1 ) &
    # 预热 WebUI 状态缓存（TTL 90s，每 15s 刷新，确保打开面板秒开无等待）
    /system/bin/timeout 12 /system/bin/sh "$MODDIR/scripts/status.sh" --emit 9>&- > "$BASE/status.cache.daemon.$$" 2>>"$BASE/daemon.stderr.log" && mv "$BASE/status.cache.daemon.$$" "$BASE/status.cache"
    if [ "$F_SF" = 1 ]; then
      _pl=$(sget system plugin_refresh_rate); _tl=$(sget system thermal_limit_refresh_rate)
      if [ "$(in_game)" = 1 ]; then
        { [ "$(sf_fps_int)" != "120" ] || { [ -n "$_pl" ] && [ "$_pl" != "120" ]; } || { [ -n "$_tl" ] && [ "$_tl" != "0" ]; }; } && apply_sf
      else
        _mn=$(sget system min_refresh_rate)
        { [ -z "$last_game" ] && { { [ -n "$_mn" ] && [ "$_mn" != "null" ]; } || { [ -n "$_pl" ] && [ "$_pl" != "-1" ]; }; }; } && apply_sf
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
  # --- keepalive / disable re-assert every 5min ---
  if [ $((n % 100)) = 0 ]; then
    # 每 5 分钟检查一次更新（放后台，避免拖慢守护巡检）
    ( exec 9>&-; sh "$MODDIR/scripts/update.sh" notify >/dev/null 2>&1 ) &
    if [ "$F_KEEPALIVE" = 1 ]; then
      for p in $KEEP_PKGS; do
        pkg_installed "$p" || continue
        [ "$(wl_has "$p")" = 1 ] || cmd deviceidle whitelist +"$p" >/dev/null 2>&1
        b=$(bucket_of "$p")
        case "$b" in ''|*[!0-9]*) ;; *) [ "$b" -gt 20 ] && am set-standby-bucket "$p" active >/dev/null 2>&1;; esac
      done
    fi
    for f in debloat services; do
      [ "$f" = debloat ] && { [ "$F_DEBLOAT" = 1 ] || continue; list=$DEBLOAT_PKGS; }
      [ "$f" = services ] && { [ "$F_SERVICES" = 1 ] || continue; list=$SERVICES_PKGS; }
      for p in $list; do
        [ "$(pkg_enabled "$p")" = 0 ] || { pm disable-user --user 0 "$p" >/dev/null 2>&1; log "$f: re-disabled $p"; }
      done
    done
  fi
  n=$((n + 1))
  if [ -f "$LOG" ] && [ "$(wc -c < "$LOG")" -gt 65536 ]; then
    tail -n 100 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
  fi
  sleep 3
done