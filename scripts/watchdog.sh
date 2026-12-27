#!/system/bin/sh
# Alone_panel - watchdog: bring the guard daemon back if it dies or stops heartbeating.
# Runs detached (own session/cgroup) from boot-apply or `cli.sh watchdog start`.
if [ -n "${KSH_VERSION:-}" ] && [ -x /data/adb/ksu/bin/busybox ]; then
  exec /data/adb/ksu/bin/busybox ash "$0" "$@"
fi
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
. "$MODDIR/scripts/util.sh"
# 不持有调用方继承来的锁 fd（7 受理锁 / 8 操作锁 / 9 实例锁）：
# 常驻进程持着其中之一会让对应 flock 永久不释放。
{ exec 7>&- 8>&- 9>&-; } 2>/dev/null

# Single instance: same kernel lock as the daemon.
if [ -x /data/adb/ksu/bin/busybox ]; then
  exec 9>"$BASE/watchdog.lock"
  /data/adb/ksu/bin/busybox flock -n 9 || exit 0
fi
if watchdog_alive; then exit 0; fi
daemon_detach_groups watchdog
umask 077
echo $$ > "$WPIDF"
wd_cleanup(){
  local wd_rc=$?
  trap - 0
  log "watchdog exit pid=$$ rc=$wd_rc"
  if [ "$(cat "$WPIDF" 2>/dev/null)" = "$$" ]; then rm -f "$WPIDF"; fi
  exit "$wd_rc"
}
trap wd_cleanup 0
trap 'log "watchdog signal TERM pid=$$"; exit 143' TERM
trap 'log "watchdog signal INT pid=$$"; exit 130' INT
trap '' HUP

WD_INTERVAL=${WD_INTERVAL:-30}
WD_STALE=${WD_STALE:-120}
case "$WD_INTERVAL" in ''|*[!0-9]*|0) WD_INTERVAL=30;; esac
case "$WD_STALE" in ''|*[!0-9]*|0) WD_STALE=120;; esac
log "watchdog started pid=$$ interval=${WD_INTERVAL}s stale=${WD_STALE}s"
# 连续拉起失败计数：daemon 反复崩时不能一直按固定间隔猛拉（耗电、日志刷屏）。
# 失败一次退避翻倍，最多 WD_BACKOFF_MAX 秒；拉起来并稳定心跳后计数归零。
WD_FAILS=0
WD_BACKOFF_MAX=${WD_BACKOFF_MAX:-300}
case "$WD_BACKOFF_MAX" in ''|*[!0-9]*|0) WD_BACKOFF_MAX=300;; esac
wd_backoff(){ # 拉不起来后的等待秒数
  local b=$WD_INTERVAL i=0
  while [ "$i" -lt "$WD_FAILS" ] && [ "$b" -lt "$WD_BACKOFF_MAX" ]; do
    b=$((b * 2)); i=$((i + 1))
  done
  [ "$b" -gt "$WD_BACKOFF_MAX" ] && b=$WD_BACKOFF_MAX
  printf '%s' "$b"
}

wd_nap(){
  local wi=0 wn
  wn=$(( $1 / 2 ))
  [ "$wn" -ge 1 ] || wn=1
  while [ "$wi" -lt "$wn" ]; do sleep 2; wi=$((wi + 1)); done
}

while :; do
  if daemon_alive; then
    age=$(daemon_age)
    case "$age" in ''|*[!0-9]*) age=-1;; esac
    if [ "$age" -gt "$WD_STALE" ]; then
      oldp=$(cat "$PIDF" 2>/dev/null)
      log "watchdog: daemon heartbeat stale ${age}s pid=$oldp -> restart"
      if ! daemon_halt 3 >/dev/null 2>&1; then
        # Hung/stopped process: force it so the flock is released and the loop can restart.
        kill -9 "$oldp" 2>/dev/null
        sleep 1
        rm -f "$PIDF" "$BASE/daemon.start" "$BASE/daemon.heartbeat"
      fi
      daemon_launch >/dev/null 2>&1
      if daemon_alive; then
        WD_FAILS=0
        log "watchdog: daemon restarted pid=$(cat "$PIDF" 2>/dev/null)"
      else
        WD_FAILS=$((WD_FAILS + 1))
        log "watchdog: daemon restart failed (第 ${WD_FAILS} 次)，退避 $(wd_backoff)s 再试"
        wd_nap "$(wd_backoff)"
        continue
      fi
    fi
  elif [ -f "$BASE/daemon.userstop" ]; then
    : # intentional stop (cli.sh daemon stop): leave it stopped
  else
    log "watchdog: daemon not running -> auto start"
    daemon_launch >/dev/null 2>&1
    if daemon_alive; then
      WD_FAILS=0
      log "watchdog: daemon started pid=$(cat "$PIDF" 2>/dev/null)"
    else
      WD_FAILS=$((WD_FAILS + 1))
      log "watchdog: daemon start failed (第 ${WD_FAILS} 次)，退避 $(wd_backoff)s 再试"
      wd_nap "$(wd_backoff)"
      continue
    fi
  fi
  wd_nap "$WD_INTERVAL"
done
