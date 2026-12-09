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

@implementation JGPTProbe

+ (void)run {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self dump];
        });
    });
}

+ (void)dump {
    NSArray *classNames = @[
        // P0（第三阶段 3.0）：方法表探测扩展到消息/联系人/群/会话四大类，
        // 外加全量 CMessageMgr 类方法（历史查询接口常以 + 方法或类方法暴露），
        // 以及一批关键词命中类（命名不确定，只按关键词捞，捞到就算证据）。
        @"CMessageMgr", @"CMessageWrap", @"CContactMgr",
        @"CContactWrap", @"CMessageData", @"CMsgData", @"BaseMessageData",
        @"CGroupMgr", @"CChatroomMgr", @"CGroupWrap", @"CGroupInfo",
        @"WCSqliteMsg", @"WCSqlite", @"WCSqliteDB", @"WCSqliteMgr",
        @"MMNewSessionMgr", @"MMSessionMgr", @"MMMsgMgr"
    ];
    // 关键词兜底：方法名里带这些词的全量方法单独列一节，方便人工挑读取接口
    NSArray *kw = @[@"RecentMsg", @"RecentMessage", @"ChatMessage", @"MessageInfo",
                    @"GetMessage", @"GetMsg", @"getMsg", @"getMessage",
                    @"History", @"MsgSvr", @"CreateTime", @"CreateTime",
                    @"queryMsg", @"selectMsg", @"loadMsg", @"MsgByTime", @"msgByTime"];
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"probe %ld (UTC)\\n", (long)[[NSDate date] timeIntervalSince1970]];
    // 微信版本号（如果能从 NSBundle 拿到的话顺手记一行，便于事后对版本）
    NSBundle *wx = [NSBundle bundleForClass:NSClassFromString(@"CMessageMgr") ?: [NSObject class]];
    [out appendFormat:@"wechat_bundle=%@\\n", wx ? (wx.infoDictionary[@"CFBundleShortVersionString"] ?: @"") : @""];

    // objc_copyClassList(NULL) 一次性返回全量类表（带 buffer，需 free）
    unsigned int n = 0;
    Class *all = objc_copyClassList(&n);
    if (!all) { [out appendString:@"objc_copyClassList failed\n"]; return; }

    // 第一轮：精确匹配类名（原有行为）
    for (unsigned int i = 0; i < n; i++) {
        const char *cname = class_getName(all[i]);
        if (!cname) continue;
        NSString *ns = [NSString stringWithUTF8String:cname];
        BOOL hit = NO;
        for (NSString *want in classNames) {
            if ([ns isEqualToString:want]) { hit = YES; break; }
        }
        if (!hit) continue;
        [out appendFormat:@"\\n===== %s =====\\n", cname];
        [self dumpMethods:all[i] into:out];
        [self dumpIvars:all[i] into:out];
        // CMessageMgr 额外转储类方法（+ 方法），历史查询常走类方法
        if ([ns isEqualToString:@"CMessageMgr"] || [ns isEqualToString:@"CContactMgr"]
            || [ns isEqualToString:@"CGroupMgr"] || [ns isEqualToString:@"MMNewSessionMgr"]) {
            [out appendString:@"--- class methods ---\\n"];
            [self dumpClassMethods:all[i] into:out];
        }
    }
    free(all);

    // 第二轮：关键词兜底——全量类的方法表里凡是 selector 含关键词的，逐条列出（带类名）
    [out appendString:@"\\n===== KEYWORD MATCHES (all classes) =====\\n"];
    n = 0;
    all = objc_copyClassList(&n);
    if (all) {
        for (unsigned int i = 0; i < n; i++) {
            Class c = all[i];
            const char *cname = class_getName(c);
            if (!cname) continue;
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
                [out appendFormat:@"KW %@.%@ -> %@(%@)\\n",
                 [NSString stringWithUTF8String:cname], selName,
                 ret ? XMTypeDesc(ret) : @"?",
                 [argBuf stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]];
                if (ret) free(ret);
            }
            free(ml);
        }
        free(all);
    }

    // 越狱机 WeChat 非沙盒，home 是 /var/mobile；硬编码避免 NSHomeDirectory 歧义
    NSString *dir = @"/var/mobile/Documents/WeChatAIAnalysis";
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [dir stringByAppendingPathComponent:@"probe_msgmgr.txt"];
    [out writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSLog(@"[方法表探测] 已写入 %@（含关键词兜底）", path);
}

+ (void)dumpMethods:(Class)c into:(NSMutableString *)out {
    unsigned int count = 0;
    Method *methods = class_copyMethodList(c, &count);
    for (unsigned int i = 0; i < count; i++) {
        Method m = methods[i];
        SEL sel = method_getName(m);
        NSString *selName = NSStringFromSelector(sel);
        char *ret = method_copyReturnType(m);
        unsigned int nargs = method_getNumberOfArguments(m);   // 含 self + _cmd
        NSMutableString *argBuf = [NSMutableString string];
        for (unsigned int a = 2; a < nargs; a++) {   // 从第 3 个起才是真参数
            char dst[8] = {0};
            method_getArgumentType(m, a, dst, sizeof(dst));
            NSString *one = XMTypeDesc(dst);
            [argBuf appendFormat:@"%@%@ ", one, (a + 1 < nargs) ? @"," : @""];
        }
        NSString *argStr = [argBuf stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        BOOL isRead = NO;
        if (ret) {
            char t = ret[0];
            if ((t == '@' || t == 'i' || t == 'I' || t == 'c' || t == 'C' || t == 'B'
                 || t == 'q' || t == 'Q' || t == 'l' || t == 'L')
                && ![selName hasPrefix:@"set"]
                && ![selName hasPrefix:@"init"]
                && ![selName hasPrefix:@"dealloc"]) {
                isRead = YES;
            }
        }
        NSString *marker = isRead ? @"*" : @" ";
        [out appendFormat:@"%@ %@ -> %@(%@)\\n",
         marker, selName,
         ret ? XMTypeDesc(ret) : @"?",
         argStr.length ? argStr : @""];
        if (ret) free(ret);
    }
    if (methods) free(methods);
}

+ (void)dumpIvars:(Class)c into:(NSMutableString *)out {
    unsigned int count = 0;
    Ivar *ivars = class_copyIvarList(c, &count);
    for (unsigned int i = 0; i < count; i++) {
        const char *name = ivar_getName(ivars[i]);
        const char *enc = ivar_getTypeEncoding(ivars[i]);
        NSString *nameStr = name ? [NSString stringWithUTF8String:name] : @"?";
        [out appendFormat:@"  ivar %@ = %@\\n", nameStr, XMTypeDesc(enc)];
    }
    if (ivars) free(ivars);
}

// P0：类方法（+ 方法）转储，与 dumpMethods: 对称
+ (void)dumpClassMethods:(Class)c into:(NSMutableString *)out {
    unsigned int count = 0;
    Method *methods = class_copyMethodList(object_getClass(c), &count);
    for (unsigned int i = 0; i < count; i++) {
        Method m = methods[i];
        SEL sel = method_getName(m);
        NSString *selName = NSStringFromSelector(sel);
        if ([selName hasPrefix:@"_"]) continue; // 跳过 runtime 内部
        char *ret = method_copyReturnType(m);
        unsigned int nargs = method_getNumberOfArguments(m);
        NSMutableString *argBuf = [NSMutableString string];
        for (unsigned int a = 2; a < nargs; a++) {
            char dst[8] = {0};
            method_getArgumentType(m, a, dst, sizeof(dst));
            [argBuf appendFormat:@"%@%@ ", XMTypeDesc(dst), (a + 1 < nargs) ? @"," : @""];
        }
        [out appendFormat:@"+ %@ -> %@(%@)\\n",
         selName,
         ret ? XMTypeDesc(ret) : @"?",
         [argBuf stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]];
        if (ret) free(ret);
    }
    if (methods) free(methods);
}

@end
