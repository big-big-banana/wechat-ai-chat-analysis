#import <Foundation/Foundation.h>
#import "JGPTTimeSemantics.h"
#import "JGPTQueryUnderstanding.h"
#import "JGPTModels.h"

// 第三阶段 P3.3：混合检索引擎。
// 组合 关键词 + 时间 + 记忆检索，结果带「原文回溯 + 来源验证 + 排序」。
// 原则（对应你的 5~8）：
//  - 原始消息是事实源，检索结果可回溯到原文，且验证 sourceMessageIds 真实存在；
//  - 记忆结果带置信度/状态/时间有效性；语义相似度不得覆盖时间序与事实状态；
//  - 可插拔 Backend（关键词/时间/记忆/embedding），默认内存实现，不依赖手机 SQLite FTS5；
//  - embedding 只留接口，无可用服务时不启用、不假装支持。

// 一条检索结果（P4 ContextBuilder 的直接消费对象）
@interface JGPTSearchResult : NSObject
@property (nonatomic, copy) NSString *kind;            // "message" / "memory"
@property (nonatomic, copy) NSString *chatID;
@property (nonatomic, copy) NSString *subjectID;      // 已验证的原文发送者或记忆主体，未知为空
@property (nonatomic, copy) NSString *content;          // 原文 或 记忆内容
@property (nonatomic, copy) NSArray<NSString *> *sourceIds;   // messageKey(s) / memoryId
// P4.3.2：结构化记忆的 UUID 身份（仅 memory-kind 填写，来自 JGPTMemoryItem.memoryId）。
// 这是 memory-kind 的稳定去重键（区别于 sourceIds 里"来源消息 key"）。
// message-kind 结果保持 nil；sourceIds 原有语义不变。
@property (nonatomic, copy) NSString *memoryId;
@property (nonatomic, strong) JGPTTimeRef *time;        // 时间（未知=anchor 0）
@property (nonatomic, assign) double relevance;         // 综合分 0~1
@property (nonatomic, assign) double confidence;        // 记忆置信度（消息=1.0，事实源）
@property (nonatomic, assign) JGPTMemoryType memoryType; // 仅记忆
@property (nonatomic, assign) BOOL sourceVerified;      // 原文是否真实存在（记忆回溯校验）
@property (nonatomic, assign) BOOL isStale;             // 过期/被替代
@property (nonatomic, copy) NSString *disambiguation;   // 歧义说明（可空）
- (NSDictionary *)dictionary;
@end

// P4 预留：检索结果 → 上下文候选（带 token 估算 + 选择理由，供 ContextBuilder 按预算挑）
@interface JGPTContextCandidate : NSObject
@property (nonatomic, strong) JGPTSearchResult *result;
@property (nonatomic, assign) NSInteger tokenEstimate;
@property (nonatomic, copy) NSString *why;              // 为什么被选中（相关性/时间/置信度）
- (NSDictionary *)dictionary;
@end

// 可插拔后端（组合用）
typedef NS_OPTIONS(NSUInteger, JGPTSearchBackend) {
    JGPTSearchBackendKeyword = 1 << 0,
    JGPTSearchBackendTime    = 1 << 1,
    JGPTSearchBackendMemory  = 1 << 2,
    JGPTSearchBackendEmbed   = 1 << 3, // 预留；无可用服务时不启用
};

@interface JGPTSearchIndex : NSObject
@property (nonatomic, copy) NSString *chatID;
// P4/语义检索预留：注入 JGPTEmbeddingAdapter；nil = 不启用语义检索（不假装支持）
@property (nonatomic, strong) id embeddingAdapter;

- (instancetype)initWithChatID:(NSString *)chatID;

// 关键词 + 时间 + 记忆 混合检索（embedding 预留，无服务时自动跳过）
// backends 传 JGPTSearchBackendKeyword|Time|Memory；query 可空（纯时间检索）
- (NSArray<JGPTSearchResult *> *)search:(NSString *)query
                               backends:(JGPTSearchBackend)backends
                                limit:(NSInteger)limit
                             timeRange:(JGPTTimeRef *)timeRange;

// P4 预留：把检索结果转成上下文候选（按相关性+时间+置信度排序，带 token 估算）
- (NSArray<JGPTContextCandidate *> *)contextCandidates:(NSArray<JGPTSearchResult *> *)results
                                             tokenBudget:(NSInteger)tokenBudget;

// 给诊断用：本索引覆盖的数据规模
- (NSDictionary *)diagnostics;

@end

// 语义检索 Adapter（可替换；无可用服务时返回 nil，调用方降级，绝不假装支持）
@protocol JGPTEmbeddingAdapter <NSObject>
@optional
- (void)embed:(NSArray<NSString *> *)texts completion:(void (^)(NSArray<NSData *> *vectors, NSError *error))completion;
@end

// 默认实现：内存关键词 + 时间 + 记忆；语义检索通过主接口的 embeddingAdapter 启用（nil=不启用）
@interface JGPTSearchIndex (Embedding)
@end
