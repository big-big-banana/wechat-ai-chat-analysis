#!/usr/bin/env bash
set -euo pipefail
# 一键升级版本号，保持 control / JGPTAboutVC.m / JGPTSettingsVC.m / JGPTWeChat.m 四处一致。
# 用法：
#   ./bump-version.sh            # patch+1（2.8.0 -> 2.8.1），默认
#   ./bump-version.sh minor      # minor+1（2.8.0 -> 2.9.0）
#   ./bump-version.sh major      # major+1（2.8.0 -> 3.0.0）
# 改完记得 make clean && make package 重新打包。

cd "$(dirname "$0")"

BUMP="${1:-patch}"

# 从 control 里读当前版本
CUR=$(grep -E '^Version:' control | head -1 | awk '{print $2}')
if [[ -z "$CUR" || ! "$CUR" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "read_version_failed cur=$CUR" >&2
  exit 1
fi

IFS=. read -r MAJ MIN PATCH <<<"$CUR"
case "$BUMP" in
  patch) PATCH=$((PATCH + 1)) ;;
  minor) MIN=$((MIN + 1)); PATCH=0 ;;
  major) MAJ=$((MAJ + 1)); MIN=0; PATCH=0 ;;
  *) echo "usage: $0 [patch|minor|major]" >&2; exit 1 ;;
esac
NEW="$MAJ.$MIN.$PATCH"

# 1) control
sed -i.bak "s/^Version: [0-9.]*\$/Version: $NEW/" control && rm -f control.bak

# 2) JGPTAboutVC.m：版本号藏在 kAboutVersion 常量里，要整行匹配，不能用普通全量替换
sed -i.bak "s/static NSString \* const kAboutVersion = @\"[0-9.]*\";/static NSString * const kAboutVersion = @\"$NEW\";/" Sources/JGPTAboutVC.m && rm -f Sources/JGPTAboutVC.m.bak

# 3) JGPTSettingsVC.m：文案里直接写着「版本 X.Y.Z」
sed -i.bak "s/版本 $CUR/版本 $NEW/" Sources/JGPTSettingsVC.m && rm -f Sources/JGPTSettingsVC.m.bak

# 4) JGPTWeChat.m：注册插件时传的版本号字面量
sed -i.bak "s/@\"$CUR\"/@\"$NEW\"/g" Sources/JGPTWeChat.m && rm -f Sources/JGPTWeChat.m.bak

# 一致性校验：四处必须都等于 NEW，否则立刻报错退出（不留半套状态）
if grep -qE "^Version: $NEW\$" control \
   && grep -q "kAboutVersion = @\"$NEW\"" Sources/JGPTAboutVC.m \
   && grep -q "版本 $NEW" Sources/JGPTSettingsVC.m \
   && grep -q "@\"$NEW\"" Sources/JGPTWeChat.m; then
  echo "bumped $CUR -> $NEW (control + 3 source files, all verified consistent)"
else
  echo "error: version bump left the 4 spots inconsistent, check control / JGPTAboutVC.m / JGPTSettingsVC.m / JGPTWeChat.m manually" >&2
  exit 1
fi

echo "next: make clean && make package"
