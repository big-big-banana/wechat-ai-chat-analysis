#import "JGPTWorkspaceStore.h"
#import <math.h>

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
        if (old && (![old[@"title"] isEqual:record[@"title"]] || ![old[@"detail"] isEqual:record[@"detail"]])) [record removeObjectForKey:@"autoObject"];
        [record removeObjectForKey:@"autoChange"]; [record removeObjectForKey:@"autoSuggestion"];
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
// 对话中的明确内部操作原子保存；同一用户消息的重试不重复执行。
- (NSDictionary *)applyAssistantEvent:(NSDictionary *)fields identifier:(NSString *)identifier operationID:(NSString *)operationID {
    if (!operationID.length) return nil;
    @synchronized (self) {
        NSDictionary *applied = self.state[@"assistantOperations"] ?: @{}; NSString *existing = applied[operationID]; if (existing) return [self event:existing];
        NSMutableDictionary *state = [self.state mutableCopy], *events = [state[@"events"] mutableCopy], *operations = [applied mutableCopy];
        NSDictionary *old = identifier.length ? events[identifier] : nil; if (identifier.length && !old) return nil;
        if (fields[@"expectedUpdatedAt"] && ![old[@"updatedAt"] isEqual:fields[@"expectedUpdatedAt"]]) return nil;
        NSString *key = old[@"id"] ?: NSUUID.UUID.UUIDString; NSNumber *now = @(NSDate.date.timeIntervalSince1970);
        NSMutableDictionary *record = old ? [old mutableCopy] : [NSMutableDictionary dictionary]; [record addEntriesFromDictionary:fields]; [record removeObjectForKey:@"expectedUpdatedAt"];
        record[@"id"] = key; record[@"createdAt"] = old[@"createdAt"] ?: now; record[@"updatedAt"] = now;
        if (!record[@"references"]) record[@"references"] = @[];
        NSMutableDictionary *previous = [old mutableCopy] ?: [NSMutableDictionary dictionary]; [previous removeObjectForKey:@"autoChange"]; [previous removeObjectForKey:@"autoSuggestion"];
        record[@"autoChange"] = @{@"assistant":@YES, @"previousRecord":previous, @"created":@(!old), @"changedAt":now}; [record removeObjectForKey:@"autoSuggestion"];
        events[key] = record; operations[operationID] = key; state[@"events"] = events; state[@"assistantOperations"] = operations;
        return [self commit:state] ? record : nil;
    }
}
// Only literal exact-object completion is automatic; ambiguity stays with the user.
- (BOOL)recordCompletion:(NSString *)text key:(NSString *)key chat:(NSString *)chat timestamp:(double)timestamp {
    if (timestamp <= 0 || fabs(NSDate.date.timeIntervalSince1970 - timestamp) > 300) return NO;
    NSArray *suffixes = @[@"已经发给你了", @"已经发了", @"改成明天发吧", @"改成明天发", @"不用发了"];
    NSString *object = nil, *kind = nil;
    for (NSString *suffix in suffixes) if ([text hasSuffix:suffix]) {
        object = [text substringToIndex:text.length-suffix.length];
        kind = [suffix hasPrefix:@"已经"] ? @"completed" : ([suffix hasPrefix:@"改成"] ? @"postpone" : @"cancelled"); break;
    }
    if (!object.length || object.length > 30 || [object containsString:@"不"] || [object containsString:@"如果"] || [object containsString:@"可能"]) return NO;
    @synchronized (self) {
        NSArray *seen = self.state[@"autoSeen"][chat] ?: @[];
        if ([seen containsObject:key]) return NO;
        NSMutableArray *matches = [NSMutableArray array];
        for (NSDictionary *e in self.events) {
            if (![e[@"chatID"] isEqual:chat] || ![e[@"status"] isEqual:@"open"] || ![e[@"confirmed"] boolValue] || ![e[@"category"] isEqual:@"promise"]) continue;
            BOOL singleScope = YES; for (NSDictionary *ref in e[@"references"]) if (![ref[@"chatID"] isEqual:chat]) singleScope = NO;
            if (!singleScope || e[@"autoSuggestion"] || timestamp < floor([e[@"createdAt"] doubleValue])) continue;
            if (([e[@"autoObject"] isEqual:object] && [e[@"title"] isEqual:[@"发送" stringByAppendingString:object]]) || [e[@"detail"] isEqual:[@"我会发" stringByAppendingString:object]] || [e[@"detail"] isEqual:[@"我答应发" stringByAppendingString:object]]) [matches addObject:e];
        }
        if (matches.count != 1) return NO;
        NSDictionary *old = matches.firstObject; NSMutableDictionary *event = [old mutableCopy];
        NSMutableArray *refs = [old[@"references"] mutableCopy] ?: [NSMutableArray array];
        if (refs.count >= 12) return NO;
        [refs addObject:@{@"kind": @"message", @"chatID": chat, @"id": key}];
        event[@"references"] = refs;
        if ([kind isEqual:@"completed"]) event[@"status"] = @"completed";
        else event[@"autoSuggestion"] = @{@"kind": kind, @"text": text};
        NSNumber *changed = @(NSDate.date.timeIntervalSince1970); event[@"updatedAt"] = changed;
        event[@"autoChange"] = @{@"previousStatus": @"open", @"previousReferences": old[@"references"] ?: @[], @"changedAt": changed, @"sourceID": key};
        NSMutableDictionary *state = [self.state mutableCopy], *events = [state[@"events"] mutableCopy], *seenMap = [state[@"autoSeen"] mutableCopy] ?: [NSMutableDictionary dictionary];
        events[old[@"id"]] = event; seenMap[chat] = [seen arrayByAddingObject:key]; state[@"events"] = events; state[@"autoSeen"] = seenMap;
        return [self commit:state];
    }
}
- (BOOL)undoAutomaticChange:(NSString *)identifier {
    @synchronized (self) {
        NSDictionary *old = [self event:identifier], *change = old[@"autoChange"];
        if (!change || ![old[@"updatedAt"] isEqual:change[@"changedAt"]]) return NO;
        NSMutableDictionary *event = [old mutableCopy], *state = [self.state mutableCopy], *events = [state[@"events"] mutableCopy];
        if ([change[@"assistant"] boolValue]) {
            if ([change[@"created"] boolValue]) [events removeObjectForKey:identifier];
            else { NSMutableDictionary *previous = [change[@"previousRecord"] mutableCopy]; if (!previous.count) return NO; previous[@"updatedAt"] = @(NSDate.date.timeIntervalSince1970); events[identifier] = previous; }
            state[@"events"] = events; return [self commit:state];
        }
        event[@"status"] = change[@"previousStatus"]; event[@"references"] = change[@"previousReferences"]; event[@"updatedAt"] = @(NSDate.date.timeIntervalSince1970); [event removeObjectForKey:@"autoChange"]; [event removeObjectForKey:@"autoSuggestion"];
        events[identifier] = event; state[@"events"] = events; return [self commit:state];
    }
}
- (BOOL)hasAutomaticSource:(NSString *)key chat:(NSString *)chat { @synchronized (self) { return [self.state[@"autoSeen"][chat] containsObject:key]; } }
- (BOOL)recordAutomaticCandidate:(NSDictionary *)message chat:(NSString *)chat {
    if (![message[@"isOutgoing"] boolValue]) return NO;
    NSString *text = message[@"content"], *key = message[@"messageKey"];
    if (![text isKindOfClass:NSString.class] || ![key isKindOfClass:NSString.class] || !key.length || !chat.length) return NO;
    if ([text hasSuffix:@"。"] || [text hasSuffix:@"！"]) text = [text substringToIndex:text.length-1];
    if ([self recordCompletion:text key:key chat:chat timestamp:[message[@"timestamp"] doubleValue]]) return YES;
    if ([text containsString:@"？"] || [text containsString:@"?"] || [text containsString:@"如果"] || [text containsString:@"可能"] || [text containsString:@"不"] || [text containsString:@"已经"]) return NO;
    NSDictionary *candidate = nil;
    if ([text hasPrefix:@"我答应"] || [text hasPrefix:@"我会发"] || [text hasPrefix:@"我来负责"] || [text hasPrefix:@"我承诺"]) candidate = [JGPTWorkspaceStore candidateForMessage:message chat:chat];
    else if ([@[@"好的，晚上发你", @"好，晚上发你", @"好的晚上发你", @"好的，晚上发你。"] containsObject:text]) {
        NSDictionary *prior = [message[@"previousMessage"] isKindOfClass:NSDictionary.class] ? message[@"previousMessage"] : nil;
        NSString *request = [prior[@"content"] isKindOfClass:NSString.class] ? prior[@"content"] : @"", *priorKey = prior[@"messageKey"];
        if ([request hasSuffix:@"。"]) request = [request substringToIndex:request.length-1];
        double at = [message[@"timestamp"] doubleValue], before = [prior[@"timestamp"] doubleValue];
        NSString *prefix = @"记得晚上把", *suffix = @"发给我";
        if ([prior[@"role"] isEqual:@"user"] && [priorKey isKindOfClass:NSString.class] && priorKey.length && before > 0 && at >= before && at-before <= 600 && [request hasPrefix:prefix] && [request hasSuffix:suffix] && request.length > prefix.length+suffix.length) {
            NSString *object = [request substringWithRange:NSMakeRange(prefix.length, request.length-prefix.length-suffix.length)];
            if (object.length <= 30 && ![object containsString:@"？"] && ![object containsString:@"不"]) candidate = @{@"title": [@"发送" stringByAppendingString:object], @"autoObject": object, @"detail": [NSString stringWithFormat:@"%@\n%@（晚上，具体时间待确认）", request,text], @"category": @"promise", @"confirmed": @NO, @"occurredAt": @0, @"dueAt": @0, @"chatID": chat, @"references": @[@{@"kind": @"message", @"chatID": chat, @"id": priorKey}, @{@"kind": @"message", @"chatID": chat, @"id": key}]};
        }
    }
    if (!candidate) return NO;
    @synchronized (self) {
        NSDictionary *seen = self.state[@"autoSeen"] ?: @{};
        NSArray *ids = seen[chat] ?: @[];
        if ([ids containsObject:key]) return NO;
        for (NSDictionary *e in self.events) for (NSDictionary *ref in e[@"references"]) if ([ref[@"chatID"] isEqual:chat] && [ref[@"id"] isEqual:key]) return NO;
        NSMutableDictionary *next = [self.state mutableCopy], *events = [self.state[@"events"] mutableCopy], *marks = [seen mutableCopy];
        NSMutableDictionary *row = [candidate mutableCopy]; NSString *eid = NSUUID.UUID.UUIDString;
        row[@"id"] = eid; row[@"origin"] = @"auto-rule"; row[@"status"] = @"open"; row[@"category"] = @"promise";
        row[@"createdAt"] = @(NSDate.date.timeIntervalSince1970); row[@"updatedAt"] = row[@"createdAt"];
        events[eid] = row; marks[chat] = [ids arrayByAddingObject:key]; next[@"events"] = events; next[@"autoSeen"] = marks;
        return [self commit:next];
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
