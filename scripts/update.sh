#!/system/bin/sh
# Alone_panel - 更新入口
# 所有耗时操作都在独立会话(setsid)里跑，主命令毫秒级返回，绝不阻塞 WebUI
# 用法:
#   update.sh info            读上次检查结果（毫秒级）
#   update.sh bgcheck         启动后台检查（立即返回）
#   update.sh dlstate         读下载/安装状态（毫秒级）
#   update.sh bgdownload <v>  启动后台下载（立即返回）
#   update.sh bginstall       启动后台安装（立即返回）
#   update.sh notify          检查+推送通知（守护用，放后台调用）
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
BASE=/data/adb/Alone_panel
. "$MODDIR/scripts/util.sh"

REPO=2086018138/Alone_panel
BRANCH=main
# 国内更新通道（不直连 GitHub）：jsDelivr CDN + gh-proxy / ghproxy 国内加速镜像
CDN_1="https://cdn.jsdelivr.net/gh/$REPO"
CDN_2="https://fastly.jsdelivr.net/gh/$REPO"
CDN_3="https://gcore.jsdelivr.net/gh/$REPO"
PROXY_RAW="https://gh-proxy.com/https://raw.githubusercontent.com/$REPO/$BRANCH"
PROXY_RAW2="https://ghproxy.net/https://raw.githubusercontent.com/$REPO/$BRANCH"
PROXY_REL="https://gh-proxy.com/https://github.com/$REPO/releases/download"
PROXY_REL2="https://ghproxy.net/https://github.com/$REPO/releases/download"

TRUST=$BASE/trusted.sha256
STATE=$BASE/update.state
LOGU=$BASE/update.log
INFO=$BASE/update.info
DLSTATE=$BASE/update.dl
DL=$BASE/download
BGJOB="$MODDIR/scripts/bgjob.sh"
mkdir -p "$DL"

ulog(){ printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOGU"; }
valid_ver(){
  [ "${#1}" -le 64 ] || return 1
  case "$1" in ''|[!A-Za-z0-9]*|*[!A-Za-z0-9._-]*) return 1;; *) return 0;; esac
}
cur_ver(){ sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null | head -1; }
# 版本规范化：去空白与 v/V 前缀，只保留数字点分（2.0.1）
ver_core(){ printf '%s' "$1" | tr -d ' \t\r\n' | sed 's/^[vV]//'; }
# 展示统一大写 V 前缀
ver_disp(){ _vdd=$(ver_core "$1"); [ -n "$_vdd" ] && printf 'V%s' "$_vdd" || printf '%s' "$1"; }

ver_gt(){
  [ -n "$1" ] || return 1
  _va=$(ver_core "$1"); _vb=$(ver_core "$2")
  [ -n "$_vb" ] || return 0
  [ "$_va" = "$_vb" ] && return 1
  local _vi _vA _vB
  _vi=1
  while [ "$_vi" -le 4 ]; do
    _vA=$(printf '%s' "$_va" | cut -d. -f"$_vi"); _vB=$(printf '%s' "$_vb" | cut -d. -f"$_vi")
    [ -z "$_vA" ] && _vA=0; [ -z "$_vB" ] && _vB=0
    case "$_vA" in ''|*[!0-9]*) _vA=0;; esac
    case "$_vB" in ''|*[!0-9]*) _vB=0;; esac
    if [ "$_vA" -gt "$_vB" ]; then return 0; fi
    if [ "$_vA" -lt "$_vB" ]; then return 1; fi
    _vi=$((_vi + 1))
  done
  return 1
}

# 用独立会话启动后台任务（避免被调用方会话回收）
spawn(){
  if command -v setsid >/dev/null 2>&1; then
    setsid sh "$BGJOB" "$@" </dev/null >>"$BASE/update.worker.log" 2>&1 &
  else
    nohup sh "$BGJOB" "$@" </dev/null >>"$BASE/update.worker.log" 2>&1 &
  fi
}

# 守护用：检查更新并推送通知（自身放后台，不拖慢守护）
notify(){
  local cv new title body
  cv=$(cur_ver)
  # 复用 bgjob 的并发探测并顺手刷新 update.info（面板读缓存即可看到最新）
  if [ ! -f "$BASE/update.check.lock" ] || [ $(( $(date +%s) - $(stat -c %Y "$BASE/update.check.lock" 2>/dev/null || echo 0) )) -ge 45 ]; then
    touch "$BASE/update.check.lock"
    sh "$BGJOB" check >/dev/null 2>&1
  fi
  [ -f "$INFO" ] || return 1
  new=$(sed -n 's/.*"latest"[ ]*:[ ]*"\([^"]*\)".*/\1/p' "$INFO" | head -1)
  [ -n "$new" ] || return 1
  ver_gt "$new" "$cv" || return 1
  [ -f "$STATE" ] && grep -q "$new" "$STATE" 2>/dev/null && return 1
  title=$(sed -n 's/.*"title"[ ]*:[ ]*"\([^"]*\)".*/\1/p' "$INFO" | head -1)
  body=$(sed -n 's/.*"notes"[ ]*:[ ]*"\([^"]*\)".*/\1/p' "$INFO" | head -1)
  [ -z "$title" ] && title="系统调度面板 有新版本 $new"
  [ -z "$body" ] && body="发现新版本 $new，可在面板中更新"
  printf '%s\n' "$new" >> "$STATE"
  cmd notification post alone_panel_update "$body" -t "$title" -S bigtext "$body" >/dev/null 2>&1
  ulog "notify: $new pushed to user"
  return 0
}

spawn_and_probe(){
  local best="" u vv _pts
  _pts=$(date +%s)
  for u in "$CDN_1@$BRANCH" "$CDN_2@$BRANCH" "$PROXY_RAW" "$PROXY_RAW2"; do
    vv=$(curl -fsSL --max-time 6 "$u/update.json?t=$_pts" 2>/dev/null | sed -n 's/.*"version"[ ]*:[ ]*"\([^"]*\)".*/\1/p' | head -1)
    [ -n "$vv" ] && { ver_gt "$vv" "$best" && best="$vv"; }
  done
  printf '%s' "$best"
}

fetch_notes_quick(){
  local ver="$1" raw u _fts
  _fts=$(date +%s)
  for u in "$CDN_1@$ver" "$PROXY_RAW" "$PROXY_RAW2"; do
    raw=$(curl -fsSL --max-time 6 "$u/update.json?t=$_fts" 2>/dev/null)
    [ -n "$raw" ] && { printf '%s' "$raw"; return 0; }
  done
  return 1
}

case "${1:-info}" in
  policy)
    _blocked=false; [ ! -f "$BASE/update.install-blocked" ] || _blocked=true
    printf '{"installBlocked":%s,"trustedVersions":[' "$_blocked"
    if [ -f "$TRUST" ]; then
      awk 'NF>=2 && $1 ~ /^[A-Za-z0-9][A-Za-z0-9._-]*$/ && length($1)<=64 && $2 ~ /^[0-9a-fA-F]+$/ && length($2)==64 {if(n++)printf ","; printf "\"%s\"", $1}' "$TRUST"
    fi
    printf '],"checksumPolicy":"local-sha256"}\n';;
  info)
    [ -f "$INFO" ] && cat "$INFO" || printf '{"ok":true,"update":0,"pending":1}\n';;
  bgcheck)
    _ckl="$BASE/update.check.lock"
    if [ -f "$_ckl" ] && [ $(( $(date +%s) - $(stat -c %Y "$_ckl" 2>/dev/null || echo 0) )) -lt 45 ]; then
      echo already
    else
      touch "$_ckl"
      printf '{"ok":true,"update":0,"pending":1}\n' > "$INFO.tmp.$$" && mv "$INFO.tmp.$$" "$INFO"
      spawn check
      echo started
    fi;;
  dlstate)
    if [ -f "$DLSTATE" ]; then
      _ds=$(cat "$DLSTATE" 2>/dev/null)
      # stale 检测：downloading 状态超过 4 分钟说明后台任务已死，返回 failed 避免 UI 永远轮询
      case "$_ds" in
        *downloading*|*installing*)
          _now=$(date +%s); _mt=$(stat -c %Y "$DLSTATE" 2>/dev/null || echo 0)
          if [ $((_now - _mt)) -gt 240 ]; then
            printf '{"state":"failed","err":"stale"}'
          else
            printf '%s' "$_ds"
          fi;;
        *) printf '%s' "$_ds";;
      esac
    else
      printf '{"state":"idle"}\n'
    fi;;
  bgdownload)
    valid_ver "$2" || { echo badver; exit 2; }
    _dll="$BASE/update.dl.lock"
    if [ -f "$_dll" ] && [ $(( $(date +%s) - $(stat -c %Y "$_dll" 2>/dev/null || echo 0) )) -lt 120 ]; then
      echo already
      exit 0
    fi
    touch "$_dll"
    printf '{"state":"downloading","ver":"%s"}' "$2" > "$DLSTATE.tmp" && mv "$DLSTATE.tmp" "$DLSTATE"
    spawn download "$2"
    echo started;;
  install|bginstall)
    if [ -f "$BASE/update.install-blocked" ]; then
      printf '{"state":"failed","err":"install blocked"}\n' > "$DLSTATE.tmp.$$" && mv "$DLSTATE.tmp.$$" "$DLSTATE"
      echo 'install blocked (update.install-blocked)' >&2
      exit 3
    fi
    printf '{"state":"installing"}' > "$DLSTATE.tmp" && mv "$DLSTATE.tmp" "$DLSTATE"
    spawn install
    echo started;;
  notify) notify;;
  notice)
    # 远程公告：只读缓存 + 过期才后台刷。毫秒级返回，绝不阻塞面板。
    _nlock="$BASE/notice.lock"
    _nat=$(cat "$BASE/notice.at" 2>/dev/null); case "$_nat" in ''|*[!0-9]*) _nat=0;; esac
    # 没有公告时 30 分钟复查一次（撤下/上线都能较快生效）；已有公告时 6 小时复查
    _nttl=1800
    if [ -s "$BASE/notice.json" ] && grep -q '"text"' "$BASE/notice.json" 2>/dev/null; then _nttl=21600; fi
    if [ $(( $(date +%s) - _nat )) -ge $_nttl ]; then
      if ! { [ -f "$_nlock" ] && [ $(( $(date +%s) - $(stat -c %Y "$_nlock" 2>/dev/null || echo 0) )) -lt 300 ]; }; then
        touch "$_nlock" 2>/dev/null
        spawn notice
      fi
    fi
    [ -s "$BASE/notice.json" ] && cat "$BASE/notice.json" || printf '{}'
    echo;;
  trust)
    # 手工信任某版本的 sha256：update.sh trust <ver> <sha256>
    valid_ver "$2" || { echo badver; exit 2; }
    case "$3" in ''|*[!0-9a-fA-F]*) echo badhash; exit 2;; esac
    [ ${#3} -eq 64 ] || { echo badhash; exit 2; }
    mkdir -p "$BASE"
    _tv=$(ver_core "$2")
    if [ -f "$TRUST" ]; then
      awk -v v="$_tv" 'BEGIN{OFS=" "} /^[[:space:]]*#/ {next} NF>=2 {k=$1; sub(/^[vV]/,"",k); if(k==v) next; print}' "$TRUST" > "$TRUST.tmp" && mv "$TRUST.tmp" "$TRUST"
    fi
    _th=$(printf '%s' "$3" | tr 'A-F' 'a-f')
    printf '%s %s\n' "$(ver_disp "$2")" "$_th" >> "$TRUST"
    chmod 600 "$TRUST"
    ulog "trust: $2 = $3"
    echo ok;;
  trustsync)
    # 只同步白名单，不下载：仓库白名单里登记过才写进本机信任表
    valid_ver "$2" || { echo badver; exit 2; }
    exec sh "$MODDIR/scripts/bgjob.sh" synctrust "$2";;
  download)
    valid_ver "$2" || { echo badver; exit 2; }
    exec sh "$0" bgdownload "$2";;
  *) [ -f "$INFO" ] && cat "$INFO" || printf '{"ok":true,"update":0}\n';;
esac
