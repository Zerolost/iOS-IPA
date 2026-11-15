#import "DashboardController.h"
#import "AccountPool.h"
#import "UsageStore.h"

static NSDictionary *DBDict(id value) { return [value isKindOfClass:NSDictionary.class] ? value : @{}; }
static NSString *DBString(id value) { return [value isKindOfClass:NSString.class] ? value : @""; }
static NSString *DBCount(id value) {
  if (![value isKindOfClass:NSNumber.class]) return @"未知";
  NSNumberFormatter *format = [NSNumberFormatter new]; format.numberStyle = NSNumberFormatterDecimalStyle;
  return [format stringFromNumber:value];
}

@interface DashboardController ()
@property (nonatomic) BOOL usageMode;
@property (nonatomic, strong) NSDictionary *usage;
@property (nonatomic, strong) NSArray<NSDictionary *> *accounts;
@property (nonatomic, strong) NSArray<NSString *> *models;
@property (nonatomic, strong) id observer;
@end

@implementation DashboardController
- (instancetype)initWithUsage:(BOOL)usage {
  if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) _usageMode = usage;
  return self;
}
- (void)viewDidLoad {
  [super viewDidLoad];
  self.title = self.usageMode ? @"Token 用量" : @"账号轮巡";
  self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:self.usageMode ? UIBarButtonSystemItemRefresh : UIBarButtonSystemItemAdd target:self action:@selector(primaryAction)];
  self.refreshControl = [UIRefreshControl new];
  [self.refreshControl addTarget:self action:@selector(reload) forControlEvents:UIControlEventValueChanged];
  __weak DashboardController *weak = self;
  self.observer = [NSNotificationCenter.defaultCenter addObserverForName:DVAccountPoolDidChange object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) { [weak reload]; }];
  [self reload];
}
- (void)dealloc { if (_observer) [NSNotificationCenter.defaultCenter removeObserver:_observer]; }
- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; [self reload]; }
- (void)reload {
  self.usage = UsageStore.shared.snapshot;
  self.accounts = AccountPool.shared.snapshot;
  self.models = [[DBDict(self.usage[@"models"]) allKeys] sortedArrayUsingSelector:@selector(compare:)];
  [self.tableView reloadData]; [self.refreshControl endRefreshing];
}
- (void)primaryAction { if (self.usageMode) [self reload]; else if (self.onAddAccount) self.onAddAccount(); }
- (NSInteger)numberOfSectionsInTableView:(UITableView *)view { return self.usageMode ? 4 : 2; }
- (NSInteger)tableView:(UITableView *)view numberOfRowsInSection:(NSInteger)section {
  if (!self.usageMode) return section == 0 ? 2 : MAX((NSInteger)self.accounts.count, 1);
  if (section == 0) return 5;
  if (section == 1) return MAX((NSInteger)self.models.count, 1);
  if (section == 2) return MAX((NSInteger)self.accounts.count, 1);
  return 1;
}
- (NSString *)tableView:(UITableView *)view titleForHeaderInSection:(NSInteger)section {
  if (!self.usageMode) return section == 0 ? @"调度与健康检查" : @"已保存账号";
  return @[@"累计实际用量", @"按模型", @"按账号", @"存储状态"][(NSUInteger)section];
}
- (NSString *)tableView:(UITableView *)view titleForFooterInSection:(NSInteger)section {
  if (!self.usageMode && section == 0) return @"每个新请求轮巡健康账号；失败不自动转投。保活每隔至少五分钟检查一个账号，只读模型目录，不发送聊天。iOS 强制结束 App 后无法保活。";
  if (self.usageMode && section == 0) return @"仅统计上游实际报告的 Token；未知不等于零。缓存 Token 是输入细分，不重复加到总量。每日记录以 UTC 分组，统计不包含提示词和回复正文。";
  if (self.usageMode && section == 3) return @"统计仅记录本 App 发出的模型请求，不代表账号账单或剩余额度。";
  return nil;
}
- (NSString *)summary:(NSDictionary *)bucket {
  NSDictionary *actual = DBDict(bucket[@"actual"]);
  return [NSString stringWithFormat:@"%@ 次 · 输入 %@ · 输出 %@", DBCount(bucket[@"requests"] ?: @0), DBCount(actual[@"prompt_tokens"]), DBCount(actual[@"completion_tokens"])];
}
- (UITableViewCell *)tableView:(UITableView *)view cellForRowAtIndexPath:(NSIndexPath *)index {
  UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
  cell.selectionStyle = UITableViewCellSelectionStyleNone;
  cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
  cell.detailTextLabel.numberOfLines = 3;
  if (!self.usageMode) {
    if (index.section == 0) {
      cell.textLabel.text = index.row == 0 ? @"轮巡策略" : @"低频只读保活";
      cell.detailTextLabel.text = index.row == 0 ? @"按请求选择下一个可用账号 · 不重投失败请求" : @"账号到期需重新登录；不会创建网页 session";
      if (index.row == 1) {
        UISwitch *toggle = [UISwitch new];
        toggle.on = [NSUserDefaults.standardUserDefaults objectForKey:@"devin.pool.keepalive"] ? [NSUserDefaults.standardUserDefaults boolForKey:@"devin.pool.keepalive"] : YES;
        [toggle addTarget:self action:@selector(toggleKeepAlive:) forControlEvents:UIControlEventValueChanged]; cell.accessoryView = toggle;
      }
    } else if (index.row < (NSInteger)self.accounts.count) {
      NSDictionary *account = self.accounts[(NSUInteger)index.row];
      cell.textLabel.text = DBString(account[@"name"]).length ? account[@"name"] : (DBString(account[@"label"]).length ? account[@"label"] : @"已保存账号");
      NSString *status = DBString(account[@"status"]);
      if (!status.length) status = DBString(account[@"state"]);
      NSDictionary *states = @{@"ready":@"可用", @"healthy":@"可用", @"disabled":@"已暂停", @"cooling":@"冷却中", @"cooldown":@"冷却中", @"needs_login":@"需重新登录", @"expired":@"已过期", @"busy":@"繁忙", @"unavailable":@"暂不可用"};
      cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · 并发 %@\n点按重命名、暂停、恢复检查或移除", states[status] ?: (status.length ? status : @"待检查"), DBCount(account[@"inflight"] ?: account[@"inFlight"] ?: @0)];
      cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator; cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    } else { cell.textLabel.text = @"还没有账号"; cell.detailTextLabel.text = @"点右上角 +，登录并完成自动授权后加入账号池。"; }
    return cell;
  }
  NSDictionary *bucket = DBDict(self.usage[@"total"]);
  NSDictionary *actual = DBDict(bucket[@"actual"]);
  if (index.section == 0) {
    NSArray *titles = @[@"输入 Token", @"输出 Token", @"总 Token", @"请求次数", @"未知用量请求"];
    NSArray *values = @[actual[@"prompt_tokens"] ?: NSNull.null, actual[@"completion_tokens"] ?: NSNull.null, actual[@"total_tokens"] ?: NSNull.null, bucket[@"requests"] ?: @0, @(MAX(0LL, [bucket[@"requests"] longLongValue] - [DBDict(bucket[@"actual_observations"])[@"total_tokens"] longLongValue]))];
    cell.textLabel.text = titles[(NSUInteger)index.row]; cell.detailTextLabel.text = DBCount(values[(NSUInteger)index.row]);
    if (index.row == 3) cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · 成功 %@ · 失败 %@", DBCount(bucket[@"requests"] ?: @0), DBCount(bucket[@"successes"] ?: @0), DBCount(bucket[@"failures"] ?: @0)];
  } else if (index.section == 1 && index.row < (NSInteger)self.models.count) {
    NSString *model = self.models[(NSUInteger)index.row]; cell.textLabel.text = model; cell.detailTextLabel.text = [self summary:DBDict(self.usage[@"models"])[model]];
  } else if (index.section == 2 && index.row < (NSInteger)self.accounts.count) {
    NSDictionary *account = self.accounts[(NSUInteger)index.row];
    NSString *identifier = DBString(account[@"accountID"]).length ? account[@"accountID"] : DBString(account[@"id"]);
    cell.textLabel.text = DBString(account[@"name"]).length ? account[@"name"] : (DBString(account[@"label"]).length ? account[@"label"] : @"账号");
    cell.detailTextLabel.text = [self summary:DBDict(self.usage[@"accounts"])[[UsageStore accountKeyForIdentifier:identifier]]];
  } else if (index.section == 3) {
    BOOL okay = [self.usage[@"persistence_ok"] boolValue]; cell.textLabel.text = okay ? @"统计已安全保存" : @"统计存储异常"; cell.detailTextLabel.text = okay ? @"本地持久化 · 不记录消息内容或凭据" : @"内存统计可能未写入磁盘，请检查可用存储。"; cell.textLabel.textColor = okay ? UIColor.labelColor : UIColor.systemOrangeColor;
  } else { cell.textLabel.text = @"暂无记录"; }
  return cell;
}
- (void)toggleKeepAlive:(UISwitch *)toggle {
  [NSUserDefaults.standardUserDefaults setBool:toggle.on forKey:@"devin.pool.keepalive"];
  [AccountPool.shared setKeepAliveAuthorized:toggle.on];
  if (toggle.on) [AccountPool.shared startKeepAlive]; else [AccountPool.shared stopKeepAlive];
}
- (void)showError:(NSError *)error {
  if (!error) { [self reload]; return; }
  UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"操作未完成" message:@"账号正在使用、凭据不可读取或本地保存失败。请稍后重试。" preferredStyle:UIAlertControllerStyleAlert];
  [alert addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleCancel handler:nil]]; [self presentViewController:alert animated:YES completion:nil];
}
- (void)tableView:(UITableView *)view didSelectRowAtIndexPath:(NSIndexPath *)index {
  [view deselectRowAtIndexPath:index animated:YES];
  if (self.usageMode || index.section != 1 || index.row >= (NSInteger)self.accounts.count) return;
  NSDictionary *account = self.accounts[(NSUInteger)index.row];
  NSString *identifier = DBString(account[@"accountID"]).length ? account[@"accountID"] : DBString(account[@"id"]);
  if (!identifier.length) return;
  NSString *name = DBString(account[@"name"]).length ? account[@"name"] : DBString(account[@"label"]);
  UIAlertController *menu = [UIAlertController alertControllerWithTitle:name.length ? name : @"账号管理" message:@"管理本地账号；不会注销或删除远端账号。" preferredStyle:UIAlertControllerStyleActionSheet];
  BOOL enabled = [account[@"enabled"] boolValue];
  [menu addAction:[UIAlertAction actionWithTitle:enabled ? @"暂停此账号" : @"启用此账号" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) { NSError *error = nil; [AccountPool.shared setEnabled:!enabled accountID:identifier error:&error]; [self showError:error]; }]];
  [menu addAction:[UIAlertAction actionWithTitle:@"重命名" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
    UIAlertController *edit = [UIAlertController alertControllerWithTitle:@"账号备注" message:nil preferredStyle:UIAlertControllerStyleAlert];
    [edit addTextFieldWithConfigurationHandler:^(UITextField *field) { field.text = name; field.placeholder = @"账号名称"; }];
    [edit addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [edit addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *save) { NSError *error = nil; [AccountPool.shared renameAccount:identifier name:edit.textFields.firstObject.text ?: @"" error:&error]; [self showError:error]; }]];
    [self presentViewController:edit animated:YES completion:nil];
  }]];
  [menu addAction:[UIAlertAction actionWithTitle:@"恢复只读健康检查" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) { NSError *error = nil; [AccountPool.shared resumeKeepAliveForAccount:identifier error:&error]; [self showError:error]; }]];
  [menu addAction:[UIAlertAction actionWithTitle:@"移除本地凭据" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
    UIAlertController *confirm = [UIAlertController alertControllerWithTitle:@"移除这个账号？" message:@"删除本机保存的凭据。用量记录保留，再次使用需要重新登录。" preferredStyle:UIAlertControllerStyleAlert];
    [confirm addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [confirm addAction:[UIAlertAction actionWithTitle:@"移除" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *remove) { NSError *error = nil; [AccountPool.shared removeAccount:identifier error:&error]; [self showError:error]; }]];
    [self presentViewController:confirm animated:YES completion:nil];
  }]];
  [menu addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
  menu.popoverPresentationController.sourceView = [view cellForRowAtIndexPath:index];
  menu.popoverPresentationController.sourceRect = [view cellForRowAtIndexPath:index].bounds;
  [self presentViewController:menu animated:YES completion:nil];
}
@end
