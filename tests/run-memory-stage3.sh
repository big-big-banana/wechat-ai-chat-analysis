#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
fixture=$(mktemp -d "${TMPDIR:-/tmp}/jgpt-stage3.XXXXXXXX")
trap 'rm -rf -- "$fixture"' EXIT
mkdir "$fixture/data"
sed 's/#import "JGPTCommon.h"/#import <JGPTCommon.h>/' Sources/JGPTMemoryStore.m > "$fixture/JGPTMemoryStore.m"
xcrun clang -fobjc-arc -framework Foundation -Itests/shim -ISources -ISources/search -ISources/time -ISources/web "$fixture/JGPTMemoryStore.m" Sources/JGPTMemoryResolver.m Sources/JGPTModels.m Sources/search/JGPTSearchIndex.m Sources/time/JGPTTimeSemantics.m Sources/web/JGPTAssistantStore.m tests/JGPTMemoryStage3Tests.m -o "$fixture/tests"
"$fixture/tests" "$fixture/data"
