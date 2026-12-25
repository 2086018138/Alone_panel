#!/system/bin/sh
# Alone_panel - 持续重写锁定：后台每 300ms 比对设定频率，被回滚就重新写入
# 激进抢占模式（F_CPULOCK_AGGR=1）：间隔降到 150ms + 写入重试 3 次（默认关，保持 300ms / 1 次）
# 仅临时对抗 perflock；耗电增加，温控触发依然可能失效；原版澎湃 OS 小米旗舰 perflock 优先级高于
# 直接改 scaling_min/max_freq，持续重写只能短暂抢到窗口，很难稳定锁住。
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
. "$MODDIR/scripts/util.sh"
load_conf
. "$MODDIR/scripts/cpufreq.sh"
CPL_PID=$BASE/cpulock.pid
CPL_STATE=$BASE/cpulock.state
CPL_BB=/data/adb/ksu/bin/busybox

cpl_pid_ok(){ # pid -> 是我们的 cpulock 进程?
  case "$1" in ''|*[!0-9]*|0|1) return 1;; esac
  [ -r "/proc/$1/stat" ] || return 1
  [ "$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null)" != Z ] || return 1
  tr '\000' '\n' < "/proc/$1/cmdline" 2>/dev/null | grep -q 'cpulock.sh'
}
cpl_alive(){
  cpl_pid_ok "$(cat "$CPL_PID" 2>/dev/null)"
}
cpl_state_write(){ # writes rollbacks msg
  mkdir -p "$BASE"
  printf '%s\t%s\t%s\t%s\n' "${1:-0}" "${2:-0}" "$(date '+%m-%d %H:%M:%S')" "${3:-}" > "$CPL_STATE" 2>/dev/null
}
cpl_interval(){ # 当前轮询间隔(ms)：激进 150 / 默认 300
  if [ "${F_CPULOCK_AGGR:-0}" = 1 ]; then printf '150'; else printf '300'; fi
}
cpl_json(){
  local run=0 pid="" w=0 r=0 t="" msg="" aggr=0 iv=300
  if cpl_alive; then run=1; pid=$(cat "$CPL_PID" 2>/dev/null); fi
  if [ -f "$CPL_STATE" ]; then
    IFS="$TAB" read -r w r t msg < "$CPL_STATE"
  fi
  case "$w" in ''|*[!0-9]*) w=0;; esac
  case "$r" in ''|*[!0-9]*) r=0;; esac
  [ "${F_CPULOCK_AGGR:-0}" = 1 ] && aggr=1
  iv=$(cpl_interval)
  printf '{"running":%s,"pid":"%s","writes":%s,"rollbacks":%s,"last":"%s","msg":"%s","aggr":%s,"interval":%s}' \
    "$run" "$pid" "$w" "$r" "$(json_escape "$t")" "$(json_escape "$msg")" "$aggr" "$iv"
}
# 写单个簇（避开 min>max 非法中间态）；返回 0=已写入并校验通过，1=无需写，
# 2=写入成功但被 perflock 抢占回滚，3=不可写/节点缺失
# 可选第 4 参：本轮写入重试次数（激进抢占模式用 3，默认 1）
cpl_apply_policy(){
  local p="$1" wmin="$2" wmax="$3" rt="${4:-1}" try=0 d cmin cmax rmin rmax need=0 wrfail=0
  case "$rt" in ''|*[!0-9]*|0) rt=1;; esac
  d=$(cf_dir "$p") || return 3
  cmin=""; [ -r "$d/scaling_min_freq" ] && read -r cmin < "$d/scaling_min_freq" 2>/dev/null
  cmax=""; [ -r "$d/scaling_max_freq" ] && read -r cmax < "$d/scaling_max_freq" 2>/dev/null
  [ -n "$wmin" ] && [ "$cmin" != "$wmin" ] && need=1
  [ -n "$wmax" ] && [ "$cmax" != "$wmax" ] && need=1
  [ "$need" = 1 ] || return 1
  [ -w "$d/scaling_max_freq" ] || return 3
  while [ "$try" -lt "$rt" ]; do
    try=$((try + 1))
    cmin=""; [ -r "$d/scaling_min_freq" ] && read -r cmin < "$d/scaling_min_freq" 2>/dev/null
    wrfail=0
    if [ -n "$wmin" ] && [ -n "$wmax" ]; then
      if [ -n "$cmin" ] && [ "$wmax" -lt "$cmin" ] 2>/dev/null; then
        echo "$wmin" > "$d/scaling_min_freq" 2>/dev/null || wrfail=1
        echo "$wmax" > "$d/scaling_max_freq" 2>/dev/null || wrfail=1
      else
        echo "$wmax" > "$d/scaling_max_freq" 2>/dev/null || wrfail=1
        echo "$wmin" > "$d/scaling_min_freq" 2>/dev/null || wrfail=1
      fi
    elif [ -n "$wmax" ]; then
      echo "$wmax" > "$d/scaling_max_freq" 2>/dev/null || wrfail=1
    else
      echo "$wmin" > "$d/scaling_min_freq" 2>/dev/null || wrfail=1
    fi
    rmin=""; read -r rmin < "$d/scaling_min_freq" 2>/dev/null
    rmax=""; read -r rmax < "$d/scaling_max_freq" 2>/dev/null
    if ! { [ -n "$wmin" ] && [ "$rmin" != "$wmin" ]; } && ! { [ -n "$wmax" ] && [ "$rmax" != "$wmax" ]; }; then
      return 0
    fi
    [ "$try" -lt "$rt" ] && sleep 0.05
  done
  [ "$wrfail" = 1 ] && return 3
  return 2
}
cpl_loop(){
  local p wmin wmax rc writes=0 rolls=0 iv=0.3 rt=1
  # 单实例
  if [ -x "$CPL_BB" ]; then
    exec 9>"$BASE/cpulock.lock"
    "$CPL_BB" flock -n 9 || exit 0
  fi
  if cpl_alive && [ "$(cat "$CPL_PID" 2>/dev/null)" != "$$" ]; then exit 0; fi
  umask 077
  echo $$ > "$CPL_PID"
  trap 'rm -f "$CPL_PID"; exit 0' 0
  trap 'exit 143' TERM
  trap 'exit 130' INT
  trap '' HUP
  log "cpulock: started pid=$$ interval=300ms (aggr=${F_CPULOCK_AGGR:-0})"
  while :; do
    load_conf
    if [ "${F_CPULOCK:-0}" != 1 ]; then
      # 用户关闭：残余配置也停止重写（进程退出，避免空转耗电）
      break
    fi
    # 激进抢占模式：150ms 间隔 + 每轮写入重试 3 次；默认保持 300ms / 1 次
    if [ "${F_CPULOCK_AGGR:-0}" = 1 ]; then iv=0.15; rt=3; else iv=0.3; rt=1; fi
    for p in $(cf_policies); do
      wmin=$(cf_cfg "$p" MIN); wmax=$(cf_cfg "$p" MAX)
      [ -n "$wmin$wmax" ] || continue
      cpl_apply_policy "$p" "$wmin" "$wmax" "$rt"
      rc=$?
      if [ "$rc" = 0 ]; then
        writes=$((writes + 1))
        cpl_state_write "$writes" "$rolls" "policy$p 已重新写入"
      elif [ "$rc" = 2 ]; then
        rolls=$((rolls + 1))
        cpl_state_write "$writes" "$rolls" "policy$p 写入成功但被性能锁抢占回滚"
      fi
    done
    sleep "$iv"
  done
  log "cpulock: exit pid=$$"
  exit 0
}
if [ "${0##*/}" = "cpulock.sh" ]; then
  sub="${1:-status}"; shift 2>/dev/null
  case "$sub" in
    start)
      if cpl_alive; then echo "already running"; exit 0; fi
      if [ -x "$CPL_BB" ]; then
        "$CPL_BB" setsid "$CPL_BB" ash "$0" run </dev/null >/dev/null 2>>"$BASE/cpulock.log" &
      else
        setsid /system/bin/sh "$0" run </dev/null >/dev/null 2>>"$BASE/cpulock.log" &
      fi
      i=0
      while [ "$i" -lt 10 ]; do sleep 0.3; if cpl_alive; then echo started; exit 0; fi; i=$((i + 1)); done
      echo "启动持续重写锁定失败" >&2; exit 1;;
    stop)
      p=$(cat "$CPL_PID" 2>/dev/null)
      if cpl_pid_ok "$p"; then kill "$p" 2>/dev/null; sleep 0.3; fi
      if cpl_pid_ok "$p"; then kill -9 "$p" 2>/dev/null; fi
      rm -f "$CPL_PID"
      log "cpulock: stop requested pid=$p"
      echo stopped;;
    run) cpl_loop;;
    status)
      if cpl_alive; then echo running; else echo stopped; fi;;
    json) cpl_json; echo;;
    *) echo "unknown sub" >&2; exit 2;;
  esac
  exit $?
fi
return 0 2>/dev/null || true
