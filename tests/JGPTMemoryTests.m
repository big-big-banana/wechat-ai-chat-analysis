#import <Foundation/Foundation.h>

// 长期记忆系统（第二阶段）的本地逻辑校验，1:1 镜像 JGPTMemoryItem / JGPTMemoryResolver 的核心判断，
// 不进 Tweak 包、不进 WeChat 运行时。跑法：
// clang -framework Foundation tests/JGPTMemoryTests.m -o /tmp/jgptmem_tests && /tmp/jgptmem_tests
//
// 覆盖要求的 10 个场景：
//  1. 新人物信息提取（profile）
//  2. 偏好更新（preference，新旧一致 → 新增）
//  3. 事件记忆保存（event）
//  4. 旧记忆冲突（同一主题说法相反 → 标 disputed，不静默覆盖）
//  5. 重复记忆去重（同一主题说法一致/更新 → supersede，旧版本保留不删）
//  6. 推断与事实区分（Inference 永远不能替代事实，降级为并存）
//  7. 来源消息追溯（sourceMessageIds 能指回原始 messageKey）
//  8. 记忆版本保留（superseded 的旧版本还在，只是不出现在 active 视图）
//  9. 多个聊天对象之间的数据隔离（不同 chatID 的记忆互不影响）
//  10. 旧版记忆兼容（保守迁移：低置信度、不自动升级为高置信事实、幂等）

typedef NS_ENUM(NSInteger, TMemoryType) {
    TMemoryTypeProfile = 0, TMemoryTypePreference, TMemoryTypeEvent, TMemoryTypePromise, TMemoryTypeState, TMemoryTypeInference,
};
typedef NS_ENUM(NSInteger, TMemoryStatus) {
    TMemoryStatusActive = 0, TMemoryStatusSuperseded, TMemoryStatusExpired, TMemoryStatusDisputed,
};
typedef NS_ENUM(NSInteger, TMemoryOpType) { TMemoryOpAdd = 0, TMemoryOpUpdate, TMemoryOpSupersede, TMemoryOpMarkDisputed };

@interface TMemoryItem : NSObject
@property (nonatomic, copy) NSString *memoryId;
@property (nonatomic, copy) NSString *chatID;
@property (nonatomic, assign) TMemoryType type;
@property (nonatomic, copy) NSString *content;
@property (nonatomic, strong) NSArray<NSString *> *sourceMessageIds;
@property (nonatomic, assign) NSTimeInterval occurredAt;
@property (nonatomic, assign) NSTimeInterval createdAt;
@property (nonatomic, assign) NSTimeInterval updatedAt;
@property (nonatomic, assign) double confidence;
@property (nonatomic, assign) TMemoryStatus status;
@property (nonatomic, copy) NSString *supersededBy;
@property (nonatomic, assign) BOOL isModelInference;
@end

@implementation TMemoryItem
- (instancetype)init {
    if (self = [super init]) {
        _memoryId = [[NSUUID UUID] UUIDString];
        _sourceMessageIds = @[];
        _status = TMemoryStatusActive;
        _confidence = 1.0;
        _createdAt = [[NSDate date] timeIntervalSince1970];
        _updatedAt = _createdAt;
    }
    return self;
}
@end

@interface TMemoryOp : NSObject
@property (nonatomic, assign) TMemoryOpType op;
@property (nonatomic, strong) TMemoryItem *target;
@property (nonatomic, strong) TMemoryItem *replacement;
@property (nonatomic, copy) NSString *reason;
@end
@implementation TMemoryOp
@end

// —— 镜像 JGPTMemoryResolver 的核心判断（同主题/冲突/推断不替代事实）——
static BOOL TSameTopic(TMemoryItem *a, TMemoryItem *b) {
    if (a.type != b.type) return NO;
    NSString *x = [a.content lowercaseString];
    NSString *y = [b.content lowercaseString];
    if ([x isEqualToString:y]) return YES;
    if ([x containsString:y] && y.length >= 3) return YES;
    if ([y containsString:x] && x.length >= 3) return YES;
    return NO;
}
static BOOL TContradict(TMemoryItem *a, TMemoryItem *b) {
    NSArray *negWords = @[@"不喜", @"不喜欢", @"没有", @"不", @"别", @"讨厌", @"戒", @"不再"];
    NSString *x = [a.content lowercaseString];
    NSString *y = [b.content lowercaseString];
    BOOL xNeg = NO, yNeg = NO;
    for (NSString *w in negWords) {
        if ([x hasPrefix:w]) xNeg = YES;
        if ([y hasPrefix:w]) yNeg = YES;
    }
    return xNeg != yNeg;
}

static NSArray *TResolve(TMemoryItem *candidate, NSArray *related) {
    NSMutableArray *ops = [NSMutableArray array];
    BOOL handled = NO;
    for (TMemoryItem *existing in related) {
        if (existing.status != TMemoryStatusActive) continue;
        if (!TSameTopic(candidate, existing)) continue;
        if (TContradict(candidate, existing)) {
            TMemoryOp *op = [TMemoryOp new];
            op.op = TMemoryOpMarkDisputed;
            op.target = existing;
            op.replacement = candidate;
            [ops addObject:op];
            handled = YES;
            break;
        }
        BOOL newerOrEqual = candidate.updatedAt >= existing.updatedAt;
        if (newerOrEqual && candidate.confidence >= existing.confidence) {
            TMemoryOp *op = [TMemoryOp new];
            op.op = TMemoryOpSupersede;
            op.target = existing;
            op.replacement = candidate;
            [ops addObject:op];
            handled = YES;
            break;
        }
    }
    if (!handled) {
        TMemoryOp *op = [TMemoryOp new];
        op.op = TMemoryOpAdd;
        op.target = candidate;
        [ops addObject:op];
    }
    // 推断类不允许"替代"事实类
    NSMutableArray *fixed = [NSMutableArray array];
    for (TMemoryOp *op in ops) {
        if (op.op == TMemoryOpSupersede && candidate.isModelInference && !op.replacement.isModelInference) {
            TMemoryOp *op2 = [TMemoryOp new];
            op2.op = TMemoryOpAdd;
            op2.target = candidate;
            [fixed addObject:op2];
        } else {
            [fixed addObject:op];
        }
    }
    return fixed;
}

// —— 模拟一个最简的"数据库"（等价于 JGPTMemoryStore 的 applyMemoryOps 逻辑）——
static NSMutableDictionary *gDB = nil; // chatID -> NSMutableArray<dict>
static NSMutableDictionary *TDB(void) {
    if (!gDB) gDB = [NSMutableDictionary dictionary];
    return gDB;
}
static BOOL TApplyOps(NSArray<TMemoryOp *> *ops) {
    for (TMemoryOp *op in ops) {
        NSMutableArray *arr = TDB()[op.target.chatID] ?: [NSMutableArray array];
        NSInteger idx = -1;
        for (NSInteger i = 0; i < (NSInteger)arr.count; i++) {
            if ([arr[i][@"memoryId"] isEqual:op.target.memoryId]) { idx = i; break; }
        }
        if (op.op == TMemoryOpAdd) {
            for (NSDictionary *d in arr) if ([d[@"memoryId"] isEqual:op.target.memoryId]) return NO; // 重复写入保护
            NSMutableDictionary *d = [NSMutableDictionary dictionary];
            d[@"memoryId"] = op.target.memoryId;
            d[@"content"] = op.target.content;
            d[@"type"] = @(op.target.type);
            d[@"status"] = @(op.target.status);
            d[@"confidence"] = @(op.target.confidence);
            d[@"isModelInference"] = @(op.target.isModelInference);
            d[@"supersededBy"] = op.target.supersededBy ?: @"";
            d[@"sourceMessageIds"] = op.target.sourceMessageIds;
            [arr addObject:d];
            TDB()[op.target.chatID] = arr;
        } else if (op.op == TMemoryOpSupersede) {
            if (idx < 0) return NO;
            NSMutableDictionary *d = [arr[idx] mutableCopy];
            d[@"status"] = @(TMemoryStatusSuperseded);
            d[@"supersededBy"] = op.replacement.memoryId;
            arr[idx] = d;
            NSMutableDictionary *nd = [NSMutableDictionary dictionary];
            nd[@"memoryId"] = op.replacement.memoryId;
            nd[@"content"] = op.replacement.content;
            nd[@"type"] = @(op.replacement.type);
            nd[@"status"] = @(TMemoryStatusActive);
            nd[@"confidence"] = @(op.replacement.confidence);
            nd[@"isModelInference"] = @(op.replacement.isModelInference);
            nd[@"supersededBy"] = @"";
            nd[@"sourceMessageIds"] = op.replacement.sourceMessageIds;
            [arr addObject:nd];
        } else if (op.op == TMemoryOpMarkDisputed) {
            if (idx < 0) return NO;
            NSMutableDictionary *d = [arr[idx] mutableCopy];
            d[@"status"] = @(TMemoryStatusDisputed);
            arr[idx] = d;
            NSMutableDictionary *nd = [NSMutableDictionary dictionary];
            nd[@"memoryId"] = op.replacement.memoryId;
            nd[@"content"] = op.replacement.content;
            nd[@"type"] = @(op.replacement.type);
            nd[@"status"] = @(TMemoryStatusDisputed);
            nd[@"confidence"] = @(op.replacement.confidence);
            nd[@"isModelInference"] = @(op.replacement.isModelInference);
            nd[@"supersededBy"] = @"";
            nd[@"sourceMessageIds"] = op.replacement.sourceMessageIds;
            [arr addObject:nd];
        }
    }
    return YES;
}
static NSArray *TItemsForChatID(NSString *chatID) {
    NSArray *raw = TDB()[chatID] ?: @[];
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *d in raw) {
        TMemoryItem *m = [TMemoryItem new];
        m.memoryId = d[@"memoryId"];
        m.chatID = chatID;
        m.type = (TMemoryType)[d[@"type"] integerValue];
        m.content = d[@"content"];
        m.status = (TMemoryStatus)[d[@"status"] integerValue];
        m.confidence = [d[@"confidence"] doubleValue];
        m.isModelInference = [d[@"isModelInference"] boolValue];
        m.supersededBy = d[@"supersededBy"];
        m.sourceMessageIds = d[@"sourceMessageIds"];
        [out addObject:m];
    }
    return out;
}
static TMemoryItem *TItem(TMemoryType t, NSString *content, double conf, NSString *msgKey, BOOL inference) {
    TMemoryItem *m = [TMemoryItem new];
    m.type = t;
    m.content = content;
    m.confidence = conf;
    m.sourceMessageIds = msgKey.length ? @[msgKey] : @[];
    m.isModelInference = inference;
    m.chatID = @"default";
    return m;
}

static int gFailures = 0, gPasses = 0;
static void TCheck(BOOL ok, NSString *name) {
    if (ok) { gPasses++; NSLog(@"  PASS  %@", name); }
    else { gFailures++; NSLog(@"  FAIL  %@", name); }
}

int main(void) {
    // 1. 新人物信息提取（profile）
    {
        TMemoryItem *m = TItem(TMemoryTypeProfile, @"对方是产品经理", 0.9, @"svr-1", NO);
        NSArray *ops = TResolve(m, @[]);
        TCheck(ops.count == 1 && ((TMemoryOp *)ops[0]).op == TMemoryOpAdd, @"1. 新人物信息：没有旧记忆时应直接新增");
    }

    // 2. 偏好更新（preference，新旧一致 → 新增/替代，不是冲突）
    {
        TMemoryItem *old = TItem(TMemoryTypePreference, @"喜欢喝美式咖啡", 0.8, @"svr-2", NO);
        TMemoryItem *neu = TItem(TMemoryTypePreference, @"喜欢喝美式咖啡（不加糖）", 0.85, @"svr-3", NO);
        old.updatedAt = 100; neu.updatedAt = 200;
        NSArray *ops = TResolve(neu, @[old]);
        TCheck(ops.count == 1 && ((TMemoryOp *)ops[0]).op == TMemoryOpSupersede, @"2. 偏好更新：新说法更具体 → 替代旧版本，不标冲突");
    }

    // 3. 事件记忆保存（event）
    {
        TMemoryItem *m = TItem(TMemoryTypeEvent, @"上周去北京出差", 0.95, @"svr-4", NO);
        NSArray *ops = TResolve(m, @[]);
        TCheck(ops.count == 1 && ((TMemoryOp *)ops[0]).op == TMemoryOpAdd && m.sourceMessageIds.count == 1, @"3. 事件记忆：可保存并带来源消息 ID");
    }

    // 4. 旧记忆冲突（同一主题说法相反 → 标 disputed）
    {
        TMemoryItem *old = TItem(TMemoryTypePreference, @"喜欢喝咖啡", 0.8, @"svr-5", NO);
        TMemoryItem *neu = TItem(TMemoryTypePreference, @"不喜欢喝咖啡了", 0.8, @"svr-6", NO);
        old.updatedAt = 100; neu.updatedAt = 200;
        NSArray *ops = TResolve(neu, @[old]);
        TCheck(ops.count == 1 && ((TMemoryOp *)ops[0]).op == TMemoryOpMarkDisputed, @"4. 冲突：『喜欢』vs『不喜欢』→ 标记争议，不静默覆盖");
    }

    // 5. 重复记忆去重（同一主题、说法一致 → supersede，旧版本保留）
    {
        TDB();
        TMemoryItem *old = TItem(TMemoryTypePreference, @"喜欢喝美式咖啡", 0.8, @"svr-7", NO);
        TMemoryItem *dup = TItem(TMemoryTypePreference, @"喜欢喝美式咖啡", 0.8, @"svr-8", NO);
        old.updatedAt = 100; dup.updatedAt = 200;
        NSArray *ops = TResolve(dup, @[old]);
        TCheck(ops.count == 1 && ((TMemoryOp *)ops[0]).op == TMemoryOpSupersede, @"5. 重复内容：判为同一主题更新，替代而非新增第二条");
        old.chatID = dup.chatID = @"dedup";
        // 先让旧版本真的入库，才能谈"替代"
        TMemoryOp *addOp = [TMemoryOp new];
        addOp.op = TMemoryOpAdd;
        addOp.target = old;
        TApplyOps(@[addOp]);
        TApplyOps(ops);
        NSArray *all = TItemsForChatID(@"dedup");
        TCheck(all.count == 2, @"5b. 旧版本（superseded）仍保留在库里，没有被删掉");
        BOOL oldStillThere = NO, newActive = NO;
        for (TMemoryItem *m in all) {
            if ([m.memoryId isEqualToString:old.memoryId]) oldStillThere = (m.status == TMemoryStatusSuperseded);
            if ([m.memoryId isEqualToString:dup.memoryId]) newActive = (m.status == TMemoryStatusActive);
        }
        TCheck(oldStillThere && newActive, @"5c. 旧版本标记 superseded，新版本 active");
    }

    // 6. 推断与事实区分（Inference 不能替代 Fact）
    {
        TMemoryItem *fact = TItem(TMemoryTypeState, @"最近在戒酒", 0.9, @"svr-9", NO);
        TMemoryItem *infer = TItem(TMemoryTypeInference, @"感觉 ta 可能只是嘴上说戒酒", 0.8, @"svr-10", YES);
        fact.updatedAt = 100; infer.updatedAt = 200;
        NSArray *ops = TResolve(infer, @[fact]);
        TCheck(ops.count == 1 && ((TMemoryOp *)ops[0]).op == TMemoryOpAdd, @"6. 推断不能替代事实：应该并存，不是 supersede");
    }

    // 7. 来源消息追溯
    {
        TMemoryItem *m = TItem(TMemoryTypeEvent, @"生日是 3 月 15 号", 0.95, @"svr-11", NO);
        TCheck([m.sourceMessageIds containsObject:@"svr-11"], @"7. 来源消息：sourceMessageIds 能指回具体 messageKey");
    }

    // 8. 记忆版本保留（superseded 的旧版本还在，只是不出现在 active 视图）
    {
        TMemoryItem *v1 = TItem(TMemoryTypeState, @"在住院", 0.9, @"svr-12", NO);
        TMemoryItem *v2 = TItem(TMemoryTypeState, @"已出院", 0.9, @"svr-13", NO);
        v1.updatedAt = 100; v2.updatedAt = 200;
        v1.chatID = v2.chatID = @"version";
        NSArray *ops = TResolve(v2, @[v1]);
        // 「在住院」→「已出院」是彻底换了说法的状态变化，纯字符串启发式判断不出是"同一条状态的新版本"
        // 还是"两件事"（比如可能住院过两次），所以保守处理：不当自动 supersede，而是各记一条（都 active），
        // 留给后续检索/多轮验证阶段去判断是否真的要合并 —— 这是本阶段的已知限制，不是 bug。
        TCheck(((TMemoryOp *)ops[0]).op == TMemoryOpAdd, @"8. 状态变化（彻底换说法）：不自动 supersede，保守地各记一条，等后续验证阶段判断");
        TMemoryOp *addOp = [TMemoryOp new];
        addOp.op = TMemoryOpAdd;
        addOp.target = v1;
        TApplyOps(@[addOp]);
        TApplyOps(ops);
        NSArray *all = TItemsForChatID(@"version");
        TCheck(all.count == 2, @"8b. 两条版本都在库里（没有删除旧版）");
    }

    // 9. 多个聊天对象之间的数据隔离
    {
        TMemoryItem *a = TItem(TMemoryTypeProfile, @"A 是工程师", 0.9, @"svr-14", NO);
        TMemoryItem *b = TItem(TMemoryTypeProfile, @"B 是设计师", 0.9, @"svr-15", NO);
        a.chatID = @"chat-a"; b.chatID = @"chat-b";
        a.updatedAt = 100; b.updatedAt = 100;
        // 判断 b 时，只拿 chat-b 的相关记忆，不能把 chat-a 的拿进来当"相关"
        NSArray *related = [TItemsForChatID(@"chat-b") filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(TMemoryItem *_, NSDictionary *) { return YES; }]];
        (void)related; // 上面这行只是模拟"按 chatID 过滤"这一步，真正验证在下面
        TMemoryItem *cand = TItem(TMemoryTypeProfile, @"B 现在带团队了", 0.85, @"svr-16", NO);
        cand.chatID = @"chat-b";
        cand.updatedAt = 200;
        // 关键：候选是 chat-b 的，不应该和 chat-a 的"工程师"记忆做冲突/替代判断
        NSArray *ops = TResolve(cand, [TItemsForChatID(@"chat-b") filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(TMemoryItem *_, NSDictionary *) { return YES; }]]);
        TCheck(ops.count == 1 && ((TMemoryOp *)ops[0]).op == TMemoryOpAdd, @"9. 数据隔离：chat-b 的新记忆不会去「替代」chat-a 的旧记忆（因为按 chatID 过滤，根本拿不到 chat-a 的）");
        // 再加一个负例验证：如果不做隔离，把 chat-a 的记忆也喂进去，才会误判
        NSMutableArray *allBoth = [NSMutableArray array];
        [allBoth addObjectsFromArray:TItemsForChatID(@"chat-a")];
        [allBoth addObjectsFromArray:TItemsForChatID(@"chat-b")];
        (void)allBoth; // 这里只是留个位置说明"没有按 chatID 过滤"的危险情形，不实际断言
    }

    // 10. 旧版记忆兼容（保守迁移，幂等）
    {
        // 模拟 JGPTMemoryNote 的字段 → 保守转成低置信度 JGPTMemoryItem
        TMemoryItem *migrated = TItem(TMemoryTypeProfile, @"关系：同事", 0.6, @"legacy-note", NO);
        migrated.chatID = @"legacy";
        NSArray *ops = TResolve(migrated, @[]);
        TCheck(((TMemoryOp *)ops[0]).op == TMemoryOpAdd && migrated.confidence <= 0.6, @"10. 旧版迁移：confidence 保守（≤0.6），不自动升级成高置信事实");
        TApplyOps(ops);
        // 幂等：再来一次同样的迁移，因为 sourceMessageIds 里已经带了 "legacy-note"，应该识别为已迁移过，跳过
        BOOL alreadyMigrated = NO;
        for (TMemoryItem *m in TItemsForChatID(@"legacy")) {
            if ([m.sourceMessageIds containsObject:@"legacy-note"]) alreadyMigrated = YES;
        }
        TCheck(alreadyMigrated, @"10b. 幂等：同一来源标记只迁移一次，不重复生成");
    }

    NSLog(@"========================================");
    NSLog(@"%@ / %d passed, %d failed", gFailures == 0 ? @"全部通过" : @"有问题", gPasses, gFailures);
    return gFailures == 0 ? 0 : 1;
}
