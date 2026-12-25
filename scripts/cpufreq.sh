#!/system/bin/sh
# Alone_panel - custom CPU frequency limits (optional feature; panel page hidden by default)
# 只使用内核暴露的合法频率档位（available_frequencies），写入 scaling_min_freq/scaling_max_freq，
# 写入后立刻回读校验是否生效。
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
. "$MODDIR/scripts/util.sh"
load_conf
CF_BASE=/sys/devices/system/cpu
CF_RESULT=$BASE/cpufreq.last
CF_ON=${F_CPUFREQ:-0}
CF_SHOW=${CPUFREQ_SHOW:-0}
case "$CF_ON" in 0|1) ;; *) CF_ON=0;; esac
case "$CF_SHOW" in 0|1) ;; *) CF_SHOW=0;; esac

cf_policies(){
  local out="" d p t
  for d in "$CF_BASE"/cpufreq/policy*; do
    [ -d "$d" ] || continue
    p=${d##*policy}
    case "$p" in ''|*[!0-9]*) continue;; esac
    out="$out $p"
  done
  if [ -z "$out" ]; then
    for d in "$CF_BASE"/cpu*/cpufreq; do
      [ -d "$d" ] || continue
      t=$(readlink -f "$d" 2>/dev/null); t=${t##*/}; p=${t#policy}
      case "$p" in ''|*[!0-9]*) continue;; esac
      case " $out " in *" $p "*) ;; *) out="$out $p";; esac
    done
  fi
  printf '%s\n' $out | sort -n | tr '\n' ' ' | sed 's/ *$//'
}
cf_dir(){ # policy号 -> 目录
  local p="$1" d t
  d="$CF_BASE/cpufreq/policy$p"
  [ -d "$d" ] && { printf '%s' "$d"; return 0; }
  for d in "$CF_BASE"/cpu*/cpufreq; do
    [ -d "$d" ] || continue
    t=$(readlink -f "$d" 2>/dev/null); t=${t##*/}
    [ "$t" = "policy$p" ] && { printf '%s' "$d"; return 0; }
  done
  return 1
}
# 可用频率档位（升序，空格分隔）：优先 available_frequencies，其次 scaling_available_frequencies
cf_avail(){
  local d="$1" a
  a=$(cat "$d/available_frequencies" 2>/dev/null)
  [ -n "$a" ] || a=$(cat "$d/scaling_available_frequencies" 2>/dev/null)
  if [ -n "$a" ]; then
    printf '%s\n' $a | sort -n | uniq | tr '\n' ' ' | sed 's/ *$//'
  else
    printf '%s %s' "$(cat "$d/cpuinfo_min_freq" 2>/dev/null)" "$(cat "$d/cpuinfo_max_freq" 2>/dev/null)"
  fi
}
cf_hwmin(){ printf '%s' "$(cat "$1/cpuinfo_min_freq" 2>/dev/null)"; }
cf_hwmax(){ printf '%s' "$(cat "$1/cpuinfo_max_freq" 2>/dev/null)"; }
cf_cpus(){ # 输出 "0 1 2 3 4 5"
  local c
  c=$(cat "$1/related_cpus" 2>/dev/null)
  [ -n "$c" ] || c=$(cat "$1/affected_cpus" 2>/dev/null)
  printf '%s' "$c"
}
cf_cpus_short(){ # 0 1 2 3 4 5 -> 0-5
  printf '%s' "$1" | awk '{if(NF==0){print "";exit} s=$1; p=$1; out=""; for(i=2;i<=NF;i++){if($i==p+1){p=$i; continue} out=out (out?",":"") (s==p?s:s"-"p); s=$i; p=$i} out=out (out?",":"") (s==p?s:s"-"p); print out}'
}
cf_cur_max(){ # 簇内各核当前频率的最大值(kHz)
  local d="$1" c v m=0 f
  for c in $(cf_cpus "$d"); do
    f="$CF_BASE/cpu$c/cpufreq/scaling_cur_freq"
    [ -r "$f" ] || continue
    v=""; read -r v < "$f" 2>/dev/null
    case "$v" in ''|*[!0-9]*) continue;; esac
    [ "$v" -gt "$m" ] && m=$v
  done
  printf '%s' "$m"
}
# 按最高频率升序排列的 policy 列表（区分小核/大核/超大核）
cf_ordered(){
  local p d f
  for p in $(cf_policies); do
    d=$(cf_dir "$p") || continue
    f=$(cf_hwmax "$d"); case "$f" in ''|*[!0-9]*) f=0;; esac
    printf '%s %s\n' "$f" "$p"
  done | sort -n | awk '{print $2}'
}
cf_label(){ # policy号：按簇数量与频率排名给名称
  local want="$1" n=0 i=0 p rank
  for p in $(cf_ordered); do n=$((n + 1)); done
  [ "$n" -gt 0 ] || { printf '集群'; return; }
  for p in $(cf_ordered); do
    i=$((i + 1))
    if [ "$p" = "$want" ]; then
      rank=$((n - i + 1)) # 1=最高频簇
      if [ "$n" = 1 ]; then printf '性能核'; return; fi
      if [ "$rank" = 1 ]; then printf '超大核'; return; fi
      if [ "$rank" = 2 ]; then printf '大核'; return; fi
      printf '小核'; return
    fi
  done
  printf '集群'
}
cf_cfg(){ # policy kind(MIN|MAX)
  local v
  eval "v=\${CPUFREQ_${1}_${2}:-}"
  printf '%s' "$v"
}
cf_in_list(){ case " $2 " in *" $1 "*) return 0;; *) return 1;; esac; }
cf_record(){ # ok(0|1) msg [state]
  local st="${3:-}"
  [ -n "$st" ] || { [ "$1" = 1 ] && st=ok || st=rolledback; }
  mkdir -p "$BASE"
  printf '%s\t%s\t%s\t%s\n' "$(date '+%m-%d %H:%M:%S')" "$1" "$st" "$2" > "$CF_RESULT"
  log "cpufreq[$st]: $2"
}
# 四态落盘：feature=cpufreq，走 apply.sh 的 ap_line（5 列 TAB，src 决定落哪个文件）
# 0 已确认 / 1 失败 / 2 跳过未改系统 / 3 已写入未确认；AP_ACC 按 1>3>0>2 聚合。
CF_ITEM_KEY='policy'
cf_log(){ # status(ok|skip|unsure|fail) code detail
  local st="$1" code="$2" det="$3"
  case "$st" in
    ok)     AP_OK=$(( ${AP_OK:-0} + 1 ));;
    skip)   AP_SKIP=$(( ${AP_SKIP:-0} + 1 ));;
    unsure) AP_UNSURE=$(( ${AP_UNSURE:-0} + 1 ));;
    fail)   AP_FAIL=$(( ${AP_FAIL:-0} + 1 ));;
  esac
  if command -v ap_line >/dev/null 2>&1; then
    ap_line "$st" cpufreq "${CF_ITEM_KEY:-policy}" "$det"
  fi
  if command -v ap_acc >/dev/null 2>&1; then ap_acc "$code"; else AP_ACC="$code"; fi
  return 0
}
# 节点状态：unset 未设置 / ok 写入成功 / preempt 写入成功但被性能锁(perflock)抢占回滚 /
# rolledback 被回滚(写入命令失败) / noperm 无权限 / missing 节点不存在
cf_state(){
  local p="$1" d wmin wmax cmin cmax
  d=$(cf_dir "$p") || { echo missing; return; }
  [ -e "$d/scaling_min_freq" ] || [ -e "$d/scaling_max_freq" ] || { echo missing; return; }
  wmin=$(cf_cfg "$p" MIN); wmax=$(cf_cfg "$p" MAX)
  [ -n "$wmin$wmax" ] || { echo unset; return; }
  cmin=""; [ -r "$d/scaling_min_freq" ] && read -r cmin < "$d/scaling_min_freq" 2>/dev/null
  cmax=""; [ -r "$d/scaling_max_freq" ] && read -r cmax < "$d/scaling_max_freq" 2>/dev/null
  if { [ -n "$wmin" ] && [ "$cmin" != "$wmin" ]; } || { [ -n "$wmax" ] && [ "$cmax" != "$wmax" ]; }; then
    if [ ! -w "$d/scaling_max_freq" ] || [ ! -w "$d/scaling_min_freq" ]; then echo noperm; else echo preempt; fi
    return
  fi
  echo ok
}
cf_valid_bound(){ # p kind val  -> 0 合法；否则输出原因并返回 1
  local p="$1" kind="$2" val="$3" d avail other
  case "$val" in ''|*[!0-9]*) echo "频率必须是数字(kHz)"; return 1;; esac
  d=$(cf_dir "$p") || { echo "policy$p 不存在"; return 1; }
  avail=$(cf_avail "$d")
  if ! cf_in_list "$val" "$avail"; then
    echo "policy$p 不支持该频率：$val kHz 不在内核可用档位中（不做超频）"; return 1
  fi
  if [ "$kind" = MIN ]; then
    other=$(cf_cfg "$p" MAX); [ -n "$other" ] || other=$(cf_hwmax "$d")
    case "$other" in ''|*[!0-9]*) other=$(cf_hwmax "$d");; esac
    [ "$val" -le "$other" ] || { echo "min($val) 不能大于 max($other)"; return 1; }
  else
    other=$(cf_cfg "$p" MIN); [ -n "$other" ] || other=$(cf_hwmin "$d")
    case "$other" in ''|*[!0-9]*) other=$(cf_hwmin "$d");; esac
    [ "$val" -ge "$other" ] || { echo "max($val) 不能小于 min($other)"; return 1; }
  fi
  return 0
}
cf_apply_one(){ # p -> 0 已确认 / 1 写入失败 / 2 跳过未改系统 / 3 已写入未确认
  local p="$1" d want_min want_max cmin cmax rmin rmax ok try out="" wrfail=0
  CF_ITEM_KEY="policy$p"
  d=$(cf_dir "$p") || {
    cf_record 0 "policy$p: 节点不存在" missing
    cf_log skip 2 "policy$p: 本机无该节点，未修改系统"
    echo "policy$p: 节点不存在" >&2; return 2; }
  [ -e "$d/scaling_min_freq" ] || [ -e "$d/scaling_max_freq" ] || {
    cf_record 0 "policy$p: 节点不存在" missing
    cf_log skip 2 "policy$p: 本机无该节点，未修改系统"
    echo "policy$p: 节点不存在" >&2; return 2; }
  want_min=$(cf_cfg "$p" MIN); want_max=$(cf_cfg "$p" MAX)
  if [ -z "$want_min" ] && [ -z "$want_max" ]; then
    cf_record 1 "policy$p: 未设置自定义频率（保持内核默认）" unset
    cf_log skip 2 "policy$p: 未设置自定义频率，未修改系统"
    echo "policy$p: 未设置，跳过"
    return 2
  fi
  if [ -n "$want_min" ]; then
    out=$(cf_valid_bound "$p" MIN "$want_min") || {
      cf_record 0 "policy$p: $out" invalid
      cf_log skip 2 "policy$p: $out（参数无效，未修改系统）"
      echo "policy$p: $out" >&2; return 2; }
  fi
  if [ -n "$want_max" ]; then
    out=$(cf_valid_bound "$p" MAX "$want_max") || {
      cf_record 0 "policy$p: $out" invalid
      cf_log skip 2 "policy$p: $out（参数无效，未修改系统）"
      echo "policy$p: $out" >&2; return 2; }
  fi
  if [ -n "$want_min" ] && [ -n "$want_max" ] && [ "$want_min" -gt "$want_max" ]; then
    cf_record 0 "policy$p: min($want_min) > max($want_max)，已拒绝" invalid
    cf_log skip 2 "policy$p: min($want_min) > max($want_max)，参数无效，未修改系统"
    echo "policy$p: min > max，已拒绝" >&2
    return 2
  fi
  if [ ! -w "$d/scaling_min_freq" ] || [ ! -w "$d/scaling_max_freq" ]; then
    cf_record 0 "policy$p: 无写入权限（/sys 节点不可写）" noperm
    cf_log skip 2 "policy$p: /sys 节点不可写，未修改系统"
    echo "policy$p: 无权限写入 $d/scaling_*_freq" >&2
    return 2
  fi
  cmin=$(cat "$d/scaling_min_freq" 2>/dev/null); cmax=$(cat "$d/scaling_max_freq" 2>/dev/null)
  case "$cmin" in ''|*[!0-9]*) cmin=0;; esac
  case "$cmax" in ''|*[!0-9]*) cmax=0;; esac
  snap_add cpufreq sysfs "$d/scaling_min_freq" "$cmin"
  snap_add cpufreq sysfs "$d/scaling_max_freq" "$cmax"
  ok=0; wrfail=0
  for try in 1 2; do
    # 写入顺序要避开 min>max 的非法中间态
    if [ -n "$want_max" ] && [ -n "$want_min" ]; then
      cur_min=$(cat "$d/scaling_min_freq" 2>/dev/null)
      if [ "$want_max" -lt "$cur_min" ] 2>/dev/null; then
        echo "$want_min" > "$d/scaling_min_freq" 2>/dev/null || wrfail=1
        echo "$want_max" > "$d/scaling_max_freq" 2>/dev/null || wrfail=1
      else
        echo "$want_max" > "$d/scaling_max_freq" 2>/dev/null || wrfail=1
        echo "$want_min" > "$d/scaling_min_freq" 2>/dev/null || wrfail=1
      fi
    elif [ -n "$want_max" ]; then
      echo "$want_max" > "$d/scaling_max_freq" 2>/dev/null || wrfail=1
    else
      echo "$want_min" > "$d/scaling_min_freq" 2>/dev/null || wrfail=1
    fi
    sleep 0.1
    rmin=$(cat "$d/scaling_min_freq" 2>/dev/null); rmax=$(cat "$d/scaling_max_freq" 2>/dev/null)
    ok=1
    if [ -n "$want_min" ] && [ "$rmin" != "$want_min" ]; then ok=0; fi
    if [ -n "$want_max" ] && [ "$rmax" != "$want_max" ]; then ok=0; fi
    [ "$ok" = 1 ] && break
    sleep 0.2
  done
  if [ "$ok" = 1 ]; then
    cf_record 1 "policy$p 写入成功 ✓ 回读 min=${rmin} max=${rmax}" ok
    cf_log ok 0 "policy$p 写入成功，回读 min=${rmin} max=${rmax}"
    echo "policy$p: 生效，回读 min=$rmin max=$rmax"
    return 0
  fi
  if [ "$wrfail" = 1 ]; then
    cf_record 0 "policy$p 被回滚：写入失败，回读 min=$rmin max=$rmax（温控/厂商策略限制）" rolledback
    cf_log fail 1 "policy$p 写入命令返回失败，回读 min=$rmin max=$rmax"
    echo "policy$p: 被回滚（写入失败），回读 min=$rmin max=$rmax" >&2
    return 1
  fi
  # 写入命令返回 0 但回读不等：已写入未确认（典型 perflock 抢占），不是失败
  cf_record 0 "policy$p 写入成功但被性能锁抢占回滚：期望 min=${want_min:-保持} max=${want_max:-保持}，回读 min=$rmin max=$rmax" preempt
  cf_log unsure 3 "policy$p 已写入，但回读 min=$rmin max=$rmax ≠ 期望 min=${want_min:-保持} max=${want_max:-保持}"
  echo "policy$p: 写入成功但被性能锁抢占回滚，回读 min=$rmin max=$rmax" >&2
  return 3
}
# 四态聚合：1 最重，其次 3，再次 0，全部 2 才是 2
cf_apply(){
  local p rc=2 any=0 one
  if [ "$CF_ON" != 1 ]; then
    cf_record 1 "未启用自定义 CPU 频率（F_CPUFREQ=0），未改系统" unset
    cf_log skip 2 "未启用（F_CPUFREQ=0），未修改系统"
    echo "未启用自定义 CPU 频率（F_CPUFREQ=0），跳过"
    return 2
  fi
  for p in $(cf_policies); do
    any=1
    cf_apply_one "$p"; one=$?
    case "$one" in
      1) rc=1;;
      3) [ "$rc" = 1 ] || rc=3;;
      0) [ "$rc" = 1 ] || [ "$rc" = 3 ] || rc=0;;
    esac
  done
  if [ "$any" = 0 ]; then
    cf_record 0 "未发现 CPU 调频节点" missing
    cf_log skip 2 "本机未发现 CPU 调频节点，未修改系统"
    echo "未发现 CPU 调频节点"
    return 2
  fi
  return "$rc"
}
cf_verify(){
  local p d cmin cmax ok rc=0
  for p in $(cf_policies); do
    d=$(cf_dir "$p") || continue
    want_min=$(cf_cfg "$p" MIN); want_max=$(cf_cfg "$p" MAX)
    [ -n "$want_min$want_max" ] || continue
    cmin=$(cat "$d/scaling_min_freq" 2>/dev/null); cmax=$(cat "$d/scaling_max_freq" 2>/dev/null)
    ok=1
    [ -n "$want_min" ] && [ "$cmin" != "$want_min" ] && ok=0
    [ -n "$want_max" ] && [ "$cmax" != "$want_max" ] && ok=0
    if [ "$ok" = 1 ]; then
      echo "policy$p: 生效 min=$cmin max=$cmax"
    else
      echo "policy$p: 未生效（写入成功但被性能锁抢占回滚）期望 min=${want_min:-保持}/max=${want_max:-保持} 实际 min=$cmin/max=$cmax"
      rc=3
    fi
  done
  # 校验不写系统：不符只能算「未确认」3，不能算写入失败 1
  [ "$rc" = 0 ] || cf_record 0 "校验未通过：写入成功但被性能锁抢占回滚（设置与系统回读不一致）" preempt
  return $rc
}
cf_set_bound(){ # p kind val (保存到配置；已启用则同时应用并校验)
  local p="$1" kind="$2" val="$3" out
  case "$kind" in MIN|MAX) ;; *) echo "bad kind"; return 2;; esac
  out=$(cf_valid_bound "$p" "$kind" "$val") || { echo "$out" >&2; return 2; }
  conf_set "CPUFREQ_${p}_${kind}" "$val"
  load_conf
  if [ "$CF_ON" = 1 ]; then
    cf_apply_one "$p"; return $?
  fi
  echo "已保存（F_CPUFREQ=0 未启用，启用后生效）"
  return 0
}
cf_applyset(){ # p min|- max|-
  local p="$1" mn="$2" mx="$3" d out
  d=$(cf_dir "$p") || { echo "policy$p 不存在" >&2; return 2; }
  [ "$mn" = "-" ] && mn=""
  [ "$mx" = "-" ] && mx=""
  if [ -n "$mn" ]; then
    out=$(cf_valid_bound "$p" MIN "$mn") || { echo "$out" >&2; return 2; }
  fi
  if [ -n "$mx" ]; then
    out=$(cf_valid_bound "$p" MAX "$mx") || { echo "$out" >&2; return 2; }
  fi
  if [ -n "$mn" ] && [ -n "$mx" ] && [ "$mn" -gt "$mx" ]; then
    echo "min($mn) 不能大于 max($mx)" >&2; return 2
  fi
  conf_set "CPUFREQ_${p}_MIN" "$mn"
  conf_set "CPUFREQ_${p}_MAX" "$mx"
  load_conf
  if [ "$CF_ON" = 1 ]; then
    cf_apply_one "$p"; return $?
  fi
  echo "已保存（F_CPUFREQ=0 未启用，启用后生效）"
  return 0
}
cf_live_json(){
  local p d out="" first=1 v
  for p in $(cf_policies); do
    d=$(cf_dir "$p") || continue
    v=$(cf_cur_max "$d")
    [ $first = 1 ] || out="$out,"
    first=0
    out="$out\"$p\":\"$v\""
  done
  printf '{%s}' "$out"
}
cf_last_json(){
  local t ok st msg
  if [ -f "$CF_RESULT" ]; then
    IFS="$TAB" read -r t ok st msg < "$CF_RESULT"
  fi
  [ -n "$t" ] || t=""
  case "$ok" in 0|1) ;; *) ok=1;; esac
  [ -n "$st" ] || { [ "$ok" = 1 ] && st=ok || st=rolledback; }
  printf '{"t":"%s","ok":%s,"state":"%s","msg":"%s"}' "$t" "$ok" "$st" "$(json_escape "$msg")"
}
cf_json(){
  local p d out="" first=1 avail a i n c ok cmin cmax cmin_cfg cmax_cfg lbl cst
  local ordered total=0 idx=0
  ordered=$(cf_ordered)
  for p in $ordered; do total=$((total + 1)); done
  for p in $ordered; do
    d=$(cf_dir "$p") || continue
    idx=$((idx + 1))
    lbl=$(cf_label "$p")
    avail=$(cf_avail "$d")
    a=""
    local ffirst=1
    for f in $avail; do
      [ $ffirst = 1 ] || a="$a,"
      ffirst=0; a="$a$f"
    done
    cmin=$(cat "$d/scaling_min_freq" 2>/dev/null); cmax=$(cat "$d/scaling_max_freq" 2>/dev/null)
    cmin_cfg=$(cf_cfg "$p" MIN); cmax_cfg=$(cf_cfg "$p" MAX)
    ok=1
    [ -n "$cmin_cfg" ] && [ "$cmin_cfg" != "$cmin" ] && ok=0
    [ -n "$cmax_cfg" ] && [ "$cmax_cfg" != "$cmax" ] && ok=0
    [ -n "$cmin_cfg$cmax_cfg" ] || ok=""
    cst=$(cf_state "$p")
    case "$cst" in ok) ok=1;; unset) ok="";; *) ok=0;; esac
    c=$(cf_cpus "$d")
    nn=$(echo $c | wc -w | tr -d ' ')
    [ $first = 1 ] || out="$out,"
    first=0
    out="$out{\"p\":\"$p\",\"label\":\"$lbl\",\"cpus\":\"$(cf_cpus_short "$c")\",\"n\":$nn,\"avail\":[$a],\"hw_min\":\"$(cf_hwmin "$d")\",\"hw_max\":\"$(cf_hwmax "$d")\",\"cur_min\":\"$cmin\",\"cur_max\":\"$cmax\",\"cfg_min\":\"$cmin_cfg\",\"cfg_max\":\"$cmax_cfg\",\"ok\":$( [ -z "$ok" ] && echo null || echo "$ok" ),\"state\":\"$cst\"}"
  done
  printf '{"show":%s,"enabled":%s,"clusters":[%s],"last":%s,"alertLimit":%s}' "$CF_SHOW" "$CF_ON" "$out" "$(cf_last_json)" "${TEMP_ALERT:-80}"
}
cf_list(){
  local p d
  for p in $(cf_ordered); do
    d=$(cf_dir "$p") || continue
    echo "policy$p [$(cf_label "$p")] cpus=$(cf_cpus_short "$(cf_cpus "$d")") hw=$(cf_hwmin "$d")-$(cf_hwmax "$d") avail=$(cf_avail "$d")"
  done
}
case "${0##*/}" in
  cpufreq.sh)
    # 只有作为命令执行时才加载 apply.sh：ap_line/ap_acc 需要它，
    # 而 cpupage/cpulock 只是 source 本文件，加载会让 500ms 轮询多解析 31KB
    [ -f "$MODDIR/scripts/apply.sh" ] && . "$MODDIR/scripts/apply.sh"
    sub="${1:-list}"; shift 2>/dev/null
    case "$sub" in
      list) cf_list;;
      live) cf_live_json; echo;;
      json) cf_json; echo;;
      apply)
        if [ -n "${1:-}" ]; then cf_apply_one "$1"; else cf_apply; fi;;
      verify) cf_verify;;
      set) cf_set_bound "${1:-}" "${2:-}" "${3:-}";;
      applyset) cf_applyset "${1:-}" "${2:--}" "${3:--}";;
      reset)
        sh "$MODDIR/scripts/cpulock.sh" stop >/dev/null 2>&1
        conf_set F_CPULOCK 0 2>/dev/null
        . "$MODDIR/scripts/restore.sh"; restore_feature cpufreq; echo "已还原 CPU 频率设置并停止持续重写锁定";;
      *) echo "unknown sub" >&2; exit 2;;
    esac
    exit $?;;
esac
return 0 2>/dev/null || true
