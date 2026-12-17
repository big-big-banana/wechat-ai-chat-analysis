#import <Foundation/Foundation.h>
#import <WebKit/WebKit.h>

// 本地工作台桥接：校验来源、参数和方法白名单，响应按请求标识返回。
@interface JGPTJSBridge : NSObject

// scriptMessageHandler 注册名（WKContentController 用这个 name 识别消息源）
extern NSString * const JGPTJSBridgeHandlerName;

// bridge 版本（diag 返回）
extern NSString * const JGPTJSBridgeVersion;

- (instancetype)initWithWebView:(WKWebView *)webView;

// 注册到 webView 的 contentController（宿主 VC 调用一次）
- (void)install;
// 从 webView 移除（宿主 VC 销毁时调用）
- (void)remove;

// WKScriptMessageHandler 入口（由 WebKit 调；也暴露给测试直调）
// 注意：本实现里 JGPTJSBridge 不遵循 WKScriptMessageHandler 协议声明
// （避免 .h 依赖 WebKit 的协议导入顺序问题），宿主用 wrapper 类转发。
// 实际注册：wrapper 的 scriptMessageHandler: 里调 [self onScriptMessage:]。
- (void)onScriptMessage:(id)message;   // message: WKScriptMessage（body 为 JSON 字符串）或测试替身

// 测试/宿主可注入：evaluateJavaScript 的执行体（默认走 webView）
@property (nonatomic, copy) void (^evaluateBlock)(NSString *js);
@property (nonatomic, copy) void (^readyHandler)(void);
@property (nonatomic, copy) void (^requestHandler)(NSString *requestId, NSString *method, NSDictionary *params);
@property (nonatomic, copy) void (^cancelHandler)(NSString *requestId);
- (void)sendResponseForRequestID:(NSString *)requestID success:(BOOL)success data:(NSDictionary *)data error:(NSDictionary *)error;

// 原生 → H5 事件推送（host 层用，如加载失败兜底）
- (void)pushEvent:(NSString *)eventType data:(NSDictionary *)data toWebView:(id)webView;

// 诊断 payload（只含非敏感字段；单测直接校验内容，不经 WebKit）
+ (NSDictionary *)diagPayload;

// 请求解析 + 校验（纯函数，Mac 可测）：
// 返回 (requestId, method, params, error)。error 非 nil 时其余字段无意义。
+ (BOOL)parseRequest:(id)rawBody requestId:(NSString **)ridOut method:(NSString **)methodOut params:(NSDictionary **)paramsOut error:(NSError **)errorOut;

// 方法白名单（当前阶段）
+ (NSArray<NSString *> *)supportedMethods;

// 纯函数来源校验，真实消息还必须来自 WKScriptMessage.frameInfo。
+ (BOOL)isAuthorizedMainFrame:(BOOL)isMainFrame
                     protocol:(NSString *)protocol
                         host:(NSString *)host
                         port:(NSInteger)port;

// loadHTMLString 的固定合成来源，不对应任何网络服务。
extern NSString * const JGPTJSBridgeTrustedScheme;
extern NSString * const JGPTJSBridgeTrustedHost;

// 错误码常量（H5.1 §7.3 子集）
extern NSString * const JGPTErrBadParam;
extern NSString * const JGPTErrTimeout;
extern NSString * const JGPTErrCancelled;
extern NSString * const JGPTErrInternal;

@end

// WKScriptMessageHandler 转发器：宿主注册的是它，内部转 JGPTJSBridge.onScriptMessage:
@interface JGPTJSBridgeHandler : NSObject <WKScriptMessageHandler>
- (instancetype)initWithBridge:(JGPTJSBridge *)bridge;
@end
