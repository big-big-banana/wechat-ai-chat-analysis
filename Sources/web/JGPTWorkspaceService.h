#import <Foundation/Foundation.h>
typedef void (^JGPTWorkspaceReply)(NSDictionary *data, NSString *error);

@interface JGPTWorkspaceService : NSObject
- (void)request:(NSString *)method parameters:(NSDictionary *)parameters reply:(JGPTWorkspaceReply)reply;
- (void)invalidateConsent;
@end
