#import <Foundation/Foundation.h>
#import "JGPTModels.h"

// 用户批注 → AI 决定如何改进这条长期记忆（异步）：
// 用户在详情页点一条记忆，写下批注，引擎调 AI 把批注落成一条 JGPTMemoryOp
// （update 内容/置信度、supersede 替代、disputed 标争议、expire 过期、或 keep 不变），
// 再由调用方交 JGPTMemoryStore.applyMemoryOps: 落库。批注原文记进 annotation 字段，可追溯。
@interface JGPTMemoryAnnotator : NSObject

// target：被批注的记忆；annotation：用户批注；chatID：所属会话。
// 完成回调在主线程，op.op == JGPTMemoryOpKeep 表示"批注不影响"（调用方可提示无需变更）；
// op 为 nil 且 error 非 nil 表示调用失败（没 Key / 接口错 / 解析失败）。
- (void)annotateItem:(JGPTMemoryItem *)target
          annotation:(NSString *)annotation
             chatID:(NSString *)chatID
           completion:(void (^)(JGPTMemoryOp *op, NSError *error))completion;

@end
