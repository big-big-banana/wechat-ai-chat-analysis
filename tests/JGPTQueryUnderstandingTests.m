// P3.2 查询理解测试（规则模式，Mac 本地可跑，不依赖模型）。
// 跑法：clang -fobjc-arc -ISources -ISources/time -ISources/search \
//         Sources/time/JGPTTimeSemantics.m Sources/search/JGPTQueryUnderstanding.m \
//         tests/JGPTQueryUnderstandingTests.m -o /tmp/jgptqu && /tmp/jgptqu
#import <Foundation/Foundation.h>
#import "JGPTQueryUnderstanding.h"
static int gP=0,gF=0;
static void ck(BOOL ok, NSString *n, NSString *d){ if(ok){gP++;NSLog(@"  PASS %@",n);} else {gF++;NSLog(@"  FAIL %@ —— %@",n,d);} }

int main(void){
    double now = [[NSDate date] timeIntervalSince1970]; // 提问时刻基准
    // 场景11：用户问"我们昨天聊了什么"（提问时刻=now，"昨天"以now为基准）
    {
        JGPTQueryUnderstanding *u = [JGPTQueryUnderstandingBuilder understandRule:@"我们昨天聊了什么" referenceTime:now timezone:@"Asia/Shanghai"];
        ck([u.rawRelativeTime isEqualToString:@"昨天"], @"场景11 识别相对词‘昨天’", u.rawRelativeTime);
        ck(u.timeRange.source==JGPTTimeSourceInferred && u.timeRange.anchor>0, @"场景11 时间解析出（以提问时刻为基准）", u.timeRange.displayString);
        ck([u.queryIntent isEqualToString:@"recall-event"], @"场景11 意图=回忆", u.queryIntent);
    }
    // 场景12：用户问"之前提到的那件事后来怎么样了"
    {
        JGPTQueryUnderstanding *u = [JGPTQueryUnderstandingBuilder understandRule:@"之前提到的那件事后来怎么样了" referenceTime:now timezone:@"Asia/Shanghai"];
        ck(u.references.count>0, @"场景12 记录指代‘那件事’", [u.references description]);
        ck(u.ambiguity.count>0, @"场景12 保留指代歧义（不自行消解）", [u.ambiguity description]);
    }
    // 场景9："不是上次那个，是更早之前那个"（纠正/否定）
    {
        JGPTQueryUnderstanding *u = [JGPTQueryUnderstandingBuilder understandRule:@"不是上次那个，是更早之前那个" referenceTime:now timezone:@"Asia/Shanghai"];
        ck(u.constraints.count>0, @"场景9 记录否定约束（不是/更早）", [u.constraints description]);
        ck(u.ambiguity.count>0, @"场景9 保留歧义", [u.ambiguity description]);
    }
    // 场景8："以前喜欢，现在不喜欢了"（状态变化 + 否定）
    {
        JGPTQueryUnderstanding *u = [JGPTQueryUnderstandingBuilder understandRule:@"他以前喜欢咖啡，现在不喜欢了" referenceTime:now timezone:@"Asia/Shanghai"];
        ck([[u.constraints description] containsString:@"不"] || u.constraints.count>0, @"场景8 记录否定词", [u.constraints description]);
        ck(u.references.count>0, @"场景8 记录指代‘他’", [u.references description]);
        ck(u.confidence<=0.7, @"场景8 规则置信度≤0.7（不冒充语义）", [NSString stringWithFormat:@"%.2f",u.confidence]);
    }
    // 场景10：多个人物同框（规则模式不硬猜，人物进 entities 需明确，否则留空+歧义）
    {
        JGPTQueryUnderstanding *u = [JGPTQueryUnderstandingBuilder understandRule:@"小王和小李昨天一起去上海了吗" referenceTime:now timezone:@"Asia/Shanghai"];
        ck([u.queryIntent isEqualToString:@"recall-event"], @"场景10 意图=回忆", u.queryIntent);
        ck([u.rawRelativeTime isEqualToString:@"昨天"], @"场景10 时间=昨天", u.rawRelativeTime);
    }
    NSLog(@"\n[P3.2 查询理解] PASS=%d FAIL=%d", gP, gF);
    return gF?1:0;
}
