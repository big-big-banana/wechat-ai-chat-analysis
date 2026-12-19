#import "JGPTMemoryAnnotator.h"
#import "JGPTClient.h"
#import "JGPTCommon.h"
#import "JGPTConfig.h"

// 系统提示：把用户批注翻译成对这条记忆的操作（只输出 JSON）
static NSString * const kAnnotateSystem =
    @"你只输出 JSON。任务：用户给一条已存在的长期记忆写了批注，你要判断这条批注对记忆意味着什么，"
    "并给出对这条记忆的处理方式。"
    "处理方式只有五种：update（批注更正/补充了记忆内容，或该上调/下调置信度）、"
    "supersede（批注说明旧记忆已过时/被推翻，用一条新记忆替代它）、"
    "disputed（批注和记忆冲突，但没有可靠依据判断谁对，两条都保留但标记争议）、"
    "expire（批注说明这条记忆已经失效/不再相关，把它标记成过期）、"
    "keep（批注不影响这条记忆，或只是补充了无关信息，什么都不改）。"
    "只基于批注和记忆本身判断，不脑补没出现的信息。"
    "输出格式：{\"action\":\"update|supersede|disputed|expire|keep\","
    "\"newContent\":\"当 action 是 update/supersede 时给修订后的记忆内容（一句话，不带犹豫语气；其它 action 给空字符串）\","
    "\"confidence\":0.0~1.0,"
    "\"reason\":\"一句话说明为什么这么处理\"}";

// 类型 → 中文名（喂给模型，让它知道在改哪种记忆）
static NSString *XMMemTypeName(JGPTMemoryType t) {
    switch (t) {
        case JGPTMemoryTypeProfile:    return @"基本信息";
        case JGPTMemoryTypePreference: return @"兴趣偏好";
        case JGPTMemoryTypeEvent:      return @"重要事件";
        case JGPTMemoryTypePromise:    return @"承诺约定";
        case JGPTMemoryTypeState:      return @"阶段性状态";
        case JGPTMemoryTypeInference:  return @"模型推断";
    }
    return @"其它";
}

@implementation JGPTMemoryAnnotator

- (void)annotateItem:(JGPTMemoryItem *)target
          annotation:(NSString *)annotation
             chatID:(NSString *)chatID
           completion:(void (^)(JGPTMemoryOp *op, NSError *error))completion {
    if (!target) {
        JGPTMemoryOp *noop = [[JGPTMemoryOp alloc] init];
        noop.op = JGPTMemoryOpKeep;
        noop.target = target;
        noop.reason = @"记忆为空，保持原样";
        [self finish:noop error:nil completion:completion];
        return;
    }
    if (!annotation.length) {
        JGPTMemoryOp *noop = [[JGPTMemoryOp alloc] init];
        noop.op = JGPTMemoryOpKeep;
        noop.target = target;
        noop.reason = @"批注为空，保持原样";
        [self finish:noop error:nil completion:completion];
        return;
    }
    JGPTConfig *c = [JGPTConfig shared];
    JGPTRequestGuard guard = [c externalGuardForChat:chatID memory:YES];
    if (!guard()) { [self finish:nil error:[NSError errorWithDomain:@"JGPTAuthorization" code:1 userInfo:@{NSLocalizedDescriptionKey:@"微信记忆未获外发授权"}] completion:completion]; return; }
    if (!c.apiKey.length && c.currentNeedsKey) {
        [self finish:nil error:[NSError errorWithDomain:@"微信 AI 会话分析" code:1
                                               userInfo:@{NSLocalizedDescriptionKey: @"还没填 API Key，去设置里配上再试"}]
             completion:completion];
        return;
    }

    NSString *memDesc = [NSString stringWithFormat:
                         @"【这条记忆】类型=%@ 内容=「%@」 置信度=%.2f\n【用户批注】%@",
                         XMMemTypeName(target.type), target.content, target.confidence, annotation];

    [[JGPTClient shared] chatWithSystem:kAnnotateSystem
                                   user:memDesc
                               laneName:@"memory"
                              temperature:0.0
                                maxTokens:0 guard:guard
                               completion:^(NSDictionary *json, NSString *raw, NSError *e) {
        if (e) { [self finish:nil error:e completion:completion]; return; }
        NSDictionary *parsed = [JGPTClient extractMessageContent:json] ? [JGPTClient parseJSONLoose:[JGPTClient extractMessageContent:json]] : nil;
        if (!parsed) parsed = [JGPTClient parseJSONLoose:raw];
        JGPTMemoryOp *op = [self opFromJSON:parsed target:target annotation:annotation chatID:chatID];
        [self finish:op error:nil completion:completion];
    }];
}

// 把模型输出翻译成一条 JGPTMemoryOp；解析不出就 Keep（安全兜底，不乱改）
- (JGPTMemoryOp *)opFromJSON:(NSDictionary *)parsed
                      target:(JGPTMemoryItem *)target
                  annotation:(NSString *)annotation
                      chatID:(NSString *)chatID {
    JGPTMemoryOp *op = [[JGPTMemoryOp alloc] init];
    op.target = target;
    op.reason = annotation; // 日志里带上用户批注，方便追溯"谁改的"

    id vAction = parsed[@"action"];
    NSString *action = ([vAction isKindOfClass:[NSString class]] ? [(NSString *)vAction lowercaseString] : @"");
    id vContent = parsed[@"newContent"];
    NSString *newContent = @"";
    if ([vContent isKindOfClass:[NSString class]]) {
        newContent = [(NSString *)vContent stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    double newConf = [parsed[@"confidence"] doubleValue];
    id vReason = parsed[@"reason"];
    NSString *reason = ([vReason isKindOfClass:[NSString class]] ? (NSString *)vReason : @"");

    // 批注原文记进 annotation 字段（无论哪种 action 都带上，详情页能看）
    target.annotation = annotation;
    target.updatedAt = [[NSDate date] timeIntervalSince1970];

    if ([action isEqualToString:@"update"]) {
        if (newContent.length && newConf > 0) {
            target.content = newContent;
            target.confidence = MIN(1.0, MAX(0.0, newConf));
            // 推断类置信度上限 0.8，不允许借批注偷偷升级成"事实"
            if (target.isModelInference) target.confidence = MIN(target.confidence, 0.8);
            op.op = JGPTMemoryOpUpdate;
            op.reason = reason.length ? [@"[批注更新] " stringByAppendingString:reason] : @"[批注更新]";
        } else {
            op.op = JGPTMemoryOpKeep;
            op.reason = @"批注未给出可落地的内容/置信度变更，保持原样";
        }
        return op;
    }
    if ([action isEqualToString:@"supersede"]) {
        if (newContent.length) {
            JGPTMemoryItem *rep = [JGPTMemoryItem new];
            rep.memoryId = [[NSUUID UUID] UUIDString];
            rep.chatID = chatID;
        rep.accountID = target.accountID; rep.subjectID = target.subjectID;
            rep.type = target.type;
            rep.content = newContent;
            rep.sourceMessageIds = target.sourceMessageIds;
            rep.occurredAt = target.occurredAt;
            rep.createdAt = target.updatedAt;
            rep.updatedAt = target.updatedAt;
            rep.confidence = (newConf > 0 ? MIN(1.0, MAX(0.0, newConf)) : target.confidence);
            rep.status = JGPTMemoryStatusActive;
            rep.isModelInference = target.isModelInference;
            rep.annotation = annotation;
            op.op = JGPTMemoryOpSupersede;
            op.replacement = rep;
            op.reason = reason.length ? [@"[批注替代] " stringByAppendingString:reason] : @"[批注替代]";
        } else {
            op.op = JGPTMemoryOpKeep;
            op.reason = @"批注未给出替代内容，保持原样";
        }
        return op;
    }
    if ([action isEqualToString:@"disputed"]) {
        JGPTMemoryItem *rep = [JGPTMemoryItem new];
        rep.memoryId = [[NSUUID UUID] UUIDString];
        rep.chatID = chatID;
        rep.accountID = target.accountID; rep.subjectID = target.subjectID;
        rep.type = target.type;
        rep.content = newContent.length ? newContent : annotation; // 没有修订内容就用批注本身作为争议的另一说法
        rep.createdAt = target.updatedAt;
        rep.updatedAt = target.updatedAt;
        rep.confidence = target.confidence;
        rep.status = JGPTMemoryStatusDisputed;
        rep.isModelInference = target.isModelInference;
        rep.annotation = annotation;
        op.op = JGPTMemoryOpMarkDisputed;
        op.replacement = rep;
        op.reason = reason.length ? [@"[批注标争议] " stringByAppendingString:reason] : @"[批注标争议]";
        return op;
    }
    if ([action isEqualToString:@"expire"]) {
        target.status = JGPTMemoryStatusExpired;
        op.op = JGPTMemoryOpUpdate; // 用 Update 改 status 字段
        op.reason = reason.length ? [@"[批注过期] " stringByAppendingString:reason] : @"[批注过期]";
        return op;
    }
    // 默认 / keep / 未知 action
    op.op = JGPTMemoryOpKeep;
    op.reason = reason.length ? [@"[批注无需变更] " stringByAppendingString:reason] : @"批注不影响这条记忆";
    return op;
}

- (void)finish:(JGPTMemoryOp *)op error:(NSError *)error completion:(void (^)(JGPTMemoryOp *op, NSError *error))completion {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (completion) completion(op, error);
    });
}

@end
