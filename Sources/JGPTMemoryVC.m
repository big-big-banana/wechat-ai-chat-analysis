#import "JGPTMemoryVC.h"
#import "JGPTMemoryStore.h"
#import "JGPTConfig.h"
#import "JGPTCommon.h"
#import "JGPTWeChat.h"

@interface JGPTMemoryVC ()
@property (nonatomic, strong) NSArray<JGPTMemoryNote *> *notes;
@end

@implementation JGPTMemoryVC

+ (JGPTMemoryStore *)store { return [JGPTMemoryStore shared]; }
+ (NSNumber *)allCount { return @([[JGPTMemoryStore shared] allNotes].count); }

- (instancetype)init {
    if (@available(iOS 13.0, *)) return [super initWithStyle:UITableViewStyleInsetGrouped];
    return [super initWithStyle:UITableViewStyleGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"记忆档案";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"刷新"
                                                                              style:UIBarButtonItemStylePlain
                                                                             target:self
                                                                             action:@selector(reloadNotes)];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadNotes];
}

- (void)reloadNotes {
    self.notes = [[JGPTMemoryStore shared] allNotes];
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 1; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.notes.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (!self.notes.count) return @"还没有档案。收到消息并完成分析后会自动建档。";
    return [NSString stringWithFormat:@"共 %lu 位联系人 · 结构化记忆 5 分钟提取一次，旧版摘要约 2 分钟更新一次", (unsigned long)self.notes.count];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    JGPTMemoryNote *n = self.notes[indexPath.row];
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.text = n.displayName.length ? n.displayName : n.wxid;
    // 列表页只提示「已记住几条结构化记忆」，具体内容进详情页看（按类型分组）；
    // 旧版摘要字段（relation/theirState/recentSummary）不再在这里铺开，避免和详情页重复
    NSInteger itemCount = [[JGPTMemoryStore shared] activeItemsForChatID:n.wxid].count;
    cell.detailTextLabel.text = itemCount
        ? [NSString stringWithFormat:@"已记住 %ld 条", (long)itemCount]
        : (n.relation.length ? n.relation : @"还没有结构化记忆");
    cell.detailTextLabel.numberOfLines = 2;
    cell.accessoryType = UITableViewCellAccessoryNone;

    // 右侧：自动回复开关 + 「第N条 ▸」，和原版一致
    JGPTConfig *c = [JGPTConfig shared];
    BOOL on = [c isSessionOn:n.wxid];

    UISwitch *sw = [[UISwitch alloc] init];
    sw.on = on;
    sw.tag = indexPath.row;
    [sw addTarget:self action:@selector(toggleAutoReply:) forControlEvents:UIControlEventValueChanged];

    UIButton *pick = [UIButton buttonWithType:UIButtonTypeSystem];
    NSInteger idx = [c autoReplyIndexFor:n.wxid];
    [pick setTitle:[NSString stringWithFormat:@"第%ld条 ▸", (long)(idx + 1)] forState:UIControlStateNormal];
    pick.titleLabel.font = [UIFont systemFontOfSize:12];
    pick.tag = indexPath.row;
    pick.hidden = !on;
    [pick addTarget:self action:@selector(pickReplyIndex:) forControlEvents:UIControlEventTouchUpInside];
    [pick sizeToFit];
    pick.frame = CGRectMake(0, 0, MAX(64, pick.bounds.size.width + 8), 30);

    CGFloat swW = 51;
    UIView *box = [[UIView alloc] initWithFrame:CGRectMake(0, 0, swW + pick.frame.size.width + 6, 32)];
    sw.frame = CGRectMake(0, 1, swW, 30);
    pick.frame = CGRectMake(swW + 6, 1, pick.frame.size.width, 30);
    [box addSubview:sw];
    [box addSubview:pick];
    cell.accessoryView = box;
    return cell;
}

- (void)pickReplyIndex:(UIButton *)sender {
    if (sender.tag >= (NSInteger)self.notes.count) return;
    JGPTMemoryNote *n = self.notes[sender.tag];
    JGPTConfig *c = [JGPTConfig shared];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"自动发第几条"
                                                              message:n.displayName.length ? n.displayName : n.wxid
                                                       preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSInteger i = 0; i < 4; i++) {
        [a addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"第 %ld 条", (long)(i + 1)]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *_) {
            [c setAutoReplyIndex:i for:n.wxid];
            [self.tableView reloadData];
        }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    a.popoverPresentationController.sourceView = sender;
    a.popoverPresentationController.sourceRect = sender.bounds;
    [self presentViewController:a animated:YES completion:nil];
}

- (void)toggleAutoReply:(UISwitch *)sw {
    if (sw.tag >= (NSInteger)self.notes.count) return;
    JGPTMemoryNote *n = self.notes[sw.tag];
    JGPTConfig *c = [JGPTConfig shared];
    [c setSession:n.wxid on:sw.isOn];
    // 打开某个联系人＝允许它自动回复；总开关只是兜底
    if (sw.isOn && !c.autoReplyEnabled) {
        c.autoReplyEnabled = YES;
        [c synchronize];
    }
    [JGPTCommon toast:sw.isOn ? @"已开启本会话" : @"已关闭本会话" in:self.view];
    [self.tableView reloadData];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    JGPTMemoryNote *n = self.notes[indexPath.row];
    [self.navigationController pushViewController:[[JGPTMemoryDetailVC alloc] initWithWxid:n.wxid] animated:YES];
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath { return YES; }

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)editingStyle forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle != UITableViewCellEditingStyleDelete) return;
    JGPTMemoryNote *n = self.notes[indexPath.row];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"删除档案"
                                                              message:[NSString stringWithFormat:@"确定删除「%@」的相处笔记？", n.displayName ?: n.wxid]
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *_) {
        [[JGPTMemoryStore shared] removeNoteFor:n.wxid];
        [[JGPTConfig shared] clearSession:n.wxid];
        [self reloadNotes];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

@end

@implementation JGPTMemoryListVC
@end

@interface JGPTMemoryDetailVC ()
@property (nonatomic, strong) JGPTMemoryNote *note;                 // 旧版摘要，仍然保留展示（兼容视图，不丢数据）
@property (nonatomic, strong) NSArray<JGPTMemoryItem *> *items;     // 结构化长期记忆（本阶段新增，优先展示）
@property (nonatomic, strong) NSArray<NSArray<JGPTMemoryItem *> *> *groups;   // 按 类型 × active 分组，顺序固定
@property (nonatomic, strong) NSArray<NSString *> *groupTitles;
@property (nonatomic, strong) NSArray *groupedForItems;             // 标记当前 groups 是基于哪份 items 算的，换了 items 就重算
@property (nonatomic, assign) BOOL groupsBuilt;
@end

// 类型 → 中文标题（Inference 单独一组，放最后，不和事实混）
static NSString *XMTypeTitle(JGPTMemoryType t) {
    switch (t) {
        case JGPTMemoryTypeProfile:    return @"基本信息";
        case JGPTMemoryTypePreference: return @"兴趣偏好";
        case JGPTMemoryTypeEvent:      return @"重要事件";
        case JGPTMemoryTypePromise:    return @"承诺约定";
        case JGPTMemoryTypeState:      return @"阶段性状态";
        case JGPTMemoryTypeInference:  return @"模型推断";
    }
    return @"其它";
}
static NSString *XMStatusTitle(JGPTMemoryStatus s) {
    switch (s) {
        case JGPTMemoryStatusActive:     return @"当前有效";
        case JGPTMemoryStatusSuperseded: return @"已被更新替代";
        case JGPTMemoryStatusExpired:    return @"已过期";
        case JGPTMemoryStatusDisputed:   return @"存在争议";
    }
    return @"";
}
// 类型固定顺序：事实类 5 个（Inference 永远放最后，单独一组）
static NSArray<NSNumber *> *XMTypeOrder(void) {
    static NSArray *o = nil;
    if (!o) o = @[@(JGPTMemoryTypeProfile), @(JGPTMemoryTypePreference),
                   @(JGPTMemoryTypeState), @(JGPTMemoryTypeEvent), @(JGPTMemoryTypePromise),
                   @(JGPTMemoryTypeInference)];
    return o;
}

@implementation JGPTMemoryDetailVC

- (instancetype)initWithWxid:(NSString *)wxid {
    if (@available(iOS 13.0, *)) self = [super initWithStyle:UITableViewStyleInsetGrouped];
    else self = [super initWithStyle:UITableViewStyleGrouped];
    if (self) _wxid = [wxid copy];
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.note = [[JGPTMemoryStore shared] noteFor:self.wxid];
    self.title = self.note.displayName.length ? self.note.displayName : @"记忆档案";
    [self reloadItems];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadItems];
}

- (void)reloadItems {
    JGPTMemoryStore *store = [JGPTMemoryStore shared];
    if (!self.note) self.note = [store noteFor:self.wxid];
    self.items = [store itemsForChatID:self.wxid];
    [self.tableView reloadData];
}

// 事实类（5 种类型）按固定顺序各一组，组内再按 confidence 从高到低排；
// 推断类（Inference）单独一组，永远放最后，不和事实混
- (void)rebuildGroups {
    // 只有 items 真的变了才重算，避免每次表格回调都重复分组（这个方法会被
    // numberOfSections/cellForRow/... 反复调）；比较对象身份而不是条数，
    // 因为每次 reloadItems 都会从 Store 拿一份新数组（即使条数没变，内容可能变了）
    if (self.groupedForItems == self.items && self.groupsBuilt) return;
    self.groupsBuilt = NO;
    NSArray *order = XMTypeOrder();
    NSMutableArray *groups = [NSMutableArray array];
    NSMutableArray *titles = [NSMutableArray array];
    for (NSNumber *t in order) {
        JGPTMemoryType type = (JGPTMemoryType)t.unsignedLongValue;
        NSMutableArray *arr = [NSMutableArray array];
        for (JGPTMemoryItem *m in self.items) {
            if (m.type == type) [arr addObject:m];
        }
        [arr sortUsingComparator:^NSComparisonResult(JGPTMemoryItem *a, JGPTMemoryItem *b) {
            if (a.confidence != b.confidence) return a.confidence > b.confidence ? NSOrderedAscending : NSOrderedDescending;
            return NSOrderedAscending;
        }];
        // 推断组即使为空也显示（占位说明"目前还没有推断"），事实组空了就不显示
        if (arr.count || type == JGPTMemoryTypeInference) {
            [groups addObject:arr];
            NSString *title = [NSString stringWithFormat:@"%@（%lu）", XMTypeTitle(type), (unsigned long)arr.count];
            [titles addObject:title];
        }
    }
    self.groups = groups;
    self.groupTitles = titles;
    self.groupedForItems = self.items;
    self.groupsBuilt = YES;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    // 结构化记忆组 + 1 个「旧版摘要（兼容视图）」组（如果旧摘要还有内容）
    NSInteger n = self.groups.count;
    if ([self.note brief].length) n += 1;
    if (n == 0) n = 1; // 全空也留一个"还没有记忆"的空态组
    return n;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    [self rebuildGroups];
    if (section < (NSInteger)self.groups.count) return self.groups[section].count;
    // 旧版摘要组（可能是最后一个组）
    if ([self.note brief].length) return 1;
    // 全空：一个空态说明行
    return 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    [self rebuildGroups];
    if (section < (NSInteger)self.groups.count) return self.groupTitles[section];
    if ([self.note brief].length) return @"旧版摘要（兼容视图）";
    return @"还没有记忆";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    [self rebuildGroups];
    if (section < (NSInteger)self.groups.count) {
        if (self.groups[section].count == 0)
            return [self.groupTitles[section] hasPrefix:@"模型推断"]
                ? @"这些是模型根据对话做的猜测，不是确认过的事实，回复时别太当真。"
                                                        : @"这一类还没有记录到，继续聊会自动提取。";
        return nil;
    }
    if (section >= (NSInteger)self.groups.count && [self.note brief].length)
        return @"这是旧版整段摘要（JGPTMemoryNote），还没被拆成分条结构化记忆，保留在这里以便对照，不会和上面的分条记忆重复计算。";
    if (section >= (NSInteger)self.groups.count && ![self.note brief].length)
        return @"继续和对方聊，分析完成几次后会自动提取结构化记忆。";
    return nil;
}

// section < groups.count → 结构化记忆；否则 → 旧版摘要 / 空态
- (JGPTMemoryItem *)itemAt:(NSIndexPath *)indexPath {
    [self rebuildGroups];
    if (indexPath.section < (NSInteger)self.groups.count) {
        NSArray *arr = self.groups[indexPath.section];
        if (indexPath.row < (NSInteger)arr.count) return arr[indexPath.row];
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    [self rebuildGroups];
    JGPTMemoryItem *m = [self itemAt:indexPath];

    if (!m) {
        // 旧版摘要组 或 全空
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
        if ([self.note brief].length) {
            cell.textLabel.text = [NSString stringWithFormat:@"旧版摘要：%@", self.note.brief];
            cell.textLabel.numberOfLines = 0;
            cell.detailTextLabel.text = @"（旧版整段摘要，未拆分成分条记忆）";
        } else {
            cell.textLabel.text = @"还没有记忆";
            cell.detailTextLabel.text = @"继续和对方聊，分析完成几次后会自动提取。";
        }
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }

    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.text = m.content;
    cell.textLabel.numberOfLines = 0;

    NSMutableString *sub = [NSMutableString string];
    [sub appendFormat:@"置信度 %.0f/100", m.confidence * 100];
    if (m.status != JGPTMemoryStatusActive) [sub appendFormat:@" · %@", XMStatusTitle(m.status)];
    if (m.occurredAt > 0) {
        NSDateFormatter *df = [NSDateFormatter new];
        df.dateFormat = @"M月d日";
        [sub appendFormat:@" · %@", [df stringFromDate:[NSDate dateWithTimeIntervalSince1970:m.occurredAt]]];
    }
    if (m.sourceMessageIds.count) [sub appendFormat:@" · 来源 %lu 条消息", (unsigned long)m.sourceMessageIds.count];
    cell.detailTextLabel.text = sub;
    cell.detailTextLabel.numberOfLines = 2;

    // 状态色标（active 绿 / superseded 灰 / expired 黄 / disputed 红）
    UIView *dot = [[UIView alloc] initWithFrame:CGRectMake(0, 15, 10, 10)];
    dot.layer.cornerRadius = 5;
    UIColor *color = [UIColor systemGreenColor];
    if (m.status == JGPTMemoryStatusSuperseded) color = [UIColor systemGrayColor];
    else if (m.status == JGPTMemoryStatusExpired) color = [UIColor systemYellowColor];
    else if (m.status == JGPTMemoryStatusDisputed) color = [UIColor systemRedColor];
    dot.backgroundColor = color;
    cell.accessoryView = dot;
    cell.accessoryView.frame = dot.frame;

    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    JGPTMemoryItem *m = [self itemAt:indexPath];
    if (!m) return;

    UIAlertController *a = [UIAlertController alertControllerWithTitle:m.content message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    [a addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"状态：%@", XMStatusTitle(m.status)] style:UIAlertActionStyleDefault handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"置信度：%.0f/100", m.confidence * 100] style:UIAlertActionStyleDefault handler:nil]];
    if (m.sourceMessageIds.count) {
        NSString *joined = [m.sourceMessageIds componentsJoinedByString:@", "];
        [a addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"来源消息：%@", joined] style:UIAlertActionStyleDefault handler:nil]];
    }
    [a addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
    a.popoverPresentationController.sourceView = self.tableView;
    [self presentViewController:a animated:YES completion:nil];
}

@end
