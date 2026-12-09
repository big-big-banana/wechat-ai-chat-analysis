#import "JGPTProbe.h"
#import <objc/runtime.h>

static NSString *XMTypeDesc(const char *enc) {
    if (!enc || !enc[0]) return @"?";
    NSString *s = [NSString stringWithUTF8String:enc];
    switch (enc[0]) {
        case 'c': case 'C': return s;
        case 'i': case 'I': case 's': case 'S': case 'h': case 'H': case 'l':
        case 'L': case 'q': case 'Q': return s;
        case 'f': case 'd': return s;
        case 'B': return s;
        case '@': {
            NSString *name = s.length > 1 ? [s substringFromIndex:1] : @"";
            NSRange r = [name rangeOfString:@"<"];
            if (r.location != NSNotFound) name = [name substringToIndex:r.location];
            return [NSString stringWithFormat:@"OBJ(%@)", name];
        }
        case '#': return [NSString stringWithFormat:@"CLASS(%@)", s.length > 1 ? [s substringFromIndex:1] : @""];
        case '^': return [NSString stringWithFormat:@"PTR(%@)", XMTypeDesc(enc + 1)];
        case '[': case '(': case '{': case 'r': return s;
        default: return s;
    }
}

// 统一的方法转储（实例/类方法共用，只改前缀标记）
static void XMDumpMethodList(Class c, BOOL classMethods, NSMutableString *out) {
    unsigned int count = 0;
    Method *methods = classMethods ? class_copyMethodList(object_getClass(c), &count)
                                   : class_copyMethodList(c, &count);
    if (!methods) return;
    for (unsigned int i = 0; i < count; i++) {
        Method m = methods[i];
        NSString *selName = NSStringFromSelector(method_getName(m));
        if (classMethods && [selName hasPrefix:@"_"]) continue; // 类方法跳过 runtime 内部
        char *ret = method_copyReturnType(m);
        unsigned int nargs = method_getNumberOfArguments(m);
        NSMutableString *argBuf = [NSMutableString string];
        for (unsigned int a = 2; a < nargs; a++) {
            char dst[8] = {0};
            method_getArgumentType(m, a, dst, sizeof(dst));
            [argBuf appendFormat:@"%@%@ ", XMTypeDesc(dst), (a + 1 < nargs) ? @"," : @""];
        }
        NSString *argStr = [argBuf stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        // 返回对象/整数/BOOL 的读取型方法打星，便于人工挑
        BOOL isRead = NO;
        if (ret) {
            char t = ret[0];
            if ((t == '@' || t == 'i' || t == 'I' || t == 'c' || t == 'C' || t == 'B'
                 || t == 'q' || t == 'Q' || t == 'l' || t == 'L')
                && ![selName hasPrefix:@"set"] && ![selName hasPrefix:@"init"]
                && ![selName hasPrefix:@"dealloc"]) {
                isRead = YES;
            }
        }
        NSString *marker = isRead ? @"*" : (classMethods ? @"+" : @" ");
        [out appendFormat:@"%@ %@ -> %@(%@)\n",
         marker, selName, ret ? XMTypeDesc(ret) : @"?", argStr];
        if (ret) free(ret);
    }
    free(methods);
}

@implementation JGPTProbe

+ (void)run {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self dump];
        });
    });
}

// 写盘版（微信启动 6 秒后自动跑）：内容与 +dumpText 完全一致
+ (void)dump {
    NSString *text = [self dumpText];
    if (text.length == 0) return;
    // 越狱机 WeChat 非沙盒，home 是 /var/mobile；硬编码避免 NSHomeDirectory 歧义
    NSString *dir = @"/var/mobile/Documents/WeChatAIAnalysis";
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [dir stringByAppendingPathComponent:@"probe_msgmgr.txt"];
    [text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSLog(@"[方法表探测] 已写入 %@", path);
}

// P0（第三阶段 3.0）：App 内生成方法表文本（不依赖磁盘），供设置页「诊断」查看/复制。
// 纯 objc runtime 只读（class_copyClassList / method / ivar），绝不调用被探测对象方法。
+ (NSString *)dumpText {
    NSArray *classNames = @[
        // 消息/联系人/群/会话四大类 + 消息持久化/会话列表候选类
        @"CMessageMgr", @"CMessageWrap", @"CContactMgr",
        @"CContactWrap", @"CMessageData", @"CMsgData", @"BaseMessageData",
        @"CGroupMgr", @"CChatroomMgr", @"CGroupWrap", @"CGroupInfo",
        @"WCSqliteMsg", @"WCSqlite", @"WCSqliteDB", @"WCSqliteMgr",
        @"MMNewSessionMgr", @"MMSessionMgr", @"MMMsgMgr"
    ];
    // 关键词兜底：selector 里带这些词的全量方法单独列一节，不依赖类名猜中
    NSArray *kw = @[@"RecentMsg", @"RecentMessage", @"ChatMessage", @"MessageInfo",
                    @"GetMessage", @"GetMsg", @"getMsg", @"getMessage",
                    @"History", @"MsgSvr", @"CreateTime",
                    @"queryMsg", @"selectMsg", @"loadMsg", @"MsgByTime", @"msgByTime"];

    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"probe %ld (UTC)\n", (long)[[NSDate date] timeIntervalSince1970]];
    // 微信版本号（顺手记一行，便于事后对版本）
    Class probeClass = NSClassFromString(@"CMessageMgr");
    NSBundle *wx = probeClass ? [NSBundle bundleForClass:probeClass] : nil;
    [out appendFormat:@"wechat_bundle=%@\n", wx ? (wx.infoDictionary[@"CFBundleShortVersionString"] ?: @"") : @""];

    unsigned int n = 0;
    Class *all = objc_copyClassList(&n);
    if (!all) return @"";

    // 第一轮：精确匹配类名
    for (unsigned int i = 0; i < n; i++) {
        const char *cname = class_getName(all[i]);
        if (!cname) continue;
        NSString *ns = [NSString stringWithUTF8String:cname];
        BOOL hit = NO;
        for (NSString *want in classNames) {
            if ([ns isEqualToString:want]) { hit = YES; break; }
        }
        if (!hit) continue;
        [out appendFormat:@"\n===== %s =====\n", cname];
        XMDumpMethodList(all[i], NO, out);
        [out appendString:@"--- ivars ---\n"];
        unsigned int vc = 0;
        Ivar *ivars = class_copyIvarList(all[i], &vc);
        for (unsigned int j = 0; j < vc; j++) {
            const char *name = ivar_getName(ivars[j]);
            const char *enc = ivar_getTypeEncoding(ivars[j]);
            [out appendFormat:@"  ivar %@ = %@\n",
             name ? [NSString stringWithUTF8String:name] : @"?",
             XMTypeDesc(enc)];
        }
        if (ivars) free(ivars);
        // 消息管理器/联系人/群/会话类额外转储类方法（历史查询常走 + 方法）
        if ([ns isEqualToString:@"CMessageMgr"] || [ns isEqualToString:@"CContactMgr"]
            || [ns isEqualToString:@"CGroupMgr"] || [ns isEqualToString:@"MMNewSessionMgr"]) {
            [out appendString:@"--- class methods ---\n"];
            XMDumpMethodList(all[i], YES, out);
        }
    }
    free(all);

    // 第二轮：关键词兜底——全量类表里 selector 含关键词的逐条列出（带类名 + 签名）
    // 粗筛类名前缀，避免扫几万个系统类（微信私有类基本以 C/WC/MM/Base/New 开头）
    [out appendString:@"\n===== KEYWORD MATCHES (all classes) =====\n"];
    n = 0;
    all = objc_copyClassList(&n);
    if (all) {
        for (unsigned int i = 0; i < n; i++) {
            Class c = all[i];
            const char *cname = class_getName(c);
            if (!cname) continue;
            NSString *ns = [NSString stringWithUTF8String:cname];
            if (![ns hasPrefix:@"C"] && ![ns hasPrefix:@"WC"] && ![ns hasPrefix:@"MM"]
                && ![ns hasPrefix:@"Base"] && ![ns hasPrefix:@"New"]) continue;
            unsigned int mc = 0;
            Method *ml = class_copyMethodList(c, &mc);
            if (!ml) continue;
            for (unsigned int j = 0; j < mc; j++) {
                NSString *selName = NSStringFromSelector(method_getName(ml[j]));
                BOOL kwHit = NO;
                for (NSString *k in kw) {
                    if ([selName containsString:k]) { kwHit = YES; break; }
                }
                if (!kwHit) continue;
                char *ret = method_copyReturnType(ml[j]);
                unsigned int nargs = method_getNumberOfArguments(ml[j]);
                NSMutableString *argBuf = [NSMutableString string];
                for (unsigned int a = 2; a < nargs; a++) {
                    char dst[8] = {0};
                    method_getArgumentType(ml[j], a, dst, sizeof(dst));
                    [argBuf appendFormat:@"%@%@ ", XMTypeDesc(dst), (a + 1 < nargs) ? @"," : @""];
                }
                [out appendFormat:@"KW %@.%@ -> %@(%@)\n",
                 ns, selName, ret ? XMTypeDesc(ret) : @"?",
                 [argBuf stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]];
                if (ret) free(ret);
            }
            free(ml);
        }
        free(all);
    }
    return out;
}

@end
