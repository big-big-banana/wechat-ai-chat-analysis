// 测试用 shim：提供 JGPTCommon.h 的宏，但不依赖 UIKit（Mac 本地编译）。
#ifndef JGPT_TEST_SHIM_COMMON
#define JGPT_TEST_SHIM_COMMON
#import <Foundation/Foundation.h>
#ifdef DEBUG
#define JGPTLog(fmt, ...) NSLog((@"[微信AI会话分析] " fmt), ##__VA_ARGS__)
#else
#define JGPTLog(fmt, ...) do {} while (0)
#endif
static inline NSString *JGPTString(id v) { return [v isKindOfClass:[NSString class]] ? v : nil; }
static inline NSNumber *JGPTNumber(id v) { return [v isKindOfClass:[NSNumber class]] ? v : nil; }
static inline BOOL JGPTBool(id v) { return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : NO; }
static inline double JGPTDouble(id v) { return [v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 0; }
#endif
