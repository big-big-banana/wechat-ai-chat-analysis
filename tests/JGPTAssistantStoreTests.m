#import <Foundation/Foundation.h>
#import "../Sources/web/JGPTAssistantStore.h"
#import "../Sources/web/JGPTTodoStore.h"

static int passed = 0, failed = 0;
static void check(BOOL condition, NSString *name) { if (condition) { passed++; NSLog(@"PASS %@", name); } else { failed++; NSLog(@"FAIL %@", name); } }

int main(void) {
    @autoreleasepool {
        JGPTAssistantStore *assistant = JGPTAssistantStore.shared;
        NSString *conversationId = [assistant createConversation];
        check(conversationId.length > 0, @"assistant conversation create");
        check([assistant appendMessage:@{@"role": @"user", @"content": @"hello"} toConversation:conversationId], @"assistant user message append");
        check([assistant appendMessage:@{@"role": @"assistant", @"content": @"answer"} toConversation:conversationId], @"assistant response append");
        check([[assistant conversation:conversationId][@"messages"] count] == 2, @"assistant conversation read");
        check(![assistant appendMessage:@{@"role": @"system", @"content": @"invalid"} toConversation:conversationId], @"assistant role validation");
        [assistant setAuthorizedChatIDs:@[@"chat-a", @"chat-a", @"chat-b"]];
        check([assistant.authorizedChatIDs isEqual:@[@"chat-a", @"chat-b"]], @"authorization deduplicates");
        check([assistant deleteConversation:conversationId] && ![assistant conversation:conversationId], @"assistant conversation delete");

        JGPTTodoStore *todos = JGPTTodoStore.shared;
        NSDictionary *todo = [todos createTodo:@{@"title": @"call", @"detail": @"tomorrow", @"dueAt": @1900000000}];
        check(todo[@"todoId"] != nil && [todo[@"status"] isEqual:@"open"], @"todo create");
        check([todos updateTodo:todo[@"todoId"] fields:@{@"title": @"call back"}], @"todo update");
        check([[todos todo:todo[@"todoId"]][@"title"] isEqual:@"call back"], @"todo update readback");
        check([todos setStatus:@"completed" todo:todo[@"todoId"]], @"todo complete");
        check([todos deleteTodo:todo[@"todoId"]], @"todo delete");
    }
    NSLog(@"JGPT assistant stores: PASS %d / FAIL %d", passed, failed);
    return failed ? 1 : 0;
}
