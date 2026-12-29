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
    setting_sys|setting_sec|setting_global)
      ns=system; [ "$1" = setting_sec ] && ns=secure; [ "$1" = setting_global ] && ns=global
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
    setting_sys|setting_sec|setting_global) case "$2" in null) printf '';; *) printf '%s' "$2";; esac ;;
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
    setting_sys|setting_sec|setting_global)
      local ns=system; [ "$k" = setting_sec ] && ns=secure; [ "$k" = setting_global ] && ns=global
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

# 把系统"自动把帧率降下来"的几道闸关掉：静止降帧、触摸 idle 自动模式、最高帧自动切换、HAL 自刷新。
# 只锁档（或进游戏）时才调用；auto 日常保持系统自适应，避免不动屏幕也顶高刷。
# 降帧闸的两张表（SF_GATE_OFF / SF_GATE_ON）已移到 util.sh 共享：
# 单项关闭与卸载兜底也要用它们，写在 apply.sh 里只有应用路径能用。

sf_prop_write(){ # key value
  case "$1" in
    persist.*) setprop "$1" "$2" >/dev/null 2>&1; ap_item sf prop "$1" "$2" $?; ap_acc $?;;
    *) if [ -x "$RP" ]; then
         "$RP" "$1" "$2" >/dev/null 2>&1
         ap_item sf prop "$1" "$2" $?
         ap_acc $?
       else
         ap_item sf prop "$1" "$2" 2 "这台机没有 resetprop，只读属性无法强改"
         ap_acc $?
       fi;;
  esac
}
sf_snap_gate(){ # 首次进入时把 10 个闸的当前值记进 sf.kv（供自适应还原）
  local line k v
  for line in $SF_GATE_OFF; do
    k=${line%%:*}
    if ! grep -qF "$(printf 'sf\tprop\t%s\t' "$k")" "$SNAP/sf.kv" 2>/dev/null; then
      v=$(getprop "$k" 2>/dev/null)
      snap_add sf prop "$k" "$v"
    fi
  done
}
sf_idle_gate(){ # 1=关掉降帧闸(锁档/游戏) 0=按快照还原(自适应)
  local line k want cur
  sf_snap_gate
  for line in $SF_GATE_OFF; do
    k=${line%%:*}
    if [ "$1" = 1 ]; then
      sf_prop_write "$k" "${line#*:}"
    else
      cur=$(grep -F "$(printf 'sf\tprop\t%s\t' "$k")" "$SNAP/sf.kv" 2>/dev/null | head -1 | cut -f4)
      [ -n "$cur" ] || continue
      sf_prop_write "$k" "$cur"
    fi
  done
  log "apply sf: idle gate $([ "$1" = 1 ] && echo off/pinned || echo restored)"
}
# 日常刷新率没开（F_SF=0）但游戏锁帧开过：退出游戏时把 peak 按快照还原，
# 不写日常档位值，避免"没开的功能反而改了系统设置"
sf_peak_restore(){
  local v k
  sf_unlock || true
  v=$(grep -F "$(printf 'sf\tsetting_sys\tpeak_refresh_rate\t')" "$SNAP/sf.kv" 2>/dev/null | head -1 | cut -f4)
  if [ -n "$v" ]; then
    if [ "$v" = null ]; then
      settings delete system peak_refresh_rate >/dev/null 2>&1
    else
      settings put system peak_refresh_rate "$v" >/dev/null 2>&1
    fi
    log "apply sf: restored peak_refresh_rate -> ${v} (daily sf off)"
  fi
  # 游戏内改写过的 secure 两项也要还原，否则会一直停在游戏刷新率
  for k in user_refresh_rate miui_refresh_rate; do
    v=$(grep -F "$(printf 'sf\tsetting_sec\t%s\t' "$k")" "$SNAP/sf.kv" 2>/dev/null | head -1 | cut -f4)
    [ -n "$v" ] || continue
    if [ "$v" = null ]; then
      settings delete secure "$k" >/dev/null 2>&1
    else
      settings put secure "$k" "$v" >/dev/null 2>&1
    fi
    log "apply sf: restored $k -> ${v} (daily sf off)"
  done
  return 0
}

# ── SurfaceFlinger 底层锁 ────────────────────────────────────────────────────
# 只写 settings（system peak/min + secure user/miui）只能改"允许范围"，实际刷新率还要过
# DisplayModeDirector 与 SF 的 Scheduler，系统的内容匹配、场景通道和应用帧率投票都能
# 把结果拉到别的档（实测：锁 60 的省电档实际停在 90）。社区（真·全局高刷、XDA、
# 酷安）一致的补丁是这条 backdoor：
#     service call SurfaceFlinger 1035 i32 <displayModeId>
# 它让 SF 进入 debug 模式，此后不再采信 settings 与 app 的帧率请求，传负值才交还系统。
# 所以固定档用它钉死，自适应/智能刷新率/关闭功能时一律传 -1 解锁。
sf_modes(){ # -> 每行 "id resolution rate"
  dumpsys display 2>/dev/null \
    | grep -oE '\{id=[0-9]+, hwcId=[0-9]+, resolution=[0-9]+x[0-9]+, refreshRate=[0-9.]+' \
    | sed 's/^{id=//; s/, hwcId=[0-9]*, resolution=/ /; s/, refreshRate=/ /' \
    | awk '$1 ~ /^[0-9]+$/ && $2 != "" && $3+0 > 0 {printf "%s %s %d\n", $1, $2, $3}'
}
sf_mode_id(){ # <rate> [res] -> 匹配的 display mode id（优先同分辨率）
  local want="${1:-}" res="${2:-}"
  case "$want" in ''|*[!0-9]*) return 1;; esac
  sf_modes | awk -v w="$want" -v r="$res" '
    { if ($3+0 != w+0) next
      if (r != "" && $2 == r) { hit=$1; found=1; exit }
      if (!best) best=$1 }
    END { if (found) print hit; else if (best) print best }'
}
sf_lock(){ # <rate> -> 0 已锁并核验 / 1 本机无 mode 表 / 2 锁了但没到位
  local want="$1" res id try cur
  res=$(sf_res)
  id=$(sf_mode_id "$want" "$res")
  [ -n "$id" ] || id=$(sf_mode_id "$want" "")
  [ -n "$id" ] || { log "apply sf: 本机读不到 display mode 表，跳过底层锁（只靠 settings）"; return 1; }
  for try in "$id" $((id - 1)); do
    [ "$try" -ge 0 ] 2>/dev/null || continue
    service call SurfaceFlinger 1035 i32 "$try" >/dev/null 2>&1
    sleep 0.3
    cur=$(sf_fps); cur=${cur%%.*}
    if [ "$cur" = "$want" ]; then
      printf '%s\n' "$try" > "$BASE/sf.locked" 2>/dev/null
      log "apply sf: 底层锁 SurfaceFlinger mode=$try -> ${cur}Hz（已核验）"
      return 0
    fi
  done
  log "apply sf: 底层锁未达 ${want}Hz（回读 ${cur:-?}Hz），保留 settings 的结果"
  return 2
}
sf_unlock(){ # 交还系统调度：自适应 / 智能刷新率 / 关闭刷新率 / 卸载
  [ -f "$BASE/sf.locked" ] || return 0
  service call SurfaceFlinger 1035 i32 -1 >/dev/null 2>&1
  sleep 0.2
  rm -f "$BASE/sf.locked" 2>/dev/null
  log "apply sf: 已解除底层锁，交还系统调度（vsync=$(sf_fps)）"
  return 0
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
    case " $(sf_rates) " in
      *" $rate "*) ;;
      *) # 不在系统列表里的档（144/165）：只有显式开了实验档才照写，否则退回自适应
         [ "${SF_FORCE:-0}" = 1 ] || rate=auto;;
    esac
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
  # 游戏分支只在「游戏」功能确实开着时才走：关掉它以后，游戏内也该按档位锁，
  # 不能因为前台命中名单就偷偷把刷新率抬到设备最高（那会让"锁 60"永远读回 120）。
  if game_mode_on && [ "$(in_game)" = 1 ]; then
    # 真机实测（小米15 Ultra / HyperOS 4）：游戏内写 plugin_refresh_rate=最高档 会让
    # MIUI 游戏场景把显示层钉在 90（前台一直 90、退后台才闪一下 120）。用户手动只写
    # peak + secure 两项时游戏内可以直接到 120，所以游戏分支现在完全不碰 plugin：
    # 保持系统原值（通常 -1），只抬上限和落点。也不写 min_refresh_rate、不调
    # set-user-preferred-display-mode（会触发显示模式/密度切换 → Activity relaunch
    # → Unity 的 onDestroy killProcess 闪退）。
    # 关键：日常档位锁的 peak_refresh_rate 是全局上限（均衡=90），游戏优先必须把上限
    # 抬到设备最高档，退游戏再由日常分支写回档位值。只写 peak + secure 两项，
    # 不动 min/显示模式/plugin，不触发 relaunch。
    pk=$(sget system peak_refresh_rate)
    if [ "$pk" != "$gm" ]; then
      settings put system peak_refresh_rate "$gm" >/dev/null 2>&1
      ap_item sf setting_sys peak_refresh_rate "$gm" $?
      ap_acc $?
      log "apply sf: GAME raised peak_refresh_rate $pk -> $gm (game overrides daily cap)"
    fi
    # 真机实测（小米15 Ultra / HyperOS）：只改 peak 屏幕仍停在 90，真正决定实际刷新率的
    # 是 secure 的 user_refresh_rate 与 miui_refresh_rate（系统「刷新率」设置的落点）。
    # 这两项不写，游戏里永远是日常档的刷新率；退出游戏时日常分支会写回档位值。
    for k in user_refresh_rate miui_refresh_rate; do
      cv=$(sget secure "$k")
      if [ "$cv" != "$gm" ]; then
        settings put secure "$k" "$gm" >/dev/null 2>&1
        ap_item sf setting_sec "$k" "$gm" $?
        ap_acc $?
        log "apply sf: GAME $k $cv -> $gm"
      fi
    done
    # MIUI 温控会写 thermal_limit_refresh_rate=60（约 8 分钟后），把刷新率死死压到 60，
    # plugin_refresh_rate 压不过它 → 游戏内清掉，退出后还原（见下）
    tl=$(sget system thermal_limit_refresh_rate)
    if [ "$tl" != "0" ] && [ -n "$tl" ]; then
      settings put system thermal_limit_refresh_rate 0 >/dev/null 2>&1
      ap_item sf setting_sys thermal_limit_refresh_rate 0 $?
      ap_acc $?
      log "apply sf: GAME cleared thermal_limit_refresh_rate (was $tl)"
    fi
    sf_idle_gate 1
    # 日常档位可能已经把 SF 底层锁在 60/90，进游戏要重锁到最高档，否则游戏内也停在低刷
    cur=$(sf_fps); cur=${cur%%.*}
    [ "$cur" = "$gm" ] || sf_lock "$gm" || true
    log "apply sf: GAME scene-fps $gm (peak+secure written, plugin untouched)"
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
  # 锁了具体档位就把下限一起钉死：只写 peak 只是上限封顶，系统仍可主动掉到 60。
  # 自适应档（auto）不钉下限，交回系统自由升降。
  if [ "$rate" != auto ] || [ "${SF_FORCE:-0}" = 1 ]; then
    settings put system min_refresh_rate "$peak" >/dev/null 2>&1
    ap_item sf setting_sys min_refresh_rate "$peak" $?
    ap_acc $?
  else
    settings delete system min_refresh_rate >/dev/null 2>&1
    ap_item sf setting_sys min_refresh_rate null $?
    ap_acc $?
  fi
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
  # 明确锁了档位（或开了实验档）就把降帧闸一起关掉，否则锁 90 也会在静止时掉回 60
  if [ "$rate" != auto ] || [ "${SF_FORCE:-0}" = 1 ]; then
    sf_idle_gate 1
  else
    sf_idle_gate 0
  fi
  # 固定档：settings 只是"允许范围"，实际刷新率仍会被内容匹配/场景通道拉走。
  # 写完先回读，没到位就用 SF 底层锁钉死；自适应档则必须解锁，让系统自己调度。
  cur=$(sf_fps); cur=${cur%%.*}
  if [ "$rate" != auto ] || [ "${SF_FORCE:-0}" = 1 ]; then
    [ "$cur" = "$peak" ] || sf_lock "$peak" || true
  else
    sf_unlock || true
  fi
  log "apply sf: base rate=$rate (peak=$peak, game_max=$gm, force=${SF_FORCE:-0}, idle downclock $([ "$rate" = auto ] && echo allowed || echo pinned))"
  return "$AP_ACC"
}

# 降帧闸分两摊：
#   SMART_SHARED_PROPS —— 与 sf（锁档）共用的 5 个闸。它们的原值统一由 sf 域存进 sf.kv，
#                        smart 只负责关掉/按 sf.kv 归还，绝不另存一份（各存一份会互相污染：
#                        先开 sf 再开 smart 时，smart 记下的「原值」已经是 sf 改过的 0）。
#   SMART_OWN_PROPS    —— smart 自己独占的 2 个 prop，快照写进 smart.kv。
SMART_SHARED_PROPS='ro.surface_flinger.use_content_detection_for_refresh_rate vendor.display.enable_idle_content_fps_hint vendor.display.enable_optimal_refresh_rate vendor.display.enable_dpps_dynamic_fps ro.vendor.fps.switch.default'
SMART_OWN_PROPS='persist.sys.smartpower.displaycamerafpsenable ro.vendor.display.video_or_camera_fps.support'
SMART_PROPS="$SMART_SHARED_PROPS $SMART_OWN_PROPS"

smart_prop_write(){ # key value（只读属性走 resetprop，其余 setprop；计数记在 smart 名下）
  local rc
  case "$1" in
    persist.*) setprop "$1" "$2" >/dev/null 2>&1; rc=$?;;
    *) if [ -x "$RP" ]; then
         "$RP" "$1" "$2" >/dev/null 2>&1; rc=$?
       else
         [ "${SMART_QUIET:-0}" = 1 ] || ap_item smart prop "$1" "$2" 2 "这台机没有 resetprop，只读属性无法强改"
         return 2
       fi;;
  esac
  # SMART_QUIET=1 用于「还原」路径：只写值，不往本次应用的账上记数
  [ "${SMART_QUIET:-0}" = 1 ] || ap_item smart prop "$1" "$2" "$rc"
  return "$rc"
}
# 共用闸：1=按 sf 的关闸值写死；0=按 sf.kv 原值归还（只处理与 sf 重叠的那 5 个）
smart_gate_shared(){ # 1=关掉全部降帧闸 0=归还（默认只还共用 5 个；第二参传 all 还全部 10 个）
  local line k cur mode="${1:-0}" all=0
  # 关就关彻底：与 sf 锁档用的是同一批 10 个闸，避免「两个入口做同一件事、结果不一样」。
  [ "$mode" = 1 ] && all=1
  # 放开降帧同样要全放开：单项里的 idle 写的是 persist.vendor.disable_idle_fps，
  # 也在这一批里，只还 5 个会留下一个永久闸没回来。
  [ "$mode" = 0 ] && [ "${2:-0}" = all ] && all=1
  [ "$mode" = 1 ] && sf_snap_gate >/dev/null 2>&1
  for line in $SF_GATE_OFF; do
    k=${line%%:*}
    if [ "$all" = 0 ]; then
      case " $SMART_SHARED_PROPS " in *" $k "*) ;; *) continue;; esac
    fi
    if [ "$mode" = 1 ]; then
      smart_prop_write "$k" "${line#*:}"
    else
      cur=$(grep -F "$(printf 'sf\tprop\t%s\t' "$k")" "$SNAP/sf.kv" 2>/dev/null | head -1 | cut -f4)
      if [ -z "$cur" ]; then
        # 没有快照：按「放开」值恢复，别让这一项永远残留关着
        cur=$(printf '%s\n' "$SF_GATE_ON" | grep -F "$k:" | head -1)
        cur=${cur#*:}
        [ -n "$cur" ] || continue
        smart_prop_write "$k" "$cur"
        log "apply smart: no snapshot for $k, set to on-value $cur"
        continue
      fi
      smart_prop_write "$k" "$cur"
    fi
  done
  log "apply smart: idle gates $([ "$mode" = 1 ] && echo off || echo returned) (all=$all)"
}
# 按 smart.kv 归还 smart 自己关掉的键（不动共用闸，那一摊归 smart_gate_shared）
smart_restore_own(){
  local ff k key v
  [ -s "$SNAP/smart.kv" ] || return 0
  while IFS="$TAB" read -r ff k key v; do
    [ -n "$k" ] || continue
    case "$k" in
      setting_sys)
        if [ -z "$v" ] || [ "$v" = null ]; then
          settings delete system "$key" >/dev/null 2>&1
          ap_item smart setting_sys "$key" null $?
        else
          settings put system "$key" "$v" >/dev/null 2>&1
          ap_item smart setting_sys "$key" "$v" $?
        fi;;
      pref)
        # 快照为空说明当时没读到（不是原值 0），不拿空串去写系统
        [ -n "$v" ] || continue
        cmd display set-match-content-frame-rate-pref "$v" >/dev/null 2>&1
        ap_item smart matchpref pref "$v" $?;;
      prop)
        if [ -z "$v" ]; then
          prop_delete "$key" >/dev/null 2>&1
          [ "${SMART_QUIET:-0}" = 1 ] || ap_item smart prop "$key" null $?
        else
          smart_prop_write "$key" "$v"
        fi;;
    esac
  done < "$SNAP/smart.kv"
  log "apply smart: own keys returned from smart.kv"
}

apply_smart_on(){
  # 放开系统调帧（日用 / 极致档）：不是只把 is_smart_fps 打开就算数。
  # 之前关掉的内容匹配、游戏场景闸、静止降帧闸都在快照里，这里按快照一并归还，
  # 否则面板写「放开降帧」，系统里其实还是恒刷。
  AP_ACC=2
  smart_restore_own
  # 视频匹配（matchpref）没有快照时也要放开：不写就永远停在关，面板会报 3/4
  if ! grep -qF "$(printf 'smart\tmatchpref\t')" "$SNAP/smart.kv" 2>/dev/null; then
    cmd display set-match-content-frame-rate-pref 1 >/dev/null 2>&1
    ap_item smart matchpref pref 1 $?
    log "apply smart_on: no matchpref snapshot, set to 1 (allow video fps matching)"
  fi
  if [ "${F_SF:-0}" = 1 ]; then
    # 锁档开着时那批闸必须保持关闭，归 sf 自己管，这里不抢
    log "apply smart_on: skip shared gates (sf pinned)"
  else
    smart_gate_shared 0 all
  fi
  snap_add smart setting_sys is_smart_fps "$(sget system is_smart_fps)"
  settings put system is_smart_fps 1 >/dev/null 2>&1
  ap_item smart setting_sys is_smart_fps 1 $?
  log "apply smart_on: is_smart_fps=1, own keys returned (content-based refresh allowed)"
  return "$AP_ACC"
}

apply_smart(){
  local p v
  AP_ACC=2
  # 只给 smart 独占的 2 个 prop 存快照；5 个共用闸的原值统一存在 sf.kv（smart_gate_shared 负责）
  ap_props_load $SMART_OWN_PROPS
  snap_add smart setting_sys is_smart_fps "$(sget system is_smart_fps)"
  # 读不到原值（空）就不写这条快照：空串不是「原值是空」，还原时也没东西可写
  _mp=$(match_pref)
  [ -n "$_mp" ] && snap_add smart matchpref pref "$_mp"
  for p in $SMART_OWN_PROPS; do
    v=$(ap_prop_state "$p")
    # 批量 dump 不可用（没有 busybox / getprop 不支持批量）时退回单键读，
    # 否则拿不到原值就不写快照，后面「关掉调帧」就成了没有还原依据的永久改动
    case "$v" in e:*) v=$(getprop "$p" 2>/dev/null);; *) v=${v#v:};; esac
    snap_add smart prop "$p" "$v"
  done
  settings put system is_smart_fps 0 >/dev/null 2>&1
  ap_item smart setting_sys is_smart_fps 0 $?
  cmd display set-match-content-frame-rate-pref 0 >/dev/null 2>&1
  ap_item smart matchpref pref 0 $?
  for p in $SMART_OWN_PROPS; do
    smart_prop_write "$p" false
  done
  # 共用降帧闸一次性关掉：快照仍然只有 sf.kv 一份，不再往 smart.kv 里抄一遍
  smart_gate_shared 1
  log "apply smart: content-match off, game-scene gate off; shared gates off (snapshot owned by sf)"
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
    # 用户把它加进了消息白名单：禁用与保活冲突，保活优先，跳过禁用
    case " ${MSG_WHITELIST:-} " in
      *" $p "*) ap_item "$f" pm "$p" 0 2 "已加入消息白名单，未禁用（保活优先）"; ap_acc $?; log "$f: skip $p (in msg whitelist)"; continue;;
    esac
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
  local d n=0
  AP_ACC=2
  # 不再写死 policy0/policy6：按本机实际带 walt 节点的簇遍历，6 核/三簇/单簇机型都能用；
  # 一个节点都没有时如实报「无适用项」，不再只对 policy0/policy6 两个路径报错。
  for d in /sys/devices/system/cpu/cpufreq/policy*/walt; do
    [ -d "$d" ] || continue
    n=$((n + 1))
    snap_add walt sysfs "$d/up_rate_limit_us" "$(cat "$d/up_rate_limit_us" 2>/dev/null)"
    snap_add walt sysfs "$d/down_rate_limit_us" "$(cat "$d/down_rate_limit_us" 2>/dev/null)"
    echo "$WALT_UP" > "$d/up_rate_limit_us" 2>/dev/null
    ap_item walt sysfs "$d/up_rate_limit_us" "$WALT_UP" $?
    echo "$WALT_DOWN" > "$d/down_rate_limit_us" 2>/dev/null
    ap_item walt sysfs "$d/down_rate_limit_us" "$WALT_DOWN" $?
  done
  if [ "$n" = 0 ]; then
    ap_item walt sysfs /sys/devices/system/cpu/cpufreq/policy0/walt "$WALT_UP" 2 "本机没有 walt 节点（内核没开 WALT），未修改系统"
  fi
  log "apply walt: up=${WALT_UP}us down=${WALT_DOWN}us (clusters=$n)"
  return "$AP_ACC"
}

# 消息白名单：只对用户勾选的应用放宽后台限制；取消勾选立即恢复系统默认
wl_grant_one(){
  local p="$1" b
  [ -n "$p" ] || return 0
  pkg_installed "$p" || return 0
  # 已在「要关闭的组件/服务」名单里且被禁用：保活与禁用互相抵消，
  # 这里不保活，避免每轮重复下发两个相反动作
  if [ "$(pkg_enabled "$p")" = 0 ]; then
    log "keep: skip disabled pkg $p (debloat/services 生效中)"
    return 0
  fi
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
  fgp=$(dmpg window 'mCurrentFocus=' | fg_token_pkg)
  [ -n "$fgp" ] || return 0
  game_known "$fgp" && printf '%s\n' "$fgp"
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
  # 只快照运行时缓冲（撤销用 logcat -G 还原）；不再快照 persist.logd.size：
  # 该键是「改过 logd 缓冲」的持久化指纹，第三方检测直接读它报风险，
  # 而 -G 已即时生效、重启自然回落，不需要持久化。
  snap_add logs logd size "$(logd_cur)"
  # 2.0.14 起不再管理 persist.logd.size：剔除历史快照里的这一项，撤销时不去动它
  if [ -f "$SNAP/logs.kv" ]; then
    grep -vF "$(printf '\tprop\tpersist.logd.size\t')" "$SNAP/logs.kv" > "$SNAP/logs.kv.tmp" 2>/dev/null && mv "$SNAP/logs.kv.tmp" "$SNAP/logs.kv" 2>/dev/null
  fi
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
  # 不写 persist.logd.size：只做运行态 -G（重启回落系统默认，效果相同）。
  # 顺手清掉旧版本遗留的持久化指纹，避免第三方检测仍读到「改过 logd 缓冲」。
  if [ -n "$(getprop persist.logd.size 2>/dev/null)" ]; then
    prop_delete persist.logd.size
    log "apply logs: cleared legacy persist.logd.size"
  fi
  log "apply logs: $(echo $LOG_TAGS | wc -w) tags silenced, logd=$LOGD_SIZE (ram-only)"
  return "$AP_ACC"
}

apply_blur(){
  local k
  AP_ACC=2
  # 合成省电：关系统窗口模糊（控制中心/通知栏/多任务每帧都要 GPU 模糊采样），
  # 并把三处动画时长缩放降到 ANIM_SCALE，减少 surfaceflinger / composer 每帧工作量。
  # 全部是 settings 写，可一键还原（原值不存在时记 null，还原即 delete）。
  snap_add blur setting_global disable_window_blurs "$(sget global disable_window_blurs)"
  settings put global disable_window_blurs 1 >/dev/null 2>&1
  ap_item blur setting_global disable_window_blurs 1 $?
  ap_acc $?
  for k in window_animation_scale transition_animation_scale animator_duration_scale; do
    snap_add blur setting_global "$k" "$(sget global "$k")"
    settings put global "$k" "$ANIM_SCALE" >/dev/null 2>&1
    ap_item blur setting_global "$k" "$ANIM_SCALE" $?
    ap_acc $?
  done
  log "apply blur: window blurs off, anim scale=$ANIM_SCALE"
  return "$AP_ACC"
}

cool_cap_one(){ # policy dir, cap值, 名称, applied文件
  local d="$1" cap="$2" name="$3" af="${4:-}" cur cm last now
  if [ ! -d "$d" ]; then
    ap_item cool sysfscap "$d/scaling_max_freq" "$cap" 2 "本机无该节点，未修改系统"
    ap_acc $?
    return 0
  fi
  snap_add cool sysfsmax "$d/scaling_max_freq" "$(cat "$d/scaling_max_freq" 2>/dev/null)"
  cur=$(cat "$d/scaling_max_freq" 2>/dev/null)
  cm=$(cat "$d/cpuinfo_max_freq" 2>/dev/null)
  case "$cur" in
    ''|*[!0-9]*)
      ap_item cool sysfscap "$d/scaling_max_freq" "$cap" 2 "读不到当前上限，未修改系统"
      ap_acc $?
      return 0;;
  esac
  last=''
  [ -n "$af" ] && last=$(cat "$af" 2>/dev/null)
  # 厂商调度（perfd/mi_thermald 之外的那一类）每轮把上限顶回硬件最大时，
  # 这里每轮写、那边每轮顶，日志只会不断刷 "retried ok"，系统状态却没被守住。
  # 连续被顶 3 轮就把这一簇切成「只读告警」，暂停写入 10 分钟，之后自动重试。
  if [ -n "$af" ]; then
    _bk="$af.backoff"
    _bu=$(cat "$_bk" 2>/dev/null)
    case "$_bu" in ''|*[!0-9]*) _bu=0;; esac
    if [ "$_bu" -gt "$(date +%s)" ]; then
      ap_item cool sysfscap "$d/scaling_max_freq" "$cap" 2 "厂商调度持续改写该簇上限，本模块暂停写入（10 分钟后自动重试），当前 ${cur}kHz"
      ap_acc $?
      return 0
    fi
    if [ -n "$last" ] && [ "$cur" != "$last" ] && [ "$cur" != "$cap" ]; then
      _df="$af.defeat"; _dn=$(cat "$_df" 2>/dev/null)
      case "$_dn" in ''|*[!0-9]*) _dn=0;; esac
      _dn=$((_dn + 1))
      printf '%s\n' "$_dn" > "$_df" 2>/dev/null
      if [ "$_dn" -ge 3 ]; then
        printf '%s\n' "$(( $(date +%s) + 600 ))" > "$_bk" 2>/dev/null
        rm -f "$_df" 2>/dev/null
        ap_item cool sysfscap "$d/scaling_max_freq" "$cap" 2 "连续 3 轮被厂商调度改写，已转为只读告警：当前 ${cur}kHz，10 分钟后自动重试"
        ap_acc $?
        log "apply cool: ${name} overridden 3x by vendor scheduler -> read-only 10min (cur=$cur want=$cap)"
        return 0
      fi
    fi
    if [ -n "$last" ] && [ "$cur" = "$last" ]; then rm -f "$af.defeat" 2>/dev/null; fi
  fi
  if [ "$cur" = "$cap" ]; then
    [ -n "$af" ] && printf '%s\n' "$cap" > "$af" 2>/dev/null
    ap_item cool sysfscap "$d/scaling_max_freq" "$cap" 2 "已是目标值，未修改系统"
    ap_acc $?
    return 0
  fi
  if [ "$cur" -gt "$cap" ]; then
    echo "$cap" > "$d/scaling_max_freq" 2>/dev/null
    ap_item cool sysfscap "$d/scaling_max_freq" "$cap" $?
    ap_acc $?
    [ -n "$af" ] && printf '%s\n' "$cap" > "$af" 2>/dev/null
    log "apply cool: ${name} cap ${cap}kHz (was $cur)"
    return 0
  fi
  # 目标高于当前：只有当前是「本模块上次写的值」或「正好是硬件最大」才抬高；
  # 被 mi_thermald 压得更低时不动，保证温控优先
  # 距离目标不足 15%（多为 perfd 小幅回写）也允许校正；被温控大幅压低的仍不动
  _min=$(( cap * 85 / 100 ))
  if { [ -n "$last" ] && [ "$cur" = "$last" ]; } || { [ -n "$cm" ] && [ "$cur" = "$cm" ]; } || [ "$cur" -ge "$_min" ]; then
    echo "$cap" > "$d/scaling_max_freq" 2>/dev/null
    ap_item cool sysfscap "$d/scaling_max_freq" "$cap" $?
    ap_acc $?
    [ -n "$af" ] && printf '%s\n' "$cap" > "$af" 2>/dev/null
    log "apply cool: ${name} cap raised to ${cap}kHz (was $cur)"
  else
    # 被温控/perfd 压得更低：先按目标写一次并回读。写不进去就如实报「温控压制」，
    # 写进去了说明这一轮温控没锁死，按成功计（不再静默跳过，避免用户以为模块没反应）
    echo "$cap" > "$d/scaling_max_freq" 2>/dev/null
    now=$(cat "$d/scaling_max_freq" 2>/dev/null)
    if [ "$now" = "$cap" ]; then
      [ -n "$af" ] && printf '%s\n' "$cap" > "$af" 2>/dev/null
      ap_item cool sysfscap "$d/scaling_max_freq" "$cap" 0 "重新写入后回读一致"
      ap_acc $?
      log "apply cool: ${name} cap ${cap}kHz retried ok (was $cur)"
    else
      ap_item cool sysfscap "$d/scaling_max_freq" "$cap" 2 "当前上限 ${now:-$cur} 由温控压制，未能改到目标"
      ap_acc $?
      log "apply cool: ${name} blocked by thermal, now ${now:-$cur} want $cap"
    fi
  fi
  return 0
}

cool_uncap_one(){ # policy dir, cap值
  local d="$1" cap="$2" cur cm now
  cur=$(cat "$d/scaling_max_freq" 2>/dev/null)
  cm=$(cat "$d/cpuinfo_max_freq" 2>/dev/null)
  # 只解除我们自己的限制；温控压得更低时不抬高，交还 mi_thermald
  if [ "$cur" = "$cap" ] && [ -n "$cm" ] && [ "$cm" -gt "$cur" ]; then
    echo "$cm" > "$d/scaling_max_freq" 2>/dev/null
    now=$(cat "$d/scaling_max_freq" 2>/dev/null)
    case "$now" in ''|*[!0-9]*) now="$cm";; esac
    # 平台 perflock 只允许向下设上限，向上会被立刻顶回；顶回后以系统给出的值为准
    if [ "$now" -ge "$cur" ]; then
      AP_DETAIL="上限交还系统，实测 ${now}kHz（平台锁定值）"
      ap_line ok cool "$d/scaling_max_freq" "$AP_DETAIL"
      AP_OK=$((AP_OK + 1)); ap_acc 0
      log "cool: cap released $d -> $now kHz (hw max $cm)"
    fi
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
  case "${cap:-0}" in
    0) # 0 = 不额外限制：把上限交还系统（写硬件最大，被平台锁定时以实际回读为准）
       [ -n "$cur" ] && cool_uncap_one "$d" "$cur"
       return 0;;
  esac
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
  case "$d" in "$CPUD_BIG") printf '%s\n' "$cap" > "$BASE/cap6.applied" 2>/dev/null;; "$CPUD_MID") printf '%s\n' "$cap" > "$BASE/cap0.applied" 2>/dev/null;; esac
  log "cool: force $d -> $cap kHz (was $cur)"
  return 0
}
apply_cool(){
  AP_ACC=2
  # 温度护档与游戏降温都写 scaling_max_freq；CPU 频率锁定每 300ms 会把同一节点顶回锁值。
  # 两者不能同时生效：锁定时这里不写，并如实报"被频率锁定接管"，避免"看着降了其实没降"。
  if [ "${F_CPULOCK:-0}" = 1 ]; then
    ap_item cool sysfscap "" "" 2 "CPU 频率锁定接管中，温度护档未写入（要降温请先关频率锁定）"
    AP_ACC=2
    log "apply cool: skipped, cpulock owns scaling_max_freq"
    return 2
  fi
  local _bg _mg _hw6 _hw0 _cur6 _cur0 _lb _lm
  if [ "$(in_game)" = 1 ]; then
    # 游戏内：用游戏上限（COOL_*，含温度自适应护档）；0 表示不额外限制。
    # 关闭「游戏降温」时一律不限制，同时把日常上限交还系统，避免日常限频带进游戏。
    if [ "${F_COOL:-1}" = 1 ]; then _bg=$(cool_big_now); _mg=$(cool_mid_now); else _bg=0; _mg=0; fi
  else
    # 非游戏：用日常上限（CAP_*）；0 表示不限制
    _bg=$(cap_big_now); _mg=$(cap_mid_now)
  fi
  # 两簇都不设限：把上一场景我们自己压过的上限交还系统即可
  if [ "${_bg:-0}" = 0 ] && [ "${_mg:-0}" = 0 ]; then
    cool_uncap
    [ "$AP_ACC" = 2 ] && ap_item cool sysfscap "" "" 2 "当前档位不设频率上限（不限=最高频），无需限频"
    return "$AP_ACC"
  fi
  # 逐簇判断：只有「这一簇要不限制」或「目标高于当前上限」时才先交还系统。
  # 目标更低时直接压，避免退出游戏后每轮都出现"先松到满频、再压回去"的空转。
  _cur6=$(cat "$CPUD_BIG"/scaling_max_freq 2>/dev/null)
  _cur0=$(cat "$CPUD_MID"/scaling_max_freq 2>/dev/null)
  _lb=$(cat "$BASE/cap6.applied" 2>/dev/null)
  _lm=$(cat "$BASE/cap0.applied" 2>/dev/null)
  if [ "${_bg:-0}" = 0 ] || { [ -n "$_cur6" ] && [ "$_bg" -gt "$_cur6" ]; }; then
    if [ -n "$_lb" ] && [ "$_cur6" = "$_lb" ]; then
      cool_uncap_one "$CPUD_BIG" "$_cur6"
      rm -f "$BASE/cap6.applied" 2>/dev/null
    fi
  fi
  if [ "${_mg:-0}" = 0 ] || { [ -n "$_cur0" ] && [ "$_mg" -gt "$_cur0" ]; }; then
    if [ -n "$_lm" ] && [ "$_cur0" = "$_lm" ]; then
      cool_uncap_one "$CPUD_MID" "$_cur0"
      rm -f "$BASE/cap0.applied" 2>/dev/null
    fi
  fi
  _hw6=$(cat "$CPUD_BIG"/cpuinfo_max_freq 2>/dev/null)
  _hw0=$(cat "$CPUD_MID"/cpuinfo_max_freq 2>/dev/null)
  [ "${_bg:-0}" = 0 ] && _bg="$_hw6"
  [ "${_mg:-0}" = 0 ] && _mg="$_hw0"
  cool_set_step wide
  snap_add cool sysfsmax "$CPUD_BIG"/scaling_max_freq "$(cat "$CPUD_BIG"/scaling_max_freq 2>/dev/null)"
  snap_add cool sysfsmax "$CPUD_MID"/scaling_max_freq "$(cat "$CPUD_MID"/scaling_max_freq 2>/dev/null)"
  # 大核簇 (cpu6-7) + 中核簇 (cpu0-5)
  cool_cap_one "$CPUD_BIG" "$_bg" "big-core" "$BASE/cap6.applied"
  cool_cap_one "$CPUD_MID" "$_mg" "mid-core" "$BASE/cap0.applied"
  [ "$AP_ACC" = 2 ] && ap_item cool sysfscap "" "" 2 "当前上限已不高于目标，未修改系统"
  return "$AP_ACC"
}
cool_uncap(){
  local b m lb lm
  AP_ACC=2
  b=$(cat "$CPUD_BIG"/scaling_max_freq 2>/dev/null)
  m=$(cat "$CPUD_MID"/scaling_max_freq 2>/dev/null)
  # 只解除本模块自己写过的上限（按 applied 记录比对，配置值切档后已变、不能用来判当前值）
  lb=$(cat "$BASE/cap6.applied" 2>/dev/null)
  lm=$(cat "$BASE/cap0.applied" 2>/dev/null)
  [ -n "$lb" ] && [ "$b" = "$lb" ] && cool_uncap_one "$CPUD_BIG" "$b"
  [ -n "$lm" ] && [ "$m" = "$lm" ] && cool_uncap_one "$CPUD_MID" "$m"
  rm -f "$BASE/cap6.applied" "$BASE/cap0.applied" 2>/dev/null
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
    cool_force_one "$CPUD_BIG" "$COOL_HOT_MAX"
    cool_force_one "$CPUD_MID" "$COOL_HOT_MID"
    printf '%s\n' "$now" > "$BASE/cool.last_down" 2>/dev/null
    log "cool: CPU $((tm / 1000)).$((tm % 1000 / 100))C >= HOT($COOL_HOT_TEMP) -> guard (big=$COOL_HOT_MAX mid=$COOL_HOT_MID)"
  elif [ "$step" = guard ] && [ "$tm" -le "$COOL_COOL_TEMP" ]; then
    last=$(cat "$BASE/cool.last_down" 2>/dev/null || echo 0)
    case "$last" in ''|*[!0-9]*) last=0;; esac
    # 回落等待从 60s 缩到 30s：降档后温度回落却要干等一分钟，用户会以为卡在护档
    if [ $((now - last)) -ge 30 ]; then
      cool_set_step wide
      cool_force_one "$CPUD_BIG" "$COOL_MAX"
      cool_force_one "$CPUD_MID" "$COOL_MID"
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
  cool) [ "${F_COOL:-0}" = 1 ];; cpufreq) [ "${F_CPUFREQ:-0}" = 1 ];; blur) [ "${F_BLUR:-0}" = 1 ];; preload) [ "${F_PRELOAD:-0}" = 1 ];; *) return 0;; esac; }
# 只应用开关为 1 的功能（一键还原后所有开关为 0，此处不会重放任何策略）
apply_enabled_all(){
  local f r acc=2
  AP_ACC=2
  for f in sf smart game cool walt services debloat dex logs keep blur preload cpufreq; do
    feat_enabled "$f" || continue
    apply_feature "$f"
    r=$?
    case "$r" in
      1) acc=1;;
      3) [ "$acc" = 1 ] || acc=3;;
      0) [ "$acc" = 1 ] || [ "$acc" = 3 ] || acc=0;;
    esac
  done
  # 日用档未启用恒刷策略时补一次「打开智能降帧」，避免开机后停在关闭状态
  if [ "${F_SMART:-0}" != 1 ] && [ "${PROFILE:-daily}" = daily ]; then
    apply_feature smarton >/dev/null 2>&1; r=$?
    case "$r" in
      1) acc=1;;
      0) [ "$acc" = 1 ] || [ "$acc" = 3 ] || acc=0;;
      *) [ "$acc" = 1 ] || acc=3;;
    esac
  fi
  AP_ACC=$acc
  return "$acc"
}

apply_preload(){
  # 触摸预启动：HyperOS 在手指按下前就先把预加载任务拉起来，滑动更跟手，但常驻会占一部分 CPU。
  # 关掉只影响"预启动"这一层，触摸采样与帧率不受影响；键值是 JSON 字符串，写完回读比对。
  # 非 HyperOS 机型没有这个键：直接跳过，不改系统、不留快照。
  local key=touch_prestart_opt_config
  local val='{featureDisable:false,bgExceptionInterceptDisable:false,touchDownPreStartBlackList:[disable_all_package]}'
  AP_ACC=2
  case "$(gp_c ro.mi.os.version.name)$(gp_c ro.miui.ui.version.name)$(gp_c ro.mi.os.version.incremental)" in
    '')
      ap_item preload setting_sys "$key" "$val" 2 "本机不是 HyperOS，没有这个开关，未修改系统"
      ap_acc $?
      return "$AP_ACC";;
  esac
  # 原值可能是「系统里根本没有这个键」：用 null 落快照，还原时走 settings delete，
  # 否则快照为空 → snap_add 拒写 → 关闭开关/一键还原都没得还，键会残留在系统里。
  _pl_old=$(sget system "$key")
  [ -n "$_pl_old" ] || _pl_old=null
  snap_add preload setting_sys "$key" "$_pl_old"
  settings put system "$key" "$val" >/dev/null 2>&1
  ap_item preload setting_sys "$key" "$val" $?
  ap_acc $?
  log "apply preload: touch prestart blacklist -> disable_all"
  return "$AP_ACC"
}

apply_feature(){ # feature -> 0 已确认 / 1 失败 / 2 无适用项 / 3 未确认
  case "$1" in
    sf) apply_sf;; smart) apply_smart;; smarton) apply_smart_on;; debloat) apply_debloat;; walt) apply_walt;;
    services) apply_services;; keep) apply_keep;; dex) apply_dex;; logs) apply_logs;;
    game) apply_game;; cool) apply_cool;; blur) apply_blur;; preload) apply_preload;;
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
