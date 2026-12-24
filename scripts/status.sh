#!/system/bin/sh
# Alone_panel - emit JSON status for WebUI (按需生成：面板打开/手动刷新时才执行)
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
. "$MODDIR/scripts/util.sh"
load_conf
. "$MODDIR/scripts/cpufreq.sh"

jstr(){ printf '"%s"' "$1"; }

# 一次性抓取批量数据，避免每包多次 fork（仅按需生成时读取）
BATCH_PKGS=""
BATCH_PM=""
batch_load(){
  [ -n "$BATCH_PKGS" ] && return 0
  BATCH_PKGS=$(pm list packages 2>/dev/null | sed 's/^package://' | tr '\n' ' ')
  BATCH_PM=$(pm list packages -d 2>/dev/null | sed 's/^package://' | tr '\n' ' ')
}
b_has(){ case " $BATCH_PKGS " in *" $1 "*) return 0;; *) return 1;; esac; }
b_enabled(){ case " $BATCH_PM " in *" $1 "*) echo 0;; *) echo 1;; esac; }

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
  for t in $LOG_TAGS; do
    [ $first = 1 ] || out="$out,"; first=0
    lv=$(gp_c "persist.log.tag.$t")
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
msgwl_json(){
  local out='[' first=1 p
  for p in $MSG_WHITELIST; do
    valid_token "$p" || continue
    [ $first = 1 ] || out="$out,"; first=0
    out="$out\"$p\""
  done
  printf '%s]' "$out"
}

daemon_running(){ daemon_alive && echo 1 || echo 0; }

W0=/sys/devices/system/cpu/cpufreq/policy0/walt
W6=/sys/devices/system/cpu/cpufreq/policy6/walt
D=/dev/cpuctl/dex2oat

# ---- 缓存：默认 120s；守护进程不再预热，只有面板请求时才生成 ----
CACHE=$BASE/status.cache
CACHE_TTL=${STATUS_CACHE_TTL:-120}
case "$CACHE_TTL" in ''|*[!0-9]*) CACHE_TTL=120;; esac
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

# ---- 以下只在真正生成时执行：批量读取，减少 fork ----
batch_load
props_load
# 合并读取 settings：一次 settings list 解析出需要的键（避免几十次 settings get）
S_PEAK=null; S_MIN=null; S_PLUGIN=null; S_USER=null; S_MIUI=null; S_SMARTFPS=null
load_status_settings(){
  local line k v
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    k=${line%%=*}; v=${line#*=}
    case "$k" in
      peak_refresh_rate) S_PEAK=${v:-null};;
      min_refresh_rate) S_MIN=${v:-null};;
      plugin_refresh_rate) S_PLUGIN=${v:-null};;
      is_smart_fps) S_SMARTFPS=${v:-null};;
    esac
  done <<EOF
$(settings list system 2>/dev/null)
EOF
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    k=${line%%=*}; v=${line#*=}
    case "$k" in
      user_refresh_rate) S_USER=${v:-null};;
      miui_refresh_rate) S_MIUI=${v:-null};;
    esac
  done <<EOF
$(settings list secure 2>/dev/null)
EOF
}
load_status_settings
FG=$(dumpsys -t 2 window 2>/dev/null | grep -m1 mCurrentFocus | sed -n 's/.* u0 \([^/ ]*\)\/.*/\1/p')
_ig=0; list_has "$GAME_PKGS" "$FG" && _ig=1
SF_LINE=$(sf_active_line)
SF_FPS=$(printf '%s' "$SF_LINE" | grep -oE 'vsyncRate=[0-9.]+' | head -1 | cut -d= -f2)
SF_RES=$(printf '%s' "$SF_LINE" | grep -oE 'resolution=[0-9]+x[0-9]+' | head -1 | cut -d= -f2)

P6_MAX=$(cat /sys/devices/system/cpu/cpufreq/policy6/scaling_max_freq 2>/dev/null)
P0_MAX=$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq 2>/dev/null)

GT_PKG=$(cat "$BASE/game_temp.pkg" 2>/dev/null)
GT_UNTIL=$(cat "$BASE/game_temp.until" 2>/dev/null)
case "$GT_UNTIL" in ''|*[!0-9]*) GT_UNTIL=0;; esac
_now=$(date +%s)
GT_LEFT=0
[ "$GT_UNTIL" -gt "$_now" ] && GT_LEFT=$((GT_UNTIL - _now))

printf '{'
printf '"ver":"V2.0.3","daemon":%s,' "$(daemon_json)"
printf '"profile":"%s",' "$PROFILE"
printf '"device":{"name":"%s","model":"%s","brand":"%s"},' \
  "$(json_escape "$(device_name)")" "$(json_escape "$(gp_c ro.product.model)")" "$(json_escape "$(gp_c ro.product.brand)")"
printf '"features":{"sf":%s,"smart":%s,"debloat":%s,"walt":%s,"services":%s,"keep":%s,"dex":%s,"logs":%s,"game":%s,"cool":%s,"cpufreq":%s},' \
  "$F_SF" "$F_SMART" "$F_DEBLOAT" "$F_WALT" "$F_SERVICES" "$F_KEEPALIVE" "$F_DEX2OAT" "$F_LOGS" "$F_GAME" "$F_COOL" "$F_CPUFREQ"
printf '"cool":{"cap":%s,"mid":%s,"p6_max":"%s","p6_hw":"%s","p0_max":"%s","p0_hw":"%s","active":%s,"auto":%s,"step":"%s","hot_max":%s,"hot_mid":%s,"hot_t":%s,"cool_t":%s,"temp":%s},' \
  "$COOL_MAX" "$COOL_MID" "$P6_MAX" "$(cat /sys/devices/system/cpu/cpufreq/policy6/cpuinfo_max_freq 2>/dev/null)" \
  "$P0_MAX" "$(cat /sys/devices/system/cpu/cpufreq/policy0/cpuinfo_max_freq 2>/dev/null)" \
  "$([ "$_ig" = 1 ] && [ "$P6_MAX" = "$(cool_big_now)" ] && echo 1 || echo 0)" \
  "${COOL_AUTO:-1}" "$(cool_step)" "${COOL_HOT_MAX:-2841600}" "${COOL_HOT_MID:-2227200}" "${COOL_HOT_TEMP:-88000}" "${COOL_COOL_TEMP:-82000}" "$(cpu_temp_max)"
printf '"sf":{"peak":"%s","min":"%s","plugin":"%s","user":"%s","miui":"%s","active":"%s","res":"%s","pref":"%s","match":"%s"},' \
  "$S_PEAK" "$S_MIN" "$S_PLUGIN" "$S_USER" "$S_MIUI" \
  "$SF_FPS" "$SF_RES" "$(pref_norm)" "$(match_pref)"
printf '"game":{"pkgs":%s,"fg":"%s","sf_override":"%s","gm_disabled":"%s"},' \
  "$(pm_json "$GAME_PKGS")" "$(json_escape "$FG")" \
  "$(gp_c ro.surface_flinger.game_default_frame_rate_override)" "$(gp_c debug.graphics.game_default_frame_rate.disabled)"
printf '"smart":{"is_smart_fps":"%s","content_detect":"%s","idle_hint":"%s","optimal":"%s","dpps":"%s","fps_switch":"%s","idle_fps":"%s"},' \
  "$S_SMARTFPS" "$(gp_c ro.surface_flinger.use_content_detection_for_refresh_rate)" \
  "$(gp_c vendor.display.enable_idle_content_fps_hint)" "$(gp_c vendor.display.enable_optimal_refresh_rate)" \
  "$(gp_c vendor.display.enable_dpps_dynamic_fps)" "$(gp_c ro.vendor.fps.switch.default)" "$(gp_c persist.vendor.disable_idle_fps)"
printf '"walt":{"cfg_up":%s,"cfg_down":%s,"p0":{"up":%s,"down":%s},"p6":{"up":%s,"down":%s}},' \
  "$WALT_UP" "$WALT_DOWN" "$(cat $W0/up_rate_limit_us 2>/dev/null || echo -1)" "$(cat $W0/down_rate_limit_us 2>/dev/null || echo -1)" \
  "$(cat $W6/up_rate_limit_us 2>/dev/null || echo -1)" "$(cat $W6/down_rate_limit_us 2>/dev/null || echo -1)"
printf '"dex":{"cfg_shares":%s,"cfg_idle":%s,"cfg_uclamp":"%s","shares":"%s","idle":"%s","uclamp":"%s"},' \
  "$DEX_SHARES" "$DEX_IDLE" "$DEX_UCLAMP" "$(cat $D/cpu.shares 2>/dev/null)" "$(cat $D/cpu.idle 2>/dev/null)" "$(cat $D/cpu.uclamp.max 2>/dev/null)"
printf '"cpufreq":%s,' "$(cf_json)"
printf '"cpulive":%s,' "$(cf_live_json)"
printf '"msgwl":%s,' "$(msgwl_json)"
printf '"gametemp_on":%s,"gametemp_min":%s,"gametemp":{"pkg":"%s","left":%s},' "$GAME_TEMP_ON" "$GAME_TEMP_MIN" "$(json_escape "$GT_PKG")" "$GT_LEFT"
_opl=$(tail -n 1 "$OPLOG" 2>/dev/null)
_opc=$(wc -l < "$OPLOG" 2>/dev/null | tr -d ' ')
case "$_opc" in ''|*[!0-9]*) _opc=0;; esac
printf '"oplog":{"count":%s,"last":"%s"},' "$_opc" "$(json_escape "$_opl")"
printf '"debloat":%s,' "$(pm_json "$DEBLOAT_PKGS")"
printf '"services":%s,' "$(pm_json "$SERVICES_PKGS")"
printf '"logs":{"cfg_size":"%s","cur_size":"%s","persist":"%s","tags":%s},' \
  "$LOGD_SIZE" "$(logd_cur)" "$(gp_c persist.logd.size)" "$(tags_json)"
printf '"psi":{"cpu_some":%s,"cpu_full":%s,"mem_some":%s,"io_some":%s},' \
  "$(psi_some cpu || echo 0)" "$(psi_full cpu || echo 0)" "$(psi_some memory || echo 0)" "$(psi_some io || echo 0)"
printf '"suggest_svc":%s' "$(suggest_json 'com.xiaomi.vipaccount com.android.quicksearchbox com.miui.voiceassist com.miui.personalassistant com.miui.voiceassistProxy com.miui.voiceassistoverlay' "$SERVICES_PKGS")"
printf '}\n'
