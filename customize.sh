#!/system/bin/sh
# Alone_panel - install hook
ui_print "********************************"
ui_print " 系统调度面板（Alone_panel V2.0.13）"
ui_print " 作者：陈神"
ui_print "********************************"
ui_print "- 功能：游戏自动识别锁设备最高刷新率 / 日常可选刷新率 / 温控优先限频"
ui_print "- 日常自适应降帧省电 / WALT 调频缓冲"
ui_print "- 精简干预组件 / 手动消息白名单 / 编译降权 / 日志降噪"
ui_print "- 首次应用自动快照原值，卸载自动还原"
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
ui_print "   设置大概率被系统回滚；暂停厂商温控会明显提升发热。"
ui_print " 7.使用本工具带来的发热、重启、硬件损坏、失去保修等" 
ui_print "   全部风险，由使用者自行承担。"
ui_print " 如遇异常：卸载本模块即可自动还原全部改动；"
ui_print " 无法开机请用救砖模块/ recovery 删除模块目录。"
ui_print "--------------------------------"
mkdir -p /data/adb/Alone_panel/snap
sh "$MODPATH/scripts/cli.sh" init >/dev/null 2>&1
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
