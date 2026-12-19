#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
fixture=$(mktemp -d "${TMPDIR:-/tmp}/jgpt-stage1.XXXXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
mkdir "$fixture/data"
for file in JGPTMemoryStore JGPTMemoryResolver; do
  sed 's/#import "JGPTCommon.h"/#import <JGPTCommon.h>/' "Sources/$file.m" > "$fixture/$file.m"
done
xcrun clang -fobjc-arc -framework Foundation -Itests/shim -ISources -ISources/web "$fixture/JGPTMemoryStore.m" "$fixture/JGPTMemoryResolver.m" Sources/JGPTModels.m Sources/web/JGPTAssistantStore.m tests/JGPTMemoryStage1Tests.m -o "$fixture/tests"
"$fixture/tests" "$fixture/data"
