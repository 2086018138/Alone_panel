#!/system/bin/sh
# Shared lifecycle checks. No settings/sysfs writes in this file.

daemon_pid_valid(){
  case "$1" in ''|*[!0-9]*|0|1) return 1;; esac
  [ -r "/proc/$1/stat" ] || return 1
  [ "$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null)" != Z ] || return 1
  tr '\000' '\n' < "/proc/$1/cmdline" 2>/dev/null | grep -qxF "$MODDIR/scripts/daemon.sh"
}
daemon_alive(){
  local dp ds
  dp=$(cat "$PIDF" 2>/dev/null)
  daemon_pid_valid "$dp" || return 1
  if [ -f "$BASE/daemon.start" ]; then
    ds=$(cat "$BASE/daemon.start" 2>/dev/null)
    [ "$ds" = "$(awk '{print $22}' "/proc/$dp/stat" 2>/dev/null)" ] || return 1
  fi
  return 0
}
daemon_age(){
  local dh dn
  dh=$(cat "$BASE/daemon.heartbeat" 2>/dev/null)
  case "$dh" in ''|*[!0-9]*) echo -1; return;; esac
  dn=$(date +%s)
  echo $((dn - dh))
}
# Watchdog (self-heal) process identity. Command line must be our own script.
watchdog_pid_valid(){
  case "$1" in ''|*[!0-9]*|0|1) return 1;; esac
  [ -r "/proc/$1/stat" ] || return 1
  [ "$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null)" != Z ] || return 1
  tr '\000' '\n' < "/proc/$1/cmdline" 2>/dev/null | grep -qxF "$MODDIR/scripts/watchdog.sh"
}
watchdog_alive(){
  watchdog_pid_valid "$(cat "$WPIDF" 2>/dev/null)"
}
daemon_json(){
  local dp dr da wr wp
  dp=''; dr=0
  if daemon_alive; then dp=$(cat "$PIDF"); dr=1; fi
  da=$(daemon_age)
  wr=0; wp=''
  if watchdog_alive; then wr=1; wp=$(cat "$WPIDF"); fi
  printf '{"running":%s,"pid":"%s","heartbeatAge":%s,"watchdog":%s,"watchdogPid":"%s"}' "$dr" "$dp" "$da" "$wr" "$wp"
}
# Move this service (and future children) out of the invoking app's cgroup.
# setsid alone changes the session; it does not change Android app cgroups.
daemon_detach_groups(){
  local dg dt="${1:-daemon}"
  for dg in /sys/fs/cgroup/cgroup.procs /dev/memcg/cgroup.procs; do
    [ ! -w "$dg" ] || { printf '%s\n' "$$" > "$dg"; } 2>/dev/null
  done
  for dg in /dev/cpuset/system-background/cgroup.procs /dev/cpuctl/system-background/cgroup.procs; do
    [ ! -w "$dg" ] || { printf '%s\n' "$$" > "$dg"; } 2>/dev/null
  done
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
  if [ -x /data/adb/ksu/bin/busybox ]; then
    /data/adb/ksu/bin/busybox setsid /data/adb/ksu/bin/busybox ash -c 'trap "" HUP; exec /data/adb/ksu/bin/busybox ash "$1"' alone-daemon "$MODDIR/scripts/daemon.sh" </dev/null >>"$BASE/daemon.stderr.log" 2>&1 &
  else
    setsid /system/bin/sh -c 'trap "" HUP; exec /system/bin/sh "$1"' alone-daemon "$MODDIR/scripts/daemon.sh" </dev/null >>"$BASE/daemon.stderr.log" 2>&1 &
  fi
  dl_i=0
  while [ "$dl_i" -lt 5 ]; do
    sleep 1
    if daemon_alive && [ -s "$BASE/daemon.heartbeat" ]; then echo started; return 0; fi
    dl_i=$((dl_i + 1))
  done
  log 'daemon start failed; see daemon.stderr.log'
  echo 'daemon start failed' >&2
  return 1
}
daemon_halt(){
  local dh_p dh_i dh_wait
  dh_wait="${1:-15}"
  case "$dh_wait" in ''|*[!0-9]*|0) dh_wait=15;; esac
  dh_p=$(cat "$PIDF" 2>/dev/null)
  if daemon_alive; then
    log "daemon stop requested pid=$dh_p"
    kill "$dh_p" 2>/dev/null || return 1
    dh_i=0
    while daemon_pid_valid "$dh_p" && [ "$dh_i" -lt "$dh_wait" ]; do sleep 1; dh_i=$((dh_i + 1)); done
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
    /data/adb/ksu/bin/busybox setsid /data/adb/ksu/bin/busybox ash -c 'trap "" HUP; exec /data/adb/ksu/bin/busybox ash "$1"' alone-watchdog "$MODDIR/scripts/watchdog.sh" </dev/null >>"$BASE/daemon.stderr.log" 2>&1 &
  else
    setsid /system/bin/sh -c 'trap "" HUP; exec /system/bin/sh "$1"' alone-watchdog "$MODDIR/scripts/watchdog.sh" </dev/null >>"$BASE/daemon.stderr.log" 2>&1 &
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
watchdog_halt(){
  local wh_p wh_i
  wh_p=$(cat "$WPIDF" 2>/dev/null)
  if watchdog_alive; then
    log "watchdog stop requested pid=$wh_p"
    kill "$wh_p" 2>/dev/null || return 1
    wh_i=0
    while watchdog_pid_valid "$wh_p" && [ "$wh_i" -lt 10 ]; do sleep 1; wh_i=$((wh_i + 1)); done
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
