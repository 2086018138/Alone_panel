#!/system/bin/sh
# Alone_panel - apply features (snapshot original values first)
MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
. "$MODDIR/scripts/util.sh"
load_conf

apply_sf(){
  local res w h
  res=$(sf_res); res=${res:-1080x2400}; w=${res%x*}; h=${res#*x}
  snap_add sf setting_sys peak_refresh_rate "$(sget system peak_refresh_rate)"
  snap_add sf setting_sys min_refresh_rate "$(sget system min_refresh_rate)"
  snap_add sf setting_sys plugin_refresh_rate "$(sget system plugin_refresh_rate)"
  snap_add sf setting_sec user_refresh_rate "$(sget secure user_refresh_rate)"
  snap_add sf setting_sec miui_refresh_rate "$(sget secure miui_refresh_rate)"
  snap_add sf displaymode pref "$(pref_norm)"
  snap_add sf setting_sys thermal_limit_refresh_rate "$(sget system thermal_limit_refresh_rate)"
  if [ "$(in_game)" = 1 ]; then
    # 游戏内只写 MIUI 的「场景 fps 通道」plugin_refresh_rate=120 → SceneFps 120，
    # 实测 sgamece 不闪退、不 relaunch。绝不写 min_refresh_rate，也不调
    # set-user-preferred-display-mode：那会触发显示模式/密度切换 → Activity
    # relaunch → Unity 的 onDestroy killProcess 闪退。
    settings put system plugin_refresh_rate 120
    # MIUI 温控会写 thermal_limit_refresh_rate=60（约 8 分钟后），把刷新率死死压到 60，
    # plugin_refresh_rate=120 压不过它 → 游戏内清掉，退出后还原（见下）
    tl=$(sget system thermal_limit_refresh_rate)
    if [ "$tl" != "0" ] && [ -n "$tl" ]; then
      settings put system thermal_limit_refresh_rate 0
      log "apply sf: GAME cleared thermal_limit_refresh_rate (was $tl)"
    fi
    log "apply sf: GAME scene-fps 120 (plugin_refresh_rate=120)"
    return 0
  fi
  settings put system peak_refresh_rate 120
  settings put system plugin_refresh_rate -1
  settings put secure user_refresh_rate 120
  settings put secure miui_refresh_rate 120
  settings delete system min_refresh_rate >/dev/null 2>&1
  # 退出游戏后把温控刷新率限制还原成原值（出厂为 0；若 MIUI 温控自己设了就保持它的值）
  snapv=$(grep -F "$(printf 'sf\tsetting_sys\tthermal_limit_refresh_rate\t')" "$SNAP/sf.kv" 2>/dev/null | head -1 | cut -f4)
  if [ -n "$snapv" ]; then
    cur=$(sget system thermal_limit_refresh_rate)
    if [ "$cur" != "$snapv" ] && [ "$cur" = "0" ]; then
      settings put system thermal_limit_refresh_rate "$snapv"
      log "apply sf: restored thermal_limit_refresh_rate -> $snapv"
    fi
  fi
  if [ -n "$(pref_norm)" ]; then
    cmd display clear-user-preferred-display-mode >/dev/null 2>&1
  fi
  log "apply sf: adaptive base (peak=120, idle downclock allowed)"
}

apply_smart(){
  local p
  snap_add smart setting_sys is_smart_fps "$(sget system is_smart_fps)"
  snap_add smart matchpref pref "$(match_pref)"
  for p in ro.surface_flinger.use_content_detection_for_refresh_rate \
           vendor.display.enable_idle_content_fps_hint \
           vendor.display.enable_optimal_refresh_rate \
           vendor.display.enable_dpps_dynamic_fps \
           ro.vendor.fps.switch.default \
           persist.vendor.disable_idle_fps \
           persist.sys.smartpower.displaycamerafpsenable; do
    snap_add smart prop "$p" "$(getprop "$p")"
  done
  settings put system is_smart_fps 0
  cmd display set-match-content-frame-rate-pref 0 >/dev/null 2>&1
  $RP ro.surface_flinger.use_content_detection_for_refresh_rate false
  $RP vendor.display.enable_idle_content_fps_hint 0
  $RP vendor.display.enable_optimal_refresh_rate 0
  $RP vendor.display.enable_dpps_dynamic_fps 0
  $RP ro.vendor.fps.switch.default false
  setprop persist.vendor.disable_idle_fps false
  setprop persist.sys.smartpower.displaycamerafpsenable false
  # 游戏场景误判总闸（视频/相机场景降帧会把游戏压到60Hz）
  snap_add smart prop ro.vendor.display.video_or_camera_fps.support true
  $RP ro.vendor.display.video_or_camera_fps.support false
  # 保留日常 idle/触摸降帧与 HAL 自刷新（省电降温）；此前实验性关闭，现恢复出厂默认
  snap_add smart prop ro.vendor.mi_sf.enable_tp_idle_automode true
  snap_add smart prop ro.vendor.mi_sf.enable_automode_for_maxfps_setting true
  snap_add smart prop ro.vendor.mi_sf.support_automode_for_normalfps true
  snap_add smart prop vendor.display.enable_hal_self_refresh 1
  $RP ro.vendor.mi_sf.enable_tp_idle_automode true
  $RP ro.vendor.mi_sf.enable_automode_for_maxfps_setting true
  $RP ro.vendor.mi_sf.support_automode_for_normalfps true
  $RP vendor.display.enable_hal_self_refresh 1
  log "apply smart: content-match off, game-scene gate off, idle downclock RESTORED"
}

apply_disable_list(){ # feature pkg...
  local f="$1" p; shift
  for p in "$@"; do
    [ -n "$p" ] || continue
    pkg_installed "$p" || { log "$f: skip missing $p"; continue; }
    snap_add "$f" pm "$p" "$(pkg_enabled "$p")"
    pm disable-user --user 0 "$p" >/dev/null 2>&1
    am force-stop "$p" >/dev/null 2>&1
    log "$f: disabled $p"
  done
}
apply_debloat(){ apply_disable_list debloat $DEBLOAT_PKGS; }
apply_services(){ apply_disable_list services $SERVICES_PKGS; }

apply_walt(){
  local c d
  for c in 0 6; do
    d=/sys/devices/system/cpu/cpufreq/policy$c/walt
    [ -d "$d" ] || continue
    snap_add walt sysfs "$d/up_rate_limit_us" "$(cat "$d/up_rate_limit_us" 2>/dev/null)"
    snap_add walt sysfs "$d/down_rate_limit_us" "$(cat "$d/down_rate_limit_us" 2>/dev/null)"
    echo "$WALT_UP" > "$d/up_rate_limit_us" 2>/dev/null
    echo "$WALT_DOWN" > "$d/down_rate_limit_us" 2>/dev/null
  done
  log "apply walt: up=${WALT_UP}us down=${WALT_DOWN}us (policy0+policy6)"
}

# 消息白名单：只对用户勾选的应用放宽后台限制；取消勾选立即恢复系统默认
wl_grant_one(){
  local p="$1" b
  [ -n "$p" ] || return 0
  pkg_installed "$p" || return 0
  snap_add keep wl "$p" "$(wl_has "$p")"
  snap_add keep bucket "$p" "$(bucket_of "$p")"
  snap_add keep appops "$p/RUN_IN_BACKGROUND" "$(appops_mode "$p" RUN_IN_BACKGROUND)"
  snap_add keep appops "$p/RUN_ANY_IN_BACKGROUND" "$(appops_mode "$p" RUN_ANY_IN_BACKGROUND)"
  snap_add keep appops "$p/AUTO_REVOKE_PERMISSIONS_IF_UNUSED" "$(appops_mode "$p" AUTO_REVOKE_PERMISSIONS_IF_UNUSED)"
  cmd deviceidle whitelist +"$p" >/dev/null 2>&1
  cmd appops set "$p" RUN_IN_BACKGROUND allow >/dev/null 2>&1
  cmd appops set "$p" RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1
  cmd appops set "$p" AUTO_REVOKE_PERMISSIONS_IF_UNUSED ignore >/dev/null 2>&1
  b=$(bucket_of "$p")
  case "$b" in ''|*[!0-9]*) ;; *) [ "$b" -gt 20 ] && am set-standby-bucket "$p" active >/dev/null 2>&1;; esac
}
wl_revoke_pkg(){
  local p="$1" b
  [ -n "$p" ] || return 0
  cmd deviceidle whitelist -"$p" >/dev/null 2>&1
  cmd appops set "$p" RUN_IN_BACKGROUND default >/dev/null 2>&1
  cmd appops set "$p" RUN_ANY_IN_BACKGROUND default >/dev/null 2>&1
  cmd appops set "$p" AUTO_REVOKE_PERMISSIONS_IF_UNUSED default >/dev/null 2>&1
  # 系统默认 standby bucket 交还系统管理（active 作为初始档）
  b=$(bucket_of "$p")
  case "$b" in
    ''|*[!0-9]*) ;;
    *) am set-standby-bucket "$p" active >/dev/null 2>&1;;
  esac
  snap_del_pkg keep "$p"
  log "wl revoke: $p (ops default, doze off, bucket reset)"
}

apply_keep(){
  local p
  for p in $MSG_WHITELIST; do wl_grant_one "$p"; done
  log "apply msgwl: $(echo $MSG_WHITELIST | wc -w) pkgs"
}

# 游戏进入后台后的临时保护（固定 10 分钟，最多保留最近一个游戏）
GAME_TEMP_PKG=$BASE/game_temp.pkg
GAME_TEMP_UNTIL=$BASE/game_temp.until
game_temp_release(){
  local p
  p=$(cat "$GAME_TEMP_PKG" 2>/dev/null)
  [ -n "$p" ] || { rm -f "$GAME_TEMP_PKG" "$GAME_TEMP_UNTIL"; return 0; }
  # 仅撤销临时保护记录；若该包同时是消息白名单则不动
  if ! list_has "$MSG_WHITELIST" "$p"; then wl_revoke_pkg "$p"; fi
  rm -f "$GAME_TEMP_PKG" "$GAME_TEMP_UNTIL"
  log "game temp released: $p"
}
game_temp_start(){
  local p="$1" old until
  [ "$GAME_TEMP_ON" = 1 ] || return 0
  [ -n "$p" ] || return 0
  list_has "$MSG_WHITELIST" "$p" && return 0
  pkg_installed "$p" || return 0
  old=$(cat "$GAME_TEMP_PKG" 2>/dev/null)
  if [ -n "$old" ]; then
    [ "$old" = "$p" ] && return 0
    game_temp_release
  fi
  wl_grant_one "$p"
  printf '%s\n' "$p" > "$GAME_TEMP_PKG.tmp" && mv "$GAME_TEMP_PKG.tmp" "$GAME_TEMP_PKG"
  until=$(( $(date +%s) + GAME_TEMP_MIN * 60 ))
  printf '%s\n' "$until" > "$GAME_TEMP_UNTIL"
  log "game temp protect: $p ${GAME_TEMP_MIN}min"
}
game_temp_tick(){
  local p until now
  [ -f "$GAME_TEMP_PKG" ] || [ -f "$GAME_TEMP_UNTIL" ] || return 0
  until=$(cat "$GAME_TEMP_UNTIL" 2>/dev/null)
  case "$until" in ''|*[!0-9]*) until=0;; esac
  now=$(date +%s)
  if [ "$now" -ge "$until" ]; then
    p=$(cat "$GAME_TEMP_PKG" 2>/dev/null)
    game_temp_release
    log "game temp expired: $p"
  fi
}

apply_dex(){
  local d=/dev/cpuctl/dex2oat
  [ -d "$d" ] || { log "apply dex: group missing"; return 0; }
  snap_add dex shares "$d/cpu.shares" "$(cat "$d/cpu.shares" 2>/dev/null)"
  snap_add dex idle "$d/cpu.idle" "$(cat "$d/cpu.idle" 2>/dev/null)"
  snap_add dex uclamp "$d/cpu.uclamp.max" "$(cat "$d/cpu.uclamp.max" 2>/dev/null)"
  echo "$DEX_SHARES" > "$d/cpu.shares" 2>/dev/null
  echo "$DEX_IDLE" > "$d/cpu.idle" 2>/dev/null
  echo "$DEX_UCLAMP" > "$d/cpu.uclamp.max" 2>/dev/null
  log "apply dex: shares=$DEX_SHARES idle=$DEX_IDLE uclamp=$DEX_UCLAMP"
}

apply_logs(){
  local t
  for t in $LOG_TAGS; do
    snap_add logs prop "persist.log.tag.$t" "$(getprop "persist.log.tag.$t")"
    setprop "persist.log.tag.$t" S
  done
  snap_add logs logd size "$(logd_cur)"
  snap_add logs prop persist.logd.size "$(getprop persist.logd.size)"
  logcat -G "$LOGD_SIZE" >/dev/null 2>&1
  setprop persist.logd.size "$LOGD_SIZE"
  log "apply logs: $(echo $LOG_TAGS | wc -w) tags silenced, logd=$LOGD_SIZE"
}

cool_cap_one(){ # policy dir, cap值, 名称
  local d="$1" cap="$2" name="$3" cur
  [ -d "$d" ] || return 0
  snap_add cool sysfsmax "$d/scaling_max_freq" "$(cat "$d/scaling_max_freq" 2>/dev/null)"
  cur=$(cat "$d/scaling_max_freq" 2>/dev/null)
  case "$cur" in ''|*[!0-9]*) return 0;; esac
  if [ "$cur" -gt "$cap" ]; then
    echo "$cap" > "$d/scaling_max_freq" 2>/dev/null
    log "apply cool: game ${name} cap ${cap}kHz (was $cur)"
  fi
}
cool_uncap_one(){ # policy dir, cap值
  local d="$1" cap="$2" cur cm
  cur=$(cat "$d/scaling_max_freq" 2>/dev/null)
  cm=$(cat "$d/cpuinfo_max_freq" 2>/dev/null)
  # 只解除我们自己的限制；温控压得更低时不抬高，交还 mi_thermald
  if [ "$cur" = "$cap" ] && [ -n "$cm" ] && [ "$cm" -gt "$cur" ]; then
    echo "$cm" > "$d/scaling_max_freq" 2>/dev/null
    log "cool: cap released $d -> $cm kHz"
  fi
}

# 把某簇上限设到指定值（可升可降；不高于硬件上限）
cool_force_one(){
  local d="$1" cap="$2" cur hw
  [ -d "$d" ] || return 0
  cur=$(cat "$d/scaling_max_freq" 2>/dev/null)
  hw=$(cat "$d/cpuinfo_max_freq" 2>/dev/null)
  [ -n "$cap" ] && [ -n "$cur" ] && [ -n "$hw" ] || return 0
  [ "$cap" -gt "$hw" ] && cap="$hw"
  [ "$cur" = "$cap" ] && return 0
  echo "$cap" > "$d/scaling_max_freq" 2>/dev/null && log "cool: force $d -> $cap kHz (was $cur)"
}
apply_cool(){
  if [ "$(in_game)" = 1 ]; then
    snap_add cool sysfsmax /sys/devices/system/cpu/cpufreq/policy6/scaling_max_freq "$(cat /sys/devices/system/cpu/cpufreq/policy6/scaling_max_freq 2>/dev/null)"
    snap_add cool sysfsmax /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq "$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq 2>/dev/null)"
    # 大核簇 (cpu6-7) + 中核簇 (cpu0-5)
    cool_cap_one /sys/devices/system/cpu/cpufreq/policy6 "$(cool_big_now)" "big-core"
    cool_cap_one /sys/devices/system/cpu/cpufreq/policy0 "$(cool_mid_now)" "mid-core"
  else
    cool_uncap
  fi
}
cool_uncap(){
  local b m
  b=$(cat /sys/devices/system/cpu/cpufreq/policy6/scaling_max_freq 2>/dev/null)
  m=$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq 2>/dev/null)
  # 只解除我们自己设过的上限（宽档或护档），温控压得更低时不抬高
  case "$b" in "$COOL_MAX"|"$COOL_HOT_MAX") cool_uncap_one /sys/devices/system/cpu/cpufreq/policy6 "$b";; esac
  case "$m" in "$COOL_MID"|"$COOL_HOT_MID") cool_uncap_one /sys/devices/system/cpu/cpufreq/policy0 "$m";; esac
  cool_set_step wide
}

# 温度自适应：热了降到护档，凉了（且护档已保持 >=60s）升回宽档
cool_adapt(){
  local tm step now last
  [ "$COOL_AUTO" = 1 ] || return 0
  [ "$(in_game)" = 1 ] || return 0
  tm=$(cpu_temp_max)
  [ -n "$tm" ] && [ "$tm" -gt 0 ] || return 0
  step=$(cool_step)
  now=$(date +%s)
  if [ "$step" != guard ] && [ "$tm" -ge "$COOL_HOT_TEMP" ]; then
    cool_set_step guard
    cool_force_one /sys/devices/system/cpu/cpufreq/policy6 "$COOL_HOT_MAX"
    cool_force_one /sys/devices/system/cpu/cpufreq/policy0 "$COOL_HOT_MID"
    printf '%s\n' "$now" > "$BASE/cool.last_down" 2>/dev/null
    log "cool: CPU $((tm / 1000)).$((tm % 1000 / 100))C >= HOT($COOL_HOT_TEMP) -> guard (big=$COOL_HOT_MAX mid=$COOL_HOT_MID)"
  elif [ "$step" = guard ] && [ "$tm" -le "$COOL_COOL_TEMP" ]; then
    last=$(cat "$BASE/cool.last_down" 2>/dev/null || echo 0)
    case "$last" in ''|*[!0-9]*) last=0;; esac
    if [ $((now - last)) -ge 60 ]; then
      cool_set_step wide
      cool_force_one /sys/devices/system/cpu/cpufreq/policy6 "$COOL_MAX"
      cool_force_one /sys/devices/system/cpu/cpufreq/policy0 "$COOL_MID"
      log "cool: CPU $((tm / 1000)).$((tm % 1000 / 100))C <= COOL($COOL_COOL_TEMP) -> wide (big=$COOL_MAX mid=$COOL_MID)"
    fi
  fi
}

apply_game(){
  snap_add game prop ro.surface_flinger.game_default_frame_rate_override "$(getprop ro.surface_flinger.game_default_frame_rate_override)"
  snap_add game prop debug.graphics.game_default_frame_rate.disabled "$(getprop debug.graphics.game_default_frame_rate.disabled)"
  $RP ro.surface_flinger.game_default_frame_rate_override 120
  setprop debug.graphics.game_default_frame_rate.disabled true
  log "apply game: $(echo $GAME_PKGS | wc -w) games watched, sf game override=120"
}

# 该功能开关是否为开启状态（0/1）
feat_enabled(){ case "$1" in
  sf) [ "${F_SF:-0}" = 1 ];; smart) [ "${F_SMART:-0}" = 1 ];; debloat) [ "${F_DEBLOAT:-0}" = 1 ];;
  walt) [ "${F_WALT:-0}" = 1 ];; services) [ "${F_SERVICES:-0}" = 1 ];; keep) [ "${F_KEEPALIVE:-0}" = 1 ];;
  dex) [ "${F_DEX2OAT:-0}" = 1 ];; logs) [ "${F_LOGS:-0}" = 1 ];; game) [ "${F_GAME:-0}" = 1 ];;
  cool) [ "${F_COOL:-0}" = 1 ];; cpufreq) [ "${F_CPUFREQ:-0}" = 1 ];; *) return 0;; esac; }
# 只应用开关为 1 的功能（一键还原后所有开关为 0，此处不会重放任何策略）
apply_enabled_all(){
  local f
  for f in sf smart game cool walt services debloat dex logs keep cpufreq; do
    feat_enabled "$f" || continue
    apply_feature "$f"
  done
}

apply_feature(){
  case "$1" in
    sf) apply_sf;; smart) apply_smart;; debloat) apply_debloat;; walt) apply_walt;;
    services) apply_services;; keep) apply_keep;; dex) apply_dex;; logs) apply_logs;; game) apply_game;; cool) apply_cool;;
    cpufreq) sh "$MODDIR/scripts/cpufreq.sh" apply;;
    all) apply_enabled_all;;
    *) echo "unknown feature: $1" >&2; return 2;;
  esac
}

[ "${0##*/}" = "apply.sh" ] && apply_feature "${1:-all}"
return 0 2>/dev/null || true