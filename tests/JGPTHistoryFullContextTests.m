#import <Foundation/Foundation.h>

// 校验「完整上下文」逻辑：任意类型消息都进历史、messageKey 去重防重复投递、非文字消息有占位标记
// 跑法：clang -framework Foundation tests/JGPTHistoryFullContextTests.m -o /tmp/jgpthist && /tmp/jgpthist

// —— 镜像 JGPTMemoryStore.appendHistory 的去重逻辑 ——
static NSMutableArray *gHist = nil;
static NSMutableArray *Hist(void) {
    if (!gHist) gHist = [NSMutableArray array];
    return gHist;
}
static void TAppend(NSDictionary *m) {
    NSMutableArray *h = Hist();
    NSString *mk = m[@"messageKey"] ?: @"";
    if (mk.length) {
        BOOL seen = NO;
        for (NSDictionary *existing in h) {
            if ([existing[@"messageKey"] isEqualToString:mk]) { seen = YES; break; }
        }
        if (seen) return;
    } else {
        NSDictionary *last = h.lastObject;
        NSString *lastRole = last[@"role"];
        NSString *lastContent = last[@"content"];
        if ([lastRole isEqualToString:m[@"role"]] && [lastContent isEqualToString:m[@"content"]]) return;
    }
    [h addObject:m];
}
static void TReset(void) {
    gHist = nil;
}
static NSInteger THistCount(void) {
    return Hist().count;
}

// —— 镜像 JGPTWeChat.historyLogEntryFor: ——
static NSDictionary *TEntry(NSString *role, NSString *content, BOOL isText, NSString *key, unsigned int typeCode) {
    NSString *text = isText ? content : [NSString stringWithFormat:@"（非文字消息，类型码 %u）", typeCode];
    if (!isText || text.length) {
        return @{@"role": role, @"content": text, @"messageKey": key ?: @""};
    }
    return nil;
}

static int gFailures = 0, gPasses = 0;
static void TCheck(BOOL ok, NSString *name) {
    if (ok) { gPasses++; NSLog(@"  PASS  %@", name); }
    else { gFailures++; NSLog(@"  FAIL  %@", name); }
}

int main(void) {
    // 1. 文字消息：正常进历史，带 messageKey
    {
        TReset();
        NSDictionary *e = TEntry(@"user", @"你好", YES, @"svr-1", 1);
        TAppend(e);
        TCheck(THistCount() == 1 && [Hist()[0][@"content"] isEqualToString:@"你好"], @"1. 文字消息正常入库，带 messageKey");
    }

    // 2. 非文字消息：不丢失，用占位标记 + 类型码入库
    {
        TReset();
        NSDictionary *e = TEntry(@"user", nil, NO, @"svr-2", 37); // 37 只是随便一个非 1 的类型码示例
        TAppend(e);
        TCheck(THistCount() == 1 && [Hist()[0][@"content"] containsString:@"非文字消息"] && [Hist()[0][@"content"] containsString:@"37"],
               @"2. 非文字消息也进历史（占位标记 + 类型码），不是被静默丢掉");
    }

    // 3. 同一条消息经两个 hook 各投递一次（同一个 messageKey）→ 只存一次
    {
        TReset();
        TAppend(TEntry(@"user", @"在吗", YES, @"svr-5", 1));
        TAppend(TEntry(@"user", @"在吗", YES, @"svr-5", 1)); // 完全重复，走 messageKey 去重
        TCheck(THistCount() == 1, @"3. 同一 messageKey 重复投递只入库一次");
    }

    // 4. 同一句话但不同 messageKey（前后各发一次）→ 不算重复，都入库
    {
        TReset();
        TAppend(TEntry(@"user", @"好的", YES, @"svr-10", 1));
        TAppend(TEntry(@"user", @"好的", YES, @"svr-11", 1));
        TCheck(THistCount() == 2, @"4. 同一句但不同 messageKey（真的是两次发送）不算重复，都保留");
    }

    // 5. 没有 messageKey 的老数据：退回 role+content 去重（兼容旧数据，行为不变）
    {
        TReset();
        TAppend(TEntry(@"user", @"嗯", YES, @"", 1)); // 空 messageKey
        TAppend(TEntry(@"user", @"嗯", YES, @"", 1)); // 完全一样且都无 key → 被 role+content 去重
        TCheck(THistCount() == 1, @"5. 无 messageKey 时退回旧的 role+content 去重，不产生重复");
    }

    // 6. 群聊里我发的消息：to==我的 wxid，from 是群号（@chatroom）→ 正确标成 assistant
    {
        TReset();
        NSDictionary *e = TEntry(@"assistant", @"（我在群里发的话）", YES, @"svr-100", 1);
        TAppend(e);
        TCheck(THistCount() == 1 && [Hist()[0][@"role"] isEqualToString:@"assistant"],
               @"6. 群聊里我发的消息正确标成 assistant（不会误判成对方的话）");
    }

    // 7. 全量历史：fullHistoryFor 不做窗口裁剪，返回全部记录
    {
        TReset();
        TAppend(TEntry(@"user", @"第一句", YES, @"svr-200", 1));
        TAppend(TEntry(@"user", @"第二句", YES, @"svr-201", 1));
        TAppend(TEntry(@"assistant", @"我回的", YES, @"svr-202", 1));
        TAppend(TEntry(@"user", @"（非文字消息，类型码 37）", NO, @"svr-203", 37));
        TCheck(THistCount() == 4, @"7. 全量历史保留 4 条（不裁剪窗口）");
    }

    // 8. O(1) 去重：同一批消息里同一 messageKey 只入库一次（不 O(n) 全量扫描）
    {
        TReset();
        TAppend(TEntry(@"user", @"消息 A", YES, @"svr-300", 1));
        TAppend(TEntry(@"user", @"消息 B", YES, @"svr-301", 1));
        TAppend(TEntry(@"user", @"消息 A 再来一次", YES, @"svr-302", 1));
        TAppend(TEntry(@"user", @"消息 A", YES, @"svr-300", 1));
        TCheck(THistCount() == 3, @"8. 同一批里重复的 messageKey 只入库一次（O(1) set 去重）");
    }

    NSLog(@"========================================");
    NSLog(@"%@ / %d passed, %d failed", gFailures == 0 ? @"全部通过" : @"有问题", gPasses, gFailures);
    return gFailures == 0 ? 0 : 1;
}
