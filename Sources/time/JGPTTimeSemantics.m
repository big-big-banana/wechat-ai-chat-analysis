#import "JGPTTimeSemantics.h"

static NSString * const kDefaultTZ = @"Asia/Shanghai";

#pragma mark - JGPTTimeRef

@implementation JGPTTimeRef
+ (instancetype)unknown {
    JGPTTimeRef *r = [JGPTTimeRef new];
    r.anchor = 0; r.precision = JGPTTimePrecisionUnknown;
    r.source = JGPTTimeSourceUnknown; r.confidence = 0; r.timezone = kDefaultTZ;
    return r;
}
+ (instancetype)refFromDictionary:(NSDictionary *)d {
    JGPTTimeRef *r = [JGPTTimeRef new];
    r.anchor = [d[@"anchor"] doubleValue];
    r.precision = (JGPTTimePrecision)[d[@"precision"] integerValue];
    r.source = (JGPTTimeSource)[d[@"source"] integerValue];
    r.confidence = [d[@"confidence"] doubleValue];
    r.timezone = [d[@"timezone"] isKindOfClass:[NSString class]] ? d[@"timezone"] : kDefaultTZ;
    if (r.anchor == 0) { r.precision = JGPTTimePrecisionUnknown; }
    return r;
}
- (NSDictionary *)dictionary {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"anchor"] = @((double)self.anchor);
    d[@"precision"] = @(self.precision);
    d[@"source"] = @(self.source);
    d[@"confidence"] = @((double)self.confidence);
    if (self.timezone.length) d[@"timezone"] = self.timezone;
    return d;
}
// 按精度渲染：day 只显示日期（不擅自补时刻）；unknown 显示"未知"
- (NSString *)displayString {
    if (self.anchor <= 0 || self.precision == JGPTTimePrecisionUnknown) return @"未知";
    NSDate *date = [NSDate dateWithTimeIntervalSince1970:self.anchor];
    NSCalendar *cal = [NSCalendar currentCalendar];
    [cal setTimeZone:[NSTimeZone timeZoneWithName:self.timezone ?: kDefaultTZ]];
    NSDateFormatter *f = [NSDateFormatter new];
    f.calendar = cal; f.locale = [NSLocale localeWithLocaleIdentifier:@"zh_CN"];
    switch (self.precision) {
        case JGPTTimePrecisionSecond: f.dateFormat = @"yyyy-MM-dd HH:mm:ss"; break;
        case JGPTTimePrecisionHour:   f.dateFormat = @"M月d日 HH时"; break;
        case JGPTTimePrecisionDay:    f.dateFormat = @"yyyy年M月d日"; break;
        case JGPTTimePrecisionWeek:   f.dateFormat = @"yyyy年M月第w周"; break;
        case JGPTTimePrecisionMonth:  f.dateFormat = @"yyyy年M月"; break;
        case JGPTTimePrecisionYear:   f.dateFormat = @"yyyy年"; break;
        default: f.dateFormat = @"yyyy-MM-dd HH:mm"; break;
    }
    return [f stringFromDate:date];
}
@end

#pragma mark - JGPTRelativeTime

// 取 ref 在 tz 时区当天（day）的 0 点（跨午夜正确：只用"日"，不碰"周/月"）
static NSTimeInterval XMComponentStart(NSTimeInterval ref, int component, NSString *tz) {
    NSCalendar *cal = [NSCalendar currentCalendar];
    [cal setTimeZone:[NSTimeZone timeZoneWithName:(tz ?: kDefaultTZ)]];
    NSDate *d = [NSDate dateWithTimeIntervalSince1970:ref];
    // 取完整日期分量（年/月/日），再清零时间分量 → 得到"那天 00:00:00"
    NSDateComponents *c = [cal components:NSCalendarUnitYear|NSCalendarUnitMonth|NSCalendarUnitDay
                                 fromDate:d];
    c.hour = 0; c.minute = 0; c.second = 0; c.nanosecond = 0;
    NSDate *start = [cal dateFromComponents:c];
    return start ? [start timeIntervalSince1970] : 0;
}
// 取"上一个"周期（上周/上月/去年）的起点（在 ref 时区里算，跨月/跨年正确）
static NSTimeInterval XMPrevComponent(NSTimeInterval ref, int component, NSString *tz) {
    NSCalendar *cal = [NSCalendar currentCalendar];
    [cal setTimeZone:[NSTimeZone timeZoneWithName:(tz ?: kDefaultTZ)]];
    NSDate *d = [NSDate dateWithTimeIntervalSince1970:ref];
    NSDate *start = [cal dateFromComponents:[cal components:component fromDate:d]];
    NSDate *prev = [cal dateByAddingUnit:component value:-1 toDate:start options:0];
    return prev ? [prev timeIntervalSince1970] : 0;
}
// "下一个"周期起点（下周/下月/明年）
static NSTimeInterval XMNextComponent(NSTimeInterval ref, int component, NSString *tz) {
    NSCalendar *cal = [NSCalendar currentCalendar];
    [cal setTimeZone:[NSTimeZone timeZoneWithName:tz ?: kDefaultTZ]];
    NSDate *d = [NSDate dateWithTimeIntervalSince1970:ref];
    NSDate *start = [cal dateFromComponents:[cal components:component fromDate:d]];
    NSDate *next = [cal dateByAddingUnit:component value:1 toDate:start options:0];
    return next ? [next timeIntervalSince1970] : 0;
}
static JGPTTimeRef *XMInferred(NSTimeInterval anchor, JGPTTimePrecision p, NSString *tz) {
    JGPTTimeRef *r = [JGPTTimeRef new];
    r.anchor = anchor; r.precision = p; r.source = JGPTTimeSourceInferred;
    // 推断类置信度上限 0.8（粗粒度更低）
    r.confidence = p <= JGPTTimePrecisionDay ? 0.8 : 0.5;
    r.timezone = tz ?: kDefaultTZ;
    return r;
}

@implementation JGPTRelativeTime

// 词 → (是否过去, 周期粒度, 偏移天数)。返回 NO 表示不是已知相对词。
// 设计：只识别"明确相对词"，模糊的"最近/一段时间前"给低置信、不精确。
static BOOL XMMatchRelative(NSString *x, int *outDays, JGPTTimePrecision *outPrec, BOOL *outIsPast) {
    x = [x lowercaseString];
    // 精确到"某秒"的当下词
    if ([x isEqualToString:@"刚才"] || [x isEqualToString:@"刚刚"]) {
        *outDays = 0; *outPrec = JGPTTimePrecisionHour; *outIsPast = YES; return YES;
    }
    if ([x isEqualToString:@"现在"] || [x isEqualToString:@"目前"]) {
        *outDays = 0; *outPrec = JGPTTimePrecisionDay; *outIsPast = NO; return YES;
    }
    if ([x hasPrefix:@"今天"] || [x hasPrefix:@"今日"]) {
        *outDays = 0; *outPrec = JGPTTimePrecisionDay; *outIsPast = NO; return YES;
    }
    if ([x hasPrefix:@"今晚"]) {
        *outDays = 0; *outPrec = JGPTTimePrecisionHour; *outIsPast = NO; return YES;
    }
    if ([x hasPrefix:@"昨天"] || [x hasPrefix:@"昨日"]) {
        *outDays = -1; *outPrec = JGPTTimePrecisionDay; *outIsPast = YES; return YES;
    }
    if ([x hasPrefix:@"前天"]) {
        *outDays = -2; *outPrec = JGPTTimePrecisionDay; *outIsPast = YES; return YES;
    }
    if ([x hasPrefix:@"明天"] || [x hasPrefix:@"明日"]) {
        *outDays = 1; *outPrec = JGPTTimePrecisionDay; *outIsPast = NO; return YES;
    }
    if ([x hasPrefix:@"后天"]) {
        *outDays = 2; *outPrec = JGPTTimePrecisionDay; *outIsPast = NO; return YES;
    }
    // 周/月/年
    if ([x containsString:@"上周"] || [x containsString:@"上星期"]) {
        *outDays = -7; *outPrec = JGPTTimePrecisionWeek; *outIsPast = YES; return YES;
    }
    if ([x containsString:@"上个月"]) {
        *outDays = -30; *outPrec = JGPTTimePrecisionMonth; *outIsPast = YES; return YES;
    }
    if ([x containsString:@"去年"] || [x containsString:@"前年"]) {
        *outDays = -365; *outPrec = JGPTTimePrecisionYear; *outIsPast = YES; return YES;
    }
    if ([x containsString:@"下周"] || [x containsString:@"下星期"]) {
        *outDays = 7; *outPrec = JGPTTimePrecisionWeek; *outIsPast = NO; return YES;
    }
    if ([x containsString:@"下个月"]) {
        *outDays = 30; *outPrec = JGPTTimePrecisionMonth; *outIsPast = NO; return YES;
    }
    if ([x containsString:@"明年"]) {
        *outDays = 365; *outPrec = JGPTTimePrecisionYear; *outIsPast = NO; return YES;
    }
    // 模糊词：只标"过去/未来" + 低精度，不擅自精确
    if ([x containsString:@"之前"] || [x containsString:@"以前"] || [x containsString:@"以前"] ||
        [x containsString:@"最近"] || [x containsString:@"过几天"] || [x containsString:@"一段时间前"]) {
        *outDays = 0; *outPrec = JGPTTimePrecisionDay;
        *outIsPast = ([x containsString:@"之前"] || [x containsString:@"以前"] || [x containsString:@"一段时间前"]);
        return YES;
    }
    if ([x containsString:@"后来"] || [x containsString:@"之后"]) {
        *outDays = 0; *outPrec = JGPTTimePrecisionDay; *outIsPast = NO; return YES;
    }
    if ([x containsString:@"当时"]) {
        *outDays = 0; *outPrec = JGPTTimePrecisionDay; *outIsPast = YES; return YES;
    }
    return NO;
}

+ (JGPTTimeRef *)resolve:(NSString *)expr
            referenceTime:(NSTimeInterval)ref
                 timezone:(NSString *)tz {
    if (!expr.length) return [JGPTTimeRef unknown];
    if (ref <= 0) {
        // 基准缺失：无法解析相对时间（红线：不用当前时间冒充）→ unknown
        return [JGPTTimeRef unknown];
    }
    int days = 0;
    JGPTTimePrecision prec = JGPTTimePrecisionUnknown;
    BOOL isPast = NO;
    if (!XMMatchRelative(expr, &days, &prec, &isPast)) {
        return [JGPTTimeRef unknown]; // 不认识的词 → 不编造
    }
    NSTimeInterval anchor;
    if (prec == JGPTTimePrecisionWeek || prec == JGPTTimePrecisionMonth || prec == JGPTTimePrecisionYear) {
        // 用"上/下周期起点"而不是简单减天数（跨月/跨年正确）
        int comp = (prec == JGPTTimePrecisionWeek) ? NSCalendarUnitWeekOfYear
                   : (prec == JGPTTimePrecisionMonth) ? NSCalendarUnitMonth : NSCalendarUnitYear;
        if (isPast) anchor = XMPrevComponent(ref, comp, tz);
        else anchor = XMNextComponent(ref, comp, tz);
        if (anchor <= 0) anchor = ref + days * 86400.0; // 兜底
    } else {
        // 天/小时/秒：在 ref 时区里按"那天 0 点 + 偏移"算（跨午夜正确）
        NSTimeInterval dayStart = XMComponentStart(ref, NSCalendarUnitDay, tz);
        anchor = dayStart + days * 86400.0;
        // "今晚/刚才"指当天较晚时刻，给一个不精确到秒的占位（保留 day/hour 精度，不补秒）
        if ([expr hasPrefix:@"今晚"]) anchor = dayStart + 19 * 3600;
        if ([expr hasPrefix:@"刚才"] || [expr hasPrefix:@"刚刚"]) anchor = ref; // 就是现在这一刻（ref 本身）
    }
    JGPTTimeRef *r = XMInferred(anchor, prec, tz);
    // 模糊词降置信度
    if ([expr containsString:@"最近"] || [expr containsString:@"一段时间前"] || [expr containsString:@"之前"] || [expr containsString:@"以前"]) {
        r.confidence = 0.3;
    }
    return r;
}

+ (BOOL)isPastTense:(NSString *)expr {
    int days = 0; JGPTTimePrecision p; BOOL past = NO;
    if (XMMatchRelative(expr, &days, &p, &past)) return past;
    return NO;
}

@end

#pragma mark - JGPTTimeSemantics

@implementation JGPTTimeSemantics

// 事件时间：消息里若有相对词，按 messageTime 解析（inferred）；没有就返回 messageTime 本身（事实源）。
+ (JGPTTimeRef *)eventTimeFromContent:(NSString *)content
                            messageTime:(NSTimeInterval)messageTime
                            timezone:(NSString *)tz {
    // 先尝试：content 里是否含相对时间词。取第一个出现的（简化）。
    // 这里不做大 NLP，只做词匹配；模型侧（提取器 prompt）才是主要解析路径，这里兜底。
    NSArray *probe = @[@"昨天",@"前天",@"今天",@"明天",@"后天",@"上周",@"上个月",@"去年",@"下周",@"下个月",@"明年",@"刚才",@"刚刚",@"最近",@"之前",@"以前",@"后来",@"当时"];
    NSString *hit = nil;
    for (NSString *w in probe) {
        if ([content containsString:w]) { hit = w; break; }
    }
    if (hit.length) {
        JGPTTimeRef *r = [JGPTRelativeTime resolve:hit referenceTime:messageTime timezone:tz];
        return r.anchor > 0 ? r : nil; // 解析不出就交给 messageTime
    }
    if (messageTime > 0) {
        JGPTTimeRef *r = [JGPTTimeRef new];
        r.anchor = messageTime; r.precision = JGPTTimePrecisionDay;
        r.source = JGPTTimeSourceMessageTime; r.confidence = 1.0; r.timezone = tz ?: kDefaultTZ;
        return r;
    }
    return [JGPTTimeRef unknown];
}

// entry（含 timestamp）→ 时间引用。缺 timestamp → unknown（不伪造）。
+ (JGPTTimeRef *)timeRefForEntry:(NSDictionary *)entry {
    double ts = [entry[@"timestamp"] doubleValue];
    if (ts <= 0) return [JGPTTimeRef unknown];
    JGPTTimeRef *r = [JGPTTimeRef new];
    r.anchor = ts; r.precision = JGPTTimePrecisionDay; // 消息时间只可靠到"天"（WeChat 存秒但常缺精确语义）
    r.source = JGPTTimeSourceMessageTime; r.confidence = 1.0; r.timezone = kDefaultTZ;
    return r;
}

@end
