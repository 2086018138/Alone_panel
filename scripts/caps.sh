#!/system/bin/sh
# Alone_panel · 设备能力探测层（跨机型）
# 目的：把策略层从「policy6 / policy0 + 8 Elite 绝对频率」解绑成「按本机簇与峰值比例」
# 用法：在 util.sh 里 `. "$MODDIR/scripts/caps.sh"`，然后调用 caps_dir big|mid|lit / caps_pct
# 缓存：探测结果落盘，开机只探一次；sysfs 变了（换内核/超频）可用 caps_scan 强制重探

BASE=${BASE:-/data/adb/Alone_panel}
CAPS_KV=$BASE/caps.kv
CAPS_ROOT=${CAPS_ROOT:-/sys/devices/system/cpu/cpufreq}

# 扫描所有 policy 簇，按峰值降序落盘：policy<TAB>peak<TAB>cpus
caps_scan(){
  local tmp="$CAPS_KV.tmp.$$" d m c n=0
  mkdir -p "$BASE" 2>/dev/null
  : > "$tmp" 2>/dev/null || return 1
  for d in "$CAPS_ROOT"/policy*; do
    [ -d "$d" ] || continue
    m=$(cat "$d/cpuinfo_max_freq" 2>/dev/null)
    case "$m" in ''|*[!0-9]*) continue;; esac
    c=$(cat "$d/related_cpus" 2>/dev/null)
    [ -n "$c" ] || c=$(cat "$d/affected_cpus" 2>/dev/null)
    printf '%s\t%s\t%s\n' "${d##*/}" "$m" "$c" >> "$tmp"
    n=$((n+1))
  done
  [ "$n" -ge 1 ] || { rm -f "$tmp"; return 1; }
  sort -t"$(printf '\t')" -k2,2nr "$tmp" > "$CAPS_KV.tmp2" 2>/dev/null && mv "$CAPS_KV.tmp2" "$CAPS_KV"
  rm -f "$tmp"
  date +%s > "$BASE/caps.at" 2>/dev/null
  return 0
}

caps_ready(){
  [ -s "$CAPS_KV" ] || caps_scan || return 1
  return 0
}

# 第 N 档簇（1=最强）。big=1，mid=2，lit=最后一档
caps_dir(){
  caps_ready || return 1
  local idx=1 line
  case "$1" in
    big) idx=1;;
    mid) idx=2;;
    lit) idx=$(wc -l < "$CAPS_KV");;
    *) idx=$1;;
  esac
  line=$(sed -n "${idx}p" "$CAPS_KV" 2>/dev/null)
  [ -n "$line" ] || return 1
  printf '%s/%s' "$CAPS_ROOT" "${line%%	*}"
}

# 该簇的本机峰值（kHz）
caps_peak(){
  caps_ready || return 1
  local idx=1 line
  case "$1" in
    big) idx=1;; mid) idx=2;; lit) idx=$(wc -l < "$CAPS_KV");; *) idx=$1;;
  esac
  line=$(sed -n "${idx}p" "$CAPS_KV" 2>/dev/null)
  [ -n "$line" ] || return 1
  printf '%s' "$line" | cut -f2
}

# 该簇覆盖的 cpu 列表（如 0-1 / 2-5 / 6-7）
caps_cpus(){
  caps_ready || return 1
  local idx=1 line
  case "$1" in
    big) idx=1;; mid) idx=2;; lit) idx=$(wc -l < "$CAPS_KV");; *) idx=$1;;
  esac
  line=$(sed -n "${idx}p" "$CAPS_KV" 2>/dev/null)
  [ -n "$line" ] || return 1
  printf '%s' "$line" | cut -f3
}

# util.sh 里已有 cap_align；单独跑本脚本时用兜底版
command -v cap_align >/dev/null 2>&1 || cap_align(){ # policy dir, target
  local d="$1" t="$2" f best=0 cm
  [ -d "$d" ] || { printf '%s' "$t"; return 0; }
  for f in $(cat "$d/scaling_available_frequencies" 2>/dev/null); do
    case "$f" in ''|*[!0-9]*) continue;; esac
    [ "$f" -le "$t" ] && [ "$f" -gt "$best" ] && best=$f
  done
  if [ "$best" -gt 0 ]; then printf '%s' "$best"; return 0; fi
  cm=$(cat "$d/cpuinfo_max_freq" 2>/dev/null); case "$cm" in ''|*[!0-9]*) printf '%s' "$t";; *) printf '%s' "$cm";; esac
}

# 峰值 × 百分比 → 吸附到该簇可用最高档（不超目标）
# 例：caps_pct big 66  → 8 Elite 上得 2.86GHz 左右，别的机型按自己的峰值等比缩
caps_pct(){ # tier pct
  local dir peak t
  dir=$(caps_dir "$1") || return 1
  peak=$(caps_peak "$1") || return 1
  t=$(( peak * ${2:-100} / 100 ))
  cap_align "$dir" "$t"
}

# 温度单位归一：有的机型 thermal_zone 出摄氏度，有的出毫摄氏度
caps_temp_unit(){
  local f v
  for f in /sys/class/thermal/thermal_zone*/temp; do
    v=$(cat "$f" 2>/dev/null)
    case "$v" in ''|*[!0-9-]*) continue;; esac
    [ "$v" -gt 1000 ] && { echo 1000; return 0; } || { echo 1; return 0; }
  done
  echo 1000
}

caps_json(){
  caps_ready || { printf '{}'; return 0; }
  awk -F'\t' 'BEGIN{printf "{\"clusters\":["} {printf "%s{\"policy\":\"%s\",\"peak\":%s,\"cpus\":\"%s\"}",(NR>1?",":""),$1,$2,$3} END{printf "]}"}' "$CAPS_KV"
}

[ "${0##*/}" = "caps.sh" ] || return 0 2>/dev/null || exit 0
case "$1" in
  scan) caps_scan && cat "$CAPS_KV";;
  json) caps_json;;
  peak) caps_peak "$2";;
  dir)  caps_dir "$2";;
  pct)  caps_pct "$2" "$3";;
  *)    caps_scan >/dev/null 2>&1; caps_json;;
esac
