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
@property (nonatomic, strong) NSMutableSet<NSString *> *unreadableFiles;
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

- (NSMutableDictionary *)loadDictionary:(NSString *)file {
    NSError *error = nil;
    NSString *path = [self pathFor:file];
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&error];
    BOOL missing = !data && [error.domain isEqual:NSCocoaErrorDomain] && error.code == NSFileReadNoSuchFileError;
    if (missing && [file isEqual:kHistoryFile]) {
        // 旧版可能在删除正式文件后中断；只有正式文件确实不存在时才读旧临时文件。
        data = [NSData dataWithContentsOfFile:[path stringByAppendingPathExtension:@"tmp"] options:0 error:&error];
        missing = !data && [error.domain isEqual:NSCocoaErrorDomain] && error.code == NSFileReadNoSuchFileError;
    }
    if (missing) return [NSMutableDictionary dictionary];
    id value = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&error] : nil;
    BOOL valid = [value isKindOfClass:[NSDictionary class]];
    if (valid) for (NSString *key in value) {
        id record = value[key];
        if ([file isEqual:kMemoryFile]) valid = [record isKindOfClass:[NSDictionary class]];
        else {
            valid = [record isKindOfClass:[NSArray class]];
            if (valid) for (id item in record) if (![item isKindOfClass:[NSDictionary class]]) { valid = NO; break; }
        }
        if (!valid) break;
    }
    if (valid) return [value mutableCopy];
    [self.unreadableFiles addObject:file];
    NSLog(@"[微信 AI 会话分析][存储] %@ 无法读取或结构异常，本次运行保留原文件且停止覆盖（错误 %ld）", file, (long)error.code);
    return [NSMutableDictionary dictionary];
}

- (void)load {
    self.unreadableFiles = [NSMutableSet set];
    self.memory = [self loadDictionary:kMemoryFile];
    self.history = [self loadDictionary:kHistoryFile];
    self.memoryItems = [self loadDictionary:kMemoryItemsFile];
}

- (BOOL)persistDictionary:(NSDictionary *)value file:(NSString *)file {
    if ([self.unreadableFiles containsObject:file]) return NO;
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:value options:0 error:&error];
    BOOL saved = data && [data writeToFile:[self pathFor:file] options:NSDataWritingAtomic error:&error];
    if (!saved) NSLog(@"[微信 AI 会话分析][存储] %@ 写入失败，保留上次落盘版本（错误 %ld）", file, (long)error.code);
    return saved;
}

- (BOOL)persistMemoryItems { return [self persistDictionary:self.memoryItems file:kMemoryItemsFile]; }
- (BOOL)persistMemory { return [self persistDictionary:self.memory file:kMemoryFile]; }
- (BOOL)persistHistory { return [self persistDictionary:self.history file:kHistoryFile]; }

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
    NSDictionary *previous = self.memory[note.wxid];
    self.memory[note.wxid] = [note dictionaryRepresentation];
    if (![self persistMemory]) self.memory[note.wxid] = previous;
    [self.lock unlock];
}

- (BOOL)removeNoteFor:(NSString *)wxid {
    if (!wxid.length) return NO;
    [self.lock lock];
    NSDictionary *previous = self.memory[wxid];
    [self.memory removeObjectForKey:wxid];
    BOOL saved = !previous || [self persistMemory];
    if (!saved) self.memory[wxid] = previous;
    [self.lock unlock];
    return saved;
}

- (BOOL)removeAll {
    [self.lock lock];
    NSMutableDictionary *notes = self.memory, *history = self.history, *items = self.memoryItems;
    self.memory = [NSMutableDictionary dictionary];
    self.history = [NSMutableDictionary dictionary];
    self.memoryItems = [NSMutableDictionary dictionary];
    BOOL notesSaved = [self persistMemory], historySaved = [self persistHistory], itemsSaved = [self persistMemoryItems];
    if (!notesSaved) self.memory = notes;
    if (!historySaved) self.history = history;
    if (!itemsSaved) self.memoryItems = items;
    [self.lock unlock];
    return notesSaved && historySaved && itemsSaved;
}

- (NSArray<JGPTMemoryNote *> *)allNotes {
    [self.lock lock];
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *keys = [NSMutableSet setWithArray:self.memory.allKeys];
    for (NSString *key in self.memoryItems) if ([self.memoryItems[key] count]) [keys addObject:key];
    for (NSString *key in keys) {
        JGPTMemoryNote *n = [JGPTMemoryNote noteWithDictionary:self.memory[key] ?: @{}];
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

// 完整历史（不做窗口裁剪），供「长期记忆提取」「完整分析」这类任务用
- (NSArray<NSDictionary *> *)fullHistoryFor:(NSString *)wxid {
    return [self historyFor:wxid];
}

- (NSArray<NSString *> *)chatIDsWithHistory {
    [self.lock lock];
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    [self.history enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSArray *entries, BOOL *stop) {
        if (key.length && entries.count) [ids addObject:key];
    }];
    [self.lock unlock];
    return [ids sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
}

static NSArray *XMOrderedHistory(NSArray *entries) {
    return [entries sortedArrayWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        double x = JGPTDouble(a[@"timestamp"]), y = JGPTDouble(b[@"timestamp"]);
        if (x <= 0 || !isfinite(x)) x = INFINITY;
        if (y <= 0 || !isfinite(y)) y = INFINITY;
        return x < y ? NSOrderedAscending : (x > y ? NSOrderedDescending : NSOrderedSame);
    }];
}

- (void)appendHistory:(NSArray<NSDictionary *> *)messages for:(NSString *)wxid {
    if (!wxid.length || !messages.count) return;
    [self.lock lock];
    NSArray *previous = self.history[wxid];
    NSMutableArray *cur = [previous mutableCopy] ?: [NSMutableArray array];
    NSMutableSet *seenKeys = [NSMutableSet set];
    for (NSDictionary *entry in cur) {
        NSString *key = JGPTString(entry[@"messageKey"]);
        if (key.length) [seenKeys addObject:key];
    }
    for (NSDictionary *entry in messages) {
        NSString *key = JGPTString(entry[@"messageKey"]);
        if (key.length) {
            if ([seenKeys containsObject:key]) continue;
            [seenKeys addObject:key];
        } else if ([cur.lastObject[@"role"] isEqual:entry[@"role"]] && [cur.lastObject[@"content"] isEqual:entry[@"content"]]) continue;
        [cur addObject:entry];
    }
    if (cur.count != previous.count) {
        self.history[wxid] = XMOrderedHistory(cur);
        if (![self persistHistory]) self.history[wxid] = previous;
    }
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

// 第三阶段 3.2（2.10.6）：整段按时间重排（无时间戳排最后，稳定）。
- (BOOL)resortHistoryFor:(NSString *)wxid {
    if (!wxid.length) return NO;
    [self.lock lock];
    NSArray *cur = self.history[wxid];
    if (!cur.count) { [self.lock unlock]; return NO; }
    NSArray *ordered = [cur sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        double ta = JGPTDouble(a[@"timestamp"]);
        double tb = JGPTDouble(b[@"timestamp"]);
        if (ta == 0 && tb == 0) return NSOrderedSame;
        if (ta == 0) return NSOrderedDescending;
        if (tb == 0) return NSOrderedAscending;
        return ta < tb ? NSOrderedAscending : (ta > tb ? NSOrderedDescending : NSOrderedSame);
    }];
    // 已经有序就不重写（省一次落盘）
    BOOL wasOrdered = YES;
    for (NSUInteger i = 0; i < ordered.count; i++) {
        if (ordered[i] != cur[i]) { wasOrdered = NO; break; } // 对象身份不同 → 顺序变了
    }
    BOOL changed = NO;
    if (!wasOrdered) {
        self.history[wxid] = ordered;
        changed = [self persistHistory];
        if (!changed) self.history[wxid] = cur;
    }
    [self.lock unlock];
    return changed;
}

- (void)clearHistoryFor:(NSString *)wxid {
    if (!wxid.length) return;
    [self.lock lock];
    NSArray *previous = self.history[wxid];
    [self.history removeObjectForKey:wxid];
    if ([self persistHistory]) [self.lastSummary removeObjectForKey:wxid];
    else self.history[wxid] = previous;
    [self.lock unlock];
}

// 第三阶段 3.1：有序批量入库（导出器 / 导入器共用）。
// 1) 入参先按 timestamp 升序排（无时间戳的排最后，稳定排序保持相对顺序）；
// 2) 去重：messageKey 有就按 key 去重（O(n) 用 set），没有才退回 role+content 去重；
// 3) 已有记录按时间戳升序合并（导入的历史一般比实时 hook 存的更早，插在前面）。
- (NSInteger)insertHistoryEntries:(NSArray<NSDictionary *> *)entries for:(NSString *)wxid {
    if (!wxid.length || !entries.count) return 0;
    [self.lock lock];
    NSMutableArray *cur = [self.history[wxid] mutableCopy] ?: [NSMutableArray array];
    NSMutableSet<NSString *> *seenKeys = [NSMutableSet set];
    for (NSDictionary *existing in cur) {
        NSString *ek = JGPTString(existing[@"messageKey"]);
        if (ek.length) [seenKeys addObject:ek];
    }

    // 入参内去重（同一批里同一条消息可能出现两次）
    NSMutableArray *fresh = [NSMutableArray array];
    NSMutableSet *seenInBatch = [NSMutableSet set];
    for (NSDictionary *e in entries) {
        if (![e isKindOfClass:[NSDictionary class]]) continue;
        NSString *mk = JGPTString(e[@"messageKey"]);
        if (mk.length) {
            if ([seenKeys containsObject:mk] || [seenInBatch containsObject:mk]) continue;
            [seenInBatch addObject:mk];
        }
        [fresh addObject:e];
    }
    if (!fresh.count) { [self.lock unlock]; return 0; }

    // 入参按 timestamp 升序（无时间戳的排最后，稳定排序保持原相对顺序）
    NSArray *sorted = [fresh sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        double ta = JGPTDouble(a[@"timestamp"]);
        double tb = JGPTDouble(b[@"timestamp"]);
        if (ta == 0 && tb == 0) return NSOrderedSame;
        if (ta == 0) return NSOrderedDescending;
        if (tb == 0) return NSOrderedAscending;
        return ta < tb ? NSOrderedAscending : (ta > tb ? NSOrderedDescending : NSOrderedSame);
    }];
    for (NSDictionary *e in sorted) {
        if (JGPTString(e[@"messageKey"]).length) [seenKeys addObject:JGPTString(e[@"messageKey"])];
        [cur addObject:e];
    }
    // 第三阶段 3.2（2.10.6）：整段按时间全局重排。
    // 拉取是「从新到旧」一批批 append，会让 history 数组变成时间乱序；
    // 而记忆回填靠「时间上下文」提老事件——乱序喂入会让模型只能提取近期孤立片段。
    // 所以批量入库后把「已有 + 本批」整段按 timestamp 升序重排（无时间戳的排最后），
    // 保证 history[wxid] 始终按时间有序，回填游标（数组下标）= 时间推进。
    NSArray *orderedAll = [cur sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        double ta = JGPTDouble(a[@"timestamp"]);
        double tb = JGPTDouble(b[@"timestamp"]);
        if (ta == 0 && tb == 0) return NSOrderedSame;
        if (ta == 0) return NSOrderedDescending; // 无时间戳排最后
        if (tb == 0) return NSOrderedAscending;
        return ta < tb ? NSOrderedAscending : (ta > tb ? NSOrderedDescending : NSOrderedSame);
    }];
    NSArray *previous = self.history[wxid];
    self.history[wxid] = orderedAll;
    BOOL saved = [self persistHistory];
    if (!saved) self.history[wxid] = previous;
    [self.lock unlock];
    return saved ? (NSInteger)fresh.count : 0;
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

// 记录一条消息进历史（任意类型，不只是文字；内部已带 messageKey 去重，
// 同一条消息经多个 hook 投递也不会重复入库）。entry 的格式见 JGPTWeChat.historyLogEntryFor:
- (void)logHistoryEntry:(NSDictionary *)entry forChat:(NSString *)wxid {
    if (!wxid.length || !entry.count) return;
    [self appendHistory:@[entry] for:wxid];
}

// P3.3：按 messageKey 反查原文（回溯原文 + 验证 ID 是否真实存在）
- (NSArray<NSDictionary *> *)historyEntriesForMessageKeys:(NSArray<NSString *> *)keys chat:(NSString *)wxid {
    if (!wxid.length || !keys.count) return @[];
    [self.lock lock];
    NSArray *cur = self.history[wxid] ?: @[];
    NSMutableSet *want = [NSMutableSet setWithArray:keys];
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *e in cur) {
        NSString *k = JGPTString(e[@"messageKey"]);
        if (k.length && [want containsObject:k]) [out addObject:e];
    }
    [self.lock unlock];
    return out;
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

- (BOOL)deleteItem:(NSString *)memoryId chatID:(NSString *)chatID {
    if (!memoryId.length || !chatID.length) return NO;
    [self.lock lock];
    NSArray *previous = self.memoryItems[chatID];
    NSMutableArray *next = [previous mutableCopy];
    NSUInteger index = [next indexOfObjectPassingTest:^BOOL(NSDictionary *row, NSUInteger idx, BOOL *stop) { return [row[@"memoryId"] isEqual:memoryId]; }];
    if (!next || index == NSNotFound) { [self.lock unlock]; return NO; }
    [next removeObjectAtIndex:index];
    self.memoryItems[chatID] = next;
    BOOL saved = [self persistMemoryItems];
    if (!saved) self.memoryItems[chatID] = previous;
    [self.lock unlock];
    return saved;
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
    NSDictionary *previousItems = [self.memoryItems copy];
    // Keep 操作不改动任何东西，直接跳过（但批注原文已写进 target.annotation，随下面落库一起存）
    NSMutableArray *toApply = [NSMutableArray array];
    for (JGPTMemoryOp *op in ops) {
        if (op.op == JGPTMemoryOpKeep) {
            // 批注原文照记：把 target 的 annotation 字段落库（用 Update 只改 annotation，不动其它字段）
            if (op.target.annotation.length) {
                JGPTMemoryOp *keepOp = [[JGPTMemoryOp alloc] init];
                keepOp.op = JGPTMemoryOpUpdate;
                keepOp.target = op.target; // 同一个对象，只改 annotation 字段
                keepOp.reason = [@"[批注留痕] " stringByAppendingString:op.target.annotation];
                [toApply addObject:keepOp];
            }
            continue;
        }
        [toApply addObject:op];
    }
    ops = toApply;
    if (!ops.count) { [self.lock unlock]; return YES; }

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
            case JGPTMemoryOpKeep:
                // Keep 在前面已被过滤成 Update（只改 annotation），正常不会走到这；
                // 万一走到就是 no-op，不改动任何数据
                break;
        }
        self.memoryItems[op.target.chatID ?: @""] = raw;
        JGPTLog(@"[长期记忆] %@ 会话=%@ 目标=%@ 原因=%@",
                op.op == JGPTMemoryOpAdd ? @"新增" : (op.op == JGPTMemoryOpUpdate ? @"更新" : (op.op == JGPTMemoryOpSupersede ? @"替代" : @"标记争议")),
                op.target.chatID, op.target.memoryId, op.reason);
    }

    if (![self persistMemoryItems]) { self.memoryItems = [previousItems mutableCopy]; [self.lock unlock]; return NO; }
    [self.lock unlock];
    return YES;
}

// 第三阶段 3.2（2.10.3）：分类型计数版。
// 与 applyMemoryOps: 的区别：单条 op 校验失败（memoryId 已存在 / 替代目标缺失）只跳过该条，
// 不把整批打回；resultsOut 按类型累计真实写入数，让「重新提取」能看到"新增 X · 替代 Y · 更新 Z"。
- (BOOL)applyMemoryOps:(NSArray<JGPTMemoryOp *> *)ops
            resultsOut:(NSMutableDictionary<NSString *, NSNumber *> *)resultsOut {
    BOOL allOk = YES;
    if (resultsOut) {
        resultsOut[@"added"] = @0;
        resultsOut[@"updated"] = @0;
        resultsOut[@"superseded"] = @0;
        resultsOut[@"disputed"] = @0;
        resultsOut[@"skipped"] = @0;
    }
    if (!ops.count) return YES;
    [self.lock lock];
    NSDictionary *previousItems = [self.memoryItems copy];
    // 与 applyMemoryOps: 相同：Keep → 有批注转 Update，无批注跳过
    NSMutableArray *toApply = [NSMutableArray array];
    for (JGPTMemoryOp *op in ops) {
        if (op.op == JGPTMemoryOpKeep) {
            if (op.target.annotation.length) {
                JGPTMemoryOp *u = [[JGPTMemoryOp alloc] init];
                u.op = JGPTMemoryOpUpdate; u.target = op.target;
                u.reason = [@"[批注留痕] " stringByAppendingString:op.target.annotation];
                [toApply addObject:u];
            }
            continue;
        }
        [toApply addObject:op];
    }
    ops = toApply;
    if (!ops.count) { [self.lock unlock]; if (resultsOut) resultsOut[@"allOk"] = @1; return YES; }

    NSMutableSet *seenInThisBatch = [NSMutableSet set];
    for (JGPTMemoryOp *op in ops) {
        // 逐条校验；失败的打 skip 标记（不 return NO），继续处理其它
        BOOL ok = YES;
        if (op.op == JGPTMemoryOpAdd) {
            if (![op.target.memoryId length]) ok = NO;
            else if ([seenInThisBatch containsObject:op.target.memoryId]) ok = NO;
            else if ([self itemWithId:op.target.memoryId]) ok = NO;
            if (ok) [seenInThisBatch addObject:op.target.memoryId];
        }
        if (op.op == JGPTMemoryOpSupersede || op.op == JGPTMemoryOpMarkDisputed) {
            if (![self itemWithId:op.target.memoryId]) ok = NO;
        }
        if (ok) {
            // 存储 schema 与现有 persistMemoryItems 一致：memoryItems[chat] -> NSArray<NSDictionary>
            NSMutableArray *list = [self.memoryItems[op.target.chatID ?: @""] mutableCopy];
            if (!list) list = [NSMutableArray array];
            NSInteger idx = -1;
            for (NSInteger i = 0; i < (NSInteger)list.count; i++) {
                if ([list[i][@"memoryId"] isEqual:op.target.memoryId]) { idx = i; break; }
            }
            switch (op.op) {
                case JGPTMemoryOpAdd: {
                    NSMutableDictionary *d = [[op.target dictionaryRepresentation] mutableCopy];
                    d[@"memoryId"] = op.target.memoryId;
                    [list addObject:d];
                    if (resultsOut) resultsOut[@"added"] = @(resultsOut[@"added"].integerValue + 1);
                } break;
                case JGPTMemoryOpUpdate: {
                    if (idx >= 0) {
                        NSMutableDictionary *d = [list[idx] mutableCopy];
                        [d addEntriesFromDictionary:[op.target dictionaryRepresentation]];
                        list[idx] = d;
                    } else {
                        // 目标不存在时，Update 降级为新增（保留数据，不静默丢）
                        NSMutableDictionary *d = [[op.target dictionaryRepresentation] mutableCopy];
                        d[@"memoryId"] = op.target.memoryId;
                        [list addObject:d];
                    }
                    if (resultsOut) resultsOut[@"updated"] = @(resultsOut[@"updated"].integerValue + 1);
                } break;
                case JGPTMemoryOpSupersede: {
                    if (idx >= 0) {
                        NSMutableDictionary *d = [list[idx] mutableCopy];
                        d[@"status"] = @(JGPTMemoryStatusSuperseded);
                        d[@"supersededBy"] = op.replacement.memoryId;
                        d[@"updatedAt"] = @([[NSDate date] timeIntervalSince1970]);
                        list[idx] = d;
                    }
                    if (op.replacement.memoryId.length && ![self itemWithId:op.replacement.memoryId]) {
                        NSMutableDictionary *d = [[op.replacement dictionaryRepresentation] mutableCopy];
                        d[@"memoryId"] = op.replacement.memoryId;
                        [list addObject:d];
                    }
                    if (resultsOut) resultsOut[@"superseded"] = @(resultsOut[@"superseded"].integerValue + 1);
                } break;
                case JGPTMemoryOpMarkDisputed: {
                    if (idx >= 0) {
                        NSMutableDictionary *d = [list[idx] mutableCopy];
                        d[@"status"] = @(JGPTMemoryStatusDisputed);
                        d[@"updatedAt"] = @([[NSDate date] timeIntervalSince1970]);
                        list[idx] = d;
                    }
                    if (op.replacement.memoryId.length && ![self itemWithId:op.replacement.memoryId]) {
                        NSMutableDictionary *d = [[op.replacement dictionaryRepresentation] mutableCopy];
                        d[@"memoryId"] = op.replacement.memoryId;
                        d[@"status"] = @(JGPTMemoryStatusDisputed);
                        [list addObject:d];
                    }
                    if (resultsOut) resultsOut[@"disputed"] = @(resultsOut[@"disputed"].integerValue + 1);
                } break;
                case JGPTMemoryOpKeep: break;
            }
            self.memoryItems[op.target.chatID ?: @""] = list;
        } else {
            if (resultsOut) resultsOut[@"skipped"] = @(resultsOut[@"skipped"].integerValue + 1);
            allOk = NO;
            JGPTLog(@"[长期记忆] 跳过 1 条（校验未过）op=%ld chat=%@ 目标=%@",
                    (long)op.op, op.target.chatID, op.target.memoryId);
        }
    }
    if (![self persistMemoryItems]) { self.memoryItems = [previousItems mutableCopy]; [self.lock unlock]; return NO; }
    [self.lock unlock];
    if (resultsOut) resultsOut[@"allOk"] = @(allOk ? 1 : 0);
    return allOk;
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
