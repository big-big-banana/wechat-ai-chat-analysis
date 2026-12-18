#import "JGPTAssistantStore.h"

@interface JGPTAssistantStore ()
@property (nonatomic, strong) NSRecursiveLock *lock;
@property (nonatomic, strong) NSMutableDictionary *data;
@property (nonatomic) BOOL readOnly;
@end

@implementation JGPTAssistantStore
+ (instancetype)shared { static id value; static dispatch_once_t once; dispatch_once(&once, ^{ value = [self new]; }); return value; }
- (instancetype)init { if ((self = [super init])) { _lock = [NSRecursiveLock new]; [self load]; } return self; }
- (NSString *)path {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/WeChatAIAnalysis"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:@"assistant_conversations.json"];
}
- (void)load {
    NSString *path = [self path]; NSData *raw = [NSData dataWithContentsOfFile:path]; NSError *parseError = nil;
    id obj = raw.length ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:&parseError] : nil;
    if (raw && (![obj isKindOfClass:[NSDictionary class]] || parseError || ![obj[@"conversations"] isKindOfClass:[NSDictionary class]] || ![obj[@"authorizedChatIDs"] isKindOfClass:[NSArray class]])) { self.readOnly = YES; NSString *backup = [path stringByAppendingString:@".corrupt"]; if (![NSFileManager.defaultManager fileExistsAtPath:backup]) [NSFileManager.defaultManager copyItemAtPath:path toPath:backup error:nil]; }
    _data = [obj isKindOfClass:[NSDictionary class]] ? [obj mutableCopy] : [@{@"version": @1, @"conversations": @{}, @"authorizedChatIDs": @[]} mutableCopy];
    if (![_data[@"conversations"] isKindOfClass:[NSDictionary class]]) _data[@"conversations"] = @{};
    if (![_data[@"authorizedChatIDs"] isKindOfClass:[NSArray class]]) _data[@"authorizedChatIDs"] = @[];
}
- (BOOL)persist { if (self.readOnly) return NO; NSData *d = [NSJSONSerialization dataWithJSONObject:self.data options:0 error:nil]; return d && [d writeToFile:[self path] atomically:YES]; }
- (NSArray<NSDictionary *> *)conversations {
    [self.lock lock]; NSArray *values = [self.data[@"conversations"] allValues];
    NSArray *out = [values sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [b[@"updatedAt"] compare:a[@"updatedAt"]]; }];
    [self.lock unlock]; return out ?: @[];
}
- (NSDictionary *)conversation:(NSString *)conversationId {
    if (!conversationId.length) return nil; [self.lock lock]; NSDictionary *v = self.data[@"conversations"][conversationId]; NSDictionary *out = [v copy]; [self.lock unlock]; return out;
}
- (NSString *)createConversation { return [self createConversationWithEntryChat:nil]; }
- (NSString *)createConversationWithEntryChat:(NSString *)chat {
    NSString *cid = NSUUID.UUID.UUIDString.lowercaseString; NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    [self.lock lock]; NSMutableDictionary *all = [self.data[@"conversations"] mutableCopy]; all[cid] = @{@"conversationId": cid, @"title": @"新对话", @"createdAt": @(now), @"updatedAt": @(now), @"messages": @[], @"entryChatID": chat ?: @""}; NSDictionary *prior = self.data[@"conversations"]; self.data[@"conversations"] = all; BOOL ok = [self persist]; if (!ok) self.data[@"conversations"] = prior; [self.lock unlock]; return ok ? cid : nil;
}
- (BOOL)appendMessage:(NSDictionary *)message toConversation:(NSString *)conversationId {
    if (!conversationId.length || ![message isKindOfClass:[NSDictionary class]]) return NO;
    NSString *role = message[@"role"], *content = message[@"content"];
    if (![@[@"user", @"assistant"] containsObject:role] || ![content isKindOfClass:[NSString class]] || content.length > 12000) return NO;
    [self.lock lock]; NSMutableDictionary *all = [self.data[@"conversations"] mutableCopy]; NSMutableDictionary *conversation = [all[conversationId] mutableCopy];
    if (!conversation) { [self.lock unlock]; return NO; }
    NSMutableArray *messages = [conversation[@"messages"] mutableCopy] ?: [NSMutableArray array];
    NSMutableDictionary *stored = [@{@"messageId": NSUUID.UUID.UUIDString.lowercaseString, @"role": role, @"content": content, @"createdAt": message[@"createdAt"] ?: @(NSDate.date.timeIntervalSince1970)} mutableCopy];
    if ([message[@"references"] isKindOfClass:NSArray.class]) stored[@"references"] = message[@"references"];
    if ([message[@"contextChatIDs"] isKindOfClass:[NSArray class]]) stored[@"contextChatIDs"] = message[@"contextChatIDs"];
    [messages addObject:stored]; conversation[@"messages"] = messages;
    if ([role isEqualToString:@"user"] && [conversation[@"title"] isEqualToString:@"新对话"]) conversation[@"title"] = [content substringToIndex:MIN(content.length, 40)];
    conversation[@"updatedAt"] = @(NSDate.date.timeIntervalSince1970); all[conversationId] = conversation; NSDictionary *prior = self.data[@"conversations"]; self.data[@"conversations"] = all; BOOL ok = [self persist]; if (!ok) self.data[@"conversations"] = prior; [self.lock unlock]; return ok;
}
- (BOOL)renameConversation:(NSString *)cid title:(NSString *)title {
    if (!cid.length || !title.length || title.length > 100) return NO;
    [self.lock lock]; NSDictionary *prior = self.data[@"conversations"];
    NSMutableDictionary *all = [prior mutableCopy], *row = [all[cid] mutableCopy];
    if (!row) { [self.lock unlock]; return NO; }
    row[@"title"] = title; all[cid] = row; self.data[@"conversations"] = all;
    BOOL ok = [self persist]; if (!ok) self.data[@"conversations"] = prior;
    [self.lock unlock]; return ok;
}
- (BOOL)deleteConversation:(NSString *)conversationId {
    if (!conversationId.length) return NO; [self.lock lock]; NSMutableDictionary *all = [self.data[@"conversations"] mutableCopy]; BOOL existed = all[conversationId] != nil; [all removeObjectForKey:conversationId]; NSDictionary *prior = [self.data copy]; self.data[@"conversations"] = all; NSMutableDictionary *receipts = [self.data[@"actionReceipts"] mutableCopy]; for (NSString *mid in receipts.allKeys) if ([receipts[mid][@"conversationID"] isEqual:conversationId]) [receipts removeObjectForKey:mid]; if(receipts)self.data[@"actionReceipts"]=receipts; BOOL ok = existed && [self persist]; if (!ok) self.data = [prior mutableCopy]; [self.lock unlock]; return ok;
}
// 老回复没有可靠来源记录：仅在本机保留显示。
+ (BOOL)canReplayMessage:(NSDictionary *)message authorized:(NSSet<NSString *> *)authorized {
    NSArray *sources = message[@"contextChatIDs"];
    if (![sources isKindOfClass:[NSArray class]]) return NO;
    for (id chat in sources) if (![authorized containsObject:chat]) return NO;
    return YES;
}
- (NSArray<NSString *> *)authorizedChatIDs { [self.lock lock]; NSArray *v = [self.data[@"authorizedChatIDs"] copy] ?: @[]; [self.lock unlock]; return v; }
- (BOOL)setAuthorizedChatIDs:(NSArray<NSString *> *)chatIDs { return [self setAuthorizedChatIDs:chatIDs externalEndpoint:nil]; }
- (BOOL)setAuthorizedChatIDs:(NSArray<NSString *> *)chatIDs externalEndpoint:(NSString *)endpoint {
    NSMutableOrderedSet *unique = [NSMutableOrderedSet orderedSet]; for (id v in chatIDs) if ([v isKindOfClass:NSString.class] && [v length] > 0 && [v length] <= 256) [unique addObject:v];
    [self.lock lock]; NSDictionary *prior = [self.data copy]; self.data[@"authorizedChatIDs"] = unique.array;
    if (endpoint != nil) self.data[@"externalGrant"] = endpoint.length ? @{@"endpoint":endpoint, @"chatIDs":unique.array} : @{};
    else { NSDictionary *grant = [self.data[@"externalGrant"] isKindOfClass:NSDictionary.class] ? self.data[@"externalGrant"] : @{}; NSArray *old = [grant[@"chatIDs"] isKindOfClass:NSArray.class] ? grant[@"chatIDs"] : @[]; NSMutableArray *intersection = [NSMutableArray array]; for (NSString *chat in old) if ([unique containsObject:chat]) [intersection addObject:chat]; self.data[@"externalGrant"] = @{@"endpoint":grant[@"endpoint"] ?: @"", @"chatIDs":intersection}; }
    BOOL saved = [self persist]; if (!saved) self.data = [prior mutableCopy]; [self.lock unlock]; return saved;
}
- (NSArray<NSString *> *)externalChatIDsForEndpoint:(NSString *)endpoint {
    [self.lock lock]; NSDictionary *grant = [self.data[@"externalGrant"] isKindOfClass:NSDictionary.class] ? self.data[@"externalGrant"] : @{};
    NSMutableArray *result = [NSMutableArray array]; if (endpoint.length && [grant[@"endpoint"] isEqual:endpoint] && [grant[@"chatIDs"] isKindOfClass:NSArray.class]) for (NSString *chat in grant[@"chatIDs"]) if ([self.data[@"authorizedChatIDs"] containsObject:chat]) [result addObject:chat];
    [self.lock unlock]; return result;
}
- (NSArray<NSDictionary *> *)personalMemories {
    [self.lock lock]; NSDictionary *records = [self.data[@"personalMemories"] isKindOfClass:NSDictionary.class] ? self.data[@"personalMemories"] : @{};
    NSArray *values = [[records allValues] sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [b[@"updatedAt"] compare:a[@"updatedAt"]]; }]; [self.lock unlock]; return values;
}
- (NSDictionary *)savePersonalMemory:(NSString *)text identifier:(NSString *)identifier sourceConversation:(NSString *)cid sourceMessage:(NSString *)mid {
    if (!text.length || text.length > 800) return nil;
    [self.lock lock]; NSDictionary *prior = self.data[@"personalMemories"]; NSMutableDictionary *records = [prior mutableCopy] ?: [NSMutableDictionary dictionary]; NSDictionary *old = identifier.length ? records[identifier] : nil;
    if (identifier.length && !old) { [self.lock unlock]; return nil; }
    for (NSDictionary *row in records.allValues) if ([row[@"text"] isEqual:text] && ![row[@"id"] isEqual:identifier]) { [self.lock unlock]; return identifier.length ? nil : row; }
    NSString *key = old[@"id"] ?: NSUUID.UUID.UUIDString; NSNumber *now = @(NSDate.date.timeIntervalSince1970);
    NSMutableArray *revisions = [old[@"revisions"] mutableCopy] ?: [NSMutableArray array];
    if (old && ![old[@"text"] isEqual:text]) [revisions addObject:@{@"text":old[@"text"], @"updatedAt":old[@"updatedAt"], @"sourceConversation":old[@"sourceConversation"] ?: @"", @"sourceMessage":old[@"sourceMessage"] ?: @""}];
    NSDictionary *row = @{@"id":key, @"text":text, @"createdAt":old[@"createdAt"] ?: now, @"updatedAt":now, @"sourceConversation":cid ?: @"", @"sourceMessage":mid ?: @"", @"revisions":revisions}; records[key] = row; self.data[@"personalMemories"] = records;
    BOOL ok = [self persist]; if (!ok) { if (prior) self.data[@"personalMemories"] = prior; else [self.data removeObjectForKey:@"personalMemories"]; } [self.lock unlock]; return ok ? row : nil;
}
- (BOOL)deletePersonalMemory:(NSString *)identifier {
    if (!identifier.length) return NO; [self.lock lock]; NSDictionary *prior = self.data[@"personalMemories"]; NSMutableDictionary *records = [prior mutableCopy]; BOOL ok = NO;
    if (records[identifier]) { [records removeObjectForKey:identifier]; self.data[@"personalMemories"] = records; ok = [self persist]; if (!ok) self.data[@"personalMemories"] = prior; } [self.lock unlock]; return ok;
}
- (NSDictionary *)actionReceipt:(NSString *)messageID {
    if (!messageID.length) return nil; [self.lock lock]; NSDictionary *receipt = self.data[@"actionReceipts"][messageID]; [self.lock unlock]; return receipt;
}
- (BOOL)saveActionReceipt:(NSDictionary *)receipt messageID:(NSString *)messageID conversationID:(NSString *)conversationID {
    if (!messageID.length || !conversationID.length || !receipt) return NO;
    [self.lock lock]; NSDictionary *prior = self.data[@"actionReceipts"]; NSMutableDictionary *records = [prior mutableCopy] ?: [NSMutableDictionary dictionary]; NSMutableDictionary *row = [receipt mutableCopy]; if (receipt[@"item"][@"ref"]) row[@"item"] = @{@"ref":receipt[@"item"][@"ref"], @"sourceChatIDs":receipt[@"item"][@"sourceChatIDs"] ?: @[]}; row[@"conversationID"] = conversationID; records[messageID] = row; self.data[@"actionReceipts"] = records;
    BOOL ok = [self persist]; if (!ok) { if (prior) self.data[@"actionReceipts"] = prior; else [self.data removeObjectForKey:@"actionReceipts"]; } [self.lock unlock]; return ok;
}
@end
