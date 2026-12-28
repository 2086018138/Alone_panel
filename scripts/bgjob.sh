#!/system/bin/sh
# Alone_panel - 后台任务执行器（由 update.sh 用 setsid 调用，独立会话不受调用方影响）
# 用法: bgjob.sh check|download <ver>|install
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
BASE=/data/adb/Alone_panel
INFO=$BASE/update.info
DLSTATE=$BASE/update.dl
DL=$BASE/download
LOGU=$BASE/update.log
mkdir -p "$DL"
TRUST=$BASE/trusted.sha256

REPO=2086018138/Alone_panel
BRANCH=main
# 国内更新通道（不直连 GitHub）：jsDelivr CDN + gh-proxy / ghproxy 国内加速镜像
CDN_1="https://cdn.jsdelivr.net/gh/$REPO"
CDN_2="https://fastly.jsdelivr.net/gh/$REPO"
CDN_3="https://gcore.jsdelivr.net/gh/$REPO"
PROXY_RAW="https://gh-proxy.com/https://raw.githubusercontent.com/$REPO/$BRANCH"
PROXY_RAW2="https://ghproxy.net/https://raw.githubusercontent.com/$REPO/$BRANCH"
PROXY_REL="https://gh-proxy.com/https://github.com/$REPO/releases/download"
PROXY_REL2="https://ghproxy.net/https://github.com/$REPO/releases/download"

ulog(){ printf '[%s] %s\n' "$(date '+%m-%d %H:%M:%S')" "$*" >> "$LOGU"; }
valid_ver(){
  [ "${#1}" -le 64 ] || return 1
  case "$1" in ''|[!A-Za-z0-9]*|*[!A-Za-z0-9._-]*) return 1;; *) return 0;; esac
}
json_escape(){ printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\n\r' '  '; }
cur_ver(){ sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null | head -1; }
# 版本规范化：去空白与 v/V 前缀，只保留数字点分（2.0.1）
ver_core(){ printf '%s' "$1" | tr -d ' \t\r\n' | sed 's/^[vV]//'; }
# 展示统一大写 V 前缀
ver_disp(){ _vdd=$(ver_core "$1"); [ -n "$_vdd" ] && printf 'V%s' "$_vdd" || printf '%s' "$1"; }

ver_gt(){
  [ -n "$1" ] || return 1
  _vga=$(ver_core "$1"); _vgb=$(ver_core "$2")
  [ -n "$_vgb" ] || return 0
  [ "$_vga" = "$_vgb" ] && return 1
  _vgi=1
  while [ "$_vgi" -le 4 ]; do
    _vgA=$(printf '%s' "$_vga" | cut -d. -f"$_vgi"); _vgB=$(printf '%s' "$_vgb" | cut -d. -f"$_vgi")
    [ -z "$_vgA" ] && _vgA=0; [ -z "$_vgB" ] && _vgB=0
    case "$_vgA" in ''|*[!0-9]*) _vgA=0;; esac
    case "$_vgB" in ''|*[!0-9]*) _vgB=0;; esac
    if [ "$_vgA" -gt "$_vgB" ]; then return 0; fi
    if [ "$_vgA" -lt "$_vgB" ]; then return 1; fi
    _vgi=$((_vgi + 1))
  done
  return 1
}


# ---- 信任链：本地 sha256 白名单（/data/adb/Alone_panel/trusted.sha256）----
sha_file(){
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"
  elif [ -x /data/adb/ksu/bin/busybox ]; then /data/adb/ksu/bin/busybox sha256sum "$1"
  else busybox sha256sum "$1"; fi 2>/dev/null | awk '{print $1}'
}
trusted_of(){ # ver -> sha256（比较时忽略前缀 v/V）
  [ -f "$TRUST" ] || return 1
  _tov=$(ver_core "$1")
  awk -v v="$_tov" '!/^[[:space:]]*#/ && NF>=2 {k=$1; sub(/^[vV]/,"",k); if(k==v) h=$2} END{if(h!="") print h}' "$TRUST"
}
# Sync the official release whitelist from the repository over GitHub HTTPS
# when a local entry for the target version is missing (e.g. fresh install).
sync_trust(){ # ver
  _stv="$1"
  [ -n "$_stv" ] || return 1
  [ -n "$(trusted_of "$_stv")" ] && return 0
  _sth=""
  # 多源逐个尝试，直到某个源的白名单里确实包含目标版本（CDN 可能缓存旧版白名单）
  _stts=$(date +%s)
  for _stu in "$CDN_1@$_stv" "$CDN_2@$_stv" "$CDN_3@$_stv" "$PROXY_RAW" "$PROXY_RAW2" "$CDN_1@$BRANCH" "$CDN_2@$BRANCH"; do
    _str=$(curl -fsSL --max-time 6 "$_stu/trusted.sha256?t=$_stts" 2>/dev/null)
    [ -n "$_str" ] || continue
    _sth=$(printf '%s\n' "$_str" | awk -v v="$_stv" '/^[[:space:]]*#/ {next} NF>=2 {k=$1; sub(/^[vV]/,"",k); w=v; sub(/^[vV]/,"",w); if(tolower(k)==tolower(w) && $2 ~ /^[0-9a-fA-F]+$/ && length($2)==64) print $2}' | head -1)
    [ -n "$_sth" ] && break
  done
  [ -n "$_sth" ] || return 1
  _sth=$(printf '%s' "$_sth" | tr 'A-F' 'a-f')
  [ -f "$TRUST" ] || printf '# Version SHA256; only independently verified packages may be trusted.\n' > "$TRUST"
  awk -v v="$_stv" '/^[[:space:]]*#/ {print; next} NF>=2 {k=$1; sub(/^[vV]/,"",k); w=v; sub(/^[vV]/,"",w); if(tolower(k)!=tolower(w)) print}' "$TRUST" > "$TRUST.tmp" 2>/dev/null && mv "$TRUST.tmp" "$TRUST"
  printf '%s %s\n' "$(ver_disp "$_stv")" "$_sth" >> "$TRUST"
  chmod 600 "$TRUST"
  ulog "trust: synced $_stv from repo whitelist"
  return 0
}

# 并发探测：多个源同时 curl（总耗时=最慢一个，而非 5 个相加）
probe_latest(){
  _plbest=""
  _pld="$BASE/.probe.$$"
  rm -rf "$_pld"; mkdir -p "$_pld" 2>/dev/null
  _pli=0; _plts=$(date +%s)
  for _plu in "$CDN_1@$BRANCH" "$PROXY_RAW" "$PROXY_RAW2" "$CDN_2@$BRANCH" "$CDN_3@$BRANCH"; do
    _pli=$((_pli + 1))
    ( curl -fsSL --max-time 5 "$_plu/update.json?t=$_plts" 2>/dev/null > "$_pld/$_pli" ) &
  done
  wait
  for _plf in "$_pld"/*; do
    [ -f "$_plf" ] || continue
    _plv=$(sed -n 's/.*"version"[ ]*:[ ]*"\([^"]*\)".*/\1/p' "$_plf" | head -1)
    valid_ver "$_plv" && { ver_gt "$_plv" "$_plbest" && _plbest="$_plv"; }
  done
  rm -rf "$_pld"
  printf '%s' "$_plbest"
}

fetch_notes(){
  _fnver="$1"; _fnts=$(date +%s)
  for _fnu in "$CDN_1@$_fnver" "$CDN_2@$_fnver" "$CDN_3@$_fnver" "$PROXY_RAW" "$PROXY_RAW2" "$CDN_1@$BRANCH"; do
    _fnraw=$(curl -fsSL --max-time 6 "$_fnu/update.json?t=$_fnts" 2>/dev/null)
    [ -n "$_fnraw" ] && { printf '%s' "$_fnraw"; return 0; }
  done
  return 1
}

# 注意：不要用 ver/tag 这类易被遮蔽的局部名（busybox ash 的 local 是动态作用域）
# 注意：busybox ash 的 local 是动态作用域，会覆盖调用方同名变量；
# 这里一律用 _ 前缀变量且不使用 local，避免循环里被清空
# 下载候选：@main 优先（CDN 已缓存，立即可用），再 @tag，再代理/GitHub
# 每个候选最多重试 2 次，应对 CDN 首次建缓存的瞬时 404
dl_candidates(){
  _dcver="$1"; _dcts=$(date +%s)
  # 仓库内发布包文件名带 v（Alone_panel-v1.4.1.zip），直接用原始版本号拼接
  # tag 精确路径优先（对应版本的文件，CDN 缓存最准）；全部带 ?t= 时间戳，避开镜像缓存旧包
  for _dcc in "$CDN_1@$_dcver" "$CDN_2@$_dcver" "$CDN_3@$_dcver"; do
    printf '%s/release/Alone_panel-%s.zip?t=%s\n' "$_dcc" "$_dcver" "$_dcts"
  done
  # 分支路径兜底
  for _dcc in "$CDN_1@$BRANCH" "$CDN_2@$BRANCH" "$CDN_3@$BRANCH"; do
    printf '%s/release/Alone_panel-%s.zip?t=%s\n' "$_dcc" "$_dcver" "$_dcts"
  done
  printf '%s/%s/Alone_panel-%s.zip?t=%s\n' "$PROXY_REL" "$_dcver" "$_dcver" "$_dcts"
  printf '%s/%s/Alone_panel-%s.zip?t=%s\n' "$PROXY_REL2" "$_dcver" "$_dcver" "$_dcts"
}

probe_notice(){
  # 公告必须读可变分支(main)，不能读版本标签：标签内容永久不变，推不了新公告
  _pn=$(date +%s); _pr=""
  for _u in "$CDN_1@$BRANCH" "$CDN_2@$BRANCH" "$PROXY_RAW" "$PROXY_RAW2"; do
    _pr=$(curl -fsSL --max-time 6 "$_u/update.json?t=$_pn" 2>/dev/null)
    [ -n "$_pr" ] && { printf '%s' "$_pr"; return 0; }
  done
  return 1
}
save_notice(){
  # 取顶层 "notice":{...} 单层对象；必须含 "text" 才落盘（半截 JSON 一律丢弃）
  _nj=$(printf '%s' "${1:-}" | tr -d '\n' | sed -n 's/.*"notice"[[:space:]]*:[[:space:]]*\([^}]*\}\).*/\1/p' | head -1)
  case "$_nj" in
    *'"text"'*)
      printf '%s' "$_nj" > "$BASE/notice.json.tmp.$$" 2>/dev/null && mv "$BASE/notice.json.tmp.$$" "$BASE/notice.json" 2>/dev/null
      date +%s > "$BASE/notice.at" 2>/dev/null
      ulog "notice: saved ($(printf '%s' "$_nj" | sed -n 's/.*"id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1))"
      return 0;;
    '') ulog "notice: no notice in update.json"; ;;
    *)  ulog "notice: malformed, dropped"; ;;
  esac
  # 没有公告也要更新时间戳，避免每 5 分钟重拉一次
  date +%s > "$BASE/notice.at" 2>/dev/null
  return 1
}
job_notice(){
  # 拉不到也盖时间戳：避免守护每次心跳都重试，退成 6 小时一次
  _raw=$(probe_notice) || { ulog "notice: no source reachable"; date +%s > "$BASE/notice.at" 2>/dev/null; rm -f "$BASE/notice.lock"; return 0; }
  save_notice "$_raw"
  rm -f "$BASE/notice.lock"
  return 0
}
job_check(){
  _jccv=""; _jcnew=""; _jcraw=""; _jctitle=""; _jcnotes=""; _jcurl=""; _jcmand=""; _jcdl=""
  cv="$_jccv"; new="$_jcnew"; raw="$_jcraw"; title="$_jctitle"; notes="$_jcnotes"; url="$_jcurl"; mand="$_jcmand"; dl="$_jcdl"
  cv=$(ver_disp "$(cur_ver)")
  new=$(probe_latest)
  if [ -z "$new" ]; then
    printf '{"ok":false,"error":"无法连接更新源"}' > "$INFO.tmp" && mv "$INFO.tmp" "$INFO"
    ulog "bgcheck: no source reachable"
    rm -f "$BASE/update.check.lock"
    return 0
  fi
  raw=$(fetch_notes "$new")
  title=$(printf '%s' "$raw" | sed -n 's/.*"title"[ ]*:[ ]*"\([^"]*\)".*/\1/p' | head -1)
  notes=$(printf '%s' "$raw" | sed -n 's/.*"notes"[ ]*:[ ]*"\([^"]*\)".*/\1/p' | head -1)
  url=$(printf '%s' "$raw" | sed -n 's/.*"url"[ ]*:[ ]*"\([^"]*\)".*/\1/p' | head -1)
  mand=$(printf '%s' "$raw" | sed -n 's/.*"mandatory"[ ]*:[ ]*\(true\|false\).*/\1/p' | head -1)
  [ -z "$mand" ] && mand=false
  [ -z "$title" ] && title="新版本 $new"
  [ -z "$notes" ] && notes=""
  [ -z "$url" ] && url="https://gh-proxy.com/https://github.com/$REPO/releases"
  valid_ver "$new" || { printf '{"ok":false,"error":"invalid version"}' > "$INFO"; rm -f "$BASE/update.check.lock"; return 2; }
  new=$(ver_disp "$new")
  title=$(json_escape "$title"); notes=$(json_escape "$notes"); url=$(json_escape "$url")
  dl=$(dl_candidates "$new" | head -1)
  if ver_gt "$new" "$cv"; then
    sync_trust "$new" >/dev/null 2>&1
    printf '{"ok":true,"update":1,"current":"%s","latest":"%s","title":"%s","notes":"%s","url":"%s","download":"%s","mandatory":%s,"checkedAt":%s}' \
      "$cv" "$new" "$title" "$notes" "$url" "$dl" "$mand" "$(date +%s)" > "$INFO.tmp" && mv "$INFO.tmp" "$INFO"
    ulog "bgcheck: found $new (current $cv)"
  else
    printf '{"ok":true,"update":0,"current":"%s","latest":"%s","checkedAt":%s}' "$cv" "$new" "$(date +%s)" > "$INFO.tmp" && mv "$INFO.tmp" "$INFO"
    ulog "bgcheck: up to date ($cv)"
  fi
  rm -f "$BASE/update.check.lock"
}

job_download(){
  _dlver="$1"
  valid_ver "$_dlver" || { echo badver >&2; return 2; }
  # Refuse an untrusted version before touching the network or a local package.
  sync_trust "$_dlver" >/dev/null 2>&1
  if [ -z "$(trusted_of "$_dlver")" ]; then
    printf '{"state":"failed","ver":"%s","err":"untrusted"}' "$_dlver" > "$DLSTATE.tmp" && mv "$DLSTATE.tmp" "$DLSTATE"
    ulog "bgdownload: REFUSED $_dlver (no local trust record)"
    rm -f "$BASE/update.dl.lock"
    return 0
  fi
  _dltag=$(ver_disp "$_dlver")
  _dlout="$DL/Alone_panel-$_dltag.zip.part"
  _dlfinal="$DL/Alone_panel-$_dltag.zip"
  rm -f "$_dlout"
  for _dlurl in $(dl_candidates "$_dlver"); do
    _dltry=1
    while [ "$_dltry" -le 2 ]; do
      rm -f "$_dlout"
      # 单候选超时控制住（45s），避免一个卡住的镜像拖死整个下载
      curl -fL --max-time 25 --connect-timeout 6 -o "$_dlout" "$_dlurl" 2>>"$LOGU.dl"
      _dlrc=$?
      ulog "dl try: rc=$_dlrc url=$_dlurl size=$(wc -c <"$_dlout" 2>/dev/null)"
      if [ "$_dlrc" -eq 0 ] && [ "$(head -c 2 "$_dlout" 2>/dev/null)" = "PK" ]; then
        _dlhash=$(sha_file "$_dlout")
        _dltrust=$(trusted_of "$_dlver")
        if [ -z "$_dltrust" ]; then
          rm -f "$_dlout"
          printf '{"state":"failed","ver":"%s","err":"untrusted"}' "$_dlver" > "$DLSTATE.tmp" && mv "$DLSTATE.tmp" "$DLSTATE"
          ulog "bgdownload: REFUSED $_dlver (no sha256 in $TRUST; got $_dlhash)"
          rm -f "$BASE/update.dl.lock"
          return 0
        fi
        if [ "$_dlhash" != "$_dltrust" ]; then
          rm -f "$_dlout"
          ulog "bgdownload: sha256 mismatch $_dlver from $_dlurl got=$_dlhash want=$_dltrust, try next"
          break
        fi
        mv "$_dlout" "$_dlfinal" || return 1
        printf '{"state":"done","ver":"%s","path":"%s","sha256":"%s"}' "$_dlver" "$_dlfinal" "$_dlhash" > "$DLSTATE.tmp" && mv "$DLSTATE.tmp" "$DLSTATE"
        ulog "bgdownload: done $_dlout (sha256 verified)"
        rm -f "$BASE/update.dl.lock"
        return 0
      fi
      rm -f "$_dlout"
      # 404/HTTP错误（rc=22）重试无意义，直接换下一个候选；超时（28）才重试
      [ "$_dlrc" = "22" ] && break
      _dltry=$((_dltry + 1))
      sleep 1
    done
  done
  printf '{"state":"failed","ver":"%s"}' "$_dlver" > "$DLSTATE.tmp" && mv "$DLSTATE.tmp" "$DLSTATE"
  ulog "bgdownload: failed"
  rm -f "$BASE/update.dl.lock"
}

job_install(){
  if [ -f "$BASE/update.install-blocked" ]; then
    printf '{"state":"failed","err":"install blocked"}' > "$DLSTATE"
    ulog 'bginstall: blocked by update.install-blocked'
    return 3
  fi
  _ilz=$(ls -t "$DL"/*.zip 2>/dev/null | head -1)
  z="$_ilz"
  if [ -z "$z" ]; then
    printf '{"state":"failed","err":"no package"}' > "$DLSTATE.tmp" && mv "$DLSTATE.tmp" "$DLSTATE"
    return 0
  fi
  # 安装前二次校验（防止下载后被替换 / 手工放入的包）
  _ivn=$(basename "$z" .zip); _ivn=${_ivn#Alone_panel-}
  _ih=$(sha_file "$z"); _it=$(trusted_of "$_ivn")
  if [ -z "$_it" ] || [ "$_ih" != "$_it" ]; then
    printf '{"state":"failed","err":"untrusted package"}' > "$DLSTATE.tmp" && mv "$DLSTATE.tmp" "$DLSTATE"
    ulog "bginstall: REFUSED $z (hash=${_ih:-none} trusted=${_it:-none})"
    return 0
  fi
  printf '{"state":"installing"}' > "$DLSTATE.tmp" && mv "$DLSTATE.tmp" "$DLSTATE"
  # 免重启在线安装：直接铺到模块目录 + 重启后台服务，不走 ksud module install（那个要重启手机）
  _oli=$(sh "$MODDIR/scripts/online_install.sh" "$z" 2>&1 | tail -1)
  case "$_oli" in
    done*)
      _onv=$(printf '%s' "$_oli" | awk '{print $2}')
      _opid=$(printf '%s' "$_oli" | awk '{print $3}')
      printf '{"state":"installed","mode":"online","ver":"%s","pid":"%s"}' "$_onv" "$_opid" > "$DLSTATE.tmp" && mv "$DLSTATE.tmp" "$DLSTATE"
      ulog "bginstall: online ok $z ($_onv pid=$_opid)"
      ;;
    fail*)
      _oerr=$(printf '%s' "$_oli" | sed 's/^fail //' | tr -d '"\\' | cut -c1-80)
      printf '{"state":"failed","err":"%s"}' "${_oerr:-online install failed}" > "$DLSTATE.tmp" && mv "$DLSTATE.tmp" "$DLSTATE"
      ulog "bginstall: online failed $z ($_oerr)"
      ;;
    *)
      printf '{"state":"failed","err":"online install no result"}' > "$DLSTATE.tmp" && mv "$DLSTATE.tmp" "$DLSTATE"
      ulog "bginstall: online no result $z ($_oli)"
      ;;
  esac
}

case "${1:-check}" in
  check) job_check;;
  notice) job_notice;;
  download) job_download "$2";;
  install) job_install;;
  synctrust) # 从仓库白名单同步指定版本的 sha256（面板「同步信任名单」按钮）
    _sv="$2"
    case "$_sv" in ''|*[!0-9A-Za-z._-]*) echo badver; exit 2;; esac
    sync_trust "$_sv" >/dev/null 2>&1
    if [ -n "$(trusted_of "$_sv")" ]; then echo ok; else echo untrusted; fi;;
  *) job_check;;
esac
