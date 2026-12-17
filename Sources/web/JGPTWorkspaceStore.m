#import "JGPTWorkspaceStore.h"

@interface JGPTWorkspaceStore ()
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSDictionary *state;
@property (nonatomic) BOOL readOnly;
@end

@implementation JGPTWorkspaceStore
+ (instancetype)shared {
    static JGPTWorkspaceStore *store; static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *folder = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/WeChatAIAnalysis"];
        [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
        store = [[self alloc] initWithPath:[folder stringByAppendingPathComponent:@"assistant_workspace.json"]];
    });
    return store;
}
- (instancetype)initWithPath:(NSString *)path {
    if (!(self = [super init])) return nil;
    _path = [path copy];
    NSError *error = nil;
    NSData *raw = [NSData dataWithContentsOfFile:path options:0 error:&error];
    id value = raw.length ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:nil] : nil;
    BOOL absent = !raw && [error.domain isEqual:NSCocoaErrorDomain] && error.code == NSFileReadNoSuchFileError;
    BOOL valid = [value isKindOfClass:[NSDictionary class]] && [value[@"version"] isEqual:@1] && [value[@"events"] isKindOfClass:[NSDictionary class]] && [value[@"marks"] isKindOfClass:[NSDictionary class]];
    if (valid) for (id event in [value[@"events"] allValues]) if (![event isKindOfClass:[NSDictionary class]] || ![event[@"id"] isKindOfClass:[NSString class]] || ![event[@"references"] isKindOfClass:[NSArray class]]) { valid = NO; break; }
    _readOnly = !valid && !absent;
    _state = valid ? value : @{@"version": @1, @"events": @{}, @"marks": @{}};
    return self;
}
- (BOOL)commit:(NSDictionary *)state {
    if (self.readOnly) return NO;
    NSData *data = [NSJSONSerialization dataWithJSONObject:state options:0 error:nil];
    if (!data || ![data writeToFile:self.path options:NSDataWritingAtomic error:nil]) return NO;
    self.state = state;
    return YES;
}
- (NSArray *)events { @synchronized (self) { return [self.state[@"events"] allValues]; } }
- (NSDictionary *)event:(NSString *)identifier { @synchronized (self) { return identifier.length ? self.state[@"events"][identifier] : nil; } }
- (NSDictionary *)saveEvent:(NSDictionary *)fields identifier:(NSString *)identifier removing:(NSString *)removedIdentifier {
    @synchronized (self) {
        NSMutableDictionary *state = [self.state mutableCopy], *events = [state[@"events"] mutableCopy];
        NSDictionary *old = identifier.length ? events[identifier] : nil;
        if ((identifier.length && !old) || (removedIdentifier.length && (!events[removedIdentifier] || [removedIdentifier isEqual:identifier]))) return nil;
        NSMutableDictionary *record = old ? [old mutableCopy] : [NSMutableDictionary dictionary];
        [record addEntriesFromDictionary:fields];
        record[@"id"] = identifier.length ? identifier : NSUUID.UUID.UUIDString.lowercaseString;
        record[@"createdAt"] = old[@"createdAt"] ?: @(NSDate.date.timeIntervalSince1970);
        record[@"updatedAt"] = @(NSDate.date.timeIntervalSince1970);
        if (!record[@"references"]) record[@"references"] = @[];
        events[record[@"id"]] = [record copy];
        if (removedIdentifier.length) [events removeObjectForKey:removedIdentifier];
        state[@"events"] = events;
        return [self commit:state] ? [record copy] : nil;
    }
}
- (BOOL)deleteEvent:(NSString *)identifier {
    @synchronized (self) {
        NSMutableDictionary *state = [self.state mutableCopy], *events = [state[@"events"] mutableCopy];
        if (!identifier.length || !events[identifier]) return NO;
        [events removeObjectForKey:identifier]; state[@"events"] = events;
        return [self commit:state];
    }
}
- (BOOL)isMarked:(NSString *)key chat:(NSString *)chat {
    @synchronized (self) {
        id keys = chat.length ? self.state[@"marks"][chat] : nil;
        return key.length && [keys isKindOfClass:[NSArray class]] && [keys containsObject:key];
    }
}
- (BOOL)setMarked:(BOOL)marked key:(NSString *)key chat:(NSString *)chat {
    if (!key.length || !chat.length) return NO;
    @synchronized (self) {
        NSMutableDictionary *state = [self.state mutableCopy], *marks = [state[@"marks"] mutableCopy];
        NSArray *old = [marks[chat] isKindOfClass:[NSArray class]] ? marks[chat] : @[];
        NSMutableOrderedSet *keys = [NSMutableOrderedSet orderedSetWithArray:old];
        if (marked) [keys addObject:key]; else [keys removeObject:key];
        if (keys.count) marks[chat] = keys.array; else [marks removeObjectForKey:chat];
        state[@"marks"] = marks;
        return [self commit:state];
    }
}
@end

@implementation JGPTWorkspaceStore (Extraction)
+ (NSDictionary *)candidateForMessage:(NSDictionary *)message chat:(NSString *)chat {
    NSString *text = message[@"content"], *key = message[@"messageKey"];
    if (!chat.length || ![text isKindOfClass:[NSString class]] || ![key isKindOfClass:[NSString class]] || !key.length) return nil;
    NSArray *rules = @[@[@"deadline", @"截止", @"最晚", @"交付期限"], @[@"appointment", @"开会", @"见面", @"预约", @"会议"], @[@"promise", @"答应", @"承诺", @"我会发", @"我来负责"], @[@"task", @"待办", @"记得", @"请提交"], @[@"notice", @"重要通知", @"请留意"], @[@"project", @"项目进度", @"里程碑"], @[@"note", @"留档", @"备查"]];
    NSString *category = nil;
    for (NSArray *rule in rules) {
        for (NSUInteger i = 1; i < rule.count; i++) if ([text containsString:rule[i]]) { category = rule[0]; break; }
        if (category) break;
    }
    if (!category) return nil;
    // 日期、事实与状态均由用户确认；不把消息发送时间当事件时间。
    NSString *body = [text rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, MIN(text.length, 400))].length < text.length ? [text substringWithRange:[text rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 400)]] : text;
    NSRange titleRange = [body rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, MIN(body.length, 54))];
    return @{@"title": [body substringWithRange:titleRange], @"detail": body, @"category": category, @"status": @"open", @"confirmed": @NO,
             @"origin": @"rule", @"chatID": chat, @"occurredAt": @0, @"dueAt": @0,
             @"references": @[@{@"kind": @"message", @"chatID": chat, @"id": key}]};
}
@end
