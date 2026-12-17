#import <Foundation/Foundation.h>

@interface JGPTAssistantStore : NSObject
+ (instancetype)shared;
- (NSArray<NSDictionary *> *)conversations;
- (NSDictionary *)conversation:(NSString *)conversationId;
- (NSString *)createConversation;
- (BOOL)appendMessage:(NSDictionary *)message toConversation:(NSString *)conversationId;
- (BOOL)deleteConversation:(NSString *)conversationId;
+ (BOOL)canReplayMessage:(NSDictionary *)message authorized:(NSSet<NSString *> *)authorized;
- (NSArray<NSString *> *)authorizedChatIDs;
- (BOOL)setAuthorizedChatIDs:(NSArray<NSString *> *)chatIDs;
@end
