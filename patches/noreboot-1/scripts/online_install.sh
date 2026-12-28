#!/system/bin/sh
# Alone_panel · 免重启在线安装
# 把已下载并校验过的 zip 直接铺到模块目录，然后重启后台服务，立即生效：
#   不经过 ksud module install（那个要重启手机/管理器重载才生效）
#   不改版本号之外的任何东西，不跑 customize.sh（所以包内逻辑必须能在运行时自愈）
# 用法：online_install.sh <zip 路径>
# 输出（stdout 最后一行）：done <版本> <pid>  或  fail <原因>
set -u
MODDIR=${MODDIR:-$(cd "${0%/*}/.." 2>/dev/null && pwd)}
MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
BASE=${BASE:-/data/adb/Alone_panel}
ZIP=${1:-}
STG=$BASE/.staging
BAK=$BASE/.install.bak
LOG=$BASE/install.online.log

logi(){ printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOG" 2>/dev/null; }
die(){ logi "FAIL $*"; rm -rf "$STG"; printf 'fail %s\n' "$*"; exit 1; }

[ -f "$ZIP" ] || die "没有安装包"
[ -s "$ZIP" ] || die "安装包是空的"

rm -rf "$STG" "$BAK" 2>/dev/null
mkdir -p "$STG" 2>/dev/null || die "建不了暂存目录"
unzip -oq "$ZIP" -d "$STG" 2>/dev/null || die "解包失败（包可能不完整）"

# 只认自己的包：id 不对就绝不铺，避免把别人的模块压上来
_id=$(sed -n 's/^id=//p' "$STG/module.prop" 2>/dev/null | head -1)
[ "$_id" = "Alone_panel" ] || die "包内 id=${_id:-空}，不是 Alone_panel"
_newver=$(sed -n 's/^version=//p' "$STG/module.prop" 2>/dev/null | head -1)
[ -n "$_newver" ] || die "包内没有 version 行"

# 备份当前目录（铺失败要能整块还原）
cp -a "$MODDIR" "$BAK" 2>/dev/null || die "备份当前模块失败"

# 代码目录整块替换（旧版本里被删掉的脚本不会残留）；$BASE 里的用户数据与配置一律不碰
for _d in scripts webroot adapt data; do
  rm -rf "$MODDIR/$_d" 2>/dev/null
done
if ! cp -a "$STG/." "$MODDIR/" 2>/dev/null; then
  rm -rf "$MODDIR/scripts" "$MODDIR/webroot" "$MODDIR/adapt" "$MODDIR/data" 2>/dev/null
  cp -a "$BAK/." "$MODDIR/" 2>/dev/null
  die "铺文件失败，已回滚到原版本"
fi

# KernelSU 的待更新/禁用/待删除标记必须清掉，否则管理器重启后会把模块处理掉
rm -f "$MODDIR/disable" "$MODDIR/update" "$MODDIR/remove" "$MODDIR/skip_mount" 2>/dev/null

# 回读：版本对不对、脚本在不在
_gotver=$(sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null | head -1)
[ "$_gotver" = "$_newver" ] || {
  rm -rf "$MODDIR/scripts" "$MODDIR/webroot" "$MODDIR/adapt" "$MODDIR/data" 2>/dev/null
  cp -a "$BAK/." "$MODDIR/" 2>/dev/null
  die "回读版本=${_gotver:-空}，与包内 $_newver 不一致，已回滚"
}
[ -f "$MODDIR/scripts/cli.sh" ] || die "回读不到 scripts/cli.sh，已中止"

# 后台服务跑的是内存里的旧脚本，必须重启它才能用新逻辑；面板与手机都不用重启
sh "$MODDIR/scripts/cli.sh" daemon restart >/dev/null 2>&1
_pid=''
for _i in 1 2 3 4 5 6 7 8 9 10; do
  _pid=$(cat "$BASE/daemon.pid" 2>/dev/null)
  [ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null && break
  sleep 0.5
  _pid=''
done

rm -rf "$STG" 2>/dev/null
# 备份只在失败时有意义，成功就删掉，别在用户存储里留几百 K
rm -rf "$BAK" 2>/dev/null
logi "OK $_newver pid=${_pid:-none}"
printf 'done %s %s\n' "$_newver" "${_pid:-none}"
