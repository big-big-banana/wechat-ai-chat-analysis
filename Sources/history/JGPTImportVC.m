#import "JGPTImportVC.h"
#import "JGPTImporter.h"
#import "JGPTHistoryExporter.h"
#import "JGPTMemoryStore.h"
#import "JGPTWeChat.h"
#import "JGPTCommon.h"

// 批次水位文件（和 memory.json 同目录）：记录每个会话导入到哪个时间戳了，
// 断点续传 + 防重复全量重导。
static NSString * const kBatchesFile = @"import_batches.json";

static NSString *XMBatchDir(void) {
    NSString *base = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/WeChatAIAnalysis"];
    [[NSFileManager defaultManager] createDirectoryAtPath:base withIntermediateDirectories:YES attributes:nil error:nil];
    return base;
}
static NSMutableDictionary *XMBatchLoad(void) {
    NSData *d = [NSData dataWithContentsOfFile:[XMBatchDir() stringByAppendingPathComponent:kBatchesFile]];
    NSDictionary *m = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    return [m isKindOfClass:[NSDictionary class]] ? [m mutableCopy] : [NSMutableDictionary dictionary];
}
static void XMBatchSave(NSDictionary *m) {
    NSData *d = [NSJSONSerialization dataWithJSONObject:m options:0 error:nil];
    [d writeToFile:[XMBatchDir() stringByAppendingPathComponent:kBatchesFile] atomically:YES];
}

@interface JGPTImportListVC () <UIDocumentPickerDelegate>
@property (nonatomic, copy) NSString *wxid;
@property (nonatomic, assign) BOOL allChats;
@property (nonatomic, strong) NSMutableArray<NSString *> *errorLines;
@end

@implementation JGPTImportListVC

- (instancetype)initWithChat:(NSString *)wxid {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) { _wxid = [wxid copy]; _allChats = NO; _errorLines = [NSMutableArray array]; }
    return self;
}
- (instancetype)initWithAll:(BOOL)all {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) { _allChats = all; _errorLines = [NSMutableArray array]; }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.wxid.length ? @"历史导入" : @"历史导入（全部会话）";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"导入文件"
                                                                               style:UIBarButtonItemStylePlain
                                                                              target:self
                                                                              action:@selector(importTapped)];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 1;
    NSInteger n = (NSInteger)self.errorLines.count;
    return n < 1 ? 1 : n;
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? @"会话水位（import_batches.json）" : @"错误报告";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    if (indexPath.section == 0) {
        NSMutableDictionary *batches = XMBatchLoad();
        if (self.wxid.length) {
            NSInteger stored = [JGPTHistoryExporter storedCountFor:self.wxid];
            cell.textLabel.text = [NSString stringWithFormat:@"会话 %ld 条历史", (long)stored];
            NSDictionary *b = batches[self.wxid];
            cell.detailTextLabel.text = b
                ? [NSString stringWithFormat:@"上次导入 %ld 条新入库", (long)[b[@"inserted"] integerValue]]
                : @"尚未导入过";
        } else {
            cell.textLabel.text = batches.count
                ? [NSString stringWithFormat:@"已导入 %lu 个会话", (unsigned long)batches.count]
                : @"尚未导入";
            cell.detailTextLabel.text = batches.count ? @"各会话水位见上条" : nil;
        }
    } else {
        NSString *line = (indexPath.row < (NSInteger)self.errorLines.count) ? self.errorLines[indexPath.row] : @"无错误";
        cell.textLabel.text = line;
        cell.detailTextLabel.text = nil;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
}

- (void)importTapped {
    // 用字符串字面量避免 MobileCoreServices 常量在 Theos SDK 里缺失
    NSArray<NSString *> *types = @[@"public.json", @"public.text", @"public.data", @"public.content"];
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initWithDocumentTypes:types
                                                             inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

#pragma mark - UIDocumentPickerDelegate

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    if (!urls.count) return;
    [JGPTCommon toast:@"导入中…" in:self.view];
    __weak JGPTImportListVC *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSInteger inserted = 0;
        NSArray *errors = nil;
        JGPTImportResult r = [JGPTImporter importFile:urls.firstObject.path
                                                 intoChat:weakSelf.wxid
                                                 inserted:&inserted
                                                   errors:&errors];
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong JGPTImportListVC *self = weakSelf;
            if (!self) return;
            [self.errorLines setArray:(errors.count ? errors : @[])];
            if (r == JGPTImportResultOK) {
                NSMutableDictionary *batches = XMBatchLoad();
                NSString *key = self.wxid.length ? self.wxid : @"(auto)";
                batches[key] = @{
                    @"inserted": @(inserted),
                    @"lastRun": @((long)[[NSDate date] timeIntervalSince1970]),
                };
                XMBatchSave(batches);
                [JGPTCommon toast:[NSString stringWithFormat:@"导入完成：新入库 %ld 条", (long)inserted] in:self.view];
            } else {
                NSString *first = errors.firstObject;
                NSString *msg = [first isKindOfClass:[NSString class]] ? first : @"文件读取失败或结构不对";
                [JGPTCommon toast:[NSString stringWithFormat:@"导入失败：%@",
                                   [msg substringToIndex:MIN((NSUInteger)60, msg.length)]] in:self.view];
            }
            [self.tableView reloadData];
        });
    });
}

@end
