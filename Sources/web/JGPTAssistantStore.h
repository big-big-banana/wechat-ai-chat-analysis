#import <Foundation/Foundation.h>

@class JGPTMemoryStore;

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
// 稳定资料版本摘要，避免更正后旧回答继续外发。
+ (NSString *)evidenceRevision:(id)jsonObject;
+ (NSDictionary *)currentEvidenceRef:(NSDictionary *)ref scope:(NSSet<NSString *> *)scope account:(NSString *)account memoryStore:(JGPTMemoryStore *)memoryStore assistantStore:(JGPTAssistantStore *)assistantStore eventLookup:(NSDictionary *(^)(NSString *key))eventLookup;
+ (BOOL)evidenceRef:(NSDictionary *)ref matchesCurrent:(NSDictionary *)current;
// 完整证据依赖单独验证；旧引用列表只是展示选择，不能冒充完整依赖。
+ (BOOL)canReplayMessage:(NSDictionary *)message authorized:(NSSet<NSString *> *)authorized validateReference:(BOOL (^)(NSDictionary *ref))validator;
- (NSArray<NSString *> *)authorizedChatIDs;
- (BOOL)setConnected:(BOOL)connected chat:(NSString *)chat endpoint:(NSString *)endpoint account:(NSString *)account;
- (NSUInteger)authorizationGeneration;
- (BOOL)setAuthorizedChatIDs:(NSArray<NSString *> *)chatIDs;
- (BOOL)setAuthorizedChatIDs:(NSArray<NSString *> *)chatIDs externalEndpoint:(NSString *)endpoint;
- (BOOL)setAuthorizedChatIDs:(NSArray<NSString *> *)chatIDs externalEndpoint:(NSString *)endpoint account:(NSString *)account;
- (NSArray<NSString *> *)externalChatIDsForEndpoint:(NSString *)endpoint;
- (NSArray<NSString *> *)externalChatIDsForEndpoint:(NSString *)endpoint account:(NSString *)account;
- (NSArray<NSDictionary *> *)personalMemories;
- (BOOL)hasPersonalMemorySource:(NSDictionary *)record;
- (NSDictionary *)savePersonalMemory:(NSString *)text identifier:(NSString *)identifier sourceConversation:(NSString *)cid sourceMessage:(NSString *)mid;
- (BOOL)deletePersonalMemory:(NSString *)identifier;
- (NSDictionary *)actionReceipt:(NSString *)messageID;
- (BOOL)saveActionReceipt:(NSDictionary *)receipt messageID:(NSString *)messageID conversationID:(NSString *)conversationID;
@end
