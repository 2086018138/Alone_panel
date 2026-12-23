#!/system/bin/sh
# Alone_panel - 后台任务执行器（由 update.sh 用 setsid 调用，独立会话不受调用方影响）
# 用法: bgjob.sh check|download <ver>|install
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
BASE=/data/adb/Alone_panel
INFO=$BASE/update.info
DLSTATE=$BASE/update.dl
DL=$BASE/download
LOGU=$BASE/update.log
mkdir -p "$DL"

REPO=2086018138/Alone_panel
BRANCH=main
CDN_1="https://cdn.jsdelivr.net/gh/$REPO"
CDN_2="https://fastly.jsdelivr.net/gh/$REPO"
CDN_3="https://gcore.jsdelivr.net/gh/$REPO"
RAW="https://raw.githubusercontent.com/$REPO/$BRANCH"
PROXY_RAW="https://gh-proxy.com/https://raw.githubusercontent.com/$REPO/$BRANCH"
PROXY_REL="https://gh-proxy.com/https://github.com/$REPO/releases/download"
GH_REL="https://github.com/$REPO/releases/download"

ulog(){ printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOGU"; }
cur_ver(){ sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null | head -1; }

ver_gt(){
  [ -z "$1" ] && return 1
  [ "$1" = "$2" ] && return 1
  _vga=$(printf '%s' "$1" | sed 's/^v//'); _vgb=$(printf '%s' "$2" | sed 's/^v//')
  _vgi=1
  while [ "$_vgi" -le 4 ]; do
    _vgA=$(printf '%s' "$_vga" | cut -d. -f"$_vgi"); _vgB=$(printf '%s' "$_vgb" | cut -d. -f"$_vgi")
    [ -z "$_vgA" ] && _vgA=0; [ -z "$_vgB" ] && _vgB=0
    case "$_vgA" in ''|*[!0-9]*) _vgA=0;; esac
    case "$_vgB" in ''|*[!0-9]*) _vgB=0;; esac
    if [ "$_vgA" -gt "$_vgB" ]; then return 0; fi
    if [ "$_vgA" -lt "$_vgB" ]; then return 1; fi
    _vgi=$((_vgi + 1))
  done
  return 1
}

# 并发探测：多个源同时 curl（总耗时=最慢一个，而非 5 个相加）
probe_latest(){
  _plbest=""
  _pld="$BASE/.probe.$$"
  rm -rf "$_pld"; mkdir -p "$_pld" 2>/dev/null
  _pli=0
  for _plu in "$CDN_1@$BRANCH" "$RAW" "$PROXY_RAW" "$CDN_2@$BRANCH" "$CDN_3@$BRANCH"; do
    _pli=$((_pli + 1))
    ( curl -fsSL --max-time 5 "$_plu/update.json" 2>/dev/null > "$_pld/$_pli" ) &
  done
  wait
  for _plf in "$_pld"/*; do
    [ -f "$_plf" ] || continue
    _plv=$(sed -n 's/.*"version"[ ]*:[ ]*"\([^"]*\)".*/\1/p' "$_plf" | head -1)
    [ -n "$_plv" ] && { ver_gt "$_plv" "$_plbest" && _plbest="$_plv"; }
  done
  rm -rf "$_pld"
  printf '%s' "$_plbest"
}

fetch_notes(){
  _fnver="$1"
  for _fnu in "$CDN_1@$_fnver" "$CDN_2@$_fnver" "$CDN_3@$_fnver" "$PROXY_RAW" "$RAW" "$CDN_1@$BRANCH"; do
    _fnraw=$(curl -fsSL --max-time 6 "$_fnu/update.json" 2>/dev/null)
    [ -n "$_fnraw" ] && { printf '%s' "$_fnraw"; return 0; }
  done
  return 1
}

# 注意：不要用 ver/tag 这类易被遮蔽的局部名（busybox ash 的 local 是动态作用域）
# 注意：busybox ash 的 local 是动态作用域，会覆盖调用方同名变量；
# 这里一律用 _ 前缀变量且不使用 local，避免循环里被清空
# 下载候选：@main 优先（CDN 已缓存，立即可用），再 @tag，再代理/GitHub
# 每个候选最多重试 2 次，应对 CDN 首次建缓存的瞬时 404
dl_candidates(){
  _dcver="$1"
  # 仓库内发布包文件名带 v（Alone_panel-v1.4.1.zip），直接用原始版本号拼接
  # tag 精确路径优先（对应版本的文件，CDN 缓存最准）
  for _dcc in "$CDN_1@$_dcver" "$CDN_2@$_dcver" "$CDN_3@$_dcver"; do
    printf '%s/release/Alone_panel-%s.zip\n' "$_dcc" "$_dcver"
  done
  # 分支路径兜底
  for _dcc in "$CDN_1@$BRANCH" "$CDN_2@$BRANCH" "$CDN_3@$BRANCH"; do
    printf '%s/release/Alone_panel-%s.zip\n' "$_dcc" "$_dcver"
  done
  printf '%s/%s/Alone_panel-%s.zip\n' "$PROXY_REL" "$_dcver" "$_dcver"
  printf '%s/%s/Alone_panel-%s.zip\n' "$GH_REL" "$_dcver" "$_dcver"
}

job_check(){
  _jccv=""; _jcnew=""; _jcraw=""; _jctitle=""; _jcnotes=""; _jcurl=""; _jcmand=""; _jcdl=""
  cv="$_jccv"; new="$_jcnew"; raw="$_jcraw"; title="$_jctitle"; notes="$_jcnotes"; url="$_jcurl"; mand="$_jcmand"; dl="$_jcdl"
  cv=$(cur_ver)
  new=$(probe_latest)
  if [ -z "$new" ]; then
    printf '{"ok":false,"error":"无法连接更新源"}' > "$INFO.tmp" && mv "$INFO.tmp" "$INFO"
    ulog "bgcheck: no source reachable"
    rm -f "$BASE/update.check.lock"
    return 0
  fi
  raw=$(fetch_notes "$new")
  title=$(printf '%s' "$raw" | sed -n 's/.*"title"[ ]*:[ ]*"\([^"]*\)".*/\1/p' | head -1)
  notes=$(printf '%s' "$raw" | sed -n 's/.*"notes"[ ]*:[ ]*"\([^"]*\)".*/\1/p' | head -1)
  url=$(printf '%s' "$raw" | sed -n 's/.*"url"[ ]*:[ ]*"\([^"]*\)".*/\1/p' | head -1)
  mand=$(printf '%s' "$raw" | sed -n 's/.*"mandatory"[ ]*:[ ]*\(true\|false\).*/\1/p' | head -1)
  [ -z "$mand" ] && mand=false
  [ -z "$title" ] && title="新版本 $new"
  [ -z "$notes" ] && notes=""
  [ -z "$url" ] && url="https://github.com/$REPO/releases"
  dl=$(dl_candidates "$new" | head -1)
  if ver_gt "$new" "$cv"; then
    printf '{"ok":true,"update":1,"current":"%s","latest":"%s","title":"%s","notes":"%s","url":"%s","download":"%s","mandatory":%s}' \
      "$cv" "$new" "$title" "$notes" "$url" "$dl" "$mand" > "$INFO.tmp" && mv "$INFO.tmp" "$INFO"
    ulog "bgcheck: found $new (current $cv)"
  else
    printf '{"ok":true,"update":0,"current":"%s","latest":"%s"}' "$cv" "$new" > "$INFO.tmp" && mv "$INFO.tmp" "$INFO"
    ulog "bgcheck: up to date ($cv)"
  fi
  rm -f "$BASE/update.check.lock"
}

job_download(){
  _dlver="$1"
  _dltag=$(printf '%s' "$_dlver" | sed 's/^v//')
  _dlout="$DL/Alone_panel-$_dltag.zip"
  rm -f "$_dlout"
  for _dlurl in $(dl_candidates "$_dlver"); do
    _dltry=1
    while [ "$_dltry" -le 2 ]; do
      rm -f "$_dlout"
      # 单候选超时控制住（45s），避免一个卡住的镜像拖死整个下载
      curl -fL --max-time 25 --connect-timeout 6 -o "$_dlout" "$_dlurl" 2>>"$LOGU.dl"
      _dlrc=$?
      ulog "dl try: rc=$_dlrc url=$_dlurl size=$(wc -c <"$_dlout" 2>/dev/null)"
      if [ "$(head -c 2 "$_dlout" 2>/dev/null)" = "PK" ]; then
        printf '{"state":"done","ver":"%s","path":"%s"}' "$_dlver" "$_dlout" > "$DLSTATE.tmp" && mv "$DLSTATE.tmp" "$DLSTATE"
        ulog "bgdownload: done $_dlout"
        rm -f "$BASE/update.dl.lock"
        return 0
      fi
      rm -f "$_dlout"
      # 404/HTTP错误（rc=22）重试无意义，直接换下一个候选；超时（28）才重试
      [ "$_dlrc" = "22" ] && break
      _dltry=$((_dltry + 1))
      sleep 1
    done
  done
  printf '{"state":"failed","ver":"%s"}' "$_dlver" > "$DLSTATE.tmp" && mv "$DLSTATE.tmp" "$DLSTATE"
  ulog "bgdownload: failed"
  rm -f "$BASE/update.dl.lock"
}

job_install(){
  _ilz=$(ls -t "$DL"/*.zip 2>/dev/null | head -1)
  z="$_ilz"
  if [ -z "$z" ]; then
    printf '{"state":"failed","err":"no package"}' > "$DLSTATE.tmp" && mv "$DLSTATE.tmp" "$DLSTATE"
    return 0
  fi
  printf '{"state":"installing"}' > "$DLSTATE.tmp" && mv "$DLSTATE.tmp" "$DLSTATE"
  if /data/adb/ksu/bin/ksud module install "$z" >/dev/null 2>&1; then
    printf '{"state":"installed"}' > "$DLSTATE.tmp" && mv "$DLSTATE.tmp" "$DLSTATE"
    ulog "bginstall: ok $z"
  else
    printf '{"state":"failed","err":"install failed"}' > "$DLSTATE.tmp" && mv "$DLSTATE.tmp" "$DLSTATE"
    ulog "bginstall: failed $z"
  fi
}

case "${1:-check}" in
  check) job_check;;
  download) job_download "$2";;
  install) job_install;;
  *) job_check;;
esac
