#import <Foundation/Foundation.h>
#import "JGPTModels.h"

// 上下文任务类型：不同任务（判断 / 起草 / 记忆更新）需要的上下文窗口不同
typedef NS_ENUM(NSInteger, JGPTContextTaskType) {
    JGPTContextTaskJudge = 0,   // 单条判断：需要当前消息 + 最近窗口 + 相处笔记
    JGPTContextTaskDraft,       // 建议起草：在 Judge 基础上还要带判断结论（intent/action/strategy）
    JGPTContextTaskMemory,      // 记忆增量更新：需要一段较长的连续对话（transcript），不需要单条「当前消息」突出显示
};

// P4.2：上下文来源类型。
// 描述这份上下文的「内容构成」，与"字段是否为空"完全解耦——
// 即使 searchedResults 为空，contextSource 仍可以是 Hybrid/QueryDriven（检索跑了但没命中）。
// 默认值 JGPTContextSourceRecentWindow = 0：旧代码不显式赋值时行为不变（只读最近窗口）。
typedef NS_ENUM(NSInteger, JGPTContextSource) {
    JGPTContextSourceRecentWindow = 0, // 仅使用最近对话窗口（JGPTContextBuilder 默认路径）
    JGPTContextSourceQueryDriven,      // 主要由查询驱动的历史检索结果构成（P4.3 接入后启用）
    JGPTContextSourceHybrid,           // 最近窗口与历史检索结果合并
};

// 长期记忆进入上下文的方式：不是"全都有"，按任务需要分层
typedef NS_ENUM(NSInteger, JGPTLongTermMemoryMode) {
    JGPTLongTermMemoryModeNone = 0, // 不塞长期记忆（比如 Memory 任务本身就是在更新记忆，不该拿旧记忆喂自己）
    JGPTLongTermMemoryModeCompact,  // 精简版：实时回复用，只取当前有效的高置信事实（Profile/Preference/State/Event，confidence>=0.7，最多 5 条）
    JGPTLongTermMemoryModeFull,     // 完整版：深度分析/多年关系梳理用，取全部 active 记忆（事实和推断分组）
};

// 一份完整、自洽的上下文快照：
//   currentMessage —— 正在处理的那一条消息（可能是 user 或 assistant，视任务而定）
//   history        —— currentMessage 之前（不含 currentMessage）的对话文本，
//                     已经由构建方做过去重/窗口/Token 预算裁剪，调用方拿到即用，
//                     不需要再自己判断「当前消息是不是已经在历史里了」
//   memoryNote     —— 这个联系人的长期摘要（JGPTMemoryNote），可为 nil
//   taskType / tokenEstimate / budgetTokens —— 构建时的任务类型与实际/预算 Token 数（用于日志与后续多模型路由）
//   rawHistoryCount —— 本次实际从存储层取出的原始条数（不含裁剪），便于审计「是不是因为窗口/预算被裁掉了」
//   searchedResults / queryUnderstanding —— P4.2 新增：承载 P3 检索与查询理解结果（可空，旧代码不填则恒为 nil，行为不变）
//   contextSource —— 本包内容构成来源（默认 JGPTContextSourceRecentWindow）
// 前置声明（完整类型在 JGPTContextPackage.m 里 #import）：
@class JGPTSearchResult;
@class JGPTQueryUnderstanding;
@interface JGPTContextPackage : NSObject

@property (nonatomic, copy) NSString *chatID;
@property (nonatomic, copy) NSString *currentMessage;      // 可能为空（如 Memory 任务不需要单条）
@property (nonatomic, copy) NSString *history;             // 不含 currentMessage 的历史文本
@property (nonatomic, strong) JGPTMemoryNote *memoryNote;
@property (nonatomic, assign) JGPTContextTaskType taskType;
@property (nonatomic, assign) JGPTLongTermMemoryMode longTermMemoryMode;
@property (nonatomic, strong) NSArray<JGPTMemoryItem *> *longTermMemories;      // 事实类（type != Inference，且 status=active）
@property (nonatomic, strong) NSArray<JGPTMemoryItem *> *longTermInferences;     // 推断类（type == Inference，且 status=active），永远单独放一组，不和事实混
@property (nonatomic, assign) NSInteger tokenEstimate;     // 本包（history+currentMessage+note 摘要）粗略 Token 数
@property (nonatomic, assign) NSInteger budgetTokens;      // 构建时允许的 Token 预算上限
@property (nonatomic, assign) NSInteger rawHistoryCount;   // 裁剪前实际取到的原始条数
@property (nonatomic, assign) BOOL currentMessageWasDeduplicated; // 是否因为历史里已含当前消息而做了剔除

// ---- P4.2：承载 P3 查询理解 + 历史检索结果（均为可空，旧字段语义完全不变）----
@property (nonatomic, copy) NSArray<JGPTSearchResult *> *searchedResults;   // 默认 nil；允许空数组；不修改检索结果自身结构
@property (nonatomic, strong) JGPTQueryUnderstanding *queryUnderstanding;  // 默认 nil；本阶段不执行查询理解、不调模型
@property (nonatomic, assign) JGPTContextSource contextSource;            // 默认 JGPTContextSourceRecentWindow（=0）

// ---- P4.4：Token 预算裁剪结果标记 ----
// YES = 预算裁剪后仍无法满足 budgetTokens（最小必要上下文都放不下）。
// 仅作诊断/日志用，不改任何数据结构；旧初始化不填则默认 NO，行为不变。
@property (nonatomic, assign) BOOL budgetShortfall;

@end
