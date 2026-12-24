#!/system/bin/sh
# Alone_panel - CLI dispatcher (used by WebUI via ksu.exec and by service.sh)
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
export MODDIR
# 高频只读命令短路：直接 exec 对应脚本，避免每次 source apply/restore（降低轮询开销）
case "${1:-}" in
  applist)
    exec sh "$MODDIR/scripts/applist.sh";;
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

daemon_start(){ daemon_launch; watchdog_launch >/dev/null 2>&1 || true; }
daemon_stop(){ daemon_halt; }
# 只标记缓存过期，等面板打开/手动刷新时再按需生成完整状态
cache_refresh(){ rm -f "$BASE/status.cache"; }
watchdog_start(){ watchdog_launch; }
watchdog_stop(){ watchdog_halt; }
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
          if wl_grant_one "$p"; then oplog "消息白名单：已加入 ${p}，已打开并生效"; else oplog "消息白名单：加入 ${p} 失败"; fi
        else
          oplog "消息白名单：已加入 ${p}（总开关未开启，未下发）"
        fi
        cache_refresh;;
      remove)
        valid_token "$p" || { echo "bad pkg"; exit 2; }
        if [ -f "$GAME_TEMP_PKG" ] && [ "$(cat "$GAME_TEMP_PKG" 2>/dev/null)" = "$p" ]; then
          rm -f "$GAME_TEMP_PKG" "$GAME_TEMP_UNTIL"
        fi
        wl_revoke_pkg "$p"
        list=$(list_del "$MSG_WHITELIST" "$p")
        conf_set MSG_WHITELIST "\"$list\""
        load_conf
        oplog "消息白名单：已移除 ${p}，已恢复系统默认"
        cache_refresh;;
      clear)
        _wl_n=$(echo $MSG_WHITELIST | wc -w)
        for p in $MSG_WHITELIST; do wl_revoke_pkg "$p"; done
        conf_set MSG_WHITELIST '""'
        load_conf
        oplog "消息白名单：已清空 ${_wl_n} 个应用，已恢复系统默认"
        cache_refresh;;
      *) echo "bad sub"; exit 2;;
    esac
    echo ok;;
  init) mkdir -p "$BASE" "$SNAP"; load_conf; chmod 755 "$MODDIR/scripts/"*.sh 2>/dev/null; echo ok;;
  boot-apply) apply_enabled_all; cache_refresh; daemon_start;;
  apply)
    # 只允许按功能名应用，未传功能名时报错，避免误触发全局整套
    case "${1:-}" in
      ''|all) echo 'apply requires feature name (use applyall for full policy)' >&2; exit 2;;
    esac
    _nm=$(feat_cn "$1")
    if _out=$(apply_feature "$1" 2>&1); then
      cache_refresh
      oplog "${_nm}：已应用并生效"
      echo ok
    else
      cache_refresh
      _why=$(printf '%s' "$_out" | tail -n 1)
      oplog "${_nm}：应用失败（${_why:-执行返回错误}）"
      printf '%s\n' "${_out:-failed}" >&2
      exit 1
    fi;;
  applyall)
    # 应用整套策略：按当前配置逐项下发，不改变当前模式，不含恢复/关于页操作
    ok_n=0; skip_n=0; fail_n=0; fail_list=""
    oplog "整套策略：开始应用，当前模式：$(profile_cn "$PROFILE")"
    for f in sf smart game cool walt services debloat dex logs keep cpufreq; do
      _nm=$(feat_cn "$f")
      case "$f" in
        sf) on=$F_SF;; smart) on=$F_SMART;; game) on=$F_GAME;; cool) on=$F_COOL;; walt) on=$F_WALT;;
        services) on=$F_SERVICES;; debloat) on=$F_DEBLOAT;; dex) on=$F_DEX2OAT;; logs) on=$F_LOGS;;
        keep) on=$F_KEEPALIVE;; cpufreq) on=$F_CPUFREQ;; *) on=1;; esac
      if [ "$f" = keep ] && [ "$on" = 1 ] && [ -z "$MSG_WHITELIST" ]; then
        skip_n=$((skip_n + 1)); oplog "${_nm}：没有勾选任何应用，已跳过"; continue
      fi
      if [ "$on" != 1 ]; then
        skip_n=$((skip_n + 1)); oplog "${_nm}：未开启，已跳过"; continue
      fi
      if _out=$(apply_feature "$f" 2>&1); then
        ok_n=$((ok_n + 1)); oplog "${_nm}：已打开并生效"
      else
        fail_n=$((fail_n + 1)); fail_list="$fail_list $f"
        _why=$(printf '%s' "$_out" | tail -n 1)
        oplog "${_nm}：失败（${_why:-执行返回错误}）"
      fi
    done
    cache_refresh
    oplog "整套策略应用完成：已生效 ${ok_n} 项，跳过 ${skip_n} 项，失败 ${fail_n} 项"
    if [ -n "$fail_list" ]; then
      printf 'failed:%s\n' "${fail_list# }" >&2
      exit 1
    fi
    echo ok;;
  restore)
    _nod=0
    [ "${2:-}" = "--no-daemon" ] && _nod=1
    if [ "${1:-all}" = "all" ]; then
      # 一键还原：先停看门狗与守护，避免还原过程中/还原后被守护重新下发策略
      watchdog_halt >/dev/null 2>&1
      daemon_halt >/dev/null 2>&1
      restore_all_verified
      sh "$MODDIR/scripts/cpulock.sh" stop >/dev/null 2>&1
      sh "$MODDIR/scripts/thermal.sh" thermald resume >/dev/null 2>&1
      # 所有功能开关复位为关闭，确保守护/开机都不会再重放策略
      for k in F_SF F_SMART F_DEBLOAT F_WALT F_SERVICES F_KEEPALIVE F_DEX2OAT F_LOGS F_GAME F_COOL F_CPUFREQ F_CPULOCK F_CPULOCK_AGGR COOL_AUTO; do
        conf_set "$k" 0
      done
      # 清理运行期临时文件（游戏临时保护 / 温控护档记录）
      rm -f "$BASE/game_temp.pkg" "$BASE/game_temp.until" "$BASE/cool.step" "$BASE/cool.last_down" "$BASE/msgwl.migrate.need"
      load_conf
      rm -f "$BASE/status.cache"
      # 守护仅保留心跳（所有开关为 0，不会重放任何策略），面板状态仍可正常查看
      [ "$_nod" = 1 ] || daemon_start >/dev/null 2>&1
      module_status_write restore >/dev/null 2>&1
      if [ "${RST_FAIL:-0}" -gt 0 ]; then
        oplog "一键还原：已写回 ${RST_OK} 项，跳过 ${RST_SKIP} 项，未确认 ${RST_UNSURE:-0} 项，失败 ${RST_FAIL} 项（失败项已保留快照）"
        printf '部分失败：已写回 %s 项，跳过 %s 项，未确认 %s 项，失败 %s 项\n' "$RST_OK" "$RST_SKIP" "${RST_UNSURE:-0}" "$RST_FAIL" >&2
        exit 1
      fi
      oplog "一键还原：已写回 ${RST_OK} 项，跳过 ${RST_SKIP} 项，未确认 ${RST_UNSURE:-0} 项，失败 0 项；所有开关已关闭，守护不再重放策略"
      echo ok
      exit 0
    else
      restore_feature "$1"
      if [ "$1" = "cpufreq" ]; then
        sh "$MODDIR/scripts/cpulock.sh" stop >/dev/null 2>&1
        conf_set F_CPULOCK 0
      fi
      oplog "$(feat_cn "$1")：已还原为系统原值"
    fi
    [ "${1:-all}" = all ] && oplog "一键还原：已还原全部系统改动"
    cache_refresh
    echo ok;;
  set)
    k="$1"; v="$2"
    case "$k" in
      F_SF|F_SMART|F_DEBLOAT|F_WALT|F_SERVICES|F_KEEPALIVE|F_DEX2OAT|F_LOGS|F_GAME|F_COOL|F_CPUFREQ|COOL_AUTO)
        case "$v" in 0|1) ;; *) echo "bad value"; exit 2;; esac
        conf_set "$k" "$v"
        f=$(feat_of "$k")
        _nm=$(key_cn "$k")
        if [ "$v" = 1 ]; then
          if apply_feature "$f" >/dev/null 2>&1; then oplog "${_nm}：已打开并生效"; else oplog "${_nm}：打开失败，请查看调试日志"; fi
        else
          if restore_feature "$f" >/dev/null 2>&1; then oplog "${_nm}：已关闭并还原"; else oplog "${_nm}：关闭还原失败，请查看调试日志"; fi
        fi
        [ "$k" = F_CPUFREQ ] && cache_refresh;;
      GAME_TEMP_ON)
        case "$v" in 0|1) ;; *) echo "bad value"; exit 2;; esac
        conf_set "$k" "$v"; load_conf
        if [ "$v" = 0 ]; then game_temp_release; oplog "游戏临时保护：已关闭"; else oplog "游戏临时保护：已打开并生效（固定 10 分钟）"; fi
        cache_refresh;;
      WALT_UP|WALT_DOWN)
        case "$v" in ''|*[!0-9]*) echo "bad value"; exit 2;; esac
        [ "$v" -le 100000 ] || { echo "out of range"; exit 2; }
        conf_set "$k" "$v"; apply_feature walt
        oplog "$(key_cn "$k")：已设为 ${v} µs";;
      COOL_MAX)
        case "$v" in ''|*[!0-9]*) echo "bad value"; exit 2;; esac
        best=$(awk -v t="$v" '{for(i=1;i<=NF;i++) if($i<=t && $i>b) b=$i} END{print b+0}' /sys/devices/system/cpu/cpufreq/policy6/scaling_available_frequencies 2>/dev/null)
        [ "$best" -gt 0 ] 2>/dev/null || { echo "bad freq"; exit 2; }
        cool_uncap
        conf_set COOL_MAX "$best"; load_conf; apply_feature cool
        oplog "游戏大核上限：已设为 ${best} kHz";;
      COOL_MID)
        case "$v" in ''|*[!0-9]*) echo "bad value"; exit 2;; esac
        best=$(awk -v t="$v" '{for(i=1;i<=NF;i++) if($i<=t && $i>b) b=$i} END{print b+0}' /sys/devices/system/cpu/cpufreq/policy0/scaling_available_frequencies 2>/dev/null)
        [ "$best" -gt 0 ] 2>/dev/null || { echo "bad freq"; exit 2; }
        cool_uncap
        conf_set COOL_MID "$best"; load_conf; apply_feature cool
        oplog "游戏中核上限：已设为 ${best} kHz";;
      DEX_SHARES)
        case "$v" in ''|*[!0-9]*) echo "bad value"; exit 2;; esac
        [ "$v" -ge 64 ] && [ "$v" -le 4096 ] || { echo "out of range"; exit 2; }
        conf_set "$k" "$v"; apply_feature dex
        oplog "$(key_cn "$k")：已设为 ${v}";;
      DEX_IDLE)
        case "$v" in 0|1) ;; *) echo "bad value"; exit 2;; esac
        conf_set "$k" "$v"; apply_feature dex
        if [ "$v" = 1 ]; then oplog "编译cpu.idle：已打开并生效"; else oplog "编译cpu.idle：已关闭"; fi;;
      DEX_UCLAMP)
        case "$v" in max) ;; ''|*[!0-9]*) echo "bad value"; exit 2;; *) [ "$v" -ge 10 ] && [ "$v" -le 100 ] || { echo "out of range"; exit 2; };; esac
        conf_set "$k" "$v"; apply_feature dex
        oplog "编译uclamp：已设为 ${v}%";;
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
      LOGD_SIZE)
        case "$v" in 256K|512K|1M|2M|4M) ;; *) echo "bad value"; exit 2;; esac
        conf_set "$k" "$v"; apply_feature logs
        oplog "logd缓冲：已设为 $v";;
      LOG_TAGS)
        valid_list "$v" || { echo "bad tags"; exit 2; }
        restore_feature logs
        conf_set LOG_TAGS "\"$v\""
        load_conf; apply_feature logs
        oplog "日志静默tag：已更新为 $(echo $v | wc -w) 个";;
      *) echo "unknown key"; exit 2;;
    esac
    cache_refresh
    echo ok;;
  svc|deb|game)
    sub="$1"; p="$2"
    valid_token "$p" || { echo "bad pkg"; exit 2; }
    case "$cmd" in svc) key=SERVICES_PKGS; f=services;; deb) key=DEBLOAT_PKGS; f=debloat;; game) key=GAME_PKGS; f=game;; esac
    eval "list=\$$key"
    case "$sub" in
      add)
        pkg_installed "$p" || { echo "not installed"; exit 2; }
        list=$(list_add "$list" "$p"); conf_set "$key" "\"$list\""; load_conf
        if apply_feature "$f" >/dev/null 2>&1; then
          case "$cmd" in
            svc) oplog "后台服务精简：已禁用 ${p}";;
            deb) oplog "性能组件精简：已禁用 ${p}";;
            game) oplog "游戏锁帧：已加入监听 ${p}";;
          esac
        else
          case "$cmd" in
            svc) oplog "后台服务精简：禁用 ${p} 失败";;
            deb) oplog "性能组件精简：禁用 ${p} 失败";;
            game) oplog "游戏锁帧：加入监听 ${p} 失败";;
          esac
        fi;;
      remove)
        restore_pkg "$f" "$p"
        list=$(list_del "$list" "$p"); conf_set "$key" "\"$list\""; load_conf
        case "$cmd" in
          svc) oplog "后台服务精简：已恢复 ${p}";;
          deb) oplog "性能组件精简：已恢复 ${p}";;
          game) oplog "游戏锁帧：已移出监听 ${p}";;
        esac;;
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
    conf_set PROFILE "$p"
    conf_set WALT_UP "$up"
    conf_set COOL_MAX "$cool"
    conf_set COOL_MID "$mid"
    conf_set DEX_UCLAMP "$uclamp"
    load_conf
    apply_feature walt
    apply_feature dex
    cache_refresh
    log "profile applied -> $p (walt_up=$up cool=$cool mid=$mid uclamp=$uclamp)"
    oplog "模式切换：已切换到「$(profile_cn "$p")」，WALT ${up}µs / 大核 ${cool} / 中核 ${mid} / uclamp ${uclamp}% 已生效"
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
  *) echo "unknown cmd"; exit 2;;
esac