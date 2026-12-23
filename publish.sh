#!/usr/bin/env bash
# Alone_panel 一键发布到 GitHub
# 用法：
#   GH_USER=你的用户名 GH_TOKEN=ghp_xxx ./publish.sh
#   或 ./publish.sh 你的用户名 ghp_xxx
# token 只在本次运行内存中使用，不写入任何文件 / 不进入 git 历史
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_NAME="${REPO_NAME:-Alone_panel}"
REPO_DESC="系统调度面板 · KernelSU 模块：游戏自动锁120帧 / 温控优先限频 / 日用·均衡·省电三档 / 常用应用智能保活 / 可视化 WebUI"

GH_USER="${1:-${GH_USER:-}}"
GH_TOKEN="${2:-${GH_TOKEN:-}}"
[ -n "$GH_USER" ] && [ -n "$GH_TOKEN" ] || { echo "用法: GH_USER=xxx GH_TOKEN=xxx ./publish.sh  或  ./publish.sh <用户名> <token>"; exit 2; }

API="https://api.github.com"
AUTH=(-H "Authorization: Bearer ${GH_TOKEN}" -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28")

echo "==> 验证凭据"
LOGIN=$(curl -fsS "${AUTH[@]}" "$API/user" | sed -n 's/.*"login": *"\([^"]*\)".*/\1/p' | head -1)
[ -n "$LOGIN" ] || { echo "✗ token 无效或无权限"; exit 1; }
echo "    认证身份: $LOGIN"
if [ "$LOGIN" != "$GH_USER" ]; then
  echo "    ! token 属于 [$LOGIN]，与传入用户名 [$GH_USER] 不一致，仍按 [$LOGIN] 推送"
  GH_USER="$LOGIN"
fi

echo "==> 检查/创建仓库 $GH_USER/$REPO_NAME"
CODE=$(curl -s -o /tmp/_gh_repo.json -w '%{http_code}' "${AUTH[@]}" "$API/repos/$GH_USER/$REPO_NAME")
if [ "$CODE" = "200" ]; then
  echo "    仓库已存在"
elif [ "$CODE" = "404" ]; then
  curl -fsS -X POST "${AUTH[@]}" -d "{\"name\":\"$REPO_NAME\",\"description\":\"$REPO_DESC\",\"private\":false,\"has_issues\":true,\"has_wiki\":false,\"auto_init\":false}" "$API/user/repos" >/dev/null
  echo "    已创建公开仓库"
else
  echo "✗ 创建仓库失败 HTTP $CODE"; cat /tmp/_gh_repo.json; exit 1
fi

cd "$REPO_DIR"

echo "==> 配置 git 身份与远程"
git config user.name "酷安ID陈神"
git config user.email "${GH_USER}@users.noreply.github.com"
git remote remove origin 2>/dev/null || true
git remote add origin "https://github.com/$GH_USER/$REPO_NAME.git"

echo "==> 提交本地变更（若有）"
if [ -n "$(git status --porcelain)" ]; then
  git add -A
  git commit -m "chore: sync before publish"
fi

echo "==> 推送 main 与标签"
git push -u origin main --quiet
git push --tags --quiet
echo "    已推送"

echo "==> 创建 Release 并上传模块包"
TAG=$(git describe --tags --abbrev=0 2>/dev/null || echo v1.3.1)
RID=$(curl -fsS "${AUTH[@]}" -X POST -d "{\"tag_name\":\"$TAG\",\"name\":\"$TAG\",\"body\":\"系统调度面板 Alone_panel $TAG\\n\\nKernelSU 模块：游戏自动锁120帧 / 温控优先限频 / 日用·均衡·省电三档 / 常用应用智能保活 / 可视化 WebUI。\\n\\n下载 zip 后在 KernelSU 管理器 → 模块 → 安装 → 重启。刷前备份，风险自负。\"}" "$API/repos/$GH_USER/$REPO_NAME/releases" | sed -n 's/.*"id": *\([0-9]*\).*/\1/p' | head -1)
if [ -n "$RID" ]; then
  for z in release/*.zip; do
    [ -f "$z" ] || continue
    curl -fsS "${AUTH[@]}" -X POST -H "Content-Type: application/octet-stream" --data-binary "@$z" \
      "$API/repos/$GH_USER/$REPO_NAME/releases/$RID/assets?name=$(basename "$z")" >/dev/null
    echo "    上传: $(basename "$z")"
  done
  curl -fsS -X PATCH "${AUTH[@]}" -d '{"draft":false,"prerelease":false}' "$API/repos/$GH_USER/$REPO_NAME/releases/$RID" >/dev/null
  echo "    Release: https://github.com/$GH_USER/$REPO_NAME/releases/tag/$TAG"
else
  echo "    ! Release 创建失败，可手动在 Releases 页面创建"
fi

echo
echo "✓ 发布完成"
echo "  仓库:   https://github.com/$GH_USER/$REPO_NAME"
echo "  Releases: https://github.com/$GH_USER/$REPO_NAME/releases"
