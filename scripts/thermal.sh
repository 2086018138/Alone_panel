#!/system/bin/sh
# Alone_panel - thermal monitor + Xiaomi mi_thermald control
# 通用部分：读取 /sys/class/thermal/thermal_zone*（任何机型通用）
# 小米专属：mi_thermald 暂停/恢复（检测不到服务则整体禁用，不报错、不执行）
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
. "$MODDIR/scripts/util.sh"
load_conf
TH_DIR=/sys/class/thermal
TH_STATE=$BASE/thermald.paused
TH_ALERT=${TEMP_ALERT:-80}
case "$TH_ALERT" in ''|*[!0-9]*) TH_ALERT=80;; esac

# 传感器分类
th_cat(){
  case "$1" in
    *cpu*|*cpuss*|*aoss*|*cluster*|*core*|*socd*|*soc*) echo cpu;;
    *gpu*) echo gpu;;
    *battery*|*vbat*|*ibat*|*bcl*|*charger*|*usb*) echo battery;;
    *xo*|*pm8*|*pmr*|*pmih*|*board*|*skin*|*lcd*|*disp*) echo board;;
    *) echo other;;
  esac
}
th_cat_name(){
  case "$1" in cpu) echo "CPU";; gpu) echo "GPU";; battery) echo "电池";; board) echo "主板";; *) echo "其他";; esac
}
# 单条温度：输出 "raw<TAB>celsius"（raw 非法则返回 1）
th_read_one(){
  local f="$1" raw
  raw=$(cat "$f" 2>/dev/null | tr -d ' \r\n')
  case "$raw" in ''|*[!0-9-]*) return 1;; esac
  [ "$raw" -gt -1000 ] 2>/dev/null || return 1
  printf '%s\t%s' "$raw" "$(awk -v t="$raw" 'BEGIN{printf "%.1f", t/1000}')"
}
# 毫摄氏度 -> "50.5"（纯 shell 算术，避免每个传感器 fork awk）
th_c10(){
  local r="$1" neg="" t
  case "$r" in -*) neg="-"; r=${r#-};; esac
  t=$(( (r + 50) / 100 ))
  printf '%s%d.%d' "$neg" "$((t / 10))" "$((t % 10))"
}
# 所有 thermal zone 实时温度；可选切片 [offset] [count]（初始化分批读取用）
# 说明：逐文件 read 重定向，不 fork cat/awk，85 个节点顺序读取、不并发。
th_temps_json(){ # [offset] [count]
  local off="${1:-0}" cnt="${2:-0}" idx=0 n=0 z zid type raw c cat catn first=1 r neg t
  case "$off" in ''|*[!0-9]*) off=0;; esac
  case "$cnt" in ''|*[!0-9]*) cnt=0;; esac
  printf '['
  for z in "$TH_DIR"/thermal_zone*; do
    [ -e "$z/temp" ] || continue
    if [ "$idx" -lt "$off" ]; then idx=$((idx + 1)); continue; fi
    if [ "$cnt" -gt 0 ] && [ "$n" -ge "$cnt" ]; then break; fi
    zid=${z##*thermal_zone}
    raw=""; read -r raw < "$z/temp" 2>/dev/null
    case "$raw" in ''|*[!0-9-]*) idx=$((idx + 1)); continue;; esac
    type=""; read -r type < "$z/type" 2>/dev/null
    [ -n "$type" ] || type="zone$zid"
    r="$raw"; neg=""
    case "$r" in -*) neg="-"; r=${r#-};; esac
    t=$(( (r + 50) / 100 ))
    c="$neg$((t / 10)).$((t % 10))"
    case "$type" in
      *cpu*|*cpuss*|*aoss*|*cluster*|*core*|*socd*|*soc*) cat=cpu; catn=CPU;;
      *gpu*) cat=gpu; catn=GPU;;
      *battery*|*vbat*|*ibat*|*bcl*|*charger*|*usb*) cat=battery; catn=电池;;
      *xo*|*pm8*|*pmr*|*pmih*|*board*|*skin*|*lcd*|*disp*) cat=board; catn=主板;;
      *) cat=other; catn=其他;;
    esac
    [ $first = 1 ] || printf ','
    first=0
    printf '{"i":"%s","type":"%s","cat":"%s","catName":"%s","c":"%s","raw":"%s"}' \
      "$zid" "$type" "$cat" "$catn" "$c" "$raw"
    idx=$((idx + 1)); n=$((n + 1))
  done
  printf ']'
}
# 告警计算：只看有效读数（raw >= 10000，即 >=10°C，排除 vbat/ibat 等非温度米制节点）
th_alert_json(){
  local z zid type raw max_raw=-1 max_type="" hit=0 first=1 hot="" lim="$TH_ALERT" c
  for z in "$TH_DIR"/thermal_zone*; do
    [ -e "$z/temp" ] || continue
    raw=""; read -r raw < "$z/temp" 2>/dev/null
    case "$raw" in ''|*[!0-9-]*) continue;; esac
    [ "$raw" -ge 10000 ] 2>/dev/null || continue
    type=""; read -r type < "$z/type" 2>/dev/null
    [ -n "$type" ] || type="zone${z##*thermal_zone}"
    [ "$raw" -gt "$max_raw" ] && { max_raw=$raw; max_type=$type; }
    if [ "$raw" -ge $((lim * 1000)) ]; then
      hit=1
      c=$(th_c10 "$raw")
      [ $first = 1 ] || hot="$hot,"
      first=0
      hot="$hot{\"type\":\"$type\",\"c\":\"$c\"}"
    fi
  done
  local maxc="null"
  [ "$max_raw" -ge 0 ] && { c=$(th_c10 "$max_raw"); maxc="\"$c\""; }
  printf '{"limit":%s,"hit":%s,"maxC":%s,"maxType":"%s","hot":[%s]}' \
    "$lim" "$hit" "$maxc" "$max_type" "$hot"
}
# ---- 小米 mi_thermald 检测（严格设备隔离）----
th_is_xiaomi(){
  case "$(getprop ro.product.brand 2>/dev/null)" in *Xiaomi*|*xiaomi*|*Redmi*|*POCO*) return 0;; esac
  [ -n "$(getprop ro.miui.ui.version.name 2>/dev/null)" ] && return 0
  return 1
}
th_thermald_bin(){
  local b
  for b in /system/vendor/bin/mi_thermald /vendor/bin/mi_thermald /system/bin/mi_thermald; do
    [ -x "$b" ] && { printf '%s' "$b"; return 0; }
  done
  return 1
}
th_thermald_supported(){
  th_is_xiaomi || return 1
  th_thermald_bin >/dev/null 2>&1 && return 0
  [ -n "$(pidof mi_thermald 2>/dev/null)" ] && return 0
  case "$(getprop init.svc.mi_thermald 2>/dev/null)" in running|stopped|restarting) return 0;; esac
  return 1
}
th_thermald_pids(){ pidof mi_thermald 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+$' | tr '\n' ' ' | sed 's/ *$//'; }
th_pid_frozen(){ [ "$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null)" = T ] && return 0 || return 1; }
th_thermald_json(){
  local sup=0 pids="" run=0 paused=0 all_frozen=1 p flag=0 bin=""
  if th_thermald_supported; then
    sup=1
    pids=$(th_thermald_pids)
    [ -n "$pids" ] && run=1
    if [ -n "$pids" ]; then
      for p in $pids; do th_pid_frozen "$p" || all_frozen=0; done
      [ "$all_frozen" = 1 ] && paused=1
    fi
  fi
  [ -f "$TH_STATE" ] && flag=1
  bin=$(th_thermald_bin 2>/dev/null)
  printf '{"supported":%s,"running":%s,"paused":%s,"flag":%s,"pids":"%s","bin":"%s","brand":"%s"}' \
    "$sup" "$run" "$paused" "$flag" "$pids" "$(json_escape "$bin")" "$(json_escape "$(getprop ro.product.brand 2>/dev/null)")"
}
th_thermald_pause(){
  local pids p st
  if ! th_thermald_supported; then echo "当前设备不支持该温控控制" >&2; return 2; fi
  pids=$(th_thermald_pids)
  if [ -z "$pids" ]; then echo "mi_thermald 当前未运行，无需暂停" >&2; return 1; fi
  for p in $pids; do
    kill -STOP "$p" 2>/dev/null || { echo "暂停 mi_thermald 失败（无权限，pid $p）" >&2; return 1; }
  done
  sleep 0.2
  for p in $pids; do
    st=$(awk '{print $3}' "/proc/$p/stat" 2>/dev/null)
    [ "$st" = T ] || { echo "暂停未生效（pid $p 状态: ${st:-已退出}）" >&2; return 1; }
  done
  echo 1 > "$TH_STATE"
  log "thermal: mi_thermald paused pids=$pids (SIGSTOP; 内核硬件高温保护不受影响)"
  echo "已暂停 mi_thermald（SIGSTOP，pid: $pids）。注意：系统可能自动复活该服务。"
  return 0
}
th_thermald_resume(){
  local pids p
  if ! th_thermald_supported; then echo "当前设备不支持该温控控制" >&2; return 2; fi
  pids=$(th_thermald_pids)
  for p in $pids; do kill -CONT "$p" 2>/dev/null || true; done
  sleep 0.2
  rm -f "$TH_STATE"
  if [ -n "$pids" ]; then
    for p in $pids; do th_pid_frozen "$p" && { echo "恢复失败：mi_thermald(pid $p) 仍处于暂停状态" >&2; return 1; }; done
    log "thermal: mi_thermald resumed pids=$pids"
    echo "已恢复 mi_thermald（SIGCONT，pid: $pids）"
  else
    log "thermal: mi_thermald resume (no running process, cleared flag)"
    echo "mi_thermald 当前未运行，已清除暂停标记（系统启动时会正常拉起）"
  fi
  rm -f "$TH_STATE"
  return 0
}
th_set_alert(){ # 阈值(°C)
  case "${1:-}" in ''|*[!0-9]*) echo "阈值必须是整数" >&2; return 2;; esac
  [ "$1" -ge 30 ] && [ "$1" -le 110 ] || { echo "阈值范围 30~110°C" >&2; return 2; }
  conf_set TEMP_ALERT "$1"
  echo "温度告警阈值已设为 $1°C"
}
th_json(){
  printf '{"temps":%s,"alert":%s,"thermald":%s}' "$(th_temps_json)" "$(th_alert_json)" "$(th_thermald_json)"
}
if [ "${0##*/}" = "thermal.sh" ]; then
  sub="${1:-json}"; shift 2>/dev/null
  case "$sub" in
    temps) th_temps_json; echo;;
    alert) th_alert_json; echo;;
    json) th_json; echo;;
    setalert) th_set_alert "${1:-}";;
    thermald)
      case "${1:-status}" in
        pause) th_thermald_pause;;
        resume) th_thermald_resume;;
        status) th_thermald_json; echo;;
        *) echo "unknown sub" >&2; exit 2;;
      esac;;
    *) echo "unknown sub" >&2; exit 2;;
  esac
  exit $?
fi
return 0 2>/dev/null || true
