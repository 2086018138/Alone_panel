#!/bin/sh
# 构建明文版模块 zip（从源码直接打包）
set -e
cd "$(dirname "$0")"
VERSION=$(sed -n 's/^version=//p' module.prop)
OUT="Alone_panel-${VERSION}.zip"
rm -f "$OUT"
zip -r "$OUT" module.prop customize.sh service.sh uninstall.sh scripts webroot adapt data \
    -x '*.DS_Store' >/dev/null
echo "built: $OUT"
ls -lh "$OUT"
