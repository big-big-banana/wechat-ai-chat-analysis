#import <Foundation/Foundation.h>

// 图片存档：聊天里的图片消息自动压缩存档 + AI 描述，
// 描述写进 image_desc.json（messageKey -> 描述文本），供分析模块取用。
@interface JGPTImageArchive : NSObject

+ (instancetype)shared;

// 收到/发出图片消息时调：从 msgWrap 取图片路径，压缩存到 images/<messageKey>.jpg，
// 返回存档后的本地相对路径（如 "images/svr-123.jpg"），失败返回 nil
// 不阻塞主线程，内部自己 dispatch
- (NSString *)archiveImageFrom:(id)msgWrap messageKey:(NSString *)messageKey;

// 用 OpenAI vision 接口（复用 JGPTClient 的 mediaKey/mediaBase）描述图片，
// 返回描述文本（失败/没配 Key 返回 nil，不阻塞）

// 取某条消息的图片描述（已存过就同步返回，没存过异步取）
- (NSString *)descriptionForMessageKey:(NSString *)messageKey;

// 列出所有已存档的图片（路径 + messageKey + 描述），供查看窗口用
- (NSArray<NSDictionary *> *)allArchivedImages;

@end
