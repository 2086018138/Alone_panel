#!/system/bin/sh
# Alone_panel - CLI dispatcher (used by WebUI via ksu.exec and by service.sh)
# Android mksh 会对外部命令关闭手工打开的 fd：op_lock 用 fd 8 做 flock，
# 在 mksh 下会永远拿不到锁（误报 busy）。有 busybox 时统一切到 ash 再跑。
if [ -n "${KSH_VERSION:-}" ] && [ -x /data/adb/ksu/bin/busybox ]; then
  exec /data/adb/ksu/bin/busybox ash "$0" "$@"
fi
# 面板用 ksu.exec 起的进程挂在管理器的 app cgroup 上：面板切后台整个 cgroup 被冻结，
# 还原/卸载就会停在半路还攥着 op.lock（面板表现为永远 busy）。
# 脱离动作在 source util.sh 之后调 cg_escape 完成：挪到 system-background / memcg 根，
# 故意不写根 cgroup 的 procs 文件：那个文件多模块共用，写了会被检测工具判成配置冲突。
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
export MODDIR
# 高频只读命令短路：直接 exec 对应脚本，避免每次 source apply/restore（降低轮询开销）
case "${1:-}" in
  verify)
    # 只读核对：这一项系统里到底是不是改成了我们说的样子（不动任何东西）
    _j=$(sh "$MODDIR/scripts/status.sh" 2>/dev/null)
    _t=${_j#*\"truth\":\{}; _t=${_t%%\}*}
    _a=''
    _AL="${BASE:-/data/adb/Alone_panel}/apply.last.json";
    [ -f "$_AL" ] && { _a=$(cat "$_AL" 2>/dev/null); _a=${_a#*\"features\":\{}; _a=${_a%%\}*}; }
    _v(){ printf '%s' "$1" | tr ',' '\n' | sed -n "s/.*\"$2\":\"\{0,1\}\([a-z0-9]*\)\"\{0,1\}.*/\1/p" | head -n 1; }
    # 真值是 on/off/unknown；逐项判定是 0 已应用 / 1 失败 / 2 无适用项 / 3 已写入待确认
    _wc(){ case "$1" in on) printf '已生效';; off) printf '没生效';; unknown) printf '读不到';; 0) printf '判定已应用';; 1) printf '判定失败';; 2) printf '无适用项';; 3) printf '已写入待确认';; '') printf '未记录';; *) printf '%s' "$1";; esac; }
    _m2=$(cat "$_AL" 2>/dev/null)
    if [ -n "$_m2" ]; then
      _op=$(printf '%s' "$_m2" | sed -n 's/.*"op":"\([^"]*\)".*/\1/p')
      _at=$(printf '%s' "$_m2" | sed -n 's/.*"at":"\([^"]*\)".*/\1/p')
      printf '上次应用记录：%s %s\n' "${_op:-未知操作}" "${_at:-无时间}"
    else
      printf '上次应用记录：还没跑过（或已随安装清掉）\n'
    fi
    printf '功能\t系统真值\t上次应用\n'
    for _k in sf smart walt debloat services keep dex logs game cool cpufreq blur preload; do
      case "$_k" in sf) _n=屏幕刷新率;; smart) _n=系统调帧行为;; walt) _n=CPU升降频反应;; debloat) _n=精简性能组件;; services) _n=精简后台服务;; keep) _n=消息白名单;; dex) _n=编译限速;; logs) _n=日志降噪;; game) _n=游戏满帧;; cool) _n=游戏降温;; cpufreq) _n=CPU频率;; blur) _n=合成省电;; preload) _n=触摸预启动;; esac
      # 这三项状态采集里没有独立真值（cpufreq 是逐簇写入、blur/preload 只有开关），
      # 真值列如实写「未采集」，不拿别的项的值冒充
      case "$_k" in cpufreq|blur|preload) _tv=未采集;; *) _tv=$(_wc "$(_v "$_t" "$_k")");; esac
      printf '%s\t%s\t%s\n' "$_n" "$_tv" "$(_wc "$(_v "$_a" "$_k")")"
    done
    exit 0;;
  accept)
    exec sh "$MODDIR/scripts/accept.sh" "$@";;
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
  bg)
    # 后台执行：把一条写操作丢进独立会话的进程里跑，本命令立刻返回 job id。
    # WebUI 因此不用等命令执行完，点击后页面仍然可以滚动、可以切页。
    _id="${2:-}"; shift 2 2>/dev/null
    case "$_id" in ''|*[!A-Za-z0-9]*) echo bad-id; exit 2;; esac
    _jd=/data/adb/Alone_panel/job
    mkdir -p "$_jd" 2>/dev/null
    find "$_jd" -maxdepth 1 -name '*.log' -mmin +60 -delete 2>/dev/null
    find "$_jd" -maxdepth 1 -name '*.rc' -mmin +60 -delete 2>/dev/null
    rm -f "$_jd/$_id.rc" "$_jd/$_id.log" 2>/dev/null
    _cmd="sh $MODDIR/scripts/cli.sh $*"
    if command -v setsid >/dev/null 2>&1; then
      setsid sh -c "$_cmd > $_jd/$_id.log 2>&1; echo \$? > $_jd/$_id.rc" >/dev/null 2>&1 &
    else
      sh -c "$_cmd > $_jd/$_id.log 2>&1; echo \$? > $_jd/$_id.rc" >/dev/null 2>&1 &
    fi
    printf '%s\n' "$_id"
    exit 0;;
  jobstat)
    # 查询后台任务：未完成回 run；完成回 done <rc> 并把标准输出附在后面
    _id="${2:-}"
    case "$_id" in ''|*[!A-Za-z0-9]*) echo bad-id; exit 2;; esac
    _jd=/data/adb/Alone_panel/job
    if [ -f "$_jd/$_id.rc" ]; then
      printf 'done %s\n' "$(cat "$_jd/$_id.rc" 2>/dev/null)"
      cat "$_jd/$_id.log" 2>/dev/null
    else
      printf 'run\n'
    fi
    exit 0;;
esac
. "$MODDIR/scripts/util.sh"
cg_escape >/dev/null 2>&1
. "$MODDIR/scripts/apply.sh"
. "$MODDIR/scripts/restore.sh"
load_conf

feat_of(){ case "$1" in F_SF) echo sf;; F_SMART) echo smart;; F_DEBLOAT) echo debloat;; F_WALT) echo walt;; F_SERVICES) echo services;; F_KEEPALIVE) echo keep;; F_DEX2OAT) echo dex;; F_LOGS) echo logs;; F_GAME) echo game;; F_COOL) echo cool;; F_CPUFREQ) echo cpufreq;; F_BLUR) echo blur;; F_PRELOAD) echo preload;; esac; }
key_of(){ case "$1" in sf) echo F_SF;; smart) echo F_SMART;; debloat) echo F_DEBLOAT;; walt) echo F_WALT;; services) echo F_SERVICES;; keep) echo F_KEEPALIVE;; dex) echo F_DEX2OAT;; logs) echo F_LOGS;; game) echo F_GAME;; cool) echo F_COOL;; cpufreq) echo F_CPUFREQ;; blur) echo F_BLUR;; preload) echo F_PRELOAD;; esac; }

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

# 启动失败必须把失败码交回去：原来恒返回 0，面板显示"已重启"而进程根本没起来。
daemon_start(){ daemon_launch || return 1; watchdog_launch >/dev/null 2>&1; return 0; }
daemon_stop(){ daemon_halt; }
# 只标记缓存过期，等面板打开/手动刷新时再按需生成完整状态
cache_refresh(){ rm -f "$BASE/status.cache"; date +%s > "$BASE/status.want" 2>/dev/null; }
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
    # fresh：催后台重建并立刻返回手上最好的一份（不再在请求里跑全量采集）
    # kick ：只催一次重建、毫秒级返回（面板刷新按钮与首屏都用它）
    case "${1:-}" in
      fresh) FORCE_FRESH=1; export FORCE_FRESH;;
      kick) exec sh "$MODDIR/scripts/status.sh" kick;;
    esac
    sh "$MODDIR/scripts/status.sh";;
  orphans)
    # 只读：当前被禁用、但不在 debloat/services 快照、也不在 keep 白名单的应用。
    # 不取操作锁、不写任何文件、绝不 enable 这些包（来源无法确认，可能为用户手动禁用）。
    orphan_json
    exit $?;;
  applist) exec sh "$MODDIR/scripts/applist.sh";;
  recent)
    # 只读：最近使用过的应用包名（每行一个），给面板"从最近使用里添加"用。
    # 面板自身的前台是 KernelSU 管理器，所以不能用"当前前台"当候选。
    _r=$(dumpsys activity lru 2>/dev/null \
      | awk '{for(i=1;i<=NF;i++) if($i ~ /\/u[0-9a-zA-Z]+$/){sub(/\/.*/,"",$i); print $i}}')
    # 部分 ROM 没有 activity lru 段，退回最近任务里的 realActivity
    [ -n "$_r" ] || _r=$(dumpsys activity recents 2>/dev/null \
      | grep -o 'realActivity=[A-Za-z0-9._]*' | sed 's/^realActivity=//')
    printf '%s\n' "$_r" | awk 'NF && !seen[$0]++' \
      | grep -vE '^(com\.android\.systemui|com\.miui\.home|com\.android\.settings|me\.weishu\.kernelsu|com\.topjohnwu\.magisk|android|Alone_panel)$' \
      | head -10;;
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
  init)
    mkdir -p "$BASE" "$SNAP"; load_conf
    chmod 755 "$MODDIR/scripts/"*.sh 2>/dev/null
    # 机型适配：命中模块内 adapt/*.conf 时落地成 override.conf 当探测兜底（已有则不覆盖），
    # 并清掉旧的核心表缓存让它按新表重探。探测正常的机器这一步什么都不改。
    caps_adapt_apply >/dev/null 2>&1
    rm -f "$BASE/caps.kv" "$BASE/caps.src" 2>/dev/null
    echo ok;;
  adapt)
    # 重新按机型匹配一次适配表；输出命中的文件名，没命中输出 none
    if caps_adapt_apply >/dev/null 2>&1; then
      head -1 "$BASE/override.conf" 2>/dev/null
    else
      echo none
    fi
    exit 0;;
  capspkg)
    # 导出适配包（调试页按钮 / 命令行都走这里）
    caps_pkg "${1:-}"
    exit 0;;
  capsrescan)
    # 重探核心表：清缓存后立即重扫一次，输出这次拿到的来源与簇数
    rm -f "$BASE/caps.kv" "$BASE/caps.src" 2>/dev/null
    caps_scan >/dev/null 2>&1
    printf 'src=%s n=%s\n' "$(caps_source)" "$(grep -c . "$BASE/caps.kv" 2>/dev/null || echo 0)"
    exit 0;;
  gprofile)
    # 游戏档位：只写「游戏中大核/中核上限」这一套，与日常档位完全独立。
    # 切日常档位不会调用这里，切这里也不会碰日常上限，两套各有各的标记文件。
    p="$1"
    case "$p" in daily|extreme|perf|balanced|eco) ;; *) echo "bad profile"; exit 2;; esac
    op_begin "gprofile"
    _gp=$(pcts_game "$p"); set -- $_gp; gbig=${1:-0}; gmid=${2:-0}
    coolbig=0; coolmid=0
    [ "$gbig" = 0 ] || coolbig=$(caps_pct big "$gbig" 2>/dev/null)
    [ "$gmid" = 0 ] || coolmid=$(caps_pct mid "$gmid" 2>/dev/null)
    case "$coolbig" in ''|*[!0-9]*) coolbig=0;; esac
    case "$coolmid" in ''|*[!0-9]*) coolmid=0;; esac
    _oldg="${GPROFILE:-balanced}"; _oldc="${COOL_MAX:-0}"; _oldm="${COOL_MID:-0}"
    conf_set GPROFILE "$p"
    conf_set COOL_MAX "$coolbig"
    conf_set COOL_MID "$coolmid"
    conf_set COOL_INDEP 1
    printf '%s\n' "$p" > "$BASE/gamepreset.mark" 2>/dev/null
    cool_set_step wide
    load_conf
    ap_result_reset
    apply_feature cool >/dev/null 2>&1; _rc=$?
    ap_feat_note cool "$_rc"; ap_acc "$_rc"; ap_flush "gprofile-$p"
    case "$AP_ACC" in
      1)
        conf_set GPROFILE "$_oldg"; conf_set COOL_MAX "$_oldc"; conf_set COOL_MID "$_oldm"
        load_conf
        oplog "游戏档位：写入失败，已回滚为「$(profile_cn "$_oldg")」，请查看调试日志"
        printf 'apply failed\n' >&2
        exit 1;;
      0)
        if [ "$coolbig" = 0 ]; then _clab="不限制"; else _clab=$(awk -v v="$coolbig" 'BEGIN{printf "%.2fGHz", v/1000000}'); fi
        if [ "$coolmid" = 0 ]; then _mlab="不限制"; else _mlab=$(awk -v v="$coolmid" 'BEGIN{printf "%.2fGHz", v/1000000}'); fi
        oplog "游戏档位：已切到「$(profile_cn "$p")」，游戏中上限 大核 ${_clab} / 中核 ${_mlab}，日常上限未改动";;
      2) oplog "游戏档位：已切到「$(profile_cn "$p")」（无适用项，未修改系统）";;
      *) oplog "游戏档位：已切到「$(profile_cn "$p")」，写入后回读未确认，见调试日志";;
    esac
    cache_refresh
    echo ok;;
  boot-apply)
    # 开机先把档位预设对齐：新装或从旧版升级上来时，按当前档位比例补算日常/游戏两套上限
    # （只在上限还全是 0 时补，不会覆盖手动设过的值），随后由本次下发写进系统。
    preset_reconcile >/dev/null 2>&1
    # 开机应用：与其它写操作互斥，且锁内绝不 spawn 常驻进程
    # （daemon/watchdog 会继承手工 fd；持锁期间派生会让 op.lock 一直被占）。
    # 时序：取锁(最多 5s) → apply_enabled_all → 释放锁 → daemon_start。
    # 所以 boot-apply 期间守护根本不运行，也就不存在"守护首轮 drift 与本次下发抢同一批节点"。
    BOOT_LOCK_WAIT=${BOOT_LOCK_WAIT:-5}
    BOOT_RETRY_DELAYS=${BOOT_RETRY_DELAYS:-5:15}
    # 就绪门：boot_completed 之后立刻下发时，system_server 的 settings/appops 常未
    # publish 完，此时写入把错误写进 stdout 而退出码仍为 0。先用写探针确认可写，
    # 最多等 BOOT_READY_WAIT 秒（需连续 2 轮通过）；仍未就绪则按原流程继续，
    # 结论写进 boot.apply.state，由守护首轮补执行兜底。
    BOOT_READY_WAIT=${BOOT_READY_WAIT:-60}
    _ba_unready=0
    case "$BOOT_READY_WAIT" in ''|*[!0-9]*) BOOT_READY_WAIT=60;; esac
    if [ "$BOOT_READY_WAIT" -gt 0 ]; then
      _ba_wi=0; _ba_hit=0
      while [ "$_ba_wi" -lt "$BOOT_READY_WAIT" ]; do
        if svc_write_ready; then
          _ba_hit=$((_ba_hit + 1))
          [ "$_ba_hit" -ge 2 ] && break
        else
          _ba_hit=0
        fi
        sleep 5
        _ba_wi=$((_ba_wi + 5))
      done
      if [ "$_ba_hit" -ge 2 ]; then
        oplog "开机应用：系统写路径就绪（写探针连续 2 轮通过，等待 ${_ba_wi}s）"
      else
        _ba_unready=1
        oplog "开机应用：等待 ${BOOT_READY_WAIT}s 写路径仍未就绪，按原流程下发，未确认项由守护补执行"
      fi
    fi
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
      boot_state_write applied "verdict=${_ba_rc} ready=$((1 - _ba_unready))"
      module_status_write boot-apply >/dev/null 2>&1
      oplog "开机应用：已完成（回读结论 ${_ba_rc}：0 已确认 / 1 失败 / 2 无适用项 / 3 未确认）"
      daemon_start
      exit 0
    fi
    # 拿不到锁：不阻塞开机、不伪装成功；日志 + module_status + stderr 三处都留痕迹，
    # 守护启动后仍会按开关重放策略，属于可观测的降级而不是静默跳过。
    boot_state_write skipped "reason=lock holder=${_ba_hold:-unknown} tries=${_ba_try} wait=${BOOT_LOCK_WAIT}s"
    module_status_write boot-apply >/dev/null 2>&1
    oplog "开机应用：跳过（skipped:boot-apply），锁持有者 ${_ba_hold:-unknown}，共重试 ${_ba_try} 次仍失败"
    printf 'skipped:boot-apply\n' >&2
    daemon_start
    exit 0;;
  smartone)
    # 帧率防护四项单独开关：只改这一项并回读，不动其它项，也不动功能总开关
    _k="${1:-}"
    case "$_k" in match|detect|smartfps|idle) ;; *) echo "bad key" >&2; exit 2;; esac
    # 单项切换也必须落快照，否则一键还原没有依据：
    #   · idle 写的是 persist.vendor.disable_idle_fps（sf 域的闸，重启都还在）
    #   · detect 写的是 ro.surface_flinger.use_content_detection_for_refresh_rate（同属 sf 域）
    # 这两项统一由 sf_snap_gate 存进 sf.kv（首写胜出，不覆盖真原值）；match / smartfps 存 smart.kv。
    case "$_k" in
      detect|idle) sf_snap_gate >/dev/null 2>&1;;
      match) snap_add smart matchpref pref "$(match_pref)";;
      smartfps) snap_add smart setting_sys is_smart_fps "$(settings get system is_smart_fps 2>/dev/null | tr -d ' \r')";;
    esac
    op_begin "smartone-$_k"
    ap_result_reset
    _rc=0
    case "$_k" in
      match)
        _pm=$(match_pref); _pm=${_pm:-0}
        if [ "$_pm" = 0 ]; then _to=1; else _to=0; fi
        cmd display set-match-content-frame-rate-pref "$_to" >/dev/null 2>&1; _rc=$?
        _now=$(match_pref); _now=${_now:-x}
        [ "$_now" = "$_to" ] || _rc=3
        _cn="视频匹配";;
      detect)
        _cur=$(gp_c ro.surface_flinger.use_content_detection_for_refresh_rate)
        case "$_cur" in false|0) _to=true;; *) _to=false;; esac
        $RP ro.surface_flinger.use_content_detection_for_refresh_rate "$_to" >/dev/null 2>&1; _rc=$?
        _now=$(gp_c ro.surface_flinger.use_content_detection_for_refresh_rate)
        [ "$_now" = "$_to" ] || _rc=3
        _cn="按画面调帧";;
      smartfps)
        _cur=$(settings get system is_smart_fps 2>/dev/null | tr -d ' \r')
        case "$_cur" in 0) _to=1;; *) _to=0;; esac
        settings put system is_smart_fps "$_to" >/dev/null 2>&1; _rc=$?
        _now=$(settings get system is_smart_fps 2>/dev/null | tr -d ' \r')
        [ "$_now" = "$_to" ] || _rc=3
        _cn="智能刷新率";;
      idle)
        # 开=允许静止降帧（disable_idle_fps=0），关=禁掉静止降帧（=1）
        _cur=$(gp_c persist.vendor.disable_idle_fps)
        case "$_cur" in 1|true) _to=0;; *) _to=1;; esac
        setprop persist.vendor.disable_idle_fps "$_to" >/dev/null 2>&1; _rc=$?
        _now=$(gp_c persist.vendor.disable_idle_fps)
        case "$_to:$_now" in 1:1|0:0) ;; *) _rc=3;; esac
        _cn="静止降帧";;
    esac
    cache_refresh
    case "$_rc" in
      0) oplog "${_cn}：已切换，回读确认"; echo ok;;
      3) oplog "${_cn}：已写入但回读未确认"; echo unsure;;
      *) oplog "${_cn}：切换失败"; exit 1;;
    esac;;
  smartget)
    # 只读：当前帧率防护某一项在系统里的真实值，1=开 0=关（面板用来等确认，不写东西）
    _k="${1:-}"
    case "$_k" in
      match) _v=$(match_pref); case "${_v:-0}" in 0) echo 0;; *) echo 1;; esac;;
      detect) _v=$(gp_c ro.surface_flinger.use_content_detection_for_refresh_rate); case "$_v" in true|1) echo 1;; *) echo 0;; esac;;
      smartfps) _v=$(settings get system is_smart_fps 2>/dev/null | tr -d ' \r'); case "$_v" in ''|0|null) echo 0;; *) echo 1;; esac;;
      idle) _v=$(gp_c persist.vendor.disable_idle_fps); case "$_v" in 1|true|TRUE) echo 0;; *) echo 1;; esac;;
      *) echo "bad key" >&2; exit 2;;
    esac;;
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
    # 整套策略 = 10 项全部打开并逐项下发（含 CPU 升降频反应；游戏满帧＋游戏降温合称游戏保护）。
    # CPU 频率调试、合成省电、触摸预启动是独立功能：不在此列，不写配置、不下发、
    # 不出现这一批的计数/输出/日志里（要开请到对应页单独开）。
    # · 每一项都走 P4 已有单 feature 路径（feat_on_one → apply_feature），不新造批量逻辑
    op_begin applyall
    ok_n=0; skip_n=0; unsure_n=0; fail_n=0; fail_list=""
    ap_result_reset
    oplog "一键应用（10 项常用）：开始应用，当前模式：$(profile_cn "$PROFILE")"
    for f in sf smart walt debloat services keep dex logs game cool; do
      _nm=$(feat_cn "$f")
      feat_on_one "$f"; _rrc=$?
      ap_feat_note "$f" "$_rrc"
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
    # 状态文件当场改成"已应用"：否则顶栏会继续挂着上一次的"已还原"
    module_status_write applyall >/dev/null 2>&1
    # 一键应用打开了进游戏锁帧/降温，这两项要后台服务在跑才生效；
    # 以前只管写、不管拉，用户看到的就是"应用成功但守护没起来"。
    if [ "${F_GAME:-0}" = 1 ] || [ "${F_COOL:-0}" = 1 ]; then
      if sh "$MODDIR/scripts/cli.sh" daemon start >/dev/null 2>&1; then
        oplog "守护进程：已随一键应用启动"
      else
        oplog "守护进程：启动失败（见 daemon.stderr.log）"
      fi
      if sh "$MODDIR/scripts/cli.sh" watchdog start >/dev/null 2>&1; then
        oplog "自动重启守护：已启动"
      else
        oplog "自动重启守护：启动失败（见 daemon.stderr.log）"
      fi
      module_status_write applyall >/dev/null 2>&1
    fi
    oplog "一键应用（10 项常用）完成：已确认 ${ok_n} 项，跳过 ${skip_n} 项，未确认 ${unsure_n} 项，失败 ${fail_n} 项"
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
      log_trim "$RJOB_LOG" 2>/dev/null
      rst_job_write accepted '' '' '已受理，等待执行体启动' "$_nod" "$_start" accepted
      op_claim_release
      # 执行体一出生就先把自己挪出管理器的 app cgroup：面板切后台会被系统中
      # 冻结整个 app cgroup（wchan=do_freezer_trap），还原会中途永久挂起。
      if [ -x "$OP_BB" ]; then
        "$OP_BB" setsid "$OP_BB" ash -c 'trap "" HUP; exec sh "$1" "$2" "$3" "$4"' alone-restore \
          "$MODDIR/scripts/cli.sh" __restore_all_worker "$_nod" "$OP_RUNID" \
          7>&- 8>&- </dev/null >>"$RJOB_LOG" 2>&1 &
      else
        setsid /system/bin/sh -c 'trap "" HUP; exec sh "$1" "$2" "$3" "$4"' alone-restore \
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
    # abort：面板上「中止还原」——执行体被冻住或某条系统命令挂死时，用户必须能自己收场。
    if [ "${1:-}" = "abort" ]; then
      _ab=$(rst_job_abort 2>/dev/null)
      op_lock_force_clear >/dev/null 2>&1
      oplog "一键还原：面板请求中止（pid=${_ab:-none}）"
      printf 'aborted:%s\n' "${_ab:-none}"
      exit 0
    fi
    printf '{"job":%s,"lock":%s}\n' "$(rst_job_json)" "$(op_lock_json)"
    exit 0;;
  oplock)
    case "${1:-status}" in
      status) op_lock_json; echo ;;
      clear)
        # 这个入口必须能"真的解开"，不能再被锁本身挡住：
        # 1) 任务记录还停在 accepted/running 时先收尾，面板轮询才会立刻结束；
        # 2) 再把仍攥着锁 fd 的本模块进程结束掉（flock 绑在 fd 上，不杀进程锁不会松）；
        # 3) 最后清记录与目录锁。
        _ab=$(rst_job_abort 2>/dev/null)
        if op_lock_purge >/dev/null 2>&1; then
          op_log_clear=1
        else
          op_log_clear=0
        fi
        op_lock_force_clear >/dev/null 2>&1
        if [ "$op_log_clear" = 1 ]; then
          echo "purged:${_ab:-none}"
        else
          echo "locked:${_ab:-none}"
        fi ;;
      *) echo 'bad sub'; exit 2 ;;
    esac
    exit 0;;
  set)
    k="$1"; v="$2"
    op_begin "set"
    # 强制满帧（F_GAMEFORCE）：不是普通功能开关 —— 它不写 sysfs、也没有快照可还原，
    # 只决定 apply_sf 走不走游戏分支（锁本机最高刷新率）。所以单独一支：
    # 落配置 → 立刻按新语义重算刷新率 → 回读真实 vsync 再报结果。
    # 用户场景：游戏加进名单了，但固件报的前台包名和名单不一致 → 后台永远认不出游戏，
    # 打开这个开关就能不看包名直接锁最高刷新率。
    if [ "$k" = F_GAMEFORCE ]; then
      case "$v" in 0|1) ;; *) echo "bad value"; exit 2;; esac
      conf_set F_GAMEFORCE "$v"
      load_conf
      ap_result_reset
      if [ "$v" = 1 ]; then
        # 省电档会把 min_refresh_rate 钉在 60：只抬 peak 与 secure 落点，下限还卡在 60，
        # 系统会继续在 60~最高之间自己挑，实测到不了满帧。强制满帧要真的顶到最高，
        # 先把下限放开（原值已进快照，关掉或还原时由 apply_sf / sf_peak_restore 写回）。
        settings delete system min_refresh_rate >/dev/null 2>&1
        apply_sf
        _cur=$(sf_fps); _cur=${_cur%%.*}
        _gm=$(sf_game_max)
        case "$_gm" in ''|*[!0-9]*) _gm=0 ;; esac
        case "$_cur" in ''|*[!0-9]*) _cur=0 ;; esac
        if [ "$_gm" -gt 0 ] && [ "$_cur" -ge $((_gm - 3)) ]; then
          oplog "强制满帧：已开，屏幕已到 ${_cur}Hz（本机最高 ${_gm}Hz）"
          printf 'ok:%sHz\n' "$_cur"
        else
          oplog "强制满帧：已开，但回读 ${_cur}Hz 还没到本机最高 ${_gm}Hz，见调试日志"
          printf 'ok-partial:%sHz\n' "$_cur"
        fi
      else
        # 关：有日常刷新率功能就按当前档位重算；没有就交还快照原值，不硬写档位值
        if [ "${F_SF:-0}" = 1 ]; then apply_sf; else sf_peak_restore; fi
        oplog "强制满帧：已关，刷新率交还当前档位（$(profile_cn "$PROFILE")）"
        echo ok
      fi
      cache_refresh
      exit 0
    fi
    case "$k" in
      F_SF|F_SMART|F_DEBLOAT|F_WALT|F_SERVICES|F_KEEPALIVE|F_DEX2OAT|F_LOGS|F_GAME|F_COOL|F_CPUFREQ|F_BLUR|F_PRELOAD|COOL_AUTO)
        case "$v" in 0|1) ;; *) echo "bad value"; exit 2;; esac
        f=$(feat_of "$k")
        _nm=$(key_cn "$k")
        # 开「游戏降温」但两个上限都还是不限制时，等于没限频（会显示成"无需修改"）。
        # 按本机档位表各降一档落成默认值，让这个开关真的起作用；用户随后可在下拉里再改。
        if [ "$k" = F_COOL ] && [ "$v" = 1 ] && [ "${COOL_MAX:-0}" = 0 ] && [ "${COOL_MID:-0}" = 0 ]; then
          _d6="$CPUD_BIG"
          _d0="$CPUD_MID"
          _n6=$(cat "$_d6/scaling_max_freq" 2>/dev/null)
          _n0=$(cat "$_d0/scaling_max_freq" 2>/dev/null)
          _s6=$(awk -v t="${_n6:-0}" '{b=0;for(i=1;i<=NF;i++){n=$i+0; if(n>0 && (!t || n<t) && n>b) b=n} if(b>0) print b}' "$_d6/scaling_available_frequencies" 2>/dev/null)
          _s0=$(awk -v t="${_n0:-0}" '{b=0;for(i=1;i<=NF;i++){n=$i+0; if(n>0 && (!t || n<t) && n>b) b=n} if(b>0) print b}' "$_d0/scaling_available_frequencies" 2>/dev/null)
          case "$_s6" in ''|*[!0-9]*) _s6=0;; esac
          case "$_s0" in ''|*[!0-9]*) _s0=0;; esac
          if [ "$_s6" -gt 0 ] || [ "$_s0" -gt 0 ]; then
            [ "$_s6" -gt 0 ] && conf_set COOL_MAX "$_s6"
            [ "$_s0" -gt 0 ] && conf_set COOL_MID "$_s0"
            load_conf
          fi
        fi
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
        best=$(awk -v t="$v" '{for(i=1;i<=NF;i++) if($i<=t && $i>b) b=$i} END{print b+0}' "$CPUD_BIG"/scaling_available_frequencies 2>/dev/null)
        [ "$best" -gt 0 ] 2>/dev/null || { echo "bad freq"; exit 2; }
        ap_result_reset
        cool_uncap
        param_apply COOL_MAX "$best" cool "游戏大核上限" " kHz" n || exit 1
        # 手调数值优先于档位：标成自定义并清掉档位标记，之后切档也不会被悄悄改回去
        conf_set GPROFILE custom; printf 'custom\n' > "$BASE/gamepreset.mark" 2>/dev/null; load_conf;;
      COOL_MID)
        case "$v" in ''|*[!0-9]*) echo "bad value"; exit 2;; esac
        best=$(awk -v t="$v" '{for(i=1;i<=NF;i++) if($i<=t && $i>b) b=$i} END{print b+0}' "$CPUD_MID"/scaling_available_frequencies 2>/dev/null)
        [ "$best" -gt 0 ] 2>/dev/null || { echo "bad freq"; exit 2; }
        ap_result_reset
        cool_uncap
        param_apply COOL_MID "$best" cool "游戏中核上限" " kHz" n || exit 1
        conf_set GPROFILE custom; printf 'custom\n' > "$BASE/gamepreset.mark" 2>/dev/null; load_conf;;
      CAP_MAX|CAP_MID)
        # 日常（非游戏）上限：0 表示不限制；非 0 值对齐到该簇真实可用的最高档
        case "$v" in ''|*[!0-9]*) echo "bad value"; exit 2;; esac
        if [ "$k" = CAP_MAX ]; then _pol=6; _lbl="日常大核上限"; else _pol=0; _lbl="日常中核上限"; fi
        if [ "$v" = 0 ]; then _best=0; else
          _best=$(awk -v t="$v" '{for(i=1;i<=NF;i++) if($i<=t && $i>b) b=$i} END{print b+0}' /sys/devices/system/cpu/cpufreq/policy$_pol/scaling_available_frequencies 2>/dev/null)
          [ "$_best" -gt 0 ] 2>/dev/null || { echo "bad freq"; exit 2; }
        fi
        ap_result_reset
        cool_uncap
        if [ "$_best" = 0 ]; then
          conf_set "$k" 0
          conf_set PROFILE custom; printf 'custom\n' > "$BASE/preset.mark" 2>/dev/null
          load_conf
          apply_feature cool >/dev/null 2>&1; _rcc=$?
          ap_flush "set-$k"
          case "$_rcc" in
            1) printf 'apply failed\n' >&2; exit 1;;
            *) oplog "${_lbl}：已取消限制（不限制），回读确认";;
          esac
        else
          param_apply "$k" "$_best" cool "$_lbl" " kHz" n || exit 1
          conf_set PROFILE custom; printf 'custom\n' > "$BASE/preset.mark" 2>/dev/null; load_conf
        fi;;
      DEX_SHARES)
        case "$v" in ''|*[!0-9]*) echo "bad value"; exit 2;; esac
        [ "$v" -ge 64 ] && [ "$v" -le 4096 ] || { echo "out of range"; exit 2; }
        param_apply "$k" "$v" dex "$(key_cn "$k")" "" "" 1 || exit 1;;
      PROFILE_LOCK)
        case "$v" in 0|1) ;; *) echo "bad value"; exit 2;; esac
        conf_set "$k" "$v"; load_conf; cache_refresh
        if [ "$v" = 1 ]; then oplog "档位锁定：已开启，切使用模式只换名字、不动细项"; else oplog "档位锁定：已关闭，切档会重新带好刷新率／频率／巡检节奏"; fi;;
      PROFILE_PRESET)
        case "$v" in 0|1) ;; *) echo "bad value"; exit 2;; esac
        conf_set "$k" "$v"; load_conf; cache_refresh
        if [ "$v" = 1 ]; then oplog "档位预设：已开启，切使用模式会同时按档位打开/关闭对应功能"; else oplog "档位预设：已关闭，切使用模式只改参数，不动功能开关"; fi;;
      SF_FORCE)
        case "$v" in 0|1) ;; *) echo "bad value"; exit 2;; esac
        conf_set "$k" "$v"; load_conf; cache_refresh
        if [ "$v" = 1 ]; then oplog "实验刷新率：已允许写入系统未列出的档位，屏幕不支持时会自动回落到能用的档"; else oplog "实验刷新率：已关闭，只允许系统列出的档位"; fi;;
      SLEEP_FPS)
        case "$v" in 0|60|90|120) ;; *) echo "bad value"; exit 2;; esac
        conf_set "$k" "$v"; load_conf; cache_refresh
        if [ "$v" = 0 ]; then oplog "息屏刷新率：已关闭，息屏不做额外处理"; else oplog "息屏刷新率：息屏时上限设为 ${v}Hz，亮屏恢复日常档位"; fi;;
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
          60|90|120) case " $(sf_rates) " in *" $v "*) ;; *) echo "unsupported rate"; exit 2;; esac;;
          144|165) [ "${SF_FORCE:-0}" = 1 ] || { echo "need force"; exit 2; };;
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
    # 只有带包名的子命令才校验包名；clear 不需要包名，否则 $2 为空会被判 bad pkg
    case "$sub" in
      add|remove) valid_token "$p" || { echo "bad pkg"; exit 2; };;
      clear) ;;
      *) echo "bad sub"; exit 2;;
    esac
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
      clear)
        # 清空 = 逐个走 remove 同一套还原（restore_pkg → 快照回读），不另写 enable；
        RST_STOPPED=0
        # 任一项还原失败就整体中止、配置不动，避免出现"列表清了但系统还禁用着"。
        list=$(eval "echo \$$key")
        _n=$(echo $list | wc -w)
        if [ "$_n" -eq 0 ]; then echo ok; exit 0; fi
        _cfail=0
        for p in $list; do
          RST_NOOP=0
          restore_pkg "$f" "$p"
          [ "$?" = 1 ] && _cfail=1
        done
        if [ "$_cfail" = 1 ]; then
          case "$cmd" in
            svc) oplog "后台服务精简：清空时有恢复失败项，配置未修改，见 restore.result.log";;
            deb) oplog "性能组件精简：清空时有恢复失败项，配置未修改，见 restore.result.log";;
            game) oplog "游戏锁帧：清空时有项未还原，配置未修改";;
          esac
          cache_refresh
          printf 'restore failed\n' >&2
          exit 1
        fi
        conf_set "$key" '""'
        load_conf
        # 有几个虽然启用了但系统仍带 stopped 标记：单独说一句，不混在"已恢复"里
        _stn=${RST_STOPPED:-0}
        if [ "$_stn" -gt 0 ]; then _stx="；其中 ${_stn} 个仍带 stopped 标记，隐式广播要等系统重新拉起后才恢复"; else _stx=""; fi
        case "$cmd" in
          svc) oplog "后台服务精简：已清空 ${_n} 个（逐个回读确认已恢复）${_stx}";;
          deb) oplog "性能组件精简：已清空 ${_n} 个（逐个回读确认已恢复）${_stx}";;
          game) oplog "游戏锁帧：已清空 ${_n} 个监听${_stx}";;
        esac
        cache_refresh
        echo ok; exit 0;;
      *) echo "bad sub"; exit 2;;
    esac
    cache_refresh
    echo ok;;
  gamemode)
    # 游戏模式：一条命令把「进游戏该有的样子」整套落好，语音/面板都只调这一个入口。
    # on  = 游戏中上限不限制 + 刷新率游戏锁帧（顺带清温控限刷） + 游戏满帧监听
    # off = 游戏中上限回「均衡」 + 关掉游戏满帧监听；刷新率回到进游戏模式之前的样子
    # 全程不碰日常档位、不碰用户手设的日常上限（两套上限本来就是分开存的）。
    case "${1:-on}" in
      on|1) _gm=1;;
      off|0) _gm=0;;
      *) echo "bad arg"; exit 2;;
    esac
    op_begin "gamemode"
    _og="${GPROFILE:-balanced}"; _ocb="${COOL_MAX:-0}"; _ocm="${COOL_MID:-0}"
    _osf="${F_SF:-0}"; _ogm="${F_GAME:-0}"
    ap_result_reset
    _fail=""
    _app(){ ap_feat_note "$1" "$2"; ap_acc "$2"; case "$2" in 1) _fail="$_fail $1";; esac; }
    if [ "$_gm" = 1 ]; then
      # 1) 游戏中上限放开。pcts_game 的 daily/extreme 就是 0/0＝不限制，按本机簇峰值算
      conf_set GPROFILE extreme
      conf_set COOL_MAX 0; conf_set COOL_MID 0; conf_set COOL_INDEP 1
      printf 'extreme\n' > "$BASE/gamepreset.mark" 2>/dev/null
      load_conf
      apply_feature cool >/dev/null 2>&1; _r1=$?
      _app cool "$_r1"
      # 2) 刷新率：进游戏后由 apply_sf 的游戏分支锁满帧，并清掉系统温控限刷
      # 本来就开着就不重复下发，也不进本次结果（不把「已在用」混进「刚写入」的账）
      if [ "${F_SF:-0}" = 1 ]; then
        printf '1' > "$BASE/game.sf.was" 2>/dev/null
      else
        printf '0' > "$BASE/game.sf.was" 2>/dev/null
        feat_on_one sf; _r2=$?
        case "$_r2" in 0|2|3) conf_set F_SF 1; load_conf;; esac
        _app sf "$_r2"
      fi
      # 3) 游戏满帧：按游戏名单监听，进了名单才锁帧
      if [ "${F_GAME:-0}" != 1 ]; then
        feat_on_one game; _r3=$?
        case "$_r3" in 0|2|3) conf_set F_GAME 1; load_conf;; esac
        _app game "$_r3"
      fi
      if [ -n "$_fail" ]; then
        conf_set GPROFILE "$_og"; conf_set COOL_MAX "$_ocb"; conf_set COOL_MID "$_ocm"; load_conf
        oplog "游戏模式：打开失败（${_fail# }），游戏上限已回滚为「$(profile_cn "$_og")」，见 apply.result.log"
        ap_flush "gamemode-on"; cache_refresh
        printf 'apply failed\n' >&2; exit 1
      fi
      oplog "游戏模式：已打开（游戏中上限不限制 · 刷新率游戏锁帧 · 满帧监听已开），日常档位与日常上限未改动"
      ap_flush "gamemode-on"
    else
      conf_set GPROFILE balanced
      _gg=$(pcts_game balanced); set -- $_gg
      _gb=$(caps_pct big "${1:-82}" 2>/dev/null); _gmf=$(caps_pct mid "${2:-78}" 2>/dev/null)
      case "$_gb" in ''|*[!0-9]*) _gb=0;; esac
      case "$_gmf" in ''|*[!0-9]*) _gmf=0;; esac
      conf_set COOL_MAX "$_gb"; conf_set COOL_MID "$_gmf"; conf_set COOL_INDEP 1
      printf 'balanced\n' > "$BASE/gamepreset.mark" 2>/dev/null
      load_conf
      apply_feature cool >/dev/null 2>&1; _r1=$?
      _app cool "$_r1"
      if [ "${F_GAME:-0}" = 1 ]; then
        restore_feature game >/dev/null 2>&1; _r3=$?
        case "$_r3" in 0|2|3) conf_set F_GAME 0; load_conf;; esac
        _app game "$_r3"
      fi
      # 刷新率：进游戏模式前本来关着，退出就还回去；本来就开着就不动
      _was=1; [ -s "$BASE/game.sf.was" ] && _was=$(cat "$BASE/game.sf.was" 2>/dev/null | tr -d '\r\n ')
      if [ "$_was" = 0 ]; then
        restore_feature sf >/dev/null 2>&1; _r4=$?
        case "$_r4" in 0|2|3) conf_set F_SF 0; load_conf;; esac
        _app sf "$_r4"
      fi
      rm -f "$BASE/game.sf.was"
      if [ -n "$_fail" ]; then
        oplog "游戏模式：退出时写回失败（${_fail# }），见 apply.result.log"
        ap_flush "gamemode-off"; cache_refresh
        printf 'apply failed\n' >&2; exit 1
      fi
      if [ "$_gb" = 0 ]; then _cl="不限制"; else _cl=$(awk -v v="$_gb" 'BEGIN{printf "%.2fGHz",v/1000000}'); fi
      if [ "$_gmf" = 0 ]; then _ml="不限制"; else _ml=$(awk -v v="$_gmf" 'BEGIN{printf "%.2fGHz",v/1000000}'); fi
      oplog "游戏模式：已退出（游戏中上限回到「均衡」大核 ${_cl} / 中核 ${_ml}，满帧监听已关），日常档位未改动"
      ap_flush "gamemode-off"
    fi
    cache_refresh
    echo ok;;
  profile)
    p="$1"
    case "$p" in
      daily|extreme|perf|balanced|eco) ;;
      *) echo "bad profile"; exit 2;;
    esac
    # 强制满帧（F_GAMEFORCE）与档位语义直接冲突：它还开着时 apply_sf 会一直命中，
    # 无条件走游戏分支锁最高刷新率，切省电/均衡都会被顶回最高（用户看到的就是
    # "点了省电还是 120"）。所以切档时先关掉它，并在操作日志里说清楚。
    # 面板切档/一键应用/语音切档最终都走这条分支，一处收口即可。
    if [ "${F_GAMEFORCE:-0}" = 1 ]; then
      conf_set F_GAMEFORCE 0
      load_conf
      oplog "强制满帧：已随档位切换关闭（它会一直锁最高刷新率，不关档位写不进去）"
    fi
    # 四档预设：每档同时定义「日常上限」和「游戏上限」两套，切一次两套一起落。
    # 全部用相对本机簇峰值的百分比（rbig/rmid 日常，gbig/gmid 游戏），运行时按本机
    # cpuinfo_max_freq 折算再吸附到本机可用档，跨机型通用，不写死任何绝对值。
    case "$p" in
      # 日常档位只决定「刷新率 / 巡检节奏 / 编译权重 / 日常上限」；
      # 游戏上限由独立的游戏档位（gprofile）决定，切这里一律不碰。
      # smart=1 会打开系统「智能刷新率」，由系统按画面内容在 min..peak 之间自己挑，
      # 实测锁 60 的省电档被它顶到 90 —— 所以只有「不锁具体档位」的 auto 档才开它，
      # 均衡/省电要的是恒刷，必须关掉（与下面「均衡与省电保持恒刷」的说明一致）。
      daily|extreme) up=4000;  uclamp=50; rate=auto; fgnap=6;  idlenap=10; smart=1;;
      perf)          up=6000;  uclamp=45; rate=auto; fgnap=7;  idlenap=18; smart=1;;
      balanced)      up=6000;  uclamp=40; rate=90;   fgnap=8;  idlenap=20; smart=0;;
      eco)           up=10000; uclamp=20; rate=60;   fgnap=10; idlenap=30; smart=0;;
    esac
    # 日常上限比例：唯一数值来源在 util.sh（pcts_daily），这里只取两个数
    set -- $(pcts_daily "$p"); rbig=${1:-0}; rmid=${2:-0}
    # 档位里的频率上限必须落在本机真实档位表内：否则面板会显示一个永远写不进去的值
    # （如 2.84GHz「本机无此档」）。取不超过目标值的最高可用档，没有可用档就按不限制。
    capfit(){ # dir target
      local d="$1" t="$2" best=0 f
      case "$t" in ''|*[!0-9]*|0) printf 0; return 0;; esac
      for f in $(cat "$d/scaling_available_frequencies" 2>/dev/null); do
        case "$f" in ''|*[!0-9]*) continue;; esac
        [ "$f" -le "$t" ] && [ "$f" -gt "$best" ] && best="$f"
      done
      printf '%s' "$best"
    }
    # 上限按本机簇峰值比例算（不再写死 8 Elite 的绝对值），再吸附到本机可用档
    if [ "$rbig" = 0 ]; then capbig=0; else capbig=$(caps_pct big "$rbig" 2>/dev/null); fi
    if [ "$rmid" = 0 ]; then capmid=0; else capmid=$(caps_pct mid "$rmid" 2>/dev/null); fi
    case "$capbig" in ''|*[!0-9]*) capbig=0;; esac
    case "$capmid" in ''|*[!0-9]*) capmid=0;; esac
    # 90Hz 这类档位不是每台设备都支持：不支持就退到 60（宁可更省，不回落到最高刷）
    if [ "$rate" != auto ]; then
      case " $(sf_rates) " in *" $rate "*) ;; *) rate=60;; esac
    fi
    # 档位锁定：只换名字，不改细项、不写系统。给"手调过一堆值、只想换标签"的场景用。
    if [ "${PROFILE_LOCK:-0}" = 1 ]; then
      _oldp="$PROFILE"
      conf_set PROFILE "$p"; load_conf
      cache_refresh
      oplog "日常使用模式：已切到「$(profile_cn "$p")」，细项与功能预设均已锁定，保持当前设置"
      echo ok
      echo "提示：档位已锁定（PROFILE_LOCK=1），本次只切换了名称，刷新率／频率／巡检节奏均未改动。"
      echo "      要让它真正写入系统，先执行：set PROFILE_LOCK 0 再切档。"
      exit 0
    fi
    _oldp="$PROFILE"; _oldup="$WALT_UP"
    _olduc="$DEX_UCLAMP"; _oldrate="${SF_RATE:-auto}"
    _oldfgnap="${DAEMON_FG_NAP:-6}"; _oldidlenap="${DAEMON_IDLE_NAP:-10}"
    _oldcapbig="${CAP_MAX:-0}"; _oldcapmid="${CAP_MID:-0}"; _oldsmart="${F_SMART:-0}"
    _oldcoolmid="${COOL_MID:-0}"
    conf_set PROFILE "$p"
    conf_set WALT_UP "$up"
    conf_set DEX_UCLAMP "$uclamp"
    conf_set SF_RATE "$rate"
    conf_set DAEMON_FG_NAP "$fgnap"
    conf_set DAEMON_IDLE_NAP "$idlenap"
    conf_set CAP_MAX "$capbig"
    conf_set CAP_MID "$capmid"
    # 只写日常这一套：游戏上限归游戏档位管，这里绝不覆盖用户游戏侧的值
    printf '%s\n' "$p" > "$BASE/preset.mark" 2>/dev/null
    cool_set_step wide
    load_conf
    ap_result_reset
    # 档位要锁具体刷新率（均衡 90 / 省电 60）时，必须把「屏幕刷新率」功能一并打开。
    # 原因：settings 只写一次，系统的刷新率策略在几十秒内就把它顶回原值，用户实测
    # 点「省电」后实际仍是 120Hz，而这一次写入的回读是成功的——典型的"写了又被顶回"。
    # 开关打开后守护每分钟重放一次（apply_enabled_all 只重放 feat_enabled=1 的项），才压得住。
    # auto 档（日常/性能/极致，不压刷新率）不动这个开关，交回用户自己管。
    _oldsf="${F_SF:-0}"
    _sflinked=0
    if [ "${PROFILE_PRESET:-1}" = 1 ] && [ "$rate" != auto ] && [ "${F_SF:-0}" != 1 ]; then
      conf_set F_SF 1; load_conf; _sflinked=1
    fi
    apply_feature sf   >/dev/null 2>&1; _rs=$?
    apply_feature walt >/dev/null 2>&1; _rw=$?
    apply_feature dex  >/dev/null 2>&1; _rd=$?
    apply_feature cool >/dev/null 2>&1; _rc=$?
    ap_feat_note sf "$_rs"; ap_feat_note walt "$_rw"; ap_feat_note dex "$_rd"; ap_feat_note cool "$_rc"
    AP_ACC=$_rs
    ap_acc "$_rw"
    ap_acc "$_rd"
    ap_acc "$_rc"
    # 合成省电（关窗口模糊 + 降动画）跟着档位走：省电档开，日用/均衡档关。
    # 已经是目标状态就不碰系统，避免每次切档都重复写同一个值。
    case "$p" in eco) _bl=1;; *) _bl=0;; esac
    _oldbl="${F_BLUR:-0}"
    _blfail=0
    if [ 1 = 1 ]; then
      if [ "$_bl" = 1 ]; then
        apply_feature blur >/dev/null 2>&1; _rb=$?
        ap_feat_note blur "$_rb"
        ap_acc "$_rb"
        case "$_rb" in
          0|2|3) conf_set F_BLUR 1; load_conf;;
          1) _blfail=1;;
        esac
      else
        restore_feature blur >/dev/null 2>&1; _rb=$?
        ap_feat_note blur "$_rb"
        ap_acc "$_rb"
        case "$_rb" in
          1) _blfail=1;;
          *) conf_set F_BLUR 0; load_conf;;
        esac
      fi
    fi
    # 智能降帧跟着档位走：日用放开（静止画面自动降到 60/30Hz），均衡与省电保持恒刷。
    # 每次切档都按目标方向写一遍（幂等），不依赖上一次状态，避免快照原值被污染后回不去。
    _sfail=0
    if [ "$smart" = 1 ]; then
      apply_feature smart >/dev/null 2>&1; _rsc=$?
    else
      apply_feature smarton >/dev/null 2>&1; _rsc=$?
    fi
    ap_feat_note smart "$_rsc"
    ap_acc "$_rsc"
    case "$_rsc" in
      1) _sfail=1;;
      *) conf_set F_SMART "$smart"; load_conf;;
    esac
    ap_flush profile
    if [ "$_rs" = 1 ] || [ "$_rw" = 1 ] || [ "$_rd" = 1 ] || [ "$_rc" = 1 ] || [ "$_blfail" = 1 ] || [ "$_sfail" = 1 ]; then
      conf_set PROFILE "$_oldp"; conf_set WALT_UP "$_oldup"
      conf_set COOL_MID "$_oldcoolmid"; conf_set DEX_UCLAMP "$_olduc"
      conf_set SF_RATE "$_oldrate"
      conf_set DAEMON_FG_NAP "$_oldfgnap"; conf_set DAEMON_IDLE_NAP "$_oldidlenap"
      conf_set F_BLUR "$_oldbl"
      conf_set CAP_MAX "$_oldcapbig"; conf_set CAP_MID "$_oldcapmid"
      conf_set F_SMART "$_oldsmart"
      [ "$_sflinked" = 1 ] && conf_set F_SF "$_oldsf"
      [ "$_blfail" = 1 ] && restore_feature blur >/dev/null 2>&1
      [ "$_sfail" = 1 ] && restore_feature smart >/dev/null 2>&1
      load_conf
      oplog "日常档位：写入失败，配置已回滚为「$(profile_cn "$_oldp")」，请查看调试日志"
      printf 'apply failed\n' >&2
      exit 1
    fi
    # ── 档位联动功能预设 ──
    # 档位不再只是参数：这一档该开的功能一并在同一次切换里打开，该关的关掉。
    # 放在参数落地之后执行：参数失败上面已经整轮回滚并退出，不会留下"参数回滚、功能已开"的半截状态。
    _pok=0; _poff=0; _pfail=0; _pfail_list=""
    if [ "${PROFILE_PRESET:-1}" = 1 ]; then
      for _f in services debloat logs keep preload; do
        _want=$(preset_want "$p" "$_f")
        _k=$(key_of "$_f")
        eval "_cur=\${$_k}"
        [ "${_cur:-0}" = "$_want" ] && continue
        if [ "$_want" = 1 ]; then
          feat_on_one "$_f"; _prc=$?
          case "$_prc" in
            0|2|3) _pok=$((_pok + 1));;
            *) _pfail=$((_pfail + 1)); _pfail_list="$_pfail_list $_f";;
          esac
        else
          restore_feature "$_f" >/dev/null 2>&1; _prc=$?
          case "$_prc" in
            0|2|3) conf_set "$_k" 0; load_conf; _poff=$((_poff + 1));;
            *) _pfail=$((_pfail + 1)); _pfail_list="$_pfail_list $_f";;
          esac
        fi
      done
      if [ -n "$_pfail_list" ]; then
        oplog "档位预设：打开 ${_pok} 项、关闭 ${_poff} 项，失败 ${_pfail} 项（${_pfail_list# }）——失败项开关未改，到对应页手动重试"
      elif [ "$_pok" -gt 0 ] || [ "$_poff" -gt 0 ]; then
        oplog "档位预设：按「$(profile_cn "$p")」打开 ${_pok} 项、关闭 ${_poff} 项，回读确认"
      else
        oplog "档位预设：已是「$(profile_cn "$p")」的预设状态，本次未改动功能开关"
      fi
    fi
    # 档位要靠守护持续压住（刷新率会被系统策略顶回、巡检节奏也归它管）。
    # 守护没在跑时切档＝只改一次，几十秒后就回弹，用户看到的就是「点了没效果」。
    if ! daemon_alive >/dev/null 2>&1; then
      if daemon_start >/dev/null 2>&1; then
        oplog "守护进程：没在跑，已随切档拉起"
      else
        oplog "守护进程：没在跑且启动失败（见 daemon.stderr.log），档位改动可能被系统顶回"
      fi
    fi
    cache_refresh
    log "profile applied -> $p (rate=$rate walt_up=$up cap=$capbig/$capmid uclamp=$uclamp fgnap=$fgnap idlenap=$idlenap preset=$_pok/$_poff/$_pfail)"
    if [ "$rate" = auto ]; then _rlab="最高(自适应)"; else _rlab="${rate}Hz"; fi
    # 只报日常上限：游戏上限由游戏档位单独设置，这里不出现它的值
    if [ "$capbig" = 0 ]; then _clab="不限制"; else _clab=$(awk -v v="$capbig" 'BEGIN{printf "%.2fGHz", v/1000000}'); fi
    if [ "$capmid" = 0 ]; then _mlab="不限制"; else _mlab=$(awk -v v="$capmid" 'BEGIN{printf "%.2fGHz", v/1000000}'); fi
    case "$AP_ACC" in
      0) if [ "$_sflinked" = 1 ]; then
           oplog "日常使用模式：已切到「$(profile_cn "$p")」，日常上限 大核 ${_clab} / 中核 ${_mlab}，刷新率 ${_rlab}，回读确认；屏幕刷新率功能已随档位打开，守护每分钟重放一次压住系统回弹"
         else
           oplog "日常使用模式：已切到「$(profile_cn "$p")」，日常上限 大核 ${_clab} / 中核 ${_mlab}，刷新率 ${_rlab}，WALT ${up}µs，巡检 前台${fgnap}s·息屏${idlenap}s，回读确认"
         fi;;
      2) oplog "日常档位：已切到「$(profile_cn "$p")」（无适用项，未修改系统）";;
      *) oplog "日常使用模式：已切到「$(profile_cn "$p")」，但回读未确认";;
    esac
    echo ok;;
  listexport)
    # 名单备份：4 个名单原样写成一行 JSON，放下载目录，换机/重装后可直接导回
    _d=/storage/emulated/0/Download/Alone_panel
    mkdir -p "$_d" 2>/dev/null
    _f="$_d/lists.json"
    printf '{"at":"%s","game":"%s","deb":"%s","svc":"%s","msgwl":"%s"}\n' \
      "$(date '+%Y-%m-%d %H:%M:%S')" "$GAME_PKGS" "$DEBLOAT_PKGS" "$SERVICES_PKGS" "$MSG_WHITELIST" > "$_f" 2>/dev/null
    if [ ! -s "$_f" ]; then echo "write failed"; exit 1; fi
    oplog "名单：已导出到 $_f"
    echo "$_f";;
  listimport)
    _d=/storage/emulated/0/Download/Alone_panel; _f="$_d/lists.json"
    if [ ! -s "$_f" ]; then echo "no lists.json"; exit 2; fi
    op_begin "listimport"
    _g=$(sed -n 's/.*"game":"\([^"]*\)".*/\1/p' "$_f" | head -1)
    _x=$(sed -n 's/.*"deb":"\([^"]*\)".*/\1/p' "$_f" | head -1)
    _v=$(sed -n 's/.*"svc":"\([^"]*\)".*/\1/p' "$_f" | head -1)
    _m=$(sed -n 's/.*"msgwl":"\([^"]*\)".*/\1/p' "$_f" | head -1)
    _keep(){ for _p in $1; do valid_token "$_p" && pkg_installed "$_p" && printf '%s ' "$_p"; done; }
    _g=$(_keep "$_g"); _x=$(_keep "$_x"); _v=$(_keep "$_v"); _m=$(_keep "$_m")
    _cnt(){ echo $1 | wc -w; }
    ap_result_reset
    _rg=2; _rx=2; _rv=2
    # 名单照文件写进配置；apply 返回 2（无适用项）只表示系统不用改，名单不能因此被清空
    if [ "$(_cnt "$_g")" -gt 0 ]; then
      conf_set GAME_PKGS "\"$(echo $_g)\""; load_conf
      apply_feature game >/dev/null 2>&1; _rg=$?
    else
      conf_set GAME_PKGS '""'
    fi
    if [ "$(_cnt "$_x")" -gt 0 ]; then
      conf_set DEBLOAT_PKGS "\"$(echo $_x)\""; load_conf
      apply_feature debloat >/dev/null 2>&1; _rx=$?
    else
      conf_set DEBLOAT_PKGS '""'
    fi
    if [ "$(_cnt "$_v")" -gt 0 ]; then
      conf_set SERVICES_PKGS "\"$(echo $_v)\""; load_conf
      apply_feature services >/dev/null 2>&1; _rv=$?
    else
      conf_set SERVICES_PKGS '""'
    fi
    conf_set MSG_WHITELIST "\"$(echo $_m)\""; load_conf
    if [ "${F_KEEPALIVE:-0}" = 1 ]; then for _p in $_m; do wl_grant_one "$_p"; done; fi
    ap_feat_note game "$_rg"; ap_feat_note debloat "$_rx"; ap_feat_note services "$_rv"
    AP_ACC=$_rg; ap_acc "$_rx"; ap_acc "$_rv"
    ap_flush listimport
    cache_refresh
    case "$AP_ACC" in
      1) oplog "名单：导入失败（游戏 $_rg / 组件 $_rx / 服务 $_rv），见 apply.result.log"; printf 'apply failed\n' >&2; exit 1;;
    esac
    oplog "名单：已导入 游戏 $(_cnt "$_g") 个 · 组件 $(_cnt "$_x") 个 · 服务 $(_cnt "$_v") 个 · 白名单 $(_cnt "$_m") 个"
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
      start)
        if daemon_start; then echo started; exit 0; fi
        _el=$(tail -n 1 "$BASE/daemon.stderr.log" 2>/dev/null | tr -d "\r" | cut -c1-100)
        echo "failed:后台服务没能起来${_el:+（${_el}）}"; exit 1;;
      stop) daemon_halt 15 1; exit 0;;
      restart)
        # 用户主动重启：旧实例卡住就强杀，daemon.lock 被后代攥着也要清掉，
        # 否则新实例会在入口直接 exit 0，表面"重启成功"其实没进程。
        daemon_halt 8 1 >/dev/null 2>&1
        daemon_lock_purge >/dev/null 2>&1
        if daemon_start; then oplog "守护进程：已重启"; echo started; exit 0; fi
        oplog "守护进程：重启失败（见 daemon.stderr.log）"
        _el=$(tail -n 1 "$BASE/daemon.stderr.log" 2>/dev/null | tr -d "\r" | cut -c1-100)
        echo "failed:后台服务没能起来${_el:+（${_el}）}"; exit 1;;
      status) if daemon_alive; then echo running; else echo stopped; fi;;
    esac;;
  watchdog)
    case "${1:-status}" in
      start)
        if watchdog_start; then echo started; exit 0; fi
        _el=$(tail -n 1 "$BASE/daemon.stderr.log" 2>/dev/null | tr -d "\r" | cut -c1-100)
        echo "failed:自动守护没能起来${_el:+（${_el}）}"; exit 1;;
      stop) watchdog_halt 1; exit 0;;
      restart)
        watchdog_halt 1 >/dev/null 2>&1
        if watchdog_start; then oplog "看门狗：已重启"; echo started; exit 0; fi
        oplog "看门狗：重启失败（见 daemon.stderr.log）"
        echo "failed:自动守护没能起来（见 daemon.stderr.log）"; exit 1;;
      status) if watchdog_alive; then echo running; else echo stopped; fi;;
    esac;;
  logtail) tail -n 40 "$LOG" 2>/dev/null;;
  oplogtail) tail -n 80 "$OPLOG" 2>/dev/null;;
  uninstallnow) sh "$MODDIR/scripts/uninstall_now.sh";;
  hotfix) sh "$MODDIR/scripts/hotfix.sh" "${2:-compat-2}";;
  unlive)
    # 先给当前阶段（面板据此标注：还原中 / 卸载中 / 已完成 / 已中止），再给逐行日志
    [ -s "$BASE/uninstall.phase" ] && cat "$BASE/uninstall.phase" 2>/dev/null
    tail -n 40 "$BASE/uninstall.live" 2>/dev/null;;
  notice) sh "$MODDIR/scripts/update.sh" notice 2>/dev/null || printf '{}';;
  logtags) logtag_scan "${1:-20}";;
  compat)
    # 本机自检：只读采集，报告写 /sdcard/alone_compat.txt
    sh "$MODDIR/scripts/compat.sh" "${1:-run}";;
  *) echo "unknown cmd"; exit 2;;
esac