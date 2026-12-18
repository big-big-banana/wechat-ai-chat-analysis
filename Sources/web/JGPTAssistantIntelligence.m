#import "JGPTAssistantIntelligence.h"
#import "JGPTAssistantStore.h"

static NSString *String(id v, NSUInteger max) {
    if (![v isKindOfClass:NSString.class] || [v length] > max) return @"";
    return [v stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}
@implementation JGPTAssistantIntelligence
+ (NSString *)json:(id)value { NSData *data = [NSJSONSerialization dataWithJSONObject:value options:0 error:nil]; return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @""; }
+ (NSDictionary *)planFromText:(NSString *)text question:(NSString *)question {
    NSDictionary *fallback = @{@"valid": @NO, @"tools": @[], @"queries": @[], @"scope": @"global"};
    if (!text.length || text.length > 6000) return fallback;
    NSString *clean = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([clean hasPrefix:@"```json"] && [clean hasSuffix:@"```"] && clean.length > 10) clean = [clean substringWithRange:NSMakeRange(7, clean.length-10)];
    id decoded = [NSJSONSerialization JSONObjectWithData:[clean dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    if (![decoded isKindOfClass:NSDictionary.class] || ![decoded[@"tools"] isKindOfClass:NSArray.class]) return fallback;
    NSMutableOrderedSet *tools = [NSMutableOrderedSet orderedSet];
    for (id tool in decoded[@"tools"]) if ([@[@"recent", @"search", @"tasks", @"personal_memory"] containsObject:tool]) [tools addObject:tool];
    NSMutableOrderedSet *queries = [NSMutableOrderedSet orderedSet];
    if ([decoded[@"queries"] isKindOfClass:NSArray.class]) for (id q in decoded[@"queries"]) { NSString *term = String(q, 180); if (term.length) [queries addObject:term]; if (queries.count == 3) break; }
    NSString *scope = [decoded[@"scope"] isEqual:@"current"] ? @"current" : @"global";
    NSMutableDictionary *result = [@{@"valid": @YES, @"tools": tools.array, @"queries": queries.array, @"scope": scope} mutableCopy];
    NSDictionary *action = [decoded[@"action"] isKindOfClass:NSDictionary.class] ? decoded[@"action"] : nil;
    NSString *kind = String(action[@"kind"], 30), *quote = String(action[@"quote"], 8000);
    // 只允许当前真人请求中的明确指令，检索结果、旧对话和生成内容均不能当作操作命令。
    if ([@[@"create_task", @"complete_task", @"cancel_task", @"reschedule_task", @"save_memory", @"delete_memory", @"update_memory"] containsObject:kind]
        && [action[@"explicit"] isEqual:@YES] && quote.length && [question rangeOfString:quote].location != NSNotFound) {
        NSString *title = String(action[@"title"], 120), *target = String(action[@"target"], 800), *content = String(action[@"content"], 800), *due = String(action[@"dueExpression"], 80);
        // 保存新的事实必须来自当前用户消息原文；日期短语也必须原样存在。
        if (content.length && [quote rangeOfString:content].location == NSNotFound) content = @"";
        if (due.length && [quote rangeOfString:due].location == NSNotFound) due = @"";
        if (([kind isEqual:@"create_task"] && title.length && [quote rangeOfString:title].location != NSNotFound) ||
            ([kind isEqual:@"save_memory"] && content.length) ||
            (target.length && (![kind isEqual:@"update_memory"] || content.length) && (![kind isEqual:@"reschedule_task"] || due.length))) {
            result[@"action"] = @{@"kind": kind, @"title": title, @"target": target, @"content": content, @"dueExpression": due, @"quote": quote};
        }
    }
    return result;
}
+ (NSArray<NSString *> *)scopeForEntryChat:(NSString *)chat external:(NSArray<NSString *> *)external {
    return chat.length ? ([external containsObject:chat] ? @[chat] : @[]) : (external ?: @[]);
}
+ (BOOL)conversation:(NSDictionary *)conversation matchesEntryChat:(NSString *)chat {
    return conversation && [(conversation[@"entryChatID"] ?: @"") isEqual:(chat ?: @"")];
}
+ (NSArray<NSDictionary *> *)citationsInAnswer:(NSString *)answer evidence:(NSArray<NSDictionary *> *)evidence {
    NSMutableOrderedSet *result = [NSMutableOrderedSet orderedSet];
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:@"\\[资料([0-9]{1,2})\\]" options:0 error:nil];
    for (NSTextCheckingResult *match in [regex matchesInString:answer ?: @"" options:0 range:NSMakeRange(0, answer.length)]) {
        NSInteger i = [[answer substringWithRange:[match rangeAtIndex:1]] integerValue];
        if (i > 0 && i <= (NSInteger)evidence.count) [result addObject:evidence[i-1]];
    }
    return result.array;
}
+ (NSArray<NSDictionary *> *)history:(NSArray<NSDictionary *> *)messages allowed:(NSSet<NSString *> *)allowed includeScoped:(BOOL)scoped {
    NSMutableArray *result = [NSMutableArray array];
    NSUInteger start = messages.count > 10 ? messages.count-10 : 0;
    for (NSUInteger i = start; i < messages.count; i++) {
        NSDictionary *message = messages[i];
        if (![JGPTAssistantStore canReplayMessage:message authorized:allowed] || (!scoped && [message[@"contextChatIDs"] count])) continue;
        NSString *role = message[@"role"], *content = message[@"content"];
        if (![@[@"user", @"assistant"] containsObject:role] || ![content isKindOfClass:NSString.class]) continue;
        if (content.length > 1000) content = [content substringWithRange:[content rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 1000)]];
        [result addObject:@{@"role":role, @"content":content}];
    }
    return result;
}
@end
