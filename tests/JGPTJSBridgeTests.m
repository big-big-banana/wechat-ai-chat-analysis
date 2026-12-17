// H5.2-B tests: request validation, origin policy, ordered response queue, cancel and teardown.
// Run from the project root; the WebKit shim is test-only and is not linked into the tweak.
#import <Foundation/Foundation.h>
#import "JGPTJSBridge.h"
#import "JGPTH5Bundle.h"

static int gPassed = 0;
static int gFailed = 0;

static void check(BOOL condition, NSString *name, NSString *detail) {
    if (condition) {
        gPassed++;
        NSLog(@"PASS %@", name);
    } else {
        gFailed++;
        NSLog(@"FAIL %@: %@", name, detail ?: @"");
    }
}

@interface JGPTTestEvaluator : NSObject
@property (nonatomic, strong) NSMutableArray<NSString *> *javascriptCalls;
@end

@implementation JGPTTestEvaluator
- (instancetype)init {
    if (self = [super init]) _javascriptCalls = [NSMutableArray array];
    return self;
}
@end

static NSDictionary *message(NSString *requestID, NSString *method, NSDictionary *params) {
    NSMutableDictionary *body = [NSMutableDictionary dictionary];
    if (requestID) body[@"requestId"] = requestID;
    if (method) body[@"method"] = method;
    if (params) body[@"params"] = params;
    return @{@"body": body};
}

static NSDictionary *eventFromJavaScript(NSString *javascript) {
    if (!javascript.length) return @{};
    NSString *marker = @"window.sendMessage(";
    NSRange start = [javascript rangeOfString:marker];
    if (start.location == NSNotFound) return @{};
    NSString *tail = [javascript substringFromIndex:NSMaxRange(start)];
    NSRange end = [tail rangeOfString:@");"];
    if (end.location == NSNotFound) return @{};
    NSData *data = [[tail substringToIndex:end.location] dataUsingEncoding:NSUTF8StringEncoding];
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    return [parsed isKindOfClass:[NSDictionary class]] ? parsed : @{};
}

static JGPTJSBridge *bridgeWithEvaluator(JGPTTestEvaluator **evaluatorOut) {
    JGPTJSBridge *bridge = [[JGPTJSBridge alloc] initWithWebView:nil];
    JGPTTestEvaluator *evaluator = [JGPTTestEvaluator new];
    bridge.evaluateBlock = ^(NSString *javascript) { [evaluator.javascriptCalls addObject:javascript]; };
    if (evaluatorOut) *evaluatorOut = evaluator;
    return bridge;
}

static void makeReady(JGPTJSBridge *bridge) {
    [bridge onScriptMessage:message(@"ready-1", @"h5_ready", @{})];
}

int main(void) {
    @autoreleasepool {
        JGPTTestEvaluator *queuedEvaluator = nil;
        JGPTJSBridge *queuedBridge = bridgeWithEvaluator(&queuedEvaluator);
        __block NSUInteger readyCalls = 0;
        queuedBridge.readyHandler = ^{ readyCalls++; };

        [queuedBridge onScriptMessage:message(@"queue-a", @"diag", @{})];
        [queuedBridge onScriptMessage:message(@"queue-b", @"diag", @{})];
        [queuedBridge onScriptMessage:message(@"queue-b", @"diag", @{})];
        check(queuedEvaluator.javascriptCalls.count == 0, @"responses wait until H5 ready", @"");
        [queuedBridge onScriptMessage:message(@"queue-a", @"cancel", @{})];
        makeReady(queuedBridge);
        check(readyCalls == 1, @"H5 ready callback fires once", [NSString stringWithFormat:@"%lu", (unsigned long)readyCalls]);
        check(queuedEvaluator.javascriptCalls.count == 1, @"cancel removes queued response and duplicate request is ignored", [NSString stringWithFormat:@"%lu", (unsigned long)queuedEvaluator.javascriptCalls.count]);
        NSDictionary *queuedEvent = eventFromJavaScript(queuedEvaluator.javascriptCalls.firstObject);
        check([queuedEvent[@"requestId"] isEqualToString:@"queue-b"], @"queued response preserves requestId", [queuedEvent description]);

        NSUInteger before = queuedEvaluator.javascriptCalls.count;
        [queuedBridge onScriptMessage:message(@"queue-b", @"diag", @{})];
        check(queuedEvaluator.javascriptCalls.count == before, @"duplicate completed request is not delivered twice", @"");

        [queuedBridge onScriptMessage:message(@"valid-diag", @"diag", @{})];
        NSDictionary *diagEvent = eventFromJavaScript(queuedEvaluator.javascriptCalls.lastObject);
        NSDictionary *diagData = diagEvent[@"data"];
        check([diagEvent[@"type"] isEqualToString:@"response"]
              && [diagEvent[@"requestId"] isEqualToString:@"valid-diag"]
              && [diagEvent[@"ok"] boolValue], @"diag response is associated with the original request", [diagEvent description]);
        check([diagData[@"nativeLoaded"] boolValue]
              && [diagData[@"supportedMethods"] containsObject:@"diag"]
              && [diagData[@"h5ByteLength"] unsignedIntegerValue] > 0,
              @"diag returns only the expected non-sensitive fields", [diagData description]);
        check(![[diagData description] containsString:@"apiKey"], @"diag does not disclose API key fields", [diagData description]);
        before = queuedEvaluator.javascriptCalls.count;
        [queuedBridge onScriptMessage:message(@"valid-diag", @"diag", @{})];
        check(queuedEvaluator.javascriptCalls.count == before, @"duplicate requestId does not rerun or resend diag", @"");

        [queuedBridge onScriptMessage:message(@"bad-method", @"dropTable", @{})];
        NSDictionary *methodError = eventFromJavaScript(queuedEvaluator.javascriptCalls.lastObject);
        check(![methodError[@"ok"] boolValue]
              && [methodError[@"error"][@"code"] isEqualToString:JGPTErrBadParam],
              @"unsupported method is rejected", [methodError description]);

        [queuedBridge onScriptMessage:message(@"bad-params", @"diag", @{@"query": @"x"})];
        NSDictionary *paramsError = eventFromJavaScript(queuedEvaluator.javascriptCalls.lastObject);
        check(![paramsError[@"ok"] boolValue]
              && [paramsError[@"requestId"] isEqualToString:@"bad-params"],
              @"diag rejects unexpected parameters", [paramsError description]);

        [queuedBridge onScriptMessage:message(nil, @"diag", @{})];
        NSDictionary *missingIDError = eventFromJavaScript(queuedEvaluator.javascriptCalls.lastObject);
        check(![missingIDError[@"ok"] boolValue]
              && [missingIDError[@"error"][@"code"] isEqualToString:JGPTErrBadParam],
              @"missing requestId returns a protocol error", [missingIDError description]);

        NSString *badBody = @"{\"requestId\":\"bad-shape\",\"method\":\"diag\",\"params\":[]}";
        NSError *parseError = nil;
        NSString *rid = nil;
        NSString *method = nil;
        NSDictionary *params = nil;
        BOOL parsed = [JGPTJSBridge parseRequest:badBody requestId:&rid method:&method params:&params error:&parseError];
        check(!parsed && [rid isEqualToString:@"bad-shape"], @"non-object params are rejected", parseError.localizedDescription);

        NSString *longRID = [@"x" stringByPaddingToLength:129 withString:@"x" startingAtIndex:0];
        parsed = [JGPTJSBridge parseRequest:message(longRID, @"diag", @{})[@"body"] requestId:&rid method:&method params:&params error:&parseError];
        check(!parsed, @"overlong requestId is rejected", parseError.localizedDescription);

        check([JGPTJSBridge isAuthorizedMainFrame:YES protocol:@"https" host:JGPTJSBridgeTrustedHost port:443],
              @"trusted synthetic HTTPS origin is accepted", @"");
        check(![JGPTJSBridge isAuthorizedMainFrame:NO protocol:@"https" host:JGPTJSBridgeTrustedHost port:443],
              @"subframe origin is rejected", @"");
        check(![JGPTJSBridge isAuthorizedMainFrame:YES protocol:@"https" host:@"evil.example" port:443],
              @"untrusted host is rejected", @"");
        check(![JGPTJSBridge isAuthorizedMainFrame:YES protocol:@"http" host:JGPTJSBridgeTrustedHost port:80],
              @"untrusted scheme is rejected", @"");
        check(![JGPTJSBridge isAuthorizedMainFrame:YES protocol:@"https" host:JGPTJSBridgeTrustedHost port:8443],
              @"untrusted port is rejected", @"");

        JGPTTestEvaluator *orderedEvaluator = nil;
        JGPTJSBridge *orderedBridge = bridgeWithEvaluator(&orderedEvaluator);
        [orderedBridge onScriptMessage:message(@"ordered-1", @"diag", @{})];
        [orderedBridge onScriptMessage:message(@"ordered-2", @"diag", @{})];
        makeReady(orderedBridge);
        NSDictionary *firstOrdered = eventFromJavaScript(orderedEvaluator.javascriptCalls[0]);
        NSDictionary *secondOrdered = eventFromJavaScript(orderedEvaluator.javascriptCalls[1]);
        check(orderedEvaluator.javascriptCalls.count == 2
              && [firstOrdered[@"requestId"] isEqualToString:@"ordered-1"]
              && [secondOrdered[@"requestId"] isEqualToString:@"ordered-2"],
              @"queued responses flush in arrival order", [NSString stringWithFormat:@"%@ / %@", firstOrdered, secondOrdered]);

        JGPTTestEvaluator *limitEvaluator = nil;
        JGPTJSBridge *limitBridge = bridgeWithEvaluator(&limitEvaluator);
        for (NSUInteger i = 0; i < 40; i++) {
            [limitBridge onScriptMessage:message([NSString stringWithFormat:@"cap-%lu", (unsigned long)i], @"diag", @{})];
        }
        makeReady(limitBridge);
        check(limitEvaluator.javascriptCalls.count == 32, @"native pending-response queue is capped at 32", [NSString stringWithFormat:@"%lu", (unsigned long)limitEvaluator.javascriptCalls.count]);

        JGPTTestEvaluator *destroyEvaluator = nil;
        JGPTJSBridge *destroyBridge = bridgeWithEvaluator(&destroyEvaluator);
        [destroyBridge onScriptMessage:message(@"destroy-rid", @"diag", @{})];
        [destroyBridge remove];
        makeReady(destroyBridge);
        check(destroyEvaluator.javascriptCalls.count == 0, @"destroy clears queued responses and ignores later callbacks", @"");

        NSString *html = [JGPTH5Bundle htmlContent];
        NSString *script = [JGPTH5Bundle userScriptSource];
        check([html containsString:@"<body>"] && ![html containsString:@"<script"] && ![html containsString:@"<style"],
              @"embedded HTML is a plain skeleton", html);
        check([script containsString:@"document.createElement"]
              && [script containsString:@"textContent"]
              && [script containsString:@"window.sendMessage"]
              && [script containsString:@"h5_ready"],
              @"UserScript builds DOM and registers responses", @"");
        check(![script containsString:@"document.write"] && [script containsString:@"n.innerHTML = icons[key]"],
              @"SVG markup is bound to the local icon table", @"");
        check([script containsString:@"send(\"cancel\""], @"H5 timeout sends cancel to native", @"");
        NSArray *allowed = [JGPTJSBridge supportedMethods];
        check([allowed containsObject:@"workspace.prepare"] && [allowed containsObject:@"workspace.ask"]
              && [allowed containsObject:@"workspace.detail"] && [allowed containsObject:@"history.setAuthorizedChats"]
              && ![allowed containsObject:@"chat.send"] && ![allowed containsObject:@"todo.extractCandidates"],
              @"workspace methods are allowlisted; legacy upload methods are closed", @"");
        parsed = [JGPTJSBridge parseRequest:message(@"ws-rid", @"workspace.eventSave", @{@"fields": @{}})[@"body"]
                                requestId:&rid method:&method params:&params error:&parseError];
        check(parsed && [method isEqualToString:@"workspace.eventSave"], @"dotted methods pass strict request parsing", parseError.localizedDescription);
        JGPTTestEvaluator *longSession = nil;
        JGPTJSBridge *longBridge = bridgeWithEvaluator(&longSession);
        makeReady(longBridge);
        for (NSUInteger i = 0; i < 300; i++)
            [longBridge onScriptMessage:message([NSString stringWithFormat:@"long-%lu", (unsigned long)i], @"diag", @{})];
        [longBridge onScriptMessage:message(@"long-299", @"diag", @{})];
        check(longSession.javascriptCalls.count == 300 && [eventFromJavaScript(longSession.javascriptCalls.lastObject)[@"ok"] boolValue],
              @"active bridge survives more than 256 requests and still deduplicates recent IDs", @"");

        NSLog(@"\n===== JGPTJSBridge tests: PASS %d / FAIL %d =====", gPassed, gFailed);
        return gFailed ? 1 : 0;
    }
}
