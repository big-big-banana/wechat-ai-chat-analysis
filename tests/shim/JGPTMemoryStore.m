// 测试用内存版 JGPTMemoryStore：实现检索测试需要的最小接口，不碰磁盘/不引 UIKit。
#import "JGPTMemoryStore.h"
#import "JGPTModels.h"

static NSMutableDictionary<NSString *, NSArray *> *gHist = nil;      // chat -> entries
static NSMutableDictionary<NSString *, NSMutableArray<NSDictionary *> *> *gMem = nil; // chat -> memory item dicts

@implementation JGPTMemoryStore
+ (instancetype)shared { static JGPTMemoryStore *s; static dispatch_once_t t; dispatch_once(&t,^{ s=[[JGPTMemoryStore alloc] init]; }); return s; }
- (instancetype)init { if(self=[super init]){ @synchronized(self){ if(!gHist){gHist=[NSMutableDictionary dictionary];gMem=[NSMutableDictionary dictionary];} } } return self; }
- (NSArray<NSDictionary *> *)historyFor:(NSString *)wxid { @synchronized(self){ return gHist[wxid] ?: @[]; } }
- (NSArray<NSDictionary *> *)fullHistoryFor:(NSString *)wxid { return [self historyFor:wxid]; }
- (NSArray<NSString *> *)chatIDsWithHistory { @synchronized(self) { NSMutableArray *ids = [NSMutableArray array]; for (NSString *key in gHist) if ([gHist[key] count]) [ids addObject:key]; return ids; } }
// P4.3 ContextBuilder 窗口路径用到：最近 N 条只读窗口（limit<=0 取全部；原始记录不截断）
- (NSArray<NSDictionary *> *)recentHistoryFor:(NSString *)wxid limit:(NSInteger)limit {
    NSArray *h=[self historyFor:wxid]; if(!h.count||limit<=0)return h;
    if((NSInteger)h.count<=limit)return h;
    return [h subarrayWithRange:NSMakeRange((NSInteger)h.count-limit, limit)];
}
// P4.3 ContextBuilder 用到：相处笔记（shim 无 note 存储，返回 nil，等价于"无长期摘要"）
- (JGPTMemoryNote *)noteFor:(NSString *)wxid { return nil; }
- (NSInteger)insertHistoryEntries:(NSArray<NSDictionary *> *)entries for:(NSString *)wxid {
    @synchronized(self){
        NSMutableArray *cur=[gHist[wxid] mutableCopy] ?: [NSMutableArray array];
        NSMutableSet *seen=[NSMutableSet set];
        for(NSDictionary*e in cur){ NSString*k=e[@"messageKey"]; if([k isKindOfClass:[NSString class]]&&k.length)[seen addObject:k]; }
        NSInteger n=0;
        for(NSDictionary*e in entries){ NSString*k=e[@"messageKey"]; if(k.length&&[seen containsObject:k])continue; if(k.length)[seen addObject:k]; [cur addObject:e]; n++; }
        gHist[wxid]=cur;
    }
    return 0; // mock：返回值不影响测试逻辑（测试种数据用直接调用）
}
- (NSArray<JGPTMemoryItem *> *)activeItemsForChatID:(NSString *)chatID {
    @synchronized(self){
        NSMutableArray *out=[NSMutableArray array];
        for(NSDictionary*d in (gMem[chatID] ?: @[])){
            if(!([d[@"status"] integerValue]==0))continue; // 只要 active
            JGPTMemoryItem *m=[JGPTMemoryItem itemWithDictionary:d]; if(!m.chatID.length)m.chatID=chatID;
            [out addObject:m];
        }
        return out;
    }
}
- (BOOL)applyMemoryOps:(NSArray<JGPTMemoryOp *> *)ops {
    @synchronized(self){
        for(JGPTMemoryOp*op in ops){ if(op.op==JGPTMemoryOpAdd){ NSMutableArray*arr=gMem[op.target.chatID]?[gMem[op.target.chatID]mutableCopy]:[NSMutableArray array]; [arr addObject:[op.target dictionaryRepresentation]]; gMem[op.target.chatID]=arr; } }
    }
    return YES;
}
- (NSArray<NSDictionary *> *)historyEntriesForMessageKeys:(NSArray<NSString *> *)keys chat:(NSString *)wxid {
    @synchronized(self){
        NSMutableSet*want=[NSMutableSet setWithArray:keys]; NSMutableArray*out=[NSMutableArray array];
        for(NSDictionary*e in (gHist[wxid] ?: @[])){ NSString*k=e[@"messageKey"]; if([k isKindOfClass:[NSString class]]&&[want containsObject:k])[out addObject:e]; }
        return out;
    }
}
// 测试种数据 helper
+ (void)testSeedHistory:(NSArray *)entries forChat:(NSString *)chat { @synchronized([JGPTMemoryStore shared]){ gHist[chat]=[entries copy]; } }
// P4.3 测试用：种一条结构化记忆（直接写入 gMem，供 activeItemsForChatID / 记忆检索用）
+ (void)testSeedMemory:(JGPTMemoryItem *)item { @synchronized([JGPTMemoryStore shared]){ if(!gMem){gMem=[NSMutableDictionary dictionary];} NSMutableArray*arr=[gMem[item.chatID] mutableCopy] ?: [NSMutableArray array]; [arr addObject:[item dictionaryRepresentation]]; gMem[item.chatID]=arr; } }
// P4.3 测试用：跨用例重置（历史 + 记忆）
+ (void)resetAll { @synchronized([JGPTMemoryStore shared]){ gHist=[NSMutableDictionary dictionary]; gMem=[NSMutableDictionary dictionary]; } }
@end
