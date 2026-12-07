#import <Foundation/Foundation.h>
#import "JGPTModels.h"

// 上下文任务类型：不同任务（判断 / 起草 / 记忆更新）需要的上下文窗口不同
typedef NS_ENUM(NSInteger, JGPTContextTaskType) {
    JGPTContextTaskJudge = 0,   // 单条判断：需要当前消息 + 最近窗口 + 相处笔记
    JGPTContextTaskDraft,       // 建议起草：在 Judge 基础上还要带判断结论（intent/action/strategy）
    JGPTContextTaskMemory,      // 记忆增量更新：需要一段较长的连续对话（transcript），不需要单条「当前消息」突出显示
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

@end
