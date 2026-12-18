#import <Foundation/Foundation.h>
@class JGPTJSBridge;

@interface JGPTAssistantService : NSObject
@property (nonatomic, copy) NSString *entryChatID;
- (instancetype)initWithBridge:(JGPTJSBridge *)bridge;
- (void)handleRequest:(NSString *)requestId method:(NSString *)method params:(NSDictionary *)params;
- (void)cancelRequest:(NSString *)requestId;
- (void)invalidate;
@end
