#!/system/bin/sh
# Alone_panel 验收自检（只读）：按 结构/写入/有效性/还原/诚实 五层打分。
# 本脚本绝不写任何系统设置，只读文件、只做语法检查；结果同时存 accept.report.txt。
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
W="$MODDIR/webroot"
REP="$MODDIR/accept.report.txt"
PASS=0; FAIL=0; MAN=0; SKIP=0
ok(){ PASS=$((PASS+1)); printf '[✓] %s\n' "$1"; }
ng(){ FAIL=$((FAIL+1)); printf '[✗] %s\n' "$1"; }
man(){ MAN=$((MAN+1)); printf '[ ] %s（需真机手测）\n' "$1"; }
skp(){ SKIP=$((SKIP+1)); printf '[-] %s（本机不适用/无法判定）\n' "$1"; }
sec(){ printf '\n== %s ==\n' "$1"; }
hf(){ [ -f "$MODDIR/$1" ]; }   # has file
hg(){ grep -q "$2" "$MODDIR/$1" 2>/dev/null; }  # has grep

{
sec "L0 结构完整性"
if hf module.prop && hg module.prop '^id=Alone_panel$'; then ok "module.prop 存在且 id=Alone_panel"; else ng "module.prop 缺失或 id 不是 Alone_panel"; fi
VER=$(sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null | head -1)
VC=$(sed -n 's/^versionCode=//p' "$MODDIR/module.prop" 2>/dev/null | head -1)
case "$VER" in
  V2.0.[0-9]*) ok "版本号格式合规：$VER";;
  *) ng "版本号格式不合规：${VER:-空}（正式只用 V2.0.X，测试用 V2.0.X-N）";;
esac
case "$VC" in
  ''|*[!0-9]*) ng "versionCode 不是纯数字：${VC:-空}";;
  *) ok "versionCode 为数字：$VC";;
esac
miss=""
for f in service.sh uninstall.sh customize.sh scripts/cli.sh scripts/status.sh scripts/apply.sh scripts/restore.sh scripts/undo.sh scripts/daemon.sh scripts/util.sh webroot/index.html; do
  hf "$f" || miss="$miss $f"
done
if [ -z "$miss" ]; then ok "关键文件齐全（cli/status/apply/restore/undo/daemon/util + 面板 + 安装卸载脚本）"; else ng "缺关键文件：$miss"; fi
badp=""
for f in "$MODDIR"/scripts/*.sh "$MODDIR"/service.sh "$MODDIR"/uninstall.sh; do
  [ -f "$f" ] || continue
  m=$(ls -l "$f" 2>/dev/null | cut -c1-10)
  case "$m" in *x*) ;; *) badp="$badp ${f##*/}";; esac
done
if [ -z "$badp" ]; then ok "脚本都有可执行位"; else ng "这些脚本没有可执行位：$badp"; fi
crlf=""
for f in "$MODDIR"/scripts/*.sh "$MODDIR"/*.sh "$W/index.html"; do
  [ -f "$f" ] || continue
  grep -q "$(printf '\r')" "$f" 2>/dev/null && crlf="$crlf ${f##*/}"
done
if [ -z "$crlf" ]; then ok "未发现 CRLF 换行（Android 下 CRLF 会让 shebang 失效）"; else ng "存在 CRLF：$crlf"; fi
syn=""
for f in "$MODDIR"/scripts/*.sh "$MODDIR"/*.sh; do
  [ -f "$f" ] || continue
  sh -n "$f" 2>/dev/null || syn="$syn ${f##*/}"
done
if [ -z "$syn" ]; then ok "全部 shell 脚本 sh -n 通过"; else ng "语法不通过：$syn"; fi

sec "L1 写入真实性"
if hg scripts/apply.sh 'AP_LAST' && hg scripts/apply.sh 'AP_LAST\.json'; then ok "后端会写 apply.last.json（逐项回读结果）"; else ng "apply.sh 没有写 apply.last.json：前端只能靠猜"; fi
if hg scripts/apply.sh 'features'; then ok "apply.last.json 带 features 逐项结果"; else ng "apply.last.json 缺 features 逐项结果"; fi
if hg scripts/status.sh 'truth_json' && hg scripts/status.sh 'flive_json'; then ok "status.sh 提供 truth/flive 两套真值"; else ng "status.sh 缺 truth_json 或 flive_json"; fi
if hg scripts/apply.sh 'unsure'; then ok "四态齐全（ok/skip/unsure/fail），未确认单独记"; else ng "缺少「未确认」态：容易把没确认当成功"; fi
if grep -q 'S.features\[f\]=on?1:0' "$W/index.html" 2>/dev/null && grep -q 'function applyVerdict' "$W/index.html" 2>/dev/null; then ok "面板按后端逐项结果改界面（不是命令返回就改）"; else ng "面板缺逐项回读落地（applyVerdict / features 写入）"; fi
if grep -q 'function lokSet' "$W/index.html" 2>/dev/null; then ok "有本地结论保护：旧状态回来不会把刚变的开关翻回去"; else skp "没有本地结论保护（旧状态可能覆盖刚写入的状态）"; fi
man "写入后回读：settings put 后 get=1、pm 看到 new state、sysfs 写后 readback 相等"

sec "L2 功能有效性"
if ls "$MODDIR"/adapt/*.conf >/dev/null 2>&1; then ok "有机型适配表：$(ls "$MODDIR"/adapt/*.conf 2>/dev/null | wc -l) 份"; else ng "没有 adapt/*.conf 适配表（换机型必回落硬编码布局）"; fi
if hf scripts/caps.sh; then ok "有兼容采集脚本 caps.sh（自检不改设置）"; else ng "缺 caps.sh"; fi
if [ -d /sys/devices/system/cpu/cpufreq ]; then
  n=0
  for d in /sys/devices/system/cpu/cpufreq/policy*; do [ -d "$d" ] && n=$((n+1)); done
  if [ "$n" -gt 0 ]; then ok "本机 cpufreq 簇数可读：$n 簇"; else skp "本机读不到 cpufreq 簇"; fi
else
  skp "当前不是可读 cpufreq 的环境（非真机或权限不足）"
fi
man "A/B 对照：关模块 vs 开模块，同一场景各 10 分钟，比 FPS / 温度 / 待机电流"
man "跨机型：换一台非小米/不同 ROM 的机器，确认没有写死机型假设"

sec "L3 还原与安全"
if hf scripts/undo.sh && hg uninstall.sh 'undo'; then ok "卸载路径会先走还原（uninstall.sh 调用 undo）"; else ng "卸载没有强制还原入口"; fi
if hg scripts/restore.sh 'RST_UNSURE'; then ok "还原区分 成功/未改动/未确认/失败 四态"; else ng "还原没有「未确认」态"; fi
badkill=""
for f in "$MODDIR"/scripts/*.sh "$MODDIR"/*.sh; do
  [ -f "$f" ] || continue
  case "${f##*/}" in accept.sh) continue;; esac
  grep -q 'pkill -f\|pgrep -f' "$f" 2>/dev/null && badkill="$badkill ${f##*/}"
done
if [ -z "$badkill" ]; then ok "未使用 pkill -f / pgrep -f"; else ng "这些脚本用了 pkill -f / pgrep -f：$badkill"; fi
if hf scripts/watchdog.sh; then ok "有 watchdog（daemon 掉了能拉回来）"; else ng "缺 watchdog"; fi
man "还原幂等：连点两次一键还原，结果一致且开关全部变灰"
man "卸载中断：还原到一半杀掉进程，再进面板能继续/自救"

sec "L4 诚实性与可维护性"
if grep -q '144' "$W/index.html" 2>/dev/null; then ng "面板文案出现「144」（按约定不得出现）"; else ok "面板文案无「144」"; fi
if grep -q '上次生效' "$W/index.html" 2>/dev/null; then ng "面板文案出现「上次生效」"; else ok "面板文案无「上次生效」"; fi
if grep -q 'verify_retry_saved\|poll_fail' "$W/index.html" 2>/dev/null; then
  if grep 'verify_retry_saved\|poll_fail' "$W/index.html" | grep -v '\.replace(' >/dev/null 2>&1; then
    ng "面板文案夹带调试尾巴（verify_retry_saved/poll_fail）"
  else
    ok "面板只会把调试尾巴清洗掉，不会显示"
  fi
else ok "面板文案没有调试尾巴"; fi
if grep -q '系统调帧行为' "$W/index.html" 2>/dev/null; then ok "聚合项命名与调试页口径一致（系统调帧行为）"; else skp "未找到统一命名的聚合项"; fi
if [ -f "$MODDIR/apply.result.log" ] || [ -f "$MODDIR/oplog.txt" ]; then ok "有操作/回读日志可复盘"; else skp "还没有日志文件（跑过一次操作后才有）"; fi
man "文案与实现一致：按钮写什么就真的做什么，没有「已生效」却没回读的行"

printf '\n== 结论 ==\n'
printf '自动项：通过 %s 项，未通过 %s 项，跳过 %s 项；人工待验 %s 条\n' "$PASS" "$FAIL" "$SKIP" "$MAN"
if [ "$FAIL" -eq 0 ]; then
  printf '结论：自动项全过，可以进入真机验收（上面 [ ] 那几条）。\n'
else
  printf '结论：有 %s 项自动检查未通过，先修 [✗] 再谈发版。\n' "$FAIL"
fi
printf '提示：自动项只判“对不对”，判不了“好不好用”；卡顿、响应速度、视觉要你自己看。\n'
} 2>&1 | tee "$REP"
printf '\n报告已存：%s\n' "$REP"
