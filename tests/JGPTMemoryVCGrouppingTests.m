#import <Foundation/Foundation.h>

// 记忆档案详情（JGPTMemoryDetailVC）分组/排序逻辑的本地校验，1:1 镜像 rebuildGroups 的核心判断，
// 不进 Tweak 包。跑法：clang -framework Foundation tests/JGPTMemoryVCGrouppingTests.m -o /tmp/jgptvcg && /tmp/jgptvcg

typedef NS_ENUM(NSInteger, GMemoryType) {
    GMemoryTypeProfile = 0, GMemoryTypePreference, GMemoryTypeEvent, GMemoryTypePromise, GMemoryTypeState, GMemoryTypeInference,
};

@interface GMemoryItem : NSObject
@property (nonatomic, assign) GMemoryType type;
@property (nonatomic, assign) double confidence;
@end
@implementation GMemoryItem
@end

// —— 镜像 JGPTMemoryVC.m rebuildGroups 的分组/排序规则 ——
static NSArray *GGroupForItems(NSArray<GMemoryItem *> *items) {
    NSArray *order = @[@(GMemoryTypeProfile), @(GMemoryTypePreference),
                       @(GMemoryTypeState), @(GMemoryTypeEvent), @(GMemoryTypePromise),
                       @(GMemoryTypeInference)];
    NSMutableArray *groups = [NSMutableArray array];
    for (NSNumber *t in order) {
        GMemoryType type = (GMemoryType)t.unsignedLongValue;
        NSMutableArray *arr = [NSMutableArray array];
        for (GMemoryItem *m in items) if (m.type == type) [arr addObject:m];
        [arr sortUsingComparator:^NSComparisonResult(GMemoryItem *a, GMemoryItem *b) {
            if (a.confidence != b.confidence) return a.confidence > b.confidence ? NSOrderedAscending : NSOrderedDescending;
            return NSOrderedAscending;
        }];
        if (arr.count || type == GMemoryTypeInference) [groups addObject:arr];
    }
    return groups;
}

static GMemoryItem *GItem(GMemoryType t, double conf) {
    GMemoryItem *m = [GMemoryItem new];
    m.type = t;
    m.confidence = conf;
    return m;
}

static int gFailures = 0, gPasses = 0;
static void GCheck(BOOL ok, NSString *name) {
    if (ok) { gPasses++; NSLog(@"  PASS  %@", name); }
    else { gFailures++; NSLog(@"  FAIL  %@", name); }
}

int main(void) {
    // 1. 类型顺序固定：Profile > Preference > State > Event > Promise > Inference
    {
        GMemoryItem *a = GItem(GMemoryTypeInference, 0.5);
        GMemoryItem *b = GItem(GMemoryTypeProfile, 0.9);
        GMemoryItem *c = GItem(GMemoryTypePreference, 0.8);
        NSArray *groups = GGroupForItems(@[a, b, c]);
        GCheck(groups.count == 3, @"1. 有 3 种类型 → 3 组（Inference 组即使空也要占位，这里非空）");
        GCheck(((GMemoryItem *)groups[0][0]).type == GMemoryTypeProfile, @"2a. 第一组是 Profile（不是乱序）");
        GCheck(((GMemoryItem *)groups[1][0]).type == GMemoryTypePreference, @"2b. 第二组是 Preference");
        GCheck(((GMemoryItem *)((NSArray *)groups.lastObject).firstObject).type == GMemoryTypeInference, @"2c. Inference 永远在最后一组");
    }

    // 2. 组内按 confidence 从高到低排
    {
        GMemoryItem *low = GItem(GMemoryTypeProfile, 0.4);
        GMemoryItem *mid = GItem(GMemoryTypeProfile, 0.7);
        GMemoryItem *high = GItem(GMemoryTypeProfile, 0.95);
        NSArray *groups = GGroupForItems(@[low, mid, high]);
        GCheck([(NSArray *)groups[0] count] == 3, @"3. 同一类型 3 条 → 一组 3 条");
        GCheck(((GMemoryItem *)groups[0][0]).confidence == 0.95, @"4a. 组内第 1 条是置信度最高的");
        GCheck(((GMemoryItem *)groups[0][2]).confidence == 0.4, @"4b. 组内最后一条是置信度最低的");
    }

    // 3. Inference 组为空也占位（UI 上始终能看到"模型推断（0）"，不给用户"忘了还有这层"的错觉）
    {
        GMemoryItem *onlyFact = GItem(GMemoryTypeEvent, 0.9);
        NSArray *groups = GGroupForItems(@[onlyFact]);
        GCheck(groups.count == 2, @"5. 只有 1 条事实、没有推断 → 仍然有 2 组（事实组 + 空推断组）");
        GCheck([(NSArray *)groups.lastObject count] == 0, @"6. 最后一组（Inference）是空的，但组还在");
    }

    NSLog(@"========================================");
    NSLog(@"%@ / %d passed, %d failed", gFailures == 0 ? @"全部通过" : @"有问题", gPasses, gFailures);
    return gFailures == 0 ? 0 : 1;
}
