#!/system/bin/sh
# Alone_panel - 后台应用选择页：按需列出已安装应用（默认第三方 + 可选系统应用）
MODDIR=$(cd "${0%/*}/.." 2>/dev/null && pwd); MODDIR=${MODDIR:-/data/adb/modules/Alone_panel}
BASE=/data/adb/Alone_panel

mkarr(){
  pm list packages "$1" 2>/dev/null | sed 's/^package://' | sort -u | awk '
    BEGIN { printf "[" }
    /^[A-Za-z0-9._-]+$/ { if (n++) printf ","; printf "\"%s\"", $0 }
    END { printf "]" }'
}

printf '{"third":%s,"sys":%s}\n' "$(mkarr -3)" "$(mkarr -s)"
