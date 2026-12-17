#import "JGPTTodoStore.h"
#import <float.h>
#import <math.h>

@interface JGPTTodoStore ()
@property (nonatomic, strong) NSRecursiveLock *lock;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *todos;
@end

@implementation JGPTTodoStore
+ (instancetype)shared { static id value; static dispatch_once_t once; dispatch_once(&once, ^{ value = [self new]; }); return value; }
- (instancetype)init { if ((self = [super init])) { _lock = [NSRecursiveLock new]; NSString *path = [self path]; NSData *raw = [NSData dataWithContentsOfFile:path]; NSError *parseError = nil; id obj = raw.length ? [NSJSONSerialization JSONObjectWithData:raw options:0 error:&parseError] : nil; NSDictionary *loaded = nil; if ([obj isKindOfClass:[NSDictionary class]] && [obj[@"todos"] isKindOfClass:[NSDictionary class]]) loaded = obj[@"todos"]; else if ([obj isKindOfClass:[NSDictionary class]]) { BOOL legacy = YES; for (id value in [obj allValues]) if (![value isKindOfClass:[NSDictionary class]]) { legacy = NO; break; } if (legacy) loaded = obj; } if (raw.length && (!loaded || parseError)) { NSString *backup = [path stringByAppendingString:@".corrupt"]; if (![NSFileManager.defaultManager fileExistsAtPath:backup]) [NSFileManager.defaultManager copyItemAtPath:path toPath:backup error:nil]; } _todos = [loaded mutableCopy] ?: [NSMutableDictionary dictionary]; } return self; }
- (NSString *)path { NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/WeChatAIAnalysis"]; [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil]; return [dir stringByAppendingPathComponent:@"assistant_todos.json"]; }
- (void)persist { NSData *d = [NSJSONSerialization dataWithJSONObject:@{@"version": @1, @"todos": self.todos ?: @{}} options:0 error:nil]; if (d) [d writeToFile:[self path] atomically:YES]; }
- (NSArray<NSDictionary *> *)todosWithStatus:(NSString *)status {
    [self.lock lock]; NSArray *all = [self.todos allValues]; NSMutableArray *filtered = [NSMutableArray array]; for (NSDictionary *v in all) if (!status.length || [v[@"status"] isEqualToString:status]) [filtered addObject:v];
    [filtered sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { double da = [a[@"dueAt"] doubleValue], db = [b[@"dueAt"] doubleValue]; if (da <= 0) da = DBL_MAX; if (db <= 0) db = DBL_MAX; return da < db ? NSOrderedAscending : (da > db ? NSOrderedDescending : [a[@"createdAt"] compare:b[@"createdAt"]]); }]; [self.lock unlock]; return filtered;
}
- (NSDictionary *)todo:(NSString *)todoId { [self.lock lock]; NSDictionary *v = [self.todos[todoId] copy]; [self.lock unlock]; return v; }
- (NSDictionary *)createTodo:(NSDictionary *)fields {
    NSString *title = fields[@"title"]; if (![title isKindOfClass:[NSString class]] || !title.length || title.length > 200) return nil;
    NSMutableDictionary *todo = [@{@"todoId": NSUUID.UUID.UUIDString.lowercaseString, @"title": title, @"detail": [fields[@"detail"] isKindOfClass:[NSString class]] ? [fields[@"detail"] substringToIndex:MIN([fields[@"detail"] length], 2000)] : @"", @"status": @"open", @"priority": @"normal", @"createdAt": @(NSDate.date.timeIntervalSince1970), @"dueAt": @0, @"completedAt": @0, @"inferred": @NO, @"confidence": @1.0} mutableCopy];
    if ([fields[@"dueAt"] respondsToSelector:@selector(doubleValue)] && isfinite([fields[@"dueAt"] doubleValue]) && [fields[@"dueAt"] doubleValue] > 0 && [fields[@"dueAt"] doubleValue] <= 4102444800.0) todo[@"dueAt"] = fields[@"dueAt"];
    if ([fields[@"inferred"] isKindOfClass:[NSNumber class]]) todo[@"inferred"] = fields[@"inferred"];
    if ([fields[@"confidence"] respondsToSelector:@selector(doubleValue)]) todo[@"confidence"] = @(MAX(0, MIN(1, [fields[@"confidence"] doubleValue])));
    if ([fields[@"priority"] isEqual:@"high"] || [fields[@"priority"] isEqual:@"low"]) todo[@"priority"] = fields[@"priority"];
    for (NSString *key in @[@"sourceMessageKey", @"sourceConversationId"]) if ([fields[key] isKindOfClass:[NSString class]]) todo[key] = fields[key];
    [self.lock lock]; self.todos[todo[@"todoId"]] = todo; [self persist]; [self.lock unlock]; return todo;
}
- (BOOL)updateTodo:(NSString *)todoId fields:(NSDictionary *)fields {
    if (!todoId.length || ![fields isKindOfClass:[NSDictionary class]]) return NO; NSSet *allowed = [NSSet setWithArray:@[@"title", @"detail", @"dueAt", @"priority"]];
    [self.lock lock]; NSMutableDictionary *v = [self.todos[todoId] mutableCopy]; if (!v) { [self.lock unlock]; return NO; }
    for (NSString *key in fields) if ([allowed containsObject:key]) { id value = fields[key]; if (([key isEqual:@"title"] || [key isEqual:@"detail"]) && [value isKindOfClass:[NSString class]] && [value length] <= ([key isEqual:@"title"] ? 200 : 2000)) v[key] = value; else if ([key isEqual:@"dueAt"] && [value respondsToSelector:@selector(doubleValue)] && isfinite([value doubleValue]) && [value doubleValue] >= 0 && [value doubleValue] <= 4102444800.0) v[key] = value; else if ([key isEqual:@"priority"] && [@[@"low", @"normal", @"high"] containsObject:value]) v[key] = value; }
    self.todos[todoId] = v; [self persist]; [self.lock unlock]; return YES;
}
- (BOOL)setStatus:(NSString *)status todo:(NSString *)todoId { if (![@[@"open", @"completed", @"cancelled"] containsObject:status]) return NO; [self.lock lock]; NSMutableDictionary *v = [self.todos[todoId] mutableCopy]; if (!v) { [self.lock unlock]; return NO; } v[@"status"] = status; v[@"completedAt"] = [status isEqual:@"completed"] ? @(NSDate.date.timeIntervalSince1970) : @0; self.todos[todoId] = v; [self persist]; [self.lock unlock]; return YES; }
- (BOOL)deleteTodo:(NSString *)todoId { [self.lock lock]; BOOL had = self.todos[todoId] != nil; [self.todos removeObjectForKey:todoId]; [self persist]; [self.lock unlock]; return had; }
@end
