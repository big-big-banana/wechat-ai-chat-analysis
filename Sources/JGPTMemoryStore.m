#import "JGPTMemoryStore.h"
#import "JGPTCommon.h"

static NSString * const kMemoryFile = @"memory.json";
static NSString * const kHistoryFile = @"history.json";
static NSString * const kMemoryItemsFile = @"memory_items.json";

@interface JGPTMemoryStore ()
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *memory;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSArray *> *history;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *lastSummary;
// 结构化长期记忆：按 chatID 分组存，值是该会话下全部 JGPTMemoryItem（含 superseded/expired，
// 不只存 active——旧版本要保留，只是查询时按 status 过滤）
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSArray<NSDictionary *> *> *memoryItems;
@property (nonatomic, strong) NSRecursiveLock *lock;
@end

@implementation JGPTMemoryStore

+ (instancetype)shared {
    static JGPTMemoryStore *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ shared = [[JGPTMemoryStore alloc] init]; });
    return shared;
}

- (instancetype)init {
    if (self = [super init]) {
        _lock = [[NSRecursiveLock alloc] init];
        _lastSummary = [NSMutableDictionary dictionary];
        [self load];
    }
    return self;
}

- (NSString *)directory {
    NSString *base = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/WeChatAIAnalysis"];
    [[NSFileManager defaultManager] createDirectoryAtPath:base withIntermediateDirectories:YES attributes:nil error:nil];
    return base;
}

- (NSString *)pathFor:(NSString *)file {
    return [[self directory] stringByAppendingPathComponent:file];
}

- (void)load {
    NSData *mData = [NSData dataWithContentsOfFile:[self pathFor:kMemoryFile]];
    NSDictionary *m = mData ? [NSJSONSerialization JSONObjectWithData:mData options:0 error:nil] : nil;
    self.memory = [m isKindOfClass:[NSDictionary class]] ? [m mutableCopy] : [NSMutableDictionary dictionary];

    NSData *hData = [NSData dataWithContentsOfFile:[self pathFor:kHistoryFile]];
    NSDictionary *h = hData ? [NSJSONSerialization JSONObjectWithData:hData options:0 error:nil] : nil;
    self.history = [h isKindOfClass:[NSDictionary class]] ? [h mutableCopy] : [NSMutableDictionary dictionary];

    // 结构化长期记忆是可选的新文件，读不到/格式不对就当空，不影响老的 memory.json / history.json
    NSData *iData = [NSData dataWithContentsOfFile:[self pathFor:kMemoryItemsFile]];
    NSDictionary *i = iData ? [NSJSONSerialization JSONObjectWithData:iData options:0 error:nil] : nil;
    self.memoryItems = [i isKindOfClass:[NSDictionary class]] ? [i mutableCopy] : [NSMutableDictionary dictionary];
}

- (void)persistMemoryItems {
    NSData *d = [NSJSONSerialization dataWithJSONObject:self.memoryItems options:0 error:nil];
    [d writeToFile:[self pathFor:kMemoryItemsFile] atomically:YES];
}

- (void)persistMemory {
    NSData *d = [NSJSONSerialization dataWithJSONObject:self.memory options:0 error:nil];
    [d writeToFile:[self pathFor:kMemoryFile] atomically:YES];
}

- (void)persistHistory {
    NSData *d = [NSJSONSerialization dataWithJSONObject:self.history options:0 error:nil];
    [d writeToFile:[self pathFor:kHistoryFile] atomically:YES];
}

#pragma mark - notes

- (JGPTMemoryNote *)noteFor:(NSString *)wxid {
    if (!wxid.length) return nil;
    [self.lock lock];
    NSDictionary *d = self.memory[wxid];
    JGPTMemoryNote *note = d ? [JGPTMemoryNote noteWithDictionary:d] : [[JGPTMemoryNote alloc] init];
    note.wxid = wxid;
    [self.lock unlock];
    return note;
}

- (void)saveNote:(JGPTMemoryNote *)note {
    if (!note.wxid.length) return;
    [self.lock lock];
    note.updatedAt = [[NSDate date] timeIntervalSince1970];
    self.memory[note.wxid] = [note dictionaryRepresentation];
    [self persistMemory];
    [self.lock unlock];
}

- (void)removeNoteFor:(NSString *)wxid {
    if (!wxid.length) return;
    [self.lock lock];
    [self.memory removeObjectForKey:wxid];
    [self.history removeObjectForKey:wxid];
    // 结构化长期记忆跟着联系人一起清，别留半套数据（否则"删档案"后详情页还会看到旧记忆）
    [self.memoryItems removeObjectForKey:wxid];
    [self persistMemory];
    [self persistHistory];
    [self persistMemoryItems];
    [self.lock unlock];
}

- (void)removeAll {
    [self.lock lock];
    [self.memory removeAllObjects];
    [self.history removeAllObjects];
    [self.memoryItems removeAllObjects];
    [self persistMemory];
    [self persistHistory];
    [self persistMemoryItems];
    [self.lock unlock];
}

- (NSArray<JGPTMemoryNote *> *)allNotes {
    [self.lock lock];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *key in self.memory) {
        JGPTMemoryNote *n = [JGPTMemoryNote noteWithDictionary:self.memory[key]];
        if (!n.wxid.length) n.wxid = key;
        [out addObject:n];
    }
    [self.lock unlock];
    return [out sortedArrayUsingComparator:^NSComparisonResult(JGPTMemoryNote *a, JGPTMemoryNote *b) {
        return [@(b.updatedAt) compare:@(a.updatedAt)];
    }];
}

#pragma mark - history

- (NSArray<NSDictionary *> *)historyFor:(NSString *)wxid {
    if (!wxid.length) return @[];
    [self.lock lock];
    NSArray *a = self.history[wxid] ?: @[];
    [self.lock unlock];
    return a;
}

- (void)appendHistory:(NSArray<NSDictionary *> *)messages for:(NSString *)wxid {
    if (!wxid.length || !messages.count) return;
    [self.lock lock];
    NSMutableArray *cur = [self.history[wxid] mutableCopy] ?: [NSMutableArray array];
    for (NSDictionary *m in messages) {
        NSDictionary *last = cur.lastObject;
        if (last && [last[@"role"] isEqual:m[@"role"]] && [last[@"content"] isEqual:m[@"content"]]) continue;
        [cur addObject:m];
    }
    self.history[wxid] = cur;
    [self persistHistory];
    [self.lock unlock];
}

// 带消息 ID 的版本：长期记忆要做「来源消息追溯」，必须知道每条历史记录的 messageKey；
// 老的 appendHistory:for: 仍然可用（不传 ID），新代码优先用这个。
- (void)appendHistory:(NSArray<NSDictionary *> *)messages for:(NSString *)wxid messageKey:(NSString *)messageKey {
    NSMutableArray *enriched = [NSMutableArray array];
    for (NSDictionary *m in messages) {
        NSMutableDictionary *record = [m mutableCopy];
        if (messageKey.length) record[@"messageKey"] = messageKey;
        [enriched addObject:record];
    }
    [self appendHistory:enriched for:wxid];
}

- (void)clearHistoryFor:(NSString *)wxid {
    if (!wxid.length) return;
    [self.lock lock];
    [self.history removeObjectForKey:wxid];
    [self.lastSummary removeObjectForKey:wxid];
    [self persistHistory];
    [self.lock unlock];
}

- (NSString *)historyTextFor:(NSString *)wxid limit:(NSInteger)limit {
    NSArray<NSDictionary *> *h = [self historyFor:wxid];
    if (!h.count) return @"";
    NSInteger start = MAX(0, (NSInteger)h.count - MAX(0, limit));
    NSMutableArray *lines = [NSMutableArray array];
    for (NSInteger i = start; i < (NSInteger)h.count; i++) {
        NSDictionary *m = h[i];
        NSString *role = [m[@"role"] isEqualToString:@"assistant"] ? @"我" : @"对方";
        NSString *text = JGPTString(m[@"content"]);
        if (text.length) [lines addObject:[NSString stringWithFormat:@"%@：%@", role, text]];
    }
    return [lines componentsJoinedByString:@"\n"];
}

// 只读窗口：取最近 limit 条（不裁剪存储），供上下文构建用；
// limit <= 0 表示取全部。原始记录永不因为窗口/预算被删。
- (NSArray<NSDictionary *> *)recentHistoryFor:(NSString *)wxid limit:(NSInteger)limit {
    NSArray<NSDictionary *> *h = [self historyFor:wxid];
    if (!h.count || limit <= 0) return h;
    if ((NSInteger)h.count <= limit) return h;
    return [h subarrayWithRange:NSMakeRange((NSInteger)h.count - limit, limit)];
}

- (BOOL)shouldSummarize:(NSString *)wxid {
    if (!wxid.length) return NO;
    [self.lock lock];
    NSTimeInterval last = [self.lastSummary[wxid] doubleValue];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    BOOL ok = (now - last) > 120;
    if (ok) self.lastSummary[wxid] = @(now);
    [self.lock unlock];
    return ok;
}

#pragma mark - 结构化长期记忆（JGPTMemoryItem）

- (NSArray<JGPTMemoryItem *> *)decodeItems:(NSArray *)raw for:(NSString *)chatID {
    if (!raw.count) return @[];
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *d in raw) {
        if (![d isKindOfClass:[NSDictionary class]]) continue;
        JGPTMemoryItem *m = [JGPTMemoryItem itemWithDictionary:d];
        if (!m.chatID.length) m.chatID = chatID;
        [out addObject:m];
    }
    return out;
}

- (JGPTMemoryItem *)itemWithId:(NSString *)memoryId {
    if (!memoryId.length) return nil;
    [self.lock lock];
    for (NSString *chat in self.memoryItems) {
        for (NSDictionary *d in self.memoryItems[chat]) {
            if ([d[@"memoryId"] isEqualToString:memoryId]) {
                JGPTMemoryItem *m = [JGPTMemoryItem itemWithDictionary:d];
                if (!m.chatID.length) m.chatID = chat;
                [self.lock unlock];
                return m;
            }
        }
    }
    [self.lock unlock];
    return nil;
}

- (NSArray<JGPTMemoryItem *> *)itemsForChatID:(NSString *)chatID {
    if (!chatID.length) return @[];
    [self.lock lock];
    NSArray *out = [self decodeItems:self.memoryItems[chatID] ?: @[] for:chatID];
    [self.lock unlock];
    return out;
}

- (NSArray<JGPTMemoryItem *> *)itemsForChatID:(NSString *)chatID type:(JGPTMemoryType)type {
    NSArray<JGPTMemoryItem *> *all = [self itemsForChatID:chatID];
    NSMutableArray *out = [NSMutableArray array];
    for (JGPTMemoryItem *m in all) if (m.type == type) [out addObject:m];
    return out;
}

- (NSArray<JGPTMemoryItem *> *)itemsForChatID:(NSString *)chatID status:(JGPTMemoryStatus)status {
    NSArray<JGPTMemoryItem *> *all = [self itemsForChatID:chatID];
    NSMutableArray *out = [NSMutableArray array];
    for (JGPTMemoryItem *m in all) if (m.status == status) [out addObject:m];
    return out;
}

- (NSArray<JGPTMemoryItem *> *)itemsForChatID:(NSString *)chatID fromTime:(NSTimeInterval)from toTime:(NSTimeInterval)to {
    NSArray<JGPTMemoryItem *> *all = [self itemsForChatID:chatID];
    NSMutableArray *out = [NSMutableArray array];
    for (JGPTMemoryItem *m in all) {
        NSTimeInterval t = m.occurredAt ? m.occurredAt : m.createdAt;
        if ((!from || t >= from) && (!to || t <= to)) [out addObject:m];
    }
    return out;
}

- (NSArray<JGPTMemoryItem *> *)itemsWithSourceMessageId:(NSString *)messageKey chatID:(NSString *)chatID {
    if (!messageKey.length) return @[];
    NSArray<JGPTMemoryItem *> *all = [self itemsForChatID:chatID];
    NSMutableArray *out = [NSMutableArray array];
    for (JGPTMemoryItem *m in all) {
        if ([m.sourceMessageIds containsObject:messageKey]) [out addObject:m];
    }
    return out;
}

- (NSArray<JGPTMemoryItem *> *)activeItemsForChatID:(NSString *)chatID {
    return [self itemsForChatID:chatID status:JGPTMemoryStatusActive];
}

- (BOOL)applyMemoryOps:(NSArray<JGPTMemoryOp *> *)ops {
    if (!ops.count) return YES;
    [self.lock lock];

    // 先做校验（重复写入保护 + 替代目标必须存在），全通过才真正改内存并落盘，
    // 任何一条校验失败就整体回滚，不做半套写入。
    NSMutableSet *seenInThisBatch = [NSMutableSet set];
    for (JGPTMemoryOp *op in ops) {
        if (op.op == JGPTMemoryOpAdd) {
            if (![op.target.memoryId length]) { JGPTLog(@"[长期记忆] 拒绝新增：memoryId 为空 reason=%@", op.reason); [self.lock unlock]; return NO; }
            if ([seenInThisBatch containsObject:op.target.memoryId]) { JGPTLog(@"[长期记忆] 重复写入被拒：同批内同一 memoryId 出现两次 %@", op.target.memoryId); [self.lock unlock]; return NO; }
            if ([self itemWithId:op.target.memoryId]) { JGPTLog(@"[长期记忆] 重复写入被拒：%@ 已存在", op.target.memoryId); [self.lock unlock]; return NO; }
            [seenInThisBatch addObject:op.target.memoryId];
        }
        if (op.op == JGPTMemoryOpSupersede || op.op == JGPTMemoryOpMarkDisputed) {
            JGPTMemoryItem *existing = [self itemWithId:op.target.memoryId];
            if (!existing) { JGPTLog(@"[长期记忆] 操作失败：目标 %@ 不存在（%@）", op.target.memoryId, op.reason); [self.lock unlock]; return NO; }
        }
    }

    // 校验全过了，真正改
    for (JGPTMemoryOp *op in ops) {
        NSMutableArray *raw = [self.memoryItems[op.target.chatID ?: @""] mutableCopy];
        if (!raw) raw = [NSMutableArray array];
        NSInteger idx = -1;
        for (NSInteger i = 0; i < (NSInteger)raw.count; i++) {
            if ([raw[i][@"memoryId"] isEqual:op.target.memoryId]) { idx = i; break; }
        }
        switch (op.op) {
            case JGPTMemoryOpAdd: {
                NSDictionary *tmp = [op.target dictionaryRepresentation];
                NSMutableDictionary *d = [tmp mutableCopy];
                d[@"memoryId"] = op.target.memoryId;
                [raw addObject:d];
            } break;
            case JGPTMemoryOpUpdate: {
                if (idx >= 0) {
                    NSMutableDictionary *d = [raw[idx] mutableCopy];
                    [d addEntriesFromDictionary:[op.target dictionaryRepresentation]];
                    raw[idx] = d;
                }
            } break;
            case JGPTMemoryOpSupersede: {
                if (idx >= 0) {
                    NSMutableDictionary *d = [raw[idx] mutableCopy];
                    d[@"status"] = @(JGPTMemoryStatusSuperseded);
                    d[@"supersededBy"] = op.replacement.memoryId;
                    d[@"updatedAt"] = @([[NSDate date] timeIntervalSince1970]);
                    raw[idx] = d;
                }
                if (op.replacement.memoryId.length) {
                    NSDictionary *tmp = [op.replacement dictionaryRepresentation];
                    NSMutableDictionary *d = [tmp mutableCopy];
                    [raw addObject:d];
                }
            } break;
            case JGPTMemoryOpMarkDisputed: {
                if (idx >= 0) {
                    NSMutableDictionary *d = [raw[idx] mutableCopy];
                    d[@"status"] = @(JGPTMemoryStatusDisputed);
                    d[@"updatedAt"] = @([[NSDate date] timeIntervalSince1970]);
                    raw[idx] = d;
                }
                if (op.replacement.memoryId.length && ![self itemWithId:op.replacement.memoryId]) {
                    NSDictionary *tmp = [op.replacement dictionaryRepresentation];
                    NSMutableDictionary *d = [tmp mutableCopy];
                    d[@"status"] = @(JGPTMemoryStatusDisputed);
                    [raw addObject:d];
                }
            } break;
        }
        self.memoryItems[op.target.chatID ?: @""] = raw;
        JGPTLog(@"[长期记忆] %@ 会话=%@ 目标=%@ 原因=%@",
                op.op == JGPTMemoryOpAdd ? @"新增" : (op.op == JGPTMemoryOpUpdate ? @"更新" : (op.op == JGPTMemoryOpSupersede ? @"替代" : @"标记争议")),
                op.target.chatID, op.target.memoryId, op.reason);
    }

    [self persistMemoryItems];
    [self.lock unlock];
    return YES;
}

- (void)migrateLegacyNoteForChatID:(NSString *)chatID {
    if (!chatID.length) return;
    JGPTMemoryNote *note = [self noteFor:chatID];
    if (!note) return;

    [self.lock lock];
    NSArray *existing = self.memoryItems[chatID] ?: @[];
    [self.lock unlock];
    // 幂等：如果已经存在来源标记为 "legacy-note" 的记忆，说明这个会话迁移过了，直接返回
    for (JGPTMemoryItem *m in existing) {
        if ([m.sourceMessageIds containsObject:@"legacy-note"]) return;
    }

    // 保守迁移：只迁「看起来像事实」的字段（relation / promises / theirState / about），
    // 不迁 recentSummary（这本来就是模型对近期内容的概括，不是可核实的事实），
    // 全部标成低置信度 + isModelInference=NO 但 confidence 上限 0.6，不自动升级成高置信事实
    NSMutableArray *candidates = [NSMutableArray array];
    void (^addIf)(JGPTMemoryType, NSString *) = ^(JGPTMemoryType t, NSString *content) {
        if (content.length) {
            JGPTMemoryItem *m = [[JGPTMemoryItem alloc] init];
            m.chatID = chatID;
            m.type = t;
            m.content = content;
            m.sourceMessageIds = @[@"legacy-note"];
            m.createdAt = note.updatedAt;
            m.occurredAt = 0; // 旧摘要没有可靠的时间戳，不瞎编
            m.confidence = 0.6; // 保守上限，旧数据一律按"可能过时"处理
            m.isModelInference = NO;
            m.status = JGPTMemoryStatusActive;
            [candidates addObject:m];
        }
    };
    addIf(JGPTMemoryTypeProfile, note.relation);
    addIf(JGPTMemoryTypeProfile, note.about);
    addIf(JGPTMemoryTypeState, note.theirState);
    addIf(JGPTMemoryTypePromise, note.promises);

    if (candidates.count) {
        NSMutableArray *ops = [NSMutableArray array];
        for (JGPTMemoryItem *m in candidates) {
            JGPTMemoryOp *op = [JGPTMemoryOp new];
            op.op = JGPTMemoryOpAdd;
            op.target = m;
            op.reason = @"旧版 JGPTMemoryNote 保守迁移（低置信度，可重复执行）";
            [ops addObject:op];
        }
        [self applyMemoryOps:ops];
    }
}

@end
