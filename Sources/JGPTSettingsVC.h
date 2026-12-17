#import <UIKit/UIKit.h>

@interface JGPTMainVC : UITableViewController
@end

@interface JGPTSettingsVC : UITableViewController
@end

@interface JGPTJudgeVC : UITableViewController
@end

@interface JGPTGenVC : UITableViewController
@end

@interface JGPTToneVC : UITableViewController
@end

// P0（第三阶段 3.0）：诊断页——显示微信方法表探测结果，支持一键复制
@interface JGPTDiagVC : UITableViewController
@end

// 第三阶段 3.2（2.10.3）：记忆提取白名单管理页
@interface JGPTWhitelistVC : UITableViewController
@end
