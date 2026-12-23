#!/system/bin/sh
# Alone_panel - emit JSON status for WebUI
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
. "$MODDIR/scripts/util.sh"
load_conf
. "$MODDIR/scripts/cpufreq.sh"

jstr(){ printf '"%s"' "$1"; }

# 一次性抓取批量数据，避免每包多次 fork（WebUI 卡顿主因）
BATCH_WL=""
BATCH_PKGS=""
BATCH_PM=""
batch_load(){
  [ -n "$BATCH_WL" ] && return 0
  BATCH_WL=$(cmd deviceidle whitelist 2>/dev/null)
  BATCH_PKGS=$(pm list packages 2>/dev/null | sed 's/^package://' | tr '\n' ' ')
  BATCH_PM=$(pm list packages -d 2>/dev/null | sed 's/^package://' | tr '\n' ' ')
}
b_has(){ case " $BATCH_PKGS " in *" $1 "*) return 0;; *) return 1;; esac; }
b_enabled(){ case " $BATCH_PM " in *" $1 "*) echo 0;; *) echo 1;; esac; }
b_wl(){ case "$BATCH_WL" in *",$1,"*) echo 1;; *) echo 0;; esac; }

keep_json(){
  local out='[' first=1 p all
  for p in $KEEP_PKGS; do
    [ $first = 1 ] || out="$out,"; first=0
    all=$(appops_all "$p")
    out="$out{\"pkg\":\"$p\",\"installed\":$(b_has "$p" && echo 1 || echo 0),\"wl\":$(b_wl "$p"),\"bucket\":\"$(bucket_of "$p")\",\"runbg\":\"$(appops_get "$all" RUN_IN_BACKGROUND)\",\"anybg\":\"$(appops_get "$all" RUN_ANY_IN_BACKGROUND)\",\"hib\":\"$(appops_get "$all" AUTO_REVOKE_PERMISSIONS_IF_UNUSED)\"}"
  done
  printf '%s]' "$out"
}
pm_json(){ # pkgs
  local out='[' first=1 p
  for p in $1; do
    [ $first = 1 ] || out="$out,"; first=0
    out="$out{\"pkg\":\"$p\",\"enabled\":$(b_enabled "$p")}"
  done
  printf '%s]' "$out"
}
tags_json(){
  local out='[' first=1 t lv
  # 直接用 getprop 取每个 tag：mksh(/system/bin/sh) 下那段 sed 转义解析会失败，
  # 逐次 getprop 最稳（13 个约 60ms，且结果有缓存）
  for t in $LOG_TAGS; do
    [ $first = 1 ] || out="$out,"; first=0
    lv=$(getprop "persist.log.tag.$t" 2>/dev/null)
    out="$out{\"tag\":\"$t\",\"level\":\"$lv\"}"
  done
  printf '%s]' "$out"
}
suggest_json(){ # candidates exclude_list
  local out='[' first=1 p
  for p in $1; do
    b_has "$p" || continue
    list_has "$2" "$p" && continue
    [ "$(b_enabled "$p")" = 1 ] || continue
    [ $first = 1 ] || out="$out,"; first=0
    out="$out\"$p\""
  done
  printf '%s]' "$out"
}

daemon_running(){ daemon_alive && echo 1 || echo 0; }

W0=/sys/devices/system/cpu/cpufreq/policy0/walt
W6=/sys/devices/system/cpu/cpufreq/policy6/walt
D=/dev/cpuctl/dex2oat

# ---- 缓存：WebUI 打开时直接读缓存，避免 1s 同步等待 ----
CACHE=$BASE/status.cache
CACHE_TTL=90
cache_valid(){
  [ -f "$CACHE" ] || return 1
  local age now mt
  now=$(date +%s); mt=$(stat -c %Y "$CACHE" 2>/dev/null || echo 0)
  age=$((now - mt))
  [ "$age" -ge 0 ] && [ "$age" -lt "$CACHE_TTL" ]
}
if [ "${1:-}" = "--emit" ]; then
  : # 直接生成，不走缓存
elif [ "${FORCE_FRESH:-0}" = 1 ] || ! cache_valid; then
  sh "$0" --emit > "$CACHE.tmp.$$" 2>/dev/null && mv "$CACHE.tmp.$$" "$CACHE"
fi
if [ "${1:-}" != "--emit" ] && [ -f "$CACHE" ]; then
  # Keep expensive metrics cached, but always read process identity/heartbeat live.
  _dj=$(daemon_json)
  _cj=$(cf_live_json)
  sed -e "s/\"daemon\":{[^}]*}/\"daemon\":$_dj/" -e "s/\"cpulive\":{[^}]*}/\"cpulive\":$_cj/" "$CACHE"
  exit 0
fi
batch_load

printf '{'
printf '"ver":"1.5.3","daemon":%s,' "$(daemon_json)"
printf '"profile":"%s",' "$PROFILE"
printf '"device":{"name":"%s","model":"%s","brand":"%s"},' \
  "$(json_escape "$(device_name)")" "$(json_escape "$(getprop ro.product.model)")" "$(json_escape "$(getprop ro.product.brand)")"
printf '"features":{"sf":%s,"smart":%s,"debloat":%s,"walt":%s,"services":%s,"keep":%s,"dex":%s,"logs":%s,"game":%s,"cool":%s,"cpufreq":%s},' \
  "$F_SF" "$F_SMART" "$F_DEBLOAT" "$F_WALT" "$F_SERVICES" "$F_KEEPALIVE" "$F_DEX2OAT" "$F_LOGS" "$F_GAME" "$F_COOL" "$F_CPUFREQ"
printf '"cool":{"cap":%s,"mid":%s,"p6_max":"%s","p6_hw":"%s","p0_max":"%s","p0_hw":"%s","active":%s,"auto":%s,"step":"%s","hot_max":%s,"hot_mid":%s,"hot_t":%s,"cool_t":%s,"temp":%s},' \
  "$COOL_MAX" "$COOL_MID" "$(cat /sys/devices/system/cpu/cpufreq/policy6/scaling_max_freq 2>/dev/null)" "$(cat /sys/devices/system/cpu/cpufreq/policy6/cpuinfo_max_freq 2>/dev/null)" \
  "$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq 2>/dev/null)" "$(cat /sys/devices/system/cpu/cpufreq/policy0/cpuinfo_max_freq 2>/dev/null)" \
  "$([ "$(in_game)" = 1 ] && [ "$(cat /sys/devices/system/cpu/cpufreq/policy6/scaling_max_freq 2>/dev/null)" = "$(cool_big_now)" ] && echo 1 || echo 0)" \
  "${COOL_AUTO:-1}" "$(cool_step)" "${COOL_HOT_MAX:-2841600}" "${COOL_HOT_MID:-2227200}" "${COOL_HOT_TEMP:-88000}" "${COOL_COOL_TEMP:-82000}" "$(cpu_temp_max)"
printf '"sf":{"peak":"%s","min":"%s","plugin":"%s","user":"%s","miui":"%s","active":"%s","res":"%s","pref":"%s","match":"%s"},' \
  "$(sget system peak_refresh_rate)" "$(sget system min_refresh_rate)" "$(sget system plugin_refresh_rate)" \
  "$(sget secure user_refresh_rate)" "$(sget secure miui_refresh_rate)" \
  "$(sf_fps)" "$(sf_res)" "$(pref_norm)" "$(match_pref)"
printf '"game":{"pkgs":%s,"fg":"%s","sf_override":"%s","gm_disabled":"%s"},' \
  "$(pm_json "$GAME_PKGS")" "$(dumpsys window 2>/dev/null | grep -m1 mCurrentFocus | sed -n 's/.* u0 \([^\/ ]*\)\/.*/\1/p')" \
  "$(getprop ro.surface_flinger.game_default_frame_rate_override)" "$(getprop debug.graphics.game_default_frame_rate.disabled)"
printf '"smart":{"is_smart_fps":"%s","content_detect":"%s","idle_hint":"%s","optimal":"%s","dpps":"%s","fps_switch":"%s","idle_fps":"%s"},' \
  "$(sget system is_smart_fps)" "$(getprop ro.surface_flinger.use_content_detection_for_refresh_rate)" \
  "$(getprop vendor.display.enable_idle_content_fps_hint)" "$(getprop vendor.display.enable_optimal_refresh_rate)" \
  "$(getprop vendor.display.enable_dpps_dynamic_fps)" "$(getprop ro.vendor.fps.switch.default)" "$(getprop persist.vendor.disable_idle_fps)"
printf '"walt":{"cfg_up":%s,"cfg_down":%s,"p0":{"up":%s,"down":%s},"p6":{"up":%s,"down":%s}},' \
  "$WALT_UP" "$WALT_DOWN" "$(cat $W0/up_rate_limit_us 2>/dev/null || echo -1)" "$(cat $W0/down_rate_limit_us 2>/dev/null || echo -1)" \
  "$(cat $W6/up_rate_limit_us 2>/dev/null || echo -1)" "$(cat $W6/down_rate_limit_us 2>/dev/null || echo -1)"
printf '"dex":{"cfg_shares":%s,"cfg_idle":%s,"cfg_uclamp":"%s","shares":"%s","idle":"%s","uclamp":"%s"},' \
  "$DEX_SHARES" "$DEX_IDLE" "$DEX_UCLAMP" "$(cat $D/cpu.shares 2>/dev/null)" "$(cat $D/cpu.idle 2>/dev/null)" "$(cat $D/cpu.uclamp.max 2>/dev/null)"
printf '"cpufreq":%s,' "$(cf_json)"
printf '"cpulive":%s,' "$(cf_live_json)"
printf '"keep":%s,' "$(keep_json)"
printf '"debloat":%s,' "$(pm_json "$DEBLOAT_PKGS")"
printf '"services":%s,' "$(pm_json "$SERVICES_PKGS")"
printf '"logs":{"cfg_size":"%s","cur_size":"%s","persist":"%s","tags":%s},' \
  "$LOGD_SIZE" "$(logd_cur)" "$(getprop persist.logd.size)" "$(tags_json)"
printf '"psi":{"cpu_some":%s,"cpu_full":%s,"mem_some":%s,"io_some":%s},' \
  "$(psi_some cpu || echo 0)" "$(psi_full cpu || echo 0)" "$(psi_some memory || echo 0)" "$(psi_some io || echo 0)"
printf '"suggest_keep":%s,' "$(suggest_json 'com.tencent.mm com.tencent.mobileqq com.ss.android.ugc.aweme com.coolapk.market dev.mapleai.code com.alibaba.android.rimet com.eg.android.AlipayGphone com.quark.browser com.miui.gallery com.android.calendar com.android.deskclock me.weishu.kernelsu io.github.yylsping.coolapkpurifier' "$KEEP_PKGS")"
printf '"suggest_svc":%s' "$(suggest_json 'com.xiaomi.vipaccount com.android.quicksearchbox com.miui.voiceassist com.miui.personalassistant com.miui.voiceassistProxy com.miui.voiceassistoverlay' "$SERVICES_PKGS")"
printf '}\n'