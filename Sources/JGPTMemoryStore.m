#import "JGPTMemoryStore.h"
#import "JGPTCommon.h"
#import <CommonCrypto/CommonDigest.h>
#if TARGET_OS_IPHONE
#import "JGPTWeChat.h"
#endif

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
- (NSDictionary *)storedRowForID:(NSString *)memoryId;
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
    for (NSString *key in self.memoryItems) if ([self decodeItems:self.memoryItems[key] for:key].count) [keys addObject:key];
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
#if TARGET_OS_IPHONE
    return [self historyFor:wxid account:[JGPTWeChat.shared selfWxid] includeUnbound:YES];
#else
    if (!wxid.length) return @[];
    [self.lock lock]; NSArray *a = self.history[wxid] ?: @[]; [self.lock unlock]; return a;
#endif
}

- (NSArray<NSDictionary *> *)historyFor:(NSString *)wxid account:(NSString *)account includeUnbound:(BOOL)includeUnbound {
    if (!wxid.length) return @[];
    [self.lock lock]; NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *row in self.history[wxid] ?: @[]) {
        NSString *owner = JGPTString(row[@"accountID"]);
        if ((account.length && [owner isEqual:account]) || (!owner.length && includeUnbound)) [out addObject:row];
    }
    [self.lock unlock]; return out;
}

- (BOOL)historyHasUnverifiedAccountForChat:(NSString *)wxid account:(NSString *)account {
    if (!account.length || !wxid.length) return YES;
    [self.lock lock]; BOOL unverified = NO;
    for (NSDictionary *row in self.history[wxid] ?: @[]) if (![JGPTString(row[@"accountID"]) isEqual:account]) { unverified = YES; break; }
    [self.lock unlock]; return unverified;
}

// 完整历史（不做窗口裁剪），供「长期记忆提取」「完整分析」这类任务用
+ (NSString *)extractionIdentityForEntry:(NSDictionary *)entry {
    NSString *key=JGPTString(entry[@"messageKey"]), *account=JGPTString(entry[@"accountID"]);
    if (!key.length || !account.length) return nil;
    NSMutableDictionary *source=[NSMutableDictionary dictionary];
    for (NSString *field in @[@"messageKey",@"accountID",@"senderID",@"directionVerified",@"role",@"timestamp",@"content"]) if (entry[field]) source[field]=entry[field];
    NSData *data=[NSJSONSerialization dataWithJSONObject:source options:NSJSONWritingSortedKeys error:nil];
    if (!data || data.length>UINT32_MAX) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH]; CC_SHA256(data.bytes,(CC_LONG)data.length,digest);
    NSMutableString *hex=[NSMutableString stringWithCapacity:64];
    for (NSUInteger i=0;i<CC_SHA256_DIGEST_LENGTH;i++) [hex appendFormat:@"%02x",digest[i]];
    return hex;
}
+ (NSDictionary *)nextExtractionBatch:(NSArray<NSDictionary *> *)history processed:(NSSet<NSString *> *)processed maxMessages:(NSUInteger)maxMessages characterBudget:(NSUInteger)budget {
    NSMutableArray *entries=[NSMutableArray array], *identities=[NSMutableArray array];
    NSMutableSet *seenKeys=[NSMutableSet set]; NSUInteger used=0;
    // 先校验全局标识唯一，避免分批后把冲突的 ID 当成两个可靠来源。
    for (NSDictionary *entry in history) {
        NSString *key=JGPTString(entry[@"messageKey"]);
        if (!key.length || [seenKeys containsObject:key]) return nil;
        [seenKeys addObject:key];
    }
    for (NSDictionary *entry in history) {
        NSString *identity=[self extractionIdentityForEntry:entry]; if (!identity) return nil;
        if ([processed containsObject:identity]) continue;
        NSUInteger cost=JGPTString(entry[@"content"]).length+256;
        if (cost>budget && !entries.count) return nil; // 不截断或跳过超长证据
        if (entries.count>=maxMessages || cost>budget-used) break;
        [entries addObject:entry]; [identities addObject:identity]; used+=cost;
    }
    return @{ @"entries":entries, @"identities":identities };
}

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

// 只凭稳定标识合并；不使用相同正文、角色或时间猜测同一消息。
static NSSet *XMHistoryKeys(NSDictionary *entry) {
    NSMutableSet *keys = [NSMutableSet set];
    NSString *key = JGPTString(entry[@"messageKey"]);
    if (key.length) [keys addObject:key];
    if ([entry[@"messageAliases"] isKindOfClass:NSArray.class]) {
        for (id alias in entry[@"messageAliases"]) if ([alias isKindOfClass:NSString.class] && [alias length]) [keys addObject:alias];
    }
    return keys;
}

static BOOL XMHistoryCompatible(NSDictionary *a, NSDictionary *b) {
    NSString *accountA = JGPTString(a[@"accountID"]), *accountB = JGPTString(b[@"accountID"]);
    if (![(accountA ?: @"") isEqualToString:(accountB ?: @"")]) return NO;
    for (NSString *field in @[@"senderID", @"receiverID", @"content", @"serverMessageID", @"localMessageID"]) {
        NSString *x = JGPTString(a[field]), *y = JGPTString(b[field]);
        if (x.length && y.length && ![x isEqual:y]) return NO;
    }
    double x = JGPTDouble(a[@"timestamp"]), y = JGPTDouble(b[@"timestamp"]);
    return !(x > 0 && y > 0 && x != y);
}

- (void)appendHistory:(NSArray<NSDictionary *> *)messages for:(NSString *)wxid {
    [self insertHistoryEntries:messages for:wxid];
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
    NSArray *previous = self.history[wxid];
    NSMutableArray *cur = [previous mutableCopy] ?: [NSMutableArray array];
    NSMutableDictionary<NSArray *, NSMutableIndexSet *> *index = [NSMutableDictionary dictionary];
    void (^indexEntry)(NSDictionary *, NSUInteger) = ^(NSDictionary *entry, NSUInteger pos) {
        for (NSString *key in XMHistoryKeys(entry)) {
            NSArray *identity = @[JGPTString(entry[@"accountID"]) ?: @"", key];
            if (!index[identity]) index[identity] = [NSMutableIndexSet indexSet];
            [index[identity] addIndex:pos];
        }
    };
    for (NSUInteger i = 0; i < cur.count; i++) indexEntry(cur[i], i);
    NSInteger inserted = 0;
    BOOL changed = NO;
    for (id raw in entries) {
        if (![raw isKindOfClass:NSDictionary.class]) continue;
        NSMutableDictionary *entry = [raw mutableCopy];
        // 没有稳定来源 ID 的消息使用唯一的本地记载 ID，保留每次观测。
        if (!JGPTString(entry[@"messageKey"]).length) entry[@"messageKey"] = [@"obs-" stringByAppendingString:NSUUID.UUID.UUIDString];
        NSMutableIndexSet *matches = [NSMutableIndexSet indexSet];
        for (NSString *key in XMHistoryKeys(entry)) {
            NSArray *identity = @[JGPTString(entry[@"accountID"]) ?: @"", key];
            if (index[identity]) [matches addIndexes:index[identity]];
        }
        NSMutableIndexSet *compatible = [NSMutableIndexSet indexSet];
        [matches enumerateIndexesUsingBlock:^(NSUInteger pos, BOOL *stop) {
            if (XMHistoryCompatible(cur[pos], entry)) [compatible addIndex:pos];
        }];
        if (compatible.count == 1 && matches.count == 1) {
            NSUInteger pos = compatible.firstIndex;
            NSDictionary *old = cur[pos];
            NSMutableDictionary *merged = [old mutableCopy];
            for (NSString *field in entry) {
                if ([field isEqual:@"messageKey"] || [field isEqual:@"messageAliases"]) continue;
                if (!merged[field] || merged[field] == NSNull.null) merged[field] = entry[field];
            }
            NSMutableSet *aliases = [XMHistoryKeys(old) mutableCopy];
            [aliases unionSet:XMHistoryKeys(entry)];
            NSString *oldKey = JGPTString(old[@"messageKey"]); if (oldKey.length) [aliases removeObject:oldKey];
            if (aliases.count) merged[@"messageAliases"] = [aliases.allObjects sortedArrayUsingSelector:@selector(compare:)];
            if (![merged isEqual:old]) { cur[pos] = merged; indexEntry(merged, pos); changed = YES; }
            continue;
        }
        // 标识冲突或多个候选不能安全合并，保留证据；原生标识留在别名中。
        if (matches.count) {
            entry[@"messageAliases"] = [XMHistoryKeys(entry).allObjects sortedArrayUsingSelector:@selector(compare:)];
            entry[@"messageKey"] = [@"obs-" stringByAppendingString:NSUUID.UUID.UUIDString];
            entry[@"identityConflict"] = @YES;
        }
        [cur addObject:entry]; indexEntry(entry, cur.count - 1); inserted++; changed = YES;
    }
    if (changed) {
        self.history[wxid] = XMOrderedHistory(cur);
        if (![self persistHistory]) { self.history[wxid] = previous; inserted = 0; }
    }
    [self.lock unlock];
    return inserted;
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
    NSArray *cur = [self historyFor:wxid];
    NSMutableSet *want = [NSMutableSet setWithArray:keys];
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *e in cur) {
        if ([XMHistoryKeys(e) intersectsSet:want]) [out addObject:e];
    }
    [self.lock unlock];
    return out;
}

- (BOOL)hasCompleteSourcesForItem:(JGPTMemoryItem *)item {
    if (!item.chatID.length || ![item.sourceMessageIds isKindOfClass:[NSArray class]] || !item.sourceMessageIds.count) return NO;
    [self.lock lock];
    BOOL verified = YES;
    if ([[self storedRowForID:item.memoryId][@"removedAt"] doubleValue] > 0) { [self.lock unlock]; return NO; }
    for (id key in item.sourceMessageIds) {
        if (![key isKindOfClass:[NSString class]] || ![key length]) { verified = NO; break; }
        NSArray *matches = [self historyEntriesForMessageKeys:@[key] chat:item.chatID];
        if (matches.count != 1) { verified = NO; break; }
        NSString *owner = JGPTString(matches.firstObject[@"accountID"]) ?: @"";
        if (![owner isEqual:item.accountID ?: @""]) { verified = NO; break; }
        if ([key isEqual:item.primarySourceId] && !item.isModelInference && (![matches.firstObject[@"directionVerified"] isEqual:@YES] || ![matches.firstObject[@"senderID"] isEqual:item.subjectID] || JGPTDouble(matches.firstObject[@"timestamp"]) != item.evidenceTime)) { verified=NO; break; }
    }
    if (item.primarySourceId.length && ![item.sourceMessageIds containsObject:item.primarySourceId]) verified=NO;
    [self.lock unlock];
    return verified;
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

// 有效期仅改变读取视图，不覆写用户存储中的历史状态。
static void XMApplyEffectiveStatus(JGPTMemoryItem *m) {
    if (m.status == JGPTMemoryStatusActive && m.validUntil > 0 && m.validUntil <= NSDate.date.timeIntervalSince1970) m.status = JGPTMemoryStatusExpired;
}

- (NSArray<JGPTMemoryItem *> *)decodeItems:(NSArray *)raw for:(NSString *)chatID {
    if (!raw.count) return @[];
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *d in raw) {
        if (![d isKindOfClass:[NSDictionary class]] || [d[@"removedAt"] doubleValue] > 0) continue;
        JGPTMemoryItem *m = [JGPTMemoryItem itemWithDictionary:d];
        if (!m.chatID.length) m.chatID = chatID;
        XMApplyEffectiveStatus(m);
        [out addObject:m];
    }
    return out;
}

// 只在写锁保护下调用；删除标记仍占用原 ID，旧回调不能重新利用它。
- (NSDictionary *)storedRowForID:(NSString *)memoryId {
    if (!memoryId.length) return nil;
    for (NSString *chat in self.memoryItems) {
        for (NSDictionary *row in self.memoryItems[chat]) if ([row[@"memoryId"] isEqual:memoryId]) return row;
    }
    return nil;
}

- (JGPTMemoryItem *)itemWithId:(NSString *)memoryId {
    if (!memoryId.length) return nil;
    [self.lock lock];
    NSDictionary *row = [self storedRowForID:memoryId];
    JGPTMemoryItem *result = nil;
    if (row && [row[@"removedAt"] doubleValue] <= 0) {
        result = [JGPTMemoryItem itemWithDictionary:row];
        XMApplyEffectiveStatus(result);
        if (!result.chatID.length) for (NSString *chat in self.memoryItems) {
            if ([self.memoryItems[chat] containsObject:row]) { result.chatID = chat; break; }
        }
    }
    [self.lock unlock];
    return result;
}

- (BOOL)deleteItem:(NSString *)memoryId chatID:(NSString *)chatID {
    if (!memoryId.length || !chatID.length) return NO;
    [self.lock lock];
    NSArray *previous = self.memoryItems[chatID];
    NSMutableArray *next = [previous mutableCopy];
    NSUInteger index = [next indexOfObjectPassingTest:^BOOL(NSDictionary *row, NSUInteger idx, BOOL *stop) { return [row[@"memoryId"] isEqual:memoryId]; }];
    if (!next || index == NSNotFound) { [self.lock unlock]; return NO; }
    if ([next[index][@"removedAt"] doubleValue] > 0) { [self.lock unlock]; return YES; }
    // 仅在用户显式删除条目时创建保留记录；消息及原记忆内容不被清空。
    // 即使回退旧版本，状态也不会重新成为 active。
    NSMutableDictionary *removed = [next[index] mutableCopy];
    removed[@"removedPreviousStatus"] = removed[@"status"] ?: @(JGPTMemoryStatusActive);
    removed[@"removedAt"] = @(NSDate.date.timeIntervalSince1970);
    removed[@"status"] = @(JGPTMemoryStatusExpired);
    next[index] = removed;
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

// 替代操作必须作用于同会话中仍可修改的目标。明确的自动版本变更还需校验最新存储状态。
static BOOL XMValidReplacement(JGPTMemoryOp *op, JGPTMemoryItem *current) {
    JGPTMemoryItem *next = op.replacement;
    if (!current || ![current.chatID isEqual:op.target.chatID] || !next.memoryId.length ||
        ![next.chatID isEqual:current.chatID] || [next.memoryId isEqual:current.memoryId]) return NO;
    if (next.targetMemoryId.length) {
        return [next.targetMemoryId isEqual:current.memoryId] && current.status == JGPTMemoryStatusActive &&
            [(next.accountID ?: @"") isEqual:(current.accountID ?: @"")] && next.type == current.type && !next.isModelInference && !current.isModelInference &&
            next.subjectID.length && [next.subjectID isEqual:current.subjectID] &&
            current.evidenceTime > 0 && next.evidenceTime > current.evidenceTime;
    }
    return YES; // 现有人工批注契约
}

// 在写锁内再次确认，以覆盖同批、并发及回填重放；保留全部旧版本。
static BOOL XMStoredReplay(NSArray *rows, JGPTMemoryItem *item) {
    if (!item.sourceMessageIds.count || !item.content.length) return NO;
    NSSet *sources = [NSSet setWithArray:item.sourceMessageIds];
    for (NSDictionary *row in rows) {
        JGPTMemoryItem *old = [JGPTMemoryItem itemWithDictionary:row];
        if (old.type == item.type && old.isModelInference == item.isModelInference &&
            [(old.accountID ?: @"") isEqual:(item.accountID ?: @"")] && [(old.subjectID ?: @"") isEqual:(item.subjectID ?: @"")] && [old.content isEqual:item.content] && old.sourceMessageIds.count &&
            [sources isEqual:[NSSet setWithArray:old.sourceMessageIds]]) return YES;
    }
    return NO;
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
            if ([self storedRowForID:op.target.memoryId]) { JGPTLog(@"[长期记忆] 重复写入被拒：%@ 已存在", op.target.memoryId); [self.lock unlock]; return NO; }
            [seenInThisBatch addObject:op.target.memoryId];
        }
        if (op.op == JGPTMemoryOpUpdate && ![[self itemWithId:op.target.memoryId].chatID isEqual:op.target.chatID]) { [self.lock unlock]; return NO; }
        if (op.op == JGPTMemoryOpSupersede || op.op == JGPTMemoryOpMarkDisputed) {
            if (XMStoredReplay(self.memoryItems[op.target.chatID ?: @""], op.replacement)) continue;
            JGPTMemoryItem *existing = [self itemWithId:op.target.memoryId];
            BOOL priorInBatch=[seenInThisBatch containsObject:op.target.memoryId];
            if ((!priorInBatch && !XMValidReplacement(op, existing)) || !op.replacement.memoryId.length || [seenInThisBatch containsObject:op.replacement.memoryId] || [self storedRowForID:op.replacement.memoryId]) { JGPTLog(@"[长期记忆] 操作失败：目标 %@ 不存在（%@）", op.target.memoryId, op.reason); [self.lock unlock]; return NO; }
            [seenInThisBatch addObject:op.replacement.memoryId];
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
        if ((op.op == JGPTMemoryOpSupersede || op.op == JGPTMemoryOpMarkDisputed) && XMStoredReplay(raw, op.replacement)) continue;
        if ((op.op == JGPTMemoryOpSupersede || op.op == JGPTMemoryOpMarkDisputed) &&
            (!XMValidReplacement(op, [self itemWithId:op.target.memoryId]) || [self storedRowForID:op.replacement.memoryId])) {
            self.memoryItems = [previousItems mutableCopy]; [self.lock unlock]; return NO;
        }
        switch (op.op) {
            case JGPTMemoryOpAdd: {
                if (XMStoredReplay(raw, op.target)) break;
                NSDictionary *tmp = [op.target dictionaryRepresentation];
                NSMutableDictionary *d = [tmp mutableCopy];
                d[@"memoryId"] = op.target.memoryId;
                // 有效期校验：显式 validUntil <= 显式 occurredAt 是非法组合，拒绝写入
                if ([d[@"validUntil"] doubleValue] > 0 && [d[@"occurredAt"] doubleValue] > 0 && [d[@"validUntil"] doubleValue] <= [d[@"occurredAt"] doubleValue]) {
                    JGPTLog(@"[长期记忆] 拒绝写入：validUntil(%.0f) <= occurredAt(%.0f) 非法组合 memoryId=%@",
                            [d[@"validUntil"] doubleValue], [d[@"occurredAt"] doubleValue], op.target.memoryId);
                    [self.lock unlock]; return NO;
                }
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
                if (op.replacement.memoryId.length && ![self storedRowForID:op.replacement.memoryId]) {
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
            else if ([self storedRowForID:op.target.memoryId]) ok = NO;
            if (ok) [seenInThisBatch addObject:op.target.memoryId];
        }
        if (op.op == JGPTMemoryOpUpdate && ![[self itemWithId:op.target.memoryId].chatID isEqual:op.target.chatID]) ok = NO;
        if (op.op == JGPTMemoryOpSupersede || op.op == JGPTMemoryOpMarkDisputed) {
            NSArray *rows = self.memoryItems[op.target.chatID ?: @""];
            if (XMStoredReplay(rows, op.replacement)) continue;
            if (!XMValidReplacement(op, [self itemWithId:op.target.memoryId]) || [self storedRowForID:op.replacement.memoryId]) ok = NO;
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
                    if (XMStoredReplay(list, op.target)) break;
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
                    if (op.replacement.memoryId.length && ![self storedRowForID:op.replacement.memoryId]) {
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
                    if (op.replacement.memoryId.length && ![self storedRowForID:op.replacement.memoryId]) {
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
    if (![self persistMemoryItems]) {
        self.memoryItems = [previousItems mutableCopy];
        if (resultsOut) {
            for (NSString *key in @[@"added", @"updated", @"superseded", @"disputed"]) resultsOut[key] = @0;
            resultsOut[@"allOk"] = @0;
            resultsOut[@"writeFailed"] = @1;
        }
        [self.lock unlock]; return NO;
    }
    [self.lock unlock];
    if (resultsOut) resultsOut[@"allOk"] = @(allOk ? 1 : 0);
    return allOk;
}

- (void)migrateLegacyNoteForChatID:(NSString *)chatID {
    if (!chatID.length) return;
    JGPTMemoryNote *note = [self noteFor:chatID];
    if (!note) return;

    [self.lock lock];
    NSArray *existing = [self itemsForChatID:chatID];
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
            m.status = JGPTMemoryStatusDisputed; // 摘要无可验证原文，不进入当前事实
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
