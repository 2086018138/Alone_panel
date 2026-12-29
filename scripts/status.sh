#!/system/bin/sh
# Alone_panel - emit JSON status for WebUI (按需生成：面板打开/手动刷新时才执行)
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
. "$MODDIR/scripts/util.sh"
load_conf
# 版本号只认 module.prop：缓存重建判定与面板显示共用同一个值，避免三处字面量漂移
MODV=$(sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null | head -1)
[ -n "$MODV" ] || MODV="V2.0.42"
. "$MODDIR/scripts/cpufreq.sh"

jstr(){ printf '"%s"' "$1"; }

# ---- JSON 槽位兜底（数字/布尔/对象三类，按各自语义收敛）----
# jnum：数字槽位。只放行合法 JSON 数字（可带负号、至多一个小数点），
# 空串 / 非数字 / 读取失败一律输出 null。不用 0 兜底：cap=0、shares=0、
# up_rate_limit_us=0 这类 0 是真实测得值，写成 0 会让面板显示「测到了 0」。
jnum(){
  local v="${1:-}" sign='' body
  # 去掉首尾空白（cat 节点残留换行/空格）；中间夹空白仍按非法处理
  v=${v#"${v%%[![:space:]]*}"}; v=${v%"${v##*[![:space:]]}"}
  case "$v" in ''|null) printf 'null'; return 0;; esac
  case "$v" in -*) sign='-'; body=${v#-};; *) body=$v;; esac
  # 单个 '.'、'.5'、'5.'、'1.2.3'、含非数字字符 → 全部按不可解析处理
  case "$body" in ''|.|.*|*.|*.*.*|*[!0-9.]*) printf 'null'; return 0;; esac
  printf '%s%s' "$sign" "$body"
}
# jbit：开关槽位只认 0/1；其余 null（沿用 flive 的 unknown=null 约定，不新增取值）
jbit(){ case "${1:-}" in 0) printf '0';; 1) printf '1';; *) printf 'null';; esac; }
# jobj：嵌套对象槽位。必须是以 { 开头 } 结尾的单层对象，否则退回空对象
# （与 apply.last 缺失时的既有 {} 口径一致，避免半截 JSON 拖垮整页解析）
jobj(){
  local v
  v=$(printf '%s' "${1:-}" | tr -d '\n')
  case "$v" in '{'*'}') printf '%s' "$v";; *) printf '{}';; esac
}
# jarr：数组槽位。必须是 [ 开头 ] 结尾，否则退回空数组（保结构，不塞 {}）
jarr(){
  local v
  v=$(printf '%s' "${1:-}" | tr -d '\n')
  case "$v" in '['*']') printf '%s' "$v";; *) printf '[]';; esac
}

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
  # TAG_JSON 由 truth_load 一次读取生成（与真值判定共用同一次 getprop 序列）
  printf '[%s]' "${TAG_JSON:-}"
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

W0="$CPUD_MID"/walt
W6="$CPUD_BIG"/walt
D=/dev/cpuctl/dex2oat

# ---- 缓存：默认 120s；守护进程不再预热，只有面板请求时才生成 ----
CACHE=$BASE/status.cache
AP_LAST=$BASE/apply.last
CACHE_TTL=${STATUS_CACHE_TTL:-300}
case "$CACHE_TTL" in ''|*[!0-9]*) CACHE_TTL=300;; esac
# 缓存过期后可以先用旧数据顶上（面板秒开），超过这个秒数才必须同步重算
CACHE_STALE_MAX=${STATUS_STALE_MAX:-1200}
case "$CACHE_STALE_MAX" in ''|*[!0-9]*) CACHE_STALE_MAX=1200;; esac
WANT=$BASE/status.want
# 缓存尾部占位标记：缓存只存昂贵且 120s 内可接受的静态部分，实时块每次现算
HLIVE_MARK=',"__live__":0}'
cache_ver_ok(){
  local cv
  cv=$(sed -n 's/.*"ver":"\([^"]*\)".*/\1/p' "$CACHE" 2>/dev/null | head -1)
  [ "$cv" = "$MODV" ]
}
cache_valid(){
  [ -f "$CACHE" ] || return 1
  # 只认带实时块标记的新格式；旧格式缓存必须重建，否则会缺 state/restorejob 等实时字段
  grep -qF "$HLIVE_MARK" "$CACHE" 2>/dev/null || return 1
  local age now mt cv
  # 版本变了旧缓存立刻作废：否则刚装完新版，面板还会显示上一个版本号
  cache_ver_ok || return 1
  now=$(date +%s); mt=$(stat -c %Y "$CACHE" 2>/dev/null || echo 0)
  age=$((now - mt))
  [ "$age" -ge 0 ] && [ "$age" -lt "$CACHE_TTL" ]
}
# 只要文件还是带实时块标记的 JSON，就直接拿来秒回（不看版本、不看年龄）：
# 版本/年龄只决定"要不要后台重建"，不能决定"要不要让面板干等"。
cache_usable(){
  [ -s "$CACHE" ] || return 1
  grep -qF "$HLIVE_MARK" "$CACHE" 2>/dev/null || return 1
  head -c 1 "$CACHE" 2>/dev/null | grep -q '{'
}
# 首次没有缓存时立刻回一个结构完整的占位 JSON（各字段与真实结构同类型，
# 面板按 `||{}` / `||[]` 兜底，不会崩），真正采集丢到后台进程去做。
# 旧写法在这里同步跑全量采集（pm list ×2 + getprop 全量 + settings list + CPU 节点），
# 一旦超过面板 8s 预算就 timeout；重试又从头再采 → 面板永远读不到状态。
_emit_building_raw(){
  # 占位也要带真实配置：面板首屏据此把开关位置、档位名先画对，实测值等后台采完再填。
  # 这些值只来自 config.conf，毫秒级，不碰系统。
  printf '{"ver":"%s","state":"building","build":1,"device":"","measured_at":"","profile":"%s","gprofile":"%s","proflock":%s,' \
    "$MODV" "${PROFILE:-balanced}" "${GPROFILE:-balanced}" "${PROFILE_LOCK:-0}"
  printf '"daemon":{},"cpulive":{},"restorejob":{"state":"idle","code":"","summary":"","started":"","finished":""},"oplock":{},'
  printf '"modstat":{"present":0,"updated":"","last":"","features_on":null,"job_state":"","op_lock":"","daemon_state":""},'
  printf '"rmflag":0,"capovr":0,"features":{"sf":%s,"smart":%s,"debloat":%s,"walt":%s,"services":%s,"keep":%s,"dex":%s,"logs":%s,"game":%s,"cool":%s,"cpufreq":%s,"blur":%s,"preload":%s},' \
    "$(jbit "$F_SF")" "$(jbit "$F_SMART")" "$(jbit "$F_DEBLOAT")" "$(jbit "$F_WALT")" "$(jbit "$F_SERVICES")" "$(jbit "$F_KEEPALIVE")" "$(jbit "$F_DEX2OAT")" "$(jbit "$F_LOGS")" "$(jbit "$F_GAME")" "$(jbit "$F_COOL")" "$(jbit "$F_CPUFREQ")" "$(jbit "${F_BLUR:-0}")" "$(jbit "${F_PRELOAD:-0}")"
  printf '"sf":{"rate":"%s","sleep_fps":"%s","force":"%s","rates":[]},"cool":{},"game":{"pkgs":[],"fg":""},"smart":{},"walt":{},"dex":{},' \
    "${SF_RATE:-auto}" "${SLEEP_FPS:-0}" "${SF_FORCE:-0}"
  printf '"caps":{},"cap":{},"cpufreq":{},"slice":{},"psi":{},"truth":{},"freqs":{},"orphan":[],"debloat":[],"services":[],'
  printf '"msgwl":[],"snapn":0,"snappm":{},"oplog":{},"logs":{"tags":[]},"snap":0,"preload":0,"apply":{},'
  printf '"suggest_svc":[],"gametemp_min":0,"gametemp_on":null,"notice":"","build":1}\n'
}
# 占位同时落一份到 status.out：面板是直接 io 读这个文件的，
# 只往 stdout 打，文件不存在时面板永远只能拿到空 → 整页停在「正在读取模块状态」。
# 只在文件不存在/为空时写，绝不覆盖后台采回来的完整结果。
emit_building(){
  _eb=$(_emit_building_raw)
  printf '%s\n' "$_eb"
  if [ ! -s "$OUTC" ]; then
    printf '%s\n' "$_eb" > "$OUTC.tmp.$$" 2>/dev/null && mv -f "$OUTC.tmp.$$" "$OUTC" 2>/dev/null
  fi
}
# 后台重建：脱离 WebUI exec 的生命周期（setsid + 关闭继承的锁 fd）。
# 两步：① --emit 生成静态缓存；② STATUS_NO_FAST 模式拼实时块写 status.out。
# 面板下一次请求只会 cat status.out，不碰这里任何慢活。
build_bg_nolock(){
  [ "${STATUS_NO_FAST:-0}" = 1 ] && return 0
  ( exec 9>&- 8>&- 7>&-; MODDIR="$MODDIR" CACHE="$CACHE" setsid sh -c \
      'T="$CACHE.tmp.$$"; sh "$MODDIR/scripts/status.sh" --emit > "$T" 2>/dev/null && mv -f "$T" "$CACHE" && STATUS_NO_FAST=1 sh "$MODDIR/scripts/status.sh" >/dev/null 2>&1' ) >/dev/null 2>&1 &
}
build_bg(){
  [ "${STATUS_NO_FAST:-0}" = 1 ] && return 0
  _bl=$(( $(date +%s) - $(stat -c %Y "$BASE/status.build" 2>/dev/null || echo 0) ))
  [ "$_bl" -lt 5 ] && return 0
  date +%s > "$BASE/status.build" 2>/dev/null
  build_bg_nolock
}
# 实时块：每次请求都现算，绝不复用缓存里的旧值
# 缓存末尾固定为 ,"__live__":0} ，服务时整段替换成本函数结果
LOCAL_RJOB=$BASE/restore.job
live_state_json(){
  local _dj _cj _jst _jcode _jsum _dst _state _present=0 _mupd='' _mlast='' _mfeat='' _mjob='' _mop='' _mds=''
  _dj=$(daemon_json)
  _cj=$(cf_live_json 2>/dev/null); [ -n "$_cj" ] || _cj='{}'
  _jst=$(sed -n 's/^state=//p' "$LOCAL_RJOB" 2>/dev/null | head -1)
  _jcode=$(sed -n 's/^code=//p' "$LOCAL_RJOB" 2>/dev/null | head -1)
  _jsum=$(sed -n 's/^summary=//p' "$LOCAL_RJOB" 2>/dev/null | head -1)
  [ -n "$_jst" ] || _jst=idle
  _dst=$(daemon_state)
  # 状态优先级：还原任务进行中 > 守护真实存活 > pid 文件残留 > 已停止 > 无法判定
  case "$_jst" in
    accepted|running) _state=restoring;;
    *) case "$_dst" in
         running) _state=running;;
         stale) _state=stale;;
         unknown) _state=unknown;;
         *) _state=stopped;;
       esac;;
  esac
  if [ -f "$MODSTATUS" ]; then
    _present=1
    _mupd=$(sed -n 's/^updated=//p' "$MODSTATUS" 2>/dev/null | head -1)
    _mlast=$(sed -n 's/^last=//p' "$MODSTATUS" 2>/dev/null | head -1)
    _mfeat=$(sed -n 's/^features_on=//p' "$MODSTATUS" 2>/dev/null | head -1)
    _mjob=$(sed -n 's/^job_state=//p' "$MODSTATUS" 2>/dev/null | head -1)
    _mop=$(sed -n 's/^op_lock=//p' "$MODSTATUS" 2>/dev/null | head -1)
    _mds=$(sed -n 's/^daemon_state=//p' "$MODSTATUS" 2>/dev/null | head -1)
  fi
  case "$_mfeat" in ''|*[!0-9]*) _mfeat=null;; esac
  # 还原任务带起止时间：面板要能回答"什么时候还原的"
  _js=$(sed -n 's/^started=//p' "$RJOBF" 2>/dev/null | head -1)
  _jf=$(sed -n 's/^finished=//p' "$RJOBF" 2>/dev/null | head -1)
  printf '"state":"%s","daemon":%s,"cpulive":%s,"restorejob":{"state":"%s","code":"%s","summary":"%s","started":"%s","finished":"%s"},' \
    "$_state" "$(jobj "$_dj")" "$(jobj "$_cj")" "$(json_escape "$_jst")" "$(json_escape "$_jcode")" "$(json_escape "$_jsum")" \
    "$(json_escape "$_js")" "$(json_escape "$_jf")"
  printf '"oplock":%s,' "$(jobj "$(op_lock_json 2>/dev/null)")"
  # 卸载标记：放实时块，不走缓存。卸载刚写完，面板下一次刷新就能看到
  if [ -f "$MODDIR/remove" ]; then printf '"rmflag":1,'; else printf '"rmflag":0,'; fi
  # 外置频率覆盖是否接管：面板据此停用下拉，避免"改了不生效"
  printf '"capovr":%s,' "${CAP_OVR:-0}"
  printf '"modstat":{"present":%s,"updated":"%s","last":"%s","features_on":%s,"job_state":"%s","op_lock":"%s","daemon_state":"%s"}' \
    "$(jbit "$_present")" "$(json_escape "$_mupd")" "$(json_escape "$_mlast")" "$(jnum "$_mfeat")" \
    "$(json_escape "${_mjob:-}")" "$(json_escape "${_mop:-}")" "$(json_escape "${_mds:-}")"
}
# 输出短缓存：整份 JSON 落盘，2 秒内的重复请求直接 cat（1 次 fork）。
# 面板切页/回前台/连点刷新都会重复取一次 status，每次都实算 live 块（几十个 fork）
# 就是「刷新要等好几秒、点下去先卡一下」的直接原因。
OUTC=$BASE/status.out
HIT=$BASE/status.hit
OUT_TTL=${STATUS_OUT_TTL:-2}    # 2 秒内的结果直接复用，不重建
OUT_MAX=${STATUS_OUT_MAX:-30}   # 超过 30 秒的旧结果不再给面板，宁可回"读取中"
case "$OUT_TTL" in ''|*[!0-9]*) OUT_TTL=2;; esac
case "$OUT_MAX" in ''|*[!0-9]*) OUT_MAX=30;; esac
out_age(){
  [ -f "$OUTC" ] || { echo 99999; return 0; }
  echo $(( $(date +%s) - $(stat -c %Y "$OUTC" 2>/dev/null || echo 0) ))
}
# kick：只催一次后台重建、立刻返回。面板点完功能调它，1 秒后就能读到新结果。
if [ "${1:-}" = "kick" ]; then
  date +%s > "$WANT" 2>/dev/null
  _bl=$(stat -c %Y "$BASE/status.build" 2>/dev/null || echo 0)
  [ $(( $(date +%s) - _bl )) -ge 2 ] && { date +%s > "$BASE/status.build" 2>/dev/null; build_bg_nolock; }
  # 顺便把手上最好的一份吐给面板：面板这条请求的返回值能直接当首屏数据用，
  # 即使 status.out 还没生成，界面也不会空着等。
  if [ -s "$OUTC" ] && head -c 200 "$OUTC" 2>/dev/null | grep -q "\"ver\":\"$MODV\""; then
    cat "$OUTC"
  else
    emit_building
  fi
  date +%s > "$HIT" 2>/dev/null
  exit 0
fi
# fresh 的语义是"尽快给我最新"，不是"在请求里跑全量采集"：
# 全量采集（pm list ×2 + getprop 全量 + settings list + CPU/thermal 扫描 + logcat -d）
# 在这台机上要十几秒到几十秒，而 ksu.exec 是同步桥——一条长命令会把后面所有 exec
# 一起堵死（实测表现：整页「状态读取失败: timeout」，连 cat 一个文件都排不上队）。
# 所以 fresh 只催一次后台重建（绕过 5 秒节流），立刻把手上最好的一份交出去，
# 新结果由面板 2.5 秒后的下一次轮询取走。
if [ "${FORCE_FRESH:-0}" = 1 ] && [ "${1:-}" != "--emit" ]; then
  date +%s > "$WANT" 2>/dev/null
  build_bg_nolock
  if [ -s "$OUTC" ] && head -c 200 "$OUTC" 2>/dev/null | grep -q "\"ver\":\"$MODV\""; then
    cat "$OUTC"
  else
    emit_building
  fi
  date +%s > "$HIT" 2>/dev/null
  exit 0
fi
# 面板侧 ksu.exec 是同步桥接，请求路径上做任何慢采集都会把界面冻住。
# 所以这里只 cat 现成结果（耗时 = 起解释器 + cat）；生成全部丢给后台进程。
if [ "${1:-}" != "--emit" ] && [ "${FORCE_FRESH:-0}" != 1 ] && [ "${STATUS_NO_FAST:-0}" != 1 ]; then
  _oa=$(out_age)
  # 写操作会把 status.want 打到"现在"：这份结果若比 write 还旧，就不能再吐出去，
  # 否则调用方（面板 / 壳 APP）写完立刻读回的还是写之前的状态，看起来就是"没生效"。
  _want=$(cat "$WANT" 2>/dev/null || echo 0)
  _om=$(stat -c %Y "$OUTC" 2>/dev/null || echo 0)
  case "$_want" in ''|*[!0-9]*) _want=0;; esac
  case "$_om" in ''|*[!0-9]*) _om=0;; esac
  if [ -s "$OUTC" ] && [ "$_oa" -lt "$OUT_MAX" ] && [ "$_om" -ge "$_want" ] && head -c 200 "$OUTC" 2>/dev/null | grep -q "\"ver\":\"$MODV\""; then
    cat "$OUTC"
    date +%s > "$HIT" 2>/dev/null
    [ "$_oa" -ge "$OUT_TTL" ] && build_bg
    exit 0
  fi
  emit_building
  date +%s > "$HIT" 2>/dev/null
  date +%s > "$WANT" 2>/dev/null
  build_bg
  exit 0
fi
if [ "${1:-}" = "--emit" ]; then
  : # 直接生成，不走缓存
elif [ "${FORCE_FRESH:-0}" = 1 ]; then
  sh "$0" --emit > "$CACHE.tmp.$$" 2>/dev/null && mv "$CACHE.tmp.$$" "$CACHE"
elif ! cache_valid; then
  # 缓存过期/版本变了：有可用旧缓存就先秒回旧的，重建丢后台，面板绝不干等。
  if cache_usable; then
    date +%s > "$WANT" 2>/dev/null
    build_bg
  else
    # 从来没有缓存（刚装完模块最常见）：立刻回占位 JSON + 后台采集。
    emit_building
    [ -f "$WANT" ] || date +%s > "$WANT" 2>/dev/null
    build_bg
    exit 0
  fi
fi
if [ "${1:-}" != "--emit" ] && [ -f "$CACHE" ] && grep -qF "$HLIVE_MARK" "$CACHE" 2>/dev/null; then
  # 去掉缓存尾部的占位块，接上本次实算的实时块
  _body=$(sed "s/,\"__live__\":0}$//" "$CACHE" 2>/dev/null | tr -d '\n')
  case "$_body" in
    '{'*) _full=$(printf '%s,%s}' "$_body" "$(live_state_json)")
         printf '%s\n' "$_full" > "$OUTC.tmp.$$" 2>/dev/null && mv -f "$OUTC.tmp.$$" "$OUTC" 2>/dev/null
         date +%s > "$HIT" 2>/dev/null
         printf '%s\n' "$_full"; exit 0;;
  esac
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
FG=$(fg_pkg)
_ig=0; game_known "$FG" && _ig=1
# 守护记下的"上次进入游戏"：读了才能在没有游戏在前台时验证识别是否生效
GL_PKG=''; GL_AGE=null
if [ -s "$BASE/daemon.game" ]; then
  _gp1=''; _gp2=''
  read -r _gp1 _gp2 < "$BASE/daemon.game" 2>/dev/null
  case "$_gp2" in ''|*[!0-9]*) ;; *) GL_PKG=${_gp1:-}; GL_AGE=$(( $(date +%s) - _gp2 )); [ "$GL_AGE" -lt 0 ] && GL_AGE=0;; esac
fi
SF_LINE=$(sf_active_line)
SF_FPS=$(printf '%s' "$SF_LINE" | grep -oE 'vsyncRate=[0-9.]+' | head -1 | cut -d= -f2)
SF_RATES=$(sf_rates)
SF_RES=$(printf '%s' "$SF_LINE" | grep -oE 'resolution=[0-9]+x[0-9]+' | head -1 | cut -d= -f2)

P6_MAX=$(cat "$CPUD_BIG"/scaling_max_freq 2>/dev/null)
P0_MAX=$(cat "$CPUD_MID"/scaling_max_freq 2>/dev/null)
# 共享只读采样：walt/dex/game 的真值与明细共用同一份，不重复 fork
WA0_UP=$(cat "$W0/up_rate_limit_us" 2>/dev/null)
WA0_DOWN=$(cat "$W0/down_rate_limit_us" 2>/dev/null)
WA6_UP=$(cat "$W6/up_rate_limit_us" 2>/dev/null)
WA6_DOWN=$(cat "$W6/down_rate_limit_us" 2>/dev/null)
DX_SHARES_V=$(cat "$D/cpu.shares" 2>/dev/null)
DX_IDLE_V=$(cat "$D/cpu.idle" 2>/dev/null)
DX_UCLAMP_V=$(cat "$D/cpu.uclamp.max" 2>/dev/null)
GAME_OVR=$(gp_c ro.surface_flinger.game_default_frame_rate_override)

GT_PKG=$(cat "$BASE/game_temp.pkg" 2>/dev/null)
GT_UNTIL=$(cat "$BASE/game_temp.until" 2>/dev/null)
case "$GT_UNTIL" in ''|*[!0-9]*) GT_UNTIL=0;; esac
_now=$(date +%s)
GT_LEFT=0
[ "$GT_UNTIL" -gt "$_now" ] && GT_LEFT=$((GT_UNTIL - _now))

# ---- 真值（进缓存体；读不到一律空 → UI 显示「未确认」，绝不用配置值冒充）----
T_SF=''; T_SMART=''; T_DEBLOAT=''; T_SERVICES=''; T_WALT=''; T_KEEP=''
T_DEX=''; T_LOGS=''; T_GAME=''; T_COOL=''; T_CPUFREQ=''
WL_DUMP=''; TAG_LEVELS=''
tri(){ case "$1" in 1) printf 'on';; 0) printf 'off';; *) printf 'unknown';; esac; }
jn(){ case "$1" in '') printf 'null';; *) printf '%s' "$1";; esac; }
truth_load(){
  local t v dv inst on
  # sf：peak 等于当前期望（auto→设备最高；否则用户选定的 SF_RATE）视为基座已下发
  case "$S_PEAK" in
    null|'') ;;
    *) _mne=$(sf_min_expect)
       if [ "$S_PEAK" = "$(sf_rate_expect)" ] && { [ -z "$_mne" ] || [ "$S_MIN" = "$_mne" ]; }; then T_SF=1; else T_SF=0; fi;;
  esac
  # smart：智能刷新关闭才算本功能生效
  case "$S_SMARTFPS" in null|'') ;; 0) T_SMART=1;; *) T_SMART=0;; esac
  # debloat / services：pm 读不到 → unknown（不得写成未生效）
  if [ -n "$BATCH_PKGS" ]; then
    inst=0; on=0
    for t in $DEBLOAT_PKGS; do
      b_has "$t" && inst=$((inst + 1))
      [ "$(b_enabled "$t")" = 0 ] && on=$((on + 1))
    done
    if [ "$on" -gt 0 ]; then T_DEBLOAT=1; elif [ "$inst" -gt 0 ]; then T_DEBLOAT=0; fi
    inst=0; on=0
    for t in $SERVICES_PKGS; do
      b_has "$t" && inst=$((inst + 1))
      [ "$(b_enabled "$t")" = 0 ] && on=$((on + 1))
    done
    if [ "$on" -gt 0 ]; then T_SERVICES=1; elif [ "$inst" -gt 0 ]; then T_SERVICES=0; fi
  fi
  # walt
  v=$WA0_UP
  case "$v" in
    ''|*[!0-9]*) ;;
    *) if [ "$v" = "$WALT_UP" ]; then T_WALT=1; else T_WALT=0; fi;;
  esac
  # dex：idle 必须对上；shares 只有 idle=0 时才是设定值，
  # idle=1 时内核把组权重钉成 3（WEIGHT_IDLEPRIO），3 就是生效值，不是失败。
  v=$DX_SHARES_V
  dv=$DX_IDLE_V
  case "$v" in
    ''|*[!0-9]*) ;;
    *)
      _dex_eff=$DEX_SHARES
      [ "$DEX_IDLE" = 1 ] && _dex_eff=3
      if num_eq "$v" "$_dex_eff" && [ "$dv" = "$DEX_IDLE" ]; then T_DEX=1; else T_DEX=0; fi;;
  esac
  # logs：一次 getprop 全量 dump 取出全部 tag（替代每 tag 一次 getprop），
  # 结果同时供 tags_json 复用，避免重复 fork。
  if [ -n "$LOG_TAGS" ]; then
    local _keys _dump _k _v _v2
    _keys=''
    for t in $LOG_TAGS; do _keys="$_keys persist.log.tag.$t"; done
    _dump=$(prop_read_batch $_keys)
    # 属性=S 只代表「已下发」。原生 tag 用 __android_log_write 直接进 logd，不经过
    # isLoggable，属性拦不住（本机实测 SDM 在 S 下仍每秒输出）。这里用 logd 实际
    # 输出反证：下发时刻之后仍有该 tag 的记录 → 该 tag 的静默没生效。
    _pat=$(cat "$BASE/logs.probe.at" 2>/dev/null)
    # 探针时刻是亚秒精度时间戳（如 1798217228.123）；非数字/非法一律当未下发
    case "$_pat" in ''|.|*[!0-9.]*) _pat=0;; esac
    _live=' '
    if [ "$_pat" != 0 ]; then
      # -v epoch 行的 tag 字段带尾冒号（如 "SDM:"），必须剥掉再比对；表头行（---------）跳过
      _live=" $(logcat -d -v epoch -s $LOG_TAGS 2>/dev/null | awk -v pat="$_pat" '$1 ~ /^[0-9]+\./ && $1+0 >= pat {t=$5; sub(/:$/,"",t); if(t!="") print t}' | sort -u | tr '\n' ' ') "
      # 采样只看当前 logd 窗口：SDM 这类间歇输出的 tag 会时有时无，
      # 已证伪的 tag 粘住（logs.live.tags），下次 apply logs 时清空重来
      _livef="$BASE/logs.live.tags"
      _prevtags=$(tr '\n' ' ' < "$_livef" 2>/dev/null)
      _merged=''
      for t in $LOG_TAGS; do
        case "$_live $_prevtags " in
          *" $t "*) _merged="$_merged $t";;
        esac
      done
      [ -n "$_merged" ] && printf '%s\n' "${_merged# }" > "$_livef" 2>/dev/null
      _live=" $_merged "
    fi
    TAG_JSON=''
    TAG_N=0
    TAG_ON=0
    TAG_MISS=0
    TAG_UNK=0
    [ "$_pat" = 0 ] && TAG_UNK=1
    for t in $LOG_TAGS; do
      _v=''
      while IFS="$TAB" read -r _k _v2; do
        [ "$_k" = "persist.log.tag.$t" ] && _v=$_v2
      done <<EOF
$_dump
EOF
      _st=na
      if [ "$_pat" != 0 ] && [ "$_v" = S ]; then
        case "$_live" in
          *" $t "*) _st=live; TAG_MISS=$((TAG_MISS + 1));;
          *) _st=ok;;
        esac
      fi
      TAG_JSON="$TAG_JSON${TAG_JSON:+,}{\"tag\":\"$t\",\"level\":\"$(json_escape "$_v")\",\"state\":\"$_st\"}"
      TAG_N=$((TAG_N + 1))
      [ "$_v" = S ] && TAG_ON=$((TAG_ON + 1))
    done
    if [ -z "$_dump" ]; then
      T_LOGS=''
    elif [ "$TAG_ON" = "$TAG_N" ] && [ "$TAG_MISS" = 0 ]; then
      T_LOGS=1
    else
      T_LOGS=0
    fi
  fi
  # game：SurfaceFlinger 游戏帧率覆盖（期望值 = 设备最高刷新率）
  v=$GAME_OVR
  case "$v" in
    ''|null) ;;
    *) if [ "$v" = "$(sf_game_max)" ]; then T_GAME=1; else T_GAME=0; fi;;
  esac
  # keep：消息白名单全部命中 deviceidle 列表（一次 dump）
  WL_DUMP=$(cmd deviceidle whitelist 2>/dev/null)
  if [ -n "$WL_DUMP" ] && [ -n "$MSG_WHITELIST" ]; then
    inst=0; on=0
    for t in $MSG_WHITELIST; do
      inst=$((inst + 1))
      case "$WL_DUMP" in *",$t,"*) on=$((on + 1));; esac
    done
    if [ "$on" = "$inst" ]; then T_KEEP=1; else T_KEEP=0; fi
  fi
  # cool：只有游戏场景才有判定意义，非游戏一律 unknown
  if [ "$_ig" = 1 ]; then
    case "$P6_MAX" in
      ''|*[!0-9]*) ;;
      *) if [ "$P6_MAX" = "$(cool_big_now)" ]; then T_COOL=1; else T_COOL=0; fi;;
    esac
  fi
}
# 三元映射不做命令替换（每字段一次 forks 会把 status 的 fork 预算吃掉）
tri_set(){ # var value -> 把 var 设为 on/off/unknown
  case "$2" in 1) eval "$1=on";; 0) eval "$1=off";; *) eval "$1=unknown";; esac
}
truth_json(){
  local a b c d e f g h i j
  tri_set a "$T_SF"; tri_set b "$T_SMART"; tri_set c "$T_DEBLOAT"; tri_set d "$T_WALT"
  tri_set e "$T_SERVICES"; tri_set f "$T_KEEP"; tri_set g "$T_DEX"; tri_set h "$T_LOGS"
  tri_set i "$T_GAME"; tri_set j "$T_COOL"
  printf '{"sf":"%s","smart":"%s","debloat":"%s","walt":"%s","services":"%s","keep":"%s","dex":"%s","logs":"%s","game":"%s","cool":"%s","cpufreq":"unknown","note":"debloat/services 计数含手动禁用项，无法区分来源"}' \
    "$a" "$b" "$c" "$d" "$e" "$f" "$g" "$h" "$i" "$j"
}
# 最近一次 cli 应用结果（单行 JSON 由 apply.sh 原子写入；缺失回空对象）
apply_json(){
  if [ -f "$AP_LAST.json" ] && [ -s "$AP_LAST.json" ]; then
    cat "$AP_LAST.json" 2>/dev/null || printf '{}'
  else
    printf '{}'
  fi
}

# ---- 功能实测：只用系统事实确认；无法确认的一律 null（未验证），不用配置冒充实效 ----
flive_json(){
  local pmok=0 p d_on=0 s_on=0 wv='' dv='' wo=null do_=null lo=null walt_live=null do2=null
  [ -n "$BATCH_PKGS" ] && pmok=1   # pm 读不到时不能把"未知"写成"未生效"
  if [ "$pmok" = 1 ]; then
    for p in $DEBLOAT_PKGS; do [ "$(b_enabled "$p")" = 0 ] && d_on=$((d_on + 1)); done
    for p in $SERVICES_PKGS; do [ "$(b_enabled "$p")" = 0 ] && s_on=$((s_on + 1)); done
  fi
  [ "$pmok" = 1 ] && { [ "$d_on" -gt 0 ] && do_=1 || do_=0; }
  [ "$pmok" = 1 ] && { [ "$s_on" -gt 0 ] && wo=1 || wo=0; }
  [ -n "$LOG_TAGS" ] && { [ -n "$T_LOGS" ] && lo=$T_LOGS || lo=null; }
  wv=$WA0_UP
  [ -n "$wv" ] && { [ "$wv" = "$WALT_UP" ] && walt_live=1 || walt_live=0; } || walt_live=null
  # dex 与 logs 一律复用 truth_load 的判定（idle 语义、真实静默），不在这里另立标准
  do2=$T_DEX
  [ -n "$do2" ] || do2=null
  # 未纳入实测的功能（含 CPU 频率调试）保持 null，绝不用配置值冒充"已生效"；
  # 第 4 部分补齐 sf/smart/keep/game/cool：走真值（读不到=null）
  # 真值项直接复用变量，不做命令替换（T_* 为空时就是 null）
  [ -n "$T_SF" ] || T_SF=null
  [ -n "$T_SMART" ] || T_SMART=null
  [ -n "$T_KEEP" ] || T_KEEP=null
  [ -n "$T_GAME" ] || T_GAME=null
  [ -n "$T_COOL" ] || T_COOL=null
  printf '{"sf":%s,"smart":%s,"debloat":%s,"walt":%s,"services":%s,"keep":%s,"dex":%s,"logs":%s,"game":%s,"cool":%s,"cpufreq":null}' \
    "$(jnum "$T_SF")" "$(jnum "$T_SMART")" "$(jnum "$do_")" "$(jnum "$walt_live")" "$(jnum "$wo")" \
    "$(jnum "$T_KEEP")" "$(jnum "$do2")" "$(jnum "$lo")" "$(jnum "$T_GAME")" "$(jnum "$T_COOL")"
}
# 本机真实可用频率档位（降序 JSON 数组）：页面下拉由它生成，不写死某一机型的数值
# 频率档位数组：$1 直接给簇目录（不能再写死 policy6/policy0，别的机型编号不同）。
# 三个来源依次兜底，都没有就输出 null——绝不能输出空串，否则 JSON 变成 "p6":, 整页读不出来。
jfreq(){
  _d="$1"
  [ -d "$_d" ] || { printf 'null'; return 0; }
  _a=$(cat "$_d/scaling_available_frequencies" 2>/dev/null)
  [ -n "$_a" ] || _a=$(cat "$_d/available_frequencies" 2>/dev/null)
  [ -n "$_a" ] || _a=$(cat "$_d/cpuinfo_max_freq" 2>/dev/null)
  _o=$(printf '%s\n' "$_a" | awk '{n=0; for(i=1;i<=NF;i++) if($i+0>0) v[++n]=$i+0;
    if(n==0){printf "null"; exit}
    printf "["; for(i=1;i<=n;i++) printf "%s%d",(i>1?",":""),v[i]; printf "]"}')
  [ -n "$_o" ] || _o=null
  printf '%s' "$_o"
}
truth_load
# 快照事实：某项有没有本模块留下的原值记录，决定「已生效」能不能说、还原有没有东西可还
snap_count(){ # feat -> 行数
  _sf="$BASE/snap/$1.kv"
  [ -f "$_sf" ] || { printf 0; return 0; }
  awk 'NF>0{n++} END{printf "%d", n+0}' "$_sf" 2>/dev/null
}
snap_pm_json(){ # feat -> ["pkg",...]（只取 kind=pm 的键）
  _sf="$BASE/snap/$1.kv"
  [ -f "$_sf" ] || { printf '[]'; return 0; }
  awk -F'\t' 'BEGIN{printf "["} $2=="pm"&&$3!=""{if(n++)printf ","; printf "\"%s\"", $3} END{printf "]"}' "$_sf" 2>/dev/null
}
printf '{'
printf '"ver":"%s",' "$MODV"
printf '"profile":"%s",' "$PROFILE"
printf '"gprofile":"%s",' "${GPROFILE:-balanced}"
printf '"proflock":%s,' "${PROFILE_LOCK:-0}"
printf '"profilepreset":%s,' "${PROFILE_PRESET:-1}"
# 小米 mi_thermald 状态（温控卡直接用，避免面板再拉一次二级页）
_tthp=0; [ -f "$BASE/thermald.paused" ] && _tthp=1
_ttp=$(pidof mi_thermald 2>/dev/null | tr ' ' '\n' | grep -cE '^[0-9]+$')
_tthsup=0
[ "$_ttp" -gt 0 ] && _tthsup=1
case "$(getprop init.svc.mi_thermald 2>/dev/null)" in running|stopped|restarting) _tthsup=1;; esac
for _b in /system/vendor/bin/mi_thermald /vendor/bin/mi_thermald /system/bin/mi_thermald; do [ -e "$_b" ] && _tthsup=1 && break; done
printf '"thermald":{"supported":%s,"paused":%s,"running":%s,"pid":"%s"},' "$_tthsup" "$_tthp" "$([ "$_ttp" -gt 0 ] && echo 1 || echo 0)" "$(pidof mi_thermald 2>/dev/null | awk '{print $1}')"
printf '"device":{"name":"%s","model":"%s","brand":"%s"},' \
  "$(json_escape "$(device_name)")" "$(json_escape "$(gp_c ro.product.model)")" "$(json_escape "$(gp_c ro.product.brand)")"
printf '"features":{"sf":%s,"smart":%s,"debloat":%s,"walt":%s,"services":%s,"keep":%s,"dex":%s,"logs":%s,"game":%s,"gameforce":%s,"cool":%s,"cpufreq":%s,"blur":%s,"preload":%s},' \
  "$(jbit "$F_SF")" "$(jbit "$F_SMART")" "$(jbit "$F_DEBLOAT")" "$(jbit "$F_WALT")" "$(jbit "$F_SERVICES")" "$(jbit "$F_KEEPALIVE")" "$(jbit "$F_DEX2OAT")" "$(jbit "$F_LOGS")" "$(jbit "$F_GAME")" "$(jbit "${F_GAMEFORCE:-0}")" "$(jbit "$F_COOL")" "$(jbit "$F_CPUFREQ")" "$(jbit "${F_BLUR:-0}")" "$(jbit "${F_PRELOAD:-0}")"
printf '"cool":{"cap":%s,"mid":%s,"p6_max":"%s","p6_hw":"%s","p0_max":"%s","p0_hw":"%s","active":%s,"auto":%s,"step":"%s","hot_max":%s,"hot_mid":%s,"hot_t":%s,"cool_t":%s,"temp":%s},' \
  "$(jnum "$COOL_MAX")" "$(jnum "$COOL_MID")" "$P6_MAX" "$(cat "$CPUD_BIG"/cpuinfo_max_freq 2>/dev/null)" \
  "$P0_MAX" "$(cat "$CPUD_MID"/cpuinfo_max_freq 2>/dev/null)" \
  "$(jbit "$([ "$_ig" = 1 ] && [ "$P6_MAX" = "$(cool_big_now)" ] && echo 1 || echo 0)")" \
  "$(jnum "${COOL_AUTO:-1}")" "$(cool_step)" "$(jnum "${COOL_HOT_MAX:-2841600}")" "$(jnum "${COOL_HOT_MID:-2227200}")" "$(jnum "${COOL_HOT_TEMP:-88000}")" "$(jnum "${COOL_COOL_TEMP:-82000}")" "$(jnum "$(cpu_temp_max)")"
# 触摸预启动：只报系统里的真值，配置位另算（面板「当前状态」按这个显示）
_pl_v=$(sget system touch_prestart_opt_config 2>/dev/null)
case "$_pl_v" in
  '') printf '"preload":{"sys":"none"},';;
  *disable_all_package*) printf '"preload":{"sys":"1"},';;
  *) printf '"preload":{"sys":"0"},';;
esac
printf '"freqs":{"p6":%s,"p0":%s},' "$(jfreq "$CPUD_BIG")" "$(jfreq "$CPUD_MID")"
# 核心表来源：auto=自己扫到的 / override=适配表兜底 / none=都没拿到（面板据此提示导出适配包）
_capsrc=$(caps_source 2>/dev/null)
_capsn=$(wc -l < "$CAPS_KV" 2>/dev/null | tr -d ' ')
case "$_capsn" in ''|*[!0-9]*) _capsn=0;; esac
printf '"caps":{"src":"%s","n":%s},' "$(json_escape "$_capsrc")" "$_capsn"
printf '"cap":{"big":%s,"mid":%s,"big_now":"%s","mid_now":"%s","active":%s},' \
  "$(jnum "${CAP_MAX:-0}")" "$(jnum "${CAP_MID:-0}")" \
  "$(cap_big_now)" "$(cap_mid_now)" \
  "$(jbit "$([ "${_ig:-0}" = 1 ] && echo 0 || echo 1)")"
printf '"sf":{"peak":"%s","min":"%s","plugin":"%s","user":"%s","miui":"%s","active":"%s","res":"%s","pref":"%s","match":"%s","rate":"%s","game_max":"%s","sleep_fps":"%s","force":"%s","rates":[%s]},' \
  "$S_PEAK" "$S_MIN" "$S_PLUGIN" "$S_USER" "$S_MIUI" \
  "$SF_FPS" "$SF_RES" "$(pref_norm)" "$(match_pref)" \
  "${SF_RATE:-auto}" "$(sf_game_max)" "${SLEEP_FPS:-0}" "${SF_FORCE:-0}" "$(printf '%s' "$SF_RATES" | tr ' ' ',' | sed 's/,$//')"
printf '"game":{"pkgs":%s,"fg":"%s","sf_override":"%s","gm_disabled":"%s","last":"%s","lastAge":%s},' \
  "$(jarr "$(pm_json "$GAME_PKGS")")" "$(json_escape "$FG")" \
  "$GAME_OVR" "$(gp_c debug.graphics.game_default_frame_rate.disabled)" \
  "$GL_PKG" "$GL_AGE"
printf '"smart":{"is_smart_fps":"%s","content_detect":"%s","idle_hint":"%s","optimal":"%s","dpps":"%s","fps_switch":"%s","idle_fps":"%s"},' \
  "$S_SMARTFPS" "$(gp_c ro.surface_flinger.use_content_detection_for_refresh_rate)" \
  "$(gp_c vendor.display.enable_idle_content_fps_hint)" "$(gp_c vendor.display.enable_optimal_refresh_rate)" \
  "$(gp_c vendor.display.enable_dpps_dynamic_fps)" "$(gp_c ro.vendor.fps.switch.default)" "$(gp_c persist.vendor.disable_idle_fps)"
printf '"walt":{"cfg_up":%s,"cfg_down":%s,"p0":{"up":%s,"down":%s},"p6":{"up":%s,"down":%s}},' \
  "$(jnum "$WALT_UP")" "$(jnum "$WALT_DOWN")" "$(jnum "$WA0_UP")" "$(jnum "$WA0_DOWN")" \
  "$(jnum "$WA6_UP")" "$(jnum "$WA6_DOWN")"
printf '"dex":{"cfg_shares":%s,"cfg_idle":%s,"cfg_uclamp":"%s","eff_shares":%s,"shares":"%s","idle":"%s","uclamp":"%s"},' \
  "$(jnum "$DEX_SHARES")" "$(jnum "$DEX_IDLE")" "$DEX_UCLAMP" "$(jnum "$( [ "$DEX_IDLE" = 1 ] && printf 3 || printf '%s' "$DEX_SHARES")")" "$DX_SHARES_V" "$DX_IDLE_V" "$DX_UCLAMP_V"
printf '"cpufreq":%s,' "$(jobj "$(cf_json)")"
printf '"notice":%s,' "$(jobj "$(cat "$BASE/notice.json" 2>/dev/null)")"
printf '"cpulive":%s,' "$(jobj "$(cf_live_json)")"
printf '"msgwl":%s,' "$(jarr "$(msgwl_json)")"
printf '"gametemp_on":%s,"gametemp_min":%s,"gametemp":{"pkg":"%s","left":%s},' "$(jnum "$GAME_TEMP_ON")" "$(jnum "$GAME_TEMP_MIN")" "$(json_escape "$GT_PKG")" "$(jnum "$GT_LEFT")"
# oplog 缺失 = 从未记录过操作：整段按 null/空串输出，不读不存在的文件（否则 stderr 抛 no such file）
if [ -f "$OPLOG" ]; then
  _opl=$(tail -n 1 "$OPLOG" 2>/dev/null)
  _opc=$(wc -l < "$OPLOG" 2>/dev/null | tr -d ' ')
  case "$_opc" in ''|*[!0-9]*) _opc=null;; esac
else
  _opl=''
  _opc=null
fi
printf '"oplog":{"count":%s,"last":"%s"},' "$(jnum "$_opc")" "$(json_escape "$_opl")"
printf '"snapn":{"debloat":%s,"services":%s,"sf":%s,"smart":%s,"walt":%s,"keep":%s,"dex":%s,"logs":%s,"game":%s,"cool":%s,"cpufreq":%s,"blur":%s,"preload":%s},' \
  "$(snap_count debloat)" "$(snap_count services)" "$(snap_count sf)" "$(snap_count smart)" \
  "$(snap_count walt)" "$(snap_count keep)" "$(snap_count dex)" "$(snap_count logs)" \
  "$(snap_count game)" "$(snap_count cool)" "$(snap_count cpufreq)" "$(snap_count blur)" "$(snap_count preload)"
printf '"snappm":{"debloat":%s,"services":%s},' "$(snap_pm_json debloat)" "$(snap_pm_json services)"
printf '"debloat":%s,' "$(jarr "$(pm_json "$DEBLOAT_PKGS")")"
printf '"services":%s,' "$(jarr "$(pm_json "$SERVICES_PKGS")")"
# 孤儿（只读）：当前被禁用、不在 debloat/services 快照、也不在 keep 白名单。
# count=null 表示 pm 禁用列表读不到——不许写成 0，UI 据此显示"未确认"而不是"无"。
printf '"orphan":%s,' "$(jobj "$(orphan_json)")"
printf '"logs":{"cfg_size":"%s","cur_size":"%s","persist":"%s","silenced":%s,"live":%s,"unknown":%s,"tags":%s},' \
  "$LOGD_SIZE" "$(logd_cur)" "$(gp_c persist.logd.size)" \
  "$(jnum "$(( ${TAG_ON:-0} - ${TAG_MISS:-0} ))")" "$(jnum "${TAG_MISS:-}")" "$(jnum "${TAG_UNK:-}")" "$(jarr "$(tags_json)")"
printf '"psi":{"cpu_some":%s,"cpu_full":%s,"mem_some":%s,"io_some":%s},' \
  "$(jnum "$(psi_some cpu)")" "$(jnum "$(psi_full cpu)")" "$(jnum "$(psi_some memory)")" "$(jnum "$(psi_some io)")"
printf '"suggest_svc":%s,' "$(jarr "$(suggest_json 'com.xiaomi.vipaccount com.android.quicksearchbox com.miui.voiceassist com.miui.personalassistant com.miui.voiceassistProxy com.miui.voiceassistoverlay' "$SERVICES_PKGS")")"
# 实测三态（1=已确认生效/0=已确认未生效/null=本机无法确认）
printf '"flive":%s,' "$(jobj "$(flive_json)")"
printf '"truth":%s,' "$(jobj "$(truth_json)")"
printf '"apply":%s,' "$(jobj "$(apply_json)")"
printf '"measured_at":"%s"' "$(date '+%Y-%m-%d %H:%M:%S')"
# 尾部实时占位：服务请求时由 live_state_json 替换为本次实算的实时块
printf '%s\n' "$HLIVE_MARK"
