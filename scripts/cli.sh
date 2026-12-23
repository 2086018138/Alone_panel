#!/system/bin/sh
# Alone_panel - CLI dispatcher (used by WebUI via ksu.exec and by service.sh)
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
export MODDIR
# 高频只读命令短路：直接 exec 对应脚本，避免每次 source apply/restore（降低轮询开销）
case "${1:-}" in
  cpupage)
    shift; exec sh "$MODDIR/scripts/cpupage.sh" "$@";;
  cpufreq)
    case "${2:-list}" in
      live|json) shift; exec sh "$MODDIR/scripts/cpufreq.sh" "$@";;
    esac;;
esac
. "$MODDIR/scripts/util.sh"
. "$MODDIR/scripts/apply.sh"
. "$MODDIR/scripts/restore.sh"
load_conf

feat_of(){ case "$1" in F_SF) echo sf;; F_SMART) echo smart;; F_DEBLOAT) echo debloat;; F_WALT) echo walt;; F_SERVICES) echo services;; F_KEEPALIVE) echo keep;; F_DEX2OAT) echo dex;; F_LOGS) echo logs;; F_GAME) echo game;; F_COOL) echo cool;; F_CPUFREQ) echo cpufreq;; esac; }

daemon_start(){ daemon_launch; watchdog_launch >/dev/null 2>&1 || true; }
daemon_stop(){ daemon_halt; }
cache_refresh(){ sh "$MODDIR/scripts/status.sh" --emit > "$BASE/status.cache.tmp" 2>/dev/null && mv "$BASE/status.cache.tmp" "$BASE/status.cache"; }
watchdog_start(){ watchdog_launch; }
watchdog_stop(){ watchdog_halt; }

cmd="${1:-status}"; shift 2>/dev/null
case "$cmd" in
  status) sh "$MODDIR/scripts/status.sh";;
  init) mkdir -p "$BASE" "$SNAP"; load_conf; chmod 755 "$MODDIR/scripts/"*.sh 2>/dev/null; echo ok;;
  boot-apply) apply_feature all; daemon_start;;
  apply) apply_feature "${1:-all}"; echo ok;;
  restore)
    if [ "${1:-all}" = "all" ]; then
      restore_all
      sh "$MODDIR/scripts/cpulock.sh" stop >/dev/null 2>&1
      conf_set F_CPULOCK 0
      sh "$MODDIR/scripts/thermal.sh" thermald resume >/dev/null 2>&1
    else
      restore_feature "$1"
      if [ "$1" = "cpufreq" ]; then
        sh "$MODDIR/scripts/cpulock.sh" stop >/dev/null 2>&1
        conf_set F_CPULOCK 0
      fi
    fi
    echo ok;;
  set)
    k="$1"; v="$2"
    case "$k" in
      F_SF|F_SMART|F_DEBLOAT|F_WALT|F_SERVICES|F_KEEPALIVE|F_DEX2OAT|F_LOGS|F_GAME|F_COOL|F_CPUFREQ|COOL_AUTO)
        case "$v" in 0|1) ;; *) echo "bad value"; exit 2;; esac
        conf_set "$k" "$v"
        f=$(feat_of "$k")
        if [ "$v" = 1 ]; then apply_feature "$f"; else restore_feature "$f"; fi
        [ "$k" = F_CPUFREQ ] && cache_refresh;;
      WALT_UP|WALT_DOWN)
        case "$v" in ''|*[!0-9]*) echo "bad value"; exit 2;; esac
        [ "$v" -le 100000 ] || { echo "out of range"; exit 2; }
        conf_set "$k" "$v"; apply_feature walt;;
      COOL_MAX)
        case "$v" in ''|*[!0-9]*) echo "bad value"; exit 2;; esac
        best=$(awk -v t="$v" '{for(i=1;i<=NF;i++) if($i<=t && $i>b) b=$i} END{print b+0}' /sys/devices/system/cpu/cpufreq/policy6/scaling_available_frequencies 2>/dev/null)
        [ "$best" -gt 0 ] 2>/dev/null || { echo "bad freq"; exit 2; }
        cool_uncap
        conf_set COOL_MAX "$best"; load_conf; apply_feature cool;;
      COOL_MID)
        case "$v" in ''|*[!0-9]*) echo "bad value"; exit 2;; esac
        best=$(awk -v t="$v" '{for(i=1;i<=NF;i++) if($i<=t && $i>b) b=$i} END{print b+0}' /sys/devices/system/cpu/cpufreq/policy0/scaling_available_frequencies 2>/dev/null)
        [ "$best" -gt 0 ] 2>/dev/null || { echo "bad freq"; exit 2; }
        cool_uncap
        conf_set COOL_MID "$best"; load_conf; apply_feature cool;;
      DEX_SHARES)
        case "$v" in ''|*[!0-9]*) echo "bad value"; exit 2;; esac
        [ "$v" -ge 64 ] && [ "$v" -le 4096 ] || { echo "out of range"; exit 2; }
        conf_set "$k" "$v"; apply_feature dex;;
      DEX_IDLE)
        case "$v" in 0|1) ;; *) echo "bad value"; exit 2;; esac
        conf_set "$k" "$v"; apply_feature dex;;
      DEX_UCLAMP)
        case "$v" in max) ;; ''|*[!0-9]*) echo "bad value"; exit 2;; *) [ "$v" -ge 10 ] && [ "$v" -le 100 ] || { echo "out of range"; exit 2; };; esac
        conf_set "$k" "$v"; apply_feature dex;;
      CPUFREQ_SHOW)
        case "$v" in 0|1) ;; *) echo "bad value"; exit 2;; esac
        conf_set "$k" "$v"; load_conf; cache_refresh;;
      F_CPULOCK)
        case "$v" in 0|1) ;; *) echo "bad value"; exit 2;; esac
        conf_set "$k" "$v"; load_conf
        if [ "$v" = 1 ]; then
          sh "$MODDIR/scripts/cpulock.sh" start
        else
          sh "$MODDIR/scripts/cpulock.sh" stop
        fi
        cache_refresh;;
      F_CPULOCK_AGGR)
        case "$v" in 0|1) ;; *) echo "bad value"; exit 2;; esac
        conf_set "$k" "$v"; load_conf
        cache_refresh;;
      TEMP_ALERT)
        case "$v" in ''|*[!0-9]*) echo "bad value"; exit 2;; esac
        [ "$v" -ge 30 ] && [ "$v" -le 110 ] || { echo "out of range"; exit 2; }
        conf_set "$k" "$v"; load_conf; cache_refresh;;
      LOGD_SIZE)
        case "$v" in 256K|512K|1M|2M|4M) ;; *) echo "bad value"; exit 2;; esac
        conf_set "$k" "$v"; apply_feature logs;;
      LOG_TAGS)
        valid_list "$v" || { echo "bad tags"; exit 2; }
        restore_feature logs
        conf_set LOG_TAGS "\"$v\""
        load_conf; apply_feature logs;;
      *) echo "unknown key"; exit 2;;
    esac
    echo ok;;
  keep|svc|deb|game)
    sub="$1"; p="$2"
    valid_token "$p" || { echo "bad pkg"; exit 2; }
    case "$cmd" in keep) key=KEEP_PKGS; f=keep;; svc) key=SERVICES_PKGS; f=services;; deb) key=DEBLOAT_PKGS; f=debloat;; game) key=GAME_PKGS; f=game;; esac
    eval "list=\$$key"
    case "$sub" in
      add)
        pkg_installed "$p" || { echo "not installed"; exit 2; }
        list=$(list_add "$list" "$p"); conf_set "$key" "\"$list\""; load_conf; apply_feature "$f";;
      remove)
        restore_pkg "$f" "$p"
        list=$(list_del "$list" "$p"); conf_set "$key" "\"$list\""; load_conf;;
      *) echo "bad sub"; exit 2;;
    esac
    if [ "$cmd" = keep ]; then
      [ "$key" = KEEP_PKGS ] && case "$PROFILE" in daily) conf_set KEEP_DAILY "\"$list\"";; balanced) conf_set KEEP_BALANCED "\"$list\"";; eco) conf_set KEEP_ECO "\"$list\"";; esac
    fi
    echo ok;;
  profile)
    p="$1"
    case "$p" in
      daily|balanced|eco) ;;
      *) echo "bad profile"; exit 2;;
    esac
    case "$p" in
      daily)
        # 日用：微信固定 + 自动识别机主常用软件（用缓存立即返回，后台重新识别）
        common=$(common_cached)
        target="com.tencent.mm dev.mapleai.code $common"
        target=$(printf '%s\n' $target | awk '!seen[$0]++' | tr '\n' ' ' | sed 's/ *$//')
        conf_set KEEP_DAILY "\"$target\""
        up=4000;  cool=3513600; mid=2745600; uclamp=50;;
      balanced) target="$KEEP_BALANCED"; up=6000;  cool=2649600; mid=1996800; uclamp=50;;
      eco)      target="$KEEP_ECO";      up=10000; cool=2246400; mid=1555200; uclamp=30;;
    esac
    load_conf
    conf_set KEEP_PKGS "\"$target\""
    conf_set PROFILE "$p"
    conf_set WALT_UP "$up"
    conf_set COOL_MAX "$cool"
    conf_set COOL_MID "$mid"
    conf_set DEX_UCLAMP "$uclamp"
    # 耗时的还原/应用放到后台执行，WebUI 立即返回，避免界面卡住
    (
      sleep 1
      # 只有日用档才重新识别常用应用（usagestats 扫描较慢，放后台）
      # 其它档位沿用各自固定的 target，不能重算成日用档名单
      if [ "$p" = daily ]; then
        common=$(common_refresh)
        target="com.tencent.mm dev.mapleai.code $common"
        target=$(printf '%s\n' $target | awk '!seen[$0]++' | tr '\n' ' ' | sed 's/ *$//')
        conf_set KEEP_DAILY "\"$target\""
        conf_set KEEP_PKGS "\"$target\""
      fi
      load_conf
      allpkgs=$( { printf '%s\n' $KEEP_DAILY $KEEP_BALANCED $KEEP_ECO $KEEP_PKGS; snap_keep_pkgs; keep_all_list; } | sort -u | tr '\n' ' ')
      if [ "$p" = eco ]; then
        for kp in $allpkgs; do
          list_has "$target" "$kp" || restrict_keep_pkg "$kp"
        done
      else
        for kp in $allpkgs; do
          list_has "$target" "$kp" || restore_pkg keep "$kp"
        done
      fi
      load_conf
      apply_feature walt
      [ "$F_KEEPALIVE" = 1 ] && apply_feature keep
      apply_feature dex
      sh "$MODDIR/scripts/status.sh" --emit > "$BASE/status.cache.tmp" 2>/dev/null && mv "$BASE/status.cache.tmp" "$BASE/status.cache"
      log "profile applied -> $p (keep=$target walt_up=$up cool=$cool mid=$mid uclamp=$uclamp)"
    ) &
    if command -v setsid >/dev/null 2>&1; then
      : # setsid 已在子 shell 内部使用
    fi
    log "profile -> $p (pending apply, keep=$target)"
    echo ok;;
  detectcommon)
    # 立即返回当前名单，实际识别在后台进行
    target="com.tencent.mm dev.mapleai.code $(common_cached)"
    target=$(printf '%s\n' $target | awk '!seen[$0]++' | tr '\n' ' ' | sed 's/ *$//')
    (
      sleep 1
      common=$(common_refresh)
      target="com.tencent.mm dev.mapleai.code $common"
      target=$(printf '%s\n' $target | awk '!seen[$0]++' | tr '\n' ' ' | sed 's/ *$//')
      if [ "$PROFILE" = daily ]; then
        for kp in $KEEP_PKGS; do list_has "$target" "$kp" || restore_pkg keep "$kp"; done
        conf_set KEEP_PKGS "\"$target\""
        load_conf
        [ "$F_KEEPALIVE" = 1 ] && apply_feature keep
      fi
      conf_set KEEP_DAILY "\"$target\""
      load_conf
      sh "$MODDIR/scripts/status.sh" --emit > "$BASE/status.cache.tmp" 2>/dev/null && mv "$BASE/status.cache.tmp" "$BASE/status.cache"
      log "detectcommon applied: $target"
    ) &
    log "detectcommon -> $target (pending)"
    echo "$target";;
  update)
    case "${1:-info}" in
      info) sh "$MODDIR/scripts/update.sh" info;;
      policy) sh "$MODDIR/scripts/update.sh" policy;;
      bgcheck) sh "$MODDIR/scripts/update.sh" bgcheck;;
      dlstate) sh "$MODDIR/scripts/update.sh" dlstate;;
      bgdownload) case "$2" in ''|*[!A-Za-z0-9._-]*) echo badver; exit 2;; esac; sh "$MODDIR/scripts/update.sh" bgdownload "$2";;
      check) sh "$MODDIR/scripts/update.sh" check;;
      notify) sh "$MODDIR/scripts/update.sh" notify; echo ok;;
      download) case "$2" in ''|*[!A-Za-z0-9._-]*) echo badver; exit 2;; esac; sh "$MODDIR/scripts/update.sh" download "$2";;
      trust) sh "$MODDIR/scripts/update.sh" trust "$2" "$3";;
      install) sh "$MODDIR/scripts/update.sh" install;;
      bginstall) sh "$MODDIR/scripts/update.sh" bginstall;;
      *) echo "bad sub"; exit 2;;
    esac;;
  cpufreq)
    sh "$MODDIR/scripts/cpufreq.sh" "$@"
    _cfrc=$?
    case "${1:-list}" in live|json) ;; *) cache_refresh;; esac
    exit $_cfrc;;
  cpulock)
    sh "$MODDIR/scripts/cpulock.sh" "$@"
    _clrc=$?
    cache_refresh
    exit $_clrc;;
  thermal)
    sh "$MODDIR/scripts/thermal.sh" "$@"
    _thrc=$?
    cache_refresh
    exit $_thrc;;
  cpupage)
    sh "$MODDIR/scripts/cpupage.sh";;
  daemon)
    case "${1:-status}" in
      start) daemon_start;; stop) daemon_stop;;
      restart) daemon_stop && daemon_start;;
      status) if daemon_alive; then echo running; else echo stopped; fi;;
    esac;;
  watchdog)
    case "${1:-status}" in
      start) watchdog_start;; stop) watchdog_stop;;
      restart) watchdog_stop && watchdog_start;;
      status) if watchdog_alive; then echo running; else echo stopped; fi;;
    esac;;
  logtail) tail -n 30 "$LOG" 2>/dev/null;;
  *) echo "unknown cmd"; exit 2;;
esac