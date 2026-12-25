#!/system/bin/sh
# Alone_panel - CLI dispatcher (used by WebUI via ksu.exec and by service.sh)
# Android mksh 会对外部命令关闭手工打开的 fd：op_lock 用 fd 8 做 flock，
# 在 mksh 下会永远拿不到锁（误报 busy）。有 busybox 时统一切到 ash 再跑。
if [ -n "${KSH_VERSION:-}" ] && [ -x /data/adb/ksu/bin/busybox ]; then
  exec /data/adb/ksu/bin/busybox ash "$0" "$@"
fi
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
export MODDIR
# 高频只读命令短路：直接 exec 对应脚本，避免每次 source apply/restore（降低轮询开销）
case "${1:-}" in
  applist)
    exec sh "$MODDIR/scripts/applist.sh";;
  devname)
    # 欢迎页只取机型名：单次 getprop 链，毫秒级，不触发 status.sh 全量采集
    for _dnp in ro.product.marketname ro.product.odm.marketname ro.product.vendor.marketname ro.config.marketing_name ro.product.model; do
      _dnv=$(getprop "$_dnp" 2>/dev/null)
      [ -n "$_dnv" ] && { printf '%s' "$_dnv"; exit 0; }
    done
    printf 'Android'
    exit 0;;
  cpupage)
    shift; exec sh "$MODDIR/scripts/cpupage.sh" "$@";;
  cpufreq)
    case "${2:-list}" in
      live|json) shift; exec sh "$MODDIR/scripts/cpufreq.sh" "$@";;
    esac;;
esac
. "$MODDIR/scripts/util.sh"
. "$MODDIR/scripts/apply.sh"
. "$MODDIR/scripts/restore.sh"
load_conf

feat_of(){ case "$1" in F_SF) echo sf;; F_SMART) echo smart;; F_DEBLOAT) echo debloat;; F_WALT) echo walt;; F_SERVICES) echo services;; F_KEEPALIVE) echo keep;; F_DEX2OAT) echo dex;; F_LOGS) echo logs;; F_GAME) echo game;; F_COOL) echo cool;; F_CPUFREQ) echo cpufreq;; esac; }
key_of(){ case "$1" in sf) echo F_SF;; smart) echo F_SMART;; debloat) echo F_DEBLOAT;; walt) echo F_WALT;; services) echo F_SERVICES;; keep) echo F_KEEPALIVE;; dex) echo F_DEX2OAT;; logs) echo F_LOGS;; game) echo F_GAME;; cool) echo F_COOL;; cpufreq) echo F_CPUFREQ;; esac; }

# 布尔项打开：先 apply 再落配置（0/2/3 才置 1；1 时配置保持原值并返回 1）。
# 整套策略与 `set F_* 1` 共用这一条路径，不另造批量逻辑。
# 输出（最后一行是失败原因）留在 FEAT_ON_OUT，供调用方写日志。
FEAT_ON_OUT=''
FEAT_OUT_TAIL=''
# 在【当前 shell】里跑单项 apply：不能用 $(...) 包，否则 AP_OK/AP_SKIP/AP_UNSURE/AP_FAIL
# 都只在子 shell 里累加，apply.last 会写成 0/0/0/0（四态计数整体失真）。
_feat_run(){ # feature -> 四态；输出落 $FEAT_ON_OUT
  local f="$1" _rc
  FEAT_ON_OUT="$BASE/.apply.out.$$"
  : > "$FEAT_ON_OUT" 2>/dev/null
  apply_feature "$f" > "$FEAT_ON_OUT" 2>&1
  _rc=$?
  FEAT_OUT_TAIL=$(tail -n 1 "$FEAT_ON_OUT" 2>/dev/null)
  rm -f "$FEAT_ON_OUT" 2>/dev/null
  FEAT_ON_OUT=$FEAT_OUT_TAIL
  return "$_rc"
}
feat_on_one(){ # feature -> 四态码 0/1/2/3
  local f="$1" k _rc
  k=$(key_of "$f")
  [ -n "$k" ] || { FEAT_ON_OUT="unknown feature: $f"; echo "$FEAT_ON_OUT" >&2; return 2; }
  _feat_run "$f"; _rc=$?
  ap_feat_note "$f" "$_rc"
  case "$_rc" in
    0|2|3) conf_set "$k" 1; load_conf;;
  esac
  return "$_rc"
}

# 开机应用结果留痕：module_status 读这个文件，保证"没做成"在面板上看得见
boot_state_write(){ # state [detail]
  mkdir -p "$BASE" 2>/dev/null
  {
    printf 'state=%s\n' "$1"
    printf 'detail=%s\n' "${2:-}"
    printf 'at=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
  } > "$BASE/boot.apply.state.tmp.$$" 2>/dev/null && mv "$BASE/boot.apply.state.tmp.$$" "$BASE/boot.apply.state" 2>/dev/null
  return 0
}

# 参数类键：值先落到系统并回读，才允许写进配置；返回 1 时配置回滚到原值。
# 说明：apply_feature 一律从配置读值，所以这里必须先把新值放进配置才能下发；
# 语义上仍是「apply 决定配置是否落地」——写入失败（1）回滚，0/2/3 才保留。
param_apply(){ # key newvalue feature label suffix [keep] [keepconf]  keep=n 沿用已累计四态；keepconf=1 写入失败也不回滚配置
  local _pk="$1" _pv="$2" _pf="$3" _pnm="$4" _psx="$5" _pold _prc _kc="${7:-}"
  eval "_pold=\${$_pk}"
  conf_set "$_pk" "$_pv"; load_conf
  [ "${6:-}" = n ] || ap_result_reset
  apply_feature "$_pf" >/dev/null 2>&1; _prc=$?
  AP_ACC=$_prc
  ap_feat_note "$_pf" "$_prc"
  ap_flush "set-$_pk"
  case "$_prc" in
    0) oplog "${_pnm}：已设为 ${_pv}${_psx}，回读确认";;
    2) oplog "${_pnm}：已设为 ${_pv}${_psx}（无适用项，未修改系统）";;
    3) oplog "${_pnm}：已设为 ${_pv}${_psx}，但回读未确认";;
    *)
      if [ "$_kc" = 1 ]; then
        # 内核拒绝写入的项（如 idle 组接管下的 cpu.shares）不回滚配置：
        # 配置代表「期望状态」，守护会在条件满足时重放，回滚会让面板与预期不一致
        oplog "${_pnm}：写入未成功，配置保留为 ${_pv}${_psx}（系统侧未确认），见调试日志"
      else
        conf_set "$_pk" "$_pold"; load_conf
        oplog "${_pnm}：应用失败，配置已回滚为 ${_pold}（${_pv} 未生效），见调试日志"
        printf 'apply failed\n' >&2
        return 1
      fi;;
  esac
  return 0
}

daemon_start(){ daemon_launch; watchdog_launch >/dev/null 2>&1 || true; }
daemon_stop(){ daemon_halt; }
# 只标记缓存过期，等面板打开/手动刷新时再按需生成完整状态
cache_refresh(){ rm -f "$BASE/status.cache"; }
watchdog_start(){ watchdog_launch; }
watchdog_stop(){ watchdog_halt; }
# 写操作统一入口：拿不到锁就明确拒绝，绝不排队等待（重复点击不会并发执行）
op_begin(){ # action
  local _b_a _b_p
  if ! op_lock_acquire "${1:-op}"; then
    _b_a=$(op_lock_action); _b_p=$(op_lock_pid)
    oplog "操作未执行：已有操作在进行（${_b_a:-未知} pid=${_b_p:-?}）"
    printf 'busy:%s\n' "${_b_a:-unknown}" >&2
    exit 3
  fi
  trap 'op_lock_release' EXIT
  trap 'op_lock_release; exit 143' TERM
  trap 'op_lock_release; exit 130' INT
}
migrate_apply(){
  [ -f "$BASE/msgwl.migrate.need" ] || return 0
  local p
  for p in $(snap_keep_pkgs); do
    list_has "$MSG_WHITELIST" "$p" || wl_revoke_pkg "$p"
  done
  rm -f "$BASE/msgwl.migrate.need" "$BASE/common.cache" "$BASE/keep_all" "$BASE/status.cache"
  [ "$F_KEEPALIVE" = 1 ] && { [ -n "$MSG_WHITELIST" ] && apply_keep; }
  log "migrate applied: msgwl=$MSG_WHITELIST"
}
migrate_apply

cmd="${1:-status}"; shift 2>/dev/null
case "$cmd" in
  status)
    if [ "${1:-}" = fresh ]; then FORCE_FRESH=1; export FORCE_FRESH; fi
    sh "$MODDIR/scripts/status.sh";;
  orphans)
    # 只读：当前被禁用、但不在 debloat/services 快照、也不在 keep 白名单的应用。
    # 不取操作锁、不写任何文件、绝不 enable 这些包（来源无法确认，可能为用户手动禁用）。
    orphan_json
    exit $?;;
  applist) exec sh "$MODDIR/scripts/applist.sh";;
  msgwl)
    sub="${1:-}"; p="${2:-}"
    case "$sub" in
      add)
        valid_token "$p" || { echo "bad pkg"; exit 2; }
        pkg_installed "$p" || { echo "not installed"; exit 2; }
        list=$(list_add "$MSG_WHITELIST" "$p")
        conf_set MSG_WHITELIST "\"$list\""
        load_conf
        if [ "$F_KEEPALIVE" = 1 ]; then
          ap_result_reset
          wl_grant_one "$p"; _rrc=$?
          AP_ACC=$_rrc
          ap_feat_note keep "$_rrc"; ap_flush msgwl-add
          case "$_rrc" in
            0) oplog "消息白名单：已加入 ${p}，回读确认";;
            2) oplog "消息白名单：${p} 无适用项，未修改系统";;
            3) oplog "消息白名单：已加入 ${p}，回读未确认";;
            *) oplog "消息白名单：加入 ${p} 失败，见 apply.result.log";;
          esac
        else
          oplog "消息白名单：已加入 ${p}（总开关未开启，未下发）"
        fi
        cache_refresh;;
      remove)
        valid_token "$p" || { echo "bad pkg"; exit 2; }
        if [ -f "$GAME_TEMP_PKG" ] && [ "$(cat "$GAME_TEMP_PKG" 2>/dev/null)" = "$p" ]; then
          rm -f "$GAME_TEMP_PKG" "$GAME_TEMP_UNTIL"
        fi
        ap_result_reset
        wl_revoke_pkg "$p"; _rrc=$?
        AP_ACC=$_rrc
        ap_feat_note keep "$_rrc"; ap_flush msgwl-remove
        if [ "$_rrc" = 1 ]; then
          oplog "消息白名单：恢复 ${p} 失败，配置未修改，请查看 apply.result.log"
          printf 'restore failed\n' >&2
          exit 1
        fi
        list=$(list_del "$MSG_WHITELIST" "$p")
        conf_set MSG_WHITELIST "\"$list\""
        load_conf
        case "$_rrc" in
          0) oplog "消息白名单：已移除 ${p}，回读确认已恢复系统默认";;
          2) oplog "消息白名单：已移除 ${p}（无适用项，未修改系统）";;
          *) oplog "消息白名单：已移除 ${p}，回读未确认";;
        esac
        cache_refresh;;
      clear)
        _wl_n=$(echo $MSG_WHITELIST | wc -w)
        ap_result_reset
        if [ "$_wl_n" -eq 0 ]; then
          AP_ACC=2
        else
          for p in $MSG_WHITELIST; do wl_revoke_pkg "$p"; done
          AP_ACC=$?
        fi
        ap_feat_note keep "$AP_ACC"; ap_flush msgwl-clear
        if [ "$AP_ACC" = 1 ]; then
          oplog "消息白名单：清空时恢复失败，配置未修改，见 apply.result.log"
          printf 'restore failed\n' >&2
          exit 1
        fi
        conf_set MSG_WHITELIST '""'
        load_conf
        case "$AP_ACC" in
          0) oplog "消息白名单：已清空 ${_wl_n} 个应用，回读确认已恢复系统默认";;
          2) oplog "消息白名单：已清空 ${_wl_n} 个应用（无适用项，未修改系统）";;
          *) oplog "消息白名单：已清空 ${_wl_n} 个应用，回读未确认";;
        esac
        cache_refresh;;
      *) echo "bad sub"; exit 2;;
    esac
    echo ok;;
  init) mkdir -p "$BASE" "$SNAP"; load_conf; chmod 755 "$MODDIR/scripts/"*.sh 2>/dev/null; echo ok;;
  boot-apply)
    # 开机应用：与其它写操作互斥，且锁内绝不 spawn 常驻进程
    # （daemon/watchdog 会继承手工 fd；持锁期间派生会让 op.lock 一直被占）。
    # 时序：取锁(最多 5s) → apply_enabled_all → 释放锁 → daemon_start。
    # 所以 boot-apply 期间守护根本不运行，也就不存在"守护首轮 drift 与本次下发抢同一批节点"。
    BOOT_LOCK_WAIT=${BOOT_LOCK_WAIT:-5}
    BOOT_RETRY_DELAYS=${BOOT_RETRY_DELAYS:-5:15}
    ap_result_reset
    _ba_got=0; _ba_try=0; _ba_hold=''
    if op_lock_acquire_wait boot-apply "$BOOT_LOCK_WAIT"; then
      _ba_got=1
    else
      _ba_hold="$(op_lock_action):$(op_lock_pid)"
      oplog "开机应用：${BOOT_LOCK_WAIT}s 内未拿到操作锁（持有者 ${_ba_hold:-unknown}），进入重试"
      for _ba_d in $(printf '%s' "$BOOT_RETRY_DELAYS" | tr ':' ' '); do
        case "$_ba_d" in ''|*[!0-9]*) continue;; esac
        sleep "$_ba_d"
        _ba_try=$((_ba_try + 1))
        if op_lock_acquire_wait boot-apply "$BOOT_LOCK_WAIT"; then _ba_got=1; break; fi
        _ba_hold="$(op_lock_action):$(op_lock_pid)"
        oplog "开机应用：第 ${_ba_try} 次重试（等待 ${_ba_d}s 后）仍未拿到锁（持有者 ${_ba_hold:-unknown}）"
      done
    fi
    if [ "$_ba_got" = 1 ]; then
      trap 'op_lock_release' EXIT
      apply_enabled_all; _ba_rc=$?
      ap_flush boot-apply
      cache_refresh
      op_lock_release
      trap - EXIT
      boot_state_write applied "verdict=${_ba_rc}"
      module_status_write boot-apply >/dev/null 2>&1
      oplog "开机应用：已完成（回读结论 ${_ba_rc}：0 已确认 / 1 失败 / 2 无适用项 / 3 未确认）"
      daemon_start
      exit 0
    fi
    # 拿不到锁：不阻塞开机、不伪装成功；日志 + module_status + stderr 三处都留痕迹，
    # 守护启动后仍会按开关重放策略，属于可观测的降级而不是静默跳过。
    boot_state_write skipped "holder=${_ba_hold:-unknown} tries=${_ba_try} wait=${BOOT_LOCK_WAIT}s"
    module_status_write boot-apply >/dev/null 2>&1
    oplog "开机应用：跳过（skipped:boot-apply），锁持有者 ${_ba_hold:-unknown}，共重试 ${_ba_try} 次仍失败"
    printf 'skipped:boot-apply\n' >&2
    daemon_start
    exit 0;;
  apply)
    # 只允许按功能名应用，未传功能名时报错，避免误触发全局整套
    case "${1:-}" in
      ''|all) echo 'apply requires feature name (use applyall for full policy)' >&2; exit 2;;
    esac
    op_begin "apply-$1"
    _nm=$(feat_cn "$1")
    ap_result_reset
    _feat_run "$1"; _rrc=$?
    _out=$FEAT_ON_OUT
    ap_feat_note "$1" "$_rrc"
    ap_flush "apply-$1"
    cache_refresh
    case "$_rrc" in
      0) oplog "${_nm}：已应用，回读确认"; echo ok;;
      2) oplog "${_nm}：无适用项，未修改系统"; echo ok;;
      3) oplog "${_nm}：已写入但回读未确认，见 apply.result.log"; echo unsure;;
      *)
        _why=$(printf '%s' "$_out" | tail -n 1)
        oplog "${_nm}：应用失败（${_why:-写入命令返回错误}），见调试日志"
        printf '%s\n' "${_out:-failed}" >&2
        exit 1;;
    esac;;
  applyall)
    # 整套策略 = 10 项全部打开并逐项下发。CPU频率调试是独立功能：不在此列，
    # 不写配置、不下发、不改持续重写锁定，也不出现在这一批的计数、输出和日志里。
    # · 每一项都走 P4 已有单 feature 路径（feat_on_one → apply_feature），不新造批量逻辑
    op_begin applyall
    ok_n=0; skip_n=0; unsure_n=0; fail_n=0; fail_list=""
    ap_result_reset
    oplog "整套策略：开始应用，当前模式：$(profile_cn "$PROFILE")"
    for f in sf smart walt debloat services keep dex logs game cool; do
      _nm=$(feat_cn "$f")
      feat_on_one "$f"; _rrc=$?
      case "$_rrc" in
        0) ok_n=$((ok_n + 1)); oplog "${_nm}：已应用，回读确认";;
        2) skip_n=$((skip_n + 1)); oplog "${_nm}：无适用项，未修改系统（开关已打开）";;
        3) unsure_n=$((unsure_n + 1)); oplog "${_nm}：已写入但回读未确认，开关已打开";;
        *)
          fail_n=$((fail_n + 1)); fail_list="$fail_list $f"
          _why=$(printf '%s' "${FEAT_ON_OUT:-}" | tail -n 1)
          oplog "${_nm}：失败（${_why:-写入命令返回错误}），开关未打开";;
      esac
    done
    # 整套策略按「项」计数（一项一个四态），不用 apply_item 的逐条计数：
    # 单项里可能写多个节点，逐条计数会让「失败 1 项」变成「失败 3 条」，与面板口径不一致。
    AP_OK=$ok_n; AP_SKIP=$skip_n; AP_UNSURE=$unsure_n; AP_FAIL=$fail_n
    if [ "$fail_n" -gt 0 ]; then AP_ACC=1
    elif [ "$unsure_n" -gt 0 ]; then AP_ACC=3
    elif [ "$ok_n" -gt 0 ]; then AP_ACC=0
    else AP_ACC=2; fi
    ap_flush applyall
    cache_refresh
    oplog "整套策略应用完成：已确认 ${ok_n} 项，跳过 ${skip_n} 项，未确认 ${unsure_n} 项，失败 ${fail_n} 项"
    if [ -n "$fail_list" ]; then
      printf 'failed:%s\n' "${fail_list# }" >&2
      exit 1
    fi
    if [ "$unsure_n" -gt 0 ]; then
      printf 'unsure:%s\n' "$unsure_n" >&2
      exit 3
    fi
    echo ok;;
  restore)
    _nod=0; _sync=0
    for _a in "$@"; do
      case "$_a" in
        --no-daemon) _nod=1 ;;
        --sync) _sync=1 ;;
      esac
    done
    if [ "${1:-all}" = "all" ]; then
      # --sync：同步执行完整还原（卸载脚本必须等它做完再删模块目录）
      if [ "$_sync" = 1 ]; then
        if ! op_lock_acquire restore-all; then
          oplog "一键还原（同步）：已有操作在进行，本次未执行"
          printf 'busy:%s\n' "$(op_lock_action)" >&2
          exit 3
        fi
        trap 'op_lock_release' EXIT
        restore_all_full "$_nod"
        _src=$?
        cache_refresh
        [ "$_src" = 0 ] && echo ok
        exit "$_src"
      fi
      # 一键还原：异步执行 + 互斥锁。调用方只看"是否受理"，进度靠 restorejob 查询，
      # 避免长链路阻塞面板；重复点击/并发触发在受理阶段就被明确拒绝。
      # 受理本身也可能被并发触发：用一把 fail-closed 的短锁（fd 7）把
      # "检查 + 生成 runid + 登记 accepted" 串行化；拿不到就拒绝，不再 || true 放行。
      # 临界区只有毫秒级，派生执行体与等待启动标记都在锁外做——worker 完全不依赖 claim。
      if ! op_claim_acquire 3; then
        oplog "一键还原：受理锁超时（受理临界区被占用），本次未执行"
        printf 'busy:claim\n' >&2
        exit 3
      fi
      _busy_why=''
      if op_lock_busy; then
        _busy_why=$(op_lock_action); [ -n "$_busy_why" ] || _busy_why=unknown
      elif rst_job_active; then
        _busy_why=restore-all
      fi
      if [ -n "$_busy_why" ]; then
        _busy_p=$(op_lock_pid)
        op_claim_release
        oplog "一键还原：已有操作在进行（${_busy_why} pid=${_busy_p:-?}），本次未执行"
        printf 'busy:%s\n' "$_busy_why" >&2
        exit 3
      fi
      OP_RUNID="$(date +%s)-$$"
      export OP_RUNID
      _start=$(date '+%Y-%m-%d %H:%M:%S')
      rm -f "$RJOB.started.$OP_RUNID" 2>/dev/null
      rst_job_write accepted '' '' '已受理，等待执行体启动' "$_nod" "$_start"
      op_claim_release
      # 执行体一出生就先把自己挪出管理器的 app cgroup：面板切后台会被系统中
      # 冻结整个 app cgroup（wchan=do_freezer_trap），还原会中途永久挂起。
      if [ -x "$OP_BB" ]; then
        "$OP_BB" setsid "$OP_BB" ash -c 'trap "" HUP; echo $$ >/sys/fs/cgroup/cgroup.procs 2>/dev/null; exec sh "$1" "$2" "$3" "$4"' alone-restore \
          "$MODDIR/scripts/cli.sh" __restore_all_worker "$_nod" "$OP_RUNID" \
          7>&- 8>&- </dev/null >>"$RJOB_LOG" 2>&1 &
      else
        setsid /system/bin/sh -c 'trap "" HUP; echo $$ >/sys/fs/cgroup/cgroup.procs 2>/dev/null; exec sh "$1" "$2" "$3" "$4"' alone-restore \
          "$MODDIR/scripts/cli.sh" __restore_all_worker "$_nod" "$OP_RUNID" \
          7>&- 8>&- </dev/null >>"$RJOB_LOG" 2>&1 &
      fi
      # 只等"执行体已启动"这一个事实（启动标记/任务记录 running），
      # 不等整条还原链路；执行体可能瞬间就完成，所以 done 也算已启动。
      _wi=0
      while [ "$_wi" -lt 20 ]; do
        [ -f "$RJOB.started.$OP_RUNID" ] && break
        case "$(rst_job_get state)" in running|done|failed) break ;; esac
        sleep 0.5
        _wi=$((_wi + 1))
      done
      if [ -f "$RJOB.started.$OP_RUNID" ] || { [ "$(rst_job_get runid)" = "$OP_RUNID" ] && [ "$(rst_job_get state)" != accepted ]; }; then
        rm -f "$RJOB.started.$OP_RUNID" 2>/dev/null
        log "restore all: accepted runid=$OP_RUNID nod=$_nod wait=${_wi}"
        echo "accepted:$OP_RUNID"
        exit 0
      fi
      rst_job_write failed '' '1' '执行体未能启动，请查看 restore.job.log' "$_nod" "$_start"
      oplog "一键还原：执行体启动失败，请查看调试日志"
      printf 'start failed\n' >&2
      exit 1
    else
      op_begin "restore-$1"
      restore_feature "$1"
      _rrc=$?
      _rnm=$(feat_cn "$1")
      case "$_rrc" in
        0) oplog "${_rnm}：已还原并回读确认";;
        2) oplog "${_rnm}：无快照/不适用，未修改系统";;
        3) oplog "${_rnm}：已写入但回读未确认，见调试日志";;
        *) oplog "${_rnm}：还原失败，请查看调试日志";;
      esac
      if [ "$1" = "cpufreq" ] && [ "$_rrc" != 1 ]; then
        sh "$MODDIR/scripts/cpulock.sh" stop >/dev/null 2>&1
        conf_set F_CPULOCK 0
      fi
      cache_refresh
      if [ "$_rrc" = 1 ]; then
        printf 'restore failed\n' >&2
        exit 1
      fi
      echo ok; exit 0
    fi;;
  __restore_all_worker)
    # 一键还原执行体（内部命令，由 restore all 派生；不供面板直接调用）
    _nod="${1:-0}"
    OP_RUNID="${2:-$OP_RUNID}"; export OP_RUNID
    # 双保险：入口再挪一次（含 cpuset/cpuctl 到 system-background，和 daemon 一致）。
    # 面板切后台时 app cgroup 会被冻结，还原链路（watchdog_halt 后的 /proc 扫描、
    # 写回与回读）不能留在那个 cgroup 里。
    daemon_detach_groups restore-worker
    trap 'op_lock_release' EXIT
    trap 'log "restore worker TERM pid=$$"; op_lock_release; exit 143' TERM
    trap 'log "restore worker INT pid=$$"; op_lock_release; exit 130' INT
    if ! op_lock_acquire restore-all; then
      # 没抢到锁的执行体不得覆盖当前任务的真实记录
      if rst_job_own; then
        rst_job_write busy '' '3' '另一项操作正在进行，本次未执行' "$_nod" ''
      fi
      log "restore worker: lock busy, abort runid=$OP_RUNID"
      oplog "一键还原：已有操作在进行，本次未执行"
      exit 3
    fi
    # 启动标记：父进程只据此确认"执行体已起来"，不据此判断还原成败
    : > "$RJOB.started.$OP_RUNID" 2>/dev/null
    log "restore worker start pid=$$ runid=$OP_RUNID nod=$_nod"
    restore_all_full "$_nod"
    _wrc=$?
    log "restore worker end pid=$$ code=$_wrc"
    exit "$_wrc";;
  restorejob)
    # 面板轮询：真实任务记录 + 真实占用情况
    printf '{"job":%s,"lock":%s}\n' "$(rst_job_json)" "$(op_lock_json)"
    exit 0;;
  oplock)
    case "${1:-status}" in
      status) op_lock_json; echo ;;
      clear) op_lock_force_clear; echo ok ;;
      *) echo 'bad sub'; exit 2 ;;
    esac
    exit 0;;
  set)
    k="$1"; v="$2"
    op_begin "set"
    case "$k" in
      F_SF|F_SMART|F_DEBLOAT|F_WALT|F_SERVICES|F_KEEPALIVE|F_DEX2OAT|F_LOGS|F_GAME|F_COOL|F_CPUFREQ|COOL_AUTO)
        case "$v" in 0|1) ;; *) echo "bad value"; exit 2;; esac
        f=$(feat_of "$k")
        _nm=$(key_cn "$k")
        if [ "$v" = 1 ]; then
          # 先 apply 再落配置（与整套策略共用 feat_on_one）：0/2/3 才写 conf_set=1；
          # 1 时配置保持原值并阻断
          ap_result_reset
          feat_on_one "$f"; _rrc=$?
          ap_flush "set-$k"
          case "$_rrc" in
            0) oplog "${_nm}：已应用，回读确认";;
            2) oplog "${_nm}：无适用项，未修改系统";;
            3) oplog "${_nm}：已写入但回读未确认，见 apply.result.log";;
            *)
               eval "_rold=\${$k}"
               oplog "${_nm}：应用失败，配置保持 ${_rold}，见调试日志"
               printf 'apply failed\n' >&2
               exit 1;;
          esac
        else
          # 关闭开关必须先确认系统真值已回到原值/原状态，再落地配置；
          # 还原失败时配置保持原样并阻断，不允许面板显示“已关闭”而系统仍处于被改状态。
          # 精简类（debloat / services）的撤销与一键还原共用同一条底座：
          # restore_feature → rst_line_verify → restore_line → rst_pm_check（pm enable + pm list -d 回读），
          # 明细落 restore.result.log，不写 apply.result.log。
          RST_NOOP=0
          restore_feature "$f" >/dev/null 2>&1
          _rrc=$?
          case "$_rrc" in
            0) conf_set "$k" 0
               case "$f" in
                 debloat|services)
                   if [ "${RST_NOOP:-0}" -gt 0 ]; then
                     oplog "${_nm}：已关闭并回读确认（其中 ${RST_NOOP} 项原状态即禁用，未改动）"
                   else
                     oplog "${_nm}：已关闭并回读确认"
                   fi;;
                 *) oplog "${_nm}：已关闭并回读确认";;
               esac
               printf 'restore:0\n';;
            2) conf_set "$k" 0
               case "$f" in
                 debloat|services) oplog "${_nm}：无快照或包已不存在，未恢复任何应用，开关已置 0";;
                 *) oplog "${_nm}：无快照/不适用，未修改系统";;
               esac
               printf 'restore:2\n';;
            3) conf_set "$k" 0
               case "$f" in
                 debloat|services) oplog "${_nm}：已发出恢复，未确认生效（开关已置 0），见 restore.result.log";;
                 *) oplog "${_nm}：已写入但回读未确认，见调试日志";;
               esac
               printf 'restore:3\n';;
            *)
               eval "_rold=\${$k}"
               case "$f" in
                 debloat|services)
                   _cmsg="${_nm}：关闭失败，部分应用仍被禁用，配置保持 ${_rold}，见 restore.result.log";;
                 *)
                   _cmsg="${_nm}：关闭还原失败（配置保持 ${_rold}），请查看调试日志";;
               esac
               oplog "$_cmsg"
               printf '%s\n' "$_cmsg" >&2
               exit 1;;
          esac
        fi
        [ "$k" = F_CPUFREQ ] && cache_refresh;;
      GAME_TEMP_ON)
        case "$v" in 0|1) ;; *) echo "bad value"; exit 2;; esac
        _gprev=$GAME_TEMP_ON
        conf_set "$k" "$v"; load_conf
        if [ "$v" = 0 ]; then
          game_temp_release; oplog "游戏临时保护：已关闭"
        else
          # 只保护此刻真的在跑的游戏；没在跑就如实说未启动，不写「已生效」
          _gtp=$(game_temp_fg_game)
          game_temp_start "$_gtp"; _grc=$?
          case "$_grc" in
            0) oplog "游戏临时保护：已保护 ${_gtp}（固定 ${GAME_TEMP_MIN} 分钟）";;
            1) conf_set "$k" "$_gprev"; load_conf
               _cmsg="游戏临时保护：启动失败（状态文件写入失败），开关已回到 ${_gprev}"
               oplog "$_cmsg"; printf '%s\n' "$_cmsg" >&2; exit 1;;
            *) oplog "游戏临时保护：未启动：无可保护的应用（开关已打开，游戏退到后台时自动生效）";;
          esac
        fi
        cache_refresh;;
      WALT_UP|WALT_DOWN)
        case "$v" in ''|*[!0-9]*) echo "bad value"; exit 2;; esac
        [ "$v" -le 100000 ] || { echo "out of range"; exit 2; }
        param_apply "$k" "$v" walt "$(key_cn "$k")" " µs" || exit 1;;
      COOL_MAX)
        case "$v" in ''|*[!0-9]*) echo "bad value"; exit 2;; esac
        best=$(awk -v t="$v" '{for(i=1;i<=NF;i++) if($i<=t && $i>b) b=$i} END{print b+0}' /sys/devices/system/cpu/cpufreq/policy6/scaling_available_frequencies 2>/dev/null)
        [ "$best" -gt 0 ] 2>/dev/null || { echo "bad freq"; exit 2; }
        ap_result_reset
        cool_uncap
        param_apply COOL_MAX "$best" cool "游戏大核上限" " kHz" n || exit 1;;
      COOL_MID)
        case "$v" in ''|*[!0-9]*) echo "bad value"; exit 2;; esac
        best=$(awk -v t="$v" '{for(i=1;i<=NF;i++) if($i<=t && $i>b) b=$i} END{print b+0}' /sys/devices/system/cpu/cpufreq/policy0/scaling_available_frequencies 2>/dev/null)
        [ "$best" -gt 0 ] 2>/dev/null || { echo "bad freq"; exit 2; }
        ap_result_reset
        cool_uncap
        param_apply COOL_MID "$best" cool "游戏中核上限" " kHz" n || exit 1;;
      DEX_SHARES)
        case "$v" in ''|*[!0-9]*) echo "bad value"; exit 2;; esac
        [ "$v" -ge 64 ] && [ "$v" -le 4096 ] || { echo "out of range"; exit 2; }
        param_apply "$k" "$v" dex "$(key_cn "$k")" "" "" 1 || exit 1;;
      DEX_IDLE)
        case "$v" in 0|1) ;; *) echo "bad value"; exit 2;; esac
        param_apply "$k" "$v" dex "编译cpu.idle" "" "" 1 || exit 1;;
      DEX_UCLAMP)
        case "$v" in max) ;; ''|*[!0-9]*) echo "bad value"; exit 2;; *) [ "$v" -ge 10 ] && [ "$v" -le 100 ] || { echo "out of range"; exit 2; };; esac
        param_apply "$k" "$v" dex "编译uclamp" "%" "" 1 || exit 1;;
      CPUFREQ_SHOW)
        case "$v" in 0|1) ;; *) echo "bad value"; exit 2;; esac
        conf_set "$k" "$v"; load_conf; cache_refresh
        if [ "$v" = 1 ]; then oplog "CPU频率调试显示：已打开"; else oplog "CPU频率调试显示：已关闭"; fi;;
      F_CPULOCK)
        case "$v" in 0|1) ;; *) echo "bad value"; exit 2;; esac
        conf_set "$k" "$v"; load_conf
        if [ "$v" = 1 ]; then
          if sh "$MODDIR/scripts/cpulock.sh" start >/dev/null 2>&1; then oplog "持续重写锁定：已打开并生效"; else oplog "持续重写锁定：打开失败"; fi
        else
          if sh "$MODDIR/scripts/cpulock.sh" stop >/dev/null 2>&1; then oplog "持续重写锁定：已关闭"; else oplog "持续重写锁定：关闭失败"; fi
        fi
        cache_refresh;;
      F_CPULOCK_AGGR)
        case "$v" in 0|1) ;; *) echo "bad value"; exit 2;; esac
        conf_set "$k" "$v"; load_conf
        cache_refresh
        if [ "$v" = 1 ]; then oplog "激进抢占模式：已打开（150ms 轮询）"; else oplog "激进抢占模式：已关闭（恢复 300ms）"; fi;;
      TEMP_ALERT)
        case "$v" in ''|*[!0-9]*) echo "bad value"; exit 2;; esac
        [ "$v" -ge 30 ] && [ "$v" -le 110 ] || { echo "out of range"; exit 2; }
        conf_set "$k" "$v"; load_conf; cache_refresh
        oplog "温度告警阈值：已设为 ${v}°C";;
      SF_RATE)
        case "$v" in
          auto) ;;
          60|90|120|144|165) case " $(sf_rates) " in *" $v "*) ;; *) echo "unsupported rate"; exit 2;; esac;;
          *) echo "bad value"; exit 2;;
        esac
        _oldrate="${SF_RATE:-auto}"
        conf_set SF_RATE "$v"; load_conf
        ap_result_reset
        apply_feature sf >/dev/null 2>&1; _rrc=$?
        AP_ACC=$_rrc
        ap_feat_note sf "$_rrc"
        ap_flush set-SF_RATE
        if [ "$v" = auto ]; then _lbl="自适应（最高 $(sf_game_max)Hz）"; else _lbl="${v}Hz"; fi
        case "$_rrc" in
          0) oplog "刷新率策略：已设为 ${_lbl}，回读确认";;
          2) oplog "刷新率策略：已设为 ${_lbl}（无适用项，未修改系统）";;
          3) oplog "刷新率策略：已设为 ${_lbl}，但回读未确认";;
          *) conf_set SF_RATE "$_oldrate"; load_conf
             oplog "刷新率策略：应用失败，配置已回滚为 ${_oldrate}，见调试日志"
             printf 'apply failed\n' >&2
             exit 1;;
        esac;;
      LOGD_SIZE)
        case "$v" in 256K|512K|1M|2M|4M) ;; *) echo "bad value"; exit 2;; esac
        param_apply "$k" "$v" logs "logd缓冲" "" || exit 1;;
      LOG_TAGS)
        valid_list "$v" || { echo "bad tags"; exit 2; }
        # 改 tag 列表前先把现有静默 tag 还原回原值；还原没做成就不动配置
        restore_feature logs
        _rrc=$?
        if [ "$_rrc" = 1 ]; then
          oplog "日志静默tag：旧值还原失败，配置未修改，请查看调试日志"
          printf 'restore failed\n' >&2
          exit 1
        fi
        # 新 tag 列表先下发并回读，确认后才写进配置；失败回滚原列表
        _oldtags="$LOG_TAGS"
        conf_set LOG_TAGS "\"$v\""
        load_conf
        ap_result_reset
        apply_feature logs >/dev/null 2>&1; _rrc=$?
        AP_ACC=$_rrc
        ap_feat_note logs "$_rrc"
        ap_flush set-LOG_TAGS
        case "$_rrc" in
          0) oplog "日志静默tag：已更新为 $(echo $v | wc -w) 个，回读确认";;
          2) oplog "日志静默tag：已更新为 $(echo $v | wc -w) 个（无适用项，未修改系统）";;
          3) oplog "日志静默tag：已更新为 $(echo $v | wc -w) 个，但回读未确认";;
          *)
             conf_set LOG_TAGS "\"$_oldtags\""; load_conf
             oplog "日志静默tag：应用失败，配置已回滚，请查看调试日志"
             printf 'apply failed\n' >&2
             exit 1;;
        esac;;
      *) echo "unknown key"; exit 2;;
    esac
    cache_refresh
    echo ok;;
  svc|deb|game)
    sub="$1"; p="$2"
    valid_token "$p" || { echo "bad pkg"; exit 2; }
    op_begin "$cmd-pkg"
    case "$cmd" in svc) key=SERVICES_PKGS; f=services;; deb) key=DEBLOAT_PKGS; f=debloat;; game) key=GAME_PKGS; f=game;; esac
    eval "list=\$$key"
    case "$sub" in
      add)
        pkg_installed "$p" || { echo "not installed"; exit 2; }
        _oldlist="$list"
        list=$(list_add "$list" "$p"); conf_set "$key" "\"$list\""; load_conf
        ap_result_reset
        apply_feature "$f" >/dev/null 2>&1; _rrc=$?
        AP_ACC=$_rrc
        ap_feat_note "$f" "$_rrc"
        ap_flush "$cmd-add"
        case "$_rrc" in
          0) case "$cmd" in
               svc) oplog "后台服务精简：已禁用 ${p}，回读确认";;
               deb) oplog "性能组件精简：已禁用 ${p}，回读确认";;
               game) oplog "游戏锁帧：已加入监听 ${p}（回读确认）";;
             esac;;
          2) case "$cmd" in
               svc) oplog "后台服务精简：${p} 无适用项，未修改系统";;
               deb) oplog "性能组件精简：${p} 无适用项，未修改系统";;
               game) oplog "游戏锁帧：${p} 无监听项，未修改系统";;
             esac;;
          3) case "$cmd" in
               svc) oplog "后台服务精简：已提交禁用 ${p}，回读未确认";;
               deb) oplog "性能组件精简：已提交禁用 ${p}，回读未确认";;
               game) oplog "游戏锁帧：已加入监听 ${p}，回读未确认";;
             esac;;
          *) conf_set "$key" "\"$_oldlist\""; load_conf
             case "$cmd" in
               svc) oplog "后台服务精简：禁用 ${p} 失败，配置已回滚";;
               deb) oplog "性能组件精简：禁用 ${p} 失败，配置已回滚";;
               game) oplog "游戏锁帧：加入监听 ${p} 失败，配置已回滚";;
             esac
             printf 'apply failed\n' >&2
             exit 1;;
        esac;;
      remove)
        # 单包撤销与一键还原同源：只用 restore_pkg（→ rst_pm_check），不另写 enable 逻辑；
        # 明细落 restore.result.log，快照行按结果清理（0 删行，1/3 留行重试，2 留行标注）。
        RST_NOOP=0
        restore_pkg "$f" "$p"
        _rrc=$?
        if [ "$_rrc" = 1 ]; then
          # 还原失败：保留配置项（守护仍按原策略管理此包），快照行已保留可再次重试
          case "$cmd" in
            svc) oplog "后台服务精简：恢复 ${p} 失败，仍有应用被禁用，配置未修改，见 restore.result.log";;
            deb) oplog "性能组件精简：恢复 ${p} 失败，仍有应用被禁用，配置未修改，见 restore.result.log";;
            game) oplog "游戏锁帧：移出监听失败，配置未修改，请查看调试日志";;
          esac
          printf 'restore failed\n' >&2
          exit 1
        else
          list=$(list_del "$list" "$p"); conf_set "$key" "\"$list\""; load_conf
          case "$_rrc" in
            0)
               if [ "${RST_NOOP:-0}" -gt 0 ] && [ "$cmd" != game ]; then
                 # 原状态即禁用（打开精简时该包已被禁用）：撤销不需要写入，不得写成“已恢复应用”
                 case "$cmd" in
                   svc) oplog "后台服务精简：${p} 原状态即禁用，未做改动（已移出精简列表）";;
                   deb) oplog "性能组件精简：${p} 原状态即禁用，未做改动（已移出精简列表）";;
                 esac
                 printf 'restore:0:noop\n'
               else
                 case "$cmd" in
                   svc) oplog "后台服务精简：已恢复 ${p}（回读确认）";;
                   deb) oplog "性能组件精简：已恢复 ${p}（回读确认）";;
                   game) oplog "游戏锁帧：已移出监听 ${p}";;
                 esac
                 printf 'restore:0\n'
               fi;;
            2) case "$cmd" in
                 svc) oplog "后台服务精简：${p} 无快照或包已不存在，未恢复";;
                 deb) oplog "性能组件精简：${p} 无快照或包已不存在，未恢复";;
                 game) oplog "游戏锁帧：${p} 无监听快照，未修改系统";;
               esac
               printf 'restore:2\n';;
            *) case "$cmd" in
                 svc) oplog "后台服务精简：${p} 已发出恢复，未确认生效，见 restore.result.log";;
                 deb) oplog "性能组件精简：${p} 已发出恢复，未确认生效，见 restore.result.log";;
                 game) oplog "游戏锁帧：${p} 已写入但回读未确认，见调试日志";;
               esac
               printf 'restore:3\n';;
          esac
        fi;;
      *) echo "bad sub"; exit 2;;
    esac
    cache_refresh
    echo ok;;
  profile)
    p="$1"
    case "$p" in
      daily|balanced|eco) ;;
      *) echo "bad profile"; exit 2;;
    esac
    case "$p" in
      daily)    up=4000;  cool=3513600; mid=2745600; uclamp=50;;
      balanced) up=6000;  cool=2649600; mid=1996800; uclamp=50;;
      eco)      up=10000; cool=2246400; mid=1555200; uclamp=30;;
    esac
    _oldp="$PROFILE"; _oldup="$WALT_UP"; _oldcool="$COOL_MAX"; _oldmid="$COOL_MID"; _olduc="$DEX_UCLAMP"
    conf_set PROFILE "$p"
    conf_set WALT_UP "$up"
    conf_set COOL_MAX "$cool"
    conf_set COOL_MID "$mid"
    conf_set DEX_UCLAMP "$uclamp"
    load_conf
    ap_result_reset
    apply_feature walt >/dev/null 2>&1; _rw=$?
    apply_feature dex >/dev/null 2>&1; _rd=$?
    ap_feat_note walt "$_rw"; ap_feat_note dex "$_rd"
    AP_ACC=$_rw
    ap_acc "$_rd"
    ap_flush profile
    if [ "$_rw" = 1 ] || [ "$_rd" = 1 ]; then
      conf_set PROFILE "$_oldp"; conf_set WALT_UP "$_oldup"; conf_set COOL_MAX "$_oldcool"
      conf_set COOL_MID "$_oldmid"; conf_set DEX_UCLAMP "$_olduc"; load_conf
      oplog "模式切换：写入失败，配置已回滚为「$(profile_cn "$_oldp")」，请查看调试日志"
      printf 'apply failed\n' >&2
      exit 1
    fi
    cache_refresh
    log "profile applied -> $p (walt_up=$up cool=$cool mid=$mid uclamp=$uclamp)"
    case "$AP_ACC" in
      0) oplog "模式切换：已切换到「$(profile_cn "$p")」，WALT ${up}µs / 大核 ${cool} / 中核 ${mid} / uclamp ${uclamp}% 已回读确认";;
      2) oplog "模式切换：已切换到「$(profile_cn "$p")」（无适用项，未修改系统）";;
      *) oplog "模式切换：已切换到「$(profile_cn "$p")」，但回读未确认";;
    esac
    echo ok;;
  update)
    case "${1:-info}" in
      info) sh "$MODDIR/scripts/update.sh" info;;
      policy) sh "$MODDIR/scripts/update.sh" policy;;
      bgcheck) sh "$MODDIR/scripts/update.sh" bgcheck;;
      dlstate) sh "$MODDIR/scripts/update.sh" dlstate;;
      bgdownload) case "$2" in ''|*[!A-Za-z0-9._-]*) echo badver; exit 2;; esac; sh "$MODDIR/scripts/update.sh" bgdownload "$2";;
      check) sh "$MODDIR/scripts/update.sh" check;;
      notify) sh "$MODDIR/scripts/update.sh" notify; echo ok;;
      download) case "$2" in ''|*[!A-Za-z0-9._-]*) echo badver; exit 2;; esac; sh "$MODDIR/scripts/update.sh" download "$2";;
      trust) sh "$MODDIR/scripts/update.sh" trust "$2" "$3";;
      install) sh "$MODDIR/scripts/update.sh" install;;
      bginstall) sh "$MODDIR/scripts/update.sh" bginstall;;
      *) echo "bad sub"; exit 2;;
    esac;;
  cpufreq)
    sh "$MODDIR/scripts/cpufreq.sh" "$@"
    _cfrc=$?
    case "${1:-list}" in live|json) ;; *) cache_refresh;; esac
    exit $_cfrc;;
  cpulock)
    sh "$MODDIR/scripts/cpulock.sh" "$@"
    _clrc=$?
    cache_refresh
    exit $_clrc;;
  thermal)
    sh "$MODDIR/scripts/thermal.sh" "$@"
    _thrc=$?
    cache_refresh
    exit $_thrc;;
  cpupage)
    sh "$MODDIR/scripts/cpupage.sh";;
  daemon)
    case "${1:-status}" in
      start) daemon_start;; stop) daemon_stop;;
      restart) if daemon_stop && daemon_start; then oplog "守护进程：已重启"; fi;;
      status) if daemon_alive; then echo running; else echo stopped; fi;;
    esac;;
  watchdog)
    case "${1:-status}" in
      start) watchdog_start;; stop) watchdog_stop;;
      restart) if watchdog_stop && watchdog_start; then oplog "看门狗：已重启"; fi;;
      status) if watchdog_alive; then echo running; else echo stopped; fi;;
    esac;;
  logtail) tail -n 30 "$LOG" 2>/dev/null;;
  oplogtail) tail -n 40 "$OPLOG" 2>/dev/null;;
  logtags) logtag_scan "${1:-20}";;
  *) echo "unknown cmd"; exit 2;;
esac