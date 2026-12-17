#import <Foundation/Foundation.h>

// H5.2-B：HTML、UserScript 与样式都编译进 tweak，不依赖磁盘资源或网络服务。
@interface JGPTH5Bundle : NSObject

// 只有基本文档骨架；页面由 UserScript 通过 DOM API 构建。
+ (NSString *)htmlContent;
// DOM 构建与 Bridge 客户端脚本，注入时机由宿主指定。
+ (NSString *)userScriptSource;
// 资源版本戳（诊断用，H5 页面加载后回传原生校验）
+ (NSString *)h5Version;
// 资源大小（bytes，诊断用）
+ (NSUInteger)h5ByteLength;
@end
