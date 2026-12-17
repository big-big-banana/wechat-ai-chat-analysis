#import <Foundation/Foundation.h>
#import "JGPTTimeSemantics.h"

// 第三阶段 P3.2：查询理解层（独立于关键词检索）。
// 把自然语言问题解析成统一结构。两种模式：
//  - 规则模式（默认，无模型依赖，可 Mac 测试）：相对时间/否定/指代/状态变化 的确定性子集；
//  - 模型模式（可选，走 JGPTClient）：语义意图/实体/话题；无可用模型时**不得假装语义**，自动回落规则。
// 歧义一律保留在 ambiguity，不自行编造人物/事件关系。

@interface JGPTQueryUnderstanding : NSObject
@property (nonatomic, copy) NSString *queryIntent;       // recall-event / verify-fact / status-change / unknown
@property (nonatomic, copy) NSArray<NSString *> *entities;   // 人物/地点/事件（规则模式：引号内/关键词，不硬猜）
@property (nonatomic, copy) NSString *topic;
@property (nonatomic, strong) JGPTTimeRef *timeRange;    // 解析后的查询时间（相对词以 referenceTime 为基准）
@property (nonatomic, copy) NSString *rawRelativeTime;    // 原始相对词（"昨天"）
@property (nonatomic, copy) NSArray<NSString *> *references;   // 指代/代词
@property (nonatomic, copy) NSArray<NSString *> *constraints;  // 否定/限定（"不是上次那个"）
@property (nonatomic, copy) NSArray<NSString *> *ambiguity;    // 保留的歧义（不自动消解）
@property (nonatomic, assign) double confidence;         // 理解置信度（规则模式上限 0.7）
@property (nonatomic, assign) BOOL usedModel;            // 是否真走了模型

- (NSDictionary *)dictionary;
@end

@interface JGPTQueryUnderstandingBuilder : NSObject

// 规则模式（同步、无模型依赖、可测）：解析相对时间/否定/指代/状态变化词。
+ (JGPTQueryUnderstanding *)understandRule:(NSString *)query
                              referenceTime:(NSTimeInterval)ref
                                   timezone:(NSString *)tz;

// 模型模式（异步，走 JGPTClient）；无可用模型 / 失败时自动回落规则并标 usedModel=NO。
+ (void)understand:(NSString *)query
        referenceTime:(NSTimeInterval)ref
             timezone:(NSString *)tz
           chatID:(NSString *)chatID
         completion:(void (^)(JGPTQueryUnderstanding *u, NSError *error))completion;

@end
