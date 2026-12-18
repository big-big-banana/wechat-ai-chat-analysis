#import "JGPTAssistantVC.h"
#import "JGPTCommon.h"
#import "JGPTH5Bundle.h"
#import "JGPTJSBridge.h"
#import "JGPTAssistantService.h"
#import <WebKit/WebKit.h>

@interface JGPTAssistantVC () <WKNavigationDelegate, WKUIDelegate>
@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, strong) JGPTJSBridge *bridge;
@property (nonatomic, strong) JGPTAssistantService *assistantService;
@property (nonatomic, strong) UILabel *nativeStatusLabel;
@property (nonatomic, strong) NSLayoutConstraint *loadingTop;
@property (nonatomic, strong) NSLayoutConstraint *readyTop;
@property (nonatomic, assign) BOOL loadingInitialDocument;
@property (nonatomic, assign) BOOL h5ReadyReported;
@end

@implementation JGPTAssistantVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"AI 助手";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    [self buildWebView];
}

- (void)buildWebView {
    UILabel *status = [[UILabel alloc] init];
    status.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    status.textColor = UIColor.secondaryLabelColor;
    status.text = @"正在加载本地 H5…";
    status.numberOfLines = 2;
    status.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:status];
    self.nativeStatusLabel = status;

    WKUserContentController *contentController = [WKUserContentController new];
    WKUserScript *userScript = [[WKUserScript alloc] initWithSource:[JGPTH5Bundle userScriptSource]
                                                      injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
                                                   forMainFrameOnly:YES];
    [contentController addUserScript:userScript];

    WKWebViewConfiguration *configuration = [WKWebViewConfiguration new];
    configuration.userContentController = contentController;
    WKWebView *webView = [[WKWebView alloc] initWithFrame:CGRectZero configuration:configuration];
    webView.navigationDelegate = self;
    webView.UIDelegate = self;
    webView.translatesAutoresizingMaskIntoConstraints = NO;
    webView.backgroundColor = UIColor.systemBackgroundColor;
    webView.scrollView.backgroundColor = UIColor.systemBackgroundColor;
    webView.scrollView.alwaysBounceVertical = YES;
    if (@available(iOS 11.0, *)) {
        webView.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    }
    [self.view addSubview:webView];
    self.webView = webView;

    self.loadingTop = [webView.topAnchor constraintEqualToAnchor:status.bottomAnchor constant:4];
    self.readyTop = [webView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor];
    [NSLayoutConstraint activateConstraints:@[
        [status.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:4],
        [status.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor constant:16],
        [status.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor constant:-16],
        self.loadingTop,
        [webView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [webView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [webView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];

    JGPTJSBridge *bridge = [[JGPTJSBridge alloc] initWithWebView:webView];
    __weak JGPTAssistantVC *weakSelf = self;
    bridge.readyHandler = ^{
        JGPTAssistantVC *strongSelf = weakSelf;
        if (!strongSelf) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            strongSelf.h5ReadyReported = YES;
            strongSelf.loadingTop.active = NO;
            strongSelf.readyTop.active = YES;
            strongSelf.nativeStatusLabel.hidden = YES;
        });
    };
    [bridge install];
    JGPTAssistantService *service = [[JGPTAssistantService alloc] initWithBridge:bridge];
    service.entryChatID = self.entryChatID;
    bridge.requestHandler = ^(NSString *requestId, NSString *method, NSDictionary *params) { [service handleRequest:requestId method:method params:params]; };
    bridge.cancelHandler = ^(NSString *requestId) { [service cancelRequest:requestId]; };
    self.assistantService = service;
    self.bridge = bridge;

    NSString *html = [JGPTH5Bundle htmlContent];
    if (!html.length || ![JGPTH5Bundle userScriptSource].length) {
        [self updateNativeStatus:@"内嵌 H5 资源为空" error:YES];
        JGPTLog(@"[H5Bridge] H5Bundle 资源解码失败");
        return;
    }

    NSURL *baseURL = [NSURL URLWithString:[NSString stringWithFormat:@"%@://%@/",
        JGPTJSBridgeTrustedScheme, JGPTJSBridgeTrustedHost]];
    self.loadingInitialDocument = YES;
    [webView loadHTMLString:html baseURL:baseURL];
    JGPTLog(@"[H5Bridge] loadHTMLString 本地骨架；UserScript injection=documentEnd；外部资源无加载");
}

#pragma mark - WKUIDelegate

- (BOOL)canPresentDialogForFrame:(WKFrameInfo *)frame {
    WKSecurityOrigin *origin = frame.securityOrigin;
    return self.viewIfLoaded.window && !self.presentedViewController &&
        [JGPTJSBridge isAuthorizedMainFrame:frame.isMainFrame protocol:origin.protocol host:origin.host port:origin.port];
}

- (void)webView:(WKWebView *)webView runJavaScriptAlertPanelWithMessage:(NSString *)message initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(void))completion {
    if (![self canPresentDialogForFrame:frame]) { completion(); return; }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"AI 助手" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) { completion(); }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)webView:(WKWebView *)webView runJavaScriptConfirmPanelWithMessage:(NSString *)message initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(BOOL))completion {
    if (![self canPresentDialogForFrame:frame]) { completion(NO); return; }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"AI 助手" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:^(__unused UIAlertAction *action) { completion(NO); }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"确认" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) { completion(YES); }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)webView:(WKWebView *)webView runJavaScriptTextInputPanelWithPrompt:(NSString *)prompt defaultText:(NSString *)defaultText initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(NSString *))completion {
    if (![self canPresentDialogForFrame:frame]) { completion(nil); return; }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"AI 助手" message:prompt preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) { field.text = defaultText; }];
    UITextField *field = alert.textFields.firstObject;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:^(__unused UIAlertAction *action) { completion(nil); }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"确认" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) { completion(field.text ?: @""); }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - WKNavigationDelegate

- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)action decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    NSURL *url = action.request.URL;
    BOOL mainFrame = action.targetFrame.isMainFrame;
    if (!mainFrame) {
        decisionHandler(WKNavigationActionPolicyCancel);
        return;
    }

    NSURLComponents *components = url ? [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO] : nil;
    BOOL trustedLocalDocument = [components.scheme.lowercaseString isEqualToString:JGPTJSBridgeTrustedScheme]
        && [components.host.lowercaseString isEqualToString:JGPTJSBridgeTrustedHost]
        && (!components.port || components.port.integerValue == 443)
        && (!components.path.length || [components.path isEqualToString:@"/"]);
    BOOL initialBlankDocument = self.loadingInitialDocument
        && [url.absoluteString.lowercaseString isEqualToString:@"about:blank"];
    if (trustedLocalDocument || initialBlankDocument) {
        decisionHandler(WKNavigationActionPolicyAllow);
        return;
    }

    JGPTLog(@"[H5Bridge] 拒绝外部导航：%@", url.absoluteString ?: @"(nil)");
    decisionHandler(WKNavigationActionPolicyCancel);
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    self.loadingInitialDocument = NO;
    if (!self.h5ReadyReported) {
        [self updateNativeStatus:@"HTML 已载入 · 等待 documentEnd 脚本初始化" error:NO];
    }
    JGPTLog(@"[H5Bridge] didFinishNavigation");
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    [self reportLoadError:error phase:@"didFailNavigation"];
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    [self reportLoadError:error phase:@"didFailProvisionalNavigation"];
}

- (void)reportLoadError:(NSError *)error phase:(NSString *)phase {
    self.loadingInitialDocument = NO;
    NSString *message = [NSString stringWithFormat:@"H5 加载失败：%@（%@，%ld）",
        error.localizedDescription ?: @"未知错误", error.domain ?: @"(nil)", (long)error.code];
    [self updateNativeStatus:message error:YES];
    JGPTLog(@"[H5Bridge] %@：%@", phase, message);
}

#pragma mark - 状态与生命周期

- (void)updateNativeStatus:(NSString *)text error:(BOOL)isError {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (isError) {
            self.readyTop.active = NO;
            self.loadingTop.active = YES;
            self.nativeStatusLabel.hidden = NO;
        }
        self.nativeStatusLabel.text = text;
        self.nativeStatusLabel.textColor = isError ? UIColor.systemRedColor : UIColor.secondaryLabelColor;
    });
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (self.isMovingFromParentViewController || self.isBeingDismissed || self.navigationController.isBeingDismissed) [self destroyWebView];
}

- (void)dealloc {
    [self destroyWebView];
}

- (void)destroyWebView {
    [self.webView stopLoading];
    [self.bridge remove];
    [self.assistantService invalidate];
    self.webView.navigationDelegate = nil;
    self.bridge = nil;
    self.assistantService = nil;
    self.webView = nil;
}

@end
