#import "JGPTBackfillProgressVC.h"
#import "JGPTEngine.h"
#import "JGPTCommon.h"
#import "JGPTMemoryBackfill.h"

// 把毫秒数转成「分:秒 / 小时分」人类可读
static NSString *XMHumanMs(int32_t ms) {
    if (ms < 0) return @"未知";
    NSInteger sec = ms / 1000;
    if (sec < 60) return [NSString stringWithFormat:@"%ld 秒", (long)sec];
    if (sec < 3600) return [NSString stringWithFormat:@"%ld 分 %ld 秒", (long)(sec / 60), (long)(sec % 60)];
    return [NSString stringWithFormat:@"%ld 小时 %ld 分", (long)(sec / 3600), (long)((sec % 3600) / 60)];
}

@interface JGPTBackfillProgressVC ()
@property (nonatomic, copy) NSString *wxid;
@property (nonatomic, strong) UIProgressView *bar;
@property (nonatomic, strong) UILabel *stepLabel;     // 本批：日期范围
@property (nonatomic, strong) UILabel *tokenLabel;    // 本批 / 累计 token
@property (nonatomic, strong) UILabel *timeLabel;     // 已用时 / 预计剩余
@property (nonatomic, strong) UILabel *countLabel;    // 分类型计数
@property (nonatomic, strong) UILabel *statusLabel;   // 顶部状态
@property (nonatomic, strong) UIButton *pauseBtn;
@property (nonatomic, strong) UIButton *cancelBtn;
@property (nonatomic, assign) BOOL finishing;
@end

@implementation JGPTBackfillProgressVC

- (instancetype)initWithChat:(NSString *)wxid {
    if (self = [super init]) { _wxid = [wxid copy]; }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.title = @"记忆回填中";

    UIStackView *stack = [[UIStackView alloc] init];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:stack];
    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:g.topAnchor constant:24],
        [stack.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:24],
        [stack.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-24],
    ]];

    _statusLabel = [self makeLabel:[UIFont boldSystemFontOfSize:15] color:[UIColor labelColor]];
    _statusLabel.text = @"正在准备…";
    _stepLabel = [self makeLabel:[UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightRegular] color:[UIColor labelColor]];
    _stepLabel.text = @"本批：-";
    _tokenLabel = [self makeLabel:[UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightRegular] color:[UIColor secondaryLabelColor]];
    _tokenLabel.text = @"Token：-";
    _timeLabel = [self makeLabel:[UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightRegular] color:[UIColor secondaryLabelColor]];
    _timeLabel.text = @"用时 / 剩余：-";
    _countLabel = [self makeLabel:[UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightRegular] color:[UIColor secondaryLabelColor]];
    _countLabel.text = @"新增 0 · 更新 0 · 替代 0 · 争议 0";

    _bar = [[UIProgressView alloc] init];
    _bar.progressViewStyle = UIProgressViewStyleDefault;
    _bar.progress = 0;
    _bar.translatesAutoresizingMaskIntoConstraints = NO;

    _pauseBtn = [self makeBtn:@"暂停"];
    [_pauseBtn addTarget:self action:@selector(pauseTapped) forControlEvents:UIControlEventTouchUpInside];
    _cancelBtn = [self makeBtn:@"取消"];
    [_cancelBtn addTarget:self action:@selector(cancelTapped) forControlEvents:UIControlEventTouchUpInside];
    UIStackView *btns = [[UIStackView alloc] initWithArrangedSubviews:@[_pauseBtn, _cancelBtn]];
    btns.axis = UILayoutConstraintAxisHorizontal;
    btns.spacing = 12;
    btns.distribution = UIStackViewDistributionFillEqually;

    [stack addArrangedSubview:_statusLabel];
    [stack addArrangedSubview:_bar];
    [stack addArrangedSubview:_stepLabel];
    [stack addArrangedSubview:_tokenLabel];
    [stack addArrangedSubview:_timeLabel];
    [stack addArrangedSubview:_countLabel];
    [stack addArrangedSubview:btns];
    [NSLayoutConstraint activateConstraints:@[
        [_bar.heightAnchor constraintEqualToConstant:6],
    ]];
}

- (UILabel *)makeLabel:(UIFont *)font color:(UIColor *)c {
    UILabel *l = [UILabel new];
    l.font = font; l.textColor = c; l.numberOfLines = 0;
    l.translatesAutoresizingMaskIntoConstraints = NO;
    return l;
}
- (UIButton *)makeBtn:(NSString *)title {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:15];
    return b;
}

- (void)updateWithProgressInfo:(NSDictionary *)info finished:(BOOL)finished cancelled:(BOOL)cancelled error:(NSError *)error {
    if (!info) {
        if (error) self.statusLabel.text = [NSString stringWithFormat:@"失败：%@", error.localizedDescription ?: @"未知"];
        else if (finished) self.statusLabel.text = @"完成";
        else if (cancelled) self.statusLabel.text = @"已取消";
        return;
    }
    NSInteger done = [info[@"done"] integerValue];
    NSInteger total = [info[@"total"] integerValue];
    self.bar.progress = total > 0 ? (float)done / (float)total : 0;
    self.statusLabel.text = [NSString stringWithFormat:@"已处理 %ld / %ld 条（%0.0f%%）",
                             (long)done, (long)total, total > 0 ? 100.0 * done / total : 0.0];

    NSString *dFrom = [info[@"dateFromStr"] description] ?: @"-";
    NSString *dTo = [info[@"dateToStr"] description] ?: @"-";
    self.stepLabel.text = [NSString stringWithFormat:@"本批 %ld 条 · %@ ~ %@",
                           (long)[info[@"batchSize"] integerValue], dFrom, dTo];
    self.tokenLabel.text = [NSString stringWithFormat:@"Token：本批 %ld · 累计 %ld",
                            (long)[info[@"batchTokens"] integerValue],
                            (long)[info[@"totalTokens"] integerValue]];
    int32_t eta = [info[@"etaMs"] intValue];
    self.timeLabel.text = [NSString stringWithFormat:@"用时 %@ · 预计剩余 %@",
                          XMHumanMs([info[@"elapsedMs"] intValue]), XMHumanMs(eta)];

    NSDictionary *counts = [info[@"counts"] isKindOfClass:[NSDictionary class]] ? (NSDictionary *)info[@"counts"] : @{};
    self.countLabel.text = [NSString stringWithFormat:@"新增 %ld · 更新 %ld · 替代 %ld · 争议 %ld（跳过 %ld）",
                           (long)[(id)counts[@"added"] integerValue], (long)[(id)counts[@"updated"] integerValue],
                           (long)[(id)counts[@"superseded"] integerValue], (long)[(id)counts[@"disputed"] integerValue],
                           (long)[(id)counts[@"skipped"] integerValue]];

    if (finished || cancelled || error) {
        self.pauseBtn.enabled = NO;
        self.cancelBtn.enabled = NO;
        if (error) self.statusLabel.text = [NSString stringWithFormat:@"失败：%@", error.localizedDescription ?: @"未知"];
        else if (finished) self.statusLabel.text = [NSString stringWithFormat:@"完成 · 已处理 %ld 条", (long)total];
        else self.statusLabel.text = [NSString stringWithFormat:@"已取消 · 已处理 %ld 条", (long)done];
        [self scheduleDismiss];
    }
}

- (void)scheduleDismiss {
    if (self.finishing) return;
    self.finishing = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1600 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        [self dismissViewControllerAnimated:YES completion:nil];
    });
}

- (void)pauseTapped {
    [[JGPTMemoryBackfill shared] pauseForChat:self.wxid];
    self.pauseBtn.enabled = NO;
    self.statusLabel.text = @"已暂停（再点「重新提取」续跑）";
}
- (void)cancelTapped {
    [[JGPTMemoryBackfill shared] cancelForChat:self.wxid];
    self.cancelBtn.enabled = NO;
    self.pauseBtn.enabled = NO;
}

@end
