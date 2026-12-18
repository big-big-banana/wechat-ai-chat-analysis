#import "JGPTJSBridge.h"
#import "JGPTH5Bundle.h"
#import <objc/message.h>

NSString * const JGPTJSBridgeHandlerName = @"JGPT";
NSString * const JGPTJSBridgeVersion = @"1.1.0";
NSString * const JGPTJSBridgeTrustedScheme = @"https";
NSString * const JGPTJSBridgeTrustedHost = @"assistant.jgpt.invalid";
NSString * const JGPTErrBadParam = @"E_BAD_PARAM";
NSString * const JGPTErrTimeout = @"E_TIMEOUT";
NSString * const JGPTErrCancelled = @"E_CANCELLED";
NSString * const JGPTErrInternal = @"E_INTERNAL";

static NSUInteger const JGPTMaxMessageBytes = 16384;
static NSUInteger const JGPTMaxQueuedResponses = 32;
static NSUInteger const JGPTMaxSeenRequestIDs = 256;

@interface JGPTJSBridge ()
+ (void)fail:(NSError **)errorOut code:(NSString *)code message:(NSString *)message;
@property (nonatomic, weak) WKWebView *webView;
@property (nonatomic, strong) JGPTJSBridgeHandler *messageHandler;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *pendingResponses;
@property (nonatomic, strong) NSMutableOrderedSet<NSString *> *seenRequestIDs;
@property (nonatomic, strong) NSMutableSet<NSString *> *cancelledRequestIDs;
@property (nonatomic, assign) BOOL h5Ready;
@property (nonatomic, assign) BOOL installed;
@property (nonatomic, assign) BOOL destroyed;
@end

@implementation JGPTJSBridge

+ (NSArray<NSString *> *)supportedMethods {
    return [@[@"diag", @"history.setAuthorizedChats", @"chat.list", @"chat.get", @"chat.delete", @"chat.rename", @"chat.send", @"chat.regenerate", @"chat.permissions", @"chat.personalMemories", @"chat.memoryDelete"] arrayByAddingObjectsFromArray:@[@"workspace.catalog", @"workspace.home", @"workspace.thread", @"workspace.mark", @"workspace.detail", @"workspace.search", @"workspace.sync", @"workspace.events", @"workspace.extract", @"workspace.eventSave", @"workspace.eventDelete", @"workspace.eventMerge", @"workspace.eventUndo", @"workspace.memories", @"workspace.memorySave", @"workspace.memoryDelete", @"workspace.prepare", @"workspace.ask"]];
}

+ (NSDictionary *)diagPayload {
    return @{
        @"bridgeVersion": JGPTJSBridgeVersion,
        @"nativeLoaded": @YES,
        @"h5Version": [JGPTH5Bundle h5Version],
        @"h5ByteLength": @([JGPTH5Bundle h5ByteLength]),
        @"supportedMethods": [self supportedMethods],
    };
}

+ (BOOL)isAuthorizedMainFrame:(BOOL)isMainFrame protocol:(NSString *)protocol host:(NSString *)host port:(NSInteger)port {
    BOOL trustedPort = (port == 0 || port == -1 || port == 443);
    return isMainFrame
        && [protocol.lowercaseString isEqualToString:JGPTJSBridgeTrustedScheme]
        && [host.lowercaseString isEqualToString:JGPTJSBridgeTrustedHost]
        && trustedPort;
}

+ (BOOL)parseRequest:(id)rawBody requestId:(NSString **)ridOut method:(NSString **)methodOut params:(NSDictionary **)paramsOut error:(NSError **)errorOut {
    NSDictionary *dict = nil;
    NSData *bodyData = nil;
    if ([rawBody isKindOfClass:[NSDictionary class]]) {
        dict = rawBody;
        if (![NSJSONSerialization isValidJSONObject:dict]) {
            [self fail:errorOut code:JGPTErrBadParam message:@"请求结构不是合法 JSON"];
            return NO;
        }
        bodyData = [NSJSONSerialization dataWithJSONObject:dict options:0 error:NULL];
    } else if ([rawBody isKindOfClass:[NSString class]]) {
        bodyData = [(NSString *)rawBody dataUsingEncoding:NSUTF8StringEncoding];
        id parsed = bodyData.length ? [NSJSONSerialization JSONObjectWithData:bodyData options:0 error:NULL] : nil;
        if (![parsed isKindOfClass:[NSDictionary class]]) {
            [self fail:errorOut code:JGPTErrBadParam message:@"请求不是合法 JSON 对象"];
            return NO;
        }
        dict = parsed;
    } else {
        [self fail:errorOut code:JGPTErrBadParam message:@"请求 body 类型不支持"];
        return NO;
    }

    if (bodyData.length > JGPTMaxMessageBytes) {
        [self fail:errorOut code:JGPTErrBadParam message:@"请求内容超出长度限制"];
        return NO;
    }

    id rawRID = dict[@"requestId"];
    if (![rawRID isKindOfClass:[NSString class]] || ![rawRID length] || [rawRID length] > 128) {
        [self fail:errorOut code:JGPTErrBadParam message:@"requestId 缺失或长度无效"];
        return NO;
    }
    NSCharacterSet *invalidRIDCharacters = [[NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-"] invertedSet];
    if ([(NSString *)rawRID rangeOfCharacterFromSet:invalidRIDCharacters].location != NSNotFound) {
        [self fail:errorOut code:JGPTErrBadParam message:@"requestId 字符无效"];
        return NO;
    }
    if (ridOut) *ridOut = rawRID;

    id rawMethod = dict[@"method"];
    if (![rawMethod isKindOfClass:[NSString class]] || ![rawMethod length] || [rawMethod length] > 48) {
        [self fail:errorOut code:JGPTErrBadParam message:@"method 缺失或长度无效"];
        return NO;
    }
    NSCharacterSet *invalidMethodCharacters = [[NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_."] invertedSet];
    if ([(NSString *)rawMethod rangeOfCharacterFromSet:invalidMethodCharacters].location != NSNotFound) {
        [self fail:errorOut code:JGPTErrBadParam message:@"method 字符无效"];
        return NO;
    }
    if (methodOut) *methodOut = rawMethod;

    id rawParams = dict[@"params"];
    if (rawParams && ![rawParams isKindOfClass:[NSDictionary class]]) {
        [self fail:errorOut code:JGPTErrBadParam message:@"params 必须是对象"];
        return NO;
    }
    if ([(NSDictionary *)(rawParams ?: @{}) count] > 8) {
        [self fail:errorOut code:JGPTErrBadParam message:@"params 字段过多"];
        return NO;
    }
    if (paramsOut) *paramsOut = rawParams ?: @{};
    return YES;
}

+ (void)fail:(NSError **)errorOut code:(NSString *)code message:(NSString *)message {
    if (!errorOut) return;
    *errorOut = [NSError errorWithDomain:@"JGPTJSBridge" code:-1 userInfo:@{
        NSLocalizedDescriptionKey: message ?: @"请求参数错误",
        @"error": code ?: JGPTErrBadParam,
    }];
}

- (instancetype)initWithWebView:(WKWebView *)webView {
    if (self = [super init]) {
        _webView = webView;
        _pendingResponses = [NSMutableArray array];
        _seenRequestIDs = [NSMutableOrderedSet orderedSet];
        _cancelledRequestIDs = [NSMutableSet set];
        __weak JGPTJSBridge *weakSelf = self;
        _evaluateBlock = ^(NSString *javascript) {
            dispatch_async(dispatch_get_main_queue(), ^{
                JGPTJSBridge *strongSelf = weakSelf;
                WKWebView *target = strongSelf.webView;
                if (!strongSelf || strongSelf.destroyed || !target || !javascript.length) return;
                [target evaluateJavaScript:javascript completionHandler:^(id result, NSError *error) {
                    if (error) NSLog(@"[JGPTJSBridge] evaluateJavaScript failed: %@", error.localizedDescription);
                }];
            });
        };
    }
    return self;
}

- (void)install {
    if (!self.webView || self.installed || self.destroyed) return;
    self.h5Ready = NO;
    [self.pendingResponses removeAllObjects];
    [self.seenRequestIDs removeAllObjects];
    [self.cancelledRequestIDs removeAllObjects];
    JGPTJSBridgeHandler *handler = [[JGPTJSBridgeHandler alloc] initWithBridge:self];
    self.messageHandler = handler;
    [self.webView.configuration.userContentController addScriptMessageHandler:handler name:JGPTJSBridgeHandlerName];
    self.installed = YES;
}

- (void)remove {
    if (self.destroyed) return;
    self.destroyed = YES;
    self.h5Ready = NO;
    [self.pendingResponses removeAllObjects];
    [self.seenRequestIDs removeAllObjects];
    [self.cancelledRequestIDs removeAllObjects];
    self.readyHandler = nil;
    self.requestHandler = nil;
    self.cancelHandler = nil;
    WKWebView *webView = self.webView;
    if (self.installed && webView) {
        id controller = webView.configuration.userContentController;
        SEL selector = NSSelectorFromString(@"removeScriptMessageHandlerForName:");
        if ([controller respondsToSelector:selector]) {
            ((void (*)(id, SEL, NSString *))objc_msgSend)(controller, selector, JGPTJSBridgeHandlerName);
        }
    }
    self.installed = NO;
    self.messageHandler = nil;
    self.webView = nil;
}

- (BOOL)rememberRequestID:(NSString *)requestID {
    if (!requestID.length || [self.seenRequestIDs containsObject:requestID]) return NO;
    if (self.seenRequestIDs.count >= JGPTMaxSeenRequestIDs) {
        [self.cancelledRequestIDs removeObject:self.seenRequestIDs.firstObject];
        [self.seenRequestIDs removeObjectAtIndex:0];
    }
    [self.seenRequestIDs addObject:requestID];
    return YES;
}

- (void)onScriptMessage:(id)message {
    if (self.destroyed) return;
    id body = nil;
    if ([message isKindOfClass:[WKScriptMessage class]]) {
        WKScriptMessage *scriptMessage = (WKScriptMessage *)message;
        if (![scriptMessage.name isEqualToString:JGPTJSBridgeHandlerName]) {
            NSLog(@"[JGPTJSBridge] 拒绝未知 handler name");
            return;
        }
        WKFrameInfo *frame = scriptMessage.frameInfo;
        WKSecurityOrigin *origin = frame.securityOrigin;
        if (!frame || !origin || ![JGPTJSBridge isAuthorizedMainFrame:frame.isMainFrame
                                                              protocol:origin.protocol
                                                                  host:origin.host
                                                                  port:origin.port]) {
            NSLog(@"[JGPTJSBridge] E_UNAUTHORIZED_ORIGIN 拒绝 Bridge 消息 main=%d scheme=%@ host=%@ port=%ld",
                  frame.isMainFrame, origin.protocol ?: @"(nil)", origin.host ?: @"(nil)", (long)origin.port);
            return;
        }
        body = scriptMessage.body;
    } else if ([message isKindOfClass:[NSDictionary class]]) {
        body = message[@"body"];
    } else if ([message isKindOfClass:[NSString class]]) {
        body = message;
    }

    NSString *requestID = nil;
    NSString *method = nil;
    NSDictionary *params = nil;
    NSError *error = nil;
    if (![JGPTJSBridge parseRequest:body requestId:&requestID method:&method params:&params error:&error]) {
        if (requestID.length && ![self rememberRequestID:requestID]) return;
        [self replyError:JGPTErrBadParam message:error.localizedDescription requestID:requestID ?: @""];
        NSLog(@"[JGPTJSBridge] E_BAD_PARAM 拒绝无效请求：%@", error.localizedDescription ?: @"未知错误");
        return;
    }

    if ([method isEqualToString:@"h5_ready"]) {
        if (params.count) {
            [self replyError:JGPTErrBadParam message:@"h5_ready 不接受参数" requestID:requestID];
            return;
        }
        if (self.h5Ready) return;
        self.h5Ready = YES;
        NSLog(@"[JGPTJSBridge] H5 ready，待补发响应 %lu 条", (unsigned long)self.pendingResponses.count);
        if (self.readyHandler) self.readyHandler();
        NSArray<NSDictionary *> *queued = [self.pendingResponses copy];
        [self.pendingResponses removeAllObjects];
        for (NSDictionary *event in queued) {
            NSString *queuedRID = event[@"requestId"];
            if (queuedRID.length && [self.cancelledRequestIDs containsObject:queuedRID]) continue;
            [self deliverEvent:event];
        }
        return;
    }

    if ([method isEqualToString:@"cancel"]) {
        if (params.count) return;
        if (self.cancelHandler) self.cancelHandler(requestID);
        if ([self.seenRequestIDs containsObject:requestID]) [self.cancelledRequestIDs addObject:requestID];
        NSIndexSet *matches = [self.pendingResponses indexesOfObjectsPassingTest:^BOOL(NSDictionary *event, NSUInteger idx, BOOL *stop) {
            return [event[@"requestId"] isEqualToString:requestID];
        }];
        [self.pendingResponses removeObjectsAtIndexes:matches];
        NSLog(@"[JGPTJSBridge] 请求已取消；排队响应已清理");
        return;
    }

    if (![self rememberRequestID:requestID]) {
        NSLog(@"[JGPTJSBridge] 忽略重复 requestId");
        return;
    }

    if (![[JGPTJSBridge supportedMethods] containsObject:method]) {
        [self replyError:JGPTErrBadParam message:@"不支持的原生方法" requestID:requestID];
        return;
    }
    if ([self.cancelledRequestIDs containsObject:requestID]) return;
    if ([method isEqualToString:@"diag"]) {
        if (params.count) { [self replyError:JGPTErrBadParam message:@"diag 不接受参数" requestID:requestID]; return; }
        [self sendResponseForRequestID:requestID success:YES data:[JGPTJSBridge diagPayload] error:nil];
        return;
    }
    if (self.requestHandler) self.requestHandler(requestID, method, params);
    else [self replyError:JGPTErrInternal message:@"助手服务暂不可用" requestID:requestID];
}

- (void)sendResponseForRequestID:(NSString *)requestID success:(BOOL)success data:(NSDictionary *)data error:(NSDictionary *)error {
    NSMutableDictionary *event = [@{
        @"type": @"response",
        @"requestId": requestID ?: @"",
        @"ok": @(success),
    } mutableCopy];
    if (success) event[@"data"] = data ?: @{};
    else event[@"error"] = error ?: @{@"code": JGPTErrInternal, @"message": @"原生处理失败"};
    [self enqueueOrDeliverEvent:event];
}

- (void)replyError:(NSString *)code message:(NSString *)message requestID:(NSString *)requestID {
    [self sendResponseForRequestID:requestID success:NO data:nil error:@{
        @"code": code ?: JGPTErrBadParam,
        @"message": message ?: @"请求参数错误",
    }];
}

- (void)enqueueOrDeliverEvent:(NSDictionary *)event {
    if (self.destroyed) return;
    NSString *requestID = [event[@"requestId"] isKindOfClass:[NSString class]] ? event[@"requestId"] : @"";
    if (requestID.length && [self.cancelledRequestIDs containsObject:requestID]) return;
    if (!self.h5Ready) {
        if (self.pendingResponses.count >= JGPTMaxQueuedResponses) {
            NSLog(@"[JGPTJSBridge] E_QUEUE_FULL 丢弃超出上限的响应");
            return;
        }
        [self.pendingResponses addObject:[event copy]];
        return;
    }
    [self deliverEvent:event];
}

- (void)deliverEvent:(NSDictionary *)event {
    if (self.destroyed || !self.h5Ready || !self.evaluateBlock) return;
    NSString *requestID = [event[@"requestId"] isKindOfClass:[NSString class]] ? event[@"requestId"] : @"";
    if (requestID.length && [self.cancelledRequestIDs containsObject:requestID]) return;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:event options:0 error:NULL];
    if (!jsonData.length) return;
    NSString *json = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
    NSString *javascript = [NSString stringWithFormat:
        @"(function(){if(typeof window.sendMessage==='function'){window.sendMessage(%@);}})();", json];
    self.evaluateBlock(javascript);
}

- (void)pushEvent:(NSString *)eventType data:(NSDictionary *)data toWebView:(id)webView {
    if (!eventType.length) return;
    [self enqueueOrDeliverEvent:@{@"type": eventType, @"data": data ?: @{}}];
}

@end

@interface JGPTJSBridgeHandler ()
@property (nonatomic, weak) JGPTJSBridge *bridge;
@end

@implementation JGPTJSBridgeHandler

- (instancetype)initWithBridge:(JGPTJSBridge *)bridge {
    if (self = [super init]) _bridge = bridge;
    return self;
}

- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message {
    if (![message.name isEqualToString:JGPTJSBridgeHandlerName]) {
        NSLog(@"[JGPTJSBridge] 拒绝未知 handler name");
        return;
    }
    [self.bridge onScriptMessage:message];
}

@end
