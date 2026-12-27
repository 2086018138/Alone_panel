#!/system/bin/sh
# Alone_panel · 设备能力探测层（跨机型）
# 目的：把策略层从「policy6 / policy0 + 8 Elite 绝对频率」解绑成「按本机簇与峰值比例」
# 用法：在 util.sh 里 `. "$MODDIR/scripts/caps.sh"`，然后调用 caps_dir big|mid|lit / caps_pct
# 缓存：探测结果落盘，开机只探一次；sysfs 变了（换内核/超频）可用 caps_scan 强制重探

BASE=${BASE:-/data/adb/Alone_panel}
CAPS_KV=$BASE/caps.kv
CAPS_ROOT=${CAPS_ROOT:-/sys/devices/system/cpu/cpufreq}
# 适配表：自动探测不到的机器（读不到 policy 目录、目录名不常规）用这张表兜底。
# 格式与模块内 adapt/<机型>.conf 完全一致，只认四种 #ovr 行：
#   #ovr cpu-dir <policy 目录> <该簇硬件最高频> [cpus]
CAPS_OVR=$BASE/override.conf
CAPS_SRC=$BASE/caps.src
TAB=$(printf '\t')

# 适配表里的 cpu-dir 行 → policy<TAB>peak<TAB>cpus
caps_ovr_rows(){
  [ -s "$CAPS_OVR" ] || return 1
  awk -v OFS="$TAB" '$1=="#ovr" && $2=="cpu-dir" { c=(NF>=5 ? $5 : ""); print $3, $4, c }' "$CAPS_OVR" 2>/dev/null
}
caps_source(){ cat "$CAPS_SRC" 2>/dev/null || echo none; }

# 扫描所有 policy 簇，按峰值降序落盘：policy<TAB>peak<TAB>cpus
# 自动探测拿不到至少两个簇时（有些机型 policy 目录不在常规路径、或只有一个 policy），
# 回落到 $BASE/override.conf 的适配表；两处都拿不到才算探测失败。
caps_scan(){
  local tmp="$CAPS_KV.tmp.$$" d m c n=0 add=0 src=auto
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
  if [ "$n" -lt 2 ] && [ -s "$CAPS_OVR" ]; then
    while IFS="$TAB" read -r _d _p _c; do
      [ -n "$_d" ] && [ -d "$_d" ] || continue
      case "$_p" in ''|*[!0-9]*) continue;; esac
      [ -n "$_c" ] || _c=$(cat "$_d/related_cpus" 2>/dev/null)
      [ -n "$_c" ] || _c=$(cat "$_d/affected_cpus" 2>/dev/null)
      printf '%s\t%s\t%s\n' "${_d##*/}" "$_p" "$_c" >> "$tmp"
      add=$((add+1))
    done <<EOF_OVR
$(caps_ovr_rows)
EOF_OVR
    [ "$add" -gt 0 ] && src=override
    n=$((n + add))
  fi
  if [ "$n" -lt 1 ]; then
    rm -f "$tmp"
    printf '%s\n' none > "$CAPS_SRC" 2>/dev/null
    return 1
  fi
  sort -t"$TAB" -k2,2nr "$tmp" > "$CAPS_KV.tmp2" 2>/dev/null && mv "$CAPS_KV.tmp2" "$CAPS_KV"
  rm -f "$tmp"
  printf '%s\n' "$src" > "$CAPS_SRC" 2>/dev/null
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

# ── 适配表落地 ─────────────────────────────────────────────────────────
# 模块内 adapt/<机型>.conf 用 #match brand=/model=/soc=/cores= 标注适用机型，
# 四种键都要命中才算命中；多个文件都命中时取 #match 条数最多的那份。
# 命中后把其中的 #ovr 行写进 $BASE/override.conf 当探测兜底，并在首行留来源标记。
# 已经有 override.conf 就不覆盖（保护用户/上次落地的那份）。
caps_adapt_apply(){ # adapt 目录
  local ad="${1:-${MODDIR:-.}/adapt}" f soc brand model cores nm ok best="" bestn=0 k v line
  [ -d "$ad" ] || return 1
  soc=$(getprop ro.soc.model 2>/dev/null); [ -n "$soc" ] || soc=$(getprop ro.board.platform 2>/dev/null)
  brand=$(getprop ro.product.brand 2>/dev/null)
  model=$(getprop ro.product.model 2>/dev/null); [ -n "$model" ] || model=$(getprop ro.product.marketname 2>/dev/null)
  cores=$(ls -d /sys/devices/system/cpu/cpu[0-9]* 2>/dev/null | wc -l)
  for f in "$ad"/*.conf; do
    [ -f "$f" ] || continue
    nm=$(grep -c '^#[[:space:]]*match' "$f" 2>/dev/null)
    case "$nm" in ''|0) continue;; esac
    ok=1
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      k=${line#*match}; k=${k%%=*}; v=${line#*=}
      k=$(printf '%s' "$k" | tr -d ' \t\r')
      v=$(printf '%s' "$v" | tr -d ' \t\r')
      case "$k" in
        brand) [ "$(printf '%s' "$brand" | tr 'A-Z' 'a-z')" = "$(printf '%s' "$v" | tr 'A-Z' 'a-z')" ] || ok=0;;
        model) [ "$(printf '%s' "$model" | tr 'A-Z' 'a-z')" = "$(printf '%s' "$v" | tr 'A-Z' 'a-z')" ] || ok=0;;
        soc)   case "$(printf '%s' "$soc" | tr 'A-Z' 'a-z')" in *"$(printf '%s' "$v" | tr 'A-Z' 'a-z')"*) ;; *) ok=0;; esac;;
        cores) [ "$cores" = "$v" ] || ok=0;;
      esac
      [ "$ok" = 1 ] || break
    done <<EOF_M
$(grep '^#[[:space:]]*match' "$f" 2>/dev/null)
EOF_M
    if [ "$ok" = 1 ] && [ "$nm" -gt "$bestn" ]; then best="$f"; bestn=$nm; fi
  done
  [ -n "$best" ] || return 1
  [ -s "$CAPS_OVR" ] && return 0
  {
    printf '#from adapt/%s\n' "${best##*/}"
    grep -E '^#ovr[[:space:]]+(cpu-dir|gpu-max|gpu-min|gpu-freqs)' "$best" 2>/dev/null
  } > "$CAPS_OVR" 2>/dev/null || return 1
  rm -f "$CAPS_KV" "$CAPS_SRC" 2>/dev/null
  return 0
}

# ── 导出适配包 ─────────────────────────────────────────────────────────
# 自动探测扑空的机器，用户只要导出这个 txt 发出来，作者把节点表写进下一个版本的 adapt/。
caps_pkg(){ # 输出目录
  local out="${1:-/storage/emulated/0/Download/Alone_panel}" nm d p
  mkdir -p "$out" 2>/dev/null || { echo "导出目录不可写（Download 未挂载）"; return 1; }
  nm="adapt-$(getprop ro.soc.model 2>/dev/null || echo soc)-$(getprop ro.product.model 2>/dev/null || echo dev)-$(date +%Y%m%d-%H%M%S).txt"
  {
    printf '# Alone_panel 适配包\n'
    printf 'time=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
    for p in ro.product.brand ro.product.manufacturer ro.product.model ro.product.marketname ro.soc.model ro.board.platform ro.product.device ro.build.version.release ro.mi.os.version.incremental; do
      printf '%s=%s\n' "$p" "$(getprop "$p" 2>/dev/null)"
    done
    printf 'cores=%s\n' "$(ls -d /sys/devices/system/cpu/cpu[0-9]* 2>/dev/null | wc -l)"
    printf 'kernel=%s\n' "$(uname -r 2>/dev/null)"
    caps_ready >/dev/null 2>&1
    printf '\n## 探测结果 src=%s\n' "$(caps_source)"
    [ -s "$CAPS_KV" ] && sed 's/^/  /' "$CAPS_KV" 2>/dev/null
    printf '\n## 各 policy 现状\n'
    for d in "$CAPS_ROOT"/policy*; do
      [ -d "$d" ] || continue
      printf '%s peak=%s cur=%s gov=%s cpus=%s\n' "${d##*/}" \
        "$(cat "$d/cpuinfo_max_freq" 2>/dev/null)" "$(cat "$d/scaling_max_freq" 2>/dev/null)" \
        "$(cat "$d/scaling_governor" 2>/dev/null)" "$(cat "$d/related_cpus" 2>/dev/null)"
      printf '  avail=%s\n' "$(cat "$d/scaling_available_frequencies" 2>/dev/null)"
    done
    printf '\n## 建议 #ovr 行（本机直接可用，粘进 override.conf 即可）\n'
    for d in "$CAPS_ROOT"/policy*; do
      [ -d "$d" ] || continue
      p=$(cat "$d/cpuinfo_max_freq" 2>/dev/null)
      case "$p" in ''|*[!0-9]*) continue;; esac
      printf '#ovr cpu-dir %s %s %s\n' "$d" "$p" "$(awk '{if(NF>1)printf "%s-%s",$1,$NF; else printf "%s",$1}' "$d/related_cpus" 2>/dev/null)"
    done
    printf '\n## 缺什么\n'
    if [ "$(caps_source)" = auto ]; then
      printf '自动探测正常，不需要适配\n'
    elif [ -s "$CAPS_OVR" ]; then
      printf '正在用适配表兜底（%s），如仍不完整请把上面的 #ovr 行补全\n' "$CAPS_OVR"
    else
      printf '自动探测拿到 0 个 policy，且没有适配表：请把本文件发回作者\n'
    fi
  } > "$out/$nm" 2>/dev/null || { echo "写文件失败（存储空间或权限）"; return 1; }
  [ -s "$out/$nm" ] || { echo "写文件失败（存储空间或权限）"; return 1; }
  echo "$out/$nm"
}

[ "${0##*/}" = "caps.sh" ] || return 0 2>/dev/null || exit 0
case "$1" in
  scan) caps_scan && cat "$CAPS_KV";;
  json) caps_json;;
  peak) caps_peak "$2";;
  dir)  caps_dir "$2";;
  pct)  caps_pct "$2" "$3";;
  adapt) caps_adapt_apply "$2";;
  pkg)   caps_pkg "$2";;
  src)   caps_source;;
  *)    caps_scan >/dev/null 2>&1; caps_json;;
esac
