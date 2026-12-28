#!/system/bin/sh
# Alone_panel - 本机兼容性自检（只读）
#   run  : 采集并写报告，同时打印摘要
#   show : 直接打印上次报告尾部
# 报告固定写 /sdcard/alone_compat.txt，模块目录再留一份 compat.txt。
# 任何一步读不到都只记"不可用"，绝不写系统、不改配置。
MODDIR=${MODDIR:-${0%/*}/..}
PATCH_REV=compat-2
. "$MODDIR/scripts/util.sh" 2>/dev/null
. "$MODDIR/scripts/caps.sh" 2>/dev/null
R=/sdcard/alone_compat.txt
RB=$BASE/compat.txt

cp_report(){
  echo "Alone_panel 兼容性自检 $(date '+%Y-%m-%d %H:%M:%S')"
  echo "模块=$(sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null)"
  # 热补丁号：版本号不变时靠这行区分脚本新旧，反馈时一眼看得出
  echo "补丁=$PATCH_REV"
  echo "机型=$(getprop ro.product.brand 2>/dev/null) $(getprop ro.product.model 2>/dev/null)"
  echo "ROM=$(getprop ro.build.display.id 2>/dev/null) Android=$(getprop ro.build.version.release 2>/dev/null) SDK=$(getprop ro.build.version.sdk 2>/dev/null)"
  echo "内核=$(uname -r 2>/dev/null)"
  # soc / cores 是写适配表的两把钥匙：别人发这份报告回来，凭这两行就能直接落 adapt/<soc>.conf
  _soc=$(getprop ro.soc.model 2>/dev/null)
  [ -n "$_soc" ] || _soc=$(getprop ro.board.platform 2>/dev/null)
  [ -n "$_soc" ] || _soc=$(getprop ro.hardware 2>/dev/null)
  echo "soc=${_soc:-未知}"
  _ncore=$(ls -d /sys/devices/system/cpu/cpu[0-9]* 2>/dev/null | wc -l | tr -d ' ')
  echo "cores=${_ncore:-?}"

  echo "--- CPU 簇（cpufreq policy）---"
  for d in /sys/devices/system/cpu/cpufreq/policy*; do
    [ -d "$d" ] || continue
    _n=${d##*/policy}
    _cores=$(tr ' ' '\n' < "$d/affected_cpus" 2>/dev/null | grep -c '[0-9]')
    _mx=$(cat "$d/cpuinfo_max_freq" 2>/dev/null)
    _cur=$(cat "$d/scaling_cur_freq" 2>/dev/null)
    _w=no; [ -w "$d/scaling_max_freq" ] && _w=yes
    echo "policy$_n cores=${_cores:-?} hw_max=${_mx:-?} cur=${_cur:-?} writable=$_w"
  done
  if [ -n "$(caps_dir big 2>/dev/null)" ]; then
    echo "适配表: 大核=$(caps_dir big 2>/dev/null) 中核=$(caps_dir mid 2>/dev/null)"
  else
    echo "适配表: 未生成（回落 大核=${CPUD_BIG:-?} 中核=${CPUD_MID:-?}）"
  fi

  echo "--- 适配表建议（别人换机型时，把这几行贴回作者就能落表）---"
  if [ -s "$BASE/caps.kv" ]; then
    echo "#match soc=${_soc:-未知}"
    echo "#match cores=${_ncore:-?}"
    _oi=0
    while IFS="$(printf '\t')" read -r _od _op _oc; do
      [ -n "$_od" ] || continue
      _oi=$((_oi+1))
      [ "$_oi" -gt 2 ] && break
      _or=$(printf '%s' "$_oc" | awk '{n=split($0,a," "); if(n>=2) printf "%s-%s",a[1],a[n]; else printf "%s",$1}')
      echo "#ovr cpu-dir $CAPS_ROOT/$_od $_op ${_or}"
    done < "$BASE/caps.kv"
    echo "（本机已按上面两簇工作；三簇以上只取峰值最高两簇，小核不参与限频）"
  else
    echo "自动探测没拿到簇表：把上面「CPU 簇」那几行原样发给作者即可"
  fi

  echo "--- 前台识别 ---"
  echo "mode=$(fg_mode 2>/dev/null)"
  echo "fg=$(fg_pkg 2>/dev/null)"
  if dmpg window 'mCurrentFocus=' >/dev/null 2>&1; then echo "window焦点行: 可读"; else echo "window焦点行: 不可读"; fi
  if dmpg activity 'ResumedActivity' >/dev/null 2>&1; then echo "ResumedActivity: 可读"; else echo "ResumedActivity: 不可读（该 ROM 不输出）"; fi

  echo "--- 刷新率 ---"
  echo "system:peak=$(sget system peak_refresh_rate 2>/dev/null) min=$(sget system min_refresh_rate 2>/dev/null) plugin=$(sget system plugin_refresh_rate 2>/dev/null) thermal_limit=$(sget system thermal_limit_refresh_rate 2>/dev/null)"
  echo "secure:user=$(sget secure user_refresh_rate 2>/dev/null) miui=$(sget secure miui_refresh_rate 2>/dev/null)"
  # grep -o 带出的是整段 "vsyncRate=120.00"，不切掉前缀会把 "=vs" 当非法字符判成不可用
  _vs=$(dmpg SurfaceFlinger 'vsyncRate=' 2>/dev/null | grep -m1 -oE 'vsyncRate=[0-9.]+' | cut -d= -f2)
  echo "vsyncRate=${_vs:-不可读}"

  echo "--- 温控 ---"
  _z=0; for z in /sys/class/thermal/thermal_zone*; do [ -d "$z" ] && _z=$((_z+1)); done
  echo "thermal_zone=${_z} cpu_temp_max=$(cpu_temp_max 2>/dev/null)"
  echo "mi_thermald=$(pidof mi_thermald 2>/dev/null) 暂停标记=$([ -f "$BASE/thermald.paused" ] && echo 有 || echo 无)"

  echo "--- 电池 / 充电节点 ---"
  for f in status charge_type current_now voltage_now power_now temp constant_charge_current_max input_current_limit; do
    _v=''
    for p in /sys/class/power_supply/battery /sys/class/power_supply/bms; do
      [ -r "$p/$f" ] && { read -r _v < "$p/$f" 2>/dev/null; break; }
    done
    echo "$f=${_v:-无}"
  done

  echo "--- 节点判据（功能到底能不能用）---"
  _cfw=0; for d in /sys/devices/system/cpu/cpufreq/policy*; do [ -w "$d/scaling_max_freq" ] && _cfw=1; done
  [ "$_cfw" = 1 ] && echo "限频: 可用（scaling_max_freq 可写）" || echo "限频: 不可用（内核锁了 cpufreq，限频类会记无适用项）"
  _cg=''
  for d in /dev/cpuctl/dex2oat /sys/fs/cgroup/cpu/dex2oat; do [ -d "$d" ] && { _cg=$d; break; }; done
  [ -n "$_cg" ] && echo "编译限速: 可用（$_cg）" || echo "编译限速: 不可用（没找到 dex2oat cgroup，该项会跳过）"
  _st=''
  for d in /dev/stune /dev/cpuctl; do [ -d "$d" ] && { _st=$d; break; }; done
  [ -n "$_st" ] && echo "调度权重/省电: 可用（$_st）" || echo "调度权重/省电: 不可用（没找到 stune/cpuctl）"
  echo "刷新率锁定写入: $(for k in "system peak_refresh_rate" "secure user_refresh_rate" "secure miui_refresh_rate" "system min_refresh_rate"; do set -- $k; printf '%s:%s ' "$2" "$(sget "$1" "$2" 2>/dev/null || echo 无)"; done)"

  echo "--- 依赖工具 ---"
  for b in busybox resetprop setsid pidof awk sed unzip; do
    _p=$(command -v "$b" 2>/dev/null)
    [ -n "$_p" ] || _p="无"
    echo "$b=$_p"
  done

  echo "--- 结论 ---"
  _fg=$(fg_pkg 2>/dev/null)
  [ -n "$_fg" ] && echo "前台识别: 可用" || echo "前台识别: 不可用（需在亮屏且有前台应用时重测）"
  case "$_vs" in ''|*[!0-9.]*) echo "刷新率实时读取: 不可用（该 ROM 未暴露 vsyncRate，面板显示为 —）";; *) echo "刷新率实时读取: 可用（$_vs）";; esac
  if [ -n "$(caps_dir big 2>/dev/null)" ]; then echo "簇映射: 已按适配表识别"; else echo "簇映射: 未生成适配表（请先到「性能」页生成机型适配表，再开启限频类功能）"; fi
  _wok=0
  for d in /sys/devices/system/cpu/cpufreq/policy*; do [ -w "$d/scaling_max_freq" ] && _wok=1; done
  [ "$_wok" = 1 ] && echo "频率上限可写: 是" || echo "频率上限可写: 否（该内核锁定了 cpufreq，限频类功能会记为无适用项）"
  echo "反馈方法: 整份文件直接发作者即可（含机型/内核/簇/刷新率/温控/建议适配表），不需要另外描述"
  echo "报告结束"
}

case "${1:-run}" in
  show)
    if [ -s "$R" ]; then tail -n 80 "$R"; else echo "还没有报告，先点「开始自检」"; fi
    exit 0;;
esac

cp_report > "$R.tmp" 2>/dev/null
if [ -s "$R.tmp" ]; then
  mv "$R.tmp" "$R" 2>/dev/null || cp -f "$R.tmp" "$R" 2>/dev/null
  cp -f "$R" "$RB" 2>/dev/null
else
  rm -f "$R.tmp" 2>/dev/null
  echo "自检采集失败：无法写入报告" >&2
  exit 1
fi
rm -f "$R.tmp" 2>/dev/null
log "compat: report written $R"
# 面板/APP 要整份：结论在末尾，前面各段都是别人反馈时要看的东西
cat "$R" 2>/dev/null
echo "报告已存 $R"
