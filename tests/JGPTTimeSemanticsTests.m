// 第三阶段 P3.1 时间语义测试（Mac 本地 clang+Foundation，不进 tweak 运行时）。
// 跑法：clang -fobjc-arc -ISources -ISources/time Sources/time/JGPTTimeSemantics.m tests/JGPTTimeSemanticsTests.m -o /tmp/jgpttime && /tmp/jgpttime
// 对应你列的场景 1/2/3/5/7/8 + 相对时间基准红线。
#import <Foundation/Foundation.h>
#import "JGPTTimeSemantics.h"

static int gPass = 0, gFail = 0;
static void check(BOOL ok, NSString *name, NSString *detail) {
    if (ok) { gPass++; NSLog(@"  PASS  %@", name); }
    else    { gFail++; NSLog(@"  FAIL  %@ —— %@", name, detail); }
}
// 取某天 0 点（Asia/Shanghai）的 Unix 秒
static double day0(int y, int m, int d) {
    NSCalendar *c = [NSCalendar currentCalendar];
    [c setTimeZone:[NSTimeZone timeZoneWithName:@"Asia/Shanghai"]];
    NSDateComponents *cc = [NSDateComponents new];
    cc.year=y; cc.month=m; cc.day=d;
    return [[c dateFromComponents:cc] timeIntervalSince1970];
}

int main(void) {

    // 场景1：12-10 20:11 发"我昨天晚上去了上海" → 事件时间应≈12-09（昨天）晚上，source=inferred
    {
        double ref = day0(2026,12,10) + 20*3600 + 11*60; // 12-10 20:11
        JGPTTimeRef *r = [JGPTRelativeTime resolve:@"昨天" referenceTime:ref timezone:@"Asia/Shanghai"];
        double expect = day0(2026,12,9);
        check(fabs(r.anchor - expect) < 2*3600, @"场景1 昨天=12-09",
              [NSString stringWithFormat:@"anchor=%.0f expect=%.0f", r.anchor, expect]);
        check(r.source == JGPTTimeSourceInferred, @"场景1 source=inferred", @"");
        check(r.precision == JGPTTimePrecisionDay, @"场景1 precision=Day", @"");
    }

    // 场景2：12-31 发"明年准备换手机" → 明年=2027（跨年），precision=Year
    {
        double ref = day0(2026,12,31) + 10*3600;
        JGPTTimeRef *r = [JGPTRelativeTime resolve:@"明年" referenceTime:ref timezone:@"Asia/Shanghai"];
        double expectYear = day0(2027,1,1);
        // "明年"解析到 2027 年（周期起点或 ref+365，都应在 2027 年内）
        NSDate *d = [NSDate dateWithTimeIntervalSince1970:r.anchor];
        NSCalendar *c = [NSCalendar currentCalendar]; [c setTimeZone:[NSTimeZone timeZoneWithName:@"Asia/Shanghai"]];
        int y = (int)[c component:NSCalendarUnitYear fromDate:d];
        check(y == 2027, @"场景2 明年落在2027年", [NSString stringWithFormat:@"year=%d anchor=%.0f expect≈%.0f", y, r.anchor, expectYear]);
        check(r.precision == JGPTTimePrecisionYear, @"场景2 precision=Year", @"");
        check(r.confidence <= 0.8, @"场景2 推断置信度≤0.8", [NSString stringWithFormat:@"conf=%.2f", r.confidence]);
    }

    // 场景3：跨午夜连续聊天 —— "今天"在不同 ref 下结果不同（证明基准跟着消息走）。
    // refA = 12-31 23:00（当天还是 12-31）；refB = 01-01 01:00（跨午夜后，当天=01-01）。
    {
        double refA = day0(2025,12,31) + 23*3600;  // 12-31 23:00
        double refB = day0(2026,1,1) + 1*3600;    // 01-01 01:00
        JGPTTimeRef *rA = [JGPTRelativeTime resolve:@"今天" referenceTime:refA timezone:@"Asia/Shanghai"];
        JGPTTimeRef *rB = [JGPTRelativeTime resolve:@"今天" referenceTime:refB timezone:@"Asia/Shanghai"];
        check(fabs(rA.anchor - day0(2025,12,31)) < 86400, @"场景3 23:00的'今天'=12-31", [NSString stringWithFormat:@"rA=%.0f", rA.anchor]);
        check(fabs(rB.anchor - day0(2026,1,1)) < 86400, @"场景3 01:00的'今天'=1-01", [NSString stringWithFormat:@"rB=%.0f", rB.anchor]);
        check(rA.anchor != rB.anchor, @"场景3 两基准结果不同（证明跟消息走）", @"");
    }

    // 场景5：消息时间缺失的旧历史 → timeRefForEntry 缺 timestamp 必须 unknown，不伪造
    {
        NSDictionary *e = @{ @"role":@"user", @"content":@"我去上海了", @"messageKey":@"svr-1" }; // 无 timestamp
        JGPTTimeRef *r = [JGPTTimeSemantics timeRefForEntry:e];
        check(r.anchor == 0, @"场景5 缺时间戳→anchor=0（未知）", [NSString stringWithFormat:@"anchor=%.0f", r.anchor]);
        check(r.source == JGPTTimeSourceUnknown, @"场景5 source=unknown", @"");
        // 有时间的正常
        NSDictionary *e2 = @{ @"timestamp": @((double)day0(2026,11,14)) };
        JGPTTimeRef *r2 = [JGPTTimeSemantics timeRefForEntry:e2];
        check(fabs(r2.anchor - day0(2026,11,14)) < 1, @"场景5 有时间戳→messageTime", @"");
    }

    // 场景7："准备去" 后来变 "没去" —— 时间不同的两条状态，Resolver 应判"演变"而非冲突（这条在 P3.1 只验时间可区分）
    {
        double t1 = day0(2026,12,1);  // 12-01 "我准备下周去上海"
        double t2 = day0(2026,12,8);  // 12-08 "我没去成上海"
        JGPTTimeRef *a = [JGPTTimeSemantics timeRefForEntry:@{@"timestamp":@(t1)}];
        JGPTTimeRef *b = [JGPTTimeSemantics timeRefForEntry:@{@"timestamp":@(t2)}];
        check(a.anchor < b.anchor, @"场景7 两条时间可区分（t1<t2）", @"");
    }

    // 场景8："以前喜欢，现在不喜欢了" —— 状态随时间变化（同上，验时间序）
    {
        double t1 = day0(2026,6,1), t2 = day0(2026,12,1);
        JGPTTimeRef *a = [JGPTTimeSemantics timeRefForEntry:@{@"timestamp":@(t1)}];
        JGPTTimeRef *b = [JGPTTimeSemantics timeRefForEntry:@{@"timestamp":@(t2)}];
        check(a.anchor < b.anchor, @"场景8 时间序可判状态演变", @"");
    }

    // 红线：基准缺失（ref<=0）→ 相对时间解析必须 unknown，绝不用当前时间
    {
        JGPTTimeRef *r = [JGPTRelativeTime resolve:@"昨天" referenceTime:0 timezone:@"Asia/Shanghai"];
        check(r.anchor == 0 && r.source == JGPTTimeSourceUnknown, @"红线 无基准→unknown（不伪造）", @"");
    }

    // 词表：上周/上个月/前天/明天/后天/最近
    {
        double ref = day0(2026,12,10);
        check([JGPTRelativeTime isPastTense:@"前天"], @"前天=过去", @"");
        check(![JGPTRelativeTime isPastTense:@"明天"], @"明天=未来", @"");
        check([JGPTRelativeTime isPastTense:@"上周"], @"上周=过去", @"");
        check([JGPTRelativeTime isPastTense:@"上个月"], @"上个月=过去", @"");
        check(![JGPTRelativeTime isPastTense:@"下个月"], @"下个月=未来", @"");
        JGPTTimeRef *qian = [JGPTRelativeTime resolve:@"前天" referenceTime:ref timezone:@"Asia/Shanghai"];
        check(fabs(qian.anchor - day0(2026,12,8)) < 1, @"前天=12-08", [NSString stringWithFormat:@"anchor=%.0f expect=%.0f", qian.anchor, day0(2026,12,8)]);
    }

    NSLog(@"\n[P3.1 时间语义] PASS=%d FAIL=%d", gPass, gFail);
    return gFail ? 1 : 0;
}
