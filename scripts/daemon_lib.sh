#!/system/bin/sh
# Shared lifecycle checks. No settings/sysfs writes in this file.

daemon_pid_valid(){ # pid -> 0=确为本模块守护进程（/proc 事实，不看 pid 文件内容本身）
  proc_alive "${1:-}" "$MODDIR/scripts/daemon.sh"
}
daemon_alive(){
  local dp ds
  dp=$(cat "$PIDF" 2>/dev/null)
  ds=$(cat "$BASE/daemon.start" 2>/dev/null)
  # daemon.start 存在时一并校验启动时间戳（第 22 字段），防止 pid 被系统复用后误判为存活
  proc_alive "$dp" "$MODDIR/scripts/daemon.sh" "$ds"
}
daemon_age(){
  local dh dn
  dh=$(cat "$BASE/daemon.heartbeat" 2>/dev/null)
  case "$dh" in ''|*[!0-9]*) echo -1; return;; esac
  dn=$(date +%s)
  echo $((dn - dh))
}
daemon_state(){ # running|stale|stopped|unknown  —— pid 文件只在 /proc 无法确认时作分级线索
  case "$(pidfile_state "$PIDF")" in
    running) if daemon_alive; then echo running; else echo stale; fi;;
    stale) echo stale;;
    unknown) echo unknown;;
    *) echo stopped;;
  esac
}
# Watchdog (self-heal) process identity. Command line must be our own script.
watchdog_pid_valid(){
  proc_alive "${1:-}" "$MODDIR/scripts/watchdog.sh"
}
watchdog_alive(){
  watchdog_pid_valid "$(cat "$WPIDF" 2>/dev/null)"
}
watchdog_state(){
  case "$(pidfile_state "$WPIDF")" in
    running) if watchdog_alive; then echo running; else echo stale; fi;;
    stale) echo stale;;
    unknown) echo unknown;;
    *) echo stopped;;
  esac
}
daemon_json(){
  local dp dr da wr wp dst wst ds
  dp=''; dr=0; wp=''; wr=0; ds=''
  if daemon_alive; then dp=$(cat "$PIDF" 2>/dev/null); dr=1; fi
  da=$(daemon_age)
  if watchdog_alive; then wr=1; wp=$(cat "$WPIDF" 2>/dev/null); fi
  dst=$(daemon_state); wst=$(watchdog_state)
  ds=$(cat "$BASE/daemon.start" 2>/dev/null)
  # state: running / stale（pid 文件在但进程已不在或已被复用）/ stopped / unknown
  printf '{"running":%s,"pid":"%s","heartbeatAge":%s,"watchdog":%s,"watchdogPid":"%s","state":"%s","started":"%s","watchdogState":"%s"}' \
    "$dr" "$dp" "$da" "$wr" "$wp" "$dst" "$ds" "$wst"
}
# Move this service (and future children) out of the invoking app's cgroup.
# setsid alone changes the session; it does not change Android app cgroups.
daemon_detach_groups(){
  local dg dt="${1:-daemon}"
  # 走统一实现：只挪到 system-background / memcg 根，不写多模块共用的 cgroup.procs
  if command -v cg_escape_pid >/dev/null 2>&1; then
    cg_escape_pid "$$" >/dev/null 2>&1
  else
    for dg in /dev/cpuset/system-background/cgroup.procs /dev/cpuctl/system-background/cgroup.procs /dev/memcg/cgroup.procs; do
      [ ! -w "$dg" ] || { printf '%s\n' "$$" > "$dg"; } 2>/dev/null
    done
  fi
  log "$dt cgroup: $(tr '\n' ' ' < /proc/$$/cgroup)"
}
daemon_lock_busy(){
  [ -x /data/adb/ksu/bin/busybox ] || return 1
  /data/adb/ksu/bin/busybox flock -n "$BASE/daemon.lock" true 2>/dev/null && return 1
  return 0
}
daemon_launch(){
  local dl_i
  if daemon_alive; then echo 'already running'; return 0; fi
  # 锁仍被占用说明已有守护存活（可能只是 pid 文件被外部清理）：
  # 绝不能删它的状态文件，等它自愈补写 pid 后再确认。
  if daemon_lock_busy; then
    dl_i=0
    while [ "$dl_i" -lt 4 ]; do
      sleep 1
      if daemon_alive; then echo 'already running'; return 0; fi
      dl_i=$((dl_i + 1))
    done
    if daemon_lock_busy; then echo 'already running (lock held)'; return 0; fi
  fi
  mkdir -p "$BASE"
  rm -f "$PIDF" "$BASE/daemon.start" "$BASE/daemon.heartbeat" "$BASE/daemon.userstop"
  # Ignore HUP before exec; keep stderr for post-mortem analysis.
  # 7>&- 8>&- 9>&-：常驻进程绝不能继承调用方持有的锁 fd。调用方可能正持着
  # 操作锁（boot-apply / 一键还原执行体）——继承会让那把 flock 一直被占，
  # 之后所有写操作都会误报 busy，只能重启守护才能解开。
  if [ -x /data/adb/ksu/bin/busybox ]; then
    /data/adb/ksu/bin/busybox setsid /data/adb/ksu/bin/busybox ash -c 'trap "" HUP; exec /data/adb/ksu/bin/busybox ash "$1"' alone-daemon "$MODDIR/scripts/daemon.sh" 7>&- 8>&- 9>&- </dev/null >>"$BASE/daemon.stderr.log" 2>&1 &
  else
    setsid /system/bin/sh -c 'trap "" HUP; exec /system/bin/sh "$1"' alone-daemon "$MODDIR/scripts/daemon.sh" 7>&- 8>&- 9>&- </dev/null >>"$BASE/daemon.stderr.log" 2>&1 &
  fi
  dl_i=0
  while [ "$dl_i" -lt 10 ]; do
    sleep 1
    if daemon_alive && [ -s "$BASE/daemon.heartbeat" ]; then echo started; return 0; fi
    # 进程已经在了、心跳还没落地：再多给它一轮，别急着报失败
    if [ "$dl_i" -ge 6 ] && daemon_alive; then echo started; return 0; fi
    dl_i=$((dl_i + 1))
  done
  log 'daemon start failed; see daemon.stderr.log'
  echo 'daemon start failed' >&2
  return 1
}
daemon_lock_holders(){ # 列出把 daemon.lock 打开在 fd 9 上的进程（不含自己）
  local _p _t
  for _p in /proc/[0-9]*; do
    _p=${_p#/proc/}
    [ "$_p" = "$$" ] && continue
    [ "$_p" = "1" ] && continue
    _t=$(readlink "/proc/$_p/fd/9" 2>/dev/null) || continue
    case "$_t" in "$BASE/daemon.lock"|"$BASE/daemon.lock (deleted)") printf '%s\n' "$_p";; esac
  done
}
daemon_lock_purge(){ # 0=已清空 1=仍被占用
  local _p _i=0
  for _p in $(daemon_lock_holders); do kill -TERM "$_p" 2>/dev/null; done
  while [ "$_i" -lt 8 ]; do
    /data/adb/ksu/bin/busybox flock -n "$BASE/daemon.lock" true >/dev/null 2>&1 && return 0
    [ -x /data/adb/ksu/bin/busybox ] || return 0
    for _p in $(daemon_lock_holders); do kill -9 "$_p" 2>/dev/null; done
    sleep 0.4; _i=$((_i + 1))
  done
  return 1
}
daemon_halt(){ # [wait_s] [force]  force=1 表示用户主动重启：超时允许强杀
  local dh_p dh_i dh_wait dh_force
  dh_wait="${1:-15}"; dh_force="${2:-0}"
  case "$dh_wait" in ''|*[!0-9]*|0) dh_wait=15;; esac
  dh_p=$(cat "$PIDF" 2>/dev/null)
  if daemon_alive; then
    log "daemon stop requested pid=$dh_p force=$dh_force"
    kill "$dh_p" 2>/dev/null || return 1
    dh_i=0
    while daemon_pid_valid "$dh_p" && [ "$dh_i" -lt "$dh_wait" ]; do sleep 1; dh_i=$((dh_i + 1)); done
    if daemon_pid_valid "$dh_p" && [ "$dh_force" = 1 ]; then
      log "daemon stop forced kill pid=$dh_p"
      kill -9 "$dh_p" 2>/dev/null; sleep 1
    fi
    if daemon_pid_valid "$dh_p"; then
      log "daemon stop timed out pid=$dh_p; no forced kill"
      echo 'daemon stop timeout' >&2
      return 1
    fi
  fi
  # Never signal a PID reused by an unrelated process.
  rm -f "$PIDF" "$BASE/daemon.start" "$BASE/daemon.heartbeat"
  # Intentional stop: watchdog must not immediately bring the daemon back.
  : > "$BASE/daemon.userstop"
  echo stopped
}
watchdog_launch(){
  local wl_i
  if watchdog_alive; then echo 'already running'; return 0; fi
  mkdir -p "$BASE"
  rm -f "$WPIDF"
  if [ -x /data/adb/ksu/bin/busybox ]; then
    /data/adb/ksu/bin/busybox setsid /data/adb/ksu/bin/busybox ash -c 'trap "" HUP; exec /data/adb/ksu/bin/busybox ash "$1"' alone-watchdog "$MODDIR/scripts/watchdog.sh" 7>&- 8>&- 9>&- </dev/null >>"$BASE/daemon.stderr.log" 2>&1 &
  else
    setsid /system/bin/sh -c 'trap "" HUP; exec /system/bin/sh "$1"' alone-watchdog "$MODDIR/scripts/watchdog.sh" 7>&- 8>&- 9>&- </dev/null >>"$BASE/daemon.stderr.log" 2>&1 &
  fi
  wl_i=0
  while [ "$wl_i" -lt 5 ]; do
    sleep 1
    if watchdog_alive; then echo started; return 0; fi
    wl_i=$((wl_i + 1))
  done
  log 'watchdog start failed; see daemon.stderr.log'
  echo 'watchdog start failed' >&2
  return 1
}
watchdog_halt(){ # [force]
  local wh_p wh_i wh_force
  wh_force="${1:-0}"
  wh_p=$(cat "$WPIDF" 2>/dev/null)
  if watchdog_alive; then
    log "watchdog stop requested pid=$wh_p force=$wh_force"
    kill "$wh_p" 2>/dev/null || return 1
    wh_i=0
    while watchdog_pid_valid "$wh_p" && [ "$wh_i" -lt 10 ]; do sleep 1; wh_i=$((wh_i + 1)); done
    if watchdog_pid_valid "$wh_p" && [ "$wh_force" = 1 ]; then
      log "watchdog stop forced kill pid=$wh_p"
      kill -9 "$wh_p" 2>/dev/null; sleep 1
    fi
    if watchdog_pid_valid "$wh_p"; then
      log "watchdog stop timed out pid=$wh_p; no forced kill"
      echo 'watchdog stop timeout' >&2
      return 1
    fi
  fi
  if [ "$(cat "$WPIDF" 2>/dev/null)" = "$wh_p" ]; then rm -f "$WPIDF"; fi
  rm -f "$BASE/watchdog.stop"
  echo stopped
}
