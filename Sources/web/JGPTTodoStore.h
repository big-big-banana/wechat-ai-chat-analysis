#import <Foundation/Foundation.h>

@interface JGPTTodoStore : NSObject
+ (instancetype)shared;
- (NSArray<NSDictionary *> *)todosWithStatus:(NSString *)status;
- (NSDictionary *)todo:(NSString *)todoId;
- (NSDictionary *)createTodo:(NSDictionary *)fields;
- (BOOL)updateTodo:(NSString *)todoId fields:(NSDictionary *)fields;
- (BOOL)setStatus:(NSString *)status todo:(NSString *)todoId;
- (BOOL)deleteTodo:(NSString *)todoId;
@end
