#!/system/bin/sh
# Alone_panel - update check / announce / notify
# 用法: update.sh check|notify|download|install
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
BASE=/data/adb/Alone_panel
. "$MODDIR/scripts/util.sh"

UPDATE_URL="${UPDATE_URL:-https://raw.githubusercontent.com/2086018138/Alone_panel/main/update.json}"
[ -f "$MODDIR/update.json" ] && [ -z "${UPDATE_URL_EXT:-}" ] && : # 仓库内置副本仅作备份
REPO=2086018138/Alone_panel
STATE=$BASE/update.state
LOGU=$BASE/update.log
DL=$BASE/download
mkdir -p "$DL"

ulog(){ printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOGU"; }

cur_ver(){ sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null | head -1; }

# 版本比较：$1 > $2 则为真（不依赖 sort -V，busybox 不支持）
ver_gt(){
  [ -z "$1" ] && return 1
  [ "$1" = "$2" ] && return 1
  local a b i A B
  a=$(printf '%s' "$1" | sed 's/^v//')
  b=$(printf '%s' "$2" | sed 's/^v//')
  # 逐段数字比较
  local i=1
  while [ "$i" -le 4 ]; do
    A=$(printf '%s' "$a" | cut -d. -f"$i"); B=$(printf '%s' "$b" | cut -d. -f"$i")
    [ -z "$A" ] && A=0
    [ -z "$B" ] && B=0
    case "$A" in ''|*[!0-9]*) A=0;; esac
    case "$B" in ''|*[!0-9]*) B=0;; esac
    if [ "$A" -gt "$B" ]; then return 0; fi
    if [ "$A" -lt "$B" ]; then return 1; fi
    i=$((i + 1))
  done
  return 1
}

# 读取远端 update.json（取关键字段）
fetch_remote(){
  local raw
  raw=$(curl -fsSL --max-time 12 "$UPDATE_URL" 2>/dev/null)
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

# GitHub Release 最新版本（备用通道）
fetch_release(){
  local tag
  tag=$(curl -fsSL --max-time 12 -o /dev/null -w '%{url_effective}' \
        "https://github.com/$REPO/releases/latest" 2>/dev/null | sed -n 's#.*/tag/\(v[0-9.]*\).*#\1#p' | head -1)
  [ -n "$tag" ] && printf '%s' "$tag"
}

check(){
  local cv new=""
  cv=$(cur_ver)
  R_VERSION=""; R_TITLE=""; R_NOTES=""; R_URL=""; R_DL=""; R_MAND=false
  fetch_remote || true
  [ -n "$R_VERSION" ] && new="$R_VERSION"
  if [ -z "$new" ]; then
    new=$(fetch_release)
  fi
  if [ -z "$new" ]; then
    printf '{"ok":false,"error":"无法连接更新源"}\n'
    return 1
  fi
  if ver_gt "$new" "$cv"; then
    local dl="$R_DL"
    [ -z "$dl" ] && dl="https://github.com/$REPO/releases/download/$new/Alone_panel-$new.zip"
    printf '{"ok":true,"update":1,"current":"%s","latest":"%s","title":"%s","notes":"%s","url":"%s","download":"%s","mandatory":%s}\n' \
      "$cv" "$new" "${R_TITLE:-新版本 $new}" "${R_NOTES:-}" "${R_URL:-https://github.com/$REPO/releases}" "$dl" "$R_MAND"
  else
    printf '{"ok":true,"update":0,"current":"%s","latest":"%s"}\n' "$cv" "$new"
  fi
}

download(){
  local url="$1" out="$DL/Alone_panel-$(printf '%s' "$2" | sed 's/^v//').zip"
  [ -z "$url" ] && { echo "no url"; return 2; }
  curl -fL --max-time 120 -o "$out" "$url" 2>/dev/null || { echo "download failed"; return 1; }
  # 校验是否为有效 zip
  if unzip -l "$out" >/dev/null 2>&1 || busybox unzip -l "$out" >/dev/null 2>&1; then
    echo "$out"
    return 0
  fi
  # 无 unzip 时用 magic bytes 判断
  if [ "$(head -c 2 "$out" 2>/dev/null)" = "PK" ]; then echo "$out"; return 0; fi
  echo "invalid zip"; rm -f "$out"; return 1
}

# 守护调用：仅在新版本时发一次通知
notify(){
  local cv new key
  cv=$(cur_ver)
  R_VERSION=""; R_TITLE=""; R_NOTES=""; R_URL=""; R_DL=""; R_MAND=false
  fetch_remote || true
  new="$R_VERSION"
  [ -z "$new" ] && new=$(fetch_release)
  [ -n "$new" ] || return 1
  ver_gt "$new" "$cv" || return 1
  key=$(printf '%s' "$new" | sed 's/[^0-9.]//g')
  [ -f "$STATE" ] && grep -q "$new" "$STATE" 2>/dev/null && return 1
  printf '%s\n' "$new" >> "$STATE"
  local title="${R_TITLE:-系统调度面板 有新版本 $new}"
  local body="${R_NOTES:-发现新版本 $new，可在面板中更新}"
  # cmd notification post <tag> <text> -t <title> -S bigtext <text>
  cmd notification post alone_panel_update "$body" -t "$title" -S bigtext "$body" >/dev/null 2>&1
  ulog "notify: $new pushed to user"
  return 0
}

case "${1:-check}" in
  check) check;;
  notify) notify;;
  download) download "$2" "$3";;
  install)
    # 调用 ksud 直接安装已下载的包
    z=$(ls -t "$DL"/*.zip 2>/dev/null | head -1)
    [ -n "$z" ] || { echo "no package"; exit 1; }
    /data/adb/ksu/bin/ksud module install "$z" >/dev/null 2>&1 && { echo "installed"; exit 0; }
    echo "install failed"; exit 1;;
  *) check;;
esac
