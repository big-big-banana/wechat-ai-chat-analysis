#import <Foundation/Foundation.h>
typedef void (^JGPTWorkspaceReply)(NSDictionary *data, NSString *error);

@interface JGPTWorkspaceService : NSObject
- (void)request:(NSString *)method parameters:(NSDictionary *)parameters reply:(JGPTWorkspaceReply)reply;
- (void)invalidateConsent;
// 只为当前授权、账号与来源均有效的引用生成版本摘要。
+ (NSDictionary *)currentEvidenceRef:(NSDictionary *)ref scope:(NSSet<NSString *> *)scope;
+ (BOOL)validateEvidenceRef:(NSDictionary *)ref scope:(NSSet<NSString *> *)scope;
// 原生智能助手内部使用；scope 由原生的持久授权计算，JS 无法直接传入。
- (NSArray<NSDictionary *> *)assistantEvidenceForTools:(NSArray *)tools queries:(NSArray *)queries currentChat:(NSString *)currentChat scope:(NSArray *)scope;
@end
