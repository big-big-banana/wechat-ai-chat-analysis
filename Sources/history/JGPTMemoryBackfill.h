#import <Foundation/Foundation.h>

// 第三阶段 3.2（2.10.2）：手动「全量分批记忆回填」。
// 与引擎后台「自动 7 天增量提取」完全解耦：
//   - 手动模式：从最早一条历史开始，全量（from=0），包含无 timestamp 的旧数据；
//     按批（默认 200 条/批）+ Token 预算推进，支持暂停/恢复/取消，断点续跑。
//   - 进度水位存独立文件 memory_backfill.json，不覆盖自动提取的节流状态，
//     两种模式进度互不影响。
//
// 幂等：同一批重复执行不会重复插入旧记忆——候选仍走 JGPTMemoryResolver，
// 已存在的 memoryId / 同源记忆不会再次 Add（Resolver 会归并成 Update/Supersede/Keep）。
typedef NS_ENUM(NSInteger, JGPTBackfillState) {
    JGPTBackfillStateIdle = 0,   // 无任务 / 已完成
    JGPTBackfillStateRunning,    // 跑着
    JGPTBackfillStatePaused,     // 用户暂停（水位停在当前批）
    JGPTBackfillStateCancelled,  // 取消（水位停在当前批，可恢复）
};

// 每批进度回调：done/total 是已处理条数 / 总条数；counts 累计（含本批）按类型的真实写入数：
//   added / updated / superseded / disputed / skipped。用累计值实时显示，让数字"在动"，
//   而不是每批重置（避免用户误以为"又回到 0"）。
//
// 2.10.7：progressInfo 每批回传一份「详细步骤」字典（供进度条 + 明细行用），键：
//   done/total          已处理条数 / 总条数
//   batchSize           本批实际条数
//   dateFrom/dateTo     本批覆盖的时间范围（秒级 Unix；dateFrom>dateTo 说明该批时间乱/无时间戳）
//   dateFromStr/dateToStr  上面两值的「M月d日」展示串
//   batchTokens         本批 token 估算
//   totalTokens         累计 token 估算
//   elapsedMs           本次任务累计耗时（毫秒）
//   etaMs               预计剩余耗时（按已完成批次平均耗时外推；-1 表示未知）
//   counts              分类型累计（added/updated/superseded/disputed/skipped）
typedef void (^JGPTBackfillBatchBlock)(NSString *chat, NSDictionary *progressInfo);
typedef void (^JGPTBackfillFinishBlock)(NSString *chat, NSDictionary *progressInfo,
                                        BOOL finished, BOOL cancelled, NSError *error);

@interface JGPTMemoryBackfill : NSObject

+ (instancetype)shared;

// 自动模式只处理一个有界批次，与手动回填各自保留进度。
- (void)extractNextAutomaticBatchForChat:(NSString *)chat;
- (NSTimeInterval)automaticUpdatedAtForChat:(NSString *)chat;
// 真实批次状态与持久化水位，仅供接入进度界面读取。
- (NSDictionary *)automaticProgressForChat:(NSString *)chat;

// 查询某会话的当前回填状态（idle / running / paused / cancelled + 水位）
- (JGPTBackfillState)stateForChat:(NSString *)chat;
// 已回填到第几条历史（游标），-1 表示尚未开始
- (NSInteger)cursorForChat:(NSString *)chat;
// 已回填完成的批数
- (NSInteger)batchesDoneForChat:(NSString *)chat;
// 该会话当前总批数（按 history.count 与 batchSize 现算）
- (NSInteger)totalBatchesForChat:(NSString *)chat;

// 启动全量分批回填（from=0，含无 timestamp 旧数据，断点续跑从 cursor 继续）。
// 同一会话同时只允许一个任务；已在 running 时直接忽略。
- (void)startForChat:(NSString *)chat
            batchSize:(NSInteger)batchSize
           tokenBudget:(NSInteger)tokenBudget
              progress:(JGPTBackfillBatchBlock)progressBlock
            completion:(JGPTBackfillFinishBlock)completion;
// 便捷：用默认 200/批 + 12000 token 预算
- (void)startForChat:(NSString *)chat
              progress:(JGPTBackfillBatchBlock)progressBlock
            completion:(JGPTBackfillFinishBlock)completion;

// 暂停当前会话的回填（水位停在已完成批；再 start 时自动从 cursor 续跑）
- (void)pauseForChat:(NSString *)chat;
// 取消当前会话的回填（水位保留，可之后 resume；标记 cancelled）
- (void)cancelForChat:(NSString *)chat;

// 清掉某个会话的回填水位（仅清进度，不碰 history / memory_items 本身）
- (void)resetCursorForChat:(NSString *)chat;

@end
