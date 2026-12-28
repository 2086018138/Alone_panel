#!/system/bin/sh
# Alone_panel - undo: 卸载后的延迟撤销（由 service.d 在系统服务就绪后调用）
#
# 与 restore.sh 的区别：
#   · 不做多轮探针重试，每项回读 1 次；写动作自带 binder 事务失败重试（w / wq），
#     重试后仍不一致才如实记 unsure，不再整段补跑
#   · 内存态项（sysfs / shares / idle / uclamp）直接跳过 —— 已经过一次重启，内核已回落
#   · 除快照外再做一遍"清单兜底"：LOG_TAGS 全删、DEBLOAT/SERVICES 全 enable，
#     这样即使快照缺失或被早前轮次剪空，也不会留下永久残留
# 全部动作幂等，可安全重复执行。

UNDO=/data/adb/alone_undo
STATE=$UNDO/state
SNAP=$STATE/snap
CONF=$STATE/config.conf
OUT=/data/adb/Alone_panel_uninstall_result.log
find_busybox(){
  for p in /data/adb/ksu/bin/busybox /data/adb/magisk/busybox /data/adb/ap/bin/busybox \
           /data/adb/modules/busybox-ndk/system/bin/busybox /system/bin/busybox /system/xbin/busybox; do
    [ -x "$p" ] && { printf '%s' "$p"; return 0; }
  done
  printf 'busybox'
}
BB=$(find_busybox)
RP=/data/adb/ksu/bin/resetprop
TAB=$(printf '\t')
T0=$(date +%s)

N_OK=0; N_UNSURE=0; N_SKIP=0; N_FAIL=0; N_FORCED=0
DET=$UNDO/detail
: > "$DET" 2>/dev/null
rec(){ printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$DET" 2>/dev/null; }
cfg(){ sed -n "s/^$1=//p" "$CONF" 2>/dev/null | head -1 | tr -d '"'; }

# probe_ready 的探针 key 若在 put/delete 之间被打断会永久残留；它不在任何快照里，
# 撤销清单覆盖不到，所以这里无条件先扫一遍。
settings delete global alone_undo_probe >/dev/null 2>&1
settings delete system alone_undo_probe >/dev/null 2>&1
settings delete secure alone_undo_probe >/dev/null 2>&1
# appops 探针同理：只在读到我们写的 ignore 时复位（用户自定义 ignore 属极端情形，
# 且对 com.android.shell 语义相同）。
if [ "$(cmd appops get com.android.shell RUN_IN_BACKGROUND 2>/dev/null | awk 'NF{print $NF}' | tail -1)" = "ignore" ]; then
  cmd appops set com.android.shell RUN_IN_BACKGROUND default >/dev/null 2>&1
fi

# ---------- 0) 等 system_server 就绪 ----------
# 就绪判据：必须「实测可写」。settings / cmd 在服务未 publish 时
# 把错误写进 stdout 但退出码仍为 0，只看退出码永远等不到正确的时机。
# 实测（V2.0.6 p8，开机 load 17~28）：读路径约 26s 可用，写路径
# （settings put system/secure、appops set、pm enable）要到 150~200s 才全部可用。
# 只测读会 ready 判早整整两分钟，所以三条写路径各自带探针。
probe_write(){
  # settings system / secure：回读为准，退出码不可信
  settings put system alone_undo_probe 1 >/dev/null 2>&1
  _pw=$(settings get system alone_undo_probe 2>&1)
  settings delete system alone_undo_probe >/dev/null 2>&1
  [ "$_pw" = "1" ] || return 1
  settings put secure alone_undo_probe 1 >/dev/null 2>&1
  _pw=$(settings get secure alone_undo_probe 2>&1)
  settings delete secure alone_undo_probe >/dev/null 2>&1
  [ "$_pw" = "1" ] || return 1

  # appops：读原值 → 改成另一值 → 回读 → 复位。用 com.android.shell（系统自带、恒启用）。
  _pw=$(cmd appops get com.android.shell RUN_IN_BACKGROUND 2>&1)
  case "$_pw" in *"Failure calling service"*|*"Failed transaction"*|*"Exception"*|*"Error"*) return 1;; esac
  _pwa=$(printf '%s\n' "$_pw" | awk 'NF{print $NF}' | tail -1)
  case "$_pwa" in allow|ignore|deny|default) ;; *) return 1;; esac
  _pwt=ignore; [ "$_pwa" = ignore ] && _pwt=allow
  cmd appops set com.android.shell RUN_IN_BACKGROUND "$_pwt" >/dev/null 2>&1
  _pw=$(cmd appops get com.android.shell RUN_IN_BACKGROUND 2>&1)
  cmd appops set com.android.shell RUN_IN_BACKGROUND "$_pwa" >/dev/null 2>&1
  case "$_pw" in *": $_pwt") ;; *) return 1;; esac

  # pm：已启用的包再 enable 一次，成功必打印 new state
  _pw=$(pm enable com.android.shell 2>&1)
  case "$_pw" in *"new state: enabled"*) return 0;; esac
  return 1
}

probe_ready(){
  [ "$(getprop sys.boot_completed 2>/dev/null)" = "1" ] || return 1
  pm list packages 2>/dev/null | grep -q '^package:' || return 1
  s=$(settings get secure android_id 2>&1)
  case "$s" in *"Failure calling service"*|*"Failed transaction"*|*"Exception"*) return 1;; esac
  a=$(cmd appops get com.android.systemui 2>&1)
  case "$a" in *"Failure calling service"*|*"Failed transaction"*|*"Exception"*|*"Error"*) return 1;; esac
  settings put global alone_undo_probe 1 >/dev/null 2>&1
  r=$(settings get global alone_undo_probe 2>&1)
  settings delete global alone_undo_probe >/dev/null 2>&1
  [ "$r" = "1" ] || return 1
  probe_write || return 1
  return 0
}

ready=0
i=0
hit=0
while [ "$i" -lt 300 ]; do
  if probe_ready; then
    hit=$((hit + 1))
    [ "$hit" -ge 3 ] && { ready=1; break; }
  else
    hit=0
  fi
  "$BB" sleep 5 2>/dev/null || sleep 5
  i=$((i + 5))
done
[ "$ready" = 1 ] || rec skip system "activity 服务未就绪(300s)，仍尝试撤销"
[ "$ready" = 1 ] && rec ok system "activity 连续3轮写探针通过(${i}s)"

# ---------- 1a) 写动作自带事务失败重试 ----------
# 开机早期 dexopt 高负载（load 17~18）下，settings / cmd appops / pm 的 binder 事务
# 会随机丢包，报 "Failed transaction (2147483646)"（= FAILED_TRANSACTION），且
# settings 还把这个错误写进 stdout、退出码仍为 0。同一动作隔几秒重发即成功，
# 所以可靠性做在动作本身，而不是靠"整段再跑一遍"。
#   w  ：写命令，输出吞掉；只有事务类失败才重试，权限/参数错误立刻返回，不掩盖真错误
#   wq ：读命令，输出透传；同样只对事务类失败重试
# 最多 12 次尝试、间隔 3s（覆盖开机早期 30~40s 的写窗口）。
w(){
  _wi=0; _wo=$UNDO/.w
  while :; do
    "$@" >"$_wo" 2>&1
    _wrc=$?
    if ! grep -qE 'Failed transaction|Failure calling service' "$_wo" 2>/dev/null; then
      return "$_wrc"
    fi
    [ "$_wi" -ge 11 ] && return 1
    _wi=$((_wi + 1))
    "$BB" sleep 3 2>/dev/null || sleep 3
  done
}
wq(){
  _qi=0
  while :; do
    _qo=$("$@" 2>&1)
    case "$_qo" in
      *"Failed transaction"*|*"Failure calling service"*)
        if [ "$_qi" -ge 11 ]; then printf '%s\n' "$_qo"; return 1; fi
        _qi=$((_qi + 1))
        "$BB" sleep 3 2>/dev/null || sleep 3;;
      *) printf '%s\n' "$_qo"; return 0;;
    esac
  done
}

# persist.* 删除：resetprop -d 只清内存，重启后会从 persistent_properties 复活；
# -p -d 才同时清持久化存储，且要求内存态存在（仅存储残留时先复活内存再删）。
prop_delete(){ # key
  _dk="$1"; _dpv=''
  case "$_dk" in
    persist.*)
      if [ -z "$(getprop "$_dk" 2>/dev/null)" ]; then
        _dpv=$("$RP" -P "$_dk" 2>/dev/null)
        [ -n "$_dpv" ] && setprop "$_dk" "$_dpv" 2>/dev/null
      fi
      "$RP" -p -d "$_dk" >/dev/null 2>&1
      ;;
    *) "$RP" -d "$_dk" >/dev/null 2>&1 ;;
  esac
}
# 读持久化存储：输出值；0=读取成功（空=无持久化记录）/ 2=读取命令本身失败
persist_read(){ # key
  _prv=$("$RP" -P "$1" 2>/dev/null); _prc=$?
  case "$_prc" in
    0) printf '%s' "$_prv"; return 0;;
    1) return 0;;
    *) return 2;;
  esac
}
# 写读校验统一走输出判断：settings/pm/appops 把错误写进 stdout 且退出码仍为 0
is_svc_err(){ # 文本 -> 0 含事务/服务错误
  case "$1" in
    *"Failed transaction"*|*"Failure calling service"*|*"Exception occurred"*|*"Exception"*|*"Permission Denial"*) return 0;;
  esac
  return 1
}
pm_disabled_list(){ # pkg -> 0=在禁用列表 1=未禁用 2=读取失败
  _pl=$(wq pm list packages -d "$1" 2>/dev/null)
  if is_svc_err "$_pl"; then return 2; fi
  printf '%s\n' "$_pl" | grep -qxF "package:$1"
}
pm_installed(){ # pkg -> 0=在包列表 去重读取失败按未确认
  _pi=$(wq pm list packages "$1" 2>/dev/null)
  if is_svc_err "$_pi"; then return 2; fi
  printf '%s\n' "$_pi" | grep -qxF "package:$1"
}
logd_cur(){ logcat -g 2>/dev/null | head -1 | sed -n 's/.*ring buffer is \([0-9]*\) \([KM]\)iB.*/\1\2/p'; }

# ---------- 1) 写回并回读 ----------
undo_line(){ # kind key value
  k="$1"; key="$2"; v="$3"
  case "$v" in
    cmd:*|*"Failure calling service"*|*"Failed transaction"*|*"Exception occurred"*|*"Permission Denial"*)
      rec skip "$key" "invalid-value"; N_SKIP=$((N_SKIP + 1)); return 0;;
  esac
  case "$k" in
    setting_sys|setting_sec|setting_global)
      ns=system; [ "$k" = setting_sec ] && ns=secure; [ "$k" = setting_global ] && ns=global
      if [ -z "$v" ] || [ "$v" = null ]; then w settings delete "$ns" "$key"
      else w settings put "$ns" "$key" "$v"; fi
      cur=$(wq settings get "$ns" "$key")
      if is_svc_err "$cur"; then
        rec unsure "$key" "回读失败[$cur]"; N_UNSURE=$((N_UNSURE + 1))
      elif [ "$cur" = "$v" ] || { [ -z "$v" ] && [ "$cur" = "null" ]; }; then
        rec ok "$key" "${v:-null}"; N_OK=$((N_OK + 1))
      else
        rec unsure "$key" "期望[$v] 实读[$cur]"; N_UNSURE=$((N_UNSURE + 1))
      fi;;
    prop)
      is_p=0; case "$key" in persist.*) is_p=1;; esac
      perr=0
      if [ -z "$v" ] || [ "$v" = null ]; then
        prop_delete "$key"
        cur=$(getprop "$key" 2>/dev/null); pcur=''
        if [ "$is_p" = 1 ]; then pcur=$(persist_read "$key") || perr=1; fi
        if [ "$perr" = 0 ] && [ -z "$cur" ] && [ -z "$pcur" ]; then
          rec ok "$key" "已删除(内存+持久化)"; N_OK=$((N_OK + 1))
        elif [ "$perr" = 1 ]; then
          rec unsure "$key" "持久化属性回读失败，无法确认"; N_UNSURE=$((N_UNSURE + 1))
        else
          rec unsure "$key" "期望空 实读[mem=${cur:-空} persist=${pcur:-空}]"; N_UNSURE=$((N_UNSURE + 1))
        fi
      else
        if [ "$is_p" = 1 ]; then setprop "$key" "$v" >/dev/null 2>&1
        else "$RP" "$key" "$v" >/dev/null 2>&1; fi
        cur=$(getprop "$key" 2>/dev/null); pcur=''
        if [ "$is_p" = 1 ]; then pcur=$(persist_read "$key") || perr=1; fi
        if [ "$perr" = 0 ] && [ "$cur" = "$v" ] && { [ "$is_p" = 0 ] || [ "$pcur" = "$v" ]; }; then
          rec ok "$key" "$v"; N_OK=$((N_OK + 1))
        elif [ "$perr" = 1 ]; then
          rec unsure "$key" "持久化属性回读失败，无法确认"; N_UNSURE=$((N_UNSURE + 1))
        else
          rec unsure "$key" "期望[$v] 实读[mem=${cur:-空} persist=${pcur:-空}]"; N_UNSURE=$((N_UNSURE + 1))
        fi
      fi;;
    pm)
      if [ "$v" = 1 ]; then
        if w pm enable "$key"; then
          pm_disabled_list "$key"; _pds=$?
          case "$_pds" in
            0) rec unsure "$key" "enable 后仍在禁用列表"; N_UNSURE=$((N_UNSURE + 1));;
            2) rec unsure "$key" "pm 回读失败，无法确认"; N_UNSURE=$((N_UNSURE + 1));;
            *) pm_installed "$key"; _pis=$?
               case "$_pis" in
                 0) rec ok "$key" "enabled 回读确认"; N_OK=$((N_OK + 1));;
                 1) rec unsure "$key" "包未安装，无法确认"; N_UNSURE=$((N_UNSURE + 1));;
                 *) rec unsure "$key" "pm 包列表读取失败，无法确认"; N_UNSURE=$((N_UNSURE + 1));;
               esac;;
          esac
        else rec fail "$key" "enable 失败"; N_FAIL=$((N_FAIL + 1)); fi
      else rec skip "$key" "原本即禁用"; N_SKIP=$((N_SKIP + 1)); fi;;
    appops)
      p=${key%/*}; op=${key#*/}
      if w cmd appops set "$p" "$op" "$v"; then
        out=$(wq cmd appops get "$p" "$op")
        if is_svc_err "$out"; then
          rec unsure "$key" "appops 回读失败[$out]"; N_UNSURE=$((N_UNSURE + 1))
        else
          mode=$(printf '%s\n' "$out" | head -1 | sed 's/^[^:]*:[[:space:]]*//; s/;.*$//' | tr -d ' \r')
          if [ "$mode" = "$v" ]; then rec ok "$key" "$v"; N_OK=$((N_OK + 1))
          else rec unsure "$key" "期望[$v] 实读[${mode:-空}]"; N_UNSURE=$((N_UNSURE + 1)); fi
        fi
      else rec fail "$key" "appops 写入失败"; N_FAIL=$((N_FAIL + 1)); fi;;
    bucket)
      if [ "$v" = 5 ]; then w cmd deviceidle whitelist +"$key"
      else w am set-standby-bucket "$key" "$v"; fi
      cur=$(wq am get-standby-bucket "$key")
      cur=$(printf '%s' "$cur" | tr -d ' \r\n')
      if is_svc_err "$cur"; then rec unsure "$key" "bucket 回读失败[$cur]"; N_UNSURE=$((N_UNSURE + 1))
      elif [ "$cur" = "$v" ]; then rec ok "$key" "$v"; N_OK=$((N_OK + 1))
      else rec unsure "$key" "期望[$v] 实读[${cur:-空}]"; N_UNSURE=$((N_UNSURE + 1)); fi;;
    wl)
      if [ "$v" = 1 ]; then w cmd deviceidle whitelist +"$key"
      else w cmd deviceidle whitelist -"$key"; fi
      out=$(wq cmd deviceidle whitelist)
      if is_svc_err "$out"; then rec unsure "$key" "白名单回读失败"; N_UNSURE=$((N_UNSURE + 1))
      elif [ -z "$out" ]; then rec unsure "$key" "白名单为空，无法确认"; N_UNSURE=$((N_UNSURE + 1))
      elif [ "$v" = 1 ]; then
        if printf '%s\n' "$out" | grep -q ",$key,"; then rec ok "$key" "1"; N_OK=$((N_OK + 1))
        else rec unsure "$key" "期望在名单内 实读不在"; N_UNSURE=$((N_UNSURE + 1)); fi
      else
        if printf '%s\n' "$out" | grep -q ",$key,"; then rec unsure "$key" "期望移除 实读仍在名单内"; N_UNSURE=$((N_UNSURE + 1))
        else rec ok "$key" "0"; N_OK=$((N_OK + 1)); fi
      fi;;
    displaymode)
      if [ -z "$v" ] || [ "$v" = null ]; then w cmd display clear-user-preferred-display-mode
      else
        _dw=${v%x*}; _dh=${v#*x}; _dh=${_dh%@*}; _dr=${v#*@}; _dr=${_dr%.*}
        w cmd display set-user-preferred-display-mode "$_dw" "$_dh" "$_dr"
      fi
      out=$(wq cmd display get-user-preferred-display-mode)
      if is_svc_err "$out"; then rec unsure "$key" "display 回读失败"; N_UNSURE=$((N_UNSURE + 1))
      else
        case "$out" in
          *null*|*None*|*none*)
            if [ -z "$v" ] || [ "$v" = null ]; then rec ok "$key" "null"; N_OK=$((N_OK + 1))
            else rec unsure "$key" "期望[$v] 实读[null]"; N_UNSURE=$((N_UNSURE + 1)); fi;;
          *)
            if [ -n "$v" ] && [ "$v" != null ]; then rec ok "$key" "$v"; N_OK=$((N_OK + 1))
            else rec unsure "$key" "期望[null] 实读[$out]"; N_UNSURE=$((N_UNSURE + 1)); fi;;
        esac
      fi;;
    matchpref)
      w cmd display set-match-content-frame-rate-pref "$v"
      out=$(wq cmd display get-match-content-frame-rate-pref)
      cur=$(printf '%s\n' "$out" | sed -n 's/.*type: *\([0-9][0-9]*\).*/\1/p' | head -1)
      if is_svc_err "$out"; then rec unsure "$key" "matchpref 回读失败"; N_UNSURE=$((N_UNSURE + 1))
      elif [ "$cur" = "$v" ]; then rec ok "$key" "$v"; N_OK=$((N_OK + 1))
      else rec unsure "$key" "期望[$v] 实读[${cur:-空}]"; N_UNSURE=$((N_UNSURE + 1)); fi;;
    logd)
      if w logcat -G "$v"; then
        cur=$(logd_cur)
        if [ "$cur" = "$v" ]; then rec ok "$key" "$v"; N_OK=$((N_OK + 1))
        else rec unsure "$key" "期望[$v] 实读[${cur:-空}]"; N_UNSURE=$((N_UNSURE + 1)); fi
      else rec fail "$key" "logd 设置失败"; N_FAIL=$((N_FAIL + 1)); fi;;
    sysfs|sysfsmax|shares|idle|uclamp)
      rec skip "$key" "内存态($k)，重启已回落"; N_SKIP=$((N_SKIP + 1));;
    *)
      rec skip "$key" "未知类型($k)"; N_SKIP=$((N_SKIP + 1));;
  esac
}

run_snap(){
  if [ -d "$SNAP" ]; then
    for f in game cool cpufreq logs dex keep services walt debloat smart sf blur preload; do
      file=$SNAP/$f.kv
      if [ ! -f "$file" ]; then
        # 刷新率钉在系统 settings 里，和 sysfs 那种"重启就回落"的内存态不是一回事：
        # 快照缺失时若直接跳过，屏幕会一直停在模块写过的高档位（卸载后还锁 90/120 就是这一条）。
        if [ "$f" = sf ]; then
          _n=0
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
          # 降帧闸：只有 persist.vendor.disable_idle_fps 会跨重启活着，其余 ro./vendor.display.*
          # 重启已回默认；同一次开机内撤销时也一并复位，避免「模块卸载了还在压帧」。
          for _kv in persist.vendor.disable_idle_fps=false \
                     vendor.display.enable_hal_self_refresh=1 \
                     vendor.display.enable_idle_content_fps_hint=1 \
                     vendor.display.enable_optimal_refresh_rate=1 \
                     vendor.display.enable_dpps_dynamic_fps=1; do
            _k=${_kv%%=*}; _want=${_kv#*=}
            _curp=$(getprop "$_k" 2>/dev/null)
            [ -n "$_curp" ] || continue
            [ "$_curp" = "$_want" ] && continue
            setprop "$_k" "$_want" >/dev/null 2>&1; _n=$((_n + 1))
          done
          _pv=$(settings get system peak_refresh_rate 2>/dev/null)
          case "$_pv" in
            ''|null)
              if [ "$_n" -gt 0 ]; then
                rec ok sf "无快照，已交还系统默认($_n 项)"; N_OK=$((N_OK + 1)); N_FORCED=$((N_FORCED + 1))
              else
                rec skip sf "无快照，系统本来就是默认"; N_SKIP=$((N_SKIP + 1))
              fi ;;
            *) rec unsure sf "无快照，已交还但峰值仍为[$_pv]"; N_UNSURE=$((N_UNSURE + 1)) ;;
          esac
        else
          rec skip "$f" "无快照"
        fi
        continue
      fi
      while IFS="$TAB" read -r _f k key v; do
        [ -n "$k" ] || continue
        undo_line "$k" "$key" "$v"
      done < "$file"
    done
  else
    rec skip snap "无快照目录"
  fi
}

run_fallback(){
  TAGS=$(cfg LOG_TAGS)
  [ -n "$TAGS" ] || TAGS="SDM MiSensorServiceImpl MessageMonitor hyper_launcher_app TelephonySensorManager AmlWifiScoreReportInjector CustomMyKeymint MiInputBoostRt EventBus JavaheapMonitor PowerInsight_DisplayCalculator hyos_spawner vendor.qti.hardware.display.composer-service"
  for t in $TAGS; do
    rk="persist.log.tag.$t"
    rmem=$(getprop "$rk" 2>/dev/null); rper_err=0
    rper=$(persist_read "$rk") || rper_err=1
    [ -n "$rmem" ] || [ -n "$rper" ] || [ "$rper_err" = 0 ] || continue
    prop_delete "$rk"
    mem=$(getprop "$rk" 2>/dev/null); per_err=0
    per=$(persist_read "$rk") || per_err=1
    if [ "$per_err" = 0 ] && [ -z "$mem" ] && [ -z "$per" ]; then
      rec ok "$rk" "清单兜底删除并回读确认(原值[mem=${rmem:-空} persist=${rper:-空}])"
      N_OK=$((N_OK + 1)); N_FORCED=$((N_FORCED + 1))
    elif [ "$per_err" = 1 ]; then
      rec unsure "$rk" "持久化属性回读失败，无法确认删除"; N_UNSURE=$((N_UNSURE + 1))
    else
      rec unsure "$rk" "删除后残留[mem=${mem:-空} persist=${per:-空}]"; N_UNSURE=$((N_UNSURE + 1))
    fi
  done
  for p in $(cfg DEBLOAT_PKGS) $(cfg SERVICES_PKGS); do
    # 仅当包仍存在于本机时才做撤销；读取失败绝不当作“无需处理”
    pm_installed "$p"; _pins=$?
    case "$_pins" in
      2) rec unsure "$p" "pm 包列表读取失败，无法确认"; N_UNSURE=$((N_UNSURE + 1)); continue;;
      1) continue;;
    esac
    pm_disabled_list "$p"; _pds=$?
    case "$_pds" in
      2) rec unsure "$p" "pm 禁用列表读取失败，无法确认"; N_UNSURE=$((N_UNSURE + 1)); continue;;
      1) continue;;
    esac
    if w pm enable "$p"; then
      pm_disabled_list "$p"; _pds2=$?
      if [ "$_pds2" = 0 ]; then
        rec unsure "$p" "enable 后仍在禁用列表"; N_UNSURE=$((N_UNSURE + 1))
      elif [ "$_pds2" = 2 ]; then
        rec unsure "$p" "enable 后 pm 回读失败"; N_UNSURE=$((N_UNSURE + 1))
      else
        rec ok "$p" "清单兜底启用并回读确认"; N_OK=$((N_OK + 1)); N_FORCED=$((N_FORCED + 1))
      fi
    else
      rec fail "$p" "enable 失败"; N_FAIL=$((N_FAIL + 1))
    fi
  done
}

# ---------- 1b) 快照写回 ----------
run_snap

# ---------- 2) 清单兜底：不依赖快照 ----------
run_fallback

# ---------- 2b) 首轮仍有未确认/失败：等 120s 重跑整轮，用末轮计数 ----------
# 上一轮实测：开机 ~70s 时探针能过一次，但随后 70~188s 的写仍全失败。
# 动作内 12x3s 的重试撑不过这个窗口，所以首轮不干净时延后重跑一次。
if [ "$N_UNSURE" -gt 0 ] || [ "$N_FAIL" -gt 0 ]; then
  rec note retry "首轮 unsure=$N_UNSURE fail=$N_FAIL，等 120s 重跑"
  "$BB" sleep 120 2>/dev/null || sleep 120
  N_OK=0; N_UNSURE=0; N_SKIP=0; N_FAIL=0; N_FORCED=0
  run_snap
  run_fallback
fi

# ---------- 3) 落盘 + 自清 ----------
SD=/data/adb/service.d
TRIES=$UNDO/.tries
n=$(cat "$TRIES" 2>/dev/null)
case "$n" in ''|*[!0-9]*) n=0;; esac
n=$((n + 1))
printf '%s\n' "$n" > "$TRIES" 2>/dev/null

{
  printf '=== Alone_panel undo %s ===\n' "$(date '+%Y-%m-%d %H:%M:%S')"
  printf 'ready=%s elapsed=%ss try=%s/3\n' "$ready" "$(( $(date +%s) - T0 ))" "$n"
  printf 'ok=%s unsure=%s skip=%s fail=%s (forced_ok=%s subset of ok)\n' "$N_OK" "$N_UNSURE" "$N_SKIP" "$N_FAIL" "$N_FORCED"
  printf -- '--- 逐项 ---\n'
  cat "$DET" 2>/dev/null
} > "$OUT.tmp" 2>/dev/null && mv "$OUT.tmp" "$OUT" 2>/dev/null

# 全确认才清状态；有未确认/失败则保留，下次开机由启动器再试（封顶 3 次）
# 删除放到后台延迟执行：本脚本自身就在 $UNDO 内，边执行边删自己会让部分
# shell 实现读不到后续行，留下空壳目录并干扰"目录无残留"判据。
cd / 2>/dev/null
rm -f "$UNDO/undo.pid" 2>/dev/null
cleanup_state(){ rm -rf "$UNDO" 2>/dev/null; rmdir "$UNDO" 2>/dev/null; }
if [ "$ready" = 1 ] && [ "$N_UNSURE" = 0 ] && [ "$N_FAIL" = 0 ]; then
  ( sleep 2; cleanup_state ) >/dev/null 2>&1 &
elif [ "$n" -ge 3 ]; then
  rm -f "$SD/alone_undo.sh" 2>/dev/null
  ( sleep 2; cleanup_state ) >/dev/null 2>&1 &
fi
exit 0
