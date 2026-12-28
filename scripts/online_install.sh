#!/system/bin/sh
# Alone_panel · 免重启在线安装
# 把已下载并校验过的 zip 直接铺到模块目录，然后重启后台服务，立即生效：
#   不经过 ksud module install（那个要重启手机/管理器重载才生效）
#   不改版本号之外的任何东西，不跑 customize.sh（所以包内逻辑必须能在运行时自愈）
# 用法：online_install.sh <zip 路径>
# 输出（stdout 最后一行）：done <版本> <pid>  或  fail <原因>
#
# 这一版把「铺文件」从 cp -a 改成 mv（同一分区 rename，原子、不会留下半套），
# 并在铺完后按包内清单逐个比对文件大小：只要有一个文件没落地就整块回滚，
# 绝不允许出现「版本号已经是新版、但 scripts 里少一个库文件」的状态。
set -u
MODDIR=${MODDIR:-$(cd "${0%/*}/.." 2>/dev/null && pwd)}
MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
BASE=${BASE:-/data/adb/Alone_panel}
ZIP=${1:-}
STG=$BASE/.staging
BAK=$BASE/.install.bak
LOG=$BASE/install.online.log
CHK=$BASE/install.checklist

logi(){ printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOG" 2>/dev/null; }
die(){ logi "FAIL $*"; rm -rf "$STG" "$CHK" 2>/dev/null; printf 'fail %s\n' "$*"; exit 1; }

# 回滚：把备份里的代码目录整块搬回去（单目录 cp，量小；备份本身保留到调用方决定删）
rollback(){
  logi "ROLLBACK 开始"
  for _d in scripts webroot adapt data; do
    rm -rf "$MODDIR/$_d" 2>/dev/null
    [ -d "$BAK/$_d" ] && cp -a "$BAK/$_d" "$MODDIR/$_d" 2>/dev/null
  done
  for _f in module.prop customize.sh service.sh uninstall.sh; do
    [ -f "$BAK/$_f" ] && cp -f "$BAK/$_f" "$MODDIR/$_f" 2>/dev/null
  done
  logi "ROLLBACK 完成"
}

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

# 包内自查：这几个文件缺一个，铺上去就是个残废模块，直接拒绝（别等重启后才发现）
for _need in scripts/cli.sh scripts/util.sh scripts/daemon_lib.sh scripts/daemon.sh \
             scripts/apply.sh scripts/restore.sh scripts/status.sh scripts/bgjob.sh \
             scripts/online_install.sh scripts/hotfix.sh scripts/update.sh \
             webroot/index.html module.prop service.sh; do
  [ -s "$STG/$_need" ] || die "包内缺少 $_need，拒绝安装"
done

# 备份当前目录（铺失败要能整块还原）
cp -a "$MODDIR" "$BAK" 2>/dev/null || die "备份当前模块失败"

# 代码目录整块替换：mv 是同一分区的 rename，要么整目录到位，要么原目录还在
for _d in scripts webroot adapt data; do
  [ -d "$STG/$_d" ] || continue
  rm -rf "$MODDIR/$_d" 2>/dev/null
  if ! mv "$STG/$_d" "$MODDIR/$_d" 2>/dev/null; then
    rollback; die "替换 $_d 目录失败，已回滚到原版本"
  fi
done
for _f in module.prop customize.sh service.sh uninstall.sh; do
  [ -f "$STG/$_f" ] || continue
  cp -f "$STG/$_f" "$MODDIR/$_f" 2>/dev/null || { rollback; die "覆盖 $_f 失败，已回滚到原版本"; }
done

# 逐文件回读：按包内清单比大小，缺的 / 空的都算没铺上（这就是上次 daemon_lib.sh 缺失的防线）
unzip -l "$ZIP" 2>/dev/null | awk 'NF>=4 && $1 ~ /^[0-9]+$/ {n=""; for(i=4;i<=NF;i++) n=(n==""?$i:n" "$i); print $1"\t"n}' > "$CHK" 2>/dev/null
_bad=''
_n_missing=0
while IFS="	" read -r _sz _nm; do
  [ -n "$_nm" ] || continue
  case "$_nm" in */) continue;; esac
  _have=$(stat -c %s "$MODDIR/$_nm" 2>/dev/null || echo 0)
  if [ "$_have" != "$_sz" ]; then
    _bad="$_bad $_nm"
    _n_missing=$((_n_missing + 1))
  fi
done < "$CHK"
rm -f "$CHK" 2>/dev/null
if [ -n "$_bad" ]; then
  logi "MISSING$_bad"
  rollback
  die "有 ${_n_missing} 个文件没铺上（${_bad# }），已回滚到原版本"
fi

# KernelSU 的待更新/禁用/待删除标记必须清掉，否则管理器重启后会把模块处理掉
rm -f "$MODDIR/disable" "$MODDIR/update" "$MODDIR/remove" "$MODDIR/skip_mount" 2>/dev/null

# 回读：版本对不对、脚本在不在
_gotver=$(sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null | head -1)
[ "$_gotver" = "$_newver" ] || { rollback; die "回读版本=${_gotver:-空}，与包内 $_newver 不一致，已回滚"; }
[ -s "$MODDIR/scripts/daemon_lib.sh" ] || { rollback; die "回读不到 scripts/daemon_lib.sh，已回滚"; }
sh -n "$MODDIR/scripts/cli.sh" 2>/dev/null || { rollback; die "新 cli.sh 语法检查没过，已回滚"; }

# 后台服务跑的是内存里的旧脚本，必须重启它才能用新逻辑；面板与手机都不用重启
sh "$MODDIR/scripts/cli.sh" daemon restart >/dev/null 2>&1
_pid=''
for _i in 1 2 3 4 5 6 7 8 9 10; do
  _pid=$(cat "$BASE/daemon.pid" 2>/dev/null)
  [ -n "$_pid" ] && kill -0 "$_pid" 2>/dev/null && break
  sleep 0.5
  _pid=''
done

if [ -z "$_pid" ]; then
  # 新版起不来就把旧版搬回去再起一次，别把用户留在「文件是新的、服务是死的」状态
  rollback
  sh "$MODDIR/scripts/cli.sh" daemon restart >/dev/null 2>&1
  sleep 1
  _bpid=$(cat "$BASE/daemon.pid" 2>/dev/null)
  logi "RESTART 失败，已回滚（旧版 daemon pid=${_bpid:-none}）"
  die "后台服务没起来，已回滚到原版本（旧版 pid=${_bpid:-none}，见 daemon.stderr.log）"
fi

rm -rf "$STG" 2>/dev/null
# 备份只在失败时有意义，成功就删掉，别在用户存储里留几百 K
rm -rf "$BAK" 2>/dev/null
logi "OK $_newver pid=$_pid"
printf 'done %s %s\n' "$_newver" "$_pid"
