#import <UIKit/UIKit.h>

// 第三阶段 3.1：历史导入界面。
// 列表页：会话水位（import_batches.json）+ 错误报告；点「导入文件」走 UIDocumentPicker，
// 选完 JSON 自动导入，进度实时刷新。
@interface JGPTImportListVC : UITableViewController
- (instancetype)initWithChat:(NSString *)wxid;  // 从详情页带会话进来
- (instancetype)initWithAll:(BOOL)all;
@end
