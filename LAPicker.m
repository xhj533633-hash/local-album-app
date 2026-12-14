#import "LAPicker.h"
#import "LAUI.h"


// Row style matches the sidebar: cover/symbol left, body name,
// gray count right (apple-design sidebars.md / typography.md).
@interface LAPickerCell : UITableViewCell
@property (nonatomic, strong) UIImageView *iconView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *detailLabel;
@property (nonatomic, strong) UILabel *countLabel;
@property (nonatomic, assign) BOOL rowSelected;
@end
@implementation LAPickerCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style
              reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        self.iconView = [[UIImageView alloc] init];
        self.iconView.contentMode = UIViewContentModeScaleAspectFill;
        self.iconView.layer.cornerRadius = 10;
        self.iconView.layer.cornerCurve = kCACornerCurveContinuous;
        self.iconView.clipsToBounds = YES;
        [self.contentView addSubview:self.iconView];
        self.nameLabel = [[UILabel alloc] init];
        LALabelDynamic(self.nameLabel, UIFontTextStyleBody);
        self.nameLabel.textColor = [UIColor labelColor];
        self.nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [self.contentView addSubview:self.nameLabel];
        self.detailLabel = [[UILabel alloc] init];
        LALabelDynamic(self.detailLabel, UIFontTextStyleFootnote);
        self.detailLabel.textColor = [UIColor secondaryLabelColor];
        [self.contentView addSubview:self.detailLabel];
        self.countLabel = [[UILabel alloc] init];
        LALabelDynamic(self.countLabel, UIFontTextStyleCallout);
        self.countLabel.textColor = [UIColor secondaryLabelColor];
        self.countLabel.textAlignment = NSTextAlignmentRight;
        [self.contentView addSubview:self.countLabel];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.contentView.bounds;
    self.iconView.frame = CGRectMake(16, (b.size.height - 44) / 2, 44, 44);
    self.countLabel.frame = CGRectMake(b.size.width - 96, 0, 80, b.size.height);
    BOOL hasDetail = self.detailLabel.text.length > 0;
    self.nameLabel.frame = CGRectMake(74, hasDetail ? 8 : 0,
                                      b.size.width - 74 - 104,
                                      hasDetail ? 26 : b.size.height);
    self.detailLabel.frame = CGRectMake(74, 34, b.size.width - 74 - 104, 20);
    self.detailLabel.hidden = !hasDetail;
    self.contentView.backgroundColor = self.rowSelected
        ? [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
              return tc.userInterfaceStyle == UIUserInterfaceStyleDark
                  ? [UIColor colorWithWhite:1 alpha:0.12]
                  : [UIColor colorWithWhite:0 alpha:0.07];
          }]
        : [UIColor clearColor];
    self.contentView.layer.cornerRadius = 14;
    self.contentView.layer.cornerCurve = kCACornerCurveContinuous;
}
@end

@interface LAPickerViewController () <UITableViewDataSource, UITableViewDelegate, UISearchBarDelegate>
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) UISearchBar *searchBar;
@property (nonatomic, strong) NSArray<NSDictionary *> *sections; // {title, rows:[album|scope dict]}
@end

@implementation LAPickerViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor secondarySystemBackgroundColor];
    self.title = self.pickerTitle ?: @"选择相册";

    if (self.showCancel) {
        self.navigationItem.leftBarButtonItem =
            [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                                                          target:self action:@selector(cancelTapped)];
    }
    if (self.allowCreate) {
        self.navigationItem.rightBarButtonItem =
            [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                                          target:self action:@selector(createTapped)];
    }

    self.searchBar = [[UISearchBar alloc] init];
    self.searchBar.placeholder = @"搜索相册";
    self.searchBar.searchBarStyle = UISearchBarStyleMinimal;
    self.searchBar.delegate = self;
    self.searchBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.searchBar];

    self.table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.rowHeight = 60;
    self.table.backgroundColor = [UIColor clearColor];
    self.table.separatorStyle = UITableViewCellSeparatorStyleNone;
    [self.table registerClass:[LAPickerCell class] forCellReuseIdentifier:@"album"];
    self.table.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.table];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.searchBar.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [self.searchBar.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:8],
        [self.searchBar.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-8],
        [self.table.topAnchor constraintEqualToAnchor:self.searchBar.bottomAnchor],
        [self.table.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.table.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.table.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
    [self rebuildSections];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [[LAStore sharedStore] reload];
    [self rebuildSections];
    [self.table reloadData];
}

- (void)cancelTapped {
    if (self.onCancel) self.onCancel();
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)createTapped {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"新建相册"
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"相册名称";
        tf.returnKeyType = UIReturnKeyDone;
    }];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"创建" style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        NSString *name = alert.textFields.firstObject.text;
        if (!name.length) return;
        NSString *albumID = [[LAStore sharedStore] createAlbumWithName:name
                                                               private:NO
                                                                 space:@"real"
                                                              folderID:nil];
        [weakSelf pickAlbumID:albumID];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Sections

- (void)rebuildSections {
    LAStore *store = [LAStore sharedStore];
    NSString *query = self.searchBar.text;
    NSMutableArray *sections = [NSMutableArray array];

    NSMutableArray *albums = [NSMutableArray array];
    [albums addObjectsFromArray:[store albumsPrivate:NO space:@"real"]];
    if (self.includePrivate) {
        // Both spaces listed while locked (rows stay locked); once
        // unlocked only the matching space is visible.
        if (self.unlockMode == LAUnlockReal) {
            [albums addObjectsFromArray:[store albumsPrivate:YES space:@"real"]];
        } else if (self.unlockMode == LAUnlockDecoy) {
            [albums addObjectsFromArray:[store albumsPrivate:YES space:@"decoy"]];
        } else {
            [albums addObjectsFromArray:[store albumsPrivate:YES space:@"real"]];
            [albums addObjectsFromArray:[store albumsPrivate:YES space:@"decoy"]];
        }
    }
    if (query.length) {
        NSMutableArray *filtered = [NSMutableArray array];
        for (NSDictionary *a in albums) {
            if ([a[@"name"] rangeOfString:query options:NSCaseInsensitiveSearch].location != NSNotFound)
                [filtered addObject:a];
        }
        albums = filtered;
    }

    if (self.showSmartScopes && !query.length) {
        [sections addObject:@{@"title": @"本地图库", @"rows": @[
            @{@"scopeType": @"all", @"name": @"所有照片", @"symbol": @"photo.on.rectangle"},
            @{@"scopeType": @"uncategorized", @"name": @"未分类",
              @"symbol": @"rectangle.stack.badge.minus"},
            @{@"scopeType": @"favorites", @"name": @"收藏夹", @"symbol": @"heart"},
            @{@"scopeType": @"trash", @"name": @"最近删除", @"symbol": @"trash"},
        ]}];
    } else if (!self.showSmartScopes &&
               (!query.length ||
                [@"未分类" rangeOfString:query].location != NSNotFound)) {
        // Move/share destination: 未分类 = empty albumId.
        [sections addObject:@{@"title": @"本地图库", @"rows": @[
            @{@"destination": @YES, @"name": @"未分类",
              @"symbol": @"rectangle.stack.badge.minus"},
        ]}];
    }

    if (!query.length) {
        NSMutableArray *recent = [NSMutableArray array];
        NSArray *byRecent = [albums sortedArrayUsingComparator:
            ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                return [@([b[@"lastUsedAt"] doubleValue]) compare:@([a[@"lastUsedAt"] doubleValue])];
            }];
        for (NSDictionary *a in byRecent) {
            if ([a[@"lastUsedAt"] doubleValue] > 0 && recent.count < 5) [recent addObject:a];
        }
        if (recent.count) [sections addObject:@{@"title": @"最近使用", @"rows": recent}];

        NSMutableArray *pinned = [NSMutableArray array];
        for (NSDictionary *a in albums) if ([a[@"pinned"] boolValue]) [pinned addObject:a];
        if (pinned.count) [sections addObject:@{@"title": @"固定", @"rows": pinned}];
    }

    NSMutableArray *normal = [NSMutableArray array];
    NSMutableArray *priv = [NSMutableArray array];
    for (NSDictionary *a in albums) {
        if ([a[@"private"] boolValue]) [priv addObject:a]; else [normal addObject:a];
    }
    NSComparator byName = ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] localizedStandardCompare:b[@"name"]];
    };
    [normal sortUsingComparator:byName];
    [priv sortUsingComparator:byName];
    if (normal.count) [sections addObject:@{@"title": @"本地相册", @"rows": normal}];
    if (priv.count) [sections addObject:@{@"title": @"私密相册", @"rows": priv}];

    self.sections = sections;
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    [self rebuildSections];
    [self.table reloadData];
}

#pragma mark - Table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.sections.count;
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return [self.sections[section][@"rows"] count];
}
- (CGFloat)tableView:(UITableView *)tableView heightForHeaderInSection:(NSInteger)section {
    return 44;
}
- (UIView *)tableView:(UITableView *)tableView viewForHeaderInSection:(NSInteger)section {
    UIView *header = [[UIView alloc] init];
    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(16, 6, 220, 32)];
    title.text = self.sections[section][@"title"];
    title.font = LAFontWeighted(UIFontTextStyleHeadline, UIFontWeightSemibold);
    title.adjustsFontForContentSizeCategory = YES;
    title.textColor = [UIColor secondaryLabelColor];
    [header addSubview:title];
    return header;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    LAPickerCell *cell = [tableView dequeueReusableCellWithIdentifier:@"album"
                                                         forIndexPath:indexPath];
    NSDictionary *row = self.sections[indexPath.section][@"rows"][indexPath.row];
    LAStore *store = [LAStore sharedStore];
    cell.rowSelected = NO;
    cell.detailLabel.text = nil;
    cell.countLabel.hidden = NO;
    cell.iconView.backgroundColor = [UIColor clearColor];
    cell.nameLabel.text = row[@"name"];

    if (row[@"scopeType"] || row[@"destination"]) {
        cell.iconView.image = LASymbolImage(row[@"symbol"], 21);
        cell.iconView.tintColor = [UIColor systemBlueColor];
        cell.iconView.contentMode = UIViewContentModeCenter;
        NSString *scopeType = row[@"scopeType"] ?: @"uncategorized";
        NSUInteger n = [[store itemsForScope:@{@"type": scopeType}
                                      search:nil sort:@"dateDesc"] count];
        cell.countLabel.text = LAFormatCount(n);
        [cell setNeedsLayout];
        return cell;
    }

    BOOL priv = [row[@"private"] boolValue];
    BOOL locked = priv && self.unlockMode == LAUnlockLocked;
    cell.countLabel.text = LAFormatCount([store countForAlbumID:row[@"id"]]);
    NSString *folderName = nil;
    if (row[@"folderId"]) {
        for (NSDictionary *f in store.folders) {
            if ([f[@"id"] isEqualToString:row[@"folderId"]]) folderName = f[@"name"];
        }
    }
    cell.detailLabel.text = locked ? @"已锁定" : folderName;
    if (locked) {
        cell.iconView.image = LASymbolImage(@"lock.fill", 20);
        cell.iconView.tintColor = [UIColor systemRedColor];
        cell.iconView.contentMode = UIViewContentModeCenter;
    } else {
        NSDictionary *cover = [store coverItemForAlbumID:row[@"id"]];
        UIImage *thumb = cover ? [store thumbnailForItem:cover] : nil;
        if (thumb) {
            cell.iconView.image = LAResizedImage(thumb, CGSizeMake(88, 88));
            cell.iconView.contentMode = UIViewContentModeScaleAspectFill;
        } else {
            cell.iconView.image = LASymbolImage(priv ? @"lock" : @"folder", 20);
            cell.iconView.tintColor = priv ? [UIColor systemRedColor]
                                           : [UIColor systemBlueColor];
            cell.iconView.contentMode = UIViewContentModeCenter;
        }
    }
    [cell setNeedsLayout];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *row = self.sections[indexPath.section][@"rows"][indexPath.row];
    if (row[@"destination"]) {
        [self pickAlbumID:@""];
        return;
    }
    if (row[@"scopeType"]) {
        if (self.onPickScope) self.onPickScope(@{@"type": row[@"scopeType"]});
        [self dismissViewControllerAnimated:YES completion:nil];
        return;
    }
    BOOL priv = [row[@"private"] boolValue];
    if (priv && self.unlockMode == LAUnlockLocked) {
        [self promptPasswordForAlbum:row];
        return;
    }
    [self pickAlbumID:row[@"id"]];
}

- (void)promptPasswordForAlbum:(NSDictionary *)album {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"私密相册已锁定"
                                                                   message:@"输入密码"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"密码";
        tf.secureTextEntry = YES;
    }];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"解锁" style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        NSString *pw = alert.textFields.firstObject.text ?: @"";
        LAUnlockMode mode = [[LAStore sharedStore] verifyPassword:pw];
        NSString *space = album[@"space"] ?: @"real";
        BOOL match = (mode == LAUnlockReal && [space isEqualToString:@"real"]) ||
                     (mode == LAUnlockDecoy && [space isEqualToString:@"decoy"]);
        if (match) {
            weakSelf.unlockMode = mode;
            [weakSelf pickAlbumID:album[@"id"]];
        } else {
            UIAlertController *err = [UIAlertController alertControllerWithTitle:@"密码不正确"
                                                                           message:nil
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [err addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [weakSelf presentViewController:err animated:YES completion:nil];
        }
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)pickAlbumID:(NSString *)albumID {
    [[LAStore sharedStore] touchAlbumID:albumID];
    if (self.onPickAlbum) self.onPickAlbum(albumID);
    // In the share extension there is no presenting VC chain to dismiss
    // the same way; the host closes via onPickAlbum. Dismissing here is
    // a no-op in that case.
    if (self.presentingViewController) {
        [self dismissViewControllerAnimated:YES completion:nil];
    }
}

@end
