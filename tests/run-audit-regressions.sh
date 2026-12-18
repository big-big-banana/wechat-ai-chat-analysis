#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d "${TMPDIR:-/tmp}/jgpt-audit.XXXXXXXX")
trap 'rm -rf -- "$test_dir"' EXIT
# macOS 使用纯 Foundation 的 JGPTCommon 适配头；测试目录独立于真实插件数据。
for file in JGPTMemoryStore JGPTMemoryResolver; do
  sed 's/#import "JGPTCommon.h"/#import <JGPTCommon.h>/' "Sources/$file.m" > "$test_dir/$file.m"
done
xcrun clang -fobjc-arc -framework Foundation -Itests/shim -ISources -ISources/search -ISources/time -ISources/web \
  "$test_dir/JGPTMemoryStore.m" "$test_dir/JGPTMemoryResolver.m" Sources/JGPTModels.m Sources/JGPTContextBuilder.m \
  Sources/JGPTContextPackage.m Sources/search/JGPTSearchIndex.m Sources/search/JGPTQueryUnderstanding.m \
  Sources/time/JGPTTimeSemantics.m Sources/web/JGPTAssistantStore.m Sources/web/JGPTAssistantIntelligence.m Sources/web/JGPTWorkspaceStore.m tests/shim/JGPTConfig.m \
  tests/JGPTAuditRegressionTests.m -o "$test_dir/regressions"
"$test_dir/regressions" "$test_dir"

xcrun clang -fobjc-arc -framework Foundation -framework WebKit -ISources/web \
  Sources/web/JGPTJSBridge.m Sources/web/JGPTH5Bundle.m tests/JGPTJSBridgeTests.m -o "$test_dir/bridge"
"$test_dir/bridge"
