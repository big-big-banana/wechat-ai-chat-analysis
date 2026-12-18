#import <Foundation/Foundation.h>

// 模型规划协议只允许这些内部能力，不接受任意方法名、会话 ID 或源码指令。
@interface JGPTAssistantIntelligence : NSObject
+ (NSDictionary *)planFromText:(NSString *)text question:(NSString *)question;
+ (NSArray<NSDictionary *> *)citationsInAnswer:(NSString *)answer evidence:(NSArray<NSDictionary *> *)evidence;
+ (NSArray<NSDictionary *> *)history:(NSArray<NSDictionary *> *)messages allowed:(NSSet<NSString *> *)allowed includeScoped:(BOOL)scoped;
+ (NSArray<NSString *> *)scopeForEntryChat:(NSString *)chat external:(NSArray<NSString *> *)external;
+ (BOOL)conversation:(NSDictionary *)conversation matchesEntryChat:(NSString *)chat;
+ (NSString *)json:(id)value;
@end
