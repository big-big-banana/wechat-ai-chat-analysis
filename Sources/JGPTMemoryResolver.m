#import "JGPTMemoryResolver.h"

// 仅相同内容及相同证据构成可证明的重放。不同语义的记录不能靠子串推断同一事项。
static BOOL XMReplay(JGPTMemoryItem *a, JGPTMemoryItem *b) {
    return a.type == b.type && a.isModelInference == b.isModelInference &&
        [a.chatID isEqual:b.chatID] && [(a.accountID ?: @"") isEqual:(b.accountID ?: @"")] && [(a.subjectID ?: @"") isEqual:(b.subjectID ?: @"")] && [a.content isEqual:b.content] &&
        a.sourceMessageIds.count && [[NSSet setWithArray:a.sourceMessageIds] isEqual:[NSSet setWithArray:b.sourceMessageIds ?: @[]]];
}

@implementation JGPTMemoryResolver

+ (NSDictionary *)verifiedPrimaryEvidenceForCandidate:(NSDictionary *)candidate transcript:(NSArray<NSDictionary *> *)transcript {
    if (![candidate isKindOfClass:NSDictionary.class]) return nil;
    NSString *key=candidate[@"primarySourceId"], *quote=candidate[@"evidenceText"], *subject=candidate[@"subjectID"], *kind=candidate[@"changeKind"], *assertion=candidate[@"assertionKind"];
    if (![key isKindOfClass:NSString.class] || !key.length || ![quote isKindOfClass:NSString.class] || !quote.length ||
        ![kind isKindOfClass:NSString.class] || ![@[@"new",@"update",@"correct",@"cancel",@"historical",@"dispute"] containsObject:kind] ||
        ![assertion isKindOfClass:NSString.class] || ![@[@"self_report",@"inference"] containsObject:assertion]) return nil;
    BOOL inference=[candidate[@"type"] isEqual:@"inference"];
    if (inference != [assertion isEqual:@"inference"]) return nil;
    if (inference && ![kind isEqual:@"new"]) return nil;
    id target=candidate[@"targetMemoryId"];
    if (target && ![target isKindOfClass:NSString.class]) return nil;
    id localTarget=candidate[@"targetCandidateId"], localId=candidate[@"candidateId"];
    if ((localTarget && ![localTarget isKindOfClass:NSString.class]) || (localId && ![localId isKindOfClass:NSString.class])) return nil;
    if (([target length] && [localTarget length]) || ([kind isEqual:@"new"] && ([target length] || [localTarget length]))) return nil;
    NSArray *ids=candidate[@"sourceMessageIds"];
    if (![ids isKindOfClass:NSArray.class] || ![ids containsObject:key]) return nil;
    NSDictionary *primary=nil;
    for (NSDictionary *entry in transcript) if ([entry[@"messageKey"] isEqual:key]) { if (primary) return nil; primary=entry; }
    if (!primary || ![primary[@"content"] isEqual:quote] || ![primary[@"accountID"] isKindOfClass:NSString.class] || ![primary[@"accountID"] length]) return nil;
    if (!inference && (![subject isKindOfClass:NSString.class] || !subject.length || ![primary[@"directionVerified"] isEqual:@YES] || ![primary[@"senderID"] isEqual:subject] || ![primary[@"timestamp"] isKindOfClass:NSNumber.class] || [primary[@"timestamp"] doubleValue]<=0)) return nil;
    return primary;
}

+ (NSArray<JGPTMemoryOp *> *)resolveCandidates:(NSArray<JGPTMemoryItem *> *)candidates relatedMemories:(NSArray<JGPTMemoryItem *> *)related {
    NSArray *ordered=[candidates sortedArrayWithOptions:NSSortStable usingComparator:^NSComparisonResult(JGPTMemoryItem *a,JGPTMemoryItem *b){return [@(a.evidenceTime) compare:@(b.evidenceTime)];}];
    NSMutableArray *shadow=[NSMutableArray array], *ops=[NSMutableArray array];
    for (JGPTMemoryItem *old in related) [shadow addObject:[JGPTMemoryItem itemWithDictionary:old.dictionaryRepresentation]];
    // 只沿本批已验证的版本关系追踪，不猜测历史上未明示的关联。
    NSMutableDictionary<NSString *,NSString *> *redirect=[NSMutableDictionary dictionary];
    for (JGPTMemoryItem *candidate in ordered) {
        JGPTMemoryItem *replay=nil;
        for (JGPTMemoryItem *old in shadow) if (XMReplay(candidate,old)) { replay=old; break; }
        if (replay) { if (candidate.memoryId.length && replay.memoryId.length) redirect[candidate.memoryId]=replay.memoryId; continue; }
        NSString *target=candidate.targetMemoryId; NSMutableSet *visited=[NSMutableSet set];
        while (target.length && redirect[target] && ![visited containsObject:target]) { [visited addObject:target]; target=redirect[target]; }
        if (target.length) candidate.targetMemoryId=target;
        NSArray *resolved=[self resolveCandidate:candidate relatedMemories:shadow];
        for (JGPTMemoryOp *op in resolved) {
            [ops addObject:op];
            if (op.op==JGPTMemoryOpAdd) [shadow addObject:[JGPTMemoryItem itemWithDictionary:op.target.dictionaryRepresentation]];
            else if (op.op==JGPTMemoryOpSupersede || op.op==JGPTMemoryOpMarkDisputed) {
                // op.target 是旧状态快照；改变 shadow 副本，不修改已经生成的操作。
                NSUInteger idx=[shadow indexOfObjectIdenticalTo:op.target];
                if (idx!=NSNotFound) {
                    JGPTMemoryItem *old=[JGPTMemoryItem itemWithDictionary:op.target.dictionaryRepresentation];
                    old.status=op.op==JGPTMemoryOpSupersede ? JGPTMemoryStatusSuperseded : JGPTMemoryStatusDisputed;
                    if (op.op==JGPTMemoryOpSupersede) old.supersededBy=op.replacement.memoryId;
                    shadow[idx]=old;
                }
                JGPTMemoryItem *next=[JGPTMemoryItem itemWithDictionary:op.replacement.dictionaryRepresentation];
                if (op.op==JGPTMemoryOpMarkDisputed) next.status=JGPTMemoryStatusDisputed;
                [shadow addObject:next];
                if (op.op==JGPTMemoryOpSupersede && next.status==JGPTMemoryStatusActive) redirect[op.target.memoryId]=next.memoryId;
            }
        }
    }
    return ops;
}

+ (NSArray<JGPTMemoryOp *> *)resolveCandidate:(JGPTMemoryItem *)candidate
                               relatedMemories:(NSArray<JGPTMemoryItem *> *)related {
    JGPTMemoryOp *op = [JGPTMemoryOp new];
    for (JGPTMemoryItem *existing in related) {
        if (XMReplay(candidate, existing)) {
            op.op = JGPTMemoryOpKeep;
            op.target = candidate;
            op.reason = @"相同内容及来源已记录";
            return @[op];
        }
    }
    // 显式指向旧记录，主体、类型、来源时间均一致才进行版本变更。
    NSString *kind = candidate.changeKind ?: @"new";
    BOOL transition = [@[@"update", @"correct", @"cancel", @"dispute"] containsObject:kind] || ([kind isEqual:@"historical"] && candidate.targetMemoryId.length);
    if (transition) {
        for (JGPTMemoryItem *existing in related) {
            if (![existing.memoryId isEqual:candidate.targetMemoryId] || existing.status != JGPTMemoryStatusActive ||
                ![existing.chatID isEqual:candidate.chatID] || existing.type != candidate.type || ![(existing.accountID ?: @"") isEqual:(candidate.accountID ?: @"")] ||
                !candidate.subjectID.length || ![candidate.subjectID isEqual:existing.subjectID] ||
                candidate.isModelInference || existing.isModelInference || !candidate.sourceMessageIds.count ||
                existing.evidenceTime <= 0 || candidate.evidenceTime <= existing.evidenceTime) continue;
            if ([kind isEqual:@"cancel"] || [kind isEqual:@"historical"]) candidate.status = JGPTMemoryStatusExpired;
            op.op = [kind isEqual:@"dispute"] ? JGPTMemoryOpMarkDisputed : JGPTMemoryOpSupersede;
            op.target = existing;
            op.replacement = candidate;
            op.reason = @"依据较新原文及明确目标更新版本";
            return @[op];
        }
        // 未确认的变更不能成为当前事实，也不能执行对旧记录的修改。
        candidate.status = JGPTMemoryStatusDisputed;
    } else if ([kind isEqual:@"historical"]) {
        candidate.status = JGPTMemoryStatusExpired;
    }
    op.op = JGPTMemoryOpAdd;
    op.target = candidate;
    op.reason = candidate.isModelInference ? @"新推断" : @"新事实";
    NSArray *ops = @[op];

    return ops;
}

@end
