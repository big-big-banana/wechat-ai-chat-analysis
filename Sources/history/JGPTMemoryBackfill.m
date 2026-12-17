#import "JGPTMemoryBackfill.h"
#import "JGPTMemoryStore.h"
#import "JGPTMemoryExtractor.h"
#import "JGPTMemoryResolver.h"
#import "JGPTConfig.h"
#import "JGPTCommon.h"

// 每批最多消息条数（初始 200；Token 预算超时会进一步拆小）
static const NSInteger kDefaultBatchSize = 200;
// 单批 Token 估算上限（粗略：中文 1 字≈1.5 token；超出就拆批，不硬顶总历史条数）
static const NSInteger kDefaultTokenBudget = 12000;
// 回填运行日志：每批记「喂了几条 / 模型返回几个候选 / 分类型 op / 实际新增 / 耗时ms / 累计added」，
// 落 memory_backfill_run.json，供诊断判断“到底是模型没跑、返回空、还是全归并成替代”。
static NSString * const kBackfillRunFile = @"memory_backfill_run.json";
static void XMLogBackfillRun(NSString *chat, NSInteger done, NSInteger total,
                             NSInteger fedCount, NSInteger candidates,
                             NSDictionary *counts, int32_t elapsedMs, BOOL finished, BOOL cancelled, NSString *errDesc) {
    @try {
        NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/WeChatAIAnalysis"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *path = [dir stringByAppendingPathComponent:kBackfillRunFile];
        NSMutableArray *arr = [NSMutableArray array];
        NSData *old = [NSData dataWithContentsOfFile:path];
        if (old.length) { id p = [NSJSONSerialization JSONObjectWithData:old options:0 error:nil]; if ([p isKindOfClass:[NSArray class]]) [arr setArray:p]; }
        [arr insertObject:@{
            @"chat": chat ?: @"", @"ts": @((long)[[NSDate date] timeIntervalSince1970]),
            @"done": @(done), @"total": @(total),
            @"fed": @(fedCount), @"cands": @(candidates),
            @"added": counts[@"added"] ?: @0, @"updated": counts[@"updated"] ?: @0,
            @"superseded": counts[@"superseded"] ?: @0, @"disputed": counts[@"disputed"] ?: @0,
            @"ms": @(elapsedMs), @"finished": finished ? @1 : @0, @"cancelled": cancelled ? @1 : @0,
            @"err": errDesc ?: @"",
        } atIndex:0];
        if (arr.count > 400) [arr setArray:[arr subarrayWithRange:NSMakeRange(0, 400)]];
        NSData *out = [NSJSONSerialization dataWithJSONObject:arr options:0 error:nil];
        [out writeToFile:path atomically:YES];
    } @catch (__unused NSException *e) {}
}

// 手动回填的水位文件（与自动提取的节流状态完全独立，互不覆盖）
static NSString * const kBackfillFile = @"memory_backfill.json";

static NSInteger XMTokenEstimate(NSString *s) {
    if (!s.length) return 0;
    return (NSInteger)(s.length * 1.5);
}
static NSInteger XMBatchTokenEstimate(NSArray *msgs) {
    NSInteger t = 0;
    for (NSDictionary *m in msgs) t += XMTokenEstimate(JGPTString(m[@"content"])) + 4;
    return t;
}
// 暂停/取消控制位（跨线程，@synchronized 保护）
static NSMutableDictionary *XMPausedCtl(void) {
    static NSMutableDictionary *m; static dispatch_once_t t;
    dispatch_once(&t, ^{ m = [NSMutableDictionary dictionary]; });
    return m;
}
static NSMutableDictionary *XMCancelCtl(void) {
    static NSMutableDictionary *m; static dispatch_once_t t;
    dispatch_once(&t, ^{ m = [NSMutableDictionary dictionary]; });
    return m;
}
static BOOL XMCtlBool(NSMutableDictionary *ctl, NSString *k) {
    @synchronized (ctl) {
        id v = ctl[k];
        return [v isKindOfClass:[NSNumber class]] && [(NSNumber *)v boolValue];
    }
}
static void XMCtlSet(NSMutableDictionary *ctl, NSString *k, BOOL on) {
    @synchronized (ctl) {
        if (on) ctl[k] = @YES;
        else [ctl removeObjectForKey:k];
    }
}

@interface JGPTMemoryBackfill ()
@property (nonatomic, strong) NSMutableDictionary *water;   // chat -> {state, cursor}
@property (nonatomic, strong) NSMutableDictionary *running; // chat -> ctrl token
@property (nonatomic, strong) NSRecursiveLock *lock;
// 2.10.7：每任务运行统计（ETA / token 累计 / 日期范围）
@property (nonatomic, strong) NSMutableDictionary *taskStart;   // chat -> NSNumber(epoch1970)
@property (nonatomic, strong) NSMutableDictionary *taskTokens;  // chat -> 累计 token 估算
@property (nonatomic, strong) NSMutableDictionary *taskAvgMs;   // chat -> 已完成批平均耗时(ms)
@property (nonatomic, strong) NSMutableDictionary *taskBatches; // chat -> 已完成批数
@end

@implementation JGPTMemoryBackfill

+ (instancetype)shared {
    static JGPTMemoryBackfill *s; static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[JGPTMemoryBackfill alloc] init]; });
    return s;
}

+ (NSMutableDictionary *)initialCounts {
    return [NSMutableDictionary dictionaryWithObjectsAndKeys:
            @0, @"added", @0, @"updated", @0, @"superseded", @0, @"disputed", @0, @"skipped", nil];
}

- (instancetype)init {
    if (self = [super init]) {
        _lock = [[NSRecursiveLock alloc] init];
        _running = [NSMutableDictionary dictionary];
        _water = [self loadWater] ? [[self loadWater] mutableCopy] : [NSMutableDictionary dictionary];
    }
    return self;
}

- (NSString *)dir {
    NSString *base = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/WeChatAIAnalysis"];
    [[NSFileManager defaultManager] createDirectoryAtPath:base withIntermediateDirectories:YES attributes:nil error:nil];
    return base;
}
- (NSDictionary *)loadWater {
    NSData *d = [NSData dataWithContentsOfFile:[[self dir] stringByAppendingPathComponent:kBackfillFile]];
    NSDictionary *m = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    return [m isKindOfClass:[NSDictionary class]] ? [m mutableCopy] : [NSMutableDictionary dictionary];
}
- (void)persistWater {
    NSData *d = [NSJSONSerialization dataWithJSONObject:self.water options:0 error:nil];
    [d writeToFile:[[self dir] stringByAppendingPathComponent:kBackfillFile] atomically:YES];
}

#pragma mark - 查询

- (JGPTBackfillState)stateForChat:(NSString *)chat {
    [self.lock lock];
    JGPTBackfillState s = (JGPTBackfillState)[(id)self.water[chat][@"state"] integerValue];
    BOOL running = (self.running[chat] != nil);
    [self.lock unlock];
    if (!running && s == JGPTBackfillStateRunning) s = JGPTBackfillStatePaused; // 异常退出后归一
    return s;
}

// 游标：0-based 下标 = 下一条待处理消息在 history 数组里的位置（断点续跑锚点）
- (NSInteger)cursorForChat:(NSString *)chat {
    [self.lock lock];
    NSInteger c = [(id)self.water[chat][@"cursor"] integerValue];
    [self.lock unlock];
    return c;
}

- (NSInteger)batchesDoneForChat:(NSString *)chat {
    return [self cursorForChat:chat];
}

- (NSInteger)totalBatchesForChat:(NSString *)chat {
    return (NSInteger)[[JGPTMemoryStore shared] historyFor:chat].count;
}

#pragma mark - 启动 / 暂停 / 取消

- (void)startForChat:(NSString *)chat
              progress:(JGPTBackfillBatchBlock)progressBlock
            completion:(JGPTBackfillFinishBlock)completion {
    [self startForChat:chat batchSize:kDefaultBatchSize tokenBudget:kDefaultTokenBudget
              progress:progressBlock completion:completion];
}

- (void)startForChat:(NSString *)chat
            batchSize:(NSInteger)batchSize
           tokenBudget:(NSInteger)tokenBudget
              progress:(JGPTBackfillBatchBlock)progressBlock
            completion:(JGPTBackfillFinishBlock)completion {
    NSMutableDictionary *zc = [JGPTMemoryBackfill initialCounts];
    if (!chat.length) { if (completion) completion(chat, zc, YES, NO, nil); return; }
    if (![JGPTConfig shared].memoryEnabled) {
        if (completion) completion(chat, zc, YES, NO,
            [NSError errorWithDomain:@"JGPTBackfill" code:1
             userInfo:@{NSLocalizedDescriptionKey:@"记忆开关未开启"}]);
        return;
    }
    // 白名单闸门：空白名单=不限制；非空时未授权会话一律拒绝，不静默跑
    if (![[JGPTConfig shared] isMemoryExtractAllowed:chat]) {
        if (completion) completion(chat, zc, YES, NO,
            [NSError errorWithDomain:@"JGPTBackfill" code:3
             userInfo:@{NSLocalizedDescriptionKey:@"该会话未加入记忆提取白名单（设置页可管理）"}]);
        return;
    }
    [self.lock lock];
    if (self.running[chat]) {
        [self.lock unlock];
        if (completion) completion(chat, zc, NO, NO,
            [NSError errorWithDomain:@"JGPTBackfill" code:2
             userInfo:@{NSLocalizedDescriptionKey:@"该会话已有回填任务在跑"}]);
        return;
    }
    NSObject *ctrl = [NSObject new];
    self.running[chat] = ctrl;
    XMCtlSet(XMPausedCtl(), chat, NO);
    XMCtlSet(XMCancelCtl(), chat, NO);
    self.water[chat] = @{ @"state": @(JGPTBackfillStateRunning), @"cursor": @([self cursorForChat:chat]) };
    [self persistWater];
    [self.lock unlock];

    NSInteger bs = batchSize > 0 ? batchSize : kDefaultBatchSize;
    NSInteger tb = tokenBudget > 0 ? tokenBudget : kDefaultTokenBudget;
    JGPTMemoryStore *store = [JGPTMemoryStore shared];
    // 第三阶段 3.2（2.10.6）：回填前先把该会话历史按时间重排（修复早期「从新到旧 append
    // 导致数组乱序」的问题），这样「数组下标 = 时间位置」，模型每批拿到的是连续时间线，
    // 老的关键事件有了上下文、能被提取出来，记忆不再"停留近期"。
    // 重排后旧的数组下标水位作废：若本次是「从头全量」（cursor==0）保持 0；
    // 若是续跑（cursor>0）且库刚被重排过，续跑锚点会偏，所以重排发生就强制从头再跑一次。
    BOOL resort = [store resortHistoryFor:chat];
    NSArray *raw = [store historyFor:chat];
    NSInteger total = (NSInteger)raw.count;
    NSInteger startCursor = [self cursorForChat:chat];
    if (resort && startCursor > 0) {
        startCursor = 0; // 库被重排，旧下标水位不可信，从头全量
    }
    NSMutableDictionary *counts = [JGPTMemoryBackfill initialCounts];
    // 2.10.7：从头全量时重置本任务运行统计；续跑保留累计
    if (startCursor == 0) {
        [self.lock lock];
        self.taskStart[chat] = @([[NSDate date] timeIntervalSince1970]);
        self.taskTokens[chat] = @0;
        self.taskAvgMs[chat] = @0;
        self.taskBatches[chat] = @0;
        [self.lock unlock];
    }

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        if (startCursor >= total) {
            [self finishLoop:chat ctrl:ctrl done:total total:total
                    finished:YES cancelled:NO error:nil counts:counts
                    progress:progressBlock completion:completion];
            return;
        }
        [self runBatchForChat:chat ctrl:ctrl raw:raw cursor:startCursor total:total
                   batchSize:bs tokenBudget:tb counts:counts
                   progress:progressBlock completion:completion];
    });
}

- (void)pauseForChat:(NSString *)chat {
    XMCtlSet(XMPausedCtl(), chat, YES);
}

- (void)cancelForChat:(NSString *)chat {
    XMCtlSet(XMCancelCtl(), chat, YES);
    XMCtlSet(XMPausedCtl(), chat, NO);
}

- (void)resetCursorForChat:(NSString *)chat {
    [self.lock lock];
    self.water[chat] = @{ @"state": @(JGPTBackfillStateIdle), @"cursor": @0 };
    [self persistWater];
    [self.lock unlock];
}

#pragma mark - 批处理 / 收尾（内部方法，header 不暴露）

// 处理“下一批”：从 cursor 取一批，按 Token 预算拆小，提取 -> Resolver -> 分类型落库 -> 推进 -> 递归。
// 只有成功处理（含合法空结果）才推进 cursor；模型报错停在原地（可续跑）。
// 2.10.7：把本批 + 累计统计拼成一份「详细步骤」字典（供进度条 / 明细行）。
+ (NSString *)fmtDate:(int32_t)ts {
    if (ts <= 0) return @"-";
    NSDateFormatter *df = [NSDateFormatter new];
    df.dateFormat = @"M月d日";
    return [df stringFromDate:[NSDate dateWithTimeIntervalSince1970:ts]];
}
- (NSDictionary *)buildProgressInfo:(NSString *)chat
                             cursor:(NSInteger)cursor
                              total:(NSInteger)total
                           batchSize:(NSInteger)actualBatch
                        dateFrom:(int32_t)dateFrom
                         dateTo:(int32_t)dateTo
                      batchTokens:(NSInteger)batchTokens
                          counts:(NSMutableDictionary *)counts {
    [self.lock lock];
    double start = [(id)self.taskStart[chat] doubleValue];
    double now = [NSDate timeIntervalSinceReferenceDate];
    (void)start; // start 是 1970 epoch
    double elapsedMs = now * 1000.0 - start * 1000.0;
    NSInteger totalTokens = [(id)self.taskTokens[chat] integerValue] + batchTokens;
    NSInteger batches = [(id)self.taskBatches[chat] integerValue] + 1;
    double avgMs = [(id)self.taskAvgMs[chat] doubleValue];
    [self.lock unlock];

    int32_t remainMs = -1;
    if (batches > 0 && cursor < total && avgMs > 0) {
        // 按已完成批平均耗时 × 剩余批数 外推
        double remainBatches = (double)(total - cursor) / MAX(1.0, (double)actualBatch);
        remainMs = (int32_t)(remainBatches * avgMs);
    }
    NSDictionary *info = @{
        @"done": @(cursor), @"total": @(total), @"batchSize": @(actualBatch),
        @"dateFrom": @(dateFrom), @"dateTo": @(dateTo),
        @"dateFromStr": [JGPTMemoryBackfill fmtDate:dateFrom],
        @"dateToStr": [JGPTMemoryBackfill fmtDate:dateTo],
        @"batchTokens": @(batchTokens), @"totalTokens": @(totalTokens),
        @"elapsedMs": @((int32_t)elapsedMs), @"etaMs": @(remainMs),
        @"counts": counts,
    };
    return info;
}

- (void)runBatchForChat:(NSString *)chat
                   ctrl:(NSObject *)ctrl
                    raw:(NSArray *)raw
                 cursor:(NSInteger)cursor
                  total:(NSInteger)total
               batchSize:(NSInteger)batchSize
              tokenBudget:(NSInteger)tokenBudget
                 counts:(NSMutableDictionary *)counts
                 progress:(JGPTBackfillBatchBlock)progressBlock
               completion:(JGPTBackfillFinishBlock)completion {
    if (XMCtlBool(XMCancelCtl(), chat)) {
        [self finishLoop:chat ctrl:ctrl done:cursor total:total finished:NO cancelled:YES error:nil counts:counts
                  progress:progressBlock completion:completion];
        return;
    }
    if (XMCtlBool(XMPausedCtl(), chat)) {
        [self finishLoop:chat ctrl:ctrl done:cursor total:total finished:NO cancelled:NO error:nil counts:counts
                  progress:progressBlock completion:completion];
        return;
    }
    if (cursor >= total) {
        [self finishLoop:chat ctrl:ctrl done:total total:total finished:YES cancelled:NO error:nil counts:counts
                  progress:progressBlock completion:completion];
        return;
    }
    NSInteger end = MIN(total, cursor + batchSize);
    while (end - cursor > 1) {
        if (XMBatchTokenEstimate([raw subarrayWithRange:NSMakeRange(cursor, end - cursor)]) <= tokenBudget) break;
        end = cursor + (end - cursor) / 2;
    }
    NSArray *slice = [raw subarrayWithRange:NSMakeRange(cursor, end - cursor)];
    if (!slice.count) {
        [self finishLoop:chat ctrl:ctrl done:cursor total:total finished:(cursor >= total) cancelled:NO error:nil counts:counts
                  progress:progressBlock completion:completion];
        return;
    }

    JGPTMemoryStore *store = [JGPTMemoryStore shared];
    NSArray *existing = [store activeItemsForChatID:chat];
    // sourceMessageIds 只保留真实存在的 messageKey（防模型幻觉 id 污染溯源）
    NSMutableSet *realKeys = [NSMutableSet set];
    for (NSDictionary *m in slice) {
        NSString *k = JGPTString(m[@"messageKey"]);
        if (k.length) [realKeys addObject:k];
    }
    for (NSDictionary *m in raw) {
        NSString *k = JGPTString(m[@"messageKey"]);
        if (k.length) [realKeys addObject:k];
    }

    // 本批时间范围 + token 估算（供进度条明细行展示）
    int32_t sliceMinT = 0, sliceMaxT = 0;
    for (NSDictionary *m in slice) {
        int32_t t = (int32_t)JGPTDouble(m[@"timestamp"]);
        if (t > 0) {
            if (sliceMinT == 0 || t < sliceMinT) sliceMinT = t;
            if (t > sliceMaxT) sliceMaxT = t;
        }
    }
    NSInteger batchTokens = XMBatchTokenEstimate(slice);
    double batchStartEpoch = [[NSDate date] timeIntervalSince1970];
    [JGPTMemoryExtractor extractFromTranscript:slice chatID:chat existing:existing
                                     completion:^(NSArray *candidates, NSError *error) {
        if (error) {
            XMLogBackfillRun(chat, cursor, total, (NSInteger)slice.count, 0, counts, 0, NO, NO,
                             error.localizedDescription ?: @"模型调用失败");
            [self finishLoop:chat ctrl:ctrl done:cursor total:total
                    finished:NO cancelled:NO error:error counts:counts
                    progress:progressBlock completion:completion];
            return;
        }
        NSMutableArray *ops = [NSMutableArray array];
        for (JGPTMemoryItem *cand in candidates) {
            if (cand.sourceMessageIds.count) {
                NSMutableArray *kept = [NSMutableArray array];
                for (NSString *id in cand.sourceMessageIds) {
                    if ([id isKindOfClass:[NSString class]] && [realKeys containsObject:id]) [kept addObject:id];
                }
                cand.sourceMessageIds = [kept copy];
            }
            NSArray *resolved = [JGPTMemoryResolver resolveCandidate:cand relatedMemories:existing];
            [ops addObjectsFromArray:resolved];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            // 分类型计数：单条校验失败只跳过该条、不拖累整批；累计进 counts 实时回传
            NSMutableDictionary *batch = [NSMutableDictionary dictionary];
            if (ops.count) [store applyMemoryOps:ops resultsOut:batch];
            for (NSString *k in @[@"added", @"updated", @"superseded", @"disputed", @"skipped"]) {
                counts[k] = @([counts[k] integerValue] + [batch[k] integerValue]);
            }
            // 诊断：每批落一条运行记录（喂了几条 / 候选数 / 分类型 / 耗时）
            int32_t batchMs = (int32_t)([[NSDate date] timeIntervalSince1970] - batchStartEpoch) * 1000;
            XMLogBackfillRun(chat, end, total, (NSInteger)slice.count, (NSInteger)candidates.count,
                             counts, batchMs, (end >= total), NO, nil);
            // 2.10.7：更新运行统计（token 累计 / 平均耗时 / 批数）
            [self.lock lock];
            self.taskTokens[chat] = @([(id)self.taskTokens[chat] integerValue] + batchTokens);
            self.taskBatches[chat] = @([(id)self.taskBatches[chat] integerValue] + 1);
            // 平均耗时：只统计真调了模型的批次（batchMs > 0），避免被 0ms 批拉低
            NSInteger doneB = [(id)self.taskBatches[chat] integerValue];
            if (batchMs > 0) {
                double prevAvg = [(id)self.taskAvgMs[chat] doubleValue];
                NSInteger prevN = doneB - 1;
                double newAvg = (prevN > 0) ? (prevAvg * prevN + batchMs) / (double)doneB : (double)batchMs;
                self.taskAvgMs[chat] = @(newAvg);
            }
            [self.lock unlock];

            [self recordProgress:chat cursor:end state:JGPTBackfillStateRunning];
            // 2.10.7：回传「详细步骤」进度信息（进度条 + 日期/token/剩余时间）
            if (progressBlock) {
                NSDictionary *info = [self buildProgressInfo:chat cursor:end total:total
                                                    batchSize:(NSInteger)slice.count
                                                     dateFrom:sliceMinT dateTo:sliceMaxT
                                                  batchTokens:batchTokens counts:counts];
                progressBlock(chat, info);
            }
            if (end >= total) {
                [self finishLoop:chat ctrl:ctrl done:total total:total
                        finished:YES cancelled:NO error:nil counts:counts
                        progress:progressBlock completion:completion];
            } else {
                [self runBatchForChat:chat ctrl:ctrl raw:raw cursor:end total:total
                       batchSize:batchSize tokenBudget:tokenBudget counts:counts
                       progress:progressBlock completion:completion];
            }
        });
    }];
}

- (void)recordProgress:(NSString *)chat cursor:(NSInteger)cursor state:(JGPTBackfillState)state {
    [self.lock lock];
    self.water[chat] = @{ @"state": @(state), @"cursor": @((NSInteger)cursor) };
    [self persistWater];
    [self.lock unlock];
}

- (void)finishLoop:(NSString *)chat
              ctrl:(NSObject *)ctrl
              done:(NSInteger)done
             total:(NSInteger)total
          finished:(BOOL)finished
         cancelled:(BOOL)cancelled
             error:(NSError *)error
            counts:(NSDictionary *)counts
          progress:(JGPTBackfillBatchBlock)progressBlock
        completion:(JGPTBackfillFinishBlock)completion {
    JGPTBackfillState final = finished ? JGPTBackfillStateIdle
                              : (cancelled ? JGPTBackfillStateCancelled : JGPTBackfillStatePaused);
    [self.lock lock];
    [self.running removeObjectForKey:chat];
    self.water[chat] = @{ @"state": @(final), @"cursor": @((NSInteger)done) };
    [self persistWater];
    XMCtlSet(XMCancelCtl(), chat, NO);
    XMCtlSet(XMPausedCtl(), chat, NO);
    [self.lock unlock];
    if (completion) {
        // 收尾也回传一份最终进度信息（done==total，eta=0）
        NSDictionary *info = [self buildProgressInfo:chat cursor:done total:total
                                              batchSize:0 dateFrom:0 dateTo:0
                                           batchTokens:0 counts:(NSMutableDictionary *)counts];
        if (finished || cancelled) {
            NSMutableDictionary *m = [info mutableCopy];
            m[@"etaMs"] = @0;
            info = m;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(chat, info, finished, cancelled, error);
        });
    }
}

@end
