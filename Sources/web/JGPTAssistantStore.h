#import <Foundation/Foundation.h>

@interface JGPTAssistantStore : NSObject
+ (instancetype)shared;
- (NSArray<NSDictionary *> *)conversations;
- (NSDictionary *)conversation:(NSString *)conversationId;
- (NSString *)createConversation;
- (NSString *)createConversationWithEntryChat:(NSString *)chat;
- (BOOL)appendMessage:(NSDictionary *)message toConversation:(NSString *)conversationId;
- (BOOL)renameConversation:(NSString *)cid title:(NSString *)title;
- (BOOL)deleteConversation:(NSString *)conversationId;
+ (BOOL)canReplayMessage:(NSDictionary *)message authorized:(NSSet<NSString *> *)authorized;
- (NSArray<NSString *> *)authorizedChatIDs;
- (BOOL)setAuthorizedChatIDs:(NSArray<NSString *> *)chatIDs;
- (BOOL)setAuthorizedChatIDs:(NSArray<NSString *> *)chatIDs externalEndpoint:(NSString *)endpoint;
- (NSArray<NSString *> *)externalChatIDsForEndpoint:(NSString *)endpoint;
- (NSArray<NSDictionary *> *)personalMemories;
- (NSDictionary *)savePersonalMemory:(NSString *)text identifier:(NSString *)identifier sourceConversation:(NSString *)cid sourceMessage:(NSString *)mid;
- (BOOL)deletePersonalMemory:(NSString *)identifier;
- (NSDictionary *)actionReceipt:(NSString *)messageID;
- (BOOL)saveActionReceipt:(NSDictionary *)receipt messageID:(NSString *)messageID conversationID:(NSString *)conversationID;
@end
