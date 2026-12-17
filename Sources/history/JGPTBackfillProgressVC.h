#import <UIKit/UIKit.h>

// 第三阶段 3.2（2.10.7）：记忆回填进度页。
// 显示确定进度条 + 明细行（本批日期范围 / 本批·累计 token / 已用时 / 预计剩余 / 分类型计数）。
// 从详情页「重新提取」present 进来；回填结束自动 dismiss。
@interface JGPTBackfillProgressVC : UIViewController
- (instancetype)initWithChat:(NSString *)wxid;
- (void)updateWithProgressInfo:(NSDictionary *)info finished:(BOOL)finished cancelled:(BOOL)cancelled error:(NSError *)error;
@end
