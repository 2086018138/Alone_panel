#!/system/bin/sh
# Alone_panel · 脚本级热补丁（支持一次替换多个文件）
# 只改 scripts/ 与 webroot/ 下的文件：不动 module.prop（版本号保持不变）、
# 不重装、不重启手机。后台服务需要重启才换新逻辑时，由调用方决定。
# 用法：hotfix.sh [补丁号]      默认 compat-2
#       hotfix.sh list          看有哪些补丁可选
# 补丁描述（仓库 patches/<补丁号>.sha256，一行一个文件）：
#   scripts/<文件名>  <sha256>
#   webroot/<文件名>  <sha256>
# 补丁本体：
#   patches/<补丁号>/<相对路径>     新格式，多文件
#   patches/<补丁号>.sh             旧格式，单文件（rel 不含 / 时按 scripts/<rel> 处理）
# 全部文件都校验通过才开始落盘；任一步失败整块回滚，绝不留半新半旧。
MODDIR=${MODDIR:-$(cd "${0%/*}/.." 2>/dev/null && pwd)}
MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
BASE=${BASE:-/data/adb/Alone_panel}
REPO=2086018138/Alone_panel
TAG=${1:-compat-2}

M1="https://cdn.jsdelivr.net/gh/$REPO@main"
M2="https://fastly.jsdelivr.net/gh/$REPO@main"
M3="https://gcore.jsdelivr.net/gh/$REPO@main"
M4="https://gh-proxy.com/https://raw.githubusercontent.com/$REPO/main"
M5="https://raw.githubusercontent.com/$REPO/main"

say(){ printf '%s\n' "$*"; }
get(){ # get <仓库相对路径> <输出文件>
  _gu="$1"; _go="$2"
  for _gk in "$M1" "$M2" "$M3" "$M4" "$M5"; do
    if curl -fsSL --max-time 12 "$_gk/$_gu?t=$(date +%s)" -o "$_go" 2>/dev/null && [ -s "$_go" ]; then
      return 0
    fi
  done
  return 1
}
sha_of(){ sha256sum "$1" 2>/dev/null | awk '{print $1}'; }

case "$TAG" in
  list)
    say "compat-2    兼容性自检：修刷新率误判 + soc/cores 指纹 + 适配建议 + 节点判据（scripts/compat.sh）"
    say "noreboot-1  在线安装免重启：确认安装后铺文件 + 自动重启后台服务（scripts/bgjob.sh, scripts/online_install.sh, webroot/index.html）"
    exit 0;;
  ''|*[!a-zA-Z0-9._-]*) say "补丁号不合法"; exit 2;;
esac

# 临时目录：真机优先 /data/local/tmp（root 可写、不被清理），非 Android 环境退回 TMPDIR
if [ -d /data/local/tmp ] && [ -w /data/local/tmp ] 2>/dev/null; then _tb=/data/local/tmp
elif [ -n "${TMPDIR:-}" ] && [ -d "${TMPDIR:-}" ]; then _tb=$TMPDIR
else _tb=/tmp; fi
T=$(mktemp -d "$_tb/ap-hotfix.XXXXXX" 2>/dev/null) || T="$_tb/ap-hotfix.$$"
mkdir -p "$T" 2>/dev/null || { say "建不了临时目录 $_tb"; exit 1; }
LIST=$T/list

say "取补丁 $TAG 的描述…"
if ! get "patches/$TAG.sha256" "$T/meta"; then
  say "取不到 patches/$TAG.sha256：镜像都不通，过会儿再试"
  rm -rf "$T"; exit 1
fi
# 描述里只认 scripts/ 或 webroot/ 开头的行；旧式单文件补丁写裸文件名，补上 scripts/ 前缀
awk 'NF>=2{print $1, $2}' "$T/meta" | tr 'A-F' 'a-f' > "$LIST"
[ -s "$LIST" ] || { say "补丁描述是空的"; rm -rf "$T"; exit 1; }

# 第一遍：只拉取 + 校验，一个字节都不落进模块目录
n=0; bad=0
while read -r rel want; do
  n=$((n+1))
  case "$rel" in
    *..*) say "描述里出现不合法路径：$rel"; bad=1; break;;
    scripts/*|webroot/*) ;;
    *) rel="scripts/$rel";;
  esac
  case "$want" in ''|*[!0-9a-f]*) say "sha256 不合法：$rel"; bad=1; break;; esac
  [ ${#want} -eq 64 ] || { say "sha256 长度不对：$rel"; bad=1; break; }
  if ! get "patches/$TAG/$rel" "$T/f$n"; then
    if ! get "patches/$TAG.sh" "$T/f$n"; then
      say "取不到补丁文件：$rel"; bad=1; break
    fi
  fi
  got=$(sha_of "$T/f$n")
  if [ "$got" != "$want" ]; then
    say "sha256 不符，拒绝落盘：$rel"
    say "  期望 $want"
    say "  实得 ${got:-读不到}"
    bad=1; break
  fi
  printf '%s\t%s\t%s\n' "$rel" "$want" "$T/f$n" >> "$T/plan"
done < "$LIST"
[ "$bad" = 0 ] || { rm -rf "$T"; exit 1; }

# 第二遍：备份 + 落盘 + 回读，任一步失败用备份整块还原
while IFS="$(printf '\t')" read -r rel want src; do
  dest="$MODDIR/$rel"
  mkdir -p "${dest%/*}" 2>/dev/null
  [ -f "$dest" ] && cp -f "$dest" "$dest.hfbak" 2>/dev/null
  cp -f "$src" "$dest" 2>/dev/null
  if [ "$(sha_of "$dest")" != "$want" ]; then
    say "落盘校验失败：$rel，开始回滚"
    while IFS="$(printf '\t')" read -r r2 w2 s2; do
      if [ -f "$MODDIR/$r2.hfbak" ]; then
        cp -f "$MODDIR/$r2.hfbak" "$MODDIR/$r2" 2>/dev/null
      else
        # 补丁新增的文件没有备份可还原，直接删掉，回到补丁前的样子
        rm -f "$MODDIR/$r2" 2>/dev/null
      fi
    done < "$T/plan"
    rm -rf "$T"; exit 1
  fi
  rm -f "$dest.hfbak" 2>/dev/null
done < "$T/plan"

rm -rf "$T"
say "已热更新 $n 个文件 → 补丁 $TAG"
say "版本号没动（仍是 $(sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null)）"
case "$TAG" in
  compat-2) say "跑一次自检，报告第二行应出现「补丁=compat-2」";;
  noreboot-1) say "面板刷新一次即生效；以后「确认安装」是铺文件 + 自动重启后台服务，不用重启手机";;
esac
exit 0
