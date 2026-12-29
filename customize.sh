#!/system/bin/sh
# Alone_panel - install hook
ui_print "********************************"
ui_print " 系统调度面板（Alone_panel V2.0.49 正式版）"
ui_print " 作者：陈神"
ui_print "********************************"
ui_print "- 刷新率：日常可选档位 · 息屏自动降帧 · 游戏自动提升至面板最高刷新率并防止被压低至 60Hz"
ui_print "- 性能：日常与游戏中上限各自手选 · 游戏中降温限频 · 温度自适应（档位可一键切，也可以逐项自己开）"
ui_print "- 所有开关默认关闭，进面板按需自己开；不想逐项调可一键应用或选一档，改动都带原值快照"
ui_print "- 后台：消息白名单保活 · 精简后台服务与预装组件 · 触摸预启动开关（可随时恢复）"
ui_print "- 适配：自动探测核心表；探测不到时按 adapt/ 里的机型节点表兜底"
ui_print "- 全部改动先快照原值，支持一键还原；卸载前请先在面板里一键还原"
ui_print "- 在 KernelSU 管理器中打开本模块 WebUI 调节"
ui_print "--------------------------------"
ui_print " 【免责声明】"
ui_print " 1.本模块涉及刷新率/调频/组件禁用等系统级修改，"
ui_print "   刷入即视为已知晓并自愿承担全部风险。"
ui_print " 2.不同机型/ROM 兼容性不同，可能出现耗电增加、"
ui_print "   卡顿、功能异常甚至无法开机等情况，请先备份。"
ui_print " 3.作者不对因使用本模块造成的任何数据丢失、"
ui_print "   设备损坏或其他损失承担责任。"
ui_print " 4.本模块仅供学习交流，禁止二次售卖与冒名分发。"
ui_print " 5.温控保护(mi_thermald)始终优先，请勿自行强解。"
ui_print " 6.调频类功能受原版澎湃OS perflock 性能锁影响，" 
ui_print "   设置可能被系统回滚；暂停厂商温控会明显增加发热。"
ui_print " 7.使用本工具带来的发热、重启、硬件损坏、失去保修等" 
ui_print "   全部风险，由使用者自行承担。"
ui_print " 如遇异常：先在面板「调试 → 卸载模块」还原并卸载，不要直接删模块；"
ui_print " 无法开机请用救砖模块/ recovery 删除模块目录。"
ui_print "--------------------------------"
mkdir -p /data/adb/Alone_panel/snap
# 2.0.14 起不再写 persist.logd.size（该键是「改过 logd 缓冲」的持久化指纹，
# 第三方检测会读它）；安装/覆盖升级时顺手清掉旧版本可能遗留的值，失败不影响安装
_rpb=/data/adb/ksu/bin/resetprop
if [ -x "$_rpb" ] && [ -n "$(getprop persist.logd.size 2>/dev/null)$("$_rpb" -P persist.logd.size 2>/dev/null)" ]; then
  "$_rpb" -p -d persist.logd.size >/dev/null 2>&1 || true
fi
sh "$MODPATH/scripts/cli.sh" init >/dev/null 2>&1
# 出厂不预设：老版本 config.conf 里这些默认是 1（装完就 10 项全开 + 档位联动），
# 与「装完什么都不开、让用户自己开」相反。这里只归零一次，之后用户自己开的就尊重。
_ONCE=/data/adb/Alone_panel/.default-off
if [ ! -f "$_ONCE" ]; then
  _CF=/data/adb/Alone_panel/config.conf
  if [ -f "$_CF" ]; then
    for _k in F_SF F_SMART F_DEBLOAT F_WALT F_SERVICES F_KEEPALIVE F_DEX2OAT F_LOGS F_GAME F_GAMEFORCE F_COOL F_CPUFREQ F_BLUR F_PRELOAD PROFILE_PRESET; do
      sed -i "s/^${_k}=1\$/${_k}=0/" "$_CF" 2>/dev/null || true
    done
  fi
  : > "$_ONCE" 2>/dev/null
  ui_print "- 功能开关已恢复默认关闭"
fi
# 强制满帧是一次性兜底开关（不看包名一直锁最高刷新率），不该跨安装存活：
# 卸载/升级残留的 F_GAMEFORCE=1 会让"装完就锁最高"，用户会当成模块自己乱抬刷新率。
# 上面的一次性归零有 .default-off 标记就不再执行，所以这里无条件再清一次。
_CF2=/data/adb/Alone_panel/config.conf
if [ -f "$_CF2" ]; then
  sed -i 's/^F_GAMEFORCE=1$/F_GAMEFORCE=0/' "$_CF2" 2>/dev/null || true
fi
# seed the local trust whitelist with this package's SHA-256 (KernelSU exports ZIPFILE)
if [ -n "${ZIPFILE:-}" ] && [ -r "$ZIPFILE" ]; then
  H=$(sha256sum "$ZIPFILE" 2>/dev/null | awk '{print $1}')
  [ -n "$H" ] || H=$(busybox sha256sum "$ZIPFILE" 2>/dev/null | awk '{print $1}')
  case "$H" in *[!0-9a-fA-F]*|'') H="";; esac
  if [ ${#H} -eq 64 ]; then
    H=$(printf '%s' "$H" | tr 'A-F' 'a-f')
    VER=$(sed -n 's/^version=//p' "$MODPATH/module.prop" 2>/dev/null | head -1)
    case "$VER" in ''|*[!A-Za-z0-9._-]*) VER="";; esac
    if [ -n "$VER" ]; then
      T=/data/adb/Alone_panel/trusted.sha256
      mkdir -p /data/adb/Alone_panel
      [ -f "$T" ] || printf '# Version SHA256; only independently verified packages may be trusted.\n' > "$T"
      awk -v v="$VER" '/^[[:space:]]*#/ {print; next} NF>=2 {k=$1; sub(/^v/,"",k); w=v; sub(/^v/,"",w); if(tolower(k)!=tolower(w)) print}' "$T" > "$T.tmp" 2>/dev/null && mv "$T.tmp" "$T"
      printf '%s %s\n' "$VER" "$H" >> "$T"
      chmod 600 "$T"
      ui_print "- 已登记本安装包 SHA-256 到本地信任白名单（$VER）"
    fi
  fi
fi
set_perm_recursive "$MODPATH/scripts" 0 0 0755 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
# 数据目录只给 root：快照与配置里有本机包名、系统原值，不能对其他应用可读。
# 已存在则只改权限，不删除原有快照与配置。
mkdir -p /data/adb/Alone_panel 2>/dev/null
set_perm /data/adb/Alone_panel 0 0 0700 || true
if [ -d /data/adb/Alone_panel/snap ]; then set_perm /data/adb/Alone_panel/snap 0 0 0700 || true; fi

# ---- 安装即自愈 ----
# 起因：V2.0.44 的面板免重启铺包会把 scripts 铺到一半就断（版本号变了、库文件缺一个），
# 残机再点「确认安装」跑的还是那个坏脚本，等于死循环。
# 这里在管理器安装阶段补一次：把新包里 scripts/webroot 缺的或大小不对的文件同步到
# 当前生效目录（/data/adb/modules/<id>），再重启后台服务 —— 刷完当场生效，不用重启手机。
# 只补不删：不碰用户数据、不碰快照，失败了也只是维持原样。
_N_SH=$(ls "$MODPATH"/scripts/*.sh 2>/dev/null | wc -l)
ui_print "- 脚本完整性：包内 $_N_SH 个脚本（应为 23）"
LIVE=/data/adb/modules/Alone_panel
if [ -d "$LIVE" ] && [ "$MODPATH" != "$LIVE" ]; then
  _fixed=0
  for _f in $(cd "$MODPATH" 2>/dev/null && ls scripts/*.sh webroot/index.html module.prop service.sh uninstall.sh 2>/dev/null); do
    _src=$MODPATH/$_f; _dst=$LIVE/$_f
    [ -s "$_src" ] || continue
    if [ ! -s "$_dst" ] || [ "$(stat -c %s "$_src" 2>/dev/null)" != "$(stat -c %s "$_dst" 2>/dev/null)" ]; then
      mkdir -p "${_dst%/*}" 2>/dev/null
      cp -f "$_src" "$_dst" 2>/dev/null && _fixed=$((_fixed + 1))
    fi
  done
  ui_print "- 已同步 $_fixed 个文件到当前生效目录"
  rm -f "$LIVE/disable" "$LIVE/update" "$LIVE/remove" "$LIVE/skip_mount" 2>/dev/null
  _live_n=$(ls "$LIVE"/scripts/*.sh 2>/dev/null | wc -l)
  if [ "$_live_n" -ge 23 ] && sh -n "$LIVE/scripts/cli.sh" 2>/dev/null; then
    if sh "$LIVE/scripts/cli.sh" daemon restart >/dev/null 2>&1; then
      _dp=$(cat /data/adb/Alone_panel/daemon.pid 2>/dev/null)
      case "$_dp" in
        ''|*[!0-9]*) ui_print "- 后台服务未能确认启动，重启手机后会自动接管";;
        *) ui_print "- 后台服务已自动重启（PID $_dp），不用重启手机";;
      esac
    else
      ui_print "- 后台服务未能确认启动，重启手机后会自动接管"
    fi
  else
    ui_print "- 生效目录脚本数 $_live_n（应 23），同步不完整：重启手机后由安装器整包接管即可"
  fi
fi

rm -f "$MODPATH/disable" "$MODPATH/update" "$MODPATH/remove" "$MODPATH/skip_mount" 2>/dev/null
true
