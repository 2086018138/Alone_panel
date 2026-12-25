#!/system/bin/sh
# Alone_panel - 二级 CPU 调试页面实时数据（频率/状态/锁定/温度/告警/mi_thermald）
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
. "$MODDIR/scripts/util.sh"
load_conf
. "$MODDIR/scripts/cpufreq.sh"
. "$MODDIR/scripts/cpulock.sh"
. "$MODDIR/scripts/thermal.sh"

cpg_clusters_json(){
  local p d out="" first=1 cmin cmax st
  for p in $(cf_policies); do
    d=$(cf_dir "$p") || continue
    cmin=""; [ -r "$d/scaling_min_freq" ] && read -r cmin < "$d/scaling_min_freq" 2>/dev/null
    cmax=""; [ -r "$d/scaling_max_freq" ] && read -r cmax < "$d/scaling_max_freq" 2>/dev/null
    st=$(cf_state "$p")
    [ $first = 1 ] || out="$out,"
    first=0
    out="$out{\"p\":\"$p\",\"cur_min\":\"$cmin\",\"cur_max\":\"$cmax\",\"state\":\"$st\"}"
  done
  printf '[%s]' "$out"
}
# 子命令（前端按队列分别调用，避免一次全量读取卡顿）：
#   frame    静态框架：集群/档位/配置/最近结果（进入页面时一次）
#   fast     温度+实时频率+状态（默认 500ms 队列，独立）
#   temps N C 温度分批（初始化时分批延迟读取）
#   lock     持续重写锁定状态（独立 1s 队列）
#   thermald mi_thermald 状态（独立 2s 队列）
#   all      全量（兼容旧调用）
cmd="${1:-all}"
case "$cmd" in
  frame)
    cf_json; echo;;
  fast)
    printf '{"live":%s,"clusters":%s,"last":%s}\n' "$(cf_live_json)" "$(cpg_clusters_json)" "$(cf_last_json)";;
  temps)
    th_temps_json "${2:-0}" "${3:-0}"; echo;;
  lock)
    cpl_json; echo;;
  thermald)
    th_thermald_json; echo;;
  *)
    printf '{"live":%s,"clusters":%s,"lock":%s,"temps":%s,"alert":%s,"thermald":%s,"last":%s,"alertLimit":%s}\n' \
      "$(cf_live_json)" "$(cpg_clusters_json)" "$(cpl_json)" "$(th_temps_json)" "$(th_alert_json)" "$(th_thermald_json)" "$(cf_last_json)" "${TEMP_ALERT:-80}";;
esac
