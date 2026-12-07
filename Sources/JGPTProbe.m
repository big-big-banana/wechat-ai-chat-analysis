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
        @"CMessageMgr", @"CMessageWrap", @"CContactMgr",
        @"CContactWrap", @"CMessageData", @"CMsgData", @"BaseMessageData"
    ];
    NSMutableString *out = [NSMutableString string];
    [out appendFormat:@"probe %ld (UTC)\\n", (long)[[NSDate date] timeIntervalSince1970]];

    // objc_copyClassList(NULL) 一次性返回全量类表（带 buffer，需 free）
    unsigned int n = 0;
    Class *all = objc_copyClassList(&n);
    if (!all) { [out appendString:@"objc_copyClassList failed\n"]; return; }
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
    }
    free(all);
    // 额外：CMessageMgr 上「无参/单参、返回对象或数组」的方法单独标星，便于人工挑读取接口
    // （已在 dumpMethods 里按返回类型标注）

    // 越狱机 WeChat 非沙盒，home 是 /var/mobile；硬编码避免 NSHomeDirectory 歧义
    NSString *dir = @"/var/mobile/Documents/WeChatAIAnalysis";
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [dir stringByAppendingPathComponent:@"probe_msgmgr.txt"];
    [out writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSLog(@"[probe] wrote %@", path);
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

@end
