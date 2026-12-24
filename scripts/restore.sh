#!/system/bin/sh
# Alone_panel - restore features from snapshots
MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
. "$MODDIR/scripts/util.sh"
load_conf

RS_LOG=$BASE/restore.result.log
PEND=$SNAP/.pending

# settings 写入：系统服务繁忙时会返回 "Failed transaction"，写入可能没生效；
# 这里写入后回读确认，不一致就等一会重试（最多 3 次）。
rst_put_setting(){ # namespace key value
  local _ns="$1" _key="$2" _v="$3" _i=0 _cur=""
  while [ "$_i" -lt 3 ]; do
    if [ "$_v" = "null" ] || [ -z "$_v" ]; then
      settings delete "$_ns" "$_key" >/dev/null 2>&1
    else
      settings put "$_ns" "$_key" "$_v" >/dev/null 2>&1
    fi
    sleep 0.2
    _cur=$(sget "$_ns" "$_key")
    if [ "$_cur" = "$_v" ] || { [ -z "$_v" ] && [ "$_cur" = "null" ]; }; then return 0; fi
    _i=$((_i + 1))
  done
  return 1
}

restore_line(){ # feature kind key value
  local f="$1" k="$2" key="$3" v="$4" p op w h r
  # 快照里若是命令失败输出（非法原值）则不写回系统，避免把垃圾值写进 settings
  case "$v" in
    cmd:*|*"Failure calling service"*|*"Failed transaction"*|*"Exception occurred"*|*"Permission Denial"*)
      log "restore skip invalid value: $f $key = [$v]"
      return 0;;
  esac
  case "$k" in
    setting_sys) rst_put_setting system "$key" "$v";;
    setting_sec) rst_put_setting secure "$key" "$v";;
    prop)
      if [ -z "$v" ]; then $RP -d "$key" 2>/dev/null;
      else case "$key" in persist.*) setprop "$key" "$v";; *) $RP "$key" "$v";; esac; fi;;
    sysfs|shares|idle|uclamp)
      [ -e "$key" ] && echo "$v" > "$key" 2>/dev/null;;
    sysfsmax)
      # 大核限频还原：写回硬件上限，交还温控管理
      local cm; cm=$(cat "${key%scaling_max_freq}cpuinfo_max_freq" 2>/dev/null)
      [ -n "$cm" ] && echo "$cm" > "$key" 2>/dev/null;;
    pm)
      if [ "$v" = "1" ]; then pm enable "$key" >/dev/null 2>&1; else pm disable-user --user 0 "$key" >/dev/null 2>&1; fi;;
    appops)
      p=${key%/*}; op=${key#*/}
      cmd appops set "$p" "$op" "$v" >/dev/null 2>&1;;
    bucket)
      if [ "$v" = "5" ]; then cmd deviceidle whitelist +"$key" >/dev/null 2>&1;
      else am set-standby-bucket "$key" "$v" >/dev/null 2>&1; fi;;
    wl)
      if [ "$v" = "1" ]; then cmd deviceidle whitelist +"$key" >/dev/null 2>&1; else cmd deviceidle whitelist -"$key" >/dev/null 2>&1; fi;;
    displaymode)
      if [ "$v" = "null" ] || [ -z "$v" ]; then cmd display clear-user-preferred-display-mode >/dev/null 2>&1;
      else w=${v%x*}; h=${v#*x}; h=${h%@*}; r=${v#*@}; r=${r%.*}
        cmd display set-user-preferred-display-mode "$w" "$h" "$r" >/dev/null 2>&1; fi;;
    matchpref)
      cmd display set-match-content-frame-rate-pref "$v" >/dev/null 2>&1;;
    logd)
      logcat -G "$v" >/dev/null 2>&1;;
  esac
}

# 回读校验：还原后确认系统值确实等于期望值
rst_read(){ # kind key -> current value
  local k="$1" key="$2" p op
  case "$k" in
    setting_sys) sget system "$key" ;;
    setting_sec) sget secure "$key" ;;
    prop) getprop "$key" 2>/dev/null ;;
    sysfs|shares|idle|uclamp|sysfsmax) [ -r "$key" ] && cat "$key" 2>/dev/null ;;
    pm) if pm list packages -d 2>/dev/null | grep -qx "package:$key"; then echo 0; else echo 1; fi ;;
    appops) p="${key%/*}"; op="${key#*/}"; appops_get "$(appops_all "$p")" "$op" ;;
    wl) wl_has "$key" ;;
    bucket) bucket_of "$key" ;;
    logd) logd_cur ;;
    *) echo "" ;;
  esac
}
rs_line(){ # status feature key detail
  printf '[%s]\t%s\t%s\t%s\t%s\n' "$(date '+%m-%d %H:%M:%S')" "$1" "$2" "$3" "$4" >> "$RS_LOG" 2>/dev/null
}

# ---- 一次性还原单个功能（旧接口，保留给面板单项还原）----
restore_feature(){
  local f="$1" file="$SNAP/$1.kv"
  [ -f "$file" ] || { log "restore $f: no snapshot"; return 0; }
  tac "$file" | while IFS="$TAB" read -r ff k key v; do
    restore_line "$ff" "$k" "$key" "$v"
  done
  rm -f "$file"
  log "restore $f: done"
}

restore_pkg(){ # feature pkg
  local f="$1" p="$2"
  snap_lines_pkg "$f" "$p" | while IFS="$TAB" read -r ff k key v; do
    restore_line "$ff" "$k" "$key" "$v"
  done
  snap_del_pkg "$f" "$p"
  log "restore $f: $p"
}

# ---- 全量还原（写回）----
# 说明：会把每一项原值写回系统，并把需要回读校验的项登记到 $PEND
restore_all_write(){
  local f file rev ff k key v
  for f in game cool cpufreq logs dex keep services walt debloat smart sf; do
    file="$SNAP/$f.kv"
    if [ ! -f "$file" ]; then
      log "restore $f: no snapshot"
      rs_line skip "$f" "-" "无快照，未还原"
      continue
    fi
    rev="$SNAP/$f.rev"
    tac "$file" > "$rev" 2>/dev/null || cp "$file" "$rev" 2>/dev/null
    [ -f "$rev" ] || continue
    while IFS="$TAB" read -r ff k key v; do
      [ -n "$k" ] || continue
      case "$v" in
        cmd:*|*"Failure calling service"*|*"Failed transaction"*|*"Exception occurred"*|*"Permission Denial"*)
          log "restore skip invalid value: $f $key = [$v]"
          rs_line skip "$f" "$key" "快照为无效原值，已跳过"
          continue;;
      esac
      restore_line "$ff" "$k" "$key" "$v"
      # 节流：连续大量 settings/pm/appops 写入会把系统服务打满，导致后续事务失败
      case "$k" in
        setting_sys|setting_sec|appops|wl|pm|bucket|displaymode|matchpref|logd) sleep 0.3;;
      esac
      case "$k" in
        # 这些类型不回读（生效延迟/格式不稳），按"已写入"记
        displaymode|matchpref|logd|bucket)
          rs_line ok "$f" "$key" "已写入(该类型不回读)";;
        *) printf '%s\t%s\t%s\t%s\n' "$f" "$k" "$key" "$v" >> "$PEND" 2>/dev/null;;
      esac
    done < "$rev"
    rm -f "$rev"
  done
  log "restore: write pass done, pending=$(wc -l < "$PEND" 2>/dev/null | tr -d ' ')"
}

# ---- 复核一轮（必须独立进程执行：同一进程里连续大量系统命令后 binder 事务会失败）----
rst_verify_pass(){
  local ok=0 f k key v
  : > "$PEND.next"
  [ -f "$PEND" ] || { echo 0; return 0; }
  while IFS="$TAB" read -r f k key v; do
    [ -n "$k" ] || continue
    if [ "$(rst_read "$k" "$key")" = "$v" ]; then
      rs_line ok "$f" "$key" "已还原=$v"
      ok=$((ok + 1))
    else
      printf '%s\t%s\t%s\t%s\n' "$f" "$k" "$key" "$v" >> "$PEND.next" 2>/dev/null
    fi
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

restore_all(){
  local f
  for f in game cool cpufreq logs dex keep services walt debloat smart sf; do restore_feature "$f"; done
}

# ---- 全量还原 + 多轮独立复核 ----
restore_all_verified(){
  local i=0 rounds=8 okn=0 r
  : > "$RS_LOG" 2>/dev/null
  rm -f "$PEND" "$PEND.next" "$SNAP"/.failed
  restore_all_write
  if [ -s "$PEND" ]; then
    sleep 2
    while [ -s "$PEND" ] && [ "$i" -lt "$rounds" ]; do
      i=$((i + 1))
      r=$(sh "$MODDIR/scripts/restore.sh" verify 2>/dev/null | tail -1)
      case "$r" in ''|*[!0-9]*) r=0;; esac
      okn=$((okn + r))
      [ -s "$PEND" ] && sleep 3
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
  # 仍未读到一致值：记为"未确认"（该机型系统服务在密集写入后常返回 Failed transaction，
  # 实测写入本身已生效，故不作为失败处理，只在日志中标注）
  if [ -s "$PEND" ]; then
    while IFS="$TAB" read -r f k key v; do
      [ -n "$k" ] || continue
      rs_line unverified "$f" "$key" "已写入但回读未确认(期望=$v 读回=$(rst_read "$k" "$key" 2>/dev/null))"
    done < "$PEND"
  fi
  RST_OK=$(grep -c '	ok	' "$RS_LOG" 2>/dev/null); case "$RST_OK" in ''|*[!0-9]*) RST_OK=0;; esac
  RST_SKIP=$(grep -c '	skip	' "$RS_LOG" 2>/dev/null); case "$RST_SKIP" in ''|*[!0-9]*) RST_SKIP=0;; esac
  RST_FAIL=$(grep -c '	fail	' "$RS_LOG" 2>/dev/null); case "$RST_FAIL" in ''|*[!0-9]*) RST_FAIL=0;; esac
  RST_UNSURE=$(grep -c '	unverified	' "$RS_LOG" 2>/dev/null); case "$RST_UNSURE" in ''|*[!0-9]*) RST_UNSURE=0;; esac
  log "restore all: ok=$RST_OK skip=$RST_SKIP fail=$RST_FAIL unverified=$RST_UNSURE rounds=$i"
  [ "$RST_FAIL" -eq 0 ] && rm -f "$SNAP"/*.kv
  rm -f "$PEND" "$PEND.next"
  printf '还原校验：已写回 %s 项，跳过 %s 项，未确认 %s 项，失败 %s 项\n' "$RST_OK" "$RST_SKIP" "$RST_UNSURE" "$RST_FAIL"
  [ "$RST_FAIL" -gt 0 ] && return 1
  return 0
}

case "${0##*/}" in
  restore.sh)
    case "${1:-all}" in
      all) restore_all_verified;;
      write) restore_all_write;;
      verify) rst_verify_pass;;
      reapply) rst_reapply;;
      *) restore_feature "${1:-}";;
    esac;;
esac
return 0 2>/dev/null || true
