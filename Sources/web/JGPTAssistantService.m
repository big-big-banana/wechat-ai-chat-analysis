#import "JGPTAssistantService.h"
#import "JGPTJSBridge.h"
#import "JGPTWorkspaceService.h"
#import "JGPTAssistantStore.h"
#import "JGPTTodoStore.h"
#import "../JGPTMemoryStore.h"
#import "../JGPTContextBuilder.h"
#import "../JGPTContextPackage.h"
#import "../JGPTStream.h"
#import "../JGPTClient.h"
#import "../JGPTConfig.h"
#import "../JGPTModels.h"
#import "../search/JGPTSearchIndex.h"
#import "../time/JGPTTimeSemantics.h"

static NSError *JGPTServiceError(NSString *message) { return [NSError errorWithDomain:@"JGPTAssistantService" code:1 userInfo:@{NSLocalizedDescriptionKey: message ?: @"请求失败"}]; }

@interface JGPTAssistantService ()
@property (nonatomic, weak) JGPTJSBridge *bridge;
@property (nonatomic, strong) JGPTWorkspaceService *workspace;
@property (nonatomic, strong) NSMutableDictionary<NSString *, JGPTStream *> *streams;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *candidateCache;
@property (nonatomic, assign) BOOL invalidated;
@property (nonatomic, assign) NSUInteger authorizationEpoch;
@end

@implementation JGPTAssistantService
- (instancetype)initWithBridge:(JGPTJSBridge *)bridge { if ((self = [super init])) { _bridge = bridge; _workspace = [JGPTWorkspaceService new]; _streams = [NSMutableDictionary dictionary]; _candidateCache = [NSMutableDictionary dictionary]; } return self; }
- (void)reply:(NSString *)rid data:(NSDictionary *)data error:(NSError *)error {
    if (self.invalidated || !self.bridge) return;
    if (!error && data) { NSData *encoded = [NSJSONSerialization dataWithJSONObject:data options:0 error:nil]; if (encoded.length > 64000) { error = JGPTServiceError(@"返回结果过大，请缩小查询范围"); data = nil; } }
    if (error) [self.bridge sendResponseForRequestID:rid success:NO data:nil error:@{@"code": @"E_SERVICE", @"message": error.localizedDescription ?: @"请求失败"}];
    else [self.bridge sendResponseForRequestID:rid success:YES data:data ?: @{} error:nil];
}
- (void)handleRequest:(NSString *)rid method:(NSString *)method params:(NSDictionary *)params {
    if (self.invalidated) return;
    if ([method hasPrefix:@"workspace."]) {
        [self.workspace request:method parameters:params reply:^(NSDictionary *data, NSString *error) {
            [self reply:rid data:data error:data ? nil : JGPTServiceError(error)];
        }];
        return;
    }
    if ([method isEqual:@"history.getAuthorizedChats"]) { [self authorizedChats:rid]; return; }
    if ([method isEqual:@"history.setAuthorizedChats"]) { [self setAuthorizedChats:rid params:params]; return; }
    if ([method hasPrefix:@"chat."]) { [self handleChat:rid method:method params:params]; return; }
    if ([method hasPrefix:@"history."]) { [self handleHistory:rid method:method params:params]; return; }
    if ([method hasPrefix:@"memory."]) { [self handleMemory:rid method:method params:params]; return; }
    if ([method hasPrefix:@"todo."]) { [self handleTodo:rid method:method params:params]; return; }
    [self reply:rid data:nil error:JGPTServiceError(@"不支持的原生方法")];
}
- (NSArray<NSString *> *)validAuthorizedSelection:(id)value allowEmpty:(BOOL)allowEmpty error:(NSError **)error {
    if (![value isKindOfClass:[NSArray class]] || [value count] > 5) { if (error) *error = JGPTServiceError(@"会话范围格式无效，最多选择 5 个"); return nil; }
    NSArray *authorized = [JGPTAssistantStore.shared authorizedChatIDs]; NSMutableOrderedSet *selected = [NSMutableOrderedSet orderedSet];
    for (id chatID in value) {
        if (![chatID isKindOfClass:[NSString class]] || ![authorized containsObject:chatID]) { if (error) *error = JGPTServiceError(@"包含未授权会话"); return nil; }
        [selected addObject:chatID];
    }
    if (!allowEmpty && selected.count == 0) { if (error) *error = JGPTServiceError(@"请先选择已授权的会话范围"); return nil; }
    return selected.array;
}
- (void)authorizedChats:(NSString *)rid {
    NSArray *existing = [JGPTMemoryStore.shared chatIDsWithHistory]; NSArray *granted = JGPTAssistantStore.shared.authorizedChatIDs;
    NSMutableArray *items = [NSMutableArray array]; for (NSString *chatID in existing) [items addObject:@{@"chatID": chatID, @"authorized": @([granted containsObject:chatID])}];
    [self reply:rid data:@{@"chats": items, @"authorizedChatIDs": granted} error:nil];
}
- (void)setAuthorizedChats:(NSString *)rid params:(NSDictionary *)params {
    id ids = params[@"chatIDs"]; NSArray *existing = [JGPTMemoryStore.shared chatIDsWithHistory];
    if (![ids isKindOfClass:[NSArray class]] || [ids count] > 5) { [self reply:rid data:nil error:JGPTServiceError(@"授权会话列表无效")]; return; }
    for (id chatID in ids) if (![chatID isKindOfClass:[NSString class]] || ![existing containsObject:chatID]) { [self reply:rid data:nil error:JGPTServiceError(@"只能授权已有历史数据的会话")]; return; }
    if (![JGPTAssistantStore.shared setAuthorizedChatIDs:ids]) {
        [self reply:rid data:nil error:JGPTServiceError(@"授权写入失败，原范围未变更。请检查本机存储后重试")]; return;
    }
    self.authorizationEpoch++;
    [self.workspace invalidateConsent];
    [self.candidateCache removeAllObjects];
    for (NSString *requestId in self.streams.allKeys) {
        [self cancelRequest:requestId];
        [self reply:requestId data:nil error:JGPTServiceError(@"授权范围已变更，请重新发起请求")];
    }
    [self reply:rid data:@{@"authorizedChatIDs": [JGPTAssistantStore.shared authorizedChatIDs]} error:nil];
}
- (NSString *)promptContextForPackage:(JGPTContextPackage *)pkg {
    NSMutableString *context = [NSMutableString string];
    if (pkg.history.length) [context appendFormat:@"\n\n[微信授权历史上下文]\n%@", pkg.history];
    if (pkg.memoryNote) { NSString *brief = [pkg.memoryNote brief]; if (brief.length) [context appendFormat:@"\n\n[长期记忆摘要，仅供参考]\n%@", brief]; }
    if (pkg.longTermMemories.count) { [context appendString:@"\n\n[结构化记忆-事实]"]; for (JGPTMemoryItem *item in pkg.longTermMemories) [context appendFormat:@"\n- %@ (confidence %.2f)", item.content ?: @"", item.confidence]; }
    if (pkg.longTermInferences.count) { [context appendString:@"\n\n[结构化记忆-推断，不是事实]"]; for (JGPTMemoryItem *item in pkg.longTermInferences) [context appendFormat:@"\n- %@ (confidence %.2f)", item.content ?: @"", item.confidence]; }
    if (pkg.searchedResults.count) { [context appendString:@"\n\n[查询检索结果]"]; for (JGPTSearchResult *hit in pkg.searchedResults) [context appendFormat:@"\n- %@", hit.content ?: @""]; }
    if (context.length > 2400) return [[context substringToIndex:2400] stringByAppendingString:@"\n[上下文已按长度限制截断]"];
    return context;
}
- (void)handleChat:(NSString *)rid method:(NSString *)method params:(NSDictionary *)p {
    JGPTAssistantStore *store = JGPTAssistantStore.shared;
    if ([method isEqual:@"chat.list"]) { NSArray *list = store.conversations; NSMutableArray *summaries = [NSMutableArray array]; for (NSDictionary *item in list) { if (summaries.count == 100) break; [summaries addObject:@{@"conversationId": item[@"conversationId"] ?: @"", @"title": item[@"title"] ?: @"新对话"}]; } [self reply:rid data:@{@"conversations": summaries} error:nil]; return; }
    NSString *cid = [p[@"conversationId"] isKindOfClass:[NSString class]] ? p[@"conversationId"] : @"";
    if ([method isEqual:@"chat.get"]) { NSDictionary *c = [store conversation:cid]; if (c) { NSMutableDictionary *view = [c mutableCopy]; NSArray *messages = c[@"messages"] ?: @[]; NSUInteger start = messages.count > 20 ? messages.count - 20 : 0; NSMutableArray *tail = [NSMutableArray array]; for (NSDictionary *m in [messages subarrayWithRange:NSMakeRange(start, messages.count - start)]) { NSMutableDictionary *copy = [m mutableCopy]; NSString *content = copy[@"content"]; if (content.length > 1500) copy[@"content"] = [[content substringToIndex:1500] stringByAppendingString:@"…"]; [tail addObject:copy]; } view[@"messages"] = tail; view[@"truncated"] = @(start > 0); c = view; } [self reply:rid data:c ? @{@"conversation": c} : nil error:c ? nil : JGPTServiceError(@"对话不存在")]; return; }
    if ([method isEqual:@"chat.delete"]) { [self reply:rid data:@{@"deleted": @([store deleteConversation:cid])} error:nil]; return; }
    if ([method isEqual:@"chat.cancel"]) { NSString *target = p[@"targetRequestId"]; [self cancelRequest:target]; [self reply:rid data:@{@"cancelled": @YES} error:nil]; return; }
    if (![method isEqual:@"chat.send"] && ![method isEqual:@"chat.regenerate"]) { [self reply:rid data:nil error:JGPTServiceError(@"不支持的聊天操作")]; return; }
    if (!JGPTConfig.shared.resolvedBase.length) { [self reply:rid data:nil error:JGPTServiceError(@"AI 接口地址未配置")]; return; }
    NSString *message = [p[@"message"] isKindOfClass:[NSString class]] ? p[@"message"] : @"";
    NSDictionary *conversation = [store conversation:cid];
    if (!message.length || message.length > 8000) { [self reply:rid data:nil error:JGPTServiceError(@"对话或消息内容无效")]; return; }
    NSError *authError = nil; NSArray *scope = [self validAuthorizedSelection:p[@"contextChatIDs"] ?: @[] allowEmpty:YES error:&authError];
    if (!scope) { [self reply:rid data:nil error:authError]; return; }
    BOOL regenerating = [method isEqual:@"chat.regenerate"];
    NSSet *authorized = [NSSet setWithArray:store.authorizedChatIDs];
    NSArray *msgs = conversation[@"messages"];
    NSUInteger end = msgs.count;
    if (regenerating) {
        while (end && ![msgs[end - 1][@"role"] isEqual:@"user"]) end--;
        if (!end || ![JGPTAssistantStore canReplayMessage:msgs[end - 1] authorized:authorized]) { [self reply:rid data:nil error:JGPTServiceError(@"原消息的授权已变更，请重新提问")]; return; }
        message = msgs[--end][@"content"];
    } else {
        if (!conversation) cid = [store createConversation];
        [store appendMessage:@{@"role": @"user", @"content": message, @"contextChatIDs": scope} toConversation:cid];
    }
    NSTimeInterval referenceTime = NSDate.date.timeIntervalSince1970;
    NSMutableString *context = [NSMutableString string];
    NSInteger perChatBudget = JGPTConfig.shared.contextBudget > 0 && scope.count ? MAX(1, JGPTConfig.shared.contextBudget / (NSInteger)scope.count) : 0;
    for (NSString *chatID in scope) {
        JGPTContextPackage *pkg = [JGPTContextBuilder packageForQuery:message chatID:chatID referenceTime:referenceTime windowLines:20 tokenBudget:perChatBudget];
        [context appendFormat:@"\n\n[会话 %@]\n%@", chatID, [self promptContextForPackage:pkg]];
    }
    NSString *system = [NSString stringWithFormat:@"你是用户在微信内使用的个人 AI 助手。清楚区分用户提供的信息、授权微信原文与推断；不要声称未检索到的内容是事实。只回答，不发送微信消息。%@", context];
    NSUInteger from = end > 8 ? end - 8 : 0;
    NSMutableOrderedSet *sources = [NSMutableOrderedSet orderedSetWithArray:scope];
    NSMutableArray *modelMessages = [NSMutableArray arrayWithObject:@{@"role": @"system", @"content": system}];
    for (NSUInteger i = from; i < end; i++) {
        NSDictionary *m = msgs[i];
        if (![JGPTAssistantStore canReplayMessage:m authorized:authorized]) continue;
        [sources addObjectsFromArray:m[@"contextChatIDs"]];
        NSString *content = m[@"content"] ?: @"";
        if (content.length > 1200) content = [[content substringToIndex:1200] stringByAppendingString:@"…"];
        [modelMessages addObject:@{@"role": m[@"role"] ?: @"user", @"content": content}];
    }
    NSArray *answerSources = sources.array;
    NSUInteger epoch = self.authorizationEpoch;
    [modelMessages addObject:@{@"role": @"user", @"content": message}];
    __weak typeof(self) weakSelf = self;
    __block BOOL started = NO;
    JGPTStream *stream = [JGPTStream startWithMessages:modelMessages laneName:@"assistant_h5" onDelta:^(NSString *delta, NSString *accumulated) {
        typeof(self) self = weakSelf; if (!self || self.invalidated || epoch != self.authorizationEpoch || !self.streams[rid]) return;
        [self.bridge pushEvent:@"assistant_delta" data:@{@"requestId": rid, @"conversationId": cid, @"delta": delta ?: @"", @"accumulated": accumulated ?: @""} toWebView:nil];
    } onFinish:^(NSString *answer, NSError *error) {
        typeof(self) self = weakSelf; if (!self || self.invalidated || epoch != self.authorizationEpoch || (started && !self.streams[rid])) return; [self.streams removeObjectForKey:rid];
        if (!error && answer.length) [store appendMessage:@{@"role": @"assistant", @"content": answer, @"contextChatIDs": answerSources} toConversation:cid];
        if (error) { [self.bridge pushEvent:@"assistant_error" data:@{@"requestId": rid, @"conversationId": cid, @"message": error.localizedDescription ?: @"请求失败"} toWebView:nil]; [self reply:rid data:nil error:error]; }
        else { [self.bridge pushEvent:@"assistant_completed" data:@{@"requestId": rid, @"conversationId": cid} toWebView:nil]; [self reply:rid data:@{@"conversationId": cid, @"answer": answer ?: @""} error:nil]; }
    }];
    started = stream != nil;
    if (started && !self.invalidated) self.streams[rid] = stream;
}
- (void)handleHistory:(NSString *)rid method:(NSString *)method params:(NSDictionary *)p {
    NSError *error = nil; NSArray *scope = [self validAuthorizedSelection:p[@"chatIDs"] ?: (p[@"chatID"] ? @[p[@"chatID"]] : @[]) allowEmpty:NO error:&error]; if (!scope) { [self reply:rid data:nil error:error]; return; }
    if ([method isEqual:@"history.search"]) {
        NSString *query = [p[@"query"] isKindOfClass:[NSString class]] ? p[@"query"] : @""; if (!query.length || query.length > 500) { [self reply:rid data:nil error:JGPTServiceError(@"搜索词无效")]; return; }
        NSInteger limit = [p[@"limit"] respondsToSelector:@selector(integerValue)] ? MAX(1, MIN(50, [p[@"limit"] integerValue])) : 20;
        NSTimeInterval referenceTime = NSDate.date.timeIntervalSince1970;
        JGPTQueryUnderstanding *understanding = [JGPTQueryUnderstandingBuilder understandRule:query referenceTime:referenceTime timezone:@"Asia/Shanghai"];
        JGPTTimeRef *timeRange = [p[@"timeRange"] isKindOfClass:[NSDictionary class]] ? [JGPTTimeRef refFromDictionary:p[@"timeRange"]] : understanding.timeRange;
        NSMutableArray *results = [NSMutableArray array];
        for (NSString *chatID in scope) { if (results.count >= 30) break; JGPTSearchIndex *index = [[JGPTSearchIndex alloc] initWithChatID:chatID]; for (JGPTSearchResult *hit in [index search:query backends:JGPTSearchBackendKeyword|JGPTSearchBackendTime limit:limit timeRange:timeRange]) { if (results.count >= 30) break; if (![hit.kind isEqual:@"message"]) continue; NSArray *keys = hit.sourceIds ?: @[]; NSArray *originals = keys.count ? [JGPTMemoryStore.shared historyEntriesForMessageKeys:keys chat:chatID] : @[]; for (NSDictionary *entry in originals) { if (results.count >= 30) break; NSString *content = [entry[@"content"] isKindOfClass:[NSString class]] ? entry[@"content"] : @""; if (content.length > 1200) content = [[content substringToIndex:1200] stringByAppendingString:@"…"]; [results addObject:@{@"content": content, @"chatID": chatID, @"messageKey": entry[@"messageKey"] ?: @"", @"timestamp": entry[@"timestamp"] ?: @0, @"sourceVerified": @YES}]; } } }
        [self reply:rid data:@{@"results": results} error:nil]; return;
    }
    if ([method isEqual:@"history.getDetail"]) { NSString *chatID = p[@"chatID"]; NSString *key = p[@"messageKey"]; if (![scope containsObject:chatID] || !key.length) { [self reply:rid data:nil error:JGPTServiceError(@"消息来源无效")]; return; } NSArray *entries = [JGPTMemoryStore.shared historyEntriesForMessageKeys:@[key] chat:chatID]; [self reply:rid data:entries.count ? @{@"message": entries.firstObject, @"sourceVerified": @YES} : nil error:entries.count ? nil : JGPTServiceError(@"原文未找到")]; return; }
    [self reply:rid data:nil error:JGPTServiceError(@"不支持的历史操作")];
}
- (NSString *)memoryType:(JGPTMemoryType)t { return @[@"profile", @"preference", @"event", @"promise", @"state", @"inference"][MIN((NSUInteger)t, 5)]; }
- (NSString *)memoryStatus:(JGPTMemoryStatus)s { return @[@"active", @"superseded", @"expired", @"disputed"][MIN((NSUInteger)s, 3)]; }
- (NSDictionary *)memoryDictionary:(JGPTMemoryItem *)m {
    return @{@"memoryId": m.memoryId ?: @"", @"chatID": m.chatID ?: @"", @"content": m.content ?: @"", @"type": [self memoryType:m.type], @"status": [self memoryStatus:m.status], @"confidence": @(m.confidence), @"sourceMessageIds": m.sourceMessageIds ?: @[], @"occurredAt": @(m.occurredAt), @"inferred": @(m.type == JGPTMemoryTypeInference || m.isModelInference), @"annotation": m.annotation ?: @""};
}
- (void)handleMemory:(NSString *)rid method:(NSString *)method params:(NSDictionary *)p {
    NSArray *scope = [self validAuthorizedSelection:p[@"chatIDs"] ?: (p[@"chatID"] ? @[p[@"chatID"]] : @[]) allowEmpty:NO error:nil]; if (!scope) { [self reply:rid data:nil error:JGPTServiceError(@"记忆查询仅限已授权会话")]; return; }
    NSString *typeFilter = [p[@"type"] isKindOfClass:[NSString class]] && [p[@"type"] length] ? p[@"type"] : nil;
    NSString *statusFilter = [p[@"status"] isKindOfClass:[NSString class]] && [p[@"status"] length] ? p[@"status"] : nil;
    NSMutableArray *out = [NSMutableArray array]; NSString *memoryId = p[@"memoryId"];
    if ([method isEqual:@"memory.getDetail"] && memoryId.length) { JGPTMemoryItem *item = [JGPTMemoryStore.shared itemWithId:memoryId]; if (item && [scope containsObject:item.chatID]) [out addObject:[self memoryDictionary:item]]; }
    else if ([method isEqual:@"memory.list"] || [method isEqual:@"memory.getDetail"]) for (NSString *chatID in scope) { NSArray *items = [JGPTMemoryStore.shared itemsForChatID:chatID]; for (JGPTMemoryItem *item in items) { if (typeFilter && ![[self memoryType:item.type] isEqual:typeFilter]) continue; if (statusFilter && ![[self memoryStatus:item.status] isEqual:statusFilter]) continue; [out addObject:[self memoryDictionary:item]]; } }
    NSInteger limit = [p[@"limit"] respondsToSelector:@selector(integerValue)] ? MAX(1, MIN(50, [p[@"limit"] integerValue])) : 30; if (out.count > limit) [out removeObjectsInRange:NSMakeRange(limit, out.count - limit)];
    [self reply:rid data:@{@"memories": out, @"readOnly": @YES} error:nil];
}
- (void)handleTodo:(NSString *)rid method:(NSString *)method params:(NSDictionary *)p {
    JGPTTodoStore *store = JGPTTodoStore.shared; NSString *todoId = p[@"todoId"];
    if ([method isEqual:@"todo.list"]) { [self reply:rid data:@{@"todos": [store todosWithStatus:p[@"status"]]} error:nil]; return; }
    if ([method isEqual:@"todo.create"]) { NSMutableDictionary *fields = [NSMutableDictionary dictionary]; for (NSString *key in @[@"title", @"detail", @"dueAt", @"priority"]) if (p[key]) fields[key] = p[key]; NSDictionary *v = [store createTodo:fields]; [self reply:rid data:v ? @{@"todo": v} : nil error:v ? nil : JGPTServiceError(@"待办标题无效")]; return; }
    if ([method isEqual:@"todo.update"]) { BOOL ok = [store updateTodo:todoId fields:p]; [self reply:rid data:@{@"updated": @(ok)} error:nil]; return; }
    if ([method isEqual:@"todo.complete"] || [method isEqual:@"todo.cancel"]) { BOOL ok = [store setStatus:[method isEqual:@"todo.complete"] ? @"completed" : @"cancelled" todo:todoId]; [self reply:rid data:@{@"updated": @(ok)} error:nil]; return; }
    if ([method isEqual:@"todo.delete"]) { [self reply:rid data:@{@"deleted": @([store deleteTodo:todoId])} error:nil]; return; }
    if ([method isEqual:@"todo.confirmCandidates"]) { NSArray *ids = p[@"candidateIds"]; NSMutableArray *created = [NSMutableArray array]; for (NSString *candidateId in ids) { NSDictionary *candidate = self.candidateCache[candidateId]; if (candidate) { NSDictionary *v = [store createTodo:candidate]; if (v) [created addObject:v]; [self.candidateCache removeObjectForKey:candidateId]; } } [self reply:rid data:@{@"todos": created} error:nil]; return; }
    if ([method isEqual:@"todo.extractCandidates"]) { [self extractTodoCandidates:rid params:p]; return; }
    [self reply:rid data:nil error:JGPTServiceError(@"不支持的待办操作")];
}
- (void)extractTodoCandidates:(NSString *)rid params:(NSDictionary *)p {
    NSMutableString *source = [([p[@"text"] isKindOfClass:[NSString class]] ? p[@"text"] : @"") mutableCopy];
    NSTimeInterval referenceTime = 0;
    NSArray *scope = nil; NSError *authError = nil;
    if (p[@"chatID"] || p[@"chatIDs"]) { scope = [self validAuthorizedSelection:p[@"chatIDs"] ?: @[p[@"chatID"]] allowEmpty:NO error:&authError]; if (!scope) { [self reply:rid data:nil error:authError]; return; } }
    if (source.length > 8000) { [self reply:rid data:nil error:JGPTServiceError(@"待办提取文本过长")]; return; }
    NSString *conversationId = [p[@"conversationId"] isKindOfClass:[NSString class]] ? p[@"conversationId"] : @"";
    NSDictionary *conversation = conversationId.length ? [JGPTAssistantStore.shared conversation:conversationId] : nil;
    NSSet *authorized = [NSSet setWithArray:JGPTAssistantStore.shared.authorizedChatIDs];
    if (conversation) for (NSDictionary *entry in conversation[@"messages"]) { if (![JGPTAssistantStore canReplayMessage:entry authorized:authorized]) continue; [source appendFormat:@"\n%@：%@", [entry[@"role"] isEqual:@"assistant"] ? @"AI" : @"用户", entry[@"content"] ?: @""]; if ([entry[@"role"] isEqual:@"user"] && [entry[@"createdAt"] respondsToSelector:@selector(doubleValue)]) referenceTime = [entry[@"createdAt"] doubleValue]; }
    if (!conversation && source.length && !scope.count) referenceTime = NSDate.date.timeIntervalSince1970;
    if (!source.length && scope.count) { for (NSString *chatID in scope) { NSArray *history = [JGPTMemoryStore.shared recentHistoryFor:chatID limit:30]; for (NSDictionary *entry in history) [source appendFormat:@"\n%@", entry[@"content"] ?: @""]; } }
    if (!source.length) { [self reply:rid data:nil error:JGPTServiceError(@"没有可用于提取的授权文本")]; return; }
    if (source.length > 16000) { [self reply:rid data:nil error:JGPTServiceError(@"提取范围过大，请缩小范围")]; return; }
    NSUInteger epoch = self.authorizationEpoch;
    NSString *system = @"从用户提供的文本提取可能的待办，输出纯 JSON 数组，每项仅含 title, detail, dueExpression(原文中的截止时间短语，没有则空字符串), inferred(true/false), confidence。仅提取明确任务；不要推测截止时间，不要输出 Unix 时间。所有结果都只是候选，必须用户确认才保存。";
    [JGPTClient.shared chatWithSystem:system user:source laneName:@"assistant_todo_extract" completion:^(NSDictionary *json, NSString *raw, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
        if (self.invalidated) return;
        if (epoch != self.authorizationEpoch) { [self reply:rid data:nil error:JGPTServiceError(@"授权范围已变更，请重新提取")]; return; }
        if (error) { [self reply:rid data:nil error:error]; return; }
        NSString *text = [JGPTClient extractMessageContent:json] ?: raw ?: @""; NSRange range = [text rangeOfString:@"[" options:0]; NSRange end = [text rangeOfString:@"]" options:NSBackwardsSearch];
        NSArray *items = (range.location != NSNotFound && end.location != NSNotFound && end.location >= NSMaxRange(range)) ? [NSJSONSerialization JSONObjectWithData:[[text substringWithRange:NSMakeRange(range.location, end.location - range.location + 1)] dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil] : nil;
        NSMutableArray *candidates = [NSMutableArray array]; for (NSDictionary *item in items) if ([item isKindOfClass:[NSDictionary class]] && [item[@"title"] isKindOfClass:[NSString class]] && [item[@"title"] length]) { NSString *dueExpression = [item[@"dueExpression"] isKindOfClass:[NSString class]] ? item[@"dueExpression"] : @""; NSTimeInterval dueAt = 0; if (referenceTime > 0 && dueExpression.length) { JGPTTimeRef *resolved = [JGPTRelativeTime resolve:dueExpression referenceTime:referenceTime timezone:@"Asia/Shanghai"]; if (resolved.anchor > 0) dueAt = resolved.anchor; } NSMutableDictionary *candidate = [NSMutableDictionary dictionaryWithDictionary:@{@"title": [item[@"title"] substringToIndex:MIN([item[@"title"] length], 200)], @"detail": [item[@"detail"] isKindOfClass:[NSString class]] ? [item[@"detail"] substringToIndex:MIN([item[@"detail"] length], 2000)] : @"", @"dueAt": @(dueAt), @"dueExpression": dueExpression, @"inferred": @YES, @"confidence": @(MAX(0, MIN(1, ([item[@"confidence"] respondsToSelector:@selector(doubleValue)] ? [item[@"confidence"] doubleValue] : 0))))}]; if (conversationId.length) candidate[@"sourceConversationId"] = conversationId; else if (scope.count == 1) candidate[@"sourceConversationId"] = scope.firstObject; candidate[@"candidateId"] = NSUUID.UUID.UUIDString.lowercaseString; self.candidateCache[candidate[@"candidateId"]] = candidate; [candidates addObject:candidate]; }
        [self reply:rid data:@{@"candidates": candidates, @"requiresConfirmation": @YES} error:nil];
        });
    }];
}
- (void)cancelRequest:(NSString *)requestId { JGPTStream *stream = self.streams[requestId]; if (stream) { [stream cancel]; [self.streams removeObjectForKey:requestId]; [self.bridge pushEvent:@"assistant_cancelled" data:@{@"requestId": requestId ?: @""} toWebView:nil]; } }
- (void)invalidate { self.invalidated = YES; [self.workspace invalidateConsent]; for (NSString *rid in self.streams.allKeys) [self.streams[rid] cancel]; [self.streams removeAllObjects]; [self.candidateCache removeAllObjects]; self.bridge = nil; }
@end
