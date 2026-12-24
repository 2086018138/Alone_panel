#!/system/bin/sh
# Alone_panel - restore features from snapshots
MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
. "$MODDIR/scripts/util.sh"
load_conf

restore_line(){ # feature kind key value
  local f="$1" k="$2" key="$3" v="$4" p op w h r
  # 快照里若是命令失败输出（非法原值）则不写回系统，避免把垃圾值写进 settings
  case "$v" in
    cmd:*|*"Failure calling service"*|*"Failed transaction"*|*"Exception occurred"*|*"Permission Denial"*)
      log "restore skip invalid value: $f $key = [$v]"
      return 0;;
  esac
  case "$k" in
    setting_sys)
      if [ "$v" = "null" ] || [ -z "$v" ]; then settings delete system "$key" >/dev/null 2>&1; else settings put system "$key" "$v" >/dev/null 2>&1; fi;;
    setting_sec)
      if [ "$v" = "null" ] || [ -z "$v" ]; then settings delete secure "$key" >/dev/null 2>&1; else settings put secure "$key" "$v" >/dev/null 2>&1; fi;;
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

restore_all(){
  local f
  for f in game cool cpufreq logs dex keep services walt debloat smart sf; do restore_feature "$f"; done
}

case "${0##*/}" in
  restore.sh)
    if [ "${1:-all}" = "all" ]; then restore_all; else restore_feature "$1"; fi;;
esac
return 0 2>/dev/null || true