#!/system/bin/sh
# Alone_panel · 脚本级热补丁
# 只替换 scripts/ 下的一个文件：不动 module.prop（版本号保持不变）、不重装、不重启 daemon。
# 用法：hotfix.sh [补丁号]      默认 compat-2
#       hotfix.sh list          看有哪些补丁可选
# 每个补丁由仓库 patches/ 下的两个文件描述：
#   <补丁号>.sha256   一行：<目标文件名> <sha256>，落盘前必须校验通过
#   <补丁号>.sh       补丁本体
# 失败一律回滚（有 .bak 就还原），绝不留半新半旧。
MODDIR=${MODDIR:-$(cd "${0%/*}/.." 2>/dev/null && pwd)}
MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
BASE=${BASE:-/data/adb/Alone_panel}
S=$MODDIR/scripts
REPO=2086018138/Alone_panel
TAG=${1:-compat-2}

M1="https://cdn.jsdelivr.net/gh/$REPO@main"
M2="https://fastly.jsdelivr.net/gh/$REPO@main"
M3="https://gcore.jsdelivr.net/gh/$REPO@main"
M4="https://gh-proxy.com/https://raw.githubusercontent.com/$REPO/main"
M5="https://raw.githubusercontent.com/$REPO/main"

say(){ printf '%s\n' "$*"; }
get(){ # get <相对路径> <输出文件>：依次试镜像，成功返回 0
  local rel="$1" out="$2" u
  for u in "$M1" "$M2" "$M3" "$M4" "$M5"; do
    if curl -fsSL --max-time 10 "$u/$rel?t=$(date +%s)" -o "$out" 2>/dev/null && [ -s "$out" ]; then
      return 0
    fi
  done
  return 1
}
sha_of(){ sha256sum "$1" 2>/dev/null | awk '{print $1}'; }

case "$TAG" in
  list)
    say "可选补丁：compat-2（兼容性自检：修刷新率误判 + 加 soc/cores/适配建议/节点判据）"
    exit 0;;
  ''|*[!a-zA-Z0-9._-]*) say "补丁号不合法"; exit 2;;
esac

T=$(mktemp -d /data/local/tmp/ap-hotfix.XXXXXX 2>/dev/null) || T=/data/local/tmp/ap-hotfix.$$
mkdir -p "$T" 2>/dev/null

say "取补丁 $TAG 的描述…"
if ! get "patches/$TAG.sha256" "$T/meta"; then
  say "取不到 patches/$TAG.sha256：镜像都不通，过会儿再试"
  rm -rf "$T"; exit 1
fi
TARGET=$(awk 'NF>=2{print $1; exit}' "$T/meta")
WANT=$(awk 'NF>=2{print $2; exit}' "$T/meta" | tr 'A-F' 'a-f')
case "$TARGET" in ''|*/*|*..*) say "补丁描述里的目标文件不合法：$TARGET"; rm -rf "$T"; exit 2;; esac
case "$WANT" in ''|*[!0-9a-f]*) say "补丁描述里的 sha256 不合法"; rm -rf "$T"; exit 2;; esac
[ ${#WANT} -eq 64 ] || { say "sha256 长度不对"; rm -rf "$T"; exit 2; }

say "取补丁本体…"
if ! get "patches/$TAG.sh" "$T/new"; then
  say "取不到 patches/$TAG.sh：镜像都不通，过会儿再试"
  rm -rf "$T"; exit 1
fi

GOT=$(sha_of "$T/new")
if [ "$GOT" != "$WANT" ]; then
  say "sha256 不符，拒绝落盘"
  say "  期望 $WANT"
  say "  实得 ${GOT:-读不到}"
  rm -rf "$T"; exit 1
fi

DEST="$S/$TARGET"
[ -f "$DEST" ] && cp -f "$DEST" "$S/$TARGET.bak" 2>/dev/null
if cp -f "$T/new" "$DEST" 2>/dev/null && [ "$(sha_of "$DEST")" = "$WANT" ]; then
  rm -rf "$T"
  say "已热更新：scripts/$TARGET → 补丁 $TAG"
  say "版本号没动（仍是 $(sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null)），不用重启 daemon"
  say "旧文件已备份为 scripts/$TARGET.bak"
  case "$TARGET" in
    compat.sh) say "现在跑一次自检，报告第二行应出现「补丁=$TAG」" ;;
  esac
  exit 0
fi

say "落盘失败，已回滚"
[ -f "$S/$TARGET.bak" ] && cp -f "$S/$TARGET.bak" "$DEST" 2>/dev/null
rm -rf "$T"
exit 1
