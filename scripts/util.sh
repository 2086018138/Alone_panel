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
# 跨机型：簇目录由 caps.sh 探测（探不到退回 policy6 / policy0，保持旧行为）
. "$MODDIR/scripts/caps.sh"
CPUD_BIG=$(caps_dir big 2>/dev/null)
case "$CPUD_BIG" in /*) ;; *) CPUD_BIG=/sys/devices/system/cpu/cpufreq/policy6;; esac
CPUD_MID=$(caps_dir mid 2>/dev/null)
case "$CPUD_MID" in /*) ;; *) CPUD_MID=/sys/devices/system/cpu/cpufreq/policy0;; esac
[ "$CPUD_MID" = "$CPUD_BIG" ] && CPUD_MID=/sys/devices/system/cpu/cpufreq/policy0
TEMPU=$(caps_temp_unit 2>/dev/null); case "$TEMPU" in ''|*[!0-9]*) TEMPU=1000;; esac


# app_process 派生命令的 stdin 保护：settings / cmd / pm / am / dumpsys 都是
# /system/bin 下的 app_process 包装脚本。当继承的 fd0 是普通文件（restore 的
# `while read ... < 快照` / `< $PEND` 循环体内）时，设置服务调用会失败：
#   cmd: Failure calling service settings: Failed transaction (2147483646)
# 导致一键还原的 settings 写入与所有回读整片判成失败/未确认。统一接 /dev/null。
settings(){ command settings "$@" </dev/null; }
cmd(){ command cmd "$@" </dev/null; }
pm(){ command pm "$@" </dev/null; }
am(){ command am "$@" </dev/null; }
dumpsys(){ command dumpsys "$@" </dev/null; }

log(){ printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOG"; }

# 日志体积上限：单文件超过 LOG_MAX_KB(默认512) 时截断保留最新一半，防止无限增长。
# 只在守护心跳里调用（每轮一次），不在每条日志后调用，避免每行都 fork 一次 wc。
LOG_MAX_KB=${LOG_MAX_KB:-512}
log_trim(){ # [file]
  local f=${1:-$LOG} sz lim
  [ -f "$f" ] || return 0
  sz=$(wc -c < "$f" 2>/dev/null) || return 0
  case "$sz" in ''|*[!0-9]*) return 0;; esac
  lim=$((LOG_MAX_KB * 1024))
  [ "$sz" -le "$lim" ] && return 0
  tail -c $((lim / 2)) "$f" > "$f.tmp" 2>/dev/null && mv "$f.tmp" "$f" 2>/dev/null || return 0
  printf '[%s] log trimmed: %s 超过 %sKB，保留最新 %s 字节\n' \
    "$(date '+%m-%d %H:%M:%S')" "$f" "$LOG_MAX_KB" "$((lim / 2))" >> "$f" 2>/dev/null
  return 0
}

# 系统写路径就绪探针：开机早期 settings/appops 未 publish 时，写入会把
# "Failure calling service" 写进 stdout 而退出码仍为 0，只看退出码会误判成功。
# 判据一律用回读，不用退出码。
svc_write_ready(){
  local v
  [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ] || return 1
  settings put global alone_boot_probe 1 >/dev/null 2>&1
  v=$(settings get global alone_boot_probe 2>&1)
  settings delete global alone_boot_probe >/dev/null 2>&1
  [ "$v" = "1" ] || return 1
  v=$(cmd appops get com.android.shell RUN_IN_BACKGROUND 2>&1)
  case "$v" in *"Failure calling service"*|*"Failed transaction"*|*"Exception"*|*"Error"*) return 1;; esac
  case "$(printf '%s\n' "$v" | awk 'NF{print $NF}' | tail -1)" in allow|ignore|deny|default) ;; *) return 1;; esac
  return 0
}

# ---- 真实进程判定：全模块唯一实现 ----
# 只认 /proc 事实（pid 数字有效 + 进程存在 + 非僵尸 + 命令行指向自己的脚本
# + 可选启动时间戳一致），不信任 pid 文件内容本身。
proc_pid_ok(){ # pid -> 0=是有效 pid 且 /proc 项可读
  case "${1:-}" in ''|*[!0-9]*|0|1) return 1;; esac
  [ -r "/proc/$1/stat" ] || return 1
  return 0
}
proc_state(){ # pid -> 单字母状态（R/S/D/Z...）；读不到返回空
  proc_pid_ok "$1" || return 1
  awk '{print $3}' "/proc/$1/stat" 2>/dev/null
}
proc_starttime(){ # pid -> /proc/pid/stat 第 22 字段（开机以来时钟滴答）；防御 pid 复用
  proc_pid_ok "$1" || return 1
  awk '{print $22}' "/proc/$1/stat" 2>/dev/null
}
proc_cmd_is(){ # pid 脚本绝对路径 -> 0=命令行里确有该脚本
  proc_pid_ok "$1" || return 1
  tr '\000' '\n' < "/proc/$1/cmdline" 2>/dev/null | grep -qxF "$2"
}
proc_alive(){ # pid 脚本绝对路径 [启动时间戳] -> 0=真实存活
  local p="${1:-}" t="${2:-}" s="${3:-}"
  proc_pid_ok "$p" || return 1
  [ "$(proc_state "$p")" != Z ] || return 1
  proc_cmd_is "$p" "$t" || return 1
  [ -z "$s" ] || [ "$s" = "$(proc_starttime "$p")" ] || return 1
  return 0
}
pidfile_state(){ # pidfile -> running|stale|stopped|unknown
  # running 由调用方再用 proc_alive 确认；这里只做"pid 文件线索"分级
  local p
  p=$(cat "${1:-}" 2>/dev/null)
  case "$p" in
    '') echo stopped;;
    *[!0-9]*) echo unknown;;
    *) if proc_pid_ok "$p"; then echo running; else echo stale; fi;;
  esac
}

# 中文操作日志：只在用户点击按钮或配置实际变化时写入；心跳/轮询/刷新不写
# 模块运行状态文件（心跳/巡检不写；启动、退出、状态变化、每 5 分钟写一次）
MODSTATUS=$BASE/module_status
RJOBF=$BASE/restore.job
module_status_write(){ # [label]
  local lbl="${1:-update}" dp wp don=0 wdon=0 on=0 f ver dst wst dstart jst oa
  # 真实进程判定：pid 文件只是线索，一律再用 /proc 事实复核（见 proc_alive）
  dp=''; wp=''
  if daemon_alive; then don=1; dp=$(cat "$PIDF" 2>/dev/null); fi
  if watchdog_alive; then wdon=1; wp=$(cat "$WPIDF" 2>/dev/null); fi
  dst=$(daemon_state 2>/dev/null)
  [ -n "$dst" ] || { daemon_alive 2>/dev/null && dst=running || dst=$(pidfile_state "$PIDF" 2>/dev/null); }
  wst=$(watchdog_state 2>/dev/null)
  [ -n "$wst" ] || { watchdog_alive 2>/dev/null && wst=running || wst=$(pidfile_state "$WPIDF" 2>/dev/null); }
  case "$dst" in running|stale|stopped|unknown|'') ;; *) dst=unknown;; esac
  case "$wst" in running|stale|stopped|unknown|'') ;; *) wst=unknown;; esac
  dstart=$(cat "$BASE/daemon.start" 2>/dev/null)
  jst=$(sed -n 's/^state=//p' "$RJOBF" 2>/dev/null | head -1)
  oa=$(op_lock_action 2>/dev/null)
  # 口径与 status 的 features（13 项）统一：漏掉 blur/preload 会让 module_status 报的
  # 「开着几项」和面板档位卡/已应用判定对不上
  for f in ${F_SF:-0} ${F_SMART:-0} ${F_DEBLOAT:-0} ${F_WALT:-0} ${F_SERVICES:-0} ${F_KEEPALIVE:-0} ${F_DEX2OAT:-0} ${F_LOGS:-0} ${F_GAME:-0} ${F_COOL:-0} ${F_CPUFREQ:-0} ${F_BLUR:-0} ${F_PRELOAD:-0}; do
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
    # 三态：running / stale（pid 文件在但进程已不在）/ stopped / unknown
    printf 'daemon_state=%s\n' "${dst:-unknown}"
    printf 'watchdog_state=%s\n' "${wst:-unknown}"
    printf 'daemon_start=%s\n' "${dstart:-}"
    printf 'heartbeat_age=%s\n' "$(daemon_age)"
    printf 'job_state=%s\n' "${jst:-idle}"
    printf 'op_lock=%s\n' "${oa:-none}"
    # 开机应用结果：applied|skipped|none（拿不到锁必须在这里可见，不允许静默跳过）
    printf 'boot_apply=%s\n' "$(sed -n 's/^state=//p' "$BASE/boot.apply.state" 2>/dev/null | head -1 | sed 's/^$//')"
    printf 'features_on=%s\n' "$on"
    printf 'profile=%s\n' "${PROFILE:-}"
    printf 'last=%s\n' "$lbl"
    printf 'updated=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
    if [ -n "${RST_OK:-}" ]; then
      printf 'restore_ok=%s\nrestore_skip=%s\nrestore_unsure=%s\nrestore_fail=%s\n' "$RST_OK" "${RST_SKIP:-0}" "${RST_UNSURE:-0}" "${RST_FAIL:-0}"
    fi
    # 最近一次 cli 应用结果（只读摘要；明细在 apply.result.log）
    if [ -f "${AP_LAST:-$BASE/apply.last}" ]; then
      printf 'apply_at=%s\napply_verdict=%s\napply_unsure=%s\napply_fail=%s\n' \
        "$(sed -n 's/^at=//p' "${AP_LAST:-$BASE/apply.last}" 2>/dev/null)" \
        "$(sed -n 's/^verdict=//p' "${AP_LAST:-$BASE/apply.last}" 2>/dev/null)" \
        "$(sed -n 's/^unsure=//p' "${AP_LAST:-$BASE/apply.last}" 2>/dev/null)" \
        "$(sed -n 's/^fail=//p' "${AP_LAST:-$BASE/apply.last}" 2>/dev/null)"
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
# ---- 操作互斥锁：一键还原 / 整套策略 / 单项应用 共用同一把锁 ----
# 目的：同一时刻只允许一个写操作；重复点击、面板与终端并发触发都只会执行一次。
# 优先 flock（进程被 kill -9 时由内核释放锁，不依赖清理逻辑）；
# 没有 busybox 时退回 mkdir 原子目录锁，并用持有者 pid 存活判定回收陈旧锁。
OP_LOCK_F=$BASE/op.lock
OP_LOCK_D=$BASE/op.lock.d
OP_INFO=$BASE/op.lock.info
# busybox 不在固定路径：KernelSU / Magisk / APatch / 自带 busybox 模块 都可能不同
find_busybox(){
  local p
  for p in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox \
           /data/adb/modules/busybox-ndk/system/bin/busybox /system/bin/busybox /system/xbin/busybox; do
    [ -x "$p" ] && { printf '%s' "$p"; return 0; }
  done
  command -v busybox 2>/dev/null && return 0
  printf 'busybox'   # 交给 PATH 解析，找不到时由调用方看失败码
}
BB=$(find_busybox)
OP_BB=$BB

# 把本进程（或指定 pid）移出调用方的 app cgroup。
# 面板用 ksu.exec 起的进程挂在管理器 app cgroup 上，面板切后台整个分组被冻结，
# 还原/卸载就会停在半路还攥着 op.lock。这里改挪到 system-background / memcg 根，
# 故意不写根 cgroup 的 procs 文件：那个文件多模块共用，写了会被检测工具判成配置冲突。
cg_escape_pid(){
  local _p="${1:-$$}" _dg
  [ -n "$_p" ] || return 1
  for _dg in /dev/cpuset/system-background/cgroup.procs \
             /dev/cpuctl/system-background/cgroup.procs \
             /dev/memcg/cgroup.procs; do
    [ -w "$_dg" ] || continue
    printf '%s\n' "$_p" > "$_dg" 2>/dev/null && { printf '%s' "$_dg"; return 0; }
  done
  return 1
}
cg_escape(){
  [ -n "${ALONE_CGROUP_FREE:-}" ] && return 0
  if cg_escape_pid "$$" >/dev/null; then
    ALONE_CGROUP_FREE=1; export ALONE_CGROUP_FREE; return 0
  fi
  return 1
}
# 仅无 flock 的后备锁用：超过该秒数仍未释放视为残留（防止面板被永久锁死）
OP_LOCK_STALE_AGE=${OP_LOCK_STALE_AGE:-3600}
OP_LOCK_HELD=''
OP_RUNID=${OP_RUNID:-}
export OP_RUNID

op_pid_alive(){ # pid -> 0 存活（存在 /proc 且非僵尸）
  local _p="${1:-}"
  case "$_p" in ''|*[!0-9]*|0|1) return 1;; esac
  [ -r "/proc/$_p/stat" ] || return 1
  [ "$(awk '{print $3}' "/proc/$_p/stat" 2>/dev/null)" != Z ] || return 1
  return 0
}
op_info_get(){ # field -> 值（只读 op.lock.info 文本，不做存活判定）
  sed -n "s/^$1=//p" "$OP_INFO" 2>/dev/null | head -1
}
op_lock_pid(){ op_info_get pid; }
op_lock_action(){ op_info_get action; }
op_lock_stale(){ # 0=陈旧（记录存在但持有者已不在）
  local _p _age _now _mt _m
  _p=$(op_lock_pid)
  [ -n "$_p" ] || return 0
  op_pid_alive "$_p" && {
    # 仅后备锁路径：极长占用（默认 3600s）视为残留，避免面板被永久锁死。
    # flock 路径不需要这条：内核在进程消失时自动释放。
    _m=$(op_info_get mode); [ -n "$_m" ] || _m="$OP_LOCK_HELD"
    [ "$_m" = dir ] || return 1
    [ -f "$OP_INFO" ] || return 0
    _now=$(date +%s); _mt=$(stat -c %Y "$OP_INFO" 2>/dev/null || echo "$_now")
    _age=$((_now - _mt))
    [ "$_age" -ge "$OP_LOCK_STALE_AGE" ] && return 0
    return 1
  }
  return 0
}
op_lock_force_clear(){ # 手动解除残留锁（只删记录与目录，不杀进程）
  local _p
  _p=$(op_lock_pid)
  rm -f "$OP_INFO" 2>/dev/null
  rm -rf "$OP_LOCK_D" 2>/dev/null
  log "op lock: force clear (pid=${_p:-none})"
  OP_LOCK_HELD=''
  return 0
}
op_lock_reclaim(){ # 回收陈旧锁；$1=原因
  local _old
  log "op lock: reclaim stale lock (pid=$(op_lock_pid) reason=${1:-dead})"
  # 目录锁用改名回收，避免误删别人刚拿到的新锁
  _old="$OP_LOCK_D.stale.$$"
  if [ -d "$OP_LOCK_D" ]; then
    mv "$OP_LOCK_D" "$_old" 2>/dev/null && rm -rf "$_old" 2>/dev/null
  fi
  rm -f "$OP_INFO" 2>/dev/null
  return 0
}
# 锁 fd 是 8：执行体派生出去的子进程会继承这个 fd，能活多久锁就被攥多久。
# 面板重启、执行体被系统杀掉后经常出现「记录里的 pid 早就没了，锁还被某个后代攥着」，
# 于是面板一直显示"有任务在跑"，连「释放操作锁」都点不动。下面两个函数负责真正把锁解开。
op_lock_holders(){ # 列出把 op.lock 打开在 fd 8 上的进程（不含自己与 init）
  # 判断只看 fd 指向：op.lock 是本模块私有文件，能打开它的进程只可能是本模块派生的，
  # 所以不再用 cmdline 关键词过滤（后代常是 busybox/sleep 之类，套关键词反而清不掉）。
  local _p _t
  for _p in /proc/[0-9]*; do
    _p=${_p#/proc/}
    [ "$_p" = "$$" ] && continue
    [ "$_p" = "1" ] && continue
    _t=$(readlink "/proc/$_p/fd/8" 2>/dev/null) || continue
    # 文件被删过时内核给的目标带 " (deleted)" 后缀，也要认：否则明明有进程攥着锁，
    # 扫描却一个人都找不到，锁就永远解不开。
    case "$_t" in "$OP_LOCK_F"|"$OP_LOCK_F (deleted)") ;; *) continue;; esac
    printf '%s\n' "$_p"
  done
}
op_lock_purge(){ # 强制回收：结束仍持有锁 fd 的本模块进程 -> 0=已清空 1=仍被占用
  local _p _n=0 _free=1
  for _p in $(op_lock_holders); do
    kill -TERM "$_p" 2>/dev/null && _n=$((_n + 1))
  done
  [ "$_n" -gt 0 ] && sleep 1
  for _p in $(op_lock_holders); do
    kill -9 "$_p" 2>/dev/null
  done
  op_lock_force_clear >/dev/null 2>&1
  # 结束进程到内核真正放锁有几十到几百毫秒的间隔：轮询确认，不能抢跑就判"还占着"。
  # 轮询期间再对仍持锁的进程补一次强杀。
  local _i=0
  while [ "$_i" -lt 10 ]; do
    if [ -x "$OP_BB" ]; then
      "$OP_BB" flock -n "$OP_LOCK_F" true >/dev/null 2>&1 && { _free=0; break; }
    else
      [ -d "$OP_LOCK_D" ] || { _free=0; break; }
    fi
    for _p in $(op_lock_holders); do kill -9 "$_p" 2>/dev/null; done
    sleep 0.4
    _i=$((_i + 1))
  done
  log "op lock: purge holders=${_n} free=${_free} wait=${_i}"
  [ "$_free" = 0 ] && return 0
  return 1
}
op_lock_busy(){ # 0=有操作在进行
  local _p
  if [ -x "$OP_BB" ]; then
    "$OP_BB" flock -n "$OP_LOCK_F" true >/dev/null 2>&1 && return 1
    # 锁还被占着：先看记录里的持有者是否还活着。持有者没了锁还在，
    # 说明是继承了锁 fd 的后代没退，按残留清理，不能让面板永远显示"有任务在跑"。
    _p=$(op_lock_pid)
    op_pid_alive "$_p" && return 0
    log "op lock: held but owner gone (pid=${_p:-none}) -> purge"
    op_lock_purge >/dev/null 2>&1
    "$OP_BB" flock -n "$OP_LOCK_F" true >/dev/null 2>&1 && return 1
    return 0
  fi
  [ -d "$OP_LOCK_D" ] || return 1
  op_lock_stale || return 0
  op_lock_reclaim no-owner
  [ -d "$OP_LOCK_D" ] && return 0
  return 1
}
op_lock_acquire(){ # action -> 0 拿到锁；1 已被占用
  local _a="${1:-op}" _i=0
  mkdir -p "$BASE" 2>/dev/null
  if [ -x "$OP_BB" ]; then
    [ -d "$BASE" ] || return 1
    : >>"$OP_LOCK_F" 2>/dev/null || return 1
    # 注意：不能用 `exec 8>>f 2>/dev/null`——exec 的重定向会永久改掉本进程 stderr
    exec 8>>"$OP_LOCK_F" || return 1
    "$OP_BB" flock -n 8 2>/dev/null || { { exec 8>&-; } 2>/dev/null; return 1; }
    OP_LOCK_HELD=flock
  else
    while [ "$_i" -lt 2 ]; do
      mkdir "$OP_LOCK_D" 2>/dev/null && break
      op_lock_stale && { op_lock_reclaim no-owner; _i=$((_i + 1)); continue; }
      return 1
    done
    [ -d "$OP_LOCK_D" ] || return 1
    OP_LOCK_HELD=dir
  fi
  {
    printf 'pid=%s\n' "$$"
    printf 'action=%s\n' "$_a"
    printf 'mode=%s\n' "$OP_LOCK_HELD"
    printf 'runid=%s\n' "${OP_RUNID:-}"
    printf 'since=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
    printf 'since_epoch=%s\n' "$(date +%s)"
  } > "$OP_INFO" 2>/dev/null
  log "op lock: acquired action=$_a mode=$OP_LOCK_HELD pid=$$ runid=${OP_RUNID:-}"
  return 0
}
op_lock_release(){ # 幂等
  local _act='' _mode="$OP_LOCK_HELD"
  [ -n "$OP_LOCK_HELD" ] || return 0
  _act=$(op_lock_action)
  # 只在持有者记录是自己时清理，避免误删后来者的记录
  [ "$(op_lock_pid)" = "$$" ] && rm -f "$OP_INFO" 2>/dev/null
  case "$OP_LOCK_HELD" in
    flock) { exec 8>&-; } 2>/dev/null ;;
    dir) rm -rf "$OP_LOCK_D" 2>/dev/null ;;
  esac
  OP_LOCK_HELD=''
  log "op lock: released action=${_act:-?} mode=$_mode pid=$$"
  return 0
}
op_lock_acquire_wait(){ # action [timeout_s] -> 0 拿到；1 超时（0.5s 步进，中途回收持锁者已消失的残留）
  local _a="${1:-op}" _to="${2:-5}" _i=0 _max
  case "$_to" in ''|*[!0-9]*) _to=5;; esac
  _max=$((_to * 2))
  [ "$_max" -ge 1 ] || _max=1
  while :; do
    op_lock_acquire "$_a" && return 0
    # 持有者进程已消失时立刻回收，不必等满超时；锁 fd 被后代继承时靠 purge 真正解开
    if op_lock_stale; then
      op_lock_reclaim wait-reclaim
      [ -x "$OP_BB" ] && op_lock_purge >/dev/null 2>&1
    fi
    [ "$_i" -ge "$_max" ] && return 1
    sleep 0.5
    _i=$((_i + 1))
  done
}
op_lock_json(){ # 供面板显示"谁在占用"
  local _b=0 _p _a _s _r _m _c=0
  op_lock_busy && _b=1
  op_claim_busy && _c=1
  _p=$(op_lock_pid); _a=$(op_lock_action)
  _s=$(op_info_get since); _r=$(op_info_get runid); _m=$(op_info_get mode)
  printf '{"busy":%s,"claim":%s,"pid":"%s","action":"%s","since":"%s","runid":"%s","mode":"%s"}' \
    "$_b" "$_c" "$(json_escape "$_p")" "$(json_escape "$_a")" "$(json_escape "$_s")" "$(json_escape "$_r")" "$(json_escape "$_m")"
}

# ---- 受理锁（claim）：只保护「检查是否可受理 + 生成 runid + 登记 accepted」这一小段 ----
# fail-closed：拿不到就明确拒绝（busy:claim），绝不带着不确定状态继续往下写。
# 锁粒度按 fd 走，进程以任何方式退出（含 kill -9）都由内核释放；claim 文件本身留着无害，
# 它不参与 op_lock_busy 判定，也不代表任何执行体存活。
OP_CLAIM_F=$BASE/op.claim
OP_CLAIM_D=$BASE/op.claim.d
OP_CLAIM_HELD=''
# claim 临界区是亚秒级的；超过该秒数仍未释放只能是残留（仅无 flock 的后备路径用）
OP_CLAIM_STALE_AGE=${OP_CLAIM_STALE_AGE:-30}
op_claim_acquire(){ # [timeout_s] -> 0 拿到；1 拿不到
  local _to="${1:-3}" _i=0 _max _now _mt _age
  case "$_to" in ''|*[!0-9]*) _to=3;; esac
  mkdir -p "$BASE" 2>/dev/null || return 1
  if [ -x "$OP_BB" ]; then
    : >>"$OP_CLAIM_F" 2>/dev/null || return 1
    # 不能用 `exec 7>>f 2>/dev/null`：exec 的重定向会永久改掉本进程 stderr
    exec 7>>"$OP_CLAIM_F" || return 1
    # topjohnwu 版 busybox 的 flock 不支持 -w（只有 -s/-x/-u/-n），
    # 所以超时必须用「-n + sleep」自己轮询；写 `flock -w` 会永远失败。
    _max=$((_to * 2)); [ "$_max" -ge 1 ] || _max=1
    _i=0
    while :; do
      if "$OP_BB" flock -n 7 2>/dev/null; then
        OP_CLAIM_HELD=flock
        return 0
      fi
      [ "$_i" -ge "$_max" ] && break
      sleep 0.5
      _i=$((_i + 1))
    done
    { exec 7>&-; } 2>/dev/null
    OP_CLAIM_HELD=''
    log "op claim: acquire timeout ${_to}s"
    return 1
  fi
  _max=$((_to * 2)); [ "$_max" -ge 1 ] || _max=1
  while :; do
    if mkdir "$OP_CLAIM_D" 2>/dev/null; then
      printf '%s\n' "$$" > "$OP_CLAIM_D/pid" 2>/dev/null
      OP_CLAIM_HELD=dir
      return 0
    fi
    _now=$(date +%s)
    _mt=$(stat -c %Y "$OP_CLAIM_D" 2>/dev/null || echo "$_now")
    _age=$((_now - _mt))
    if [ "$_age" -ge "$OP_CLAIM_STALE_AGE" ]; then
      log "op claim: reclaim stale claim dir age=${_age}s"
      rm -rf "$OP_CLAIM_D" 2>/dev/null
      continue
    fi
    [ "$_i" -ge "$_max" ] && { log "op claim: acquire timeout ${_to}s (dir)"; return 1; }
    sleep 0.5
    _i=$((_i + 1))
  done
}
op_claim_release(){ # 幂等
  [ -n "${OP_CLAIM_HELD:-}" ] || return 0
  case "$OP_CLAIM_HELD" in
    flock) { exec 7>&-; } 2>/dev/null ;;
    dir) rm -rf "$OP_CLAIM_D" 2>/dev/null ;;
  esac
  OP_CLAIM_HELD=''
  return 0
}
op_claim_busy(){ # 0=受理临界区正被占用（只做探测，不改变持有状态）
  [ -x "$OP_BB" ] || { [ -d "$OP_CLAIM_D" ] && return 0; return 1; }
  "$OP_BB" flock -n "$OP_CLAIM_F" true >/dev/null 2>&1 && return 1
  return 0
}

feat_cn(){ case "$1" in
  sf) echo 刷新率策略;; smart) echo 帧率匹配;; game) echo 游戏锁帧;; cool) echo 温控限频;;
  walt) echo WALT调频缓冲;; services) echo 后台服务精简;; debloat) echo 性能组件精简;;
  dex) echo 编译降权;; logs) echo 日志降噪;; keep) echo 消息白名单;; cpufreq) echo CPU频率调试;;
  *) echo "$1";; esac; }
key_cn(){ case "$1" in
  F_SF) echo 刷新率策略;; F_SMART) echo 帧率匹配;; F_DEBLOAT) echo 性能组件精简;;
  F_WALT) echo WALT调频缓冲;; F_SERVICES) echo 后台服务精简;; F_KEEPALIVE) echo 消息白名单;;
  F_DEX2OAT) echo 编译降权;; F_LOGS) echo 日志降噪;; F_GAME) echo 游戏锁帧;; F_GAMEFORCE) echo 强制满帧;;
  F_COOL) echo 温控限频;; F_CPUFREQ) echo CPU频率调试;; F_BLUR) echo 合成省电;; F_PRELOAD) echo 触摸预启动;; CAP_MAX) echo 日常大核上限;; CAP_MID) echo 日常中核上限;; COOL_AUTO) echo 温度自适应;;
  F_CPULOCK) echo 持续重写锁定;; F_CPULOCK_AGGR) echo 激进抢占模式;;
  WALT_UP) echo WALT升频缓冲;; WALT_DOWN) echo WALT降频缓冲;;
  COOL_MAX) echo 游戏大核上限;; COOL_MID) echo 游戏中核上限;;
  DEX_SHARES) echo 编译cpu.shares;; DEX_IDLE) echo 编译cpu.idle;; DEX_UCLAMP) echo 编译uclamp;;
  TEMP_ALERT) echo 温度告警阈值;; LOGD_SIZE) echo logd缓冲;; LOG_TAGS) echo 日志静默tag;;
  GAME_TEMP_ON) echo 游戏临时保护;; CPUFREQ_SHOW) echo CPU频率调试显示;;
  *) echo "$1";; esac; }
profile_cn(){ case "$1" in daily|extreme) echo 极致;; perf) echo 性能;; balanced) echo 均衡;; eco) echo 省电;; custom) echo 自定义;; *) echo "$1";; esac; }
# 档位比例表（唯一的数值来源：日常与游戏各一套，面板/CLI/开机对齐都从这里取）
pcts_daily(){ case "$1" in eco) echo "46 54";; perf) echo "72 78";; daily|extreme) echo "0 0";; *) echo "67 71";; esac; }
pcts_game(){ case "$1" in eco) echo "62 60";; perf) echo "84 86";; daily|extreme) echo "0 0";; *) echo "82 78";; esac; }

# 档位联动功能预设：每个档位除了参数（刷新率/上限/WALT/巡检/编译权重），还带一组功能开关。
# 只决定与参数无关的独立功能；刷新率、帧率防护、WALT、编译降权、合成省电由参数路径自己下发，
# 这里不重复写，避免一次切档对同一对象下发两次相反动作。
preset_want(){ # level feature -> 1|0（只管与档位参数无关的独立功能）
  case "$2" in
    services|debloat|logs|keep) echo 1;;
    preload) if [ "$1" = eco ]; then echo 0; else echo 1; fi;;
    *) echo 0;;
  esac
}
preset_cn(){ # level -> 面板/日志用的一句话
  case "$1" in
    eco) echo "合成省电 开 · 触摸预启动 关";;
    balanced|perf|extreme) echo "合成省电 关 · 触摸预启动 开";;
    *) echo "";;
  esac
}

default_config(){
  mkdir -p "$BASE" "$SNAP"
  cat > "$CONF" <<'EOF'
F_SF=0
F_SMART=0
F_DEBLOAT=0
F_WALT=0
F_SERVICES=0
F_KEEPALIVE=0
F_DEX2OAT=0
F_LOGS=0
F_GAME=0
F_GAMEFORCE=0
F_COOL=0
F_CPUFREQ=0
PROFILE_PRESET=0
F_BLUR=0
F_PRELOAD=0
ANIM_SCALE=0.5
F_CPULOCK=0
F_CPULOCK_AGGR=0
CPUFREQ_SHOW=0
TEMP_ALERT=80
PROFILE=balanced
GPROFILE=balanced
SF_RATE=auto
COOL_MAX=0
COOL_MID=0
COOL_INDEP=1
COOL_AUTO=1
COOL_HOT_MAX=2841600
CAP_MAX=0
CAP_OVR=0
CAP_MID=0
COOL_HOT_MID=2227200
COOL_HOT_TEMP=88000
COOL_COOL_TEMP=82000
WALT_UP=4000
WALT_DOWN=20000
DEX_SHARES=256
DEX_IDLE=1
DEX_UCLAMP=50
DAEMON_FG_NAP=6
DAEMON_IDLE_NAP=10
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
# 降帧闸统一开关：锁档/进游戏 → 全部关掉（不动画面也不许降帧）；自适应 → 按快照还原。
# 只读属性（ro.*）只能靠 resetprop 强改：这台机没有 resetprop 时按「无适用项」跳过，
# 不当失败——否则整次应用会被判 fail 并把刷新率档位回滚，等于锁档白设。
# 格式 key:value，persist.* 用 setprop，其余走 resetprop。
SF_GATE_OFF='persist.vendor.disable_idle_fps:true
ro.vendor.mi_sf.enable_tp_idle_automode:false
ro.vendor.mi_sf.enable_automode_for_maxfps_setting:false
ro.vendor.mi_sf.support_automode_for_normalfps:false
vendor.display.enable_hal_self_refresh:0
vendor.display.enable_idle_content_fps_hint:0
ro.surface_flinger.use_content_detection_for_refresh_rate:false
vendor.display.enable_optimal_refresh_rate:0
vendor.display.enable_dpps_dynamic_fps:0
ro.vendor.fps.switch.default:false'
# 同一批闸的「放开」值：单项关闭/卸载兜底在没有快照时靠它把闸重新打开，
# 而不是什么都不做——否则面板写「放开降帧」，系统里那几项还是关着。
SF_GATE_ON='persist.vendor.disable_idle_fps:false
ro.vendor.mi_sf.enable_tp_idle_automode:true
ro.vendor.mi_sf.enable_automode_for_maxfps_setting:true
ro.vendor.mi_sf.support_automode_for_normalfps:true
vendor.display.enable_hal_self_refresh:1
vendor.display.enable_idle_content_fps_hint:1
ro.surface_flinger.use_content_detection_for_refresh_rate:true
vendor.display.enable_optimal_refresh_rate:1
vendor.display.enable_dpps_dynamic_fps:1
ro.vendor.fps.switch.default:true'

load_conf(){
  [ -f "$CONF" ] || default_config
  # 配置被写坏（半截行、乱码）时不能让整个面板起不来：语法不过就备份并重建默认。
  # 只在本文件 mtime 变化时校验一次，避免每次轮询都多 fork 一个 sh。
  if [ -s "$CONF" ]; then
    _cmt=$(stat -c %Y "$CONF" 2>/dev/null)
    if [ "$_cmt" != "$(cat "$BASE/conf.checked" 2>/dev/null)" ]; then
      if sh -n "$CONF" >/dev/null 2>&1; then
        printf '%s' "$_cmt" > "$BASE/conf.checked" 2>/dev/null
      else
        log "conf: 配置文件语法损坏，备份为 conf.bak.$(date +%s) 并重建默认"
        cp -f "$CONF" "$CONF.bak.$(date +%s)" 2>/dev/null
        rm -f "$CONF" "$BASE/conf.checked" 2>/dev/null
        default_config
      fi
    fi
  fi
  # 一次性归零（任何入口跑到这里就生效，不依赖 KernelSU 安装时执行 customize.sh）：
  # 老版本 config 里这些键默认是 1，等于装完就替用户全开、还顺手套了档位联动。
  # 改成 0，只做一次；之后用户自己开的不会被反复覆盖。
  if [ -f "$CONF" ] && [ ! -f "$BASE/.default-off" ]; then
    for _k in F_SF F_SMART F_DEBLOAT F_WALT F_SERVICES F_KEEPALIVE F_DEX2OAT F_LOGS F_GAME F_GAMEFORCE F_COOL F_CPUFREQ F_BLUR F_PRELOAD PROFILE_PRESET; do
      sed -i "s/^${_k}=1$/${_k}=0/" "$CONF" 2>/dev/null || true
    done
    : > "$BASE/.default-off" 2>/dev/null
    log "conf: 功能开关已恢复默认关闭（一次性）"
  fi
  local _msgwl_old=0
  grep -q '^MSG_WHITELIST=' "$CONF" 2>/dev/null || _msgwl_old=1
  . "$CONF"
  # 一次性自愈：历史版本的名单选择器会把壳 APP 自己的包名（com.alone.voice）写进
  # 游戏名单，于是每次打开 APP 看状态，前台就命中"游戏"，apply_sf 走游戏分支把
  # 刷新率顶到设备最高，锁定的 60 档永远读回 120 —— 用户看到的就是"点了没生效"。
  # 这里把自身包名剔出名单并落一个标记，之后不再重复跑。
  if [ ! -f "$BASE/.self-pkg-purge" ]; then
    _gl=''
    for _gp in ${GAME_PKGS:-}; do
      [ "$_gp" = com.alone.voice ] || _gl="$_gl $_gp"
    done
    _gl=${_gl# }
    if [ "$_gl" != "${GAME_PKGS:-}" ]; then
      GAME_PKGS="$_gl"
      conf_set GAME_PKGS "\"$GAME_PKGS\""
      log "conf: 壳 APP（com.alone.voice）已从游戏名单剔除，游戏判定不再吃到自己"
    fi
    : > "$BASE/.self-pkg-purge" 2>/dev/null
  fi
  [ -n "$PROFILE" ] || PROFILE=balanced
  [ -n "${GPROFILE:-}" ] || GPROFILE=balanced
  [ -n "${SF_RATE:-}" ] || SF_RATE=auto
  # 游戏上限：0 = 不额外限制（平台 perflock 只允许向下设，向上写不上去）
  case "${COOL_MAX:-}" in ''|*[!0-9]*) COOL_MAX=0;; esac
  case "${COOL_MID:-}" in ''|*[!0-9]*) COOL_MID=0;; esac
  # 一次性迁移：旧版会把档位的游戏上限写进配置，导致切省电档后打游戏被压频。
  # 新版改为游戏上限独立，这里把历史遗留值清零一次，之后由面板单独设定。
  if [ "${COOL_INDEP:-0}" != 1 ]; then
    COOL_MAX=0; COOL_MID=0; COOL_INDEP=1
    sed -i 's/^COOL_MAX=.*/COOL_MAX=0/;s/^COOL_MID=.*/COOL_MID=0/' "$CONF" 2>/dev/null
    if grep -q '^COOL_INDEP=' "$CONF" 2>/dev/null; then
      sed -i 's/^COOL_INDEP=.*/COOL_INDEP=1/' "$CONF" 2>/dev/null
    else
      printf 'COOL_INDEP=1\n' >> "$CONF" 2>/dev/null
    fi
  fi
  [ -n "$COOL_AUTO" ] || COOL_AUTO=1
  [ -n "$COOL_HOT_MAX" ] || COOL_HOT_MAX=2841600
  # 日常（非游戏）大/中核上限：0 表示不限制，跟随硬件最大
  case "${CAP_MAX:-}" in ''|*[!0-9]*) CAP_MAX=0;; esac
  case "${CAP_MID:-}" in ''|*[!0-9]*) CAP_MID=0;; esac
  # 外置覆盖文件：/storage/emulated/0/Android/Alone_panel/custom_freq.conf
  # 只认 ENABLE / CAP_MAX / CAP_MID 三个键，用 awk 取值，不 source 用户文件（避免执行任意命令）。
  # 有覆盖时 CAP_OVR=1，面板据此停用下拉并注明来源，避免出现"面板改了却不生效"。
  CF_OVR=${CF_OVR:-/storage/emulated/0/Android/Alone_panel/custom_freq.conf}
  CAP_OVR=0
  if [ -f "$CF_OVR" ]; then
    _oe=$(awk -F= '/^[[:space:]]*ENABLE[[:space:]]*=/{v=$2;gsub(/[[:space:]]/,"",v);print v}' "$CF_OVR" 2>/dev/null | tail -1)
    if [ "$_oe" = 1 ]; then
      _ob=$(awk -F= '/^[[:space:]]*CAP_MAX[[:space:]]*=/{v=$2;gsub(/[[:space:]]/,"",v);print v}' "$CF_OVR" 2>/dev/null | tail -1)
      _om=$(awk -F= '/^[[:space:]]*CAP_MID[[:space:]]*=/{v=$2;gsub(/[[:space:]]/,"",v);print v}' "$CF_OVR" 2>/dev/null | tail -1)
      case "$_ob" in ''|*[!0-9]*) ;; *) CAP_MAX=$_ob; CAP_OVR=1;; esac
      case "$_om" in ''|*[!0-9]*) ;; *) CAP_MID=$_om; CAP_OVR=1;; esac
    fi
  fi
  # 换机型迁移：旧配置里是 8 Elite 的绝对值（大核 2.84GHz / 中核 2.23GHz），
  # 本机峰值不同就按同比例重算，避免把上限写到不存在的档位上。
  _pb=$(caps_peak big 2>/dev/null); _pm=$(caps_peak mid 2>/dev/null)
  case "$_pb" in ''|*[!0-9]*) _pb=0;; esac
  case "$_pm" in ''|*[!0-9]*) _pm=0;; esac
  if [ "$_pb" -gt 0 ] && [ "$_pb" -ne 4320000 ] && [ "${COOL_HOT_MAX:-0}" = 2841600 ]; then
    COOL_HOT_MAX=$(caps_pct big 66 2>/dev/null)
    sed -i "s/^COOL_HOT_MAX=.*/COOL_HOT_MAX=$COOL_HOT_MAX/" "$CONF" 2>/dev/null
  fi
  if [ "$_pm" -gt 0 ] && [ "$_pm" -ne 4320000 ] && [ "${COOL_HOT_MID:-0}" = 2227200 ]; then
    COOL_HOT_MID=$(caps_pct mid 52 2>/dev/null)
    sed -i "s/^COOL_HOT_MID=.*/COOL_HOT_MID=$COOL_HOT_MID/" "$CONF" 2>/dev/null
  fi
  [ -n "$COOL_HOT_MID" ] || COOL_HOT_MID=$(caps_pct mid 52 2>/dev/null)
  [ -n "$COOL_HOT_MID" ] || COOL_HOT_MID=2227200
  [ -n "$COOL_HOT_MAX" ] || COOL_HOT_MAX=$(caps_pct big 66 2>/dev/null)
  [ -n "$COOL_HOT_MAX" ] || COOL_HOT_MAX=2841600
  # 温度阈值内部统一按本机单位：配置里存的是毫摄氏度，机型直接给摄氏度时换算
  [ -n "$COOL_HOT_TEMP" ] || COOL_HOT_TEMP=88000
  [ -n "$COOL_COOL_TEMP" ] || COOL_COOL_TEMP=82000
  if [ "$TEMPU" = 1 ]; then
    case "$COOL_HOT_TEMP" in *000) COOL_HOT_TEMP=$((COOL_HOT_TEMP / 1000));; esac
    case "$COOL_COOL_TEMP" in *000) COOL_COOL_TEMP=$((COOL_COOL_TEMP / 1000));; esac
  fi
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
  [ -n "${PROFILE_PRESET:-}" ] || PROFILE_PRESET=1
  [ -n "$F_BLUR" ] || F_BLUR=0
  [ -n "$F_PRELOAD" ] || F_PRELOAD=0
  case "${ANIM_SCALE:-}" in 0.5|0.75|1) ;; *) ANIM_SCALE=0.5;; esac
  [ -n "$F_CPULOCK" ] || F_CPULOCK=0
  [ -n "$F_CPULOCK_AGGR" ] || F_CPULOCK_AGGR=0
  [ -n "$CPUFREQ_SHOW" ] || CPUFREQ_SHOW=0
  [ -n "$TEMP_ALERT" ] || TEMP_ALERT=80
  # 守护巡检节奏（老配置没有这两键：前台缺省 6s、息屏缺省 10s）
  case "${DAEMON_FG_NAP:-}" in ''|*[!0-9]*|0) DAEMON_FG_NAP=6;; esac
  case "${DAEMON_IDLE_NAP:-}" in ''|*[!0-9]*|0) DAEMON_IDLE_NAP=10;; esac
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

# 数值相等：cgroup 回读会带格式化尾巴（cpu.uclamp.max 写 50 读回 50.00），
# 字符串比较会把「已生效」判成未生效，这里按数值比。
num_eq(){ # a b
  awk -v a="$1" -v b="$2" 'BEGIN{
    if (a == "" || b == "") exit 1
    if (a !~ /^-?[0-9]+(\.[0-9]+)?$/ || b !~ /^-?[0-9]+(\.[0-9]+)?$/) exit 1
    d = a - b; if (d < 0) d = -d
    exit !(d < 0.0001)
  }'
}

# dex2oat 组定位：cpu 控制器在不同 ROM 上挂在不同目录
# （本机 HyperOS 挂在 /dev/cpuctl，AOSP 常见 /sys/fs/cgroup/cpu）。apply/restore/status 共用。
dex_dir(){
  local d
  for d in /dev/cpuctl/dex2oat /sys/fs/cgroup/cpu/dex2oat; do
    [ -e "$d/cpu.idle" ] && { printf '%s' "$d"; return 0; }
  done
  return 1
}

# ---- snapshot: lines "feature<TAB>kind<TAB>key<TAB>original_value" ----
snap_add(){ # feature kind key value  (first-write wins)
  local f="$1" k="$2" key="$3" v="$4" pat
  # 拒绝把系统命令失败输出当成"原值"写入快照（否则一键还原时会写回垃圾值）
  case "$v" in
    cmd:*|*"Failure calling service"*|*"Failed transaction"*|*"Exception occurred"*|*"Permission Denial"*|e:|n:*)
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

# ---- pm 快照（debloat / services）：是否已登记、来源集合、孤儿 ----
# 快照行：<feature>\tpm\t<pkg>\t<原状态 1 启用 / 0 打开精简前已禁用>
# 首写胜出：同一包只有一行，撤销按行清理 (kind,key) 即可整条移除。
snap_has_pkg(){ # feature pkg -> 0 已有该包快照行 / 1 没有
  [ -s "$SNAP/$1.kv" ] || return 1
  awk -F'\t' -v p="$2" '$2=="pm" && $3==p {f=1} END{exit !f}' "$SNAP/$1.kv" 2>/dev/null
}
snap_pm_pkgs(){ # [feature...] -> 快照里登记过的包名（去重）
  local f
  for f in ${*:-debloat services}; do
    [ -s "$SNAP/$f.kv" ] || continue
    awk -F'\t' '$2=="pm" && $3!="" {print $3}' "$SNAP/$f.kv" 2>/dev/null
  done | sort -u
}
keep_pkgs(){ # keep 白名单包名（配置 + keep.kv 残留）
  { for p in $MSG_WHITELIST; do [ -n "$p" ] && printf '%s\n' "$p"; done
    snap_keep_pkgs 2>/dev/null; } | sort -u
}
# 孤儿 = 当前被禁用 ∧ 不在 debloat/services 快照 ∧ 不在 keep 白名单。
# 只读：只用配置里的包清单去反推来源会把用户手动禁用的应用吞掉，所以只认快照。
orphan_pkgs(){ # -> 包名（每行一个）；0 = 读取成功，1 = pm 禁用列表读不到
  local out s k p
  out=$(pm list packages -d 2>/dev/null) || return 1
  [ -n "$out" ] || return 1
  s=" $(snap_pm_pkgs | tr '\n' ' ') "
  k=" $(keep_pkgs | tr '\n' ' ') "
  printf '%s\n' "$out" | sed 's/^package://' | while IFS= read -r p; do
    [ -n "$p" ] || continue
    case "$s" in *" $p "*) continue;; esac
    case "$k" in *" $p "*) continue;; esac
    printf '%s\n' "$p"
  done
  return 0
}
orphan_json(){ # -> {"count":N|null,"pkgs":[...],"note":"..."}；3 = 读不到（count=null）
  local out n=0 j='' p
  if ! out=$(orphan_pkgs); then
    printf '{"count":null,"pkgs":[],"note":"%s"}' "pm 禁用列表读取失败，无法判断"
    return 3
  fi
  for p in $out; do n=$((n + 1)); j="$j${j:+,}\"$(json_escape "$p")\""; done
  printf '{"count":%s,"pkgs":[%s],"note":"%s"}' "$n" "$j" "可能为用户手动禁用，未自动恢复"
  return 0
}

# ---- state readers ----
pkg_installed(){ pm path "$1" >/dev/null 2>&1; }
pkg_enabled(){ pm list packages -d "$1" 2>/dev/null | grep -q "package:$1$" && echo 0 || echo 1; }
wl_has(){ cmd deviceidle whitelist 2>/dev/null | grep -q ",$1," && echo 1 || echo 0; }
bucket_of(){ am get-standby-bucket "$1" 2>/dev/null | head -1; }
# appops 单 op 的输出形如「RUN_ANY_IN_BACKGROUND: allow; time=+1d2h ago」，
# 尾部的 `; time=...` 必须剥掉：剥不干净时快照里存成 `allow;`，还原回读拿到 `allow`，
# 逐字比对就永远判失败（报告里会出现「回读为 allow，期望 allow;」这种假失败）。
appops_norm(){ printf '%s' "$1" | sed 's/;.*$//; s/[[:space:]]*$//; s/^[[:space:]]*//'; }
appops_mode(){
  local out
  out=$(cmd appops get "$1" "$2" 2>/dev/null)
  case "$out" in
    *"No operations"*) appops_norm "$(printf '%s\n' "$out" | sed -n 's/.*Default mode:[[:space:]]*//p' | head -1)";;
    *) appops_norm "$(printf '%s\n' "$out" | head -1 | sed 's/^[^:]*:[[:space:]]*//' | awk '{print $1}')";;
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
      sub(/;.*$/,"",mode); gsub(/[ \t]+$/,"",mode);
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
# 设备支持的用户可选刷新率（>=60 的整数档，降序，空格分隔；如 "120 90 60"）
sf_rates(){
  dumpsys display 2>/dev/null | grep -m1 -o 'mSupportedRefreshRates=\[[^]]*\]' \
    | sed 's/^mSupportedRefreshRates=\[//; s/\]$//' | tr ',' '\n' \
    | sed 's/[[:space:]]//g; s/\..*//' \
    | awk '/^[0-9]+$/ && $1+0 >= 60 {a[$1+0]=1} END{for (k in a) print k}' \
    | sort -n -r | tr '\n' ' '
}
# 设备最高刷新率（游戏内用）；读不到时退回 120
sf_game_max(){ local r; r=$(sf_rates); r=${r%% *}; case "$r" in ''|*[!0-9]*) printf '120';; *) printf '%s' "$r";; esac; }
# 日常（非游戏）期望的 peak：auto → 设备最高；否则用户选定的 SF_RATE
sf_min_expect(){ if [ -z "${SF_RATE:-}" ] || [ "${SF_RATE:-auto}" = auto ]; then return 0; fi; printf '%s' "$SF_RATE"; } # 空=应为 null（自适应不钉下限）
sf_rate_expect(){ if [ -z "${SF_RATE:-}" ] || [ "${SF_RATE:-auto}" = auto ]; then sf_game_max; else printf '%s' "$SF_RATE"; fi; }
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
# 扫描 logcat 现有缓冲里输出最多的 tag（按条数降序，每行 "tag 条数"）
logtag_scan(){ # [N=20]
  local n="${1:-20}"
  case "$n" in ''|*[!0-9]*) n=20;; esac
  logcat -d -v brief 2>/dev/null | awk '
    { i=index($1,"/"); if (i>0) { t=substr($1,i+1); if (t!="" && t ~ /^[A-Za-z0-9_.-]+$/) c[t]++ } }
    END { for (t in c) printf "%d\t%s\n", c[t], t }' | sort -rn | head -n "$n" | awk '{printf "%s %s\n", $2, $1}'
}

# ---- 可信回读：只表达「能否读 / 读到什么」 ----
# 输出协议： v:<值> 读成功 / n: 本机无此节点或无读取手段 / e: 读取动作失败
# 与上面的取值函数区别：取值函数为“尽力取值”，失败时给空串；这里的空值必须可区分。
display_mode_state(){ # -> v:null | v:<WxH@R> | e:
  local raw rc v
  raw=$(cmd display get-user-preferred-display-mode 2>/dev/null); rc=$?
  [ "$rc" -eq 0 ] || { printf 'e:'; return 0; }
  [ -n "$raw" ] || { printf 'e:'; return 0; }
  case "$raw" in
    *null*) printf 'v:null'; return 0;;
    *"Exception"*|*"Failure"*|*"Error"*|*"Unknown"*) printf 'e:'; return 0;;
  esac
  v=$(printf '%s\n' "$raw" | head -1 | awk 'NF>=3{printf "%sx%s@%s", $(NF-2), $(NF-1), $NF}')
  case "$v" in *x*@*) printf 'v:%s' "${v%.*}";; *) printf 'e:';; esac
}
matchpref_state(){ # -> v:<0..3> | e:
  local raw rc v
  raw=$(cmd display get-match-content-frame-rate-pref 2>/dev/null); rc=$?
  [ "$rc" -eq 0 ] || { printf 'e:'; return 0; }
  v=$(printf '%s\n' "$raw" | sed -n 's/.*type: *\([0-9][0-9]*\).*/\1/p' | head -1)
  case "$v" in ''|*[!0-9]*) printf 'e:';; *) printf 'v:%s' "$v";; esac
}
logd_state(){ # -> v:<512K|1M|2M|...> | e:
  local v
  [ -n "$(logcat -g 2>/dev/null | head -1)" ] || { printf 'e:'; return 0; }
  v=$(logd_cur)
  case "$v" in ''|*[!0-9KM]*) printf 'e:';; *) printf 'v:%s' "$v";; esac
}
# prop 严格匹配：全量列举里按「[key]: [value]」定位。
# 三类失败分开：列举命令失败 / 输出为空 / 行格式不匹配 → 一律 e:，不得当成空值。
# 只有「列举可用且确实没有该键」才判为已删除（值等价于空串）。
# persist.* 属性删除：resetprop -d 只清内存，持久化存储里的值会在重启后复活；
# resetprop -p -d 才能同时清掉两边，但它要求内存态仍存在——若内存已被清、
# 只剩存储残留，先按 -P 读回复活内存再删。
prop_delete(){ # key
  local k="$1" _pv
  case "$k" in
    persist.*)
      if [ -z "$(getprop "$k" 2>/dev/null)" ]; then
        _pv=$("$RP" -P "$k" 2>/dev/null)
        [ -n "$_pv" ] && setprop "$k" "$_pv" 2>/dev/null
      fi
      "$RP" -p -d "$k" >/dev/null 2>&1
      ;;
    *) "$RP" -d "$k" >/dev/null 2>&1 ;;
  esac
}
# 读持久化存储：输出值；0=读取成功（空表示无持久化记录）/ 2=读取命令本身失败
persist_read(){ # key
  local _rpv _rprc
  _rpv=$("$RP" -P "$1" 2>/dev/null); _rprc=$?
  case "$_rprc" in
    0) printf '%s' "$_rpv"; return 0;;
    1) return 0;;
    *) return 2;;
  esac
}
# 刷新率类残留一次性交还系统默认：settings 六键 + display 用户指定模式 + 内容帧率匹配。
# 只在「这一项现在确实有值」时才删（与清理包同判据），返回值=清掉的项数。
# 为什么必须单列：刷新率是钉在系统 settings 里的，不属于重启即回落的内存态；
# 快照缺失（早期版本没记、被剪空）时如果不主动交还，卸载后屏幕会一直锁在模块写过的档位。
refresh_release_all(){ # -> 清掉的项数
  local _k _v _n=0
  # 交还刷新率时「强制满帧」必须一起失效：它会让 in_game 无条件返回 1，
  # 只要它还开着，daemon 下一轮就会把刚交还的 peak/secure 又锁回最高，
  # 用户看到的就是「关了功能/卸载了还在锁最高刷」。
  if [ "${F_GAMEFORCE:-0}" = 1 ]; then
    conf_set F_GAMEFORCE 0
    load_conf
  fi
  for _k in peak_refresh_rate min_refresh_rate plugin_refresh_rate thermal_limit_refresh_rate; do
    _v=$(settings get system "$_k" 2>/dev/null)
    case "$_v" in ''|null) ;; *) settings delete system "$_k" >/dev/null 2>&1; _n=$((_n + 1));; esac
  done
  for _k in user_refresh_rate miui_refresh_rate; do
    _v=$(settings get secure "$_k" 2>/dev/null)
    case "$_v" in ''|null) ;; *) settings delete secure "$_k" >/dev/null 2>&1; _n=$((_n + 1));; esac
  done
  _v=$(cmd display get-user-preferred-display-mode 2>/dev/null)
  case "$_v" in *null*|*None*|*none*|'') ;; *) cmd display clear-user-preferred-display-mode >/dev/null 2>&1; _n=$((_n + 1));; esac
  _v=$(cmd display get-match-content-frame-rate-pref 2>/dev/null | sed -n 's/.*type: *\([0-9][0-9]*\).*/\1/p')
  case "$_v" in ''|0) ;; *) cmd display set-match-content-frame-rate-pref 0 >/dev/null 2>&1; _n=$((_n + 1));; esac
  # SF 底层锁（1035 debug 模式）必须显式传负值才交还系统，否则关掉功能/卸载后
  # 屏幕还钉在锁过的那个刷新率上，用户看到的就是"关了还在锁"。
  if [ -f "$BASE/sf.locked" ]; then
    service call SurfaceFlinger 1035 i32 -1 >/dev/null 2>&1
    rm -f "$BASE/sf.locked" 2>/dev/null
    _n=$((_n + 1))
  fi
  printf '%s' "$_n"
}
# 删除结果回读：内存态与持久化存储（persist.*）都必须为空才算删净
prop_deleted(){ # key -> 0 已删净 / 1 仍有残留 / 2 读取失败
  local k="$1" _pv
  [ -z "$(getprop "$k" 2>/dev/null)" ] || return 1
  case "$k" in
    persist.*)
      _pv=$(persist_read "$k") || return 2
      [ -z "$_pv" ] || return 1
      ;;
  esac
  return 0
}
prop_read_state(){ # key -> v:<value> | e:
  local dump line v rc pv
  dump=$(getprop 2>/dev/null); rc=$?
  [ "$rc" -eq 0 ] || { printf 'e:'; return 0; }
  [ -n "$dump" ] || { printf 'e:'; return 0; }
  # 经 heredoc 交给 awk：mksh 下 printf 是外部命令，getprop 全量 dump（~150KB）当 argv 会 E2BIG
  line=$(awk -v p="[$1]: [" 'index($0,p)==1{print; exit}' <<EOF
$dump
EOF
)
  if [ -n "$line" ]; then
    v=${line#*"[$1]: ["}
    case "$v" in
      *']') v=${v%]};;
      *) printf 'e:'; return 0;;
    esac
  else
    v=''
  fi
  # persist.* 以持久化存储为重启后的真值：内存与存储不一致时输出两者，
  # 让「只改了内存」或「只删了内存」无法通过等值回读。
  case "$1" in
    persist.*)
      pv=$(persist_read "$1") || { printf 'e:'; return 0; }
      if [ "$pv" != "$v" ]; then
        printf 'v:%s|persist:%s' "$v" "$pv"
        return 0
      fi
      ;;
  esac
  printf 'v:%s' "$v"
}
# 批量读取多个 prop：一次 getprop 全量 dump，输出「key<TAB>value」行。
# 与 prop_read_state 的差别：这里只产出确实取到的键，dump 失败返回 1（调用方必须区分，
# 不能把「dump 失败」当成「这个键不存在」）。同一批 key 只 dump 一次。
prop_read_batch(){ # key... -> 0 已取到（结果可能为空）；1 dump 失败
  local dump
  [ $# -gt 0 ] || return 0
  dump=$(getprop 2>/dev/null) || return 1
  [ -n "$dump" ] || return 1
  # 经 heredoc 交给 awk：mksh 下 printf 是外部命令，getprop 全量 dump（~150KB）当 argv 会 E2BIG
  awk -v want=" $* " '
    { line=$0; sub(/\r$/,"",line)
      i=index(line, "]: [")
      if (i <= 0) next
      k=substr(line,1,i-1)
      if (substr(k,1,1)=="[") k=substr(k,2)
      v=substr(line,i+4)
      if (v !~ /\]$/) next
      v=substr(v,1,length(v)-1)
      if (index(want, " " k " ") == 0) next
      gsub(/\t/," ",v)
      print k "\t" v
    }' <<EOF
$dump
EOF
  return 0
}

appops_parse(){ # cmd appops get 原始输出 -> "OP=mode ..."
  printf '%s\n' "$1" | awk -F': ' '
    /^ *No operations/ {next}
    /^ *Default mode:/ {print "DEFAULT=" $2; next}
    NF>=2 && /^[A-Z_]+:/ {
      op=$1; mode=$2; gsub(/^[ \t]+|[ \t]+$/,"",op); gsub(/^[ \t]+|[ \t]+$/,"",mode);
      # 全量列举每行以「;」收尾（RUN_IN_BACKGROUND: allow;），取值必须去掉，
      # 否则回读永远对不上写入值，会被误判成未确认。
      sub(/;$/,"",mode);
      if(op!=""&&mode!="") print op"="mode;
    }' | tr '\n' ' '
}
# 单 op 严格探针（与 appops_read_state 的整包 dump 不同）：
#   v:<mode> 读到并归一化成功 / e: 命令级失败 / p: 输出无冒号或值不在归一化集合
# 整包 dump 的行尾是「mode; time=+1d2h」，不剥 time 段会导致回读永远对不上写入值。
appops_probe(){ # pkg op -> v:<mode> | e: | p:
  local out rc mode
  out=$(cmd appops get "$1" "$2" 2>/dev/null); rc=$?
  [ "$rc" -eq 0 ] || { printf 'e:'; return 0; }
  [ -n "$out" ] || { printf 'p:'; return 0; }
  case "$out" in
    *Exception*|*Failure*|*Error*|*"not found"*|*"unknown package"*) printf 'e:'; return 0;;
  esac
  case "$out" in *:*) ;; *) printf 'p:'; return 0;; esac
  mode=$(printf '%s\n' "$out" | head -1 | sed 's/^[^:]*:[[:space:]]*//; s/;.*$//; s/[[:space:]]*$//')
  case "$mode" in
    allow|ignore|deny|default|ask|foreground) printf 'v:%s' "$mode" ;;
    *) printf 'p:' ;;
  esac
}
# 底层探针命令本身能不能跑：0 能（失败只可能来自解析，判 parse_fail）；1 不能（probe_err）
rst_probe_cmd(){ # kind key -> 0/1
  case "$1" in
    setting_sys) settings get system "$2" >/dev/null 2>&1 ;;
    setting_sec) settings get secure "$2" >/dev/null 2>&1 ;;
    prop) getprop >/dev/null 2>&1 || return 1; case "$2" in persist.*) [ -x "$RP" ] || return 1;; esac ;;
    sysfs|shares|idle|uclamp) [ -r "$2" ] ;;
    sysfsmax) [ -r "$2" ] ;;
    pm) pm list packages >/dev/null 2>&1 ;;
    appops) cmd appops get "${2%/*}" "${2#*/}" >/dev/null 2>&1 ;;
    wl) cmd deviceidle whitelist >/dev/null 2>&1 ;;
    bucket) am get-standby-bucket "$2" >/dev/null 2>&1 ;;
    displaymode) cmd display get-user-preferred-display-mode >/dev/null 2>&1 ;;
    matchpref) cmd display get-match-content-frame-rate-pref >/dev/null 2>&1 ;;
    logd) logcat -g >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}
appops_read_state(){ # pkg op -> v:<mode> | e:
  local out
  out=$(cmd appops get "$1" 2>/dev/null) || { printf 'e:'; return 0; }
  [ -n "$out" ] || { printf 'e:'; return 0; }
  case "$out" in
    *"Exception"*|*"Failure"*|*"Error"*|*"not found"*|*"unknown package"*) printf 'e:'; return 0;;
  esac
  printf 'v:%s' "$(appops_get "$(appops_parse "$out")" "$2")"
}
pm_read_state(){ # pkg -> v:1 启用 / v:0 禁用 / v:absent 已卸载 / e: 命令失败
  local all
  all=$(pm list packages 2>/dev/null) || { printf 'e:'; return 0; }
  [ -n "$all" ] || { printf 'e:'; return 0; }
  printf '%s\n' "$all" | grep -q "^package:$1$" || { printf 'v:absent'; return 0; }
  if pm list packages -d 2>/dev/null | grep -q "^package:$1$"; then printf 'v:0'; else printf 'v:1'; fi
}
wl_read_state(){ # pkg -> v:1 在白名单 / v:0 不在 / e:
  local out rc
  out=$(cmd deviceidle whitelist 2>/dev/null); rc=$?
  [ "$rc" -eq 0 ] || { printf 'e:'; return 0; }
  printf '%s\n' "$out" | grep -q ",$1," && { printf 'v:1'; return 0; }
  # 列表为空时无法区分“系统没有任何白名单”和“命令没输出”，按未确认处理
  [ -n "$out" ] || { printf 'e:'; return 0; }
  printf 'v:0'
}
bucket_read_state(){ # pkg -> v:<bucket> | e:
  local v
  v=$(am get-standby-bucket "$1" 2>/dev/null | head -1 | tr -d ' ')
  case "$v" in ''|*[!0-9]*) printf 'e:';; *) printf 'v:%s' "$v";; esac
}
# PSI 读不到（节点缺失/无 avg10）时输出空串，由调用方转 null——不在这里写 0：
# 0 表示"真的没有压力"，与"读不到"必须区分。
psi_some(){ local v; v=$(head -1 "/proc/pressure/$1" 2>/dev/null | grep -oE 'avg10=[0-9.]+' | head -1 | cut -d= -f2); printf '%s' "$v"; }
psi_full(){ local v; v=$(sed -n 2p "/proc/pressure/$1" 2>/dev/null | grep -oE 'avg10=[0-9.]+' | head -1 | cut -d= -f2); printf '%s' "$v"; }

valid_token(){ case "$1" in *[!A-Za-z0-9._-]*|'') return 1;; *) return 0;; esac; }
# 旧保活包名快照（仅用于迁移时清理历史配置）
snap_keep_pkgs(){ [ -f "$SNAP/keep.kv" ] && awk -F'\t' '{split($3,a,"/"); print a[1]}' "$SNAP/keep.kv" | sort -u; }
# 所有进入 message whitelist / 临时保护快照的包名（用于迁移与还原）
# 前台包名：优先焦点窗口（mCurrentFocus），焦点被系统浮层/状态栏占住时退到
# mFocusedApp，再退到 ActivityTaskManager 的 mResumedActivity。三条都读不到才返回空。
# 取形如 com.pkg/com.pkg.Activity 的 token，返回斜杠前的包名。
# 不依赖 " u0 " 这种前缀：不同 ROM（ColorOS/OneUI/AOSP）这一段的写法不一样，
# 老写法在这类机器上会匹配不到，直接导致"识别不到前台/进游戏不提频"。
fg_token_pkg(){ grep -o '[A-Za-z0-9_][A-Za-z0-9_.]*/[A-Za-z0-9_.$]*' | head -1 | cut -d/ -f1; }
# 大输出服务统一入口：只取命中的那一行，绝不把整份 dumpsys 落进变量。
# 整份 window dump 有 100KB+，作为 printf 参数会触发 "Argument list too long"
# （Android 上实测会报），结果就是明明有焦点却读成"不存在"。
# 先带 -t 超时跑，命中为空再退回不带 -t 的裸 dumpsys（部分 ROM 不认 -t）。
dmpg(){ # "service" pattern [timeout]
  local _t="${3:-6}" _o
  _o=$(dumpsys -t "$_t" $1 2>/dev/null | grep -m1 "$2" 2>/dev/null)
  [ -n "$_o" ] && { printf '%s\n' "$_o"; return 0; }
  dumpsys $1 2>/dev/null | grep -m1 "$2" 2>/dev/null
}
# 本机实测可用的前台取法，落 $BASE/fg.mode，避免每轮都从头试
fg_mode(){ cat "$BASE/fg.mode" 2>/dev/null || echo auto; }
fg_pkg(){
  local m p
  m=$(fg_mode)
  case "$m" in
    focus)   p=$(dmpg window 'mCurrentFocus=' | fg_token_pkg); [ -n "$p" ] && { printf '%s\n' "$p"; return 0; };;
    resumed) p=$(dmpg activity 'ResumedActivity' | fg_token_pkg); [ -n "$p" ] && { printf '%s\n' "$p"; return 0; };;
    top)     p=$(dmpg "activity top" 'ACTIVITY' | fg_token_pkg); [ -n "$p" ] && { printf '%s\n' "$p"; return 0; };;
  esac
  p=$(dmpg window 'mCurrentFocus=' | fg_token_pkg)
  [ -n "$p" ] && { printf '%s\n' "$p"; return 0; }
  p=$(dmpg window 'mFocusedApp=' | fg_token_pkg)
  [ -n "$p" ] && { printf '%s\n' "$p"; return 0; }
  p=$(dmpg activity 'ResumedActivity' | fg_token_pkg)
  [ -n "$p" ] && { printf '%s\n' "$p"; return 0; }
  dmpg "activity top" 'ACTIVITY' | fg_token_pkg
}
# 启动时探一次：把本机真实可用的前台字段打印到日志，换机型排障不用再猜字段名
fg_probe(){
  local _f _fa _r _t _mode _sz
  _sz=$(dumpsys -t 6 window 2>/dev/null | wc -c)
  _f=$(dmpg window 'mCurrentFocus=' | fg_token_pkg)
  _fa=$(dmpg window 'mFocusedApp=' | fg_token_pkg)
  _r=$(dmpg activity 'ResumedActivity' | fg_token_pkg)
  _t=$(dmpg "activity top" 'ACTIVITY' | fg_token_pkg)
  if [ -n "$_f" ]; then _mode=focus
  elif [ -n "$_r" ]; then _mode=resumed
  elif [ -n "$_t" ]; then _mode=top; fi
  [ -n "$_mode" ] && printf '%s\n' "$_mode" > "$BASE/fg.mode"
  printf 'focus probe: focus=%s focused=%s resumed=%s top=%s mode=%s windowBytes=%s\n' \
    "${_f:-无}" "${_fa:-无}" "${_r:-无}" "${_t:-无}" "${_mode:-无}" "${_sz:-0}"
}
# 悬浮窗（应用侧边栏、游戏内弹窗、通知浮层）会抢 mCurrentFocus，但不会改变
# Resumed Activity 所在的 task。做游戏判定时必须回落到 Resumed 再判一次，
# 否则"侧边栏一出来就当成退出游戏"，游戏内 120Hz 会被自己改回日常档。
resumed_pkg(){
  local p
  p=$(dmpg activity 'ResumedActivity' | fg_token_pkg)
  [ -n "$p" ] && { printf '%s\n' "$p"; return 0; }
  dmpg "activity top" 'ACTIVITY' | fg_token_pkg
}
# 温控档位：wide（配置的宽档）/ guard（温度护档）
cool_step(){ cat "$BASE/cool.step" 2>/dev/null || echo wide; }
# 护档不得高于宽档（例如均衡/省电档的宽档本来就比护档低）
# 把目标频率对齐到该簇实际可用的最高档（<=目标），避免写进不存在的频率
cap_align(){ # policy dir, target
  local d="$1" t="$2" f best=0 cm
  [ -d "$d" ] || { printf '%s' "$t"; return 0; }
  for f in $(cat "$d/scaling_available_frequencies" 2>/dev/null); do
    case "$f" in ''|*[!0-9]*) continue;; esac
    [ "$f" -le "$t" ] && [ "$f" -gt "$best" ] && best=$f
  done
  if [ "$best" -gt 0 ]; then printf '%s' "$best"; return 0; fi
  cm=$(cat "$d/cpuinfo_max_freq" 2>/dev/null)
  case "$cm" in ''|*[!0-9]*) printf '%s' "$t";; *) printf '%s' "$cm";; esac
}
cap_big_now(){ case "${CAP_MAX:-0}" in ''|0|*[!0-9]*) echo 0;; *) cap_align "$CPUD_BIG" "$CAP_MAX";; esac; }
cap_mid_now(){ case "${CAP_MID:-0}" in ''|0|*[!0-9]*) echo 0;; *) cap_align "$CPUD_MID" "$CAP_MID";; esac; }
# 护档取「宽档下一档」：宽档设了上限时，护档必须比它更低，否则"再压一档"等于升频
cool_down_one(){ # dir cur
  local d="$1" cur="$2" best=0 f
  case "$cur" in ''|*[!0-9]*|0) printf 0; return 0;; esac
  for f in $(cat "$d/scaling_available_frequencies" 2>/dev/null); do
    case "$f" in ''|*[!0-9]*) continue;; esac
    [ "$f" -lt "$cur" ] && [ "$f" -gt "$best" ] && best=$f
  done
  printf '%s' "$best"
}
cool_big_now(){
  # COOL_MAX=0 表示常态不额外限制；护档只要设了温度上限就照常生效
  local c="${COOL_MAX:-0}" h="${COOL_HOT_MAX:-0}"
  case "$c" in ''|*[!0-9]*) c=0;; esac
  case "$h" in ''|*[!0-9]*) h=0;; esac
  if [ "$(cool_step)" = guard ] && [ "$h" -gt 0 ]; then
    [ "$c" -gt 0 ] && [ "$h" -ge "$c" ] && h=$(cool_down_one "$CPUD_BIG" "$c")
    [ "$h" -gt 0 ] && { echo "$h"; return 0; }
  fi
  echo "$c"
}
cool_mid_now(){
  local c="${COOL_MID:-0}" h="${COOL_HOT_MID:-0}"
  case "$c" in ''|*[!0-9]*) c=0;; esac
  case "$h" in ''|*[!0-9]*) h=0;; esac
  if [ "$(cool_step)" = guard ] && [ "$h" -gt 0 ]; then
    [ "$c" -gt 0 ] && [ "$h" -ge "$c" ] && h=$(cool_down_one "$CPUD_MID" "$c")
    [ "$h" -gt 0 ] && { echo "$h"; return 0; }
  fi
  echo "$c"
}
cool_set_step(){ printf '%s\n' "$1" > "$BASE/cool.step.tmp" 2>/dev/null && mv "$BASE/cool.step.tmp" "$BASE/cool.step"; }
# 档位预设落盘：只按各自的档位比例算自己那一套上限，两套互不覆盖。
# 全部是相对本机簇峰值的百分比，运行时折算再吸附到本机可用档，跨机型通用。
preset_write_daily(){ # 日常 big% mid%
  local _b=0 _m=0
  case "${1:-0}" in ''|*[!0-9]*|0) ;; *) _b=$(caps_pct big "$1" 2>/dev/null);; esac
  case "${2:-0}" in ''|*[!0-9]*|0) ;; *) _m=$(caps_pct mid "$2" 2>/dev/null);; esac
  case "$_b" in ''|*[!0-9]*) _b=0;; esac
  case "$_m" in ''|*[!0-9]*) _m=0;; esac
  conf_set CAP_MAX "$_b"; conf_set CAP_MID "$_m"
  printf '%s\n' "$PROFILE" > "$BASE/preset.mark" 2>/dev/null
  return 0
}
preset_write_game(){ # 游戏 big% mid%
  local _g=0 _h=0
  case "${1:-0}" in ''|*[!0-9]*|0) ;; *) _g=$(caps_pct big "$1" 2>/dev/null);; esac
  case "${2:-0}" in ''|*[!0-9]*|0) ;; *) _h=$(caps_pct mid "$2" 2>/dev/null);; esac
  case "$_g" in ''|*[!0-9]*) _g=0;; esac
  case "$_h" in ''|*[!0-9]*) _h=0;; esac
  conf_set COOL_MAX "$_g"; conf_set COOL_MID "$_h"
  conf_set COOL_INDEP 1
  printf '%s\n' "$GPROFILE" > "$BASE/gamepreset.mark" 2>/dev/null
  return 0
}
# 新装 / 从旧版升级上来时（没有档位标记，且四套上限都还是 0）按当前档位补算一次；
# 手动设过上限的不动，避免覆盖用户自己的值。
preset_reconcile(){
  local _pm _gm _d _g
  # 日常：没有日常档位标记、且两个日常上限都还是 0 时，按 PROFILE 补算
  _pm=$(cat "$BASE/preset.mark" 2>/dev/null)
  if [ "$_pm" != "$PROFILE" ]; then
    if [ "${CAP_MAX:-0}" = 0 ] && [ "${CAP_MID:-0}" = 0 ]; then
      _d=$(pcts_daily "$PROFILE"); set -- $_d
      preset_write_daily "$1" "$2"
    else
      # 手调过的值不动，只把标记写上，避免每次开机都重算一遍
      printf '%s\n' "$PROFILE" > "$BASE/preset.mark" 2>/dev/null
    fi
  fi
  # 游戏：完全独立的一条判断，日常怎么切都不会碰这一套
  _gm=$(cat "$BASE/gamepreset.mark" 2>/dev/null)
  if [ "$_gm" != "$GPROFILE" ]; then
    if [ "${COOL_MAX:-0}" = 0 ] && [ "${COOL_MID:-0}" = 0 ]; then
      _g=$(pcts_game "$GPROFILE"); set -- $_g
      preset_write_game "$1" "$2"
    else
      printf '%s\n' "$GPROFILE" > "$BASE/gamepreset.mark" 2>/dev/null
    fi
  fi
  load_conf
}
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
  local f v m='' n=0 tries=0
  while [ "$tries" -lt 2 ]; do
    tries=$((tries + 1))
    [ -s "$CPU_ZONES" ] || cpu_zones_refresh
    m=''; n=0
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      [ -r "$f/temp" ] || continue
      n=$((n + 1))
      read -r v < "$f/temp" 2>/dev/null
      case "$v" in ''|*[!0-9]*) continue;; esac
      if [ -z "$m" ] || [ "$v" -gt "$m" ]; then m=$v; fi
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
# 内置游戏清单：面板勾选的 GAME_PKGS 之外，再认 data/games.list 里的大名单（一行一个包名）
GAMES_FILE=$MODDIR/data/games.list
GAMES_EXT=''
if [ -s "$GAMES_FILE" ]; then
  GAMES_EXT=$(grep -v '^[#[:space:]]*$' "$GAMES_FILE" 2>/dev/null | grep -v '^#' | tr '/' ' ' | tr '\n' ' ')
fi
game_known(){ # pkg -> 0 命中（勾选清单或内置清单）
  list_has "$GAME_PKGS" "$1" && return 0
  [ -n "$GAMES_EXT" ] && list_has "$GAMES_EXT" "$1" && return 0
  return 1
}
# 真机踩过：壳 APP 自己的包名被应用选择器写进了游戏名单（GAME_PKGS），于是每次
# 打开 APP 看状态，前台包名就命中"游戏"，apply_sf 走游戏分支把 peak/secure 写成
# 设备最高刷新率，省电档锁的 60 就被顶成 120，回读永远是 120Hz —— 看着像"没生效"。
# 所以判定前必须先把宿主/面板类包名排掉，不能只依赖名单干净。
in_game(){
  # 手动「强制满帧」（F_GAMEFORCE）：不管前台是谁、名单有没有命中，一律按游戏处理。
  # 用户实际遇到的场景：某个游戏已经加进名单，但固件报的前台包名跟名单写的不一样
  # （渠道包/分包/启动器包，或者干脆取不到前台包名），后台永远认不出游戏模式，
  # 名单加了也白加。这个开关就是那条兜底的路 —— 打开就锁本机最高刷新率，
  # 退出与否都不回落，直到手动关掉。
  [ "${F_GAMEFORCE:-0}" = 1 ] && { echo 1; return 0; }
  local p; p=$(fg_pkg)
  [ -n "$p" ] || { echo 0; return 0; }
  fg_is_panel "$p" && { echo 0; return 0; }
  game_known "$p" && echo 1 || echo 0
}
# 面板宿主包名：呼出面板看状态时前台会变成这些，不能当成"退出游戏"
# 游戏加速/游戏中心浮层会抢焦点，一并按"面板"处理，不能算退出游戏。
# 第三方小窗（如豆包）不写进这里：它既可能是小窗、也可能是全屏，硬忽略会让
# 全屏使用它时游戏后台仍锁最高刷新率。那种情况交给 game_visible 判可见性。
FG_IGNORE_PKGS='me.weishu.kernelsu com.chenshen.alonepanel com.alone.voice com.android.shell com.android.systemui com.termux com.miui.gamebooster com.xiaomi.gamecenter com.android.documentsui'
fg_is_panel(){ case " ${FG_IGNORE_PKGS} " in *" $1 "*) return 0;; esac; return 1; }
# 游戏窗口是否仍然可见：小窗/浮层盖在上面时游戏的 ActivityRecord 仍 visible=true，
# 这种遮挡不该算"退出游戏"；全屏切到别的应用时游戏变不可见，才算真的退出。
game_visible(){ # pkg -> 0 该包仍有 visible=true 的 ActivityRecord
  local p="${1:-}"
  [ -n "$p" ] || return 1
  { dumpsys -t 6 activity 2>/dev/null | grep -A12 "ActivityRecord{[^}]* ${p}/" | grep -q 'visible=true' \
    || dumpsys activity 2>/dev/null | grep -A12 "ActivityRecord{[^}]* ${p}/" | grep -q 'visible=true'; } && return 0
  # 兜底：部分机型 activities 不带 visible 字段，改看窗口是否在屏上
  { dumpsys -t 6 window 2>/dev/null | grep -A8 "${p}/" | grep -q 'isOnScreen=true' \
    || dumpsys window 2>/dev/null | grep -A8 "${p}/" | grep -q 'isOnScreen=true'; } && return 0
  return 1
}
# 游戏内是否要锁刷新率：日常刷新率开关关了，也不能让游戏锁帧跟着失效
sf_game_lock_on(){ [ "${F_SF:-0}" = 1 ] && return 0; [ "${F_GAME:-0}" = 1 ] && return 0; [ "${F_GAMEFORCE:-0}" = 1 ] && return 0; return 1; }

# 游戏策略是否生效：游戏锁帧（看名单）与强制满帧（不看名单）任一开着即可。
game_mode_on(){ [ "${F_GAME:-0}" = 1 ] && return 0; [ "${F_GAMEFORCE:-0}" = 1 ] && return 0; return 1; }

# 游戏进程轻量探测：/proc/pid/comm 只保留 15 字符，pidof 用全包名会永远匹配不到
# （com.tencent.tmgp.sgame -> com.tencent.tmg），所以按包名前 15 字符建表再撞 ps 的 NAME。
GAMES_COMM=$BASE/games.comm
game_comm_file(){
  if [ -s "$GAMES_COMM" ] && [ -s "$GAMES_FILE" ] \
     && [ ! "$GAMES_FILE" -nt "$GAMES_COMM" ]; then return 0; fi
  { for __p in $GAME_PKGS $GAMES_EXT; do printf '%s\n' "$__p" | cut -c1-15; done; } \
    | grep -v '^$' | sort -u > "$GAMES_COMM.tmp" 2>/dev/null \
    && mv -f "$GAMES_COMM.tmp" "$GAMES_COMM" 2>/dev/null
  [ -s "$GAMES_COMM" ]
}
game_proc_running(){
  game_comm_file || return 1
  ps -A -o NAME 2>/dev/null | grep -qF -f "$GAMES_COMM"
}
valid_list(){ local t; for t in $1; do valid_token "$t" || return 1; done; return 0; }
list_has(){ case " $1 " in *" $2 "*) return 0;; *) return 1;; esac; }
list_add(){ list_has "$1" "$2" && printf '%s' "$1" || printf '%s %s' "$1" "$2"; }
list_del(){ local t out=''; for t in $1; do [ "$t" = "$2" ] || out="$out $t"; done; printf '%s' "${out# }"; }
# Lifecycle helpers are shared by CLI, status and daemon.
# 先确认库文件在：缺了就直接说人话，别抛 sh 的 "can't open ... No such file or directory"
if [ ! -s "$MODDIR/scripts/daemon_lib.sh" ]; then
  printf '模块文件不完整：缺 scripts/daemon_lib.sh（多半是上次在线安装没铺全）。\n到「调试 → 版本更新」点一次「确认安装」重新铺即可；铺完会自动重启后台服务，不用重启手机。\n' >&2
  exit 1
fi
. "$MODDIR/scripts/daemon_lib.sh"
