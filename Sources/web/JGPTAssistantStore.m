#import "JGPTAssistantStore.h"
#import <CommonCrypto/CommonDigest.h>
#import "JGPTMemoryStore.h"

@interface JGPTAssistantStore ()
@property (nonatomic, strong) NSRecursiveLock *lock;
@property (nonatomic, strong) NSMutableDictionary *data;
@property (nonatomic) BOOL readOnly;
@property (nonatomic) NSUInteger grantGeneration;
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
    if ([message[@"evidenceRefs"] isKindOfClass:NSArray.class]) stored[@"evidenceRefs"] = message[@"evidenceRefs"];
    if ([message[@"evidenceAccountID"] isKindOfClass:NSString.class]) stored[@"evidenceAccountID"] = message[@"evidenceAccountID"];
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
// 不持久化额外原文；对当前资料的规范 JSON 计算稳定版本摘要。
+ (NSString *)evidenceRevision:(id)jsonObject {
    if (!jsonObject || ![NSJSONSerialization isValidJSONObject:jsonObject]) return nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:jsonObject options:NSJSONWritingSortedKeys error:nil];
    if (!data || data.length > UINT32_MAX) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:2*CC_SHA256_DIGEST_LENGTH];
    for (NSUInteger i=0;i<CC_SHA256_DIGEST_LENGTH;i++) [hex appendFormat:@"%02x",digest[i]];
    return hex;
}
// 同一规则用于预览发送、智能助手和历史回答重放。来源缺失、跨账号或失效时不外发。
+ (NSDictionary *)currentEvidenceRef:(NSDictionary *)ref scope:(NSSet<NSString *> *)scope account:(NSString *)account memoryStore:(JGPTMemoryStore *)memoryStore assistantStore:(JGPTAssistantStore *)assistantStore eventLookup:(NSDictionary *(^)(NSString *key))eventLookup {
    if (![ref isKindOfClass:NSDictionary.class]) return nil;
    NSString *kind=ref[@"kind"], *chat=ref[@"chatID"], *key=ref[@"id"];
    if (![kind isKindOfClass:NSString.class] || ![chat isKindOfClass:NSString.class] || ![key isKindOfClass:NSString.class]) return nil;
    if (!kind.length || !key.length || ![ref[@"chatID"] isKindOfClass:NSString.class] || (chat.length && ![scope containsObject:chat])) return nil;
    id record=nil;
    if ([kind isEqual:@"message"]) {
        if (!chat.length || !account.length) return nil;
        NSArray *matches=[memoryStore historyEntriesForMessageKeys:@[key] chat:chat];
        if (matches.count != 1 || ![matches.firstObject[@"accountID"] isEqual:account]) return nil;
        record=matches.firstObject;
    } else if ([kind isEqual:@"memory"]) {
        JGPTMemoryItem *item=[memoryStore itemWithId:key];
        if (!chat.length || !account.length || ![item.chatID isEqual:chat] || ![item.accountID isEqual:account] || item.isModelInference || item.status==JGPTMemoryStatusDisputed || ![memoryStore hasCompleteSourcesForItem:item]) return nil;
        NSMutableArray *sources=[NSMutableArray array];
        for (NSString *source in item.sourceMessageIds) {
            NSDictionary *verified=[self currentEvidenceRef:@{@"kind":@"message",@"chatID":chat,@"id":source} scope:scope account:account memoryStore:memoryStore assistantStore:assistantStore eventLookup:eventLookup];
            if (!verified) return nil;
            [sources addObject:verified];
        }
        record=@{ @"memory":item.dictionaryRepresentation, @"sources":sources };
    } else if ([kind isEqual:@"personalMemory"]) {
        if (chat.length) return nil;
        for (NSDictionary *m in assistantStore.personalMemories) if ([m[@"id"] isEqual:key] && [assistantStore hasPersonalMemorySource:m]) {
            NSMutableArray *available=[NSMutableArray array];
            for (NSDictionary *old in m[@"revisions"]) if ([assistantStore hasPersonalMemorySource:old]) [available addObject:old];
            record=@{ @"memory":m, @"availableRevisions":available }; break;
        }
    } else if ([kind isEqual:@"event"]) {
        NSDictionary *event=eventLookup ? eventLookup(key) : nil;
        if (![event isKindOfClass:NSDictionary.class] || ![(event[@"chatID"] ?: @"") isEqual:chat] || ![event[@"references"] isKindOfClass:NSArray.class]) return nil;
        NSMutableArray *sources=[NSMutableArray array];
        for (id source in event[@"references"]) {
            if (![source isKindOfClass:NSDictionary.class] || ![@[@"message",@"memory"] containsObject:source[@"kind"] ?: @""]) return nil;
            NSDictionary *verified=[self currentEvidenceRef:source scope:scope account:account memoryStore:memoryStore assistantStore:assistantStore eventLookup:eventLookup];
            if (!verified) return nil;
            [sources addObject:verified];
        }
        record=@{ @"event":event, @"sources":sources };
    }
    NSString *revision=[JGPTAssistantStore evidenceRevision:record];
    return revision ? @{ @"kind":kind,@"chatID":chat,@"id":key,@"revision":revision } : nil;
}
+ (BOOL)evidenceRef:(NSDictionary *)ref matchesCurrent:(NSDictionary *)current {
    return current && [ref isKindOfClass:NSDictionary.class] && [current isEqual:ref];
}
// 老回复没有可靠来源记录：仅在本机保留显示。
+ (BOOL)canReplayMessage:(NSDictionary *)message authorized:(NSSet<NSString *> *)authorized {
    NSArray *sources = message[@"contextChatIDs"];
    if (![sources isKindOfClass:[NSArray class]]) return NO;
    for (id chat in sources) if (![authorized containsObject:chat]) return NO;
    return YES;
}
+ (BOOL)canReplayMessage:(NSDictionary *)message authorized:(NSSet<NSString *> *)authorized validateReference:(BOOL (^)(NSDictionary *ref))validator {
    if (![self canReplayMessage:message authorized:authorized]) return NO;
    id refs = message[@"evidenceRefs"];
    if (!refs) return ![message[@"contextChatIDs"] count] && ![message[@"references"] count];
    if (![refs isKindOfClass:NSArray.class] || ([message[@"contextChatIDs"] count] && ![refs count])) return NO;
    for (id ref in refs) if (![ref isKindOfClass:NSDictionary.class] || !validator || !validator(ref)) return NO;
    return YES;
}
- (NSUInteger)authorizationGeneration { [self.lock lock]; NSUInteger v = self.grantGeneration; [self.lock unlock]; return v; }
- (NSArray<NSString *> *)authorizedChatIDs { [self.lock lock]; NSArray *v = [self.data[@"authorizedChatIDs"] copy] ?: @[]; [self.lock unlock]; return v; }
- (BOOL)setConnected:(BOOL)connected chat:(NSString *)chat endpoint:(NSString *)endpoint account:(NSString *)account {
    if (!chat.length || !account.length || !endpoint.length) return NO;
    [self.lock lock];
    NSDictionary *prior = [self.data copy];
    NSMutableOrderedSet *local = [NSMutableOrderedSet orderedSetWithArray:self.authorizedChatIDs];
    NSMutableOrderedSet *external = [NSMutableOrderedSet orderedSetWithArray:[self externalChatIDsForEndpoint:endpoint account:account]];
    if (connected) { [local addObject:chat]; [external addObject:chat]; }
    else { [local removeObject:chat]; [external removeObject:chat]; }
    self.data[@"authorizedChatIDs"] = local.array;
    self.data[@"externalGrant"] = @{@"endpoint":endpoint, @"accountID":account, @"chatIDs":external.array};
    BOOL saved = [self persist]; if (!saved) self.data = [prior mutableCopy]; else self.grantGeneration++;
    [self.lock unlock]; return saved;
}
- (BOOL)setAuthorizedChatIDs:(NSArray<NSString *> *)chatIDs { return [self setAuthorizedChatIDs:chatIDs externalEndpoint:nil]; }
- (BOOL)setAuthorizedChatIDs:(NSArray<NSString *> *)chatIDs externalEndpoint:(NSString *)endpoint {
    return [self setAuthorizedChatIDs:chatIDs externalEndpoint:endpoint account:nil];
}
- (BOOL)setAuthorizedChatIDs:(NSArray<NSString *> *)chatIDs externalEndpoint:(NSString *)endpoint account:(NSString *)account {
    NSMutableOrderedSet *unique = [NSMutableOrderedSet orderedSet]; for (id v in chatIDs) if ([v isKindOfClass:NSString.class] && [v length] > 0 && [v length] <= 256) [unique addObject:v];
    [self.lock lock]; NSDictionary *prior = [self.data copy]; self.data[@"authorizedChatIDs"] = unique.array;
    if (endpoint != nil) self.data[@"externalGrant"] = endpoint.length ? @{@"endpoint":endpoint, @"chatIDs":unique.array, @"accountID":account ?: @""} : @{};
    else { NSDictionary *grant = [self.data[@"externalGrant"] isKindOfClass:NSDictionary.class] ? self.data[@"externalGrant"] : @{}; NSArray *old = [grant[@"chatIDs"] isKindOfClass:NSArray.class] ? grant[@"chatIDs"] : @[]; NSMutableArray *intersection = [NSMutableArray array]; for (NSString *chat in old) if ([unique containsObject:chat]) [intersection addObject:chat]; self.data[@"externalGrant"] = @{@"endpoint":grant[@"endpoint"] ?: @"", @"chatIDs":intersection, @"accountID":grant[@"accountID"] ?: @""}; }
    BOOL saved = [self persist]; if (!saved) self.data = [prior mutableCopy]; else self.grantGeneration++; [self.lock unlock]; return saved;
}
- (NSArray<NSString *> *)externalChatIDsForEndpoint:(NSString *)endpoint {
    [self.lock lock]; NSDictionary *grant = [self.data[@"externalGrant"] isKindOfClass:NSDictionary.class] ? self.data[@"externalGrant"] : @{};
    NSMutableArray *result = [NSMutableArray array]; if (endpoint.length && [grant[@"endpoint"] isEqual:endpoint] && [grant[@"chatIDs"] isKindOfClass:NSArray.class]) for (NSString *chat in grant[@"chatIDs"]) if ([self.data[@"authorizedChatIDs"] containsObject:chat]) [result addObject:chat];
    [self.lock unlock]; return result;
}
- (NSArray<NSString *> *)externalChatIDsForEndpoint:(NSString *)endpoint account:(NSString *)account {
    if (!account.length) return @[];
    [self.lock lock];
    NSDictionary *grant = [self.data[@"externalGrant"] isKindOfClass:NSDictionary.class] ? self.data[@"externalGrant"] : @{};
    NSArray *result = [account isEqual:grant[@"accountID"]] ? [self externalChatIDsForEndpoint:endpoint] : @[];
    [self.lock unlock]; return result;
}
- (NSArray<NSDictionary *> *)personalMemories {
    [self.lock lock]; NSDictionary *records = [self.data[@"personalMemories"] isKindOfClass:NSDictionary.class] ? self.data[@"personalMemories"] : @{};
    NSArray *values = [[records allValues] sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [b[@"updatedAt"] compare:a[@"updatedAt"]]; }]; [self.lock unlock]; return values;
}
// 仅用于模型取证，删除源对话不会清空既存记忆，但悬空引用不再采信。
- (BOOL)hasPersonalMemorySource:(NSDictionary *)record {
    NSString *cid = record[@"sourceConversation"], *mid = record[@"sourceMessage"];
    if (![cid isKindOfClass:NSString.class] || !cid.length || ![mid isKindOfClass:NSString.class] || !mid.length) return NO;
    [self.lock lock];
    NSUInteger matches = 0;
    for (NSDictionary *message in self.data[@"conversations"][cid][@"messages"]) {
        if ([message[@"messageId"] isEqual:mid] && [message[@"role"] isEqual:@"user"]) matches++;
    }
    [self.lock unlock]; return matches == 1;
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
