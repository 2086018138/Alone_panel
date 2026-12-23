#!/usr/bin/env bash
# 创建 GitHub Release 并上传模块包（需 GH_TOKEN 环境变量）
set -euo pipefail
cd "$(dirname "$0")"
API="https://api.github.com"
REPO="2086018138/Alone_panel"
TAG="${1:-v1.3.1}"

BODY=$(cat <<'EOF'
## 系统调度面板 Alone_panel v1.3.1

KernelSU 模块 · 游戏自动锁 120 帧 / 温控优先限频 / 日用·均衡·省电三档 / 常用应用智能保活 / 可视化 WebUI

**安装**：KernelSU 管理器 → 模块 → 安装 → 选择下方 zip → 重启 → 模块页「打开」进入面板。

**注意**：这是 AES-256 加密分发包，安装时自动解密，无需输入密码。

**风险提示**：涉及刷新率/调频/组件禁用等系统级修改，刷前请备份，风险自负；温控保护始终优先。
EOF
)

echo "==> 创建 Release $TAG"
RID=$(curl -fsS -X POST \
  -H "Authorization: Bearer $GH_TOKEN" \
  -H "Accept: application/vnd.github+json" \
  -H "X-GitHub-Api-Version: 2022-11-28" \
  -d "{\"tag_name\":\"$TAG\",\"name\":\"$TAG\",\"body\":$(printf '%s' "$BODY" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))'),\"draft\":false,\"prerelease\":false}" \
  "$API/repos/$REPO/releases" | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')
echo "    release_id=$RID"

for z in release/*.zip; do
  [ -f "$z" ] || continue
  echo "==> 上传 $(basename "$z")"
  curl -fsS -X POST \
    -H "Authorization: Bearer $GH_TOKEN" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    -H "Content-Type: application/octet-stream" \
    --data-binary "@$z" \
    "$API/repos/$REPO/releases/$RID/assets?name=$(basename "$z")" \
    -o /dev/null -w "    http:%{http_code}\n"
done

echo "✓ Release: https://github.com/$REPO/releases/tag/$TAG"