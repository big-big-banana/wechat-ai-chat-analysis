#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
fixture=$(mktemp -d "${TMPDIR:-/tmp}/jgpt-stage4.XXXXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
mkdir "$fixture/data"
sed 's/#import "JGPTCommon.h"/#import <JGPTCommon.h>/' Sources/JGPTMemoryStore.m > "$fixture/JGPTMemoryStore.m"
xcrun clang -fobjc-arc -framework Foundation -Itests/shim -ISources -ISources/web "$fixture/JGPTMemoryStore.m" Sources/JGPTMemoryResolver.m Sources/JGPTModels.m Sources/web/JGPTAssistantStore.m tests/JGPTMemoryStage4Tests.m -o "$fixture/tests"
"$fixture/tests" "$fixture/data"
