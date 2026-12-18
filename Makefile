export THEOS ?= $(HOME)/theos
export TARGET = iphone:clang:14.5:14.0
export ARCHS = arm64
export DEBUG = 0
export FINALPACKAGE = 1

# 默认装到 /Library/MobileSubstrate（rootful）。
# Dopamine / palera1n rootless 越狱：make package ROOTLESS=1
ROOTLESS ?= 0
ifeq ($(ROOTLESS),1)
export THEOS_PACKAGE_SCHEME = rootless
endif

INSTALL_TARGET_PROCESSES = WeChat

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = WeChatAIAnalysis

WeChatAIAnalysis_FILES = \
	Sources/JGPTCommon.m \
	Sources/JGPTConfig.m \
	Sources/JGPTModels.m \
	Sources/JGPTPrompts.m \
	Sources/JGPTContextPackage.m \
	Sources/JGPTContextBuilder.m \
	Sources/JGPTMemoryExtractor.m \
	Sources/JGPTMemoryResolver.m \
	Sources/JGPTClient.m \
	Sources/JGPTStream.m \
	Sources/JGPTMemoryStore.m \
	Sources/JGPTWeChat.m \
	Sources/JGPTEngine.m \
	Sources/JGPTImageArchive.m \
	Sources/JGPTMemoryAnnotator.m \
	Sources/JGPTAssistantPanel.m \
	Sources/JGPTChatCard.m \
	Sources/JGPTInlineCard.m \
	Sources/JGPTMessageMenu.m \
	Sources/JGPTSettingsVC.m \
	Sources/JGPTAboutVC.m \
	Sources/JGPTMediaLog.m \
	Sources/JGPTMediaLogVC.m \
	Sources/JGPTMemoryVC.m \
	Sources/JGPTEntry.m \
	Sources/JGPTProbe.m \
	Sources/history/JGPTHistoryExporter.m \
	Sources/history/JGPTImporter.m \
	Sources/history/JGPTImportVC.m \
	Sources/history/JGPTMemoryBackfill.m \
	Sources/history/JGPTBackfillProgressVC.m \
	Sources/time/JGPTTimeSemantics.m \
	Sources/search/JGPTQueryUnderstanding.m \
	Sources/search/JGPTSearchIndex.m \
	Sources/web/JGPTAssistantVC.m \
	Sources/web/JGPTAssistantService.m \
	Sources/web/JGPTAssistantIntelligence.m \
	Sources/web/JGPTAssistantOrganizer.m \
	Sources/web/JGPTWorkspaceService.m \
	Sources/web/JGPTWorkspaceStore.m \
	Sources/web/JGPTAssistantStore.m \
	Sources/web/JGPTTodoStore.m \
	Sources/web/JGPTJSBridge.m \
	Sources/web/JGPTH5Bundle.m

WeChatAIAnalysis_FRAMEWORKS = UIKit Foundation CoreGraphics QuartzCore Photos AVFoundation WebKit
WeChatAIAnalysis_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -ISources -ISources/history -ISources/time -ISources/search -ISources/web -DJGPT_BUILD_MODEL_QUERY
WeChatAIAnalysis_LDFLAGS = -undefined dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	install.exec "killall -9 WeChat || true"
