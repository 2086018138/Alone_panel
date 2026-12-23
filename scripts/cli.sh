#!/system/bin/sh
# Alone_panel - CLI dispatcher (used by WebUI via ksu.exec and by service.sh)
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
export MODDIR
. "$MODDIR/scripts/util.sh"
. "$MODDIR/scripts/apply.sh"
. "$MODDIR/scripts/restore.sh"
load_conf

feat_of(){ case "$1" in F_SF) echo sf;; F_SMART) echo smart;; F_DEBLOAT) echo debloat;; F_WALT) echo walt;; F_SERVICES) echo services;; F_KEEPALIVE) echo keep;; F_DEX2OAT) echo dex;; F_LOGS) echo logs;; F_GAME) echo game;; F_COOL) echo cool;; esac; }

daemon_start(){
  if [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF" 2>/dev/null)" 2>/dev/null; then echo "already running"; return 0; fi
  rm -f "$PIDF"
  if command -v setsid >/dev/null 2>&1; then
    setsid sh "$MODDIR/scripts/daemon.sh" </dev/null >/dev/null 2>&1 &
  else
    nohup sh "$MODDIR/scripts/daemon.sh" </dev/null >/dev/null 2>&1 &
  fi
  sleep 1
  echo "started"
}
daemon_stop(){
  if [ -f "$PIDF" ]; then kill "$(cat "$PIDF" 2>/dev/null)" 2>/dev/null; rm -f "$PIDF"; fi
  echo "stopped"
}

cmd="${1:-status}"; shift 2>/dev/null
case "$cmd" in
  status) sh "$MODDIR/scripts/status.sh";;
  init) mkdir -p "$BASE" "$SNAP"; load_conf; chmod 755 "$MODDIR/scripts/"*.sh 2>/dev/null; echo ok;;
  boot-apply) apply_feature all; daemon_start;;
  apply) apply_feature "${1:-all}"; echo ok;;
  restore)
    if [ "${1:-all}" = "all" ]; then restore_all; else restore_feature "$1"; fi; echo ok;;
  set)
    k="$1"; v="$2"
    case "$k" in
      F_SF|F_SMART|F_DEBLOAT|F_WALT|F_SERVICES|F_KEEPALIVE|F_DEX2OAT|F_LOGS|F_GAME|F_COOL)
        case "$v" in 0|1) ;; *) echo "bad value"; exit 2;; esac
        conf_set "$k" "$v"
        f=$(feat_of "$k")
        if [ "$v" = 1 ]; then apply_feature "$f"; else restore_feature "$f"; fi;;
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
        # 日用：微信固定 + 自动识别机主常用软件（近 24h 启动最多）+ Maple Code
        common=$(detect_common 4)
        target="com.tencent.mm dev.mapleai.code $common"
        target=$(printf '%s\n' $target | awk '!seen[$0]++' | tr '\n' ' ' | sed 's/ *$//')
        conf_set KEEP_DAILY "\"$target\""
        up=4000;  cool=2841600; uclamp=50;;
      balanced) target="$KEEP_BALANCED"; up=6000;  cool=2649600; uclamp=50;;
      eco)      target="$KEEP_ECO";      up=10000; cool=2246400; uclamp=30;;
    esac
    load_conf
    # 处理离开保活名单的应用：把各档名单 + 快照中出现过的包都纳入判断
    allpkgs=$( { printf '%s\n' $KEEP_DAILY $KEEP_BALANCED $KEEP_ECO $KEEP_PKGS; snap_keep_pkgs; } | sort -u | tr '\n' ' ')
    if [ "$p" = eco ]; then
      for kp in $allpkgs; do
        list_has "$target" "$kp" || restrict_keep_pkg "$kp"
      done
    else
      for kp in $allpkgs; do
        list_has "$target" "$kp" || restore_pkg keep "$kp"
      done
    fi
    conf_set KEEP_PKGS "\"$target\""
    conf_set PROFILE "$p"
    conf_set WALT_UP "$up"
    conf_set COOL_MAX "$cool"
    conf_set DEX_UCLAMP "$uclamp"
    load_conf
    apply_feature walt
    [ "$F_KEEPALIVE" = 1 ] && apply_feature keep
    apply_feature dex
    log "profile -> $p (keep=$target walt_up=$up cool=$cool uclamp=$uclamp)"
    echo ok;;
  detectcommon)
    common=$(detect_common 4)
    target="com.tencent.mm dev.mapleai.code $common"
    target=$(printf '%s\n' $target | awk '!seen[$0]++' | tr '\n' ' ' | sed 's/ *$//')
    if [ "$PROFILE" = daily ]; then
      for kp in $KEEP_PKGS; do list_has "$target" "$kp" || restore_pkg keep "$kp"; done
      conf_set KEEP_PKGS "\"$target\""
    fi
    conf_set KEEP_DAILY "\"$target\""
    load_conf
    [ "$PROFILE" = daily ] && [ "$F_KEEPALIVE" = 1 ] && apply_feature keep
    log "detectcommon: $target"
    echo "$target";;
  daemon)
    case "${1:-status}" in
      start) daemon_start;; stop) daemon_stop;;
      restart) daemon_stop; sleep 1; daemon_start;;
      status) if [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF" 2>/dev/null)" 2>/dev/null; then echo running; else echo stopped; fi;;
    esac;;
  logtail) tail -n 30 "$LOG" 2>/dev/null;;
  *) echo "unknown cmd"; exit 2;;
esac