// Mac 单测用 WebKit 符号替身（不进 tweak 包）：
// Mac SDK 的 WebKit 头文件有 WKScriptMessage 等类声明但无实现符号，
// 这里提供空 @implementation 让测试链接通过；类本体仍用 SDK 头文件。
#ifndef JGPT_WEBKIT_SHIM
#define JGPT_WEBKIT_SHIM
#import <WebKit/WebKit.h>
@interface WKScriptMessage ()
@end
#endif
