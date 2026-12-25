#!/system/bin/sh
# Alone_panel - apply features (snapshot original values first, verify every critical write)
#
# 返回码约定（本文件统一；cli.sh / apply_enabled_all 只按它判定，
# 禁止把「写入命令返回 0」当成「已生效」）：
#   0  已写入且回读确认等于期望值
#   1  写入失败（写入命令返回非 0，或应写入的节点写入报错）
#   2  跳过：无适用项 / 包未安装 / 本机无该节点 / 功能本身无需写入，均未修改系统
#   3  已写入但回读未确认（读不到、读到不同值、命令无读取手段）——不是成功
#
# 结果落点（分离，互不覆盖）：
#   $BASE/apply.result.log   仅 src=cli 的逐项明细（TAB 5 列，200 行滚动）
#   $BASE/apply.daemon.log   仅 src=daemon 的漂移重放明细（同格式，200 行滚动，不进 UI 统计）
#   $BASE/apply.last         仅 cli 路径写的单行摘要（原子替换），供状态与面板读取
MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
. "$MODDIR/scripts/util.sh"
load_conf

AP_LOG=$BASE/apply.result.log
AP_DLOG=$BASE/apply.daemon.log
AP_LAST=$BASE/apply.last
AP_SRC=${AP_SRC:-cli}
# 明细落哪个文件由 src 决定；子进程（cpufreq.sh）也要继承，否则 daemon 侧会写进 cli 日志
export AP_SRC
AP_OK=0
AP_SKIP=0
AP_FAIL=0
AP_UNSURE=0
AP_ACC=2
AP_DETAIL=''
AP_FEATS=''
AP_LN=0
AP_PROPS_FILE=''
AP_PROPS_KEYS=''
AP_PROPS_OK=0
AP_EXCL=''

ap_result_reset(){ AP_OK=0; AP_SKIP=0; AP_FAIL=0; AP_UNSURE=0; AP_ACC=2; AP_DETAIL=''; AP_FEATS=''; AP_EXCL=''; }

# 逐项明细：cli 与 daemon 写不同文件
ap_line(){ # status feature key detail
  local f="$AP_LOG"
  [ "${AP_SRC:-cli}" = daemon ] && f="$AP_DLOG"
  mkdir -p "$BASE" 2>/dev/null
  printf '[%s]\t%s\t%s\t%s\t%s\n' "$(date '+%m-%d %H:%M:%S')" "$1" "$2" "$3" "$4" >> "$f" 2>/dev/null
  AP_LN=$((AP_LN + 1))
  # 每 50 行裁剪一次：不在每项上做 wc/tail，避免写路径被统计命令拖慢
  if [ "$AP_LN" -ge 50 ]; then
    AP_LN=0
    ap_roll "$f"
  fi
}
ap_roll(){ # file
  local n
  [ -f "$1" ] || return 0
  n=$(wc -l < "$1" 2>/dev/null | tr -d ' ')
  case "$n" in ''|*[!0-9]*) n=0;; esac
  [ "$n" -gt 200 ] || return 0
  tail -n 200 "$1" > "$1.tmp" 2>/dev/null && mv "$1.tmp" "$1" 2>/dev/null
  return 0
}

# 已排除项计数（供单行摘要与 JSON 用）：AP_EXCL 是空格分隔的功能名
ap_excl_n(){
  local _n=0 _x
  for _x in ${AP_EXCL:-}; do _n=$((_n + 1)); done
  printf '%s' "$_n"
}

# 单行摘要：只有 cli 写；daemon 重放不进来（否则会被 30s 轮询挤掉证据）
ap_flush(){ # op
  local op="${1:-apply}" fj='' it now
  [ "${AP_SRC:-cli}" = cli ] || return 0
  mkdir -p "$BASE" 2>/dev/null
  now=$(date '+%Y-%m-%d %H:%M:%S')
  {
    printf 'at=%s\n' "$now"
    printf 'op=%s\n' "$op"
    printf 'ok=%s\n' "$AP_OK"
    printf 'skip=%s\n' "$AP_SKIP"
    printf 'unsure=%s\n' "$AP_UNSURE"
    printf 'fail=%s\n' "$AP_FAIL"
    printf 'excluded=%s\n' "${AP_EXCL:-}"
    printf 'verdict=%s\n' "$AP_ACC"
    printf 'feats=%s\n' "${AP_FEATS# }"
    printf 'runid=%s\n' "${OP_RUNID:-}"
  } > "$AP_LAST.tmp.$$" 2>/dev/null && mv "$AP_LAST.tmp.$$" "$AP_LAST" 2>/dev/null
  # 供状态接口直接读取的单行 JSON（避免 status 侧反复解析，fork 预算留给其它字段）
  for it in ${AP_FEATS# }; do
    case "$it" in
      *=*) case "${it#*=}" in ''|*[!0-9]*) ;; *) fj="$fj${fj:+,}\"${it%%=*}\":${it#*=}";; esac;;
    esac
  done
  printf '{"at":"%s","op":"%s","ok":%s,"skip":%s,"unsure":%s,"fail":%s,"excluded":%s,"verdict":%s,"runid":"%s","features":{%s}}\n' \
    "$(json_escape "$now")" "$(json_escape "$op")" "$AP_OK" "$AP_SKIP" "$AP_UNSURE" "$AP_FAIL" \
    "$(ap_excl_n)" "${AP_ACC:-0}" "$(json_escape "${OP_RUNID:-}")" "$fj" \
    > "$AP_LAST.json.tmp.$$" 2>/dev/null && mv "$AP_LAST.json.tmp.$$" "$AP_LAST.json" 2>/dev/null
  ap_roll "$AP_LOG"
  ap_props_clean
  return 0
}
ap_feat_note(){ # feature code
  case " $AP_FEATS " in
    *" $1="*) ;;
    *) AP_FEATS="$AP_FEATS $1=$2";;
  esac
}

# 四态累积：1 最重，其次 3，再次 0，全部 2 才是 2
# 初值 2 表示「尚无写入」：只有真正成功过一次才可能收敛为 0。
ap_acc(){ # code
  local a="$AP_ACC" b="$1"
  if [ "$a" = 1 ] || [ "$b" = 1 ]; then AP_ACC=1; return 0; fi
  if [ "$a" = 3 ] || [ "$b" = 3 ]; then AP_ACC=3; return 0; fi
  if [ "$a" = 0 ] || [ "$b" = 0 ]; then AP_ACC=0; return 0; fi
  AP_ACC=2
  return 0
}

# ---- prop 批量读取（一次 getprop 全量 dump 取多个 key，供快照用）----
ap_props_load(){ # key...
  local k need=0 out
  [ -n "$AP_PROPS_FILE" ] || AP_PROPS_FILE="$BASE/.apply.props.$$"
  for k in "$@"; do
    case " ${AP_PROPS_KEYS:-} " in
      *" $k "*) ;;
      *) AP_PROPS_KEYS="$AP_PROPS_KEYS $k"; need=1;;
    esac
  done
  [ "$need" = 1 ] || { [ -s "$AP_PROPS_FILE" ] && return 0; }
  # prop_read_batch 返回 0 = dump 成功（结果可以为空：这些键当前都不存在）；
  # 空结果不能当「读取失败」，否则「本来没有的属性」会被记成 e:，还原时写回垃圾值。
  out=$(prop_read_batch $AP_PROPS_KEYS); local _rc=$?
  if [ "$_rc" -eq 0 ]; then
    printf '%s\n' "$out" > "$AP_PROPS_FILE" 2>/dev/null
    AP_PROPS_OK=1
  else
    : > "$AP_PROPS_FILE" 2>/dev/null
    AP_PROPS_OK=0
  fi
  return 0
}
ap_prop_state(){ # key -> v:<value> | e:（批量表里查；键确实不存在时给 v: 空值）
  local k v
  [ "${AP_PROPS_OK:-0}" = 1 ] || { printf 'e:'; return 0; }
  [ -f "$AP_PROPS_FILE" ] || { printf 'e:'; return 0; }
  while IFS="$TAB" read -r k v; do
    [ "$k" = "$1" ] && { printf 'v:%s' "$v"; return 0; }
  done < "$AP_PROPS_FILE"
  printf 'v:'
}
ap_props_clean(){ [ -n "$AP_PROPS_FILE" ] && rm -f "$AP_PROPS_FILE" 2>/dev/null; AP_PROPS_FILE=''; AP_PROPS_KEYS=''; AP_PROPS_OK=0; }

# ---- 回读（只读；与 restore.sh 同一协议 v:/n:/e:）----
ap_read_state(){ # kind key -> v:<值> | n: | e:
  local ns out
  case "$1" in
    setting_sys|setting_sec)
      ns=system; [ "$1" = setting_sec ] && ns=secure
      if out=$(sget "$ns" "$2"); then
        case "$out" in ''|null) printf 'v:';; *) printf 'v:%s' "$out";; esac
      else
        printf 'e:'
      fi ;;
    prop) prop_read_state "$2" ;;
    pm) pm_read_state "$2" ;;
    appops) appops_read_state "${2%/*}" "${2#*/}" ;;
    wl) wl_read_state "$2" ;;
    bucket) bucket_read_state "$2" ;;
    displaymode)
      out=$(display_mode_state)
      case "$out" in v:null|v:) printf 'v:';; *) printf '%s' "$out";; esac ;;
    matchpref) matchpref_state ;;
    logd) logd_state ;;
    sysfs|shares|idle|uclamp|sysfscap)
      [ -e "$2" ] || { printf 'n:'; return 0; }
      out=$(cat "$2" 2>/dev/null) || { printf 'e:'; return 0; }
      printf 'v:%s' "$(printf '%s' "$out" | tr -d ' \t\r\n')" ;;
    *) printf 'n:' ;;
  esac
}

# 期望值归一：写入语义下 null 与空串是同一件事
ap_expect(){ # kind value
  case "$1" in
    displaymode) case "$2" in ''|null) printf '';; *) printf '%s' "$2";; esac ;;
    setting_sys|setting_sec) case "$2" in null) printf '';; *) printf '%s' "$2";; esac ;;
    *) printf '%s' "$2" ;;
  esac
}

# ---- 回读判定：0 已确认 / 3 未确认 ----
ap_verify(){ # kind key expected
  local k="$1" key="$2" v="$3" st cur exp
  st=$(ap_read_state "$k" "$key")
  case "$st" in
    n:*) AP_DETAIL="已写入，但本机无读取手段确认"; return 3;;
    e:*) AP_DETAIL="已写入，但回读动作失败（命令错误/无法解析），无法确认"; return 3;;
  esac
  cur=${st#v:}
  exp=$(ap_expect "$k" "$v")
  if [ "$k" = shares ] || [ "$k" = idle ] || [ "$k" = uclamp ]; then
    # cgroup 回读会做格式化（uclamp 写 50 读 50.00）：按数值判等
    if num_eq "$cur" "$exp"; then
      AP_DETAIL="已写入并回读确认=$cur"
      return 0
    fi
    AP_DETAIL="已写入但回读为「$cur」，期望「$exp」"
    return 3
  fi
  if [ "$k" = sysfscap ]; then
    # apply 方向是严格等值：我设的 cap 必须被系统接受。
    # 值不等说明温控/驱动另行钳制，属未确认而不是失败；与 restore 侧的交还口径互不影响。
    if [ "$cur" = "$exp" ]; then
      AP_DETAIL="已写入并回读确认=$cur"
      return 0
    fi
    AP_DETAIL="已写入 $exp，当前 $cur（温控/驱动另行钳制）"
    return 3
  fi
  if [ "$cur" = "$exp" ]; then
    AP_DETAIL="已写入并回读确认=$cur"
    return 0
  fi
  AP_DETAIL="已写入但回读为「$cur」，期望「$exp」"
  return 3
}

# 重写一次（只用于「已写入但回读不一致」的瞬时场景）
ap_rewrite(){ # kind key expected
  local k="$1" key="$2" v="$3" p op w h r
  case "$k" in
    setting_sys|setting_sec)
      local ns=system; [ "$k" = setting_sec ] && ns=secure
      if [ -z "$v" ]; then settings delete "$ns" "$key" >/dev/null 2>&1; else settings put "$ns" "$key" "$v" >/dev/null 2>&1; fi ;;
    prop)
      if [ -z "$v" ]; then prop_delete "$key"
      else case "$key" in persist.*) setprop "$key" "$v" >/dev/null 2>&1;; *) $RP "$key" "$v" >/dev/null 2>&1;; esac; fi ;;
    sysfs|shares|idle|uclamp|sysfscap) echo "$v" > "$key" 2>/dev/null ;;
    pm) if [ "$v" = 1 ]; then pm enable "$key" >/dev/null 2>&1; else pm disable-user --user 0 "$key" >/dev/null 2>&1; fi ;;
    appops) p=${key%/*}; op=${key#*/}; cmd appops set "$p" "$op" "$v" >/dev/null 2>&1 ;;
    wl) if [ "$v" = 1 ]; then cmd deviceidle whitelist +"$key" >/dev/null 2>&1; else cmd deviceidle whitelist -"$key" >/dev/null 2>&1; fi ;;
    bucket) am set-standby-bucket "$key" "$v" >/dev/null 2>&1 ;;
    displaymode)
      if [ -z "$v" ]; then cmd display clear-user-preferred-display-mode >/dev/null 2>&1
      else w=${v%x*}; h=${v#*x}; h=${h%@*}; r=${v#*@}; r=${r%.*}; cmd display set-user-preferred-display-mode "$w" "$h" "$r" >/dev/null 2>&1; fi ;;
    matchpref) cmd display set-match-content-frame-rate-pref "$v" >/dev/null 2>&1 ;;
    logd) logcat -G "$v" >/dev/null 2>&1 ;;
    *) return 2 ;;
  esac
}

# ---- 写一项 + 回读判定：0/1/2/3，并累计计数 ----
ap_item(){ # feature kind key expected write_rc [detail]
  local f="$1" k="$2" key="$3" exp="$4" wrc="$5" det="${6:-}" d1
  AP_DETAIL=''
  case "$wrc" in
    2) AP_DETAIL="${det:-无适用项，未修改系统}"
       ap_line skip "$f" "$key" "$AP_DETAIL"; AP_SKIP=$((AP_SKIP + 1)); ap_acc 2; return 2;;
    1) AP_DETAIL="${det:-写入命令返回失败}"
       ap_line fail "$f" "$key" "$AP_DETAIL"; AP_FAIL=$((AP_FAIL + 1)); ap_acc 1; return 1;;
  esac
  case "$k" in sysfs|shares|idle|uclamp|sysfscap) sleep 0.2;; esac
  if ap_verify "$k" "$key" "$exp"; then
    ap_line ok "$f" "$key" "$AP_DETAIL"; AP_OK=$((AP_OK + 1)); ap_acc 0; return 0
  fi
  d1="$AP_DETAIL"
  if ap_rewrite "$k" "$key" "$exp"; then
    case "$k" in sysfs|shares|idle|uclamp|sysfscap) sleep 0.2;; esac
    if ap_verify "$k" "$key" "$exp"; then
      ap_line ok "$f" "$key" "$AP_DETAIL"; AP_OK=$((AP_OK + 1)); ap_acc 0; return 0
    fi
    d1="$AP_DETAIL"
  fi
  AP_DETAIL="$d1"
  ap_line unsure "$f" "$key" "$AP_DETAIL"
  AP_UNSURE=$((AP_UNSURE + 1))
  ap_acc 3
  return 3
}

apply_sf(){
  local res w h pr mn pl ur mr tl pref snapv cur gm rate peak
  AP_ACC=2
  res=$(sf_res); res=${res:-1080x2400}; w=${res%x*}; h=${res#*x}
  # 设备最高刷新率（游戏内用，动态不写死 120）；SF_RATE=auto → 日常峰值用最高，
  # 否则用用户选定的档位（60/90/120/144……且必须是设备支持的档）。
  gm=$(sf_game_max)
  rate=${SF_RATE:-auto}
  if [ "$rate" != auto ]; then
    case " $(sf_rates) " in *" $rate "*) ;; *) rate=auto;; esac
  fi
  if [ "$rate" = auto ]; then peak=$gm; else peak=$rate; fi
  pr=$(sget system peak_refresh_rate)
  mn=$(sget system min_refresh_rate)
  pl=$(sget system plugin_refresh_rate)
  ur=$(sget secure user_refresh_rate)
  mr=$(sget secure miui_refresh_rate)
  tl=$(sget system thermal_limit_refresh_rate)
  pref=$(pref_norm)
  snap_add sf setting_sys peak_refresh_rate "$pr"
  snap_add sf setting_sys min_refresh_rate "$mn"
  snap_add sf setting_sys plugin_refresh_rate "$pl"
  snap_add sf setting_sec user_refresh_rate "$ur"
  snap_add sf setting_sec miui_refresh_rate "$mr"
  snap_add sf displaymode pref "$pref"
  snap_add sf setting_sys thermal_limit_refresh_rate "$tl"
  if [ "$(in_game)" = 1 ]; then
    # 游戏内只写 MIUI 的「场景 fps 通道」plugin_refresh_rate=<设备最高刷新率>，
    # 实测 sgamece 不闪退、不 relaunch。绝不写 min_refresh_rate，也不调
    # set-user-preferred-display-mode：那会触发显示模式/密度切换 → Activity
    # relaunch → Unity 的 onDestroy killProcess 闪退。
    settings put system plugin_refresh_rate "$gm" >/dev/null 2>&1
    ap_item sf setting_sys plugin_refresh_rate "$gm" $?
    ap_acc $?
    # MIUI 温控会写 thermal_limit_refresh_rate=60（约 8 分钟后），把刷新率死死压到 60，
    # plugin_refresh_rate 压不过它 → 游戏内清掉，退出后还原（见下）
    tl=$(sget system thermal_limit_refresh_rate)
    if [ "$tl" != "0" ] && [ -n "$tl" ]; then
      settings put system thermal_limit_refresh_rate 0 >/dev/null 2>&1
      ap_item sf setting_sys thermal_limit_refresh_rate 0 $?
      ap_acc $?
      log "apply sf: GAME cleared thermal_limit_refresh_rate (was $tl)"
    fi
    log "apply sf: GAME scene-fps $gm (plugin_refresh_rate=$gm)"
    return "$AP_ACC"
  fi
  settings put system peak_refresh_rate "$peak" >/dev/null 2>&1
  ap_item sf setting_sys peak_refresh_rate "$peak" $?
  ap_acc $?
  settings put system plugin_refresh_rate -1 >/dev/null 2>&1
  ap_item sf setting_sys plugin_refresh_rate -1 $?
  ap_acc $?
  settings put secure user_refresh_rate "$peak" >/dev/null 2>&1
  ap_item sf setting_sec user_refresh_rate "$peak" $?
  ap_acc $?
  settings put secure miui_refresh_rate "$peak" >/dev/null 2>&1
  ap_item sf setting_sec miui_refresh_rate "$peak" $?
  ap_acc $?
  settings delete system min_refresh_rate >/dev/null 2>&1
  ap_item sf setting_sys min_refresh_rate null $?
  ap_acc $?
  # 退出游戏后把温控刷新率限制还原成原值（出厂为 0；若 MIUI 温控自己设了就保持它的值）
  snapv=$(grep -F "$(printf 'sf\tsetting_sys\tthermal_limit_refresh_rate\t')" "$SNAP/sf.kv" 2>/dev/null | head -1 | cut -f4)
  if [ -n "$snapv" ]; then
    cur=$(sget system thermal_limit_refresh_rate)
    if [ "$cur" != "$snapv" ] && [ "$cur" = "0" ]; then
      settings put system thermal_limit_refresh_rate "$snapv" >/dev/null 2>&1
      ap_item sf setting_sys thermal_limit_refresh_rate "$snapv" $?
      ap_acc $?
      log "apply sf: restored thermal_limit_refresh_rate -> $snapv"
    fi
  fi
  if [ -n "$pref" ]; then
    cmd display clear-user-preferred-display-mode >/dev/null 2>&1
    ap_item sf displaymode pref null $?
    ap_acc $?
  fi
  log "apply sf: base rate=$rate (peak=$peak, game_max=$gm, idle downclock allowed)"
  return "$AP_ACC"
}

SMART_PROPS='ro.surface_flinger.use_content_detection_for_refresh_rate vendor.display.enable_idle_content_fps_hint vendor.display.enable_optimal_refresh_rate vendor.display.enable_dpps_dynamic_fps ro.vendor.fps.switch.default persist.vendor.disable_idle_fps persist.sys.smartpower.displaycamerafpsenable ro.vendor.display.video_or_camera_fps.support ro.vendor.mi_sf.enable_tp_idle_automode ro.vendor.mi_sf.enable_automode_for_maxfps_setting ro.vendor.mi_sf.support_automode_for_normalfps vendor.display.enable_hal_self_refresh'

apply_smart(){
  local p v
  AP_ACC=2
  # 12 个 prop 一次 dump 取原值（替代 12 次单键 getprop）
  ap_props_load $SMART_PROPS
  snap_add smart setting_sys is_smart_fps "$(sget system is_smart_fps)"
  snap_add smart matchpref pref "$(match_pref)"
  for p in $SMART_PROPS; do
    v=$(ap_prop_state "$p")
    snap_add smart prop "$p" "${v#v:}"
  done
  settings put system is_smart_fps 0 >/dev/null 2>&1
  ap_item smart setting_sys is_smart_fps 0 $?
  ap_acc $?
  cmd display set-match-content-frame-rate-pref 0 >/dev/null 2>&1
  ap_item smart matchpref pref 0 $?
  ap_acc $?
  $RP ro.surface_flinger.use_content_detection_for_refresh_rate false >/dev/null 2>&1
  ap_item smart prop ro.surface_flinger.use_content_detection_for_refresh_rate false $?
  ap_acc $?
  $RP vendor.display.enable_idle_content_fps_hint 0 >/dev/null 2>&1
  ap_item smart prop vendor.display.enable_idle_content_fps_hint 0 $?
  ap_acc $?
  $RP vendor.display.enable_optimal_refresh_rate 0 >/dev/null 2>&1
  ap_item smart prop vendor.display.enable_optimal_refresh_rate 0 $?
  ap_acc $?
  $RP vendor.display.enable_dpps_dynamic_fps 0 >/dev/null 2>&1
  ap_item smart prop vendor.display.enable_dpps_dynamic_fps 0 $?
  ap_acc $?
  $RP ro.vendor.fps.switch.default false >/dev/null 2>&1
  ap_item smart prop ro.vendor.fps.switch.default false $?
  ap_acc $?
  setprop persist.vendor.disable_idle_fps false >/dev/null 2>&1
  ap_item smart prop persist.vendor.disable_idle_fps false $?
  ap_acc $?
  setprop persist.sys.smartpower.displaycamerafpsenable false >/dev/null 2>&1
  ap_item smart prop persist.sys.smartpower.displaycamerafpsenable false $?
  ap_acc $?
  # 游戏场景误判总闸（视频/相机场景降帧会把游戏压到60Hz）
  $RP ro.vendor.display.video_or_camera_fps.support false >/dev/null 2>&1
  ap_item smart prop ro.vendor.display.video_or_camera_fps.support false $?
  ap_acc $?
  # 保留日常 idle/触摸降帧与 HAL 自刷新（省电降温）；此前实验性关闭，现恢复出厂默认
  $RP ro.vendor.mi_sf.enable_tp_idle_automode true >/dev/null 2>&1
  ap_item smart prop ro.vendor.mi_sf.enable_tp_idle_automode true $?
  ap_acc $?
  $RP ro.vendor.mi_sf.enable_automode_for_maxfps_setting true >/dev/null 2>&1
  ap_item smart prop ro.vendor.mi_sf.enable_automode_for_maxfps_setting true $?
  ap_acc $?
  $RP ro.vendor.mi_sf.support_automode_for_normalfps true >/dev/null 2>&1
  ap_item smart prop ro.vendor.mi_sf.support_automode_for_normalfps true $?
  ap_acc $?
  $RP vendor.display.enable_hal_self_refresh 1 >/dev/null 2>&1
  ap_item smart prop vendor.display.enable_hal_self_refresh 1 $?
  ap_acc $?
  log "apply smart: content-match off, game-scene gate off, idle downclock RESTORED"
  return "$AP_ACC"
}

# 精简类禁用（debloat / services）：
#   · 先按行把「打开精简前的原状态」写进 $SNAP/<feature>.kv 并回读确认，才允许 disable-user；
#     pm 禁用是不可撤销的外部状态，没有快照就没有还原依据，所以快照失败一律不改系统（fail-closed）。
#   · 首写胜出：已存在该包快照行时不覆盖，二次开启不会把「原本已禁用」洗成「原本启用」。
#   · 包未安装 / 不在 package 列表：不写快照，记 2（未修改系统）。
apply_disable_list(){ # feature pkg...
  local f="$1" p st v
  shift
  AP_ACC=2
  for p in "$@"; do
    [ -n "$p" ] || continue
    st=$(pm_read_state "$p")
    case "$st" in
      v:absent)
        ap_item "$f" pm "$p" 0 2 "包未安装，未修改系统（不写快照）"
        ap_acc $?
        log "$f: skip missing $p"
        continue;;
      v:1|v:0)
        v=${st#v:};;
      *)
        ap_item "$f" pm "$p" 0 1 "包状态读取失败，未禁用（无快照无法撤销）"
        ap_acc $?
        log "$f: state unreadable, skip disable $p"
        continue;;
    esac
    if ! snap_has_pkg "$f" "$p"; then
      snap_add "$f" pm "$p" "$v"
      if ! snap_has_pkg "$f" "$p"; then
        ap_item "$f" pm "$p" 0 1 "快照写入失败，未禁用（无快照无法撤销）"
        ap_acc $?
        log "$f: snapshot write failed, skip disable $p"
        continue
      fi
    fi
    pm disable-user --user 0 "$p" >/dev/null 2>&1
    ap_item "$f" pm "$p" 0 $?
    ap_acc $?
    am force-stop "$p" >/dev/null 2>&1
    log "$f: disabled $p (snapshot kept)"
  done
  return "$AP_ACC"
}
apply_debloat(){ apply_disable_list debloat $DEBLOAT_PKGS; }
apply_services(){ apply_disable_list services $SERVICES_PKGS; }

apply_walt(){
  local c d
  AP_ACC=2
  for c in 0 6; do
    d=/sys/devices/system/cpu/cpufreq/policy$c/walt
    if [ ! -d "$d" ]; then
      ap_item walt sysfs "$d/up_rate_limit_us" "$WALT_UP" 2 "本机无 walt 节点，未修改系统"
      ap_acc $?
      continue
    fi
    snap_add walt sysfs "$d/up_rate_limit_us" "$(cat "$d/up_rate_limit_us" 2>/dev/null)"
    snap_add walt sysfs "$d/down_rate_limit_us" "$(cat "$d/down_rate_limit_us" 2>/dev/null)"
    echo "$WALT_UP" > "$d/up_rate_limit_us" 2>/dev/null
    ap_item walt sysfs "$d/up_rate_limit_us" "$WALT_UP" $?
    ap_acc $?
    echo "$WALT_DOWN" > "$d/down_rate_limit_us" 2>/dev/null
    ap_item walt sysfs "$d/down_rate_limit_us" "$WALT_DOWN" $?
    ap_acc $?
  done
  log "apply walt: up=${WALT_UP}us down=${WALT_DOWN}us (policy0+policy6)"
  return "$AP_ACC"
}

# 消息白名单：只对用户勾选的应用放宽后台限制；取消勾选立即恢复系统默认
wl_grant_one(){
  local p="$1" b
  [ -n "$p" ] || return 0
  pkg_installed "$p" || return 0
  snap_add keep wl "$p" "$(wl_has "$p")"
  snap_add keep bucket "$p" "$(bucket_of "$p")"
  snap_add keep appops "$p/RUN_IN_BACKGROUND" "$(appops_mode "$p" RUN_IN_BACKGROUND)"
  snap_add keep appops "$p/RUN_ANY_IN_BACKGROUND" "$(appops_mode "$p" RUN_ANY_IN_BACKGROUND)"
  snap_add keep appops "$p/AUTO_REVOKE_PERMISSIONS_IF_UNUSED" "$(appops_mode "$p" AUTO_REVOKE_PERMISSIONS_IF_UNUSED)"
  cmd deviceidle whitelist +"$p" >/dev/null 2>&1
  ap_item keep wl "$p" 1 $?
  ap_acc $?
  cmd appops set "$p" RUN_IN_BACKGROUND allow >/dev/null 2>&1
  ap_item keep appops "$p/RUN_IN_BACKGROUND" allow $?
  ap_acc $?
  cmd appops set "$p" RUN_ANY_IN_BACKGROUND allow >/dev/null 2>&1
  ap_item keep appops "$p/RUN_ANY_IN_BACKGROUND" allow $?
  ap_acc $?
  cmd appops set "$p" AUTO_REVOKE_PERMISSIONS_IF_UNUSED ignore >/dev/null 2>&1
  ap_item keep appops "$p/AUTO_REVOKE_PERMISSIONS_IF_UNUSED" ignore $?
  ap_acc $?
  b=$(bucket_of "$p")
  case "$b" in ''|*[!0-9]*) ;; *) [ "$b" -gt 20 ] && { am set-standby-bucket "$p" active >/dev/null 2>&1; ap_item keep bucket "$p" 5 $?; ap_acc $?; };; esac
  return "$AP_ACC"
}
wl_revoke_pkg(){
  local p="$1" b
  [ -n "$p" ] || return 0
  cmd deviceidle whitelist -"$p" >/dev/null 2>&1
  ap_item keep wl "$p" 0 $?
  ap_acc $?
  cmd appops set "$p" RUN_IN_BACKGROUND default >/dev/null 2>&1
  ap_item keep appops "$p/RUN_IN_BACKGROUND" default $?
  ap_acc $?
  cmd appops set "$p" RUN_ANY_IN_BACKGROUND default >/dev/null 2>&1
  ap_item keep appops "$p/RUN_ANY_IN_BACKGROUND" default $?
  ap_acc $?
  cmd appops set "$p" AUTO_REVOKE_PERMISSIONS_IF_UNUSED default >/dev/null 2>&1
  ap_item keep appops "$p/AUTO_REVOKE_PERMISSIONS_IF_UNUSED" default $?
  ap_acc $?
  # 系统默认 standby bucket 交还系统管理（active 作为初始档）
  b=$(bucket_of "$p")
  case "$b" in
    ''|*[!0-9]*) ;;
    *) am set-standby-bucket "$p" active >/dev/null 2>&1;;
  esac
  snap_del_pkg keep "$p"
  log "wl revoke: $p (ops default, doze off, bucket reset)"
  return "$AP_ACC"
}

apply_keep(){
  local p
  AP_ACC=2
  for p in $MSG_WHITELIST; do wl_grant_one "$p"; done
  if [ -z "$MSG_WHITELIST" ]; then
    ap_item keep wl "" 1 2 "没有勾选任何应用，未修改系统"
    ap_acc $?
  fi
  log "apply msgwl: $(echo $MSG_WHITELIST | wc -w) pkgs"
  return "$AP_ACC"
}

# 游戏进入后台后的临时保护（固定 10 分钟，最多保留最近一个游戏）
GAME_TEMP_PKG=$BASE/game_temp.pkg
GAME_TEMP_UNTIL=$BASE/game_temp.until
game_temp_release(){
  local p
  p=$(cat "$GAME_TEMP_PKG" 2>/dev/null)
  [ -n "$p" ] || { rm -f "$GAME_TEMP_PKG" "$GAME_TEMP_UNTIL"; return 0; }
  # 仅撤销临时保护记录；若该包同时是消息白名单则不动
  if ! list_has "$MSG_WHITELIST" "$p"; then wl_revoke_pkg "$p"; fi
  rm -f "$GAME_TEMP_PKG" "$GAME_TEMP_UNTIL"
  log "game temp released: $p"
}
# 当前前台包若正好是受管游戏则输出包名，否则输出空：开关打开时只保护「此刻真的在跑的游戏」，
# 不拿列表里第一个包顶替（那会去保护一个没在玩的游戏）
game_temp_fg_game(){
  local fgp
  fgp=$(dumpsys -t 2 window 2>/dev/null | grep -m1 mCurrentFocus | sed -n 's/.* u0 \([^\/ ]*\)\/.*/\1/p')
  [ -n "$fgp" ] || return 0
  list_has "$GAME_PKGS" "$fgp" && printf '%s\n' "$fgp"
  return 0
}
game_temp_start(){
  local p="$1" old until m
  # 返回码：0=已建立临时保护；2=未启动（开关关闭 / 无包可保护 / 已在白名单 / 未安装）；1=状态文件写入失败
  [ "$GAME_TEMP_ON" = 1 ] || return 2
  [ -n "$p" ] || return 2
  list_has "$MSG_WHITELIST" "$p" && return 2
  pkg_installed "$p" || return 2
  old=$(cat "$GAME_TEMP_PKG" 2>/dev/null)
  if [ -n "$old" ]; then
    [ "$old" = "$p" ] && return 0
    game_temp_release
  fi
  m=$GAME_TEMP_MIN
  case "$m" in ''|*[!0-9]*) m=10;; esac
  wl_grant_one "$p"
  printf '%s\n' "$p" > "$GAME_TEMP_PKG.tmp" 2>/dev/null || { rm -f "$GAME_TEMP_PKG.tmp"; return 1; }
  mv "$GAME_TEMP_PKG.tmp" "$GAME_TEMP_PKG" 2>/dev/null || { rm -f "$GAME_TEMP_PKG.tmp"; return 1; }
  until=$(( $(date +%s) + m * 60 ))
  printf '%s\n' "$until" > "$GAME_TEMP_UNTIL.tmp" 2>/dev/null || { rm -f "$GAME_TEMP_PKG" "$GAME_TEMP_UNTIL.tmp"; return 1; }
  mv "$GAME_TEMP_UNTIL.tmp" "$GAME_TEMP_UNTIL" 2>/dev/null || { rm -f "$GAME_TEMP_PKG" "$GAME_TEMP_UNTIL.tmp"; return 1; }
  [ "$(cat "$GAME_TEMP_PKG" 2>/dev/null)" = "$p" ] || { rm -f "$GAME_TEMP_PKG" "$GAME_TEMP_UNTIL"; return 1; }
  [ "$(cat "$GAME_TEMP_UNTIL" 2>/dev/null)" = "$until" ] || { rm -f "$GAME_TEMP_PKG" "$GAME_TEMP_UNTIL"; return 1; }
  log "game temp protect: $p ${m}min"
  return 0
}
game_temp_tick(){
  local p until now
  [ -f "$GAME_TEMP_PKG" ] || [ -f "$GAME_TEMP_UNTIL" ] || return 0
  until=$(cat "$GAME_TEMP_UNTIL" 2>/dev/null)
  case "$until" in ''|*[!0-9]*) until=0;; esac
  now=$(date +%s)
  if [ "$now" -ge "$until" ]; then
    p=$(cat "$GAME_TEMP_PKG" 2>/dev/null)
    game_temp_release
    log "game temp expired: $p"
  fi
}

# dex2oat 组定位：cpu 控制器在不同 ROM 上挂在不同目录（本机 HyperOS 挂在 /dev/cpuctl）
# cpu.idle=1 时内核把这个组的权重钉成 WEIGHT_IDLEPRIO=3：
# 实测 `echo 256 > cpu.shares` 报 "write error: Invalid argument"(EINVAL)，回读恒为 3。
# 所以 idle 打开期间 shares 不作为独立项写入，只回读确认内核已接管权重。
dex_eff_shares(){ [ "$DEX_IDLE" = 1 ] && printf '3' || printf '%s' "$DEX_SHARES"; }

# 纯回读判定（不写入）：0 已确认 / 3 未确认，并计入计数
ap_check(){ # feature kind key expected
  local f="$1" k="$2" key="$3" exp="$4"
  AP_DETAIL=''
  case "$k" in shares|idle|uclamp|sysfs|sysfscap) sleep 0.2;; esac
  if ap_verify "$k" "$key" "$exp"; then
    ap_line ok "$f" "$key" "$AP_DETAIL"; AP_OK=$((AP_OK + 1)); ap_acc 0; return 0
  fi
  ap_line unsure "$f" "$key" "$AP_DETAIL"; AP_UNSURE=$((AP_UNSURE + 1)); ap_acc 3; return 3
}

apply_dex(){
  local d
  AP_ACC=2
  d=$(dex_dir) || d=''
  if [ -z "$d" ]; then
    ap_item dex shares /dev/cpuctl/dex2oat/cpu.shares "$DEX_SHARES" 2 "本机无 dex2oat 节点，未修改系统"
    ap_acc $?
    log "apply dex: group missing"
    return "$AP_ACC"
  fi
  # 快照顺序即写入顺序：idle 必须在 shares 之前，否则 idle=1 会让 shares 写入 EINVAL
  snap_add dex idle "$d/cpu.idle" "$(cat "$d/cpu.idle" 2>/dev/null)"
  snap_add dex shares "$d/cpu.shares" "$(cat "$d/cpu.shares" 2>/dev/null)"
  snap_add dex uclamp "$d/cpu.uclamp.max" "$(cat "$d/cpu.uclamp.max" 2>/dev/null)"
  echo "$DEX_IDLE" > "$d/cpu.idle" 2>/dev/null
  ap_item dex idle "$d/cpu.idle" "$DEX_IDLE" $?
  ap_acc $?
  if [ "$DEX_IDLE" = 1 ]; then
    ap_check dex shares "$d/cpu.shares" 3
    ap_acc $?
  else
    echo "$DEX_SHARES" > "$d/cpu.shares" 2>/dev/null
    ap_item dex shares "$d/cpu.shares" "$DEX_SHARES" $?
    ap_acc $?
  fi
  echo "$DEX_UCLAMP" > "$d/cpu.uclamp.max" 2>/dev/null
  ap_item dex uclamp "$d/cpu.uclamp.max" "$DEX_UCLAMP" $?
  ap_acc $?
  log "apply dex: dir=$d idle=$DEX_IDLE shares=$(cat "$d/cpu.shares" 2>/dev/null) uclamp=$DEX_UCLAMP"
  return "$AP_ACC"
}

apply_logs(){
  local t v keys
  AP_ACC=2
  keys=''
  for t in $LOG_TAGS; do keys="$keys persist.log.tag.$t"; done
  [ -n "$keys" ] && ap_props_load $keys
  for t in $LOG_TAGS; do
    v=$(ap_prop_state "persist.log.tag.$t")
    snap_add logs prop "persist.log.tag.$t" "${v#v:}"
  done
  snap_add logs logd size "$(logd_cur)"
  snap_add logs prop persist.logd.size "$(getprop persist.logd.size)"
  for t in $LOG_TAGS; do
    setprop "persist.log.tag.$t" S >/dev/null 2>&1
    ap_item logs prop "persist.log.tag.$t" S $?
    ap_acc $?
  done
  # 属性写入成功 ≠ 已静默：原生 tag 用 __android_log_write 直接进 logd，不经过 isLoggable，
  # 属性拦不住它们。落一个下发时刻，状态侧据此与 logd 实际输出对账，给「真实静默数」。
  rm -f "$BASE/logs.live.tags" 2>/dev/null
  # 探针时刻用亚秒精度：整数秒会把「同一秒内、下发前」的日志误判成下发后仍在输出
  date +%s.%N > "$BASE/logs.probe.at.tmp" 2>/dev/null && mv "$BASE/logs.probe.at.tmp" "$BASE/logs.probe.at" 2>/dev/null
  logcat -G "$LOGD_SIZE" >/dev/null 2>&1
  ap_item logs logd size "$LOGD_SIZE" $?
  ap_acc $?
  setprop persist.logd.size "$LOGD_SIZE" >/dev/null 2>&1
  ap_item logs prop persist.logd.size "$LOGD_SIZE" $?
  ap_acc $?
  log "apply logs: $(echo $LOG_TAGS | wc -w) tags silenced, logd=$LOGD_SIZE"
  return "$AP_ACC"
}

cool_cap_one(){ # policy dir, cap值, 名称
  local d="$1" cap="$2" name="$3" cur
  if [ ! -d "$d" ]; then
    ap_item cool sysfscap "$d/scaling_max_freq" "$cap" 2 "本机无该节点，未修改系统"
    ap_acc $?
    return 0
  fi
  snap_add cool sysfsmax "$d/scaling_max_freq" "$(cat "$d/scaling_max_freq" 2>/dev/null)"
  cur=$(cat "$d/scaling_max_freq" 2>/dev/null)
  case "$cur" in
    ''|*[!0-9]*)
      ap_item cool sysfscap "$d/scaling_max_freq" "$cap" 2 "读不到当前上限，未修改系统"
      ap_acc $?
      return 0;;
  esac
  if [ "$cur" -gt "$cap" ]; then
    echo "$cap" > "$d/scaling_max_freq" 2>/dev/null
    ap_item cool sysfscap "$d/scaling_max_freq" "$cap" $?
    ap_acc $?
    log "apply cool: game ${name} cap ${cap}kHz (was $cur)"
  else
    ap_item cool sysfscap "$d/scaling_max_freq" "$cap" 2 "当前上限 ${cur} 已不高于 ${cap}，未修改系统"
    ap_acc $?
  fi
  return 0
}

cool_uncap_one(){ # policy dir, cap值
  local d="$1" cap="$2" cur cm
  cur=$(cat "$d/scaling_max_freq" 2>/dev/null)
  cm=$(cat "$d/cpuinfo_max_freq" 2>/dev/null)
  # 只解除我们自己的限制；温控压得更低时不抬高，交还 mi_thermald
  if [ "$cur" = "$cap" ] && [ -n "$cm" ] && [ "$cm" -gt "$cur" ]; then
    echo "$cm" > "$d/scaling_max_freq" 2>/dev/null
    ap_item cool sysfscap "$d/scaling_max_freq" "$cm" $?
    ap_acc $?
    log "cool: cap released $d -> $cm kHz"
  fi
  return 0
}

# 把某簇上限设到指定值（可升可降；不高于硬件上限）
cool_force_one(){
  local d="$1" cap="$2" cur hw
  if [ ! -d "$d" ]; then
    ap_item cool sysfscap "$d/scaling_max_freq" "$2" 2 "本机无该节点，未修改系统"
    ap_acc $?
    return 0
  fi
  cur=$(cat "$d/scaling_max_freq" 2>/dev/null)
  hw=$(cat "$d/cpuinfo_max_freq" 2>/dev/null)
  if [ -z "$cap" ] || [ -z "$cur" ] || [ -z "$hw" ]; then
    ap_item cool sysfscap "$d/scaling_max_freq" "$2" 2 "读不到频率节点，未修改系统"
    ap_acc $?
    return 0
  fi
  [ "$cap" -gt "$hw" ] && cap="$hw"
  [ "$cur" = "$cap" ] && return 0
  echo "$cap" > "$d/scaling_max_freq" 2>/dev/null
  ap_item cool sysfscap "$d/scaling_max_freq" "$cap" $?
  ap_acc $?
  log "cool: force $d -> $cap kHz (was $cur)"
  return 0
}
apply_cool(){
  AP_ACC=2
  if [ "$(in_game)" = 1 ]; then
    snap_add cool sysfsmax /sys/devices/system/cpu/cpufreq/policy6/scaling_max_freq "$(cat /sys/devices/system/cpu/cpufreq/policy6/scaling_max_freq 2>/dev/null)"
    snap_add cool sysfsmax /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq "$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq 2>/dev/null)"
    # 大核簇 (cpu6-7) + 中核簇 (cpu0-5)
    cool_cap_one /sys/devices/system/cpu/cpufreq/policy6 "$(cool_big_now)" "big-core"
    cool_cap_one /sys/devices/system/cpu/cpufreq/policy0 "$(cool_mid_now)" "mid-core"
  else
    cool_uncap
  fi
  [ "$AP_ACC" = 2 ] && ap_item cool sysfscap "" "" 2 "非游戏场景，未修改系统"
  return "$AP_ACC"
}
cool_uncap(){
  local b m
  AP_ACC=2
  b=$(cat /sys/devices/system/cpu/cpufreq/policy6/scaling_max_freq 2>/dev/null)
  m=$(cat /sys/devices/system/cpu/cpufreq/policy0/scaling_max_freq 2>/dev/null)
  # 只解除我们自己设过的上限（宽档或护档），温控压得更低时不抬高
  case "$b" in "$COOL_MAX"|"$COOL_HOT_MAX") cool_uncap_one /sys/devices/system/cpu/cpufreq/policy6 "$b";; esac
  case "$m" in "$COOL_MID"|"$COOL_HOT_MID") cool_uncap_one /sys/devices/system/cpu/cpufreq/policy0 "$m";; esac
  cool_set_step wide
  [ "$AP_ACC" = 2 ] && ap_item cool sysfscap "" "" 2 "当前上限不归本模块管理，未修改系统"
  return "$AP_ACC"
}

# 温度自适应：热了降到护档，凉了（且护档已保持 >=60s）升回宽档
cool_adapt(){
  local tm step now last
  [ "$COOL_AUTO" = 1 ] || return 0
  [ "$(in_game)" = 1 ] || return 0
  tm=$(cpu_temp_max)
  [ -n "$tm" ] && [ "$tm" -gt 0 ] || return 0
  AP_ACC=2
  step=$(cool_step)
  now=$(date +%s)
  if [ "$step" != guard ] && [ "$tm" -ge "$COOL_HOT_TEMP" ]; then
    cool_set_step guard
    cool_force_one /sys/devices/system/cpu/cpufreq/policy6 "$COOL_HOT_MAX"
    cool_force_one /sys/devices/system/cpu/cpufreq/policy0 "$COOL_HOT_MID"
    printf '%s\n' "$now" > "$BASE/cool.last_down" 2>/dev/null
    log "cool: CPU $((tm / 1000)).$((tm % 1000 / 100))C >= HOT($COOL_HOT_TEMP) -> guard (big=$COOL_HOT_MAX mid=$COOL_HOT_MID)"
  elif [ "$step" = guard ] && [ "$tm" -le "$COOL_COOL_TEMP" ]; then
    last=$(cat "$BASE/cool.last_down" 2>/dev/null || echo 0)
    case "$last" in ''|*[!0-9]*) last=0;; esac
    if [ $((now - last)) -ge 60 ]; then
      cool_set_step wide
      cool_force_one /sys/devices/system/cpu/cpufreq/policy6 "$COOL_MAX"
      cool_force_one /sys/devices/system/cpu/cpufreq/policy0 "$COOL_MID"
      log "cool: CPU $((tm / 1000)).$((tm % 1000 / 100))C <= COOL($COOL_COOL_TEMP) -> wide (big=$COOL_MAX mid=$COOL_MID)"
    fi
  fi
  return "$AP_ACC"
}

GAME_PROPS='ro.surface_flinger.game_default_frame_rate_override debug.graphics.game_default_frame_rate.disabled'
apply_game(){
  local v gm
  AP_ACC=2
  gm=$(sf_game_max)
  ap_props_load $GAME_PROPS
  v=$(ap_prop_state ro.surface_flinger.game_default_frame_rate_override)
  snap_add game prop ro.surface_flinger.game_default_frame_rate_override "${v#v:}"
  v=$(ap_prop_state debug.graphics.game_default_frame_rate.disabled)
  snap_add game prop debug.graphics.game_default_frame_rate.disabled "${v#v:}"
  $RP ro.surface_flinger.game_default_frame_rate_override "$gm" >/dev/null 2>&1
  ap_item game prop ro.surface_flinger.game_default_frame_rate_override "$gm" $?
  ap_acc $?
  setprop debug.graphics.game_default_frame_rate.disabled true >/dev/null 2>&1
  ap_item game prop debug.graphics.game_default_frame_rate.disabled true $?
  ap_acc $?
  log "apply game: $(echo $GAME_PKGS | wc -w) games watched, sf game override=$gm"
  return "$AP_ACC"
}

# 该功能开关是否为开启状态（0/1）
feat_enabled(){ case "$1" in
  sf) [ "${F_SF:-0}" = 1 ];; smart) [ "${F_SMART:-0}" = 1 ];; debloat) [ "${F_DEBLOAT:-0}" = 1 ];;
  walt) [ "${F_WALT:-0}" = 1 ];; services) [ "${F_SERVICES:-0}" = 1 ];; keep) [ "${F_KEEPALIVE:-0}" = 1 ];;
  dex) [ "${F_DEX2OAT:-0}" = 1 ];; logs) [ "${F_LOGS:-0}" = 1 ];; game) [ "${F_GAME:-0}" = 1 ];;
  cool) [ "${F_COOL:-0}" = 1 ];; cpufreq) [ "${F_CPUFREQ:-0}" = 1 ];; *) return 0;; esac; }
# 只应用开关为 1 的功能（一键还原后所有开关为 0，此处不会重放任何策略）
apply_enabled_all(){
  local f r acc=2
  AP_ACC=2
  for f in sf smart game cool walt services debloat dex logs keep cpufreq; do
    feat_enabled "$f" || continue
    apply_feature "$f"
    r=$?
    case "$r" in
      1) acc=1;;
      3) [ "$acc" = 1 ] || acc=3;;
      0) [ "$acc" = 1 ] || [ "$acc" = 3 ] || acc=0;;
    esac
  done
  AP_ACC=$acc
  return "$acc"
}

apply_feature(){ # feature -> 0 已确认 / 1 失败 / 2 无适用项 / 3 未确认
  case "$1" in
    sf) apply_sf;; smart) apply_smart;; debloat) apply_debloat;; walt) apply_walt;;
    services) apply_services;; keep) apply_keep;; dex) apply_dex;; logs) apply_logs;;
    game) apply_game;; cool) apply_cool;;
    cpufreq)
      # 逐项明细与子进程内计数由 cpufreq.sh 自己写（feature=cpufreq，落 apply.result.log）；
      # 父进程这里按四态补一次计数，保证 apply.last 的 ok/skip/unsure/fail 与实际一致。
      sh "$MODDIR/scripts/cpufreq.sh" apply; _cf_rc=$?
      case "$_cf_rc" in
        0) AP_OK=$((AP_OK + 1)); ap_acc 0;;
        2) AP_SKIP=$((AP_SKIP + 1)); ap_acc 2;;
        3) AP_UNSURE=$((AP_UNSURE + 1)); ap_acc 3;;
        *) AP_FAIL=$((AP_FAIL + 1)); ap_acc 1; _cf_rc=1;;
      esac
      return "$_cf_rc";;
    all) apply_enabled_all; return "$AP_ACC";;
    *) echo "unknown feature: $1" >&2; return 2;;
  esac
}

[ "${0##*/}" = "apply.sh" ] && apply_feature "${1:-all}"
