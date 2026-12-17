#import <Foundation/Foundation.h>

// 第三阶段 3.1：本地 JSON 文件导入器。
// 接受外部工具（或其它机器）导出的微信聊天记录 JSON，schema 对齐
// LuN3cy 仓库：每条记录含 MsgSvrID / talker / is_sender / type_name / CreateTime。
// 也接受本项目 JGPTHistoryExporter 输出的中间格式（messageKey 直接可用）。
// 导入全程走现有 appendOrderedEntries:for: 的 messageKey 去重，
// 同一条消息重复导入不会重复入库。
typedef NS_ENUM(NSInteger, JGPTImportResult) {
    JGPTImportResultOK = 0,
    JGPTImportResultBadFile,
    JGPTImportResultUnsupportedSchema,
    JGPTImportResultNoRecords,
};

@interface JGPTImporter : NSObject

// 从 JSON 文件导入（path 为绝对路径）；chat 指定导入到哪个会话（wxid），
// 传 nil 则从每条记录的 talker 字段自动分流。
+ (JGPTImportResult)importFile:(NSString *)jsonPath
                       intoChat:(NSString *)chat
                     inserted:(NSInteger *)insertedOut
                       errors:(NSArray<NSString *> **)errorsOut;

@end
