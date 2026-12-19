#import <Foundation/Foundation.h>

// 长期记忆类型：事实和推断严格分开，Inference 单独一类，不允许和其它类型混用
typedef NS_ENUM(NSInteger, JGPTMemoryType) {
    JGPTMemoryTypeProfile = 0,    // 人物基本信息（对方叫什么、住哪里、做什么工作）
    JGPTMemoryTypePreference,     // 兴趣和偏好（喜欢什么、讨厌什么、说话习惯）
    JGPTMemoryTypeEvent,         // 重要事件（出差、生病、考试，带明确时间点）
    JGPTMemoryTypePromise,       // 承诺和约定（说好做什么、答应的事）
    JGPTMemoryTypeState,         // 阶段性状态（最近在戒酒、刚分手，会随时间变化/过期）
    JGPTMemoryTypeInference,     // 模型推断（"感觉 ta 有点冷淡"，永远不能自动升级为事实）
};

// 记忆生命周期状态：superseded/expired 的旧版本保留不删，只是不再进入"当前有效"视图
typedef NS_ENUM(NSInteger, JGPTMemoryStatus) {
    JGPTMemoryStatusActive = 0,
    JGPTMemoryStatusSuperseded,   // 被更新的版本替代
    JGPTMemoryStatusExpired,      // 阶段性状态过期（比如"在住院"后来出院了）
    JGPTMemoryStatusDisputed,     // 新旧说法冲突，没有可靠依据判断谁对，标记为争议，不静默覆盖
};

// 一条结构化长期记忆（区别于 JGPTMemoryNote 的"整段摘要"，这是"单条事实/推断"的粒度）
@interface JGPTMemoryItem : NSObject
// 事件时间保留完整精度、来源和时区；明确有效期单独记录，0 表示未知。
@property (nonatomic, assign) NSTimeInterval validUntil;
@property (nonatomic, copy) NSDictionary *eventTimeRef;

@property (nonatomic, copy) NSString *memoryId;         // uuid，稳定不变
@property (nonatomic, copy) NSString *chatID;
@property (nonatomic, assign) JGPTMemoryType type;
@property (nonatomic, copy) NSString *content;           // 一句话，不带"我感觉"这类推断语气（推断类单独用 type=Inference）
@property (nonatomic, strong) NSArray<NSString *> *sourceMessageIds; // 来源消息的 messageKey 列表
@property (nonatomic, assign) NSTimeInterval occurredAt;  // 事情/状态发生的时间（可空，0 表示未知）
@property (nonatomic, assign) NSTimeInterval createdAt;
@property (nonatomic, assign) NSTimeInterval updatedAt;
@property (nonatomic, assign) double confidence;         // 0~1；事实类上限 1.0，推断类上限 0.8（不能自动升到事实级别）
@property (nonatomic, assign) JGPTMemoryStatus status;
@property (nonatomic, copy) NSString *supersededBy;      // memoryId，status=superseded 时填，否则为空
@property (nonatomic, assign) BOOL isModelInference;      // 冗余便捷字段，调用方一眼判断（type==Inference 时必须为 YES，其它必须 NO）
// 用户批注：手动给这条记忆留的话（"其实他是老板"），AI 会据此调整这条记忆，
// 批注原文也留在这里，详情页能看到"这条被用户修正过"
@property (nonatomic, copy) NSString *annotation;
// H5 的用户分类独立于解析器使用的原生枚举。
@property (nonatomic, copy) NSString *workspaceCategory;
// 新提取记录才有这些字段：旧记录不自动猜测主体或事项归属。
@property (nonatomic, copy) NSString *accountID; // 来源所属微信账号，旧记录未知
@property (nonatomic, copy) NSString *subjectID;
@property (nonatomic, copy) NSString *primarySourceId; // 完整自述证据消息 ID
@property (nonatomic, copy) NSString *changeKind; // new, update, correct, cancel, historical, dispute
@property (nonatomic, copy) NSString *targetMemoryId;
@property (nonatomic, assign) NSTimeInterval evidenceTime; // 原文发送时间；与事件时间不同


- (NSDictionary *)dictionaryRepresentation;
+ (instancetype)itemWithDictionary:(NSDictionary *)dict;

@end

// 记忆操作指令：JGPTMemoryResolver 产出，JGPTMemoryStore.applyMemoryOps: 执行（真正落库的只有 Store）
typedef NS_ENUM(NSInteger, JGPTMemoryOpType) {
    JGPTMemoryOpAdd = 0,      // 新记忆
    JGPTMemoryOpUpdate,       // 更新已有记忆的某个字段（比如 confidence 上调/下调）
    JGPTMemoryOpSupersede,    // 用 replacement 替代 target（旧版本保留，标记 superseded，不删）
    JGPTMemoryOpMarkDisputed, // target 说法和 replacement 冲突，没有可靠依据判断谁对，两条都标记 disputed，不静默覆盖
    JGPTMemoryOpKeep,         // 批注不影响这条记忆（"记的就是它，不用再改"），什么都不做
};

@interface JGPTMemoryOp : NSObject
@property (nonatomic, assign) JGPTMemoryOpType op;
@property (nonatomic, strong) JGPTMemoryItem *target;      // Add/Update 时就是这条新记忆本身；Supersede/MarkDisputed 时是被操作的那条旧记忆
@property (nonatomic, strong) JGPTMemoryItem *replacement; // Supersede 时的新版；MarkDisputed 时是与之冲突的另一条
@property (nonatomic, copy) NSString *reason;               // 日志用，说清楚为什么做这个操作
@end

@interface JGPTJudgeResult : NSObject

@property (nonatomic, copy) NSString *chatID;
// 这条结果对应的消息 key（引擎去重 / 卡片匹配都用它）
@property (nonatomic, copy) NSString *messageKey;
@property (nonatomic, copy) NSString *sourceText;
@property (nonatomic, assign) NSTimeInterval sourceTimestamp;
@property (nonatomic, copy) NSString *contactName;

@property (nonatomic, copy) NSString *intent;
@property (nonatomic, strong) NSArray<NSDictionary *> *intentOptions;
@property (nonatomic, assign) double risk;
@property (nonatomic, strong) NSArray<NSDictionary *> *riskOptions;
@property (nonatomic, copy) NSString *action;
@property (nonatomic, strong) NSArray<NSDictionary *> *actionOptions;
@property (nonatomic, copy) NSString *strategy;
@property (nonatomic, copy) NSString *mood;
@property (nonatomic, copy) NSString *shouldReply;
@property (nonatomic, strong) NSArray<NSDictionary *> *shouldReplyOptions;
@property (nonatomic, strong) NSArray<NSString *> *blocks;
@property (nonatomic, copy) NSString *humanRead;

@property (nonatomic, strong) NSArray<NSString *> *replies;
@property (nonatomic, strong) NSArray<NSString *> *alternates;
@property (nonatomic, strong) NSDictionary *regenInfo;

@property (nonatomic, copy) NSString *status;
@property (nonatomic, copy) NSString *detail;
@property (nonatomic, assign) BOOL usedLocalJudge;
// 占位结果：真实分析还在流式生成，卡片先立起来显示「分析中…」
@property (nonatomic, assign) BOOL placeholder;
@property (nonatomic, assign) NSTimeInterval createdAt;

- (BOOL)isReady;
- (NSString *)riskLabel;
- (NSString *)summaryLine;
- (NSDictionary *)dictionaryRepresentation;
+ (instancetype)resultWithDictionary:(NSDictionary *)dict;

@end

@interface JGPTMemoryNote : NSObject

@property (nonatomic, copy) NSString *wxid;
@property (nonatomic, copy) NSString *displayName;
@property (nonatomic, copy) NSString *gender;
@property (nonatomic, copy) NSString *relation;
@property (nonatomic, copy) NSString *about;
@property (nonatomic, copy) NSString *between;
@property (nonatomic, copy) NSString *topics;
@property (nonatomic, copy) NSString *recent;
@property (nonatomic, copy) NSString *recentSummary;
@property (nonatomic, copy) NSString *theirState;
@property (nonatomic, copy) NSString *promises;
@property (nonatomic, copy) NSString *portrait;
@property (nonatomic, copy) NSString *myStyle;
@property (nonatomic, assign) NSTimeInterval updatedAt;

- (NSDictionary *)dictionaryRepresentation;
+ (instancetype)noteWithDictionary:(NSDictionary *)dict;
- (NSString *)brief;

@end
