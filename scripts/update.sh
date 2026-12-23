#!/system/bin/sh
# Alone_panel - update check / announce / notify / download
# 用法: update.sh check|notify|download|install
# 国内网络友好：优先 jsDelivr（可直连），GitHub 作为兜底
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
BASE=/data/adb/Alone_panel
. "$MODDIR/scripts/util.sh"

REPO=2086018138/Alone_panel
BRANCH=main
# 镜像前缀（按国内可达性排序）
CDN_1="https://cdn.jsdelivr.net/gh/$REPO"
CDN_2="https://fastly.jsdelivr.net/gh/$REPO"
CDN_3="https://gcore.jsdelivr.net/gh/$REPO"
RAW="https://raw.githubusercontent.com/$REPO/$BRANCH"
PROXY_RAW="https://gh-proxy.com/https://raw.githubusercontent.com/$REPO/$BRANCH"
PROXY_REL="https://gh-proxy.com/https://github.com/$REPO/releases/download"
GH_REL="https://github.com/$REPO/releases/download"
API_JS="https://data.jsdelivr.com/v1/packages/gh/$REPO"

STATE=$BASE/update.state
LOGU=$BASE/update.log
DL=$BASE/download
mkdir -p "$DL"

ulog(){ printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOGU"; }
cur_ver(){ sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null | head -1; }

# 版本比较：$1 > $2 则为真（busybox 无 sort -V，逐段数字比较）
ver_gt(){
  [ -z "$1" ] && return 1
  [ "$1" = "$2" ] && return 1
  local a b i A B
  a=$(printf '%s' "$1" | sed 's/^v//')
  b=$(printf '%s' "$2" | sed 's/^v//')
  i=1
  while [ "$i" -le 4 ]; do
    A=$(printf '%s' "$a" | cut -d. -f"$i"); B=$(printf '%s' "$b" | cut -d. -f"$i")
    [ -z "$A" ] && A=0; [ -z "$B" ] && B=0
    case "$A" in ''|*[!0-9]*) A=0;; esac
    case "$B" in ''|*[!0-9]*) B=0;; esac
    if [ "$A" -gt "$B" ]; then return 0; fi
    if [ "$A" -lt "$B" ]; then return 1; fi
    i=$((i + 1))
  done
  return 1
}

# 通过 jsDelivr API 取最新 tag（避开 CDN 缓存陈旧）
latest_tag(){
  curl -fsSL --max-time 10 "$API_JS" 2>/dev/null \
    | tr ',' '\n' | sed -n 's/.*"version"[ ]*:[ ]*"\([^"]*\)".*/v\1/p' | head -1
}

# 抓 update.json（按镜像顺序）
fetch_remote(){
  local raw u tag="$1"
  for u in "$CDN_1@$tag" "$CDN_2@$tag" "$CDN_3@$tag" "$CDN_1@$BRANCH" "$CDN_2@$BRANCH" "$CDN_3@$BRANCH" "$RAW" "$PROXY_RAW"; do
    raw=$(curl -fsSL --max-time 8 "$u/update.json" 2>/dev/null)
    [ -n "$raw" ] && { R_SOURCE="$u"; break; }
  done
  [ -z "$raw" ] && return 1
  R_VERSION=$(printf '%s' "$raw" | sed -n 's/.*"version"[ ]*:[ ]*"\([^"]*\)".*/\1/p' | head -1)
  R_TITLE=$(printf '%s' "$raw" | sed -n 's/.*"title"[ ]*:[ ]*"\([^"]*\)".*/\1/p' | head -1)
  R_NOTES=$(printf '%s' "$raw" | sed -n 's/.*"notes"[ ]*:[ ]*"\([^"]*\)".*/\1/p' | head -1)
  R_URL=$(printf '%s' "$raw" | sed -n 's/.*"url"[ ]*:[ ]*"\([^"]*\)".*/\1/p' | head -1)
  R_DL=$(printf '%s' "$raw" | sed -n 's/.*"download"[ ]*:[ ]*"\([^"]*\)".*/\1/p' | head -1)
  R_MAND=$(printf '%s' "$raw" | sed -n 's/.*"mandatory"[ ]*:[ ]*\(true\|false\).*/\1/p' | head -1)
  [ -z "$R_MAND" ] && R_MAND=false
  [ -n "$R_VERSION" ] || return 1
}

# GitHub Releases 兜底探测
gh_latest(){
  curl -fsSL --max-time 10 -o /dev/null -w '%{url_effective}' "$GH_REL/../latest" 2>/dev/null \
    | sed -n 's#.*/tag/\(v[0-9.]*\).*#\1#p' | head -1
}

check(){
  local cv new="" tag
  cv=$(cur_ver)
  R_VERSION=""; R_TITLE=""; R_NOTES=""; R_URL=""; R_DL=""; R_MAND=false; R_SOURCE=""
  tag=$(latest_tag)
  if [ -n "$tag" ]; then
    fetch_remote "$tag" || true
    [ -n "$R_VERSION" ] && new="$R_VERSION"
  fi
  if [ -z "$new" ]; then
    fetch_remote "$BRANCH" || true
    [ -n "$R_VERSION" ] && new="$R_VERSION"
  fi
  if [ -z "$new" ]; then
    new=$(gh_latest)
  fi
  if [ -z "$new" ]; then
    printf '{"ok":false,"error":"无法连接更新源（请检查网络）"}\n'
    return 1
  fi
  if ver_gt "$new" "$cv"; then
    local dl
    dl=$(dl_candidates "$new" | head -1)
    printf '{"ok":true,"update":1,"current":"%s","latest":"%s","title":"%s","notes":"%s","url":"%s","download":"%s","mandatory":%s}\n' \
      "$cv" "$new" "${R_TITLE:-新版本 $new}" "${R_NOTES:-}" "${R_URL:-https://github.com/$REPO/releases}" "$dl" "$R_MAND"
  else
    printf '{"ok":true,"update":0,"current":"%s","latest":"%s"}\n' "$cv" "$new"
  fi
}

# 生成候选下载地址（国内优先）
dl_candidates(){
  local ver="$1" tag c
  tag=$(printf '%s' "$ver" | sed 's/^v//')
  for c in "$CDN_1@$ver" "$CDN_2@$ver" "$CDN_3@$ver"; do
    printf '%s/release/Alone_panel-%s.zip\n' "$c" "$tag"
  done
  printf '%s/%s/Alone_panel-%s.zip\n' "$PROXY_REL" "$ver" "$tag"
  printf '%s/%s/Alone_panel-%s.zip\n' "$GH_REL" "$ver" "$tag"
}

download(){
  local ver="$1" u out="$DL/Alone_panel-$(printf '%s' "$1" | sed 's/^v//').zip" tag
  [ -z "$ver" ] && { echo "no version"; return 2; }
  tag=$(printf '%s' "$ver" | sed 's/^v//')
  for u in $(dl_candidates "$ver"); do
    curl -fL --max-time 180 -o "$out" "$u" 2>/dev/null || { rm -f "$out"; continue; }
    # 校验 zip magic
    if [ "$(head -c 2 "$out" 2>/dev/null)" = "PK" ]; then
      echo "$out"; return 0
    fi
    rm -f "$out"
  done
  echo "download failed"; return 1
}

# 守护调用：仅在新版本时发一次通知
notify(){
  local cv new tag key
  cv=$(cur_ver)
  R_VERSION=""; R_TITLE=""; R_NOTES=""; R_URL=""; R_DL=""; R_MAND=false; R_SOURCE=""
  tag=$(latest_tag)
  if [ -n "$tag" ]; then fetch_remote "$tag" || true; fi
  new="$R_VERSION"
  [ -z "$new" ] && { fetch_remote "$BRANCH" || true; new="$R_VERSION"; }
  [ -z "$new" ] && new=$(gh_latest)
  [ -n "$new" ] || return 1
  ver_gt "$new" "$cv" || return 1
  key=$(printf '%s' "$new" | sed 's/[^0-9.]//g')
  [ -f "$STATE" ] && grep -q "$new" "$STATE" 2>/dev/null && return 1
  printf '%s\n' "$new" >> "$STATE"
  local title="${R_TITLE:-系统调度面板 有新版本 $new}"
  local body="${R_NOTES:-发现新版本 $new，可在面板中更新}"
  cmd notification post alone_panel_update "$body" -t "$title" -S bigtext "$body" >/dev/null 2>&1
  ulog "notify: $new pushed to user (src=${R_SOURCE:-?})"
  return 0
}

case "${1:-check}" in
  check) check;;
  notify) notify;;
  download)
    r=$(sh "$MODDIR/scripts/update.sh" check)
    ver=$(printf '%s' "$r" | sed -n 's/.*"latest":"\([^"]*\)".*/\1/p')
    [ -z "$ver" ] && { echo "no version"; exit 1; }
    sh "$MODDIR/scripts/update.sh" download "$ver";;
  install)
    z=$(ls -t "$DL"/*.zip 2>/dev/null | head -1)
    [ -n "$z" ] || { echo "no package"; exit 1; }
    /data/adb/ksu/bin/ksud module install "$z" >/dev/null 2>&1 && { echo "installed"; exit 0; }
    echo "install failed"; exit 1;;
  *) check;;
esac
