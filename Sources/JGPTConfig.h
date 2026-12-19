#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, JGPTApiPreset) {
    JGPTApiPresetDefault = 0,   // 默认：https://api.openai.com/v1（需自备 Key）
    JGPTApiPresetCustom  = 2,   // 自定义
};

typedef NS_ENUM(NSInteger, JGPTThinkingMode) {
    JGPTThinkingAuto = 0,
    JGPTThinkingNone,
    JGPTThinkingBailian,
    JGPTThinkingGLM,
    JGPTThinkingOpenAI,
    JGPTThinkingOpenRouter,
    JGPTThinkingGemini,
    JGPTThinkingVLLM,
};

FOUNDATION_EXPORT NSString * const JGPTDefaultBase;
FOUNDATION_EXPORT NSString * const JGPTDefaultModel;
FOUNDATION_EXPORT NSString * const JGPTDefaultVideoModel;
FOUNDATION_EXPORT NSString * const JGPTDefaultImageModel;

typedef BOOL (^JGPTRequestGuard)(void);

@interface JGPTConfig : NSObject

+ (instancetype)shared;

// 总开关
@property (nonatomic, assign) BOOL enabled;

// 接口（对话 / 判断 / 画图 / 视频 共用一套地址与 Key）
@property (nonatomic, assign) JGPTApiPreset apiPreset;
@property (nonatomic, copy) NSString *customBase;
@property (nonatomic, copy) NSString *apiKey;
// 额外备用 Key（多 Key 轮换）：换行 / 逗号 / 分号分隔，请求失败(401/403)自动换下一个
@property (nonatomic, copy) NSString *apiKeysExtra;
@property (nonatomic, copy) NSString *apiModel;
@property (nonatomic, copy) NSString *imageModel;
@property (nonatomic, copy) NSString *videoModel;
// 画图 / 视频单独分组：留空则复用主接口地址与主 Key
@property (nonatomic, copy) NSString *mediaBase;
@property (nonatomic, copy) NSString *mediaKey;
// 视频单独分组：独立 Key（留空则回落到画图 Key / 主 Key）
@property (nonatomic, copy) NSString *videoKey;
@property (nonatomic, assign) NSInteger contextLines;
// P4.5：统一上下文 Token 预算（粗估算值，≠ 模型真实 token 数）。
//   0 = 不裁剪（保持旧行为）；>0 = 各分析入口按此预算裁剪当前上下文包。
//   旧版本无此配置 → 默认 0（安全，行为不变）。当前消息/笔记为最小必要上下文，裁剪不会丢。
@property (nonatomic, assign) NSInteger contextBudget;
@property (nonatomic, assign) JGPTThinkingMode thinkingMode;

- (NSString *)resolvedBase;
// 捕获当前账户、明确外发授权、配置与授权世代，撤权或切换账号后旧任务失效。
- (JGPTRequestGuard)externalGuardForChat:(NSString *)chat memory:(BOOL)memory;
- (NSUInteger)requestGeneration;
- (BOOL)isAIConnected:(NSString *)chat;
- (BOOL)setAIConnected:(BOOL)connected chat:(NSString *)chat;
// 当前线路是否需要 Key / 是否支持画图视频
- (BOOL)currentNeedsKey;
- (BOOL)currentSupportsMedia;

// 行为
@property (nonatomic, assign) BOOL judgeEnabled;
@property (nonatomic, assign) BOOL genEnabled;
@property (nonatomic, assign) BOOL realTone;
@property (nonatomic, copy) NSArray<NSString *> *tones;
@property (nonatomic, assign) BOOL autoReplyEnabled;
@property (nonatomic, assign) NSInteger autoReplyIndex;
// 建议回复出现多少条（1~10，默认 4）
@property (nonatomic, assign) NSInteger replyCount;
@property (nonatomic, copy) NSString *msgPrefix;
@property (nonatomic, copy) NSString *msgSuffix;
@property (nonatomic, assign) BOOL groupNoAt;
@property (nonatomic, assign) BOOL quoteMode;
@property (nonatomic, assign) BOOL replyAllFriends;
@property (nonatomic, assign) BOOL memoryEnabled;
// 图片存档：聊天里的图片消息自动存档 + AI 描述，描述写进上下文反哺分析。
// 默认开。存档到 Library/Application Support/WeChatAIAnalysis/images/，
// 描述存到 image_desc.json（messageKey -> 描述文本），分析时按 messageKey 取。
@property (nonatomic, assign) BOOL imageArchiveEnabled;
// 分析别人发来的消息时，「最近对话」窗口里要不要包含我自己发出去的（含自动回复）消息。
// 默认 NO：分析"对方刚发来的这条"时，把我自己之前回过什么也塞进去，既可能干扰判断
// （模型拿我的回复当"对方说的话"理解），也违背直觉（"我只是想分析这一条"）。
// 自动回复/换一批（regenerate）那种"接着我刚才说的话继续"的场景，引擎会单独强制传 YES，
// 不受这个默认值影响。
@property (nonatomic, assign) BOOL includeOwnRepliesInContext;
// 聊天页是否自动浮出分析卡（已废弃：现在卡片内嵌在消息下面）
@property (nonatomic, assign) BOOL showCard;
// 聊天页顶部入口（导航栏下方状态行）是否显示。
// 默认隐藏，连点顶部备注名字三下切换。
@property (nonatomic, assign) BOOL uiVisible;


// 会话级开关
- (BOOL)isSessionOn:(NSString *)wxid;
- (void)setSession:(NSString *)wxid on:(BOOL)on;
- (void)clearSession:(NSString *)wxid;

// 第三阶段 3.2（2.10.3）：记忆提取白名单（手动「重新提取」/ 全量回填的会话闸门）。
// 空集合 = 不限制（允许所有会话）；一旦加入任意会话，则只有白名单内的会话允许提取记忆。
// 与自动回复开关（isSessionOn）相互独立：白名单只约束「记忆提取」，不约束自动回复。
- (NSSet<NSString *> *)memoryExtractWhitelist;
- (BOOL)isMemoryExtractAllowed:(NSString *)wxid;   // 白名单空→YES；非空→仅白名单内
- (void)addMemoryExtractWhitelist:(NSString *)wxid;
- (void)removeMemoryExtractWhitelist:(NSString *)wxid;
- (void)clearMemoryExtractWhitelist;

// 每个联系人单独选「自动发第几条」
- (NSInteger)autoReplyIndexFor:(NSString *)wxid;
- (void)setAutoReplyIndex:(NSInteger)index for:(NSString *)wxid;

// 用量
- (void)addUsage:(NSInteger)tokens lane:(NSString *)lane;
- (NSDictionary *)usageForLane:(NSString *)lane;
- (void)clearUsage;

// 多 Key：返回按顺序去重后的 Key 池（主 Key + 额外备用），供请求轮换使用
- (NSArray<NSString *> *)apiKeyPool;

- (void)synchronize;
@end
