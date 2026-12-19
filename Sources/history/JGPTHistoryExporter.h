#import <Foundation/Foundation.h>

// 第三阶段 3.1：历史消息批量导出器。
// 走 CMessageMgr.GetMsgLocalID:from:to:limit:lastEndTime:lastLocalID: 双游标分页，
// 全程只读、respondsToSelector 双兜底，微信方法缺失即 no-op（不崩不卡）。
// 会话只导出调用方指定的列表，不做启动即全扫。
// 每批回调：chat / 本批转成的 entries / 本批从微信取回条数(fetched) / 本批真正新入库条数(inserted)
// 注意：progress 里「本批新增」只能用 inserted（append 实际新增），不能用累计 storedCountFor，
// 否则会把「历史总数」误显示成「本批新增」。
typedef void (^JGPTExporterBatch)(NSString *chat, NSArray<NSDictionary *> *entries, NSInteger fetched, NSInteger inserted);
typedef void (^JGPTExporterFinish)(NSString *chat, NSInteger inserted, NSInteger skipped, NSInteger totalFetched, BOOL finished, BOOL cancelled);

@interface JGPTHistoryExporter : NSObject

// 导出一个会话（指定起止时间）：后台串行 + 限流，每批落库，进度经 batchBlock 回传
+ (void)exportChat:(NSString *)chat
        fromTime:(NSTimeInterval)fromTime
         toTime:(NSTimeInterval)toTime
        progress:(JGPTExporterBatch)batchBlock
      completion:(JGPTExporterFinish)completion;

// 导出一个会话的「全部历史」：内部先用 GetLastMsgCreateTime: 取最新时间做锚点，
// 再双游标向前翻页直到翻完（或安全上限），语义上等价于 fromTime=0
+ (void)exportAllOfChat:(NSString *)chat
               progress:(JGPTExporterBatch)batchBlock
             completion:(JGPTExporterFinish)completion;

+ (void)exportChat:(NSString *)chat fromTime:(NSTimeInterval)fromTime toTime:(NSTimeInterval)toTime guard:(BOOL (^)(void))guard progress:(JGPTExporterBatch)batchBlock completion:(JGPTExporterFinish)completion;

// 取会话当前已存历史条数（进度 / 断点水位展示用）
+ (NSInteger)storedCountFor:(NSString *)chat;

// 第三阶段 3.1：生成「历史导出诊断」纯文本（供设置页诊断一键复制）。
// 拼接内容：各会话已存历史条数 + export_run.json 运行记录 + 关键 selector 是否可见。
// 纯只读（读本地 json + 查 runtime 方法表），不调用微信方法，可放心同步调用。
+ (NSString *)diagText;

@end
