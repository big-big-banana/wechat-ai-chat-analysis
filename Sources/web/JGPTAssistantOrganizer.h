#import <Foundation/Foundation.h>
@interface JGPTAssistantOrganizer : NSObject
+ (void)observeOutgoingMessage:(NSDictionary *)message chat:(NSString *)chat;
@end
