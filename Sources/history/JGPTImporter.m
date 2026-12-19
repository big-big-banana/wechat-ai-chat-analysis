#import "JGPTImporter.h"
#import "JGPTMemoryStore.h"
#import "JGPTWeChat.h"
#import "JGPTCommon.h"
#import <CommonCrypto/CommonDigest.h>

// LuN3cy 仓库 schema 的记录字段（见审计 §9）：
//   MsgSvrID   -> messageKey = "svr-<MsgSvrID>"（与现有 svr- 前缀直接兼容）
//   talker     -> wxid（会话号；群聊为 @chatroom）
//   is_sender  -> 1/0，决定 role
//   type_name  -> 消息类型名（text / image / voice ...），非文本给占位标记
//   CreateTime -> 秒级 Unix 时间戳（也接受毫秒）
// 同时兼容本项目导出器的中间格式：messageKey / role / content / timestamp 直取。
@implementation JGPTImporter

+ (BOOL)looksLikeRecord:(NSDictionary *)d {
    // 任一已知 schema 字段出现即认。用普通局部变量累加，避免
    // "return [a != nil || b ...];" 被编译器读成消息发送/数组字面量
    BOOL hit = NO;
    for (NSString *k in @[@"MsgSvrID", @"msgSvrID", @"messageKey", @"talker",
                          @"content", @"CreateTime", @"timestamp"]) {
        if (d[k] != nil) { hit = YES; break; }
    }
    return hit;
}

// 从一条记录的候选键里取字符串
+ (NSString *)str:(NSDictionary *)d keys:(NSArray<NSString *> *)keys {
    for (NSString *k in keys) {
        id v = d[k];
        if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) return v;
    }
    return nil;
}

+ (NSInteger)int:(NSDictionary *)d keys:(NSArray<NSString *> *)keys {
    for (NSString *k in keys) {
        id v = d[k];
        if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v integerValue];
        if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) return [(NSString *)v integerValue];
    }
    return 0;
}

+ (NSTimeInterval)time:(NSDictionary *)d keys:(NSArray<NSString *> *)keys {
    for (NSString *k in keys) {
        id v = d[k];
        if ([v isKindOfClass:[NSNumber class]]) {
            double t = [v doubleValue];
            // 毫秒级自动归一化
            if (t > 1e12) t = t / 1000.0;
            if (t > 0) return t;
        } else if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) {
            double t = [(NSString *)v doubleValue];
            if (t > 1e12) t = t / 1000.0;
            if (t > 0) return t;
        }
    }
    return 0;
}

+ (JGPTImportResult)importFile:(NSString *)jsonPath
                       intoChat:(NSString *)chat
                     inserted:(NSInteger *)insertedOut
                       errors:(NSArray<NSString *> **)errorsOut {
    if (insertedOut) *insertedOut = 0;
    if (errorsOut) *errorsOut = nil;

    NSData *data = [NSData dataWithContentsOfFile:jsonPath];
    if (!data.length) {
        if (errorsOut) *errorsOut = @[@"文件读取失败或为空"];
        return JGPTImportResultBadFile;
    }
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_CTX context; CC_SHA256_Init(&context);
    const unsigned char *bytes = data.bytes;
    for (NSUInteger offset = 0; offset < data.length;) {
        CC_LONG n = (CC_LONG)MIN(data.length - offset, (NSUInteger)1048576);
        CC_SHA256_Update(&context, bytes + offset, n); offset += n;
    }
    CC_SHA256_Final(digest, &context);
    NSMutableString *sourceHash = [NSMutableString string];
    for (NSUInteger i = 0; i < sizeof(digest); i++) [sourceHash appendFormat:@"%02x", digest[i]];
    // 宽容解析：顶层可以是 数组 / 字典(会话为键) / 带 records 字段的字典
    id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (!root) {
        if (errorsOut) *errorsOut = @[@"JSON 解析失败（编码或结构不对）"];
        return JGPTImportResultBadFile;
    }

    // 展平成 (wxid, record) 对
    NSMutableArray<NSDictionary *> *pairs = [NSMutableArray array];
    if ([root isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)root) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            [pairs addObject:@{ @"wxid": item[@"talker"] ?: item[@"chat"] ?: item[@"chatID"] ?: @"",
                                 @"record": item }];
        }
    } else if ([root isKindOfClass:[NSDictionary class]]) {
        id records = nil;
        for (NSString *k in @[@"records", @"messages", @"list", @"data"]) {
            if ([((NSDictionary *)root)[k] isKindOfClass:[NSArray class]]) { records = ((NSDictionary *)root)[k]; break; }
        }
        if ([records isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)records) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                [pairs addObject:@{ @"wxid": item[@"talker"] ?: item[@"chat"] ?: item[@"chatID"] ?: @"",
                                     @"record": item }];
            }
        } else {
            // 字典且键看起来是 wxid（值全为数组）：按会话分流
            for (NSString *wxid in (NSDictionary *)root) {
                id v = ((NSDictionary *)root)[wxid];
                if (![v isKindOfClass:[NSArray class]]) continue;
                for (id item in (NSArray *)v) {
                    if (![item isKindOfClass:[NSDictionary class]]) continue;
                    [pairs addObject:@{ @"wxid": wxid, @"record": item }];
                }
            }
        }
    }

    // 过滤有效记录（至少要认得出某种 schema）
    NSMutableArray *valid = [NSMutableArray array];
    for (NSDictionary *p in pairs) {
        if ([self looksLikeRecord:p[@"record"]]) [valid addObject:p];
    }
    if (!valid.count) {
        if (errorsOut) *errorsOut = @[@"没有可识别的记录（需要 MsgSvrID / messageKey / talker 等字段之一）"];
        return JGPTImportResultUnsupportedSchema;
    }

    // 按会话分组
    NSMutableDictionary<NSString *, NSMutableArray *> *byChat = [NSMutableDictionary dictionary];
    for (NSDictionary *p in valid) {
        NSString *wxid = chat.length ? chat : JGPTString(p[@"wxid"]);
        if (!wxid.length) continue;
        NSMutableArray *arr = byChat[wxid] ?: [NSMutableArray array];
        [arr addObject:p[@"record"]];
        byChat[wxid] = arr;
    }
    if (!byChat.count) {
        if (errorsOut) *errorsOut = @[@"记录缺少会话号（talker 字段）"];
        return JGPTImportResultNoRecords;
    }

    JGPTMemoryStore *store = [JGPTMemoryStore shared];
    NSInteger totalInserted = 0;
    NSMutableArray *errs = [NSMutableArray array];
    for (NSString *wxid in byChat) {
        NSArray *records = byChat[wxid];
        NSMutableArray *entries = [NSMutableArray array];
        NSUInteger rowIndex = 0;
        for (NSDictionary *d in records) {
            NSMutableDictionary *e = [NSMutableDictionary dictionary];
            NSString *position = [NSString stringWithFormat:@"import-%@-%lu", sourceHash, (unsigned long)rowIndex++];
            e[@"sourceRecordID"] = position;
            // 导入文件只能提供声称的身份，不能假定与当前登录账号相同。
            for (NSString *field in @[@"accountID", @"senderID", @"receiverID", @"rawFrom", @"rawTo"]) {
                NSString *value = [self str:d keys:@[field]];
                if (value.length) e[[@"imported_" stringByAppendingString:field]] = value;
            }
            e[@"directionVerified"] = @NO;
            // role：is_sender 优先，其次 messageKey/role 直取
            BOOL outgoing = NO;
            NSString *directRole = [self str:d keys:@[@"role"]];
            if (directRole.length) outgoing = [directRole isEqualToString:@"assistant"];
            else {
                int snd = [self int:d keys:@[@"is_sender", @"isSender"]];
                if (snd) outgoing = YES;
            }
            e[@"role"] = outgoing ? @"assistant" : @"user";
            e[@"isOutgoing"] = outgoing ? @1 : @0;

            // content：text/content 直取；非文本给占位（和现有 historyLogEntryFor: 风格一致）
            NSString *content = [self str:d keys:@[@"text", @"content", @"content_text"]];
            NSString *typeStr = [self str:d keys:@[@"type_name", @"type", @"msgType"]];
            if (content.length) {
                e[@"content"] = content;
            } else if (typeStr.length && ![[typeStr lowercaseString] containsString:@"text"]) {
                e[@"content"] = [NSString stringWithFormat:@"（非文字消息，类型 %@）", typeStr];
            }

            // messageKey：直接给的最优；否则由 MsgSvrID 构造 "svr-<id>"
            NSString *key = [self str:d keys:@[@"messageKey"]];
            if (!key.length) {
                int64_t svr = [self int64:d keys:@[@"MsgSvrID", @"msgSvrID", @"svrID"]];
                if (svr > 0) key = [NSString stringWithFormat:@"svr-%lld", svr];
            }
            e[@"messageKey"] = key.length ? key : position;

            // timestamp：CreateTime（秒/毫秒）或 timestamp
            NSTimeInterval ts = [self time:d keys:@[@"CreateTime", @"createTime", @"timestamp", @"time"]];
            if (ts > 0) e[@"timestamp"] = @((double)ts);
            [entries addObject:e];
        }
        // 按 timestamp 升序插入（无时间戳的追加到末尾，交给去重兜底）
        [entries sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            double ta = JGPTDouble(a[@"timestamp"]);
            double tb = JGPTDouble(b[@"timestamp"]);
            if (ta == 0 && tb == 0) return NSOrderedSame;
            if (ta == 0) return NSOrderedDescending;
            if (tb == 0) return NSOrderedAscending;
            return ta < tb ? NSOrderedAscending : (ta > tb ? NSOrderedDescending : NSOrderedSame);
        }];
        totalInserted += [store insertHistoryEntries:entries for:wxid];
        JGPTLog(@"[历史导入] 会话=%@ 记录=%lu 新入库=%ld", wxid, (unsigned long)records.count, totalInserted);
    }
    if (totalInserted < (NSInteger)valid.count && errs) {
        [errs addObject:[NSString stringWithFormat:@"去重跳过了 %ld 条（messageKey 已存在）",
                          (long)((NSInteger)valid.count - totalInserted)]];
    }
    if (errorsOut) *errorsOut = errs.count ? [errs copy] : nil;
    if (insertedOut) *insertedOut = totalInserted;
    return JGPTImportResultOK;
}

// int64 版本（MsgSvrID 是 n64，可能超 int32）
+ (int64_t)int64:(NSDictionary *)d keys:(NSArray<NSString *> *)keys {
    for (NSString *k in keys) {
        id v = d[k];
        if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v longLongValue];
        if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) return [(NSString *)v longLongValue];
    }
    return 0;
}

@end
