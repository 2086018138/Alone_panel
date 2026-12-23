#!/system/bin/sh
# Alone_panel - shared utilities (busybox ash)
MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
BASE=/data/adb/Alone_panel
CONF=$BASE/config.conf
SNAP=$BASE/snap
LOG=$BASE/daemon.log
PIDF=$BASE/daemon.pid
WPIDF=$BASE/watchdog.pid
RP=/data/adb/ksu/bin/resetprop
TAB=$(printf '\t')
export PATH=/data/adb/ksu/bin:/system/bin:/system/xbin:/vendor/bin:$PATH

log(){ printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOG"; }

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
KEEP_PKGS="com.tencent.mm com.tencent.mobileqq com.ss.android.ugc.aweme dev.mapleai.code com.alibaba.android.rimet com.eg.android.AlipayGphone"
KEEP_DAILY="com.tencent.mm dev.mapleai.code"
KEEP_BALANCED="com.tencent.mm com.tencent.mobileqq com.eg.android.AlipayGphone"
KEEP_ECO="com.tencent.mm dev.mapleai.code"
LOG_TAGS="SDM MiSensorServiceImpl MessageMonitor hyper_launcher_app TelephonySensorManager AmlWifiScoreReportInjector CustomMyKeymint MiInputBoostRt EventBus JavaheapMonitor PowerInsight_DisplayCalculator hyos_spawner vendor.qti.hardware.display.composer-service"
GAME_PKGS="com.tencent.tmgp.sgame com.tencent.tmgp.sgamece com.tencent.tmgp.pubgmhd com.tencent.tmgp.osgame com.tencent.lolm com.tencent.tmgp.cod com.miHoYo.Yuanshen com.miHoYo.hkrpg"
EOF
}
load_conf(){
  [ -f "$CONF" ] || default_config
  . "$CONF"
  [ -n "$PROFILE" ] || PROFILE=daily
  [ -n "$COOL_MID" ] || COOL_MID=2227200
  [ -n "$COOL_AUTO" ] || COOL_AUTO=1
  [ -n "$COOL_HOT_MAX" ] || COOL_HOT_MAX=2841600
  [ -n "$COOL_HOT_MID" ] || COOL_HOT_MID=2227200
  [ -n "$COOL_HOT_TEMP" ] || COOL_HOT_TEMP=88000
  [ -n "$COOL_COOL_TEMP" ] || COOL_COOL_TEMP=82000
  [ -n "$KEEP_DAILY" ] || KEEP_DAILY="com.tencent.mm dev.mapleai.code"
  [ -n "$KEEP_BALANCED" ] || KEEP_BALANCED="com.tencent.mm com.tencent.mobileqq com.eg.android.AlipayGphone"
  [ -n "$KEEP_ECO" ] || KEEP_ECO="com.tencent.mm dev.mapleai.code"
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

# ---- snapshot: lines "feature<TAB>kind<TAB>key<TAB>original_value" ----
snap_add(){ # feature kind key value  (first-write wins)
  local f="$1" k="$2" key="$3" v="$4" pat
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
# 按近 24h 活动启动次数识别机主常用第三方应用（排除系统、游戏、微信与 Maple Code）
detect_common(){ # N
  local n="${1:-4}" out p tp i=0
  tp=$(pm list packages -3 2>/dev/null | sed 's/^package://' | tr '\n' ' ')
  out=$(dumpsys usagestats 2>/dev/null | grep 'type=ACTIVITY_RESUMED' | sed -n 's/.*package=\([^ ]*\).*/\1/p' | sort | uniq -c | sort -rn | awk '{print $2}')
  for p in $out; do
    [ "$i" -ge "$n" ] && break
    list_has "$tp" "$p" || continue
    list_has "$GAME_PKGS" "$p" && continue
    [ "$p" = "com.tencent.mm" ] && continue
    [ "$p" = "dev.mapleai.code" ] && continue
    printf '%s ' "$p"; i=$((i + 1))
  done
}
# 所有曾进入保活快照的包名（用于切换档位时判断谁该还原/限制）
snap_keep_pkgs(){ [ -f "$SNAP/keep.kv" ] && awk -F'\t' '{split($3,a,"/"); print a[1]}' "$SNAP/keep.kv" | sort -u; }
# 历史保活包（曾经出现过在任一名单里的应用），切档时用来判断谁该限制/还原
KEEP_ALL=$BASE/keep_all
keep_all_add(){ local p="$1"; [ -n "$p" ] || return 0; grep -qxF "$p" "$KEEP_ALL" 2>/dev/null || printf '%s\n' "$p" >> "$KEEP_ALL"; }
keep_all_list(){ [ -f "$KEEP_ALL" ] && tr '\n' ' ' < "$KEEP_ALL"; }
# 常用应用缓存：后台刷新，前台立即读（避免 usagestats 扫描阻塞 UI）
COMMON_CACHE=$BASE/common.cache
common_cached(){ [ -f "$COMMON_CACHE" ] && cat "$COMMON_CACHE" || printf ''; }
common_refresh(){
  local c
  c=$(detect_common 4)
  printf '%s' "$c" > "$COMMON_CACHE.tmp" 2>/dev/null && mv "$COMMON_CACHE.tmp" "$COMMON_CACHE"
  printf '%s' "$c"
}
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
# CPU 各热区最高温度（毫摄氏度，如 96000）
cpu_temp_max(){
  local f t v m=0
  for f in /sys/class/thermal/thermal_zone*; do
    t=$(cat "$f/type" 2>/dev/null)
    case "$t" in cpu-*) ;; *) continue;; esac
    v=$(cat "$f/temp" 2>/dev/null)
    case "$v" in ''|*[!0-9]*) continue;; esac
    [ "$v" -gt "$m" ] && m=$v
  done
  printf '%s' "$m"
}
device_name(){
  local n
  for p in ro.product.marketname ro.product.odm.marketname ro.product.vendor.marketname ro.config.marketing_name ro.product.model; do
    n=$(getprop "$p"); [ -n "$n" ] && { printf '%s' "$n"; return 0; }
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
