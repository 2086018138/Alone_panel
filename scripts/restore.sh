#!/system/bin/sh
# Alone_panel - restore features from snapshots
#
# 返回码约定（本文件统一；cli.sh 只按它判定，禁止用“已写入”冒充“已还原”）：
#   0  已写入且回读确认等于期望值（sysfsmax 例外：判据为已交还温控，见 rst_verify）
#   1  写入失败；或写入后 3 轮轮询回读仍不等于期望值（真没落）
#   2  跳过：无快照 / 本机无该节点 / 快照值为无效原值，均未修改系统
#   3  已写入但回读不可判定（探针 p:/n:/e:，第 1 轮就停，不 sleep 不重试）——不是成功，不得计为已还原
#
# 计数：单次调用路径用 RST_OK/RST_SKIP/RST_FAIL/RST_UNSURE 自增；
#       全量路径的复核在独立进程里跑，计数改由 $RS_LOG 状态标记统计。
MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
. "$MODDIR/scripts/util.sh"
load_conf

RS_LOG=$BASE/restore.result.log
PEND=$SNAP/.pending

RST_OK=0
RST_SKIP=0
RST_FAIL=0
RST_UNSURE=0
# P7e 追加计数：verify_retry_saved = 靠轮询第 2/3 轮才确认的项（成功但第一次回读没跟上）；
# poll_fail = 三轮轮询全不等的项（真没落，计入 fail）。两者都必须是 ok / fail 的子集。
RST_RETRY=0
RST_POLLFAIL=0
RST_DETAIL=''
RST_KEEP=0
# pm 行撤销里「原本就禁用、无需写入」的条数：四态算 0，但文案不得说成「已恢复应用」
RST_NOOP=0
RST_NOOP_LINE=0

rst_counts_reset(){ RST_OK=0; RST_SKIP=0; RST_FAIL=0; RST_UNSURE=0; RST_RETRY=0; RST_POLLFAIL=0; }

# 逆序读取（写回按快照的逆序；不依赖 tac，避免 busybox/toybox 差异）
rst_rev(){ awk '{l[NR]=$0} END{for(i=NR;i>0;i--) print l[i]}' "$1" 2>/dev/null; }

# settings 写入：系统服务繁忙时会返回 "Failed transaction"，写入可能没生效；
# 这里写入后回读确认，不一致就等一会重试（最多 3 次）。
rst_put_setting(){ # namespace key value
  local _ns="$1" _key="$2" _v="$3" _i=0 _cur="" _wr=0 _readbad=0 _kind=setting_sys
  [ "$_ns" = secure ] && _kind=setting_sec
  [ "$_ns" = global ] && _kind=setting_global
  RST_PUT_UNSURE=0
  while [ "$_i" -lt 3 ]; do
    _wr=0
    if [ "$_v" = "null" ] || [ -z "$_v" ]; then
      settings delete "$_ns" "$_key" >/dev/null 2>&1 || _wr=1
    else
      settings put "$_ns" "$_key" "$_v" >/dev/null 2>&1 || _wr=1
    fi
    sleep 0.2
    _cur=$(sget "$_ns" "$_key")
    if [ "$_cur" = "$_v" ] || { [ -z "$_v" ] && [ "$_cur" = "null" ]; }; then return 0; fi
    # 写命令本身成功、但回读通道起不来：这是「问不出来」，不是「写没写进去」。
    # 记下来交给 rst_verify 判 2（probe_err），别在这里扣成失败。
    [ "$_wr" = 1 ] || { rst_probe_cmd "$_kind" "$_key" || _readbad=1; }
    _i=$((_i + 1))
  done
  [ "$_readbad" = 1 ] && { RST_PUT_UNSURE=1; return 1; }
  return 1
}

# ---- 写回单项（只写，不判定结果；结果由 rst_verify 回读决定）----
restore_line(){ # feature kind key value -> 0 已写入 / 1 写入失败 / 2 跳过
  local f="$1" k="$2" key="$3" v="$4" p op w h r cm
  RST_DETAIL=''
  RST_KEEP=0
  # 快照里若是命令失败输出（非法原值）则不写回系统，避免把垃圾值写进 settings
  case "$v" in
    cmd:*|*"Failure calling service"*|*"Failed transaction"*|*"Exception occurred"*|*"Permission Denial"*)
      log "restore skip invalid value: $f $key = [$v]"
      RST_DETAIL="快照为无效原值，未修改系统"
      return 2;;
  esac
  case "$k" in
    setting_sys|setting_sec|setting_global)
      ns=system; [ "$k" = setting_sec ] && ns=secure; [ "$k" = setting_global ] && ns=global
      if ! rst_put_setting "$ns" "$key" "$v"; then
        # 回读通道不可用时不判失败：写入动作已发出，交给 rst_verify 记「不可判定」
        if [ "${RST_PUT_UNSURE:-0}" = 1 ]; then RST_DETAIL="已发出写入，但回读通道不可用"
        else RST_DETAIL="settings 写入后回读不一致"; return 1; fi
      fi ;;
    prop)
      if [ -z "$v" ]; then prop_delete "$key"
      else case "$key" in persist.*) setprop "$key" "$v" 2>/dev/null;; *) $RP "$key" "$v" 2>/dev/null;; esac; fi ;;
    shares)
      [ -e "$key" ] || { RST_DETAIL="本机无该节点，未修改"; RST_KEEP=1; return 2; }
      # cpu.idle=1 的组被内核接管权重（钉成 3）并拒绝写 shares（EINVAL）：
      # 此时不写回，保留快照行，等 idle 关掉后再还原
      if [ "$(cat "${key%cpu.shares}cpu.idle" 2>/dev/null)" = 1 ]; then
        RST_DETAIL="cpu.idle=1 时内核接管权重（shares=3），本轮未写回"; RST_KEEP=1; return 2
      fi
      echo "$v" > "$key" 2>/dev/null || { RST_DETAIL="节点写入失败"; return 1; } ;;
    sysfs|idle|uclamp)
      [ -e "$key" ] || { RST_DETAIL="本机无该节点，未修改"; RST_KEEP=1; return 2; }
      echo "$v" > "$key" 2>/dev/null || { RST_DETAIL="节点写入失败"; return 1; } ;;
    sysfsmax)
      # 大核限频还原：写回硬件上限，交还温控管理
      [ -e "$key" ] || { RST_DETAIL="本机无该节点，未修改"; RST_KEEP=1; return 2; }
      cm=$(cat "${key%scaling_max_freq}cpuinfo_max_freq" 2>/dev/null)
      [ -n "$cm" ] || { RST_DETAIL="读不到 cpuinfo_max_freq，未修改"; RST_KEEP=1; return 2; }
      echo "$cm" > "$key" 2>/dev/null || { RST_DETAIL="节点写入失败"; return 1; } ;;
    pm)
      rst_pm_check "$key" "$v"; return $?;;
    appops)
      p=${key%/*}; op=${key#*/}
      cmd appops set "$p" "$op" "$v" >/dev/null 2>&1 ;;
    bucket)
      if [ "$v" = "5" ]; then cmd deviceidle whitelist +"$key" >/dev/null 2>&1;
      else am set-standby-bucket "$key" "$v" >/dev/null 2>&1; fi ;;
    wl)
      if [ "$v" = "1" ]; then cmd deviceidle whitelist +"$key" >/dev/null 2>&1; else cmd deviceidle whitelist -"$key" >/dev/null 2>&1; fi ;;
    displaymode)
      if [ "$v" = "null" ] || [ -z "$v" ]; then cmd display clear-user-preferred-display-mode >/dev/null 2>&1;
      else w=${v%x*}; h=${v#*x}; h=${h%@*}; r=${v#*@}; r=${r%.*}
        cmd display set-user-preferred-display-mode "$w" "$h" "$r" >/dev/null 2>&1; fi ;;
    matchpref)
      cmd display set-match-content-frame-rate-pref "$v" >/dev/null 2>&1 ;;
    logd)
      logcat -G "$v" >/dev/null 2>&1 ;;
    *)
      RST_DETAIL="未知类型 $k，未修改系统"; RST_KEEP=1; return 2 ;;
  esac
  return 0
}

# ---- 回读系统真值（只读；失败不得变成“值”）----
# 输出协议： v:<值> 读成功 ｜ n: 本机无此节点/无读取手段 ｜ e: 读取动作失败
rst_read_state(){ # kind key
  local k="$1" key="$2" out v ns p op
  case "$k" in
    setting_sys|setting_sec|setting_global)
      ns=system; [ "$k" = setting_sec ] && ns=secure; [ "$k" = setting_global ] && ns=global
      if out=$(sget "$ns" "$key"); then
        [ "$out" = null ] && out=''
        printf 'v:%s' "$out"
      else
        printf 'e:'
      fi ;;
    prop) prop_read_state "$key" ;;
    sysfs|shares|idle|uclamp)
      [ -e "$key" ] || { printf 'n:'; return 0; }
      out=$(cat "$key" 2>/dev/null) || { printf 'e:'; return 0; }
      printf 'v:%s' "$(printf '%s' "$out" | tr -d ' \t\r\n')" ;;
    sysfsmax)
      [ -e "$key" ] || { printf 'n:'; return 0; }
      out=$(cat "$key" 2>/dev/null) || { printf 'e:'; return 0; }
      v=$(cat "${key%scaling_max_freq}cpuinfo_max_freq" 2>/dev/null) || { printf 'e:'; return 0; }
      out=$(printf '%s' "$out" | tr -d ' \t\r\n')
      v=$(printf '%s' "$v" | tr -d ' \t\r\n')
      [ -n "$out" ] && [ -n "$v" ] || { printf 'e:'; return 0; }
      if [ "$out" = "$v" ]; then printf 'v:EQ%s' "$out"; else printf 'v:NE%s' "$out"; fi ;;
    pm) pm_read_state "$key" ;;
    appops) p=${key%/*}; op=${key#*/}; appops_probe "$p" "$op" ;;
    wl) wl_read_state "$key" ;;
    bucket) bucket_read_state "$key" ;;
    displaymode) display_mode_state ;;
    matchpref) matchpref_state ;;
    logd) logd_state ;;
    *) printf 'n:' ;;
  esac
}

# 期望值归一：写回语义下 null 与空串是同一件事
rst_expect(){ # kind value
  case "$1" in
    # settings 删除后的真值：rst_read_state 把 settings get 的 "null" 归一成空串，
    # 所以期望值也必须把 null 归一成空串，否则 min_refresh_rate 这类「原值不存在」
    # 的快照行永远对不上（3 轮轮询仍不等 → 误判 fail）。
    setting_sys|setting_sec|setting_global) case "$2" in ''|null) printf '';; *) printf '%s' "$2";; esac ;;
    displaymode) case "$2" in ''|null) printf 'null';; *) printf '%s' "$2";; esac ;;
    # appops 快照里可能存着旧版留下的「allow;」（当初 appops_mode 没剥尾部 "; time=+1d"），
    # 回读侧现在统一归一成 allow，期望值必须同样归一，否则永远是假失败。
    appops) appops_norm "$2" ;;
    *) printf '%s' "$2" ;;
  esac
}

# 探针三态包装：v:/n: 原样透传；e: 再问一次底层命令能不能跑，能跑就是解析失败
rst_probe(){ # kind key -> v:<值> | n: | e: | p:
  local st
  st=$(rst_read_state "$1" "$2")
  case "$st" in
    v:*|n:*) printf '%s' "$st" ;;
    e:*) if rst_probe_cmd "$1" "$2"; then printf 'p:'; else printf 'e:'; fi ;;
    *) printf 'p:' ;;
  esac
}

# ---- 回读判定（三态）：0 读到且相等 / 1 读到但不相等 / 2 不可判定 ----
# 判据只描述「这次探针的结果」，不掺写入历史；2 是「问不出来」，不是「没写进去」。
# RST_REASON：probe_err（命令跑不起来）／parse_fail（输出解析不了）／no_reader（本机无读取通道）
#             ／（值不等不再进 reason：P7e 起由 3 轮轮询判 fail，见 rst_poll_eq）
rst_verify(){ # kind key expected -> 0|1|2
  local k="$1" key="$2" v="$3" st cur exp
  RST_REASON=''
  st=$(rst_probe "$k" "$key")
  case "$st" in
    n:*) RST_REASON=no_reader; RST_DETAIL="已写入，但本机无读取通道，无法确认"; return 2;;
    e:*) RST_REASON=probe_err;  RST_DETAIL="已写入，但探针命令执行失败，无法确认"; return 2;;
    p:*) RST_REASON=parse_fail; RST_DETAIL="已写入，但回读输出无法解析，无法确认"; return 2;;
  esac
  cur=${st#v:}
  if [ "$k" = sysfsmax ]; then
    # Q1 口径：判据 = scaling_max_freq == cpuinfo_max_freq（已交还温控）。
    # 值不等说明温控/驱动另行钳制，仍属于“交还动作已被接受”，不得记未确认或失败。
    case "$cur" in
      EQ*) RST_DETAIL="已交还温控管理｜当前:${cur#EQ}，原值由系统重算";;
      NE*) RST_DETAIL="已交还温控管理｜当前:${cur#NE}（温控/驱动另行钳制，未到硬件上限），原值由系统重算";;
      *)   RST_DETAIL="已交还温控管理，原值由系统重算";;
    esac
    return 0
  fi
  exp=$(rst_expect "$k" "$v")
  if [ "$cur" = "$exp" ]; then
    RST_DETAIL="已写入并回读确认=$cur"
    return 0
  fi
  # 读到但不等于期望：reason 枚举只留探针三种，值不等不是「问不出来」，不写 reason
  RST_REASON=''
  RST_DETAIL="已写入但回读为「$cur」，期望「$exp」"
  return 1
}

# ---- pm 行撤销（debloat / services；判据只看 pm 回读，不信配置）----
# 快照原值 v=1：打开精简前是启用 → 撤销 = pm enable --user 0
#   · 回读 pm list packages -d 不含该包 → 0（实际启用成功，或本来就没被禁）
#   · 仍出现在禁用列表           → 1（失败：已重试，系统没接受）
# 快照原值 v=0：打开精简前就已禁用（我们的禁用是空操作）→ 撤销不写入，0 + RST_NOOP_LINE=1
#   文案只写「原状态即禁用，撤销无需改动」，绝不写「已恢复应用」。
# 包未安装 → 2 且 RST_KEEP=1（保留快照行，装回来还能重试）
# pm 读不到 → 3（未确认，不当作成功）
rst_pm_check(){ # pkg value -> 0/1/2/3；设置 RST_DETAIL / RST_KEEP / RST_NOOP_LINE
  local p="$1" v="$2" st cur i=0
  RST_DETAIL=''
  RST_KEEP=0
  RST_NOOP_LINE=0
  st=$(pm_read_state "$p")
  case "$st" in
    v:absent)
      RST_DETAIL="包未安装或已卸载，未修改系统"
      RST_KEEP=1
      return 2;;
    e:*)
      RST_DETAIL="pm 状态读取失败，无法确认"
      return 3;;
  esac
  cur=${st#v:}
  if [ "$v" = "0" ]; then
    if [ "$cur" = "0" ]; then
      RST_DETAIL="原状态即禁用，撤销无需改动（未写入系统）"
    else
      RST_DETAIL="原状态即禁用，当前为启用（非本模块所改），未写入系统"
    fi
    RST_NOOP_LINE=1
    return 0
  fi
  if [ "$cur" = "1" ]; then
    RST_DETAIL="已启用（回读确认，无需写入）"
    return 0
  fi
  while [ "$i" -lt 2 ]; do
    i=$((i + 1))
    pm enable --user 0 "$p" >/dev/null 2>&1
    sleep 0.2
    st=$(pm_read_state "$p")
    case "$st" in
      v:1)
        # pm enable 只把包移出禁用列表，不会清 force-stop 留下的 stopped 标记
        # （本机没有 cmd package set-stopped-state，disable-user→enable 也不清）。
        # 标记在时隐式广播/后台自启仍会被拦，得等系统显式拉起一次才恢复，所以文案要写明。
        case "$(dumpsys package "$p" 2>/dev/null | grep -m1 -o 'stopped=true')" in
          stopped=true) RST_DETAIL="已启用并回读确认（系统仍带 stopped 标记：隐式广播要等系统重新拉起后才恢复）"
                        RST_STOPPED=$(( ${RST_STOPPED:-0} + 1 ));;
          *) RST_DETAIL="已启用并回读确认（不在禁用列表）";;
        esac
        return 0;;
      v:absent)
        RST_DETAIL="已发出启用，但包已不存在，无法确认"
        return 3;;
      e:*)
        RST_DETAIL="已发出启用，但 pm 回读失败，无法确认"
        return 3;;
    esac
    [ "$i" -lt 2 ] && sleep 0.6
  done
  RST_DETAIL="已发出启用，仍出现在禁用列表（未生效）"
  return 1
}

# ---- 写入后的回读轮询（P7e）----
# 写完立刻回读会被系统服务的事务延迟骗到：这次 3 轮 × 0.3s 覆盖那个窗口。
# 返回 0 已相等（RST_SAVED=1 表示是第 2/3 轮才相等，即「轮询救活」）
#      1 三轮全不等（真没落；RST_DETAIL 记 1st/2nd/3rd，互异则 RST_OSC=1）
#      2 探针不可信（p:/n:/e: 立刻停：不 sleep、不重试、永不判 fail）
rst_poll_sleep(){ # 0.3s：busybox sleep 支持小数，Android 自带 sleep 不支持
  [ -x "$OP_BB" ] && { "$OP_BB" sleep 0.3 2>/dev/null; return 0; }
  sleep 1
}
rst_poll_eq(){ # kind key expected -> 0|1|2
  local k="$1" key="$2" v="$3" i=0 st cur exp r1='' r2='' r3=''
  RST_SAVED=0
  RST_OSC=0
  exp=$(rst_expect "$k" "$v")
  while [ "$i" -lt 3 ]; do
    i=$((i + 1))
    st=$(rst_probe "$k" "$key")
    case "$st" in
      p:*) RST_REASON=parse_fail; RST_DETAIL="第${i}轮回读输出无法解析，停止轮询（未判失败）"; return 2;;
      n:*) RST_REASON=no_reader;  RST_DETAIL="第${i}轮本机无读取通道，停止轮询（未判失败）"; return 2;;
      e:*) RST_REASON=probe_err;  RST_DETAIL="第${i}轮探针命令执行失败，停止轮询（未判失败）"; return 2;;
    esac
    cur=${st#v:}
    if [ "$k" = sysfsmax ]; then
      case "$cur" in
        EQ*) RST_DETAIL="已交还温控管理｜当前:${cur#EQ}，原值由系统重算";;
        NE*) RST_DETAIL="已交还温控管理｜当前:${cur#NE}（温控/驱动另行钳制，未到硬件上限），原值由系统重算";;
        *)   RST_DETAIL="已交还温控管理，原值由系统重算";;
      esac
      return 0
    fi
    if [ "$cur" = "$exp" ]; then
      if [ "$i" -gt 1 ]; then
        RST_SAVED=1
        RST_DETAIL="已写入，第${i}轮轮询回读确认=$cur"
      else
        RST_DETAIL="已写入并回读确认=$cur"
      fi
      return 0
    fi
    case "$i" in
      1) r1=$cur;;
      2) r2=$cur;;
      3) r3=$cur;;
    esac
    [ "$i" -lt 3 ] && rst_poll_sleep
  done
  RST_REASON=''
  RST_DETAIL="已写入，3 轮轮询仍不等：1st=${r1:-空} 2nd=${r2:-空} 3rd=${r3:-空}"
  if [ "$r1" != "$r2" ] || [ "$r2" != "$r3" ]; then
    RST_OSC=1
    RST_DETAIL="${RST_DETAIL}｜oscillating=1（三轮读数互异）"
  fi
  return 1
}

# ---- 写一项 + 回读判定（单项路径主入口）----
# 属性类：除 persist.* 之外，模块改的都是运行时内存值（restart 即由系统按 build.prop / vendor.prop
# 恢复原值）。这类项写回不生效只能算"重启后恢复"，不能算还原失败，更不能拿来挡住卸载。
rst_prop_reboot_only(){ # kind key -> 0=属于"重启即恢复"的属性项
  [ "$1" = prop ] || return 1
  case "$2" in persist.*) return 1;; esac
  return 0
}

# rst_verify 的三态在这里落到四态出口（0 ok / 1 fail / 2 skip / 3 unverified）：
# 3 里仍保留 [reason=…]，枚举只有 probe_err / parse_fail / no_reader 三种（都指「探针问不出来」）。
rst_line_verify(){ # feature kind key value -> 0/1/2/3，并累计计数
  local f="$1" k="$2" key="$3" v="$4" rc st cur exp
  RST_SAVED=0
  RST_OSC=0
  RST_REASON=''
  # 预检：写之前就回读等于快照原值 → ok 且不动系统（这条不是「已写入」，文案照实写）
  if [ "$k" != pm ]; then
    st=$(rst_probe "$k" "$key")
    case "$st" in
      v:*)
        cur=${st#v:}
        exp=$(rst_expect "$k" "$v")
        if [ "$k" = sysfsmax ]; then
          case "$cur" in
            EQ*) RST_DETAIL="写前已等于硬件上限（${cur#EQ}），未写入系统"
                 rs_line ok "$f" "$key" "$RST_DETAIL"
                 RST_OK=$((RST_OK + 1)); return 0;;
          esac
        elif [ "$cur" = "$exp" ]; then
          RST_DETAIL="写前已相等（$cur），未写入系统"
          rs_line ok "$f" "$key" "$RST_DETAIL"
          RST_OK=$((RST_OK + 1)); return 0
        fi;;
    esac
  fi
  restore_line "$f" "$k" "$key" "$v"; rc=$?
  case "$rc" in
    2) rs_line skip "$f" "$key" "${RST_DETAIL:-无快照值/本机不支持，未修改系统}"
       RST_SKIP=$((RST_SKIP + 1)); return 2;;
    1) if rst_prop_reboot_only "$k" "$key"; then
         rs_line skip "$f" "$key" "属性为运行时值，写回未生效；重启后自动恢复原值"
         printf '%s\t%s\n' "$k" "$key" >> "$SNAP/.$f.drops" 2>/dev/null
         RST_SKIP=$((RST_SKIP + 1)); return 2
       fi
       rs_line fail "$f" "$key" "${RST_DETAIL:-写入失败}"
       RST_FAIL=$((RST_FAIL + 1)); return 1;;
  esac
  # pm 行在 rst_pm_check 里已完成「写入 + 回读判定」（判据不同：仍被禁用 = 1），
  # 不再走通用 rst_verify，否则会把「启用失败」错记成未确认。
  if [ "$k" = pm ]; then
    if [ "$rc" = 0 ]; then
      rs_line ok "$f" "$key" "$RST_DETAIL"
      RST_OK=$((RST_OK + 1))
      [ "${RST_NOOP_LINE:-0}" = 1 ] && RST_NOOP=$((RST_NOOP + 1))
      return 0
    fi
    rs_line unverified "$f" "$key" "${RST_DETAIL:-已写入但回读未确认}"
    RST_UNSURE=$((RST_UNSURE + 1))
    return 3
  fi
  rst_poll_eq "$k" "$key" "$v"; _pr=$?
  case "$_pr" in
    0) rs_line ok "$f" "$key" "$RST_DETAIL"
       RST_OK=$((RST_OK + 1))
       [ "$RST_SAVED" = 1 ] && RST_RETRY=$((RST_RETRY + 1))
       return 0;;
    1) rs_line fail "$f" "$key" "$RST_DETAIL"
       RST_FAIL=$((RST_FAIL + 1))
       RST_POLLFAIL=$((RST_POLLFAIL + 1))
       return 1;;
    *) rs_line unverified "$f" "$key" "${RST_DETAIL:-已写入但回读未确认} [reason=${RST_REASON:-unknown}]"
       RST_UNSURE=$((RST_UNSURE + 1)); return 3;;
  esac
}

rs_line(){ # status feature key detail
  printf '[%s]\t%s\t%s\t%s\t%s\n' "$(date '+%m-%d %H:%M:%S')" "$1" "$2" "$3" "$4" >> "$RS_LOG" 2>/dev/null
}

# 从 .kv 中删掉已解决的 (kind,key) 行；其余行按原样输出（4 列 TAB 结构不变）
rst_snap_prune(){ # file listfile
  local file="$1" list="$2"
  [ -s "$list" ] || return 0
  [ -f "$file" ] || return 0
  awk -F'\t' 'NR==FNR{rm[$1"\t"$2]=1; next} !(($2"\t"$3) in rm){print $0}' "$list" "$file" > "$file.tmp" 2>/dev/null \
    && mv "$file.tmp" "$file" 2>/dev/null
}

# ---- 一次性还原单个功能（面板单项还原 / svc|deb|game remove 走这里）----
restore_feature(){ # feature -> 0 全部确认 / 1 有失败 / 2 无快照或全部跳过 / 3 有未确认
  local f="$1" file="$SNAP/$1.kv" rev="$SNAP/.$1.rev" oks="$SNAP/.$1.oks" drops="$SNAP/.$1.drops"
  local ff k key v rc any=0 nfail=0 nuns=0 nskip=0
  RST_NOOP=0
  if [ ! -f "$file" ]; then
    log "restore $f: no snapshot"
    # 没有快照不等于「系统没被改过」：开关关掉时配置已经置 0，这里必须按功能语义交还，
    # 否则面板显示已关、系统还停在模块写过的状态（刷新率锁档、组件禁用、日志 tag 静默）。
    feat_release_semantic "$f"; rc=$?
    case "$rc" in
      0) rs_line ok "$f" "-" "无快照，已按功能语义交还系统"; RST_OK=$((RST_OK + 1)); return 0;;
      1) rs_line fail "$f" "-" "无快照，交还系统后回读仍未确认"; RST_FAIL=$((RST_FAIL + 1)); return 1;;
      *) rs_line skip "$f" "-" "无快照，本机没有需要交还的残留"; RST_SKIP=$((RST_SKIP + 1)); return 2;;
    esac
  fi
  if ! rst_rev "$file" > "$rev" || [ ! -s "$rev" ]; then
    log "restore $f: snapshot unreadable"
    feat_release_semantic "$f"; rc=$?
    case "$rc" in
      0) rs_line ok "$f" "-" "快照读不出来，已按功能语义交还系统"; RST_OK=$((RST_OK + 1));;
      1) rs_line fail "$f" "-" "快照读不出来，交还系统后回读仍未确认"; RST_FAIL=$((RST_FAIL + 1));;
      *) rs_line skip "$f" "-" "快照读取失败，本机没有需要交还的残留"; RST_SKIP=$((RST_SKIP + 1));;
    esac
    rm -f "$rev"
    return "$rc"
  fi
  if [ "$f" = dex ]; then
    # 旧快照是 shares 在前；idle 没先交还 0 时 shares 写入必 EINVAL，这里统一改成 idle 优先
    { awk -F'\t' '$2=="idle"' "$rev" 2>/dev/null; awk -F'\t' '$2!="idle"' "$rev" 2>/dev/null; } > "$rev.ord" 2>/dev/null
    [ -s "$rev.ord" ] && mv "$rev.ord" "$rev" 2>/dev/null || rm -f "$rev.ord" 2>/dev/null
  fi
  : > "$oks"; : > "$drops"
  while IFS="$TAB" read -r ff k key v; do
    [ -n "$k" ] || continue
    any=$((any + 1))
    rst_line_verify "$ff" "$k" "$key" "$v"; rc=$?
    case "$rc" in
      0) printf '%s\t%s\n' "$k" "$key" >> "$oks" ;;
      1) nfail=$((nfail + 1)) ;;
      3) nuns=$((nuns + 1)) ;;
      *) nskip=$((nskip + 1))
         # 本机无该节点可稍后重试（保留行）；无效原值重试无意义（丢弃该行）
         [ "$RST_KEEP" = 1 ] || printf '%s\t%s\n' "$k" "$key" >> "$drops" ;;
    esac
  done < "$rev"
  rm -f "$rev"
  rst_snap_prune "$file" "$oks"
  rst_snap_prune "$file" "$drops"
  rm -f "$oks" "$drops"
  [ -s "$file" ] || rm -f "$file"
  if [ "$any" -eq 0 ]; then
    log "restore $f: empty snapshot"
    feat_release_semantic "$f"; rc=$?
    case "$rc" in
      0) rs_line ok "$f" "-" "快照为空，已按功能语义交还系统"; RST_OK=$((RST_OK + 1)); return 0;;
      1) rs_line fail "$f" "-" "快照为空，交还系统后回读仍未确认"; RST_FAIL=$((RST_FAIL + 1)); return 1;;
      *) rs_line skip "$f" "-" "快照为空，本机没有需要交还的残留"; RST_SKIP=$((RST_SKIP + 1)); return 2;;
    esac
  fi
  # smart 与 sf 共用那 5 个降帧闸，原值只存在 sf.kv 里：单独关 smart 且 sf 没开时，
  # 必须把这批闸按 sf.kv 归还，否则「smart 已关闭」但系统实际还是恒刷。
  # 一键还原时 sf 会随后自己归还，这里用 F_SF 判一次避免重复写同一批值。
  if [ "$f" = smart ] && [ "${F_SF:-0}" != 1 ]; then
    SMART_QUIET=1 smart_gate_shared 0 all
    log "restore smart: shared idle gates returned by sf.kv (sf off)"
  fi
  log "restore $f: ok=$RST_OK skip=$RST_SKIP fail=$RST_FAIL unverified=$RST_UNSURE verify_retry_saved=$RST_RETRY poll_fail=$RST_POLLFAIL (this feature: any=$any)"
  [ "$nfail" -gt 0 ] && return 1
  [ "$nuns" -gt 0 ] && return 3
  if [ "$any" -gt 0 ] && [ "$nskip" -ge "$any" ]; then
    # 每一行都因为「本机无该节点」被跳过：系统可能仍停在旧状态，同样按语义交还一次
    feat_release_semantic "$f"; rc=$?
    case "$rc" in
      0) rs_line ok "$f" "-" "快照项全部跳过，已按功能语义交还系统"; RST_OK=$((RST_OK + 1)); return 0;;
      1) rs_line fail "$f" "-" "快照项全部跳过，交还系统后回读仍未确认"; RST_FAIL=$((RST_FAIL + 1)); return 1;;
      *) return 2;;
    esac
  fi
  return 0
}

restore_pkg(){ # feature pkg -> 同上返回码
  local f="$1" p="$2" file="$SNAP/$1.kv" rev="$SNAP/.pkg.rev" oks="$SNAP/.pkg.oks" drops="$SNAP/.pkg.drops"
  local ff k key v rc any=0 nfail=0 nuns=0 nskip=0
  RST_NOOP=0
  if [ ! -f "$file" ]; then
    rs_line skip "$f" "$p" "无快照，未修改系统"
    RST_SKIP=$((RST_SKIP + 1))
    return 2
  fi
  snap_lines_pkg "$f" "$p" > "$rev" 2>/dev/null
  if [ ! -s "$rev" ]; then
    rm -f "$rev"
    rs_line skip "$f" "$p" "无该应用快照，未修改系统"
    RST_SKIP=$((RST_SKIP + 1))
    return 2
  fi
  : > "$oks"; : > "$drops"
  while IFS="$TAB" read -r ff k key v; do
    [ -n "$k" ] || continue
    any=$((any + 1))
    rst_line_verify "$ff" "$k" "$key" "$v"; rc=$?
    case "$rc" in
      0) printf '%s\t%s\n' "$k" "$key" >> "$oks" ;;
      1) nfail=$((nfail + 1)) ;;
      3) nuns=$((nuns + 1)) ;;
      *) nskip=$((nskip + 1))
         [ "$RST_KEEP" = 1 ] || printf '%s\t%s\n' "$k" "$key" >> "$drops" ;;
    esac
  done < "$rev"
  rm -f "$rev"
  rst_snap_prune "$file" "$oks"
  rst_snap_prune "$file" "$drops"
  rm -f "$oks" "$drops"
  [ -s "$file" ] || rm -f "$file"
  log "restore $f: $p ok=$RST_OK skip=$RST_SKIP fail=$RST_FAIL unverified=$RST_UNSURE verify_retry_saved=$RST_RETRY poll_fail=$RST_POLLFAIL"
  [ "$nfail" -gt 0 ] && return 1
  [ "$nuns" -gt 0 ] && return 3
  [ "$any" -gt 0 ] && [ "$nskip" -ge "$any" ] && return 2
  return 0
}

# 刷新率交还系统：删掉模块可能写过的所有刷新率键，让系统回到自适应默认档
rst_sf_release(){
  local _rc=0
  # 六键 + display 用户指定模式 + 内容帧率匹配 + 10 条降帧闸，一次交还；
  # 判据也统一放在 feat_release_semantic 里（峰值还挂着具体值就判没交还）。
  feat_release_semantic sf; _rc=$?
  conf_set SF_RATE auto
  load_conf
  return $_rc
}

# ---- 不依赖快照的语义交还（单项开关关掉时用这里）-----------------------
# 为什么必须有：单项还原只按快照逐行写回，快照缺失/被剪空时原来直接 return 2
# （"未修改系统"），而调用方已经把这个开关的配置置成 0 —— 结果就是面板显示已关、
# 系统还停在模块写过的状态（用户看到的就是「刷新率关了还锁 90」「游戏关了还锁上限」）。
# 这里按功能语义直接复位，判据一律取回读真值；只在「确实有残留」时才动系统。
#   返回 0 = 已交还（回读确认）  1 = 交还失败/未确认  2 = 本机没有可交还的残留
feat_release_semantic(){
  local f="$1" _d _ap _cur _hw _v _n _p _k _t _lst _dl _line _onv _offv _curv
  case "$f" in
    sf)
      # ① 钉在系统 settings 里的档位：六键 + display 用户模式 + 内容帧率匹配
      refresh_release_all >/dev/null 2>&1
      # ② 降帧闸（10 条 prop）：当前值还是「关闸值」的，按「放开值」写回去。
      #    没有快照时这是唯一能恢复的办法；否则「刷新率已关」但自适应降帧还是被关着。
      for _line in $SF_GATE_ON; do
        _k=${_line%%:*}; _onv=${_line#*:}
        _offv=$(printf '%s\n' "$SF_GATE_OFF" | grep -F "${_k}:" | head -1); _offv=${_offv#*:}
        [ -n "$_offv" ] || continue
        _curv=$(getprop "$_k" 2>/dev/null)
        [ -n "$_curv" ] || continue
        [ "$_curv" = "$_offv" ] || continue
        case "$_k" in
          # persist.*：真的落盘，必须 setprop；vendor.display.*：setprop 可写、重启回默认；
          # ro.* / debug.*：只能靠 resetprop 盖住，没有 resetprop 就跳过（重启自回落）
          persist.*|vendor.display.*) setprop "$_k" "$_onv" 2>/dev/null ;;
          *) [ -x "$RP" ] && "$RP" "$_k" "$_onv" >/dev/null 2>&1 ;;
        esac
      done
      _v=$(settings get system peak_refresh_rate 2>/dev/null)
      case "$_v" in ''|null) return 0;; *) return 1;; esac ;;
    game|cool)
      # 上限只解除「记录里是我们自己写的那个值」：温控压得更低时不往上抬，交还 mi_thermald
      _n=0
      for _d in "$CPUD_BIG" "$CPUD_MID"; do
        case "$_d" in "$CPUD_BIG") _ap="$BASE/cap6.applied";; *) _ap="$BASE/cap0.applied";; esac
        _cur=$(cat "$_d/scaling_max_freq" 2>/dev/null)
        _hw=$(cat "$_d/cpuinfo_max_freq" 2>/dev/null)
        _v=$(cat "$_ap" 2>/dev/null)
        if [ -n "$_v" ] && [ "$_cur" = "$_v" ] && [ -n "$_hw" ] && [ "$_hw" -gt "$_cur" ] 2>/dev/null; then
          echo "$_hw" > "$_d/scaling_max_freq" 2>/dev/null
          _n=$((_n + 1))
        fi
        rm -f "$_ap" 2>/dev/null
      done
      [ "$_n" -gt 0 ] && return 0
      return 2 ;;
    logs)
      # 日志静默写在 persist.* 属性上，持久化存储里的值会随下次开机复活，必须两边一起清
      _n=0
      for _t in $LOG_TAGS; do
        _k="persist.log.tag.$_t"
        if [ -n "$(getprop "$_k" 2>/dev/null)" ] || [ -n "$(persist_read "$_k" 2>/dev/null)" ]; then
          prop_delete "$_k"; _n=$((_n + 1))
        fi
      done
      [ "$_n" -gt 0 ] && return 0
      return 2 ;;
    debloat|services)
      case "$f" in debloat) _lst="$DEBLOAT_PKGS";; *) _lst="$SERVICES_PKGS";; esac
      _dl=$(pm list packages -d 2>/dev/null)
      _n=0
      for _p in $_lst; do
        case "$_dl" in
          *"package:$_p"*)
            pm enable "$_p" >/dev/null 2>&1
            case "$(pm list packages -e 2>/dev/null)" in
              *"package:$_p"*) _n=$((_n + 1));;
            esac ;;
        esac
      done
      [ "$_n" -gt 0 ] && return 0
      return 2 ;;
    *) return 2 ;;
  esac
}

# ---- 全量还原（写回）----
# 只负责写：每一项都登记到 $PEND 等复核（不再有“按类型直接记成功”的分支）。
restore_all_write(){
  local f file rev ff k key v rc srcf _wd=0 _th=0 _n
  : > "$PEND" 2>/dev/null
  # 总行数先数出来，面板/APP 才能显示「第 N / 共 M 项」而不是干等一个「还原进行中」。
  RST_TOTAL=0
  for f in game cool cpufreq logs dex keep services walt debloat smart sf blur preload; do
    [ -f "$SNAP/$f.kv" ] || continue
    _n=$(awk 'END{print NR}' "$SNAP/$f.kv" 2>/dev/null)
    case "$_n" in ''|*[!0-9]*) _n=0 ;; esac
    RST_TOTAL=$((RST_TOTAL + _n))
  done
  rst_job_progress write 0 "$RST_TOTAL" "正在逐项写回原值"
  for f in game cool cpufreq logs dex keep services walt debloat smart sf blur preload; do
    file="$SNAP/$f.kv"
    if [ ! -f "$file" ]; then
      log "restore $f: no snapshot"
      # 刷新率是"钉在系统里"的设置：没有快照也不能放过，否则峰值/下限会停在
      # 模块写过的 90Hz 上，面板上看着还原了、屏幕还是 90。这里直接交还系统默认。
      if [ "$f" = sf ]; then
        rst_sf_release && { rs_line ok "$f" "-" "无快照，已交还系统默认"; RST_OK=$((RST_OK + 1)); } \
          || { rs_line skip "$f" "-" "无快照，交还系统失败"; RST_SKIP=$((RST_SKIP + 1)); }
        continue
      fi
      rs_line skip "$f" "-" "无快照，未还原"
      continue
    fi
    rev="$SNAP/.$f.rev"
    if ! rst_rev "$file" > "$rev" || [ ! -s "$rev" ]; then
      cp "$file" "$rev" 2>/dev/null
      [ -s "$rev" ] || { rm -f "$rev"; rs_line skip "$f" "-" "快照读取失败，未还原"; continue; }
    fi
    : > "$SNAP/.$f.drops"
    # dex 写回顺序固定为 idle → shares → uclamp：cpu.idle=1 时内核把 shares 钉成 3
    # 并拒绝写入（EINVAL），必须先按快照把 idle 交还 0，shares 才写得进去。
    srcf="$rev"
    if [ "$f" = dex ]; then
      srcf="$SNAP/.$f.ord"
      { awk -F'\t' '$2=="idle"' "$rev" 2>/dev/null; awk -F'\t' '$2!="idle"' "$rev" 2>/dev/null; } > "$srcf" 2>/dev/null
      [ -s "$srcf" ] || srcf="$rev"
    fi
    while IFS="$TAB" read -r ff k key v; do
      [ -n "$k" ] || continue
      restore_line "$ff" "$k" "$key" "$v"; rc=$?
      _wd=$((_wd + 1))
      # 每 8 行报一次进度：写盘频率太高会自己拖慢还原，太低又看不出在动。
      if [ $((_wd % 8)) -eq 0 ]; then
        rst_job_progress write "$_wd" "$RST_TOTAL" "正在写回：$ff / $key"
      fi
      if [ "$k" = pm ]; then
        # pm 行自带回读判定（rst_pm_check）：0 直接记确认并登记清理，1 记失败，
        # 2 跳过（RST_KEEP=1 的行保留，如包已卸载），3 进 PEND 等复核进程重试。
        case "$rc" in
          0) rs_line ok "$f" "$key" "$RST_DETAIL"
             printf '%s\t%s\n' "$k" "$key" >> "$SNAP/.$f.oks" 2>/dev/null
             [ "${RST_NOOP_LINE:-0}" = 1 ] && RST_NOOP=$((RST_NOOP + 1)) ;;
          1) rs_line fail "$f" "$key" "${RST_DETAIL:-写入失败}" ;;
          2) rs_line skip "$f" "$key" "${RST_DETAIL:-本机无适用项，未改动}"
             [ "$RST_KEEP" = 1 ] || printf '%s\t%s\n' "$k" "$key" >> "$SNAP/.$f.drops" ;;
          *) printf '%s\t%s\t%s\t%s\n' "$f" "$k" "$key" "$v" >> "$PEND" 2>/dev/null ;;
        esac
      else
        case "$rc" in
          1) rs_line fail "$f" "$key" "${RST_DETAIL:-写入失败}" ;;
          2) rs_line skip "$f" "$key" "${RST_DETAIL:-本机无适用项，未改动}"
             [ "$RST_KEEP" = 1 ] || printf '%s\t%s\n' "$k" "$key" >> "$SNAP/.$f.drops" ;;
          *) printf '%s\t%s\t%s\t%s\n' "$f" "$k" "$key" "$v" >> "$PEND" 2>/dev/null ;;
        esac
      fi
      # 节流：连续大量 settings/pm/appops 写入会把系统服务打满，导致后续事务失败。
      # 原来每行都 sleep 0.3，条目上百时纯等就 30 秒起步（小米13 上整条还原要几分钟，
      # 用户看到的就是「一直卡在还原中」）。改成每 2 行让 0.2 秒，间隔足够、总时长砍大半。
      case "$k" in
        setting_sys|setting_sec|appops|wl|pm|bucket|displaymode|matchpref|logd)
          _th=$((_th + 1))
          [ $((_th % 2)) -eq 0 ] && sleep 0.2 ;;
      esac
    done < "$srcf"
    [ "$srcf" = "$rev" ] || rm -f "$srcf" 2>/dev/null
    rm -f "$rev"
  done
  rst_job_progress verify "$_wd" "$RST_TOTAL" "写回完成，开始独立进程复核"
  log "restore: write pass done, pending=$(wc -l < "$PEND" 2>/dev/null | tr -d ' ')"
}

# ---- 复核一轮（必须独立进程执行：同一进程里连续大量系统命令后 binder 事务会失败）----
# 通过的项写到 $SNAP/.<feature>.oks，供最后按行清理快照。
rst_verify_pass(){
  local ok=0 f k key v _rc
  : > "$PEND.next" 2>/dev/null
  [ -f "$PEND" ] || { echo 0; return 0; }
  while IFS="$TAB" read -r f k key v; do
    [ -n "$k" ] || continue
    if [ "$k" = pm ]; then
      rst_pm_check "$key" "$v"; _rc=$?
      if [ "$_rc" = 0 ]; then
        rs_line ok "$f" "$key" "$RST_DETAIL"
        printf '%s\t%s\n' "$k" "$key" >> "$SNAP/.$f.oks" 2>/dev/null
        [ "${RST_NOOP_LINE:-0}" = 1 ] && RST_NOOP=$((RST_NOOP + 1))
        ok=$((ok + 1))
      elif [ "$_rc" = 1 ]; then
        # 已重试仍被禁用：失败，不再留到下一轮复核（与单项路径同一判据）
        rs_line fail "$f" "$key" "$RST_DETAIL"
      else
        printf '%s\t%s\t%s\t%s\n' "$f" "$k" "$key" "$v" >> "$PEND.next" 2>/dev/null
      fi
      continue
    fi
    # P7e：复核同样走 3 轮轮询——写到落有延迟，单次回读会误判成未确认；
    # 三轮仍不等就是真没落（fail），只有探针问不出来才留到下一轮。
    rst_poll_eq "$k" "$key" "$v"; _vr=$?
    case "$_vr" in
      0) rs_line ok "$f" "$key" "$RST_DETAIL"
         printf '%s\t%s\n' "$k" "$key" >> "$SNAP/.$f.oks" 2>/dev/null
         ok=$((ok + 1));;
      1) if rst_prop_reboot_only "$k" "$key"; then
           rs_line skip "$f" "$key" "属性为运行时值，写回未生效；重启后自动恢复原值"
           printf '%s\t%s\n' "$k" "$key" >> "$SNAP/.$f.drops" 2>/dev/null
         else
           rs_line fail "$f" "$key" "$RST_DETAIL"
         fi;;
      *) printf '%s\t%s\t%s\t%s\n' "$f" "$k" "$key" "$v" >> "$PEND.next" 2>/dev/null;;
    esac
  done < "$PEND"
  mv "$PEND.next" "$PEND" 2>/dev/null
  echo "$ok"
}

# ---- 对仍未通过的项补写（独立进程）----
rst_reapply(){
  local f k key v n=0
  [ -f "$PEND" ] || return 0
  while IFS="$TAB" read -r f k key v; do
    [ -n "$k" ] || continue
    restore_line "$f" "$k" "$key" "$v"
    n=$((n + 1))
  done < "$PEND"
  log "restore: reapply $n items"
}

rst_count_log(){ # 从 $RS_LOG 台账数四态 + 两个追加计数（verify_retry_saved / poll_fail）
  RST_OK=$(awk -F'\t' '$2=="ok"{n++} END{print n+0}' "$RS_LOG" 2>/dev/null)
  RST_SKIP=$(awk -F'\t' '$2=="skip"{n++} END{print n+0}' "$RS_LOG" 2>/dev/null)
  RST_FAIL=$(awk -F'\t' '$2=="fail"{n++} END{print n+0}' "$RS_LOG" 2>/dev/null)
  RST_UNSURE=$(awk -F'\t' '$2=="unverified"{n++} END{print n+0}' "$RS_LOG" 2>/dev/null)
  # P7e：两个追加计数必须从台账里数出来，别另立变量（否则与 ok/fail 对不上）
  RST_RETRY=$(awk -F'\t' '$2=="ok" && index($5,"轮询回读确认")>0 {n++} END{print n+0}' "$RS_LOG" 2>/dev/null)
  RST_POLLFAIL=$(awk -F'\t' '$2=="fail" && index($5,"3 轮轮询仍不等")>0 {n++} END{print n+0}' "$RS_LOG" 2>/dev/null)
  case "$RST_OK" in ''|*[!0-9]*) RST_OK=0;; esac
  case "$RST_SKIP" in ''|*[!0-9]*) RST_SKIP=0;; esac
  case "$RST_FAIL" in ''|*[!0-9]*) RST_FAIL=0;; esac
  case "$RST_UNSURE" in ''|*[!0-9]*) RST_UNSURE=0;; esac
  case "$RST_RETRY" in ''|*[!0-9]*) RST_RETRY=0;; esac
  case "$RST_POLLFAIL" in ''|*[!0-9]*) RST_POLLFAIL=0;; esac
}

# ---- 全量还原 + 多轮独立复核 ----
restore_all_verified(){
  local i=0 rounds=3 okn=0 r f
  RST_NOOP=0
  : > "$RS_LOG" 2>/dev/null
  rm -f "$PEND" "$PEND.next"
  for f in game cool cpufreq logs dex keep services walt debloat smart sf blur preload; do
    rm -f "$SNAP/.$f.oks" "$SNAP/.$f.drops" "$SNAP/.$f.rev"
  done
  restore_all_write
  if [ -s "$PEND" ]; then
    sleep 1.2
    while [ -s "$PEND" ] && [ "$i" -lt "$rounds" ]; do
      i=$((i + 1))
      rst_job_progress verify "$i" "$rounds" "第 ${i} 轮复核未通过的 $(wc -l < "$PEND" 2>/dev/null | tr -d ' ') 项"
      r=$(sh "$MODDIR/scripts/restore.sh" verify 2>/dev/null | tail -1)
      case "$r" in ''|*[!0-9]*) r=0;; esac
      okn=$((okn + r))
      [ -s "$PEND" ] && sleep 1.5
    done
  fi
  # 仍有未通过：独立进程补写一轮再复核
  if [ -s "$PEND" ]; then
    sh "$MODDIR/scripts/restore.sh" reapply >/dev/null 2>&1
    sleep 1
    r=$(sh "$MODDIR/scripts/restore.sh" verify 2>/dev/null | tail -1)
    case "$r" in ''|*[!0-9]*) r=0;; esac
    okn=$((okn + r))
  fi
  # 仍未读到一致值：如实记“未确认”，不是成功也不是失败
  if [ -s "$PEND" ]; then
    while IFS="$TAB" read -r f k key v; do
      [ -n "$k" ] || continue
      rst_poll_eq "$k" "$key" "$v" >/dev/null 2>&1; _fx=$?
      # 收尾这一轮的结果必须照实映射：相等就是 ok（并写 .oks 供剪行），
      # 三轮仍不等是真没落 → fail；只有探针问不出来才是 unverified。
      case "$_fx" in
        0) rs_line ok "$f" "$key" "$RST_DETAIL"
           printf '%s\t%s\n' "$k" "$key" >> "$SNAP/.$f.oks" 2>/dev/null ;;
        1) if rst_prop_reboot_only "$k" "$key"; then
             rs_line skip "$f" "$key" "属性为运行时值，写回未生效；重启后自动恢复原值"
             printf '%s\t%s\n' "$k" "$key" >> "$SNAP/.$f.drops" 2>/dev/null
           else
             rs_line fail "$f" "$key" "$RST_DETAIL"
           fi ;;
        *) rs_line unverified "$f" "$key" "$RST_DETAIL [reason=${RST_REASON:-unknown}]" ;;
      esac
    done < "$PEND"
  fi
  # 清理快照：只删已回读确认的行（按行，不整文件），其余保留供下次重试
  for f in game cool cpufreq logs dex keep services walt debloat smart sf blur preload; do
    rst_snap_prune "$SNAP/$f.kv" "$SNAP/.$f.oks"
    rst_snap_prune "$SNAP/$f.kv" "$SNAP/.$f.drops"
    [ -f "$SNAP/$f.kv" ] && [ ! -s "$SNAP/$f.kv" ] && rm -f "$SNAP/$f.kv"
    rm -f "$SNAP/.$f.oks" "$SNAP/.$f.drops"
  done
  # 计数：busybox grep 不接受 "\t"（报 trailing backslash 并返回 2），
  # 原写法 grep -c '\tok\t' 会静默得到 0 —— 一键还原永远报「0 项」也拿不到失败码。
  # 改为按 TAB 分列、用 awk 数第二列状态。
  rst_count_log
  # 逐功能把结果写进操作记录：用户要看得到"哪些功能动了几项、结果如何"，
  # 不能只留一条总数（总数对不上具体改动，事后无法追溯）。
  for f in game cool cpufreq logs dex keep services walt debloat smart sf blur preload; do
    _fo=$(awk -F"$TAB" -v F="$f" '$1==F&&$2=="ok"{n++}END{print n+0}' "$RS_LOG" 2>/dev/null)
    _fs=$(awk -F"$TAB" -v F="$f" '$1==F&&$2=="skip"{n++}END{print n+0}' "$RS_LOG" 2>/dev/null)
    _ff=$(awk -F"$TAB" -v F="$f" '$1==F&&$2=="fail"{n++}END{print n+0}' "$RS_LOG" 2>/dev/null)
    _fu=$(awk -F"$TAB" -v F="$f" '$1==F&&$2=="unverified"{n++}END{print n+0}' "$RS_LOG" 2>/dev/null)
    _ft=$(( ${_fo:-0} + ${_fs:-0} + ${_ff:-0} + ${_fu:-0} ))
    [ "$_ft" -gt 0 ] && oplog "一键还原：$(feat_cn "$f") 确认 ${_fo:-0} / 跳过 ${_fs:-0} / 失败 ${_ff:-0} / 待确认 ${_fu:-0}"
  done
  log "restore all: ok=$RST_OK skip=$RST_SKIP fail=$RST_FAIL unverified=$RST_UNSURE verify_retry_saved=$RST_RETRY poll_fail=$RST_POLLFAIL rounds=$i"
  rm -f "$PEND" "$PEND.next"
  printf '还原校验：已回读确认 %s 项，未改动 %s 项，未确认 %s 项，失败 %s 项\n' "$RST_OK" "$RST_SKIP" "$RST_UNSURE" "$RST_FAIL"
  [ "$RST_FAIL" -gt 0 ] && return 1
  return 0
}

# ---- 一键还原任务记录（面板轮询用：只反映真实进程与真实结果，不读本地配置）----
RJOB=$BASE/restore.job
RJOB_LOG=$BASE/restore.job.log
rst_job_write(){ # state pid code summary nod started [phase]
  local _st="$1" _pid="${2:-}" _code="${3:-}" _sum="${4:-}" _nod="${5:-0}" _start="${6:-}" _ph="${7:-}"
  local _dn _tt _sp
  # 进度字段不归这个函数管：整文件重写时必须把上一份的进度原样带过去，
  # 否则执行体一报告阶段，done/total 就被清空、面板上进度条来回跳。
  _dn=$(rst_job_get done); _tt=$(rst_job_get total); _sp=$(rst_job_get step)
  [ -n "$_ph" ] || _ph=$(rst_job_get phase)
  [ -n "$_ph" ] || _ph="$_st"
  case "$_st" in accepted|done|failed)
    _dn=''; _tt=''; _sp='' ;; esac
  mkdir -p "$BASE" 2>/dev/null
  {
    printf 'runid=%s\n' "${OP_RUNID:-}"
    printf 'state=%s\n' "$_st"
    printf 'action=restore-all\n'
    printf 'pid=%s\n' "$_pid"
    printf 'nod=%s\n' "$_nod"
    printf 'code=%s\n' "$_code"
    printf 'summary=%s\n' "$_sum"
    printf 'started=%s\n' "$_start"
    if [ "$_st" = running ] || [ "$_st" = accepted ]; then
      printf 'finished=\n'
    else
      printf 'finished=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
    fi
    printf 'phase=%s\n' "$_ph"
    printf 'done=%s\n' "$_dn"
    printf 'total=%s\n' "$_tt"
    printf 'step=%s\n' "$_sp"
    printf 'updated=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
    printf 'ts=%s\n' "$(date +%s)"
  } > "$RJOB.tmp" 2>/dev/null && mv "$RJOB.tmp" "$RJOB" 2>/dev/null
}

# 只更新进度（阶段/已处理/总数/一句话），state 与结果字段原样保留。
rst_job_progress(){ # phase done total step
  local _ph="${1:-}" _dn="${2:-0}" _tt="${3:-0}" _sp="${4:-}"
  [ -f "$RJOB" ] || return 0
  local _st _pid _code _sum _nod _start _fin
  _st=$(rst_job_get state); _pid=$(rst_job_get pid); _code=$(rst_job_get code)
  _sum=$(rst_job_get summary); _nod=$(rst_job_get nod); _start=$(rst_job_get started)
  _fin=$(rst_job_get finished)
  {
    printf 'runid=%s\n' "$(rst_job_get runid)"
    printf 'state=%s\n' "$_st"
    printf 'action=restore-all\n'
    printf 'pid=%s\n' "$_pid"
    printf 'nod=%s\n' "$_nod"
    printf 'code=%s\n' "$_code"
    printf 'summary=%s\n' "$_sum"
    printf 'started=%s\n' "$_start"
    printf 'finished=%s\n' "$_fin"
    printf 'phase=%s\n' "$_ph"
    printf 'done=%s\n' "$_dn"
    printf 'total=%s\n' "$_tt"
    printf 'step=%s\n' "$_sp"
    printf 'updated=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
    printf 'ts=%s\n' "$(date +%s)"
  } > "$RJOB.tmp" 2>/dev/null && mv "$RJOB.tmp" "$RJOB" 2>/dev/null
}
rst_job_get(){ sed -n "s/^$1=//p" "$RJOB" 2>/dev/null | head -1; }
rst_job_own(){ # 当前任务记录是否属于本进程本次运行
  [ -n "${OP_RUNID:-}" ] || return 1
  [ "$(rst_job_get runid)" = "$OP_RUNID" ]
}
rst_job_abort(){ # 手动中止：结束本模块的还原执行体并把任务记录收尾；输出被结束的 pid（无则空）
  local _p _cm _st _k=''
  _st=$(rst_job_get state)
  _p=$(rst_job_get pid)
  case "$_p" in ''|*[!0-9]*) _p='' ;; esac
  if [ -n "$_p" ] && [ "$_p" != "$$" ] && op_pid_alive "$_p"; then
    _cm=$(tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null)
    case "$_cm" in
      *Alone_panel*)
        kill -TERM "$_p" 2>/dev/null && _k=$_p
        sleep 1
        if op_pid_alive "$_p"; then
          _cm=$(tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null)
          case "$_cm" in *Alone_panel*) kill -9 "$_p" 2>/dev/null;; esac
        fi;;
    esac
  fi
  case "$_st" in
    accepted|running)
      rst_job_write failed '' '9' "已手动中止（原状态 ${_st}）" 0 ''
      oplog "一键还原：已手动中止（pid=${_p:-none}）";;
  esac
  printf '%s' "$_k"
}
rst_job_active(){ # 0=有还原任务正在进行或刚受理（用于并发受理判定）
  local _st _pid _up _now _mt _age
  _st=$(rst_job_get state)
  case "$_st" in accepted|running) ;; *) return 1;; esac
  _pid=$(rst_job_get pid)
  [ -n "$_pid" ] && op_pid_alive "$_pid" && return 0
  _now=$(date +%s); _mt=$(stat -c %Y "$RJOB" 2>/dev/null || echo 0)
  _age=$((_now - _mt))
  [ "$_age" -lt 30 ] && return 0
  return 1
}
rst_job_json(){
  local _st _pid _code _sum _start _fin _now _ts _age _ph _dn _tt _sp _stuck
  _st=$(rst_job_get state); [ -n "$_st" ] || _st=idle
  _ph=$(rst_job_get phase); _dn=$(rst_job_get done); _tt=$(rst_job_get total); _sp=$(rst_job_get step)
  _pid=$(rst_job_get pid); _code=$(rst_job_get code)
  _sum=$(rst_job_get summary); _start=$(rst_job_get started); _fin=$(rst_job_get finished)
  # 记录停在 running 但执行体已不在：判定为中断丢失，不当成成功
  if [ "$_st" = running ] && [ -n "$_pid" ] && ! op_pid_alive "$_pid"; then
    _st=lost
    [ -n "$_sum" ] || _sum="执行体已退出但未写入结果"
  fi
  # 受理后执行体一直没出现（被系统杀掉/启动失败）：超过 20 秒判中断，
  # 否则面板会永远停在「正在还原…」，连按钮都点不动。
  if [ "$_st" = accepted ]; then
    _now=$(date +%s); _ts=$(rst_job_get ts)
    case "$_ts" in ''|*[!0-9]*) _ts=$_now ;; esac
    if [ $((_now - _ts)) -ge 20 ]; then
      _st=lost
      _sum="受理后执行体未启动，已判定中断；可重试或点「释放操作锁」"
    fi
  fi
  _now=$(date +%s); _ts=$(rst_job_get ts); _age=0
  case "$_ts" in ''|*[!0-9]*) _ts=$_now ;; esac
  case "$_st" in accepted|running) _age=$((_now - _ts)) ;; esac
  # 卡住判定：还在 running 但 90 秒没有更新过进度（写入/复核每几秒都会刷新 ts），
  # 说明执行体被系统冻住或某条系统命令挂死，面板要给出「中止」而不是继续等。
  _stuck=false
  if [ "$_st" = running ] && [ "$_age" -ge 90 ]; then _stuck=true; fi
  case "$_dn" in ''|*[!0-9]*) _dn=0 ;; esac
  case "$_tt" in ''|*[!0-9]*) _tt=0 ;; esac
  printf '{"runid":"%s","state":"%s","action":"restore-all","pid":"%s","code":"%s","summary":"%s","started":"%s","finished":"%s","age":%s,"phase":"%s","done":%s,"total":%s,"step":"%s","stuck":%s}' \
    "$(json_escape "$(rst_job_get runid)")" "$_st" "$(json_escape "$_pid")" "$(json_escape "$_code")" \
    "$(json_escape "$_sum")" "$(json_escape "$_start")" "$(json_escape "$_fin")" "$_age" \
    "$(json_escape "$_ph")" "$_dn" "$_tt" "$(json_escape "$_sp")" "$_stuck"
}

# ---- 一键还原完整流程（异步执行体与同步调用共用）----
# $1 = 1 时还原结束后不重启守护（--no-daemon）
restore_all_full(){
  local _nod="${1:-0}" _start _sum
  _start=$(date '+%Y-%m-%d %H:%M:%S')
  rst_job_write running "$$" '' '还原进行中' "$_nod" "$_start" write
  rst_job_progress write 0 0 "正在停止守护与看门狗"
  # 先停看门狗与守护，避免还原过程中/还原后被守护重新下发策略
  watchdog_halt >/dev/null 2>&1
  daemon_halt >/dev/null 2>&1
  restore_all_verified
  _rc=$?
  sh "$MODDIR/scripts/cpulock.sh" stop >/dev/null 2>&1
  sh "$MODDIR/scripts/thermal.sh" thermald resume >/dev/null 2>&1
  # 所有功能开关复位为关闭，确保守护/开机都不会再重放策略
  # 注意：这个清单必须与「有开关的功能」一一对应，漏一个就会出现
  # 「系统已经还原、面板开关还亮着」的状态残留（F_BLUR / F_PRELOAD 曾经就漏在这里）。
  for k in F_SF F_SMART F_DEBLOAT F_WALT F_SERVICES F_KEEPALIVE F_DEX2OAT F_LOGS F_GAME F_GAMEFORCE F_COOL F_CPUFREQ F_BLUR F_PRELOAD F_CPULOCK F_CPULOCK_AGGR COOL_AUTO GAME_TEMP_ON; do
    conf_set "$k" 0
  done
  conf_set SF_RATE auto
  # 清理运行期临时文件（游戏临时保护 / 温控护档记录）
  rm -f "$BASE/game_temp.pkg" "$BASE/game_temp.until" "$BASE/cool.step" "$BASE/cool.last_down" "$BASE/msgwl.migrate.need"
  load_conf
  rm -f "$BASE/status.cache"
  # 还原的语义 = 模块完全退出干预：守护与看门狗都不再拉起，
  # 免得"点了还原后台还在跑"被当成没还原干净。需要时由面板「重启后台服务」或开机 service.sh 拉起。
  daemon_halt >/dev/null 2>&1
  watchdog_halt >/dev/null 2>&1
  log "restore all: 守护与看门狗已停止（开关全 0，不会再下发任何策略）"
  module_status_write restore >/dev/null 2>&1
  _sum="已回读确认 ${RST_OK:-0} 项，未改动 ${RST_SKIP:-0} 项，未确认 ${RST_UNSURE:-0} 项，失败 ${RST_FAIL:-0} 项"
  if [ "${RST_FAIL:-0}" -gt 0 ]; then
    oplog "一键还原：${_sum}（失败项已保留快照）"
    rst_job_write failed "$$" "${_rc:-1}" "$_sum" "$_nod" "$_start"
    return 1
  fi
  if [ "${RST_UNSURE:-0}" -gt 0 ]; then
    oplog "一键还原：${_sum}；未确认项的快照已保留，可再次还原重试"
  else
    oplog "一键还原：${_sum}；所有开关已关闭，后台服务与守护已停止"
  fi
  rst_job_write done "$$" "${_rc:-0}" "$_sum" "$_nod" "$_start"
  return 0
}

case "${0##*/}" in
  restore.sh)
    # 脚本直调时把四态码作为退出码透传（原来尾部 `return 0 || true` 会把失败吞成 0，
    # 让 `restore.sh all` 在失败时也算成功）。被 cli.sh source 时 $0 不是 restore.sh，不会走到这里。
    case "${1:-all}" in
      all) restore_all_verified; exit $?;;
      write) restore_all_write; exit 0;;
      verify) rst_verify_pass; exit 0;;
      reapply) rst_reapply; exit 0;;
      *) restore_feature "${1:-}"; exit $?;;
    esac;;
esac
return 0 2>/dev/null || true
