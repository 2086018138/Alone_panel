#!/system/bin/sh
# Alone_panel - shared utilities (busybox ash)
MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
BASE=/data/adb/Alone_panel
CONF=$BASE/config.conf
SNAP=$BASE/snap
LOG=$BASE/daemon.log
OPLOG=$BASE/oplog.log
PIDF=$BASE/daemon.pid
WPIDF=$BASE/watchdog.pid
RP=/data/adb/ksu/bin/resetprop
TAB=$(printf '\t')
NL='
'
export PATH=/data/adb/ksu/bin:/system/bin:/system/xbin:/vendor/bin:$PATH

log(){ printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOG"; }
# 中文操作日志：只在用户点击按钮或配置实际变化时写入；心跳/轮询/刷新不写
# 模块运行状态文件（心跳/巡检不写；启动、退出、状态变化、每 5 分钟写一次）
MODSTATUS=$BASE/module_status
module_status_write(){ # [label]
  local lbl="${1:-update}" dp wp don=0 wdon=0 on=0 f ver
  if [ -n "$(cat "$PIDF" 2>/dev/null)" ] && daemon_alive; then don=1; dp=$(cat "$PIDF" 2>/dev/null); fi
  if [ -n "$(cat "$WPIDF" 2>/dev/null)" ] && watchdog_alive; then wdon=1; wp=$(cat "$WPIDF" 2>/dev/null); fi
  for f in ${F_SF:-0} ${F_SMART:-0} ${F_DEBLOAT:-0} ${F_WALT:-0} ${F_SERVICES:-0} ${F_KEEPALIVE:-0} ${F_DEX2OAT:-0} ${F_LOGS:-0} ${F_GAME:-0} ${F_COOL:-0} ${F_CPUFREQ:-0}; do
    [ "$f" = 1 ] && on=$((on + 1))
  done
  ver=$(sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null | head -1)
  mkdir -p "$BASE" 2>/dev/null
  {
    printf 'module=Alone_panel\n'
    printf 'ver=%s\n' "${ver:-unknown}"
    printf 'module_dir=%s\n' "$MODDIR"
    printf 'state_dir=%s\n' "$BASE"
    if [ "$don" = 1 ]; then printf 'daemon=running pid=%s\n' "$dp"; else printf 'daemon=stopped\n'; fi
    if [ "$wdon" = 1 ]; then printf 'watchdog=running pid=%s\n' "$wp"; else printf 'watchdog=stopped\n'; fi
    printf 'features_on=%s\n' "$on"
    printf 'profile=%s\n' "${PROFILE:-}"
    printf 'last=%s\n' "$lbl"
    printf 'updated=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
    if [ -n "${RST_OK:-}" ]; then
      printf 'restore_ok=%s\nrestore_skip=%s\nrestore_unsure=%s\nrestore_fail=%s\n' "$RST_OK" "${RST_SKIP:-0}" "${RST_UNSURE:-0}" "${RST_FAIL:-0}"
    fi
    true
  } > "$MODSTATUS.tmp" 2>/dev/null && mv "$MODSTATUS.tmp" "$MODSTATUS" 2>/dev/null
  return 0
}

oplog(){
  [ -n "${1:-}" ] || return 0
  mkdir -p "$BASE" 2>/dev/null
  printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$OPLOG" 2>/dev/null
  if [ -f "$OPLOG" ] && [ "$(wc -l < "$OPLOG" 2>/dev/null || echo 0)" -gt 260 ]; then
    tail -n 200 "$OPLOG" > "$OPLOG.tmp" 2>/dev/null && mv "$OPLOG.tmp" "$OPLOG" 2>/dev/null
  fi
}
feat_cn(){ case "$1" in
  sf) echo 刷新率策略;; smart) echo 帧率匹配;; game) echo 游戏锁帧;; cool) echo 温控限频;;
  walt) echo WALT调频缓冲;; services) echo 后台服务精简;; debloat) echo 性能组件精简;;
  dex) echo 编译降权;; logs) echo 日志降噪;; keep) echo 消息白名单;; cpufreq) echo CPU频率调试;;
  *) echo "$1";; esac; }
key_cn(){ case "$1" in
  F_SF) echo 刷新率策略;; F_SMART) echo 帧率匹配;; F_DEBLOAT) echo 性能组件精简;;
  F_WALT) echo WALT调频缓冲;; F_SERVICES) echo 后台服务精简;; F_KEEPALIVE) echo 消息白名单;;
  F_DEX2OAT) echo 编译降权;; F_LOGS) echo 日志降噪;; F_GAME) echo 游戏锁帧;;
  F_COOL) echo 温控限频;; F_CPUFREQ) echo CPU频率调试;; COOL_AUTO) echo 温度自适应;;
  F_CPULOCK) echo 持续重写锁定;; F_CPULOCK_AGGR) echo 激进抢占模式;;
  WALT_UP) echo WALT升频缓冲;; WALT_DOWN) echo WALT降频缓冲;;
  COOL_MAX) echo 游戏大核上限;; COOL_MID) echo 游戏中核上限;;
  DEX_SHARES) echo 编译cpu.shares;; DEX_IDLE) echo 编译cpu.idle;; DEX_UCLAMP) echo 编译uclamp;;
  TEMP_ALERT) echo 温度告警阈值;; LOGD_SIZE) echo logd缓冲;; LOG_TAGS) echo 日志静默tag;;
  GAME_TEMP_ON) echo 游戏临时保护;; CPUFREQ_SHOW) echo CPU频率调试显示;;
  *) echo "$1";; esac; }
profile_cn(){ case "$1" in daily) echo 日用;; balanced) echo 均衡;; eco) echo 省电;; *) echo "$1";; esac; }

default_config(){
  mkdir -p "$BASE" "$SNAP"
  cat > "$CONF" <<'EOF'
F_SF=1
F_SMART=1
F_DEBLOAT=1
F_WALT=1
F_SERVICES=1
F_KEEPALIVE=1
F_DEX2OAT=1
F_LOGS=1
F_GAME=1
F_COOL=1
F_CPUFREQ=0
F_CPULOCK=0
F_CPULOCK_AGGR=0
CPUFREQ_SHOW=0
TEMP_ALERT=80
PROFILE=daily
COOL_MAX=3513600
COOL_MID=2745600
COOL_AUTO=1
COOL_HOT_MAX=2841600
COOL_HOT_MID=2227200
COOL_HOT_TEMP=88000
COOL_COOL_TEMP=82000
WALT_UP=4000
WALT_DOWN=20000
DEX_SHARES=256
DEX_IDLE=1
DEX_UCLAMP=50
LOGD_SIZE=256K
DEBLOAT_PKGS="com.xiaomi.joyose"
SERVICES_PKGS="com.miui.bugreport com.xiaomi.simactivate.service"
MSG_WHITELIST="com.tencent.mm"
GAME_TEMP_ON=1
GAME_TEMP_MIN=10
LOG_TAGS="SDM MiSensorServiceImpl MessageMonitor hyper_launcher_app TelephonySensorManager AmlWifiScoreReportInjector CustomMyKeymint MiInputBoostRt EventBus JavaheapMonitor PowerInsight_DisplayCalculator hyos_spawner vendor.qti.hardware.display.composer-service"
GAME_PKGS="com.tencent.tmgp.sgame com.tencent.tmgp.sgamece com.tencent.tmgp.pubgmhd com.tencent.tmgp.osgame com.tencent.lolm com.tencent.tmgp.cod com.miHoYo.Yuanshen com.miHoYo.hkrpg"
EOF
}
load_conf(){
  [ -f "$CONF" ] || default_config
  local _msgwl_old=0
  grep -q '^MSG_WHITELIST=' "$CONF" 2>/dev/null || _msgwl_old=1
  . "$CONF"
  [ -n "$PROFILE" ] || PROFILE=daily
  [ -n "$COOL_MID" ] || COOL_MID=2227200
  [ -n "$COOL_AUTO" ] || COOL_AUTO=1
  [ -n "$COOL_HOT_MAX" ] || COOL_HOT_MAX=2841600
  [ -n "$COOL_HOT_MID" ] || COOL_HOT_MID=2227200
  [ -n "$COOL_HOT_TEMP" ] || COOL_HOT_TEMP=88000
  [ -n "$COOL_COOL_TEMP" ] || COOL_COOL_TEMP=82000
  if [ "$_msgwl_old" = 1 ]; then
    # 旧配置迁移：清除写死的 KEEP_* 列表，消息白名单默认只保留微信
    MSG_WHITELIST="com.tencent.mm"
    sed -i '/^KEEP_PKGS=/d;/^KEEP_DAILY=/d;/^KEEP_BALANCED=/d;/^KEEP_ECO=/d' "$CONF" 2>/dev/null
    grep -q '^MSG_WHITELIST=' "$CONF" || printf 'MSG_WHITELIST="%s"\n' "$MSG_WHITELIST" >> "$CONF"
    grep -q '^GAME_TEMP_ON=' "$CONF" || printf 'GAME_TEMP_ON=1\n' >> "$CONF"
    grep -q '^GAME_TEMP_MIN=' "$CONF" || printf 'GAME_TEMP_MIN=10\n' >> "$CONF"
    : > "$BASE/msgwl.migrate.need" 2>/dev/null
    log "migrate: old keep list cleared; msgwl=$MSG_WHITELIST"
  fi
  [ -n "$GAME_TEMP_ON" ] || GAME_TEMP_ON=1
  [ -n "$GAME_TEMP_MIN" ] || GAME_TEMP_MIN=10
  case "$GAME_TEMP_ON" in 0|1) ;; *) GAME_TEMP_ON=1;; esac
  case "$GAME_TEMP_MIN" in ''|*[!0-9]*) GAME_TEMP_MIN=10;; esac
  [ -n "$F_CPUFREQ" ] || F_CPUFREQ=0
  [ -n "$F_CPULOCK" ] || F_CPULOCK=0
  [ -n "$F_CPULOCK_AGGR" ] || F_CPULOCK_AGGR=0
  [ -n "$CPUFREQ_SHOW" ] || CPUFREQ_SHOW=0
  [ -n "$TEMP_ALERT" ] || TEMP_ALERT=80
}

conf_set(){ # key value(raw line value, lists must be pre-quoted)
  local k="$1" v="$2"
  if grep -q "^$k=" "$CONF"; then
    sed -i "s|^$k=.*|$k=$v|" "$CONF"
  else
    printf '%s=%s\n' "$k" "$v" >> "$CONF"
  fi
}

# 稳定读取 settings：系统服务繁忙时 `settings get` 会把错误文本打到 stdout
# （cmd: Failure calling service settings...），不能把它当成真实设置值，
# 否则漂移检测会误判并反复重写 SF。失败自动重试，最终失败返回空串 + 非 0。
sget(){ # namespace key
  local sv si=0
  while [ "$si" -lt 3 ]; do
    sv=$(settings get "$1" "$2" 2>/dev/null)
    case "$sv" in
      ''|cmd:*|*Failure*|*"Failed transaction"*) si=$((si + 1)); sleep 0.2;;
      *) printf '%s' "$sv"; return 0;;
    esac
  done
  return 1
}

# 读取单个 prop（busybox ash 对 150KB 变量做 case 匹配在子 shell 中会异常耗时，直接 getprop 更稳）
GP_LOADED=0
props_load(){ GP_LOADED=1; }
gp_c(){ local v; v=$(getprop "$1" 2>/dev/null); printf '%s' "$v"; }

# ---- snapshot: lines "feature<TAB>kind<TAB>key<TAB>original_value" ----
snap_add(){ # feature kind key value  (first-write wins)
  local f="$1" k="$2" key="$3" v="$4" pat
  # 拒绝把系统命令失败输出当成"原值"写入快照（否则一键还原时会写回垃圾值）
  case "$v" in
    cmd:*|*"Failure calling service"*|*"Failed transaction"*|*"Exception occurred"*|*"Permission Denial"*)
      log "snap skip invalid value: $f $key = [$v]"
      return 0;;
  esac
  case "$k" in
    setting_sys|setting_sec)
      [ -n "$v" ] || { log "snap skip empty value: $f $key"; return 0; };; # 空串同样视为读取失败
  esac
  mkdir -p "$SNAP"; touch "$SNAP/$f.kv"
  pat=$(printf '\t%s\t%s\t' "$k" "$key")
  grep -qF "$pat" "$SNAP/$f.kv" || printf '%s\t%s\t%s\t%s\n' "$f" "$k" "$key" "$v" >> "$SNAP/$f.kv"
}
snap_lines_pkg(){ # feature pkg -> matching lines (key==pkg or pkg/OP)
  [ -f "$SNAP/$1.kv" ] || return 0
  awk -F'\t' -v p="$2" '$3==p || index($3,p"/")==1' "$SNAP/$1.kv"
}
snap_del_pkg(){
  [ -f "$SNAP/$1.kv" ] || return 0
  awk -F'\t' -v p="$2" '!($3==p || index($3,p"/")==1)' "$SNAP/$1.kv" > "$SNAP/$1.kv.tmp" && mv "$SNAP/$1.kv.tmp" "$SNAP/$1.kv"
}

# ---- state readers ----
pkg_installed(){ pm path "$1" >/dev/null 2>&1; }
pkg_enabled(){ pm list packages -d "$1" 2>/dev/null | grep -q "package:$1$" && echo 0 || echo 1; }
wl_has(){ cmd deviceidle whitelist 2>/dev/null | grep -q ",$1," && echo 1 || echo 0; }
bucket_of(){ am get-standby-bucket "$1" 2>/dev/null | head -1; }
appops_mode(){
  local out
  out=$(cmd appops get "$1" "$2" 2>/dev/null)
  case "$out" in
    *"No operations"*) printf '%s\n' "$out" | sed -n 's/Default mode: //p' | head -1;;
    *) printf '%s\n' "$out" | head -1 | sed 's/.*: //' | awk '{print $1}';;
  esac
}
# 一次拿到整包 appops，解析出多个操作（避免每个 op 单独 fork）
appops_all(){ # pkg -> "OP=mode OP=mode"
  local out o m
  out=$(cmd appops get "$1" 2>/dev/null)
  printf '%s' "$out" | awk -F': ' '
    /^ *No operations/ {next}
    /^ *Default mode:/ {print "DEFAULT=" $2; next}
    NF>=2 && /^[A-Z_]+:/ {
      op=$1; mode=$2; gsub(/^[ \t]+|[ \t]+$/,"",op); gsub(/^[ \t]+|[ \t]+$/,"",mode);
      if(op!=""&&mode!="") print op"="mode;
    }' | tr '\n' ' '
}
appops_get(){ # pkg op -> mode
  local all="$1" o
  for o in $all; do
    case "$o" in "$2="*) printf '%s' "${o#*=}"; return 0;; esac
  done
  printf 'default'
}
sf_active_line(){ dumpsys SurfaceFlinger 2>/dev/null | grep -m1 'activeMode='; }
sf_fps(){ sf_active_line | grep -oE 'vsyncRate=[0-9.]+' | head -1 | cut -d= -f2; }
sf_res(){ sf_active_line | grep -oE 'resolution=[0-9]+x[0-9]+' | head -1 | cut -d= -f2; }
# 帧率转整数（兼容 120 / 120.0 / 120.00），解析失败返回 1
sf_fps_int(){
  local v
  v=$(sf_fps); v=${v%%.*}
  case "$v" in ''|*[!0-9]*) return 1;; esac
  printf '%s' "$v"
}
pref_norm(){ local v; v=$(cmd display get-user-preferred-display-mode 2>/dev/null | head -1 | awk '/null/{exit} NF>=3{printf "%sx%s@%s", $(NF-2), $(NF-1), $NF}'); printf '%s' "${v%.*}"; }
match_pref(){ cmd display get-match-content-frame-rate-pref 2>/dev/null | grep -oE '[0-9]+' | head -1; }
logd_cur(){ logcat -g 2>/dev/null | head -1 | sed -n 's/.*ring buffer is \([0-9]*\) \([KM]\)iB.*/\1\2/p'; }
psi_some(){ local v; v=$(head -1 "/proc/pressure/$1" 2>/dev/null | grep -oE 'avg10=[0-9.]+' | head -1 | cut -d= -f2); printf '%s' "${v:-0}"; }
psi_full(){ local v; v=$(sed -n 2p "/proc/pressure/$1" 2>/dev/null | grep -oE 'avg10=[0-9.]+' | head -1 | cut -d= -f2); printf '%s' "${v:-0}"; }

valid_token(){ case "$1" in *[!A-Za-z0-9._-]*|'') return 1;; *) return 0;; esac; }
# 旧保活包名快照（仅用于迁移时清理历史配置）
snap_keep_pkgs(){ [ -f "$SNAP/keep.kv" ] && awk -F'\t' '{split($3,a,"/"); print a[1]}' "$SNAP/keep.kv" | sort -u; }
# 所有进入 message whitelist / 临时保护快照的包名（用于迁移与还原）
fg_pkg(){ dumpsys window 2>/dev/null | grep -m1 mCurrentFocus | awk '{print $3}' | cut -d/ -f1; }
# 温控档位：wide（配置的宽档）/ guard（温度护档）
cool_step(){ cat "$BASE/cool.step" 2>/dev/null || echo wide; }
# 护档不得高于宽档（例如均衡/省电档的宽档本来就比护档低）
cool_big_now(){
  if [ "$(cool_step)" = guard ] && [ "$COOL_HOT_MAX" -lt "$COOL_MAX" ]; then echo "$COOL_HOT_MAX"; else echo "$COOL_MAX"; fi
}
cool_mid_now(){
  if [ "$(cool_step)" = guard ] && [ "$COOL_HOT_MID" -lt "$COOL_MID" ]; then echo "$COOL_HOT_MID"; else echo "$COOL_MID"; fi
}
cool_set_step(){ printf '%s\n' "$1" > "$BASE/cool.step.tmp" 2>/dev/null && mv "$BASE/cool.step.tmp" "$BASE/cool.step"; }
# CPU 热区节点缓存：首次发现后只读常用节点，避免每次扫描全部 thermal_zone
CPU_ZONES=$BASE/cpu_zones.list
cpu_zones_refresh(){
  local z t found=0
  mkdir -p "$BASE"
  : > "$CPU_ZONES.tmp" 2>/dev/null || return 0
  for z in /sys/class/thermal/thermal_zone*; do
    [ -r "$z/temp" ] || continue
    read -r t < "$z/type" 2>/dev/null
    case "$t" in
      cpu-*) printf '%s\n' "$z" >> "$CPU_ZONES.tmp"; found=1;;
    esac
  done
  mv "$CPU_ZONES.tmp" "$CPU_ZONES" 2>/dev/null
}
cpu_temp_max(){
  local f v m=0 n=0 tries=0
  while [ "$tries" -lt 2 ]; do
    tries=$((tries + 1))
    [ -s "$CPU_ZONES" ] || cpu_zones_refresh
    m=0; n=0
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      [ -r "$f/temp" ] || continue
      n=$((n + 1))
      read -r v < "$f/temp" 2>/dev/null
      case "$v" in ''|*[!0-9]*) continue;; esac
      [ "$v" -gt "$m" ] && m=$v
    done < "$CPU_ZONES"
    [ "$n" -gt 0 ] && break
  done
  printf '%s' "$m"
}
device_name(){
  local p n
  for p in ro.product.marketname ro.product.odm.marketname ro.product.vendor.marketname ro.config.marketing_name ro.product.model; do
    if [ "$GP_LOADED" = 1 ]; then n=$(gp_c "$p"); else n=$(getprop "$p"); fi
    [ -n "$n" ] && { printf '%s' "$n"; return 0; }
  done
  printf 'Android'
}
json_escape(){ printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
in_game(){ list_has "$GAME_PKGS" "$(fg_pkg)" && echo 1 || echo 0; }
valid_list(){ local t; for t in $1; do valid_token "$t" || return 1; done; return 0; }
list_has(){ case " $1 " in *" $2 "*) return 0;; *) return 1;; esac; }
list_add(){ list_has "$1" "$2" && printf '%s' "$1" || printf '%s %s' "$1" "$2"; }
list_del(){ local t out=''; for t in $1; do [ "$t" = "$2" ] || out="$out $t"; done; printf '%s' "${out# }"; }
# Lifecycle helpers are shared by CLI, status and daemon.
. "$MODDIR/scripts/daemon_lib.sh"
