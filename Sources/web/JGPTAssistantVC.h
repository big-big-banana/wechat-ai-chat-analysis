#import <UIKit/UIKit.h>

// H5.2-B：AI 助手（H5）宿主页面。
// WKWebView + 受控 JSBridge 的最小可运行集成：
//  - 页面标题 / 运行状态 / 诊断请求按钮 / 结果区 / 错误区
//  - 只开放 diag 一个测试方法（方法白名单在 JGPTJSBridge 里维护）
//  - 页面销毁时清理 ScriptMessageHandler 与 webView 资源
@interface JGPTAssistantVC : UIViewController
@property (nonatomic, copy) NSString *entryChatID;
@end
