#import <Foundation/Foundation.h>

@interface JGPTWorkspaceStore : NSObject
+ (instancetype)shared;
- (instancetype)initWithPath:(NSString *)path;
- (NSArray<NSDictionary *> *)events;
- (NSDictionary *)event:(NSString *)identifier;
- (NSDictionary *)saveEvent:(NSDictionary *)fields identifier:(NSString *)identifier removing:(NSString *)removedIdentifier;
- (NSDictionary *)applyAssistantEvent:(NSDictionary *)fields identifier:(NSString *)identifier operationID:(NSString *)operationID;
- (BOOL)undoAutomaticChange:(NSString *)identifier;
- (BOOL)hasAutomaticSource:(NSString *)key chat:(NSString *)chat;
- (BOOL)recordAutomaticCandidate:(NSDictionary *)message chat:(NSString *)chat;
- (BOOL)deleteEvent:(NSString *)identifier;
- (BOOL)isMarked:(NSString *)key chat:(NSString *)chat;
- (BOOL)setMarked:(BOOL)marked key:(NSString *)key chat:(NSString *)chat;
@end

@interface JGPTWorkspaceStore (Extraction)
+ (NSDictionary *)candidateForMessage:(NSDictionary *)message chat:(NSString *)chat;
@end
