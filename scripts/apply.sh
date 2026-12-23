#!/system/bin/sh
# Alone_panel - apply features (snapshot original values first)
MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
. "$MODDIR/scripts/util.sh"
load_conf

apply_sf(){
  local res w h
  res=$(sf_res); res=${res:-1080x2400}; w=${res%x*}; h=${res#*x}
  snap_add sf setting_sys peak_refresh_rate "$(settings get system peak_refresh_rate)"
  snap_add sf setting_sys min_refresh_rate "$(settings get system min_refresh_rate)"
  snap_add sf setting_sys plugin_refresh_rate "$(settings get system plugin_refresh_rate)"
  snap_add sf setting_sec user_refresh_rate "$(settings get secure user_refresh_rate)"
  snap_add sf setting_sec miui_refresh_rate "$(settings get secure miui_refresh_rate)"
  snap_add sf displaymode pref "$(pref_norm)"
  if [ "$(in_game)" = 1 ]; then
    # 游戏内只写 MIUI 的「场景 fps 通道」plugin_refresh_rate=120 → SceneFps 120，
    # 实测 sgamece 不闪退、不 relaunch。绝不写 min_refresh_rate，也不调
    # set-user-preferred-display-mode：那会触发显示模式/密度切换 → Activity
    # relaunch → Unity 的 onDestroy killProcess 闪退。
    settings put system plugin_refresh_rate 120
    log "apply sf: GAME scene-fps 120 (plugin_refresh_rate=120)"
    return 0
  fi
  settings put system peak_refresh_rate 120
  settings put system plugin_refresh_rate -1
  settings put secure user_refresh_rate 120
  settings put secure miui_refresh_rate 120
  settings delete system min_refresh_rate >/dev/null 2>&1
  if [ -n "$(pref_norm)" ]; then
    cmd display clear-user-preferred-display-mode >/dev/null 2>&1
  fi
  log "apply sf: adaptive base (peak=120, idle downclock allowed)"
}

apply_smart(){
  local p
  snap_add smart setting_sys is_smart_fps "$(settings get system is_smart_fps)"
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

restrict_keep_pkg(){ # eco 档：把不在保活名单里的应用真正限制住（撤销白名单+禁止后台）
  local p="$1" b
  pkg_installed "$p" || return 0
  keep_all_add "$p"
  snap_add keep wl "$p" "$(wl_has "$p")"
  snap_add keep bucket "$p" "$(bucket_of "$p")"
  snap_add keep appops "$p/RUN_IN_BACKGROUND" "$(appops_mode "$p" RUN_IN_BACKGROUND)"
  snap_add keep appops "$p/RUN_ANY_IN_BACKGROUND" "$(appops_mode "$p" RUN_ANY_IN_BACKGROUND)"
  snap_add keep appops "$p/AUTO_REVOKE_PERMISSIONS_IF_UNUSED" "$(appops_mode "$p" AUTO_REVOKE_PERMISSIONS_IF_UNUSED)"
  cmd deviceidle whitelist -"$p" >/dev/null 2>&1
  cmd appops set "$p" RUN_IN_BACKGROUND ignore >/dev/null 2>&1
  cmd appops set "$p" RUN_ANY_IN_BACKGROUND ignore >/dev/null 2>&1
  b=$(bucket_of "$p")
  case "$b" in ''|*[!0-9]*) ;; *) [ "$b" -lt 40 ] && am set-standby-bucket "$p" 40 >/dev/null 2>&1;; esac
  am force-stop "$p" >/dev/null 2>&1
  log "restrict: $p (whitelist off, run-bg ignore, bucket 40, force-stopped)"
}

apply_keep(){
  local p b
  for p in $KEEP_PKGS; do
    pkg_installed "$p" || continue
    keep_all_add "$p"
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
  done
  log "apply keep: $(echo $KEEP_PKGS | wc -w) pkgs reinforced"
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
apply_cool(){
  if [ "$(in_game)" = 1 ]; then
    # 大核簇 (cpu6-7)
    cool_cap_one /sys/devices/system/cpu/cpufreq/policy6 "$COOL_MAX" "big-core"
    # 中核簇 (cpu0-5)：不压的话 6 核能冲到 3.53GHz，SoC 照样上 100°C
    cool_cap_one /sys/devices/system/cpu/cpufreq/policy0 "$COOL_MID" "mid-core"
  else
    cool_uncap
  fi
}
cool_uncap(){
  cool_uncap_one /sys/devices/system/cpu/cpufreq/policy6 "$COOL_MAX"
  cool_uncap_one /sys/devices/system/cpu/cpufreq/policy0 "$COOL_MID"
}

apply_game(){
  snap_add game prop ro.surface_flinger.game_default_frame_rate_override "$(getprop ro.surface_flinger.game_default_frame_rate_override)"
  snap_add game prop debug.graphics.game_default_frame_rate.disabled "$(getprop debug.graphics.game_default_frame_rate.disabled)"
  $RP ro.surface_flinger.game_default_frame_rate_override 120
  setprop debug.graphics.game_default_frame_rate.disabled true
  log "apply game: $(echo $GAME_PKGS | wc -w) games watched, sf game override=120"
}

apply_feature(){
  case "$1" in
    sf) apply_sf;; smart) apply_smart;; debloat) apply_debloat;; walt) apply_walt;;
    services) apply_services;; keep) apply_keep;; dex) apply_dex;; logs) apply_logs;; game) apply_game;; cool) apply_cool;;
    all) apply_sf; apply_smart; apply_debloat; apply_walt; apply_services; apply_keep; apply_dex; apply_logs; apply_game; apply_cool;;
    *) echo "unknown feature: $1" >&2; return 2;;
  esac
}

[ "${0##*/}" = "apply.sh" ] && apply_feature "${1:-all}"
return 0 2>/dev/null || true