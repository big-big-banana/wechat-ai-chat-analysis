#import <Foundation/Foundation.h>
@class JGPTJSBridge;

@interface JGPTAssistantService : NSObject
- (instancetype)initWithBridge:(JGPTJSBridge *)bridge;
- (void)handleRequest:(NSString *)requestId method:(NSString *)method params:(NSDictionary *)params;
- (void)cancelRequest:(NSString *)requestId;
- (void)invalidate;
@end
