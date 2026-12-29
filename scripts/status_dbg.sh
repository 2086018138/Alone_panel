#!/system/bin/sh
# Alone_panel - emit JSON status for WebUI
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
. "$MODDIR/scripts/util.sh"
load_conf

jstr(){ printf '"%s"' "$1"; }
# 数字槽位兜底（与 status.sh 的 jnum 同口径）：非法/空 → null，不用 0 兜底
jnum(){
  local v="${1:-}" sign='' body
  # 去掉首尾空白（cat 节点残留换行/空格）；中间夹空白仍按非法处理
  v=${v#"${v%%[![:space:]]*}"}; v=${v%"${v##*[![:space:]]}"}
  case "$v" in ''|null) printf 'null'; return 0;; esac
  case "$v" in -*) sign='-'; body=${v#-};; *) body=$v;; esac
  case "$body" in ''|.|.*|*.|*.*.*|*[!0-9.]*) printf 'null'; return 0;; esac
  printf '%s%s' "$sign" "$body"
}
# jbit：开关/三态槽位只认 0/1，其余 null（与 status.sh 同口径）
jbit(){ case "${1:-}" in 0) printf '0';; 1) printf '1';; *) printf 'null';; esac; }
# jobj / jarr：对象与数组槽位的结构守卫，非法则退回 {} / []
jobj(){
  local v
  v=$(printf '%s' "${1:-}" | tr -d '\n')
  case "$v" in '{'*'}') printf '%s' "$v";; *) printf '{}';; esac
}
jarr(){
  local v
  v=$(printf '%s' "${1:-}" | tr -d '\n')
  case "$v" in '['*']') printf '%s' "$v";; *) printf '[]';; esac
}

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
  local out='[' first=1 t
  # 一次性 getprop，避免每个 tag 单独 fork
  ALLPROPS=$(getprop 2>/dev/null)
  for t in $LOG_TAGS; do
    [ $first = 1 ] || out="$out,"; first=0
    lv=$(printf '%s\n' "$ALLPROPS" | sed -n "s/^\[persist\.log\.tag\.$t\]: \[\(.*\)\]$/\1/p" | head -1)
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

daemon_running(){ [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF" 2>/dev/null)" 2>/dev/null && echo 1 || echo 0; }

W0="$CPUD_MID"/walt
W6="$CPUD_BIG"/walt
D=$(dex_dir 2>/dev/null); D=${D:-/dev/cpuctl/dex2oat}

batch_load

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
  "$0" --emit > "$CACHE.tmp" 2>/dev/null && mv "$CACHE.tmp" "$CACHE"
  echo "DBG AFTER: $(grep -o '"level":"[A-Za-z]*"' "$CACHE" 2>/dev/null | head -1) size=$(wc -c <"$CACHE" 2>/dev/null)" >> /data/local/tmp/dbg.log
fi
if [ "${1:-}" != "--emit" ] && [ -f "$CACHE" ]; then cat "$CACHE"; exit 0; fi

printf '{'
printf '"ver":"1.4.2","daemon":{"running":%s,"pid":"%s"},' "$(jbit "$(daemon_running)")" "$(cat "$PIDF" 2>/dev/null)"
printf '"profile":"%s",' "$PROFILE"
printf '"device":{"name":"%s","model":"%s","brand":"%s"},' \
  "$(json_escape "$(device_name)")" "$(json_escape "$(getprop ro.product.model)")" "$(json_escape "$(getprop ro.product.brand)")"
printf '"features":{"sf":%s,"smart":%s,"debloat":%s,"walt":%s,"services":%s,"keep":%s,"dex":%s,"logs":%s,"game":%s,"gameforce":%s,"cool":%s},' \
  "$(jbit "$F_SF")" "$(jbit "$F_SMART")" "$(jbit "$F_DEBLOAT")" "$(jbit "$F_WALT")" "$(jbit "$F_SERVICES")" "$(jbit "$F_KEEPALIVE")" "$(jbit "$F_DEX2OAT")" "$(jbit "$F_LOGS")" "$(jbit "$F_GAME")" "$(jbit "${F_GAMEFORCE:-0}")" "$(jbit "$F_COOL")"
printf '"cool":{"cap":%s,"p6_max":"%s","p6_hw":"%s","active":%s},' \
  "$(jnum "$COOL_MAX")" "$(cat "$CPUD_BIG"/scaling_max_freq 2>/dev/null)" "$(cat "$CPUD_BIG"/cpuinfo_max_freq 2>/dev/null)" \
  "$(jbit "$([ "$(in_game)" = 1 ] && [ "$(cat "$CPUD_BIG"/scaling_max_freq 2>/dev/null)" = "$COOL_MAX" ] && echo 1 || echo 0)")"
printf '"sf":{"peak":"%s","min":"%s","plugin":"%s","user":"%s","miui":"%s","active":"%s","res":"%s","pref":"%s","match":"%s"},' \
  "$(settings get system peak_refresh_rate)" "$(settings get system min_refresh_rate)" "$(settings get system plugin_refresh_rate)" \
  "$(settings get secure user_refresh_rate)" "$(settings get secure miui_refresh_rate)" \
  "$(sf_fps)" "$(sf_res)" "$(pref_norm)" "$(match_pref)"
printf '"game":{"pkgs":%s,"fg":"%s","judge":"%s","in_game":%s,"fgame":%s,"sf_override":"%s","gm_disabled":"%s"},' \
  "$(jarr "$(pm_json "$GAME_PKGS")")" "$(dumpsys window 2>/dev/null | grep -m1 mCurrentFocus | sed -n 's/.* u0 \([^\/ ]*\)\/.*/\1/p')" \
  "$(json_escape "$(fg_pkg)")" "$(jbit "$(in_game)")" "$(jbit "$F_GAME")" \
  "$(getprop ro.surface_flinger.game_default_frame_rate_override)" "$(getprop debug.graphics.game_default_frame_rate.disabled)"
printf '"sflock":{"locked":%s,"mode":"%s","smart":"%s","gameforce":%s},' \
  "$(jbit "$([ -f "$BASE/sf.locked" ] && echo 1 || echo 0)")" "$(cat "$BASE/sf.locked" 2>/dev/null)" \
  "$(settings get system is_smart_fps 2>/dev/null)" "$(jbit "${F_GAMEFORCE:-0}")"
printf '"smart":{"is_smart_fps":"%s","content_detect":"%s","idle_hint":"%s","optimal":"%s","dpps":"%s","fps_switch":"%s","idle_fps":"%s"},' \
  "$(settings get system is_smart_fps)" "$(getprop ro.surface_flinger.use_content_detection_for_refresh_rate)" \
  "$(getprop vendor.display.enable_idle_content_fps_hint)" "$(getprop vendor.display.enable_optimal_refresh_rate)" \
  "$(getprop vendor.display.enable_dpps_dynamic_fps)" "$(getprop ro.vendor.fps.switch.default)" "$(getprop persist.vendor.disable_idle_fps)"
printf '"walt":{"cfg_up":%s,"cfg_down":%s,"p0":{"up":%s,"down":%s},"p6":{"up":%s,"down":%s}},' \
  "$(jnum "$WALT_UP")" "$(jnum "$WALT_DOWN")" "$(jnum "$(cat $W0/up_rate_limit_us 2>/dev/null)")" "$(jnum "$(cat $W0/down_rate_limit_us 2>/dev/null)")" \
  "$(jnum "$(cat $W6/up_rate_limit_us 2>/dev/null)")" "$(jnum "$(cat $W6/down_rate_limit_us 2>/dev/null)")"
DX_S=$(cat "$D/cpu.shares" 2>/dev/null | tr -d ' \t\r\n')
DX_I=$(cat "$D/cpu.idle" 2>/dev/null | tr -d ' \t\r\n')
DX_U=$(cat "$D/cpu.uclamp.max" 2>/dev/null | tr -d ' \t\r\n')
# cpu.idle=1 时内核把组权重钉成 3（WEIGHT_IDLEPRIO），3 即生效值
DX_EFF=null
case "$DX_I" in
  0|1)
    if [ "$DX_I" = "$DEX_IDLE" ]; then
      if [ "$DEX_IDLE" = 1 ] && num_eq "$DX_S" 3; then DX_EFF=1
      elif num_eq "$DX_S" "$DEX_SHARES"; then DX_EFF=1
      else DX_EFF=0; fi
    else DX_EFF=0; fi ;;
esac
printf '"dex":{"cfg_shares":%s,"cfg_idle":%s,"cfg_uclamp":"%s","shares":"%s","idle":"%s","uclamp":"%s","group":"%s","effective":%s},' \
  "$(jnum "$DEX_SHARES")" "$(jnum "$DEX_IDLE")" "$DEX_UCLAMP" "$DX_S" "$DX_I" "$DX_U" "$D" "$(jbit "$DX_EFF")"
printf '"keep":%s,' "$(jobj "$(keep_json)")"
printf '"debloat":%s,' "$(jarr "$(pm_json "$DEBLOAT_PKGS")")"
printf '"services":%s,' "$(jarr "$(pm_json "$SERVICES_PKGS")")"
printf '"logs":{"cfg_size":"%s","cur_size":"%s","persist":"%s","tags":%s},' \
  "$LOGD_SIZE" "$(logd_cur)" "$(getprop persist.logd.size)" "$(jarr "$(tags_json)")"
printf '"psi":{"cpu_some":%s,"cpu_full":%s,"mem_some":%s,"io_some":%s},' \
  "$(jnum "$(psi_some cpu)")" "$(jnum "$(psi_full cpu)")" "$(jnum "$(psi_some memory)")" "$(jnum "$(psi_some io)")"
printf '"suggest_keep":%s,' "$(jarr "$(suggest_json 'com.tencent.mm com.tencent.mobileqq com.ss.android.ugc.aweme com.coolapk.market dev.mapleai.code com.alibaba.android.rimet com.eg.android.AlipayGphone com.quark.browser com.miui.gallery com.android.calendar com.android.deskclock me.weishu.kernelsu io.github.yylsping.coolapkpurifier' "$KEEP_PKGS") ")"
printf '"suggest_svc":%s' "$(jarr "$(suggest_json 'com.xiaomi.vipaccount com.android.quicksearchbox com.miui.voiceassist com.miui.personalassistant com.miui.voiceassistProxy com.miui.voiceassistoverlay' "$SERVICES_PKGS") ")"
printf '}\n'