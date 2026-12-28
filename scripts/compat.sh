#!/system/bin/sh
# Alone_panel - 本机兼容性自检（只读）
#   run  : 采集并写报告，同时打印整份
#   show : 直接打印上次报告
# 报告固定写 /sdcard/alone_compat.txt，模块目录再留一份 compat.txt。
# 任何一步读不到都只记"不可读"，绝不写系统、不改配置、不联网。
MODDIR=${MODDIR:-${0%/*}/..}
PATCH_REV=compat-3
. "$MODDIR/scripts/util.sh" 2>/dev/null
. "$MODDIR/scripts/caps.sh" 2>/dev/null
R=/sdcard/alone_compat.txt
RB=$BASE/compat.txt

# 数值美化：微单位转常用单位，读不到就原样给"不可读"
num_or(){ case "$1" in ''|*[!0-9-]*) printf '不可读';; *) printf '%s' "$1";; esac; }
ua_to_ma(){ case "$1" in ''|*[!0-9-]*) printf '不可读';; *) printf '%s' "$(( $1 / 1000 ))""mA";; esac; }
uv_to_v(){ case "$1" in ''|*[!0-9-]*) printf '不可读';; *) printf '%s.%sV' "$(( $1 / 1000000 ))" "$(printf '%06d' "$(( $1 % 1000000 ))" | cut -c1-3)";; esac; }
tenth_c(){ case "$1" in ''|*[!0-9-]*) printf '不可读';; *) printf '%s.%s°C' "$(( $1 / 10 ))" "$(( $1 % 10 ))";; esac; }

cp_report(){
  echo "Alone_panel 兼容性自检报告"
  echo "生成时间=$(date '+%Y-%m-%d %H:%M:%S')"
  echo "模块版本=$(sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null)"
  echo "补丁=$PATCH_REV"
  echo

  echo "===== 隐私说明（先看这一段）====="
  echo "只采集 8 类系统硬件与配置节点：SoC/机型、CPU 各簇频率、屏幕刷新率配置、温控节点、电池电量与温度、当前前台包名、功能依赖的 cgroup 与命令路径、模块自身日志位置。"
  echo "不采集：应用列表、账号、通讯录、短信、照片、文件内容、位置、IMEI/序列号/MEID、Wi-Fi 与蓝牙信息、剪贴板；全程不联网，报告只写在本机 /sdcard/alone_compat.txt。"
  echo "唯一涉及第三方应用的一行是「当前前台包」：只取此刻焦点的那一个包名，用来判断游戏是否在前台，不扫描后台应用、不记录使用历史。"
  echo "用途只有两个：判断这台机型上模块哪些功能能用；给没覆盖到的机型补一张适配表。"
  echo "发送前可以自己删任意一行：要补适配表只留「SoC」「核心总数」「CPU 簇」「适配表建议」四段就够，其余删掉不影响。"
  echo "===== 隐私说明结束 ====="
  echo

  # ── 设备指纹 ──
  _soc=$(getprop ro.soc.model 2>/dev/null)
  [ -n "$_soc" ] || _soc=$(getprop ro.board.platform 2>/dev/null)
  [ -n "$_soc" ] || _soc=$(getprop ro.hardware 2>/dev/null)
  _ncore=$(ls -d /sys/devices/system/cpu/cpu[0-9]* 2>/dev/null | wc -l | tr -d ' ')
  echo "--- 【设备基础信息 · 机型 / SoC / 内核版本，用来匹配适配表】---"
  echo "品牌机型=$(getprop ro.product.brand 2>/dev/null) $(getprop ro.product.model 2>/dev/null)"
  echo "系统版本=$(getprop ro.build.display.id 2>/dev/null) Android=$(getprop ro.build.version.release 2>/dev/null) SDK=$(getprop ro.build.version.sdk 2>/dev/null)"
  echo "内核=$(uname -r 2>/dev/null)"
  echo "SoC=${_soc:-未知}"
  echo "核心总数=${_ncore:-?}"
  echo

  # ── CPU 簇 ──
  echo "--- 【CPU 簇 · 每簇核数 / 硬件最高频 / 当前频率 / 上限能否写入，用来判断限频类功能是否可用】---"
  for d in /sys/devices/system/cpu/cpufreq/policy*; do
    [ -d "$d" ] || continue
    _n=${d##*/policy}
    _cores=$(tr ' ' '\n' < "$d/affected_cpus" 2>/dev/null | grep -c '[0-9]')
    _mx=$(cat "$d/cpuinfo_max_freq" 2>/dev/null)
    _cur=$(cat "$d/scaling_cur_freq" 2>/dev/null)
    _w=否; [ -w "$d/scaling_max_freq" ] && _w=是
    echo "簇=policy$_n 核心数=${_cores:-?} 硬件最高频=$(num_or "$_mx")Hz 当前频率=$(num_or "$_cur")Hz 上限可写=$_w"
  done
  if [ -n "$(caps_dir big 2>/dev/null)" ]; then
    echo "自动识别=大核 $(caps_dir big 2>/dev/null) · 中核 $(caps_dir mid 2>/dev/null)"
  else
    echo "自动识别=未生成适配表（回落 大核=${CPUD_BIG:-?} 中核=${CPUD_MID:-?}）"
  fi
  echo

  # ── 适配表建议 ──
  echo "--- 【适配表建议 · 这四行贴回作者即可进适配库，簇编号已换算好】---"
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
    echo "说明=本机已按上面两簇工作；三簇以上只取峰值最高两簇，小核不参与限频"
  else
    echo "说明=自动探测没拿到簇表，把上面「CPU 簇」那几行原样发给作者即可"
  fi
  echo

  # ── 前台识别 ──
  echo "--- 【当前前台 · 只取此刻焦点那一个包名，用来判断游戏是否在前台；不扫后台、不留历史】---"
  echo "识别方式=$(fg_mode 2>/dev/null)"
  echo "当前前台包=$(fg_pkg 2>/dev/null)"
  if dmpg window 'mCurrentFocus=' >/dev/null 2>&1; then echo "窗口焦点接口=可读"; else echo "窗口焦点接口=不可读"; fi
  if dmpg activity 'ResumedActivity' >/dev/null 2>&1; then echo "活动栈接口=可读"; else echo "活动栈接口=不可读（该 ROM 不输出）"; fi
  echo

  # ── 刷新率 / 帧率 ──
  echo "--- 【屏幕帧率与刷新率配置 · 设置项当前值 + 屏幕此刻实际出帧率，用来判断锁刷新率与实时读数是否可用】---"
  echo "系统设置·峰值刷新率=$(sget system peak_refresh_rate 2>/dev/null)"
  echo "系统设置·最低刷新率=$(sget system min_refresh_rate 2>/dev/null)"
  echo "系统设置·插件刷新率=$(sget system plugin_refresh_rate 2>/dev/null)"
  echo "系统设置·温控限刷=$(sget system thermal_limit_refresh_rate 2>/dev/null)"
  echo "安全设置·用户刷新率=$(sget secure user_refresh_rate 2>/dev/null)"
  echo "安全设置·MIUI 刷新率=$(sget secure miui_refresh_rate 2>/dev/null)"
  # grep -o 带出的是整段 "vsyncRate=120.00"，不切掉前缀会把字母当非法字符判成不可用
  _vs=$(dmpg SurfaceFlinger 'vsyncRate=' 2>/dev/null | grep -m1 -oE 'vsyncRate=[0-9.]+' | cut -d= -f2)
  echo "实际帧率（屏幕此刻每秒出帧数 vsyncRate）=${_vs:-不可读}Hz"
  echo

  # ── 温控 ──
  echo "--- 【温控 · 温控分区数量 / CPU 温度上限节点 / 系统温控服务是否在跑，用来判断温控保护能否接管】---"
  _z=0; for z in /sys/class/thermal/thermal_zone*; do [ -d "$z" ] && _z=$((_z+1)); done
  _ctm=$(cpu_temp_max 2>/dev/null)
  echo "温控分区数=${_z}"
  echo "CPU 温度上限节点=$(num_or "$_ctm")（毫摄氏度，约 $(case "$_ctm" in ''|*[!0-9]*) echo '?';; *) echo $((_ctm / 1000));; esac)°C）"
  echo "系统温控服务 mi_thermald=$(pidof mi_thermald 2>/dev/null)"
  echo "模块暂停标记=$([ -f "$BASE/thermald.paused" ] && echo 有 || echo 无)"
  echo

  # ── 电池 ──
  echo "--- 【电池与充电 · 充放电状态 / 电流 / 电压 / 实时功耗 / 电池温度 / 充电限流节点，用来让面板显示实时功耗与温度】---"
  for f in status charge_type current_now voltage_now power_now temp constant_charge_current_max input_current_limit; do
    _v=''
    for p in /sys/class/power_supply/battery /sys/class/power_supply/bms; do
      [ -r "$p/$f" ] && { read -r _v < "$p/$f" 2>/dev/null; break; }
    done
    case "$f" in
      status) echo "充放电状态=${_v:-不可读}";;
      charge_type) echo "充电类型=${_v:-不可读}";;
      current_now) echo "当前电流=$(ua_to_ma "$_v")（原始 ${_v:-不可读}µA）";;
      voltage_now) echo "当前电压=$(uv_to_v "$_v")（原始 ${_v:-不可读}µV）";;
      power_now) echo "实时功耗节点=${_v:-不可读}（该节点没有时模块用电流×电压算）";;
      temp) echo "电池温度=$(tenth_c "$_v")（原始 ${_v:-不可读}，单位 0.1°C）";;
      constant_charge_current_max) echo "恒流充电上限=$(ua_to_ma "$_v")";;
      input_current_limit) echo "输入电流限制=$(ua_to_ma "$_v")";;
    esac
  done
  echo

  # ── 节点判据 ──
  echo "--- 【功能节点判据 · 直接说这台机器上哪些功能能用，依据是节点存在与可写，不靠猜】---"
  _cfw=0; for d in /sys/devices/system/cpu/cpufreq/policy*; do [ -w "$d/scaling_max_freq" ] && _cfw=1; done
  [ "$_cfw" = 1 ] && echo "CPU 限频=可用（scaling_max_freq 可写）" || echo "CPU 限频=不可用（内核锁了 cpufreq，限频类会记无适用项）"
  _cg=''
  for d in /dev/cpuctl/dex2oat /sys/fs/cgroup/cpu/dex2oat; do [ -d "$d" ] && { _cg=$d; break; }; done
  [ -n "$_cg" ] && echo "后台编译限速=可用（$_cg）" || echo "后台编译限速=不可用（没找到 dex2oat cgroup，该项会跳过）"
  _st=''
  for d in /dev/stune /dev/cpuctl; do [ -d "$d" ] && { _st=$d; break; }; done
  [ -n "$_st" ] && echo "调度权重/合成省电=可用（$_st）" || echo "调度权重/合成省电=不可用（没找到 stune/cpuctl）"
  echo "刷新率锁定写入=$(for k in "system peak_refresh_rate" "secure user_refresh_rate" "secure miui_refresh_rate" "system min_refresh_rate"; do set -- $k; printf '%s:%s ' "$2" "$(sget "$1" "$2" 2>/dev/null || echo 无)"; done)"
  echo

  # ── 依赖工具 ──
  echo "--- 【依赖工具 · 模块运行需要的系统命令是否齐全，用来判断哪一步缺工具】---"
  for b in busybox resetprop setsid pidof awk sed unzip; do
    _p=$(command -v "$b" 2>/dev/null)
    [ -n "$_p" ] || _p="无"
    echo "$b=$_p"
  done
  echo

  # ── 结论 ──
  echo "--- 【结论】---"
  _fg=$(fg_pkg 2>/dev/null)
  [ -n "$_fg" ] && echo "前台识别=可用" || echo "前台识别=不可用（需在亮屏且有前台应用时重测）"
  case "$_vs" in ''|*[!0-9.]*) echo "帧率实时读取=不可用（该 ROM 未暴露 vsyncRate，面板这一项显示为 —）";; *) echo "帧率实时读取=可用（$_vs Hz）";; esac
  if [ -n "$(caps_dir big 2>/dev/null)" ]; then echo "簇映射=已按适配表识别"; else echo "簇映射=未生成适配表（先到「性能」页生成机型适配表，再开限频类功能）"; fi
  _wok=0
  for d in /sys/devices/system/cpu/cpufreq/policy*; do [ -w "$d/scaling_max_freq" ] && _wok=1; done
  [ "$_wok" = 1 ] && echo "频率上限可写=是" || echo "频率上限可写=否（该内核锁定了 cpufreq，限频类功能会记为无适用项）"
  echo "反馈方式=整份报告直接发作者即可，不需要另外描述；介意隐私可只留「SoC / 核心总数 / CPU 簇 / 适配表建议」四段"
  echo "报告结束"
}

case "${1:-run}" in
  show)
    if [ -s "$R" ]; then cat "$R"; else echo "还没有报告，先跑一次自检"; fi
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
