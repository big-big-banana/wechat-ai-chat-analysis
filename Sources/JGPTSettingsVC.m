#import "JGPTSettingsVC.h"
#import "JGPTConfig.h"
#import "JGPTCommon.h"
#import "JGPTClient.h"
#import "JGPTPrompts.h"
#import "JGPTMemoryVC.h"
#import "JGPTMemoryStore.h"
#import "JGPTWeChat.h"
#import "JGPTAboutVC.h"
#import "JGPTMediaLog.h"
#import "JGPTMediaLogVC.h"
#import "JGPTProbe.h"
#import "JGPTImportVC.h"
#import "JGPTHistoryExporter.h"
#import "JGPTAssistantVC.h"

typedef NS_ENUM(NSInteger, XMSection) {
    XMSectionBasic = 0,
    XMSectionApi,
    XMSectionMedia,
    XMSectionBehavior,
    XMSectionMemory,
    XMSectionHistory,
    XMSectionAssistant,
    XMSectionUsage,
    XMSectionAbout,
    XMSectionCount,
};

@interface JGPTMainVC ()
@property (nonatomic, strong) NSArray<NSString *> *fetchedModels;
@end

@implementation JGPTMainVC

- (instancetype)init {
    if (@available(iOS 13.0, *)) return [super initWithStyle:UITableViewStyleInsetGrouped];
    return [super initWithStyle:UITableViewStyleGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"微信 AI 会话分析";
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(reload) name:JGPTConfigChangedNotification object:nil];
}

- (void)closeSettings {
    // 从聊天页的分析面板点「设置」进来时，上面叠了两层模态：
    // 设置页 → 分析面板 → 聊天页。关掉设置后再把分析面板一起收掉，
    // 直接回到聊天页，不用再点一次「关闭」。
    UIViewController *presenter = self.navigationController.presentingViewController ?: self.presentingViewController;
    __weak UIViewController *weakPresenter = presenter;
    [self dismissViewControllerAnimated:YES completion:^{
        UIViewController *p = weakPresenter;
        if (!p) return;
        NSString *cls = NSStringFromClass([p class]);
        if ([cls containsString:@"JGPTSheet"] || [cls containsString:@"JGPTAssistant"]) {
            [p dismissViewControllerAnimated:YES completion:nil];
        }
    }];
}

- (void)dealloc { [[NSNotificationCenter defaultCenter] removeObserver:self]; }
- (void)reload { [self.tableView reloadData]; }
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.tableView reloadData];
    // 从聊天页面板以全屏方式打开时（root 是被 present 的 nav），
    // 必须给一个能直接回到聊天页的关闭按钮；作为插件页 push 进来时不显示。
    BOOL presented = (self.navigationController.presentingViewController != nil)
                  || (self.presentingViewController != nil);
    UIBarButtonItem *left = self.navigationItem.leftBarButtonItem;
    BOOL ours = (left.tag == 96601);
    if (presented && !left) {
        UIBarButtonItem *close = [[UIBarButtonItem alloc] initWithTitle:@"关闭"
                                                                 style:UIBarButtonItemStylePlain
                                                                target:self
                                                                action:@selector(closeSettings)];
        close.tag = 96601;
        self.navigationItem.leftBarButtonItem = close;
    } else if (!presented && ours) {
        self.navigationItem.leftBarButtonItem = nil;
    }
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return XMSectionCount; }

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case XMSectionBasic: return 2;
        case XMSectionApi: return 7;
        case XMSectionMedia: return 8;
        case XMSectionBehavior: return 11;  // 10 行行为开关 + 1 行图片存档
        case XMSectionMemory: return 3;
        case XMSectionHistory: return 2;
        case XMSectionAssistant: return 3;
        case XMSectionUsage: return 3;
        default: return 1;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case XMSectionBasic: return @"基础功能";
        case XMSectionApi: return @"接口设置";
        case XMSectionMedia: return @"画图 / 视频";
        case XMSectionBehavior: return @"回复行为";
        case XMSectionMemory: return @"记忆档案";
        case XMSectionHistory: return @"历史导入";
        case XMSectionAssistant: return @"AI 助手";
        case XMSectionUsage: return @"用量统计";
        default: return @"关于";
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    JGPTConfig *c = [JGPTConfig shared];
    switch (section) {
        case XMSectionBasic:
            return @"聊天页点顶部备注名字三下开启。\n长按任意消息点「🤖 分析」即可。";
        case XMSectionApi:
            return [NSString stringWithFormat:@"当前端点：%@\n填入端点与 API Key 后即可使用，支持任意 OpenAI 兼容接口。", [c resolvedBase]];
        case XMSectionMedia:
            return @"画图与视频各自独立分组：画图 Key、视频 Key 可分别填写。\n"
                    "模型名称按所使用服务商的文档填写。\n"
                    "聊天里发 #画图 描述 或 #视频 描述，生成后直接发到当前会话。\n"
                    "出问题看「画图 / 视频调用日记」：一次调用一行，点开看每一步。";
        case XMSectionBehavior:
            return @"自动回复按会话生效：在记忆档案列表里给某个联系人打开开关并选第几条。\n"
                    "收尾消息（晚安/睡了）不会自动回。真实口吻打开后，话术只定方向，落笔仍像你自己。\n"
                    "建议回复条数 1~10 条，默认 4 条；聊天页内嵌卡里可以直接点「换一批」。";
        default:
            return nil;
    }
}

- (UITableViewCell *)cellWithTitle:(NSString *)title detail:(NSString *)detail accessory:(UITableViewCellAccessoryType)acc {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    cell.textLabel.text = title;
    cell.detailTextLabel.text = detail ?: @"";
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.accessoryType = acc;
    return cell;
}

- (UITableViewCell *)switchCell:(NSString *)title on:(BOOL)on tag:(NSInteger)tag {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.textLabel.text = title;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    UISwitch *sw = [[UISwitch alloc] init];
    sw.on = on;
    sw.tag = tag;
    [sw addTarget:self action:@selector(switchChanged:) forControlEvents:UIControlEventValueChanged];
    cell.accessoryView = sw;
    return cell;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    JGPTConfig *c = [JGPTConfig shared];
    NSInteger s = indexPath.section, r = indexPath.row;

    if (s == XMSectionBasic) {
        if (r == 0) return [self switchCell:@"启用微信 AI 会话分析" on:c.enabled tag:100];
        // P0（第三阶段 3.0）：诊断入口——微信方法表探测结果，可一键复制
        return [self cellWithTitle:@"📋 诊断（微信方法表）" detail:@"第三阶段 3.0 · 只读" accessory:UITableViewCellAccessoryDisclosureIndicator];
    }
    if (s == XMSectionApi) {
        if (r == 0) {
            NSString *preset = c.apiPreset == JGPTApiPresetCustom ? @"自定义" : @"默认";
            return [self cellWithTitle:@"接口线路" detail:preset accessory:UITableViewCellAccessoryDisclosureIndicator];
        }
        if (r == 1) return [self cellWithTitle:@"端点" detail:[c resolvedBase] accessory:UITableViewCellAccessoryDisclosureIndicator];
        if (r == 2) {
            return [self cellWithTitle:@"API Key"
                                detail:c.apiKey.length ? @"已设置" : @"未设置"
                             accessory:UITableViewCellAccessoryDisclosureIndicator];
        }
        if (r == 3) return [self cellWithTitle:@"对话模型" detail:c.apiModel.length ? c.apiModel : @"未设置" accessory:UITableViewCellAccessoryDisclosureIndicator];
        if (r == 4) return [self cellWithTitle:@"获取模型" detail:@"" accessory:UITableViewCellAccessoryDisclosureIndicator];
        if (r == 5) {
            NSArray *pool = [c apiKeyPool];
            NSInteger extra = pool.count > 1 ? (NSInteger)pool.count - 1 : 0;
            NSString *detail = c.apiKeysExtra.length
                ? [NSString stringWithFormat:@"备用 %ld 个", (long)extra]
                : @"未设置";
            return [self cellWithTitle:@"多 Key 轮换" detail:detail accessory:UITableViewCellAccessoryDisclosureIndicator];
        }
        return [self cellWithTitle:@"关联上下文" detail:[NSString stringWithFormat:@"%ld 条", (long)c.contextLines] accessory:UITableViewCellAccessoryDisclosureIndicator];
    }
    if (s == XMSectionMedia) {
        if (r == 0) return [self cellWithTitle:@"画图 / 视频接口" detail:c.mediaBase.length ? c.mediaBase : @"主接口" accessory:UITableViewCellAccessoryDisclosureIndicator];
        if (r == 1) return [self cellWithTitle:@"画图 Key" detail:c.mediaKey.length ? @"已设置（独立）" : @"复用主 Key" accessory:UITableViewCellAccessoryDisclosureIndicator];
        if (r == 2) return [self cellWithTitle:@"画图模型" detail:c.imageModel.length ? c.imageModel : JGPTDefaultImageModel accessory:UITableViewCellAccessoryDisclosureIndicator];
        if (r == 3) return [self cellWithTitle:@"视频 Key" detail:c.videoKey.length ? @"已设置（独立）" : @"未设置" accessory:UITableViewCellAccessoryDisclosureIndicator];
        if (r == 4) return [self cellWithTitle:@"视频模型" detail:c.videoModel.length ? c.videoModel : JGPTDefaultVideoModel accessory:UITableViewCellAccessoryDisclosureIndicator];
        if (r == 5) return [self cellWithTitle:@"获取画图模型" detail:@"" accessory:UITableViewCellAccessoryDisclosureIndicator];
        if (r == 6) return [self cellWithTitle:@"获取视频模型" detail:@"" accessory:UITableViewCellAccessoryDisclosureIndicator];
        NSArray *tasks = [JGPTMediaLog tasks];
        NSUInteger total = [JGPTMediaLog entries].count;
        NSString *detail = tasks.count
            ? [NSString stringWithFormat:@"%lu 次 / %lu 步", (unsigned long)tasks.count, (unsigned long)total]
            : @"空";
        return [self cellWithTitle:@"画图 / 视频调用日记" detail:detail
                         accessory:UITableViewCellAccessoryDisclosureIndicator];
    }
    if (s == XMSectionBehavior) {
        if (r == 0) return [self switchCell:@"意图判断" on:c.judgeEnabled tag:200];
        if (r == 1) return [self switchCell:@"建议回复" on:c.genEnabled tag:201];
        if (r == 2) return [self switchCell:@"真实口吻" on:c.realTone tag:202];
        if (r == 3) return [self switchCell:@"自动回复" on:c.autoReplyEnabled tag:206];
        if (r == 4) {
            NSString *tones = c.tones.count ? [c.tones componentsJoinedByString:@"、"] : @"未选择";
            return [self cellWithTitle:@"话术人设"
                                detail:(c.tones.count > 1 ? [NSString stringWithFormat:@"%lu 种", (unsigned long)c.tones.count] : tones)
                             accessory:UITableViewCellAccessoryDisclosureIndicator];
        }
        if (r == 5) return [self cellWithTitle:@"自动回复第几条"
                                        detail:[NSString stringWithFormat:@"第 %ld 条", (long)(c.autoReplyIndex + 1)]
                                     accessory:UITableViewCellAccessoryDisclosureIndicator];
        if (r == 6) return [self cellWithTitle:@"建议回复条数"
                                        detail:[NSString stringWithFormat:@"%ld 条", (long)c.replyCount]
                                     accessory:UITableViewCellAccessoryDisclosureIndicator];
        if (r == 7) return [self switchCell:@"群聊免 @" on:c.groupNoAt tag:203];
        if (r == 8) return [self switchCell:@"群聊引用回复" on:c.quoteMode tag:204];
        if (r == 9) return [self switchCell:@"图片仅本地存档" on:c.imageArchiveEnabled tag:208];
        return [self switchCell:@"分析时包含我发的消息" on:c.includeOwnRepliesInContext tag:207];
    }
    if (s == XMSectionMemory) {
        if (r == 0) return [self cellWithTitle:@"查看记忆档案" detail:[NSString stringWithFormat:@"%lu 位", (unsigned long)[[JGPTMemoryVC allCount] unsignedIntegerValue]] accessory:UITableViewCellAccessoryDisclosureIndicator];
        if (r == 1) {
            NSSet *wl = [JGPTConfig shared].memoryExtractWhitelist;
            NSString *detail = wl.count
                ? [NSString stringWithFormat:@"已授权 %lu 个会话", (unsigned long)wl.count]
                : @"未设限（对所有会话生效）";
            return [self cellWithTitle:@"记忆提取白名单" detail:detail accessory:UITableViewCellAccessoryDisclosureIndicator];
        }
        return [self cellWithTitle:@"清除全部记忆" detail:@"" accessory:UITableViewCellAccessoryNone];
    }
    if (s == XMSectionHistory) {
        if (r == 0) return [self cellWithTitle:@"导入本地文件（JSON）" detail:@"从外部工具 / 其它机器导出的聊天记录" accessory:UITableViewCellAccessoryDisclosureIndicator];
        return [self cellWithTitle:@"拉取本机微信历史" detail:@"按会话双游标翻页，只导你指定的会话" accessory:UITableViewCellAccessoryDisclosureIndicator];
    }
    if (s == XMSectionAssistant) {
        if (r == 1) return [self switchCell:@"导航栏空白处三击进入" on:[NSUserDefaults.standardUserDefaults boolForKey:@"JGPTAssistantQuickEntry"] tag:301];
        if (r == 2) return [self switchCell:@"自动整理任务与承诺" on:[NSUserDefaults.standardUserDefaults boolForKey:@"JGPTAssistantAutoOrganize"] tag:302];
        return [self cellWithTitle:@"AI 助手" detail:@"打开对话" accessory:UITableViewCellAccessoryDisclosureIndicator];
    }
    if (s == XMSectionUsage) {
        NSArray *lanes = @[@"chat", @"image", @"video"];
        NSArray *titles = @[@"对话", @"画图", @"视频"];
        NSDictionary *u = [c usageForLane:lanes[r]];
        return [self cellWithTitle:titles[r]
                            detail:[NSString stringWithFormat:@"今日 %@ / 累计 %@", u[@"today"], u[@"total"]]
                         accessory:UITableViewCellAccessoryNone];
    }
    return [self cellWithTitle:@"关于" detail:@"版本 3.1.2" accessory:UITableViewCellAccessoryDisclosureIndicator];
}

- (void)switchChanged:(UISwitch *)sw {
    JGPTConfig *c = [JGPTConfig shared];
    switch (sw.tag) {
        case 100: c.enabled = sw.isOn; break;
        case 103: c.showCard = sw.isOn; break;
        case 200: c.judgeEnabled = sw.isOn; break;
        case 201: c.genEnabled = sw.isOn; break;
        case 202: c.realTone = sw.isOn; break;
        case 203: c.groupNoAt = sw.isOn; break;
        case 204: c.quoteMode = sw.isOn; break;
        case 206: c.autoReplyEnabled = sw.isOn; break;
        case 207: c.includeOwnRepliesInContext = sw.isOn; break;
        case 208: c.imageArchiveEnabled = sw.isOn; break;
        case 301: [NSUserDefaults.standardUserDefaults setBool:sw.isOn forKey:@"JGPTAssistantQuickEntry"]; break;
        case 302: [NSUserDefaults.standardUserDefaults setBool:sw.isOn forKey:@"JGPTAssistantAutoOrganize"]; break;
        default: break;
    }
    [c synchronize];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    JGPTConfig *c = [JGPTConfig shared];
    NSInteger s = indexPath.section, r = indexPath.row;

    if (s == XMSectionBasic && r == 1) {
        JGPTDiagVC *d = [[JGPTDiagVC alloc] init];
        [self.navigationController pushViewController:d animated:YES];
        return;
    }
    if (s == XMSectionApi) {
        if (r == 0) [self choosePreset];
        else if (r == 1) [self showEndpointActions];
        else if (r == 2) {
            [JGPTCommon input:@"API Key" value:c.apiKey in:self done:^(NSString *t) { c.apiKey = t; [c synchronize]; }];
        } else if (r == 3) {
            [JGPTCommon input:@"对话模型" value:c.apiModel in:self done:^(NSString *t) { c.apiModel = t; [c synchronize]; }];
        } else if (r == 4) {
            [self fetchModels];
        } else if (r == 5) {
            [JGPTCommon input:@"多 Key 轮换（备用 Key，换行/逗号/分号分隔，401/403 自动换下一个）"
                            value:c.apiKeysExtra in:self done:^(NSString *t) {
                c.apiKeysExtra = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                [c synchronize];
                [JGPTCommon toast:[NSString stringWithFormat:@"当前 Key 池 %lu 个", (unsigned long)[c apiKeyPool].count] in:self.view];
            }];
        } else if (r == 6) {
            [self chooseContext];
        }
    } else if (s == XMSectionMedia) {
        if (r == 0) {
            [JGPTCommon input:@"画图 / 视频接口（留空复用主接口）" value:c.mediaBase in:self done:^(NSString *t) {
                c.mediaBase = t;
                [c synchronize];
            }];
        } else if (r == 1) {
            [JGPTCommon input:@"画图 Key（留空复用主 Key）" value:c.mediaKey in:self done:^(NSString *t) {
                c.mediaKey = t;
                [c synchronize];
            }];
        } else if (r == 2) {
            [JGPTCommon input:@"画图模型" value:c.imageModel in:self done:^(NSString *t) { c.imageModel = t; [c synchronize]; }];
        } else if (r == 3) {
            [JGPTCommon input:@"视频 Key（必填，单独分组）" value:c.videoKey in:self done:^(NSString *t) {
                c.videoKey = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                [c synchronize];
            }];
        } else if (r == 4) {
            [JGPTCommon input:@"视频模型" value:c.videoModel in:self done:^(NSString *t) { c.videoModel = t; [c synchronize]; }];
        } else if (r == 5) {
            [self fetchMediaModels];
        } else if (r == 6) {
            [self fetchVideoModels];
        } else {
            [self.navigationController pushViewController:[[JGPTMediaLogVC alloc] init] animated:YES];
        }
    } else if (s == XMSectionMemory) {
        if (r == 0) [self.navigationController pushViewController:[[JGPTMemoryListVC alloc] init] animated:YES];
        else if (r == 1) [self.navigationController pushViewController:[[JGPTWhitelistVC alloc] init] animated:YES];
        else [self confirmClearMemory];
    } else if (s == XMSectionHistory) {
        if (r == 0) {
            // 导入本地文件：全量页（不锁会话，talker 字段自动分流）
            [self.navigationController pushViewController:[[JGPTImportListVC alloc] initWithAll:YES] animated:YES];
        } else {
            // 拉本机微信历史：先选会话，再走 JGPTHistoryExporter
            [self chooseHistoryChat];
        }
    } else if (s == XMSectionAssistant) {
        // H5.2-B：AI 助手（H5 最小集成页）——WKWebView + 受控 JSBridge（diag 白名单）
        if (r == 0) [self.navigationController pushViewController:[[JGPTAssistantVC alloc] init] animated:YES];
    } else if (s == XMSectionBehavior) {
        if (r == 4) {
            [self.navigationController pushViewController:[[JGPTToneVC alloc] init] animated:YES];
        } else if (r == 5) {
            [self chooseAutoReplyIndex];
        } else if (r == 6) {
            [self chooseReplyCount];
        }
    } else if (s == XMSectionUsage) {
        [c clearUsage];
        [self.tableView reloadData];
        [JGPTCommon toast:@"已清零" in:self.view];
    } else if (s == XMSectionAbout) {
        [self.navigationController pushViewController:[[JGPTAboutVC alloc] init] animated:YES];
    }
}

- (void)chooseReplyCount {
    JGPTConfig *c = [JGPTConfig shared];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"建议回复条数"
                                                              message:@"每条消息下面显示几条建议"
                                                       preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSInteger i = 1; i <= 10; i++) {
        NSString *title = [NSString stringWithFormat:@"%ld 条%@", (long)i, (i == 4 ? @"（默认）" : @"")];
        [a addAction:[UIAlertAction actionWithTitle:title
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *_) {
            c.replyCount = i;
            [c synchronize];
            [self.tableView reloadData];
        }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    a.popoverPresentationController.sourceView = self.view;
    a.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2, 120, 1, 1);
    [self presentViewController:a animated:YES completion:nil];
}

// 第三阶段 3.1：拉本机微信历史——先让用户指定会话（不做启动即全扫），
// 再走 JGPTHistoryExporter 双游标分页。会话号手输 wxid / 群号，
// 或从记忆档案里挑一个已有联系人。
- (void)chooseHistoryChat {
    NSArray<JGPTMemoryNote *> *notes = [[JGPTMemoryStore shared] allNotes];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"拉取哪个会话的微信历史"
                                                              message:@"只导你指定的会话（双游标翻页，200 条/批）。可手输 wxid / 群号，或选一个已有联系人。"
                                                       preferredStyle:UIAlertControllerStyleActionSheet];
    for (JGPTMemoryNote *n in notes) {
        NSString *label = n.displayName.length ? n.displayName : n.wxid;
        [a addAction:[UIAlertAction actionWithTitle:label style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *_) {
            [self runHistoryExportFor:n.wxid];
        }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:@"手输 wxid / 群号" style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *_) {
        [JGPTCommon input:@"要拉取的会话（wxid 或 @chatroom 群号）" value:@"" in:self done:^(NSString *t) {
            NSString *wxid = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (!wxid.length) { [JGPTCommon toast:@"会话号不能为空" in:self.view]; return; }
            [self runHistoryExportFor:wxid];
        }];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    a.popoverPresentationController.sourceView = self.view;
    a.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2, 120, 1, 1);
    [self presentViewController:a animated:YES completion:nil];
}

// 真跑导出：全量（fromTime=0）拉，后台串行 + 限流，每批落库。
- (void)runHistoryExportFor:(NSString *)wxid {
    if (!wxid.length) return;
    JGPTWeChat *wx = [JGPTWeChat shared];
    NSString *name = [wx displayNameFor:wxid];
    [JGPTCommon toast:[NSString stringWithFormat:@"开始拉「%@」的微信历史…（后台运行，可切走）",
                       name.length ? name : wxid] in:self.view];
    // toast 不依赖「设置页还活着」：用 topViewController 兜底，
    // 即使用户在拉取途中切走了设置页，完成提示也能弹出来。
    [JGPTHistoryExporter exportChat:wxid fromTime:0 toTime:0 progress:^(NSString *chat, NSArray<NSDictionary *> *entries, NSInteger fetched, NSInteger inserted) {
        // 三个数分开显示：本批新增(inserted) / 本批取回(fetched) / 累计总数(storedCountFor)。
        // 不能用 storedCountFor 当“本批新增”（那是累计总数，会误导）。
        dispatch_async(dispatch_get_main_queue(), ^{
            UIView *host = [JGPTCommon topViewController].view;
            [JGPTCommon toast:[NSString stringWithFormat:@"本批 +%ld / 取回 %ld · 累计 %ld",
                               (long)inserted, (long)fetched,
                               (long)[JGPTHistoryExporter storedCountFor:chat]] in:host];
        });
    } completion:^(NSString *chat, NSInteger inserted, NSInteger skipped, NSInteger totalFetched, BOOL finished, BOOL cancelled) {
        dispatch_async(dispatch_get_main_queue(), ^{
            UIView *host = [JGPTCommon topViewController].view;
            if (finished) {
                [JGPTCommon toast:[NSString stringWithFormat:@"拉取完成：新入库 %ld / 共 %ld（去重 %ld）",
                                   (long)inserted, (long)totalFetched, (long)skipped] in:host];
            } else {
                [JGPTCommon toast:[NSString stringWithFormat:@"已拉 %ld 条（到安全上限，可再点一次续传）",
                                   (long)totalFetched] in:host];
            }
        });
    }];
}

- (void)chooseAutoReplyIndex {
    JGPTConfig *c = [JGPTConfig shared];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"自动回复第几条"
                                                              message:@"自动发出建议回复里的第几条"
                                                       preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSInteger i = 0; i < 4; i++) {
        [a addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"第 %ld 条", (long)(i + 1)]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *_) {
            c.autoReplyIndex = i;
            [c synchronize];
            [self.tableView reloadData];
        }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    a.popoverPresentationController.sourceView = self.view;
    a.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2, 120, 1, 1);
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark - 线路

- (void)choosePreset {
    JGPTConfig *c = [JGPTConfig shared];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"接口线路" message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    [a addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"默认 · %@", JGPTDefaultBase]
                                          style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *_) {
        c.apiPreset = JGPTApiPresetDefault;
        [c synchronize];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"自定义"
                                          style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *_) {
        c.apiPreset = JGPTApiPresetCustom;
        [c synchronize];
        [JGPTCommon input:@"自定义端点" value:c.customBase in:self done:^(NSString *t) {
            c.customBase = t;
            [c synchronize];
        }];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    a.popoverPresentationController.sourceView = self.view;
    a.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2, 120, 1, 1);
    [self presentViewController:a animated:YES completion:nil];
}

- (void)showEndpointActions {
    JGPTConfig *c = [JGPTConfig shared];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"端点" message:[c resolvedBase] preferredStyle:UIAlertControllerStyleActionSheet];
    [a addAction:[UIAlertAction actionWithTitle:@"复制" style:UIAlertActionStyleDefault handler:^(UIAlertAction *_) {
        [UIPasteboard generalPasteboard].string = [c resolvedBase];
        [JGPTCommon toast:@"已复制" in:self.view];
    }]];
    if (c.apiPreset == JGPTApiPresetCustom) {
        [a addAction:[UIAlertAction actionWithTitle:@"修改自定义地址" style:UIAlertActionStyleDefault handler:^(UIAlertAction *_) {
            [JGPTCommon input:@"自定义端点" value:c.customBase in:self done:^(NSString *t) {
                c.customBase = t;
                [c synchronize];
            }];
        }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
    a.popoverPresentationController.sourceView = self.view;
    a.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2, 120, 1, 1);
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark - 获取模型

- (void)fetchModels {
    [JGPTCommon toast:@"正在获取模型…" in:self.view];
    __weak typeof(self) weakSelf = self;
    [[JGPTClient shared] fetchModelsWithCompletion:^(NSArray<NSString *> *ids, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!ids.count) {
                [JGPTCommon alert:@"获取失败" message:error.localizedDescription ?: @"未返回模型" in:weakSelf];
                return;
            }
            weakSelf.fetchedModels = ids;
            [weakSelf showModelPicker:ids];
        });
    }];
}

- (void)showModelPicker:(NSArray<NSString *> *)ids {
    JGPTConfig *c = [JGPTConfig shared];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"模型（%lu）", (unsigned long)ids.count]
                                                              message:@"选择后写入对话模型"
                                                       preferredStyle:UIAlertControllerStyleActionSheet];
    NSInteger limit = MIN((NSInteger)ids.count, 40);
    for (NSInteger i = 0; i < limit; i++) {
        NSString *mid = ids[i];
        [a addAction:[UIAlertAction actionWithTitle:mid style:UIAlertActionStyleDefault handler:^(UIAlertAction *_) {
            c.apiModel = mid;
            [c synchronize];
            [JGPTCommon toast:[NSString stringWithFormat:@"已选 %@", mid] in:self.view];
        }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    a.popoverPresentationController.sourceView = self.view;
    a.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2, 120, 1, 1);
    [self presentViewController:a animated:YES completion:nil];
}

- (void)fetchMediaModels {
    [JGPTCommon toast:@"正在获取画图模型…" in:self.view];
    __weak typeof(self) weakSelf = self;
    [[JGPTClient shared] fetchMediaModelsWithCompletion:^(NSArray<NSString *> *ids, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!ids.count) {
                [JGPTCommon alert:@"获取失败" message:error.localizedDescription ?: @"未返回模型" in:weakSelf];
                return;
            }
            [weakSelf showMediaModelPicker:ids];
        });
    }];
}

- (void)showMediaModelPicker:(NSArray<NSString *> *)ids {
    JGPTConfig *c = [JGPTConfig shared];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"画图模型（%lu）", (unsigned long)ids.count]
                                                              message:@"写入画图模型"
                                                       preferredStyle:UIAlertControllerStyleActionSheet];
    NSInteger limit = MIN((NSInteger)ids.count, 40);
    for (NSInteger i = 0; i < limit; i++) {
        NSString *mid = ids[i];
        [a addAction:[UIAlertAction actionWithTitle:mid style:UIAlertActionStyleDefault handler:^(UIAlertAction *_) {
            c.imageModel = mid;
            [c synchronize];
            [JGPTCommon toast:[NSString stringWithFormat:@"已选 %@", mid] in:self.view];
        }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    a.popoverPresentationController.sourceView = self.view;
    a.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2, 120, 1, 1);
    [self presentViewController:a animated:YES completion:nil];
}

- (void)fetchVideoModels {
    [JGPTCommon toast:@"正在获取视频模型…" in:self.view];
    __weak typeof(self) weakSelf = self;
    [[JGPTClient shared] fetchVideoModelsWithCompletion:^(NSArray<NSString *> *ids, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSArray *videoOnly = ids;
            NSPredicate *p = [NSPredicate predicateWithBlock:^BOOL(NSString *mid, NSDictionary *bindings) {
                NSString *l = mid.lowercaseString;
                return [l containsString:@"video"] || [l containsString:@"grok"] || [l containsString:@"seedance"] || [l containsString:@"sora"] || [l containsString:@"veo"];
            }];
            NSArray *filtered = [ids filteredArrayUsingPredicate:p];
            if (filtered.count) videoOnly = filtered;
            if (!videoOnly.count) {
                [JGPTCommon alert:@"获取失败" message:error.localizedDescription ?: @"未返回模型" in:weakSelf];
                return;
            }
            [weakSelf showVideoModelPicker:videoOnly];
        });
    }];
}

- (void)showVideoModelPicker:(NSArray<NSString *> *)ids {
    JGPTConfig *c = [JGPTConfig shared];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"视频模型（%lu）", (unsigned long)ids.count]
                                                              message:@"选择后写入视频模型"
                                                       preferredStyle:UIAlertControllerStyleActionSheet];
    NSInteger limit = MIN((NSInteger)ids.count, 40);
    for (NSInteger i = 0; i < limit; i++) {
        NSString *mid = ids[i];
        [a addAction:[UIAlertAction actionWithTitle:mid style:UIAlertActionStyleDefault handler:^(UIAlertAction *_) {
            c.videoModel = mid;
            [c synchronize];
            [JGPTCommon toast:[NSString stringWithFormat:@"已选 %@", mid] in:self.view];
        }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    a.popoverPresentationController.sourceView = self.view;
    a.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2, 120, 1, 1);
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark - 其他

- (void)chooseContext {
    JGPTConfig *c = [JGPTConfig shared];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"关联上下文" message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSNumber *n in @[@0, @3, @5, @8, @10, @15]) {
        [a addAction:[UIAlertAction actionWithTitle:[n integerValue] == 0 ? @"不关联" : [NSString stringWithFormat:@"%@ 条", n]
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *_) {
            c.contextLines = [n integerValue];
            [c synchronize];
        }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    a.popoverPresentationController.sourceView = self.view;
    a.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2, 120, 1, 1);
    [self presentViewController:a animated:YES completion:nil];
}

- (void)confirmClearMemory {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"清除全部记忆" message:@"所有联系人的相处笔记、插件保存的聊天历史和结构化记忆都会删除，不可恢复。" preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:@"删除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *_) {
        BOOL saved = [[JGPTMemoryVC store] removeAll];
        [JGPTCommon toast:(saved ? @"已清除" : @"部分数据未能清除，请重启微信后检查") in:self.view];
        [self.tableView reloadData];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

@end

@implementation JGPTToneVC

- (instancetype)init {
    if (@available(iOS 13.0, *)) return [super initWithStyle:UITableViewStyleInsetGrouped];
    return [super initWithStyle:UITableViewStyleGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"话术人设";
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return [JGPTPrompts toneNames].count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    NSString *name = [JGPTPrompts toneNames][indexPath.row];
    cell.textLabel.text = name;
    cell.accessoryType = [[JGPTConfig shared].tones containsObject:name] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    JGPTConfig *c = [JGPTConfig shared];
    NSString *name = [JGPTPrompts toneNames][indexPath.row];
    NSMutableArray *tones = [c.tones mutableCopy] ?: [NSMutableArray array];
    if ([tones containsObject:name]) [tones removeObject:name];
    else [tones addObject:name];
    c.tones = tones;
    [c synchronize];
    [tableView reloadData];
}

@end

#pragma mark - 诊断（第三阶段 3.0）

// 微信方法表探测结果页：整屏只读文本 + 右上角「复制」。
// 文本在 viewDidLoad 后台线程生成（全量类表扫描要几秒），生成完再刷新。
@implementation JGPTDiagVC {
    @protected
    NSString *diag;
}

- (instancetype)init {
    if (@available(iOS 13.0, *)) { self = [super initWithStyle:UITableViewStyleInsetGrouped]; }
    else { self = [super initWithStyle:UITableViewStyleGrouped]; }
    if (self) {
        diag = @"正在生成方法表…（首次约 2~5 秒）";
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"微信方法表（诊断）";
    UIBarButtonItem *copyBtn = [[UIBarButtonItem alloc] initWithTitle:@"复制"
                                                                style:UIBarButtonItemStylePlain
                                                               target:self
                                                               action:@selector(copyAll)];
    self.navigationItem.rightBarButtonItem = copyBtn;

    // 后台生成：dumpText 是纯 runtime 只读（class_copyClassList/method/ivar），
    // 但全量类表扫描较重，放后台避免卡聊天页
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSString *t = [JGPTProbe dumpText];
        // 第三阶段 3.1：方法表后面拼一段「历史导出诊断」（各会话历史条数 +
        // export_run.json 运行记录 + 关键 selector 是否存在），一并复制发回，
        // 方便坐实游标语义 / selector 是否在线
        NSString *xdiag = [JGPTHistoryExporter diagText];
        NSString *base = t.length
            ? t
            : @"（方法表为空：CMessageMgr 等类不可用，微信可能未启动完成）";
        NSString *combined = [base stringByAppendingFormat:@"\n\n%@", xdiag ?: @""];
        dispatch_async(dispatch_get_main_queue(), ^{
            diag = combined;
            [self.tableView reloadData];
        });
    });
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return 1 + [diag componentsSeparatedByString:@"\n"].count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    if (indexPath.row == 0) {
        cell.textLabel.text = @"只读探测结果。点右上角「复制」，整段发给开发者即可。";
        cell.textLabel.textColor = [UIColor secondaryLabelColor];
        cell.textLabel.font = [UIFont systemFontOfSize:12];
    } else {
        NSString *line = [[diag componentsSeparatedByString:@"\n"] objectAtIndex:(indexPath.row - 1)];
        cell.textLabel.text = line;
        cell.textLabel.font = [UIFont fontWithName:@"Menlo" size:9] ?: [UIFont monospacedSystemFontOfSize:9 weight:UIFontWeightRegular];
        cell.textLabel.textColor = [UIColor labelColor];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    return cell;
}

- (void)copyAll {
    if (!diag.length) return;
    [UIPasteboard generalPasteboard].string = diag;
    [JGPTCommon toast:@"已复制，去聊天里粘贴" in:self.view];
}

@end

#pragma mark - 记忆提取白名单（第三阶段 3.2 / 2.10.3）

// 白名单管理页：列出已有记忆档案的联系人 + 可手动加 wxid；勾选 = 授权该会话提取记忆。
// 白名单为空 = 不限制（对所有会话生效）；一旦加了任意一个，就只对这些会话提取。
@implementation JGPTWhitelistVC

- (instancetype)init {
    if (@available(iOS 13.0, *)) return [super initWithStyle:UITableViewStyleInsetGrouped];
    return [super initWithStyle:UITableViewStyleGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"记忆提取白名单";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"加 wxid"
                                                                               style:UIBarButtonItemStylePlain
                                                                              target:self
                                                                              action:@selector(addWxidTapped)];
}

// 数据源 = 已有记忆档案（notes）+ 已在白名单里但还没建档的（按 wxid 兜底显示）
- (NSArray<JGPTMemoryNote *> *)rows {
    JGPTConfig *c = [JGPTConfig shared];
    NSMutableArray<JGPTMemoryNote *> *out = [[JGPTMemoryStore shared] allNotes].mutableCopy ?: [NSMutableArray array];
    NSMutableSet<NSString *> *have = [NSMutableSet set];
    for (JGPTMemoryNote *n in out) [have addObject:n.wxid];
    // 白名单里但没建档的，补占位行
    for (NSString *wxid in c.memoryExtractWhitelist) {
        if (![have containsObject:wxid]) {
            JGPTMemoryNote *ph = [JGPTMemoryNote new];
            ph.wxid = wxid;
            ph.displayName = @"";
            [out addObject:ph];
        }
    }
    return out;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return [self rows].count;
}
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    JGPTConfig *c = [JGPTConfig shared];
    return c.memoryExtractWhitelist.count
        ? [NSString stringWithFormat:@"已授权 %lu 个会话。空白名单 = 对所有会话提取；加白名单后只提取勾选的会话。",
           (unsigned long)c.memoryExtractWhitelist.count]
        : @"当前未设白名单：对所有会话都能提取记忆。点下方任意联系人勾选可加入白名单（加入后即只限白名单）。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    JGPTMemoryNote *n = [self rows][indexPath.row];
    JGPTConfig *c = [JGPTConfig shared];
    BOOL on = [c.memoryExtractWhitelist containsObject:n.wxid];
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    cell.textLabel.text = n.displayName.length ? n.displayName : n.wxid;
    cell.detailTextLabel.text = n.wxid;
    cell.accessoryType = on ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    JGPTMemoryNote *n = [self rows][indexPath.row];
    JGPTConfig *c = [JGPTConfig shared];
    if ([c.memoryExtractWhitelist containsObject:n.wxid]) [c removeMemoryExtractWhitelist:n.wxid];
    else [c addMemoryExtractWhitelist:n.wxid];
    [JGPTCommon toast:(c.memoryExtractWhitelist.count
                       ? [NSString stringWithFormat:@"已授权 %lu 个会话", (unsigned long)c.memoryExtractWhitelist.count]
                       : @"已清空白名单（对所有会话生效）") in:self.view];
    [self.tableView reloadData];
}

- (void)addWxidTapped {
    JGPTConfig *c = [JGPTConfig shared];
    [JGPTCommon input:@"加入白名单的会话 wxid（或 @chatroom 群号）" value:@"" in:self
                done:^(NSString *t) {
        NSString *wxid = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!wxid.length) { [JGPTCommon toast:@"wxid 不能为空" in:self.view]; return; }
        [c addMemoryExtractWhitelist:wxid];
        [JGPTCommon toast:[NSString stringWithFormat:@"已加入，白名单现 %lu 个",
                            (unsigned long)c.memoryExtractWhitelist.count] in:self.view];
        [self.tableView reloadData];
    }];
}

@end
