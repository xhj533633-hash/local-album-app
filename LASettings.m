#import "LASettings.h"
#import "LAStore.h"
#import "LAUI.h"

@interface LASettingsViewController () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) NSArray<NSDictionary *> *sections;
@end

@implementation LASettingsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.view.backgroundColor = LADrawerColor();
    self.view.tintColor = LAAccentColor();
    self.title = @"设置";
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"完成" style:UIBarButtonItemStyleDone
                                        target:self action:@selector(doneTapped)];
    self.table = [[UITableView alloc] initWithFrame:CGRectZero
                                              style:UITableViewStyleInsetGrouped];
    self.table.backgroundColor = [UIColor clearColor];
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.rowHeight = UITableViewAutomaticDimension;
    self.table.estimatedRowHeight = 52;
    self.table.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.table];
    [NSLayoutConstraint activateConstraints:@[
        [self.table.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.table.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.table.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.table.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
    [self rebuild];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self rebuild];
    [self.table reloadData];
}

- (void)doneTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)rebuild {
    LAStore *store = [LAStore sharedStore];
    NSUInteger total = store.items.count;
    NSString *storage = store.groupAvailable
        ? [NSString stringWithFormat:@"App Group 共享容器（与共享扩展共用）\n%@\n%@",
                                     store.resolvedGroupID ?: @"",
                                     store.baseURL.path ?: @""]
        : [NSString stringWithFormat:@"⚠️ App Group 不可用，正在用 App 私有目录。共享扩展将无法存入，请换支持 App Group 的签名方式（如 SideStore/AltStore 并保留扩展）重新签名安装。\n%@",
                                     store.baseURL.path ?: @""];
    NSString *altDetail = store.altAppGroups.count
        ? [store.altAppGroups componentsJoinedByString:@"\n"]
        : @"无（签名工具未写入）";
    NSString *provisionDetail;
    if (!store.provisionPresent) {
        provisionDetail = @"无 embedded.mobileprovision";
    } else if (store.provisionGroupIDs.count) {
        provisionDetail = [NSString stringWithFormat:@"有 application-groups：\n%@",
            [store.provisionGroupIDs componentsJoinedByString:@"\n"]];
    } else {
        provisionDetail = @"描述文件存在，但未授予 application-groups";
    }
    self.sections = @[
        @{@"title": @"本地图库", @"rows": @[
            @{@"title": @"存储位置", @"detail": storage, @"action": @""},
            @{@"title": @"实际 App Group",
              @"detail": store.resolvedGroupID ?: @"未解析到（共享容器不可用）",
              @"action": @""},
            @{@"title": @"ALTAppGroups", @"detail": altDetail, @"action": @""},
            @{@"title": @"描述文件权限", @"detail": provisionDetail, @"action": @""},
            @{@"title": @"照片与视频", @"detail": [NSString stringWithFormat:@"%lu 项", (unsigned long)total], @"action": @""},
            @{@"title": @"占用空间", @"detail": LAFormatBytes([store totalMediaBytes]), @"action": @""},
        ], @"footer": @"所有照片和视频只存在本 App 的本地图库里，不进系统相册。删除 App 会同时删除本地图库的全部数据，无法恢复，请先把重要内容分享或存回系统相册。"},
        @{@"title": @"私密相册", @"rows": @[
            @{@"title": @"Face ID 解锁", @"detail": @"", @"action": @"faceID"},
            @{@"title": store.hasPassword ? @"修改密码" : @"设置密码", @"detail": @"", @"action": @"password"},
            @{@"title": store.hasDecoyPassword ? @"修改伪密码" : @"设置伪密码",
              @"detail": @"伪密码只显示伪空间的私密相册", @"action": @"decoy"},
            @{@"title": @"立即锁定", @"detail": @"", @"action": @"lock"},
        ], @"footer": @"进后台会自动锁定。忘记密码将无法打开私密相册。"},
        @{@"title": @"关于", @"rows": @[
            @{@"title": @"版本",
              @"detail": [NSBundle mainBundle].infoDictionary[@"CFBundleShortVersionString"] ?: @"",
              @"action": @""},
        ]},
    ];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.sections.count;
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return [self.sections[section][@"rows"] count];
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return self.sections[section][@"title"];
}
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return self.sections[section][@"footer"];
}
- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"set"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                              reuseIdentifier:@"set"];
    NSDictionary *row = self.sections[indexPath.section][@"rows"][indexPath.row];
    cell.textLabel.text = row[@"title"];
    LALabelDynamic(cell.textLabel, UIFontTextStyleBody);
    LALabelDynamic(cell.detailTextLabel, UIFontTextStyleFootnote);
    cell.detailTextLabel.text = [row[@"detail"] length] ? row[@"detail"] : nil;
    cell.detailTextLabel.numberOfLines = 0;
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    if ([row[@"action"] isEqualToString:@"faceID"]) {
        UISwitch *sw = [[UISwitch alloc] init];
        sw.onTintColor = LAAccentColor();
        sw.on = [LAStore sharedStore].faceIDEnabled;
        [sw addTarget:self action:@selector(faceIDToggled:)
     forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else if (![row[@"action"] length]) {
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    cell.backgroundColor = [UIColor colorWithWhite:1 alpha:0.07];
    if ([row[@"action"] isEqualToString:@"lock"]) {
        cell.textLabel.textColor = [UIColor systemRedColor];
    } else {
        cell.textLabel.textColor = [UIColor whiteColor];
    }
    cell.detailTextLabel.textColor = [UIColor colorWithWhite:1 alpha:0.55];
    return cell;
}
- (void)faceIDToggled:(UISwitch *)sw {
    [LAStore sharedStore].faceIDEnabled = sw.on;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *row = self.sections[indexPath.section][@"rows"][indexPath.row];
    NSString *action = row[@"action"];
    if ([action isEqualToString:@"lock"]) {
        [self dismissViewControllerAnimated:YES completion:^{
            if (self.onLockNow) self.onLockNow();
        }];
    } else if ([action isEqualToString:@"password"]) {
        if (self.onChangePassword) self.onChangePassword();
    } else if ([action isEqualToString:@"decoy"]) {
        if (self.onSetDecoyPassword) self.onSetDecoyPassword();
    }
}

@end
