#import "JGPTAssistantStore.h"

@interface JGPTAssistantStore ()
@property (nonatomic, strong) NSRecursiveLock *lock;
@property (nonatomic, strong) NSMutableDictionary *data;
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
    if (raw.length && (![obj isKindOfClass:[NSDictionary class]] || parseError || ![obj[@"conversations"] isKindOfClass:[NSDictionary class]] || ![obj[@"authorizedChatIDs"] isKindOfClass:[NSArray class]])) { NSString *backup = [path stringByAppendingString:@".corrupt"]; if (![NSFileManager.defaultManager fileExistsAtPath:backup]) [NSFileManager.defaultManager copyItemAtPath:path toPath:backup error:nil]; }
    _data = [obj isKindOfClass:[NSDictionary class]] ? [obj mutableCopy] : [@{@"version": @1, @"conversations": @{}, @"authorizedChatIDs": @[]} mutableCopy];
    if (![_data[@"conversations"] isKindOfClass:[NSDictionary class]]) _data[@"conversations"] = @{};
    if (![_data[@"authorizedChatIDs"] isKindOfClass:[NSArray class]]) _data[@"authorizedChatIDs"] = @[];
}
- (BOOL)persist { NSData *d = [NSJSONSerialization dataWithJSONObject:self.data options:0 error:nil]; return d && [d writeToFile:[self path] atomically:YES]; }
- (NSArray<NSDictionary *> *)conversations {
    [self.lock lock]; NSArray *values = [self.data[@"conversations"] allValues];
    NSArray *out = [values sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [b[@"updatedAt"] compare:a[@"updatedAt"]]; }];
    [self.lock unlock]; return out ?: @[];
}
- (NSDictionary *)conversation:(NSString *)conversationId {
    if (!conversationId.length) return nil; [self.lock lock]; NSDictionary *v = self.data[@"conversations"][conversationId]; NSDictionary *out = [v copy]; [self.lock unlock]; return out;
}
- (NSString *)createConversation {
    NSString *cid = NSUUID.UUID.UUIDString.lowercaseString; NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    [self.lock lock]; NSMutableDictionary *all = [self.data[@"conversations"] mutableCopy]; all[cid] = @{@"conversationId": cid, @"title": @"新对话", @"createdAt": @(now), @"updatedAt": @(now), @"messages": @[]}; self.data[@"conversations"] = all; [self persist]; [self.lock unlock]; return cid;
}
- (BOOL)appendMessage:(NSDictionary *)message toConversation:(NSString *)conversationId {
    if (!conversationId.length || ![message isKindOfClass:[NSDictionary class]]) return NO;
    NSString *role = message[@"role"], *content = message[@"content"];
    if (![@[@"user", @"assistant"] containsObject:role] || ![content isKindOfClass:[NSString class]] || content.length > 12000) return NO;
    [self.lock lock]; NSMutableDictionary *all = [self.data[@"conversations"] mutableCopy]; NSMutableDictionary *conversation = [all[conversationId] mutableCopy];
    if (!conversation) { [self.lock unlock]; return NO; }
    NSMutableArray *messages = [conversation[@"messages"] mutableCopy] ?: [NSMutableArray array];
    NSMutableDictionary *stored = [@{@"messageId": NSUUID.UUID.UUIDString.lowercaseString, @"role": role, @"content": content, @"createdAt": message[@"createdAt"] ?: @(NSDate.date.timeIntervalSince1970)} mutableCopy];
    if ([message[@"contextChatIDs"] isKindOfClass:[NSArray class]]) stored[@"contextChatIDs"] = message[@"contextChatIDs"];
    [messages addObject:stored]; conversation[@"messages"] = messages;
    if ([role isEqualToString:@"user"] && [conversation[@"title"] isEqualToString:@"新对话"]) conversation[@"title"] = [content substringToIndex:MIN(content.length, 40)];
    conversation[@"updatedAt"] = @(NSDate.date.timeIntervalSince1970); all[conversationId] = conversation; self.data[@"conversations"] = all; [self persist]; [self.lock unlock]; return YES;
}
- (BOOL)deleteConversation:(NSString *)conversationId {
    if (!conversationId.length) return NO; [self.lock lock]; NSMutableDictionary *all = [self.data[@"conversations"] mutableCopy]; BOOL existed = all[conversationId] != nil; [all removeObjectForKey:conversationId]; self.data[@"conversations"] = all; [self persist]; [self.lock unlock]; return existed;
}
// 老回复没有可靠来源记录：仅在本机保留显示。
+ (BOOL)canReplayMessage:(NSDictionary *)message authorized:(NSSet<NSString *> *)authorized {
    NSArray *sources = message[@"contextChatIDs"];
    if (![sources isKindOfClass:[NSArray class]]) return NO;
    for (id chat in sources) if (![authorized containsObject:chat]) return NO;
    return YES;
}
- (NSArray<NSString *> *)authorizedChatIDs { [self.lock lock]; NSArray *v = [self.data[@"authorizedChatIDs"] copy] ?: @[]; [self.lock unlock]; return v; }
- (BOOL)setAuthorizedChatIDs:(NSArray<NSString *> *)chatIDs {
    NSMutableOrderedSet *unique = [NSMutableOrderedSet orderedSet]; for (id v in chatIDs) if ([v isKindOfClass:[NSString class]] && [v length] > 0 && [v length] <= 256) [unique addObject:v];
    [self.lock lock];
    NSArray *prior = self.data[@"authorizedChatIDs"];
    self.data[@"authorizedChatIDs"] = unique.array;
    BOOL saved = [self persist];
    if (!saved) self.data[@"authorizedChatIDs"] = prior;
    [self.lock unlock];
    return saved;
}
@end
