#import "Bridge.h"
#import "ValueSafety.h"
#import "CredentialBroker.h"
#import "AccountPool.h"
#import "UsageStore.h"
#import "DashboardController.h"
#import <AVFoundation/AVFoundation.h>

#pragma mark - 保活

@interface KeepAlive : NSObject
+ (instancetype)shared;
- (void)start;
@end

@implementation KeepAlive {
  AVAudioPlayer *_player;
  NSTimer *_timer;
  BOOL _started;
}

+ (instancetype)shared {
  static KeepAlive *s;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ s = [KeepAlive new]; });
  return s;
}

- (void)start {
  if (_started) return;
  _started = YES;
  [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(onActive)
                                               name:UIApplicationDidBecomeActiveNotification object:nil];
  [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(onBackground)
                                               name:UIApplicationDidEnterBackgroundNotification object:nil];
  [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(onAudioInterruption:)
                                               name:AVAudioSessionInterruptionNotification object:nil];
  [self play];
}

- (void)onAudioInterruption:(NSNotification *)notification {
  NSNumber *type = notification.userInfo[AVAudioSessionInterruptionTypeKey];
  if ([type isKindOfClass:NSNumber.class] && type.unsignedIntegerValue == AVAudioSessionInterruptionTypeBegan) [AccountPool.shared setExistingAudioKeepAliveActive:NO];
  if ([type isKindOfClass:NSNumber.class] && type.unsignedIntegerValue == AVAudioSessionInterruptionTypeEnded) {
    [self restartIfNeeded];
  }
}

- (void)onActive {
  [_timer invalidate]; _timer = nil;
  [self restartIfNeeded];
}

- (void)onBackground {
  [_timer invalidate];
  _timer = [NSTimer scheduledTimerWithTimeInterval:30 repeats:YES block:^(NSTimer *t) {
    [self restartIfNeeded];
  }];
}

- (void)restartIfNeeded {
  if (_player && _player.isPlaying) { [AccountPool.shared setExistingAudioKeepAliveActive:YES]; return; }
  _player = nil;
  [self play];
}

- (void)play {
  const unsigned char header[] = {
    0x52,0x49,0x46,0x46,0xa4,0x3e,0x00,0x00,0x57,0x41,0x56,0x45,0x66,0x6d,0x74,0x20,
    0x10,0x00,0x00,0x00,0x01,0x00,0x01,0x00,0x40,0x1f,0x00,0x00,0x80,0x3e,0x00,0x00,
    0x02,0x00,0x10,0x00,0x64,0x61,0x74,0x61,0x80,0x3e,0x00,0x00
  };
  NSMutableData *data = [NSMutableData dataWithBytes:header length:sizeof(header)];
  [data appendData:[NSMutableData dataWithLength:16000]];
  NSError *error = nil;
  AVAudioSession *session = AVAudioSession.sharedInstance;
  if (![session setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:&error] ||
      ![session setActive:YES error:&error]) {
    [ProxyService.shared note:@"后台音频未能启用" failed:YES];
    [AccountPool.shared setExistingAudioKeepAliveActive:NO];
    return;
  }
  _player = [[AVAudioPlayer alloc] initWithData:data error:&error];
  _player.numberOfLoops = -1;
  _player.volume = 0;
  if (!_player || ![_player prepareToPlay] || ![_player play]) {
    _player = nil;
    [ProxyService.shared note:@"后台静音播放失败" failed:YES];
  }
  [AccountPool.shared setExistingAudioKeepAliveActive:_player.isPlaying];
}

@end

#pragma mark - App

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@end

static SceneDelegate *gScene = nil;

@implementation AppDelegate

- (UISceneConfiguration *)application:(UIApplication *)app
  configurationForConnectingSceneSession:(UISceneSession *)session
                                 options:(UISceneConnectionOptions *)options {
  UISceneConfiguration *c = [UISceneConfiguration configurationWithName:@"Default" sessionRole:session.role];
  c.delegateClass = [SceneDelegate class];
  return c;
}

- (BOOL)application:(UIApplication *)app openURL:(NSURL *)url options:(NSDictionary *)options {
  if (![url.scheme.lowercaseString isEqualToString:@"devin"]) return NO;
  if ([url.host.lowercaseString isEqualToString:@"oauth"]) return YES; // Broker only consumes direct HTTPS responses.
  NSString *path = url.path ?: @"/";
  if (url.host.length && ![url.host isEqualToString:@"open"]) path = [@"/" stringByAppendingString:url.host];
  if (url.query.length) path = [path stringByAppendingFormat:@"?%@", url.query];
  [gScene.root presentWebPath:path];
  return YES;
}

@end

@implementation SceneDelegate

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)opts {
  if (![scene isKindOfClass:[UIWindowScene class]]) return;
  BOOL keepAlive = [NSUserDefaults.standardUserDefaults objectForKey:@"devin.pool.keepalive"] ? [NSUserDefaults.standardUserDefaults boolForKey:@"devin.pool.keepalive"] : YES;
  [AccountPool.shared setKeepAliveAuthorized:keepAlive];
  [KeepAlive.shared start];
  if (keepAlive) [AccountPool.shared startKeepAlive];
  [CredentialBroker.shared startAutomatic];
  if (AuthStore.shared.ready || AccountPool.shared.hasUsableCredential) [ProxyService.shared start];
  RootController *root = [[RootController alloc] init];
  self.root = root;
  gScene = self;
  UIWindow *w = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
  w.rootViewController = [[UINavigationController alloc] initWithRootViewController:root];
  [w makeKeyAndVisible];
  self.window = w;
  for (UIOpenURLContext *context in opts.URLContexts) [self openContext:context];
}

- (void)openContext:(UIOpenURLContext *)context {
  NSURL *url = context.URL;
  if (![url.scheme.lowercaseString isEqualToString:@"devin"]) return;
  if ([url.host.lowercaseString isEqualToString:@"oauth"]) return; // Never forward OAuth code/query to a webpage.
  NSString *path = url.path.length ? url.path : @"/";
  if (url.host.length && ![url.host isEqualToString:@"open"]) path = [@"/" stringByAppendingString:url.host];
  if (url.query.length) path = [path stringByAppendingFormat:@"?%@", url.query];
  dispatch_async(dispatch_get_main_queue(), ^{ [self.root presentWebPath:path]; });
}

- (void)scene:(UIScene *)scene openURLContexts:(NSSet<UIOpenURLContext *> *)contexts {
  for (UIOpenURLContext *context in contexts) [self openContext:context];
}

@end

#pragma mark - 主界面

typedef NS_ENUM(NSInteger, RowKind) {
  RowLogin, RowOrg, RowLearn, RowProbe, RowRaw, RowApiKey, RowDirect, RowAccounts, RowUsage,
  RowLocalKey, RowRequire, RowLAN, RowPort, RowToggle, RowVerify, RowSelfTest, RowReplyTest, RowLog
};

@interface RootController ()
@property (nonatomic, copy) NSString *statusText;
@property (nonatomic, strong) id authObserver;
@property (nonatomic, strong) id directObserver;
@property (nonatomic, assign) BOOL testingReply;
@end

@implementation RootController

- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }

- (void)viewDidLoad {
  [super viewDidLoad];
  self.title = @"Devin2API";
  __weak RootController *weakSelf = self;
  ProxyService.shared.onChange = ^{
    dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf refresh]; });
  };
  self.authObserver = [[NSNotificationCenter defaultCenter] addObserverForName:kDevinAuthChanged object:nil queue:NSOperationQueue.mainQueue
                                                                 usingBlock:^(NSNotification *notification) { [weakSelf refresh]; }];
  self.directObserver = [NSNotificationCenter.defaultCenter addObserverForName:DVCredentialStateChanged object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *notification) { [weakSelf refresh]; }];
  self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"safari"]
                                                                            style:UIBarButtonItemStylePlain
                                                                           target:self action:@selector(openWeb)];
  self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"复制地址"
                                                                           style:UIBarButtonItemStylePlain
                                                                          target:self action:@selector(copyEndpoint)];
  [self refresh];
}

- (void)viewWillAppear:(BOOL)animated { [super viewWillAppear:animated]; [self refresh]; }

- (void)dealloc {
  if (_authObserver) [NSNotificationCenter.defaultCenter removeObserver:_authObserver];
  if (_directObserver) [NSNotificationCenter.defaultCenter removeObserver:_directObserver];
}

- (void)refresh { [self.tableView reloadData]; }

- (NSArray<NSNumber *> *)rowsIn:(NSInteger)section {
  if (section == 0) return @[@(RowAccounts), @(RowUsage), @(RowLogin), @(RowOrg), @(RowDirect), @(RowProbe)];
  if (section == 1) return @[@(RowLocalKey), @(RowRequire), @(RowLAN), @(RowPort), @(RowToggle), @(RowVerify), @(RowSelfTest), @(RowReplyTest)];
  return @[@(RowLog)];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return 3; }

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
  if (section == 2) return (NSInteger)ProxyService.shared.logs.count;
  return (NSInteger)[self rowsIn:section].count;
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)section {
  if (section == 0) return @"仅模型直连 · 不创建 Devin 任务";
  if (section == 1) return @"本地服务";
  return @"请求日志（点任意行复制）";
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)section {
  if (section == 2) {
    ProxyService *s = ProxyService.shared;
    NSString *lane = AuthStore.shared.hasWeb ? @"网页登录态" : (AuthStore.shared.hasKey ? @"API Key" : @"未认证");
    NSString *state = s.running ? [NSString stringWithFormat:@"运行中 · %@ · %@", lane, s.endpoint] : [NSString stringWithFormat:@"已停止 · %@", lane];
    return self.statusText.length ? self.statusText : state;
  }
  return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
  UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
  cell.selectionStyle = UITableViewCellSelectionStyleNone;
  cell.detailTextLabel.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];

  if (ip.section == 2) {
    NSArray *logs = ProxyService.shared.logs;
    NSInteger idx = (NSInteger)logs.count - 1 - ip.row;
    cell.textLabel.font = [UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightRegular];
    cell.textLabel.numberOfLines = 3;
    if (idx >= 0 && idx < (NSInteger)logs.count) {
      ProxyLogLine *l = logs[idx];
      NSDateFormatter *f = [NSDateFormatter new];
      f.dateFormat = @"HH:mm:ss";
      cell.textLabel.text = [NSString stringWithFormat:@"%@  %@", [f stringFromDate:l.time], l.text];
      cell.textLabel.textColor = l.failed ? UIColor.systemRedColor : UIColor.labelColor;
      cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    }
    return cell;
  }

  NSArray *rows = [self rowsIn:ip.section];
  if (ip.row >= (NSInteger)rows.count) return cell;
  RowKind kind = (RowKind)[rows[ip.row] integerValue];
  ProxyService *s = ProxyService.shared;

  switch (kind) {
    case RowAccounts:
      cell.textLabel.text = @"账号轮巡与保活";
      cell.detailTextLabel.text = [NSString stringWithFormat:@"%lu 个账号", (unsigned long)AccountPool.shared.snapshot.count];
      cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator; cell.selectionStyle = UITableViewCellSelectionStyleDefault;
      break;
    case RowUsage: {
      cell.textLabel.text = @"Token 用量统计";
      NSDictionary *usage = UsageStore.shared.snapshot;
      id tokens = usage[@"total"][@"actual"][@"total_tokens"];
      cell.detailTextLabel.text = [tokens isKindOfClass:NSNumber.class] ? [NSString stringWithFormat:@"%@ tokens", tokens] : @"尚无上游统计";
      cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator; cell.selectionStyle = UITableViewCellSelectionStyleDefault;
      break;
    }
    case RowLogin:
      cell.textLabel.text = @"登录 devin.ai";
      if (AuthStore.shared.hasWeb) {
        cell.detailTextLabel.text = [NSString stringWithFormat:@"已捕获 · %@", AuthStore.shared.orgId];
        cell.detailTextLabel.textColor = UIColor.systemGreenColor;
      } else {
        cell.detailTextLabel.text = @"未登录（推荐）";
        cell.detailTextLabel.textColor = UIColor.systemOrangeColor;
      }
      cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
      cell.selectionStyle = UITableViewCellSelectionStyleDefault;
      break;
    case RowOrg: {
      cell.textLabel.text = @"组织";
      NSString *cur = AuthStore.shared.orgId;
      NSString *name = nil;
      for (DevinOrg *o in s.orgs) if ([o.orgId isEqualToString:cur]) name = o.name;
      cell.detailTextLabel.text = name ? [NSString stringWithFormat:@"%@", cur] : (cur.length ? cur : @"未获取");
      cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
      cell.selectionStyle = UITableViewCellSelectionStyleDefault;
      break;
    }
    case RowLearn:
      cell.textLabel.text = @"学习网页请求头";
      cell.detailTextLabel.text = s.learnedHeaders.count ? [NSString stringWithFormat:@"已学 %lu 项", (unsigned long)s.learnedHeaders.count] : @"未学习";
      cell.textLabel.textColor = UIColor.systemBlueColor;
      cell.selectionStyle = UITableViewCellSelectionStyleDefault;
      break;
    case RowProbe:
      cell.textLabel.text = @"检查直连凭据";
      cell.detailTextLabel.text = @"只读检查";
      cell.textLabel.textColor = UIColor.systemBlueColor;
      cell.selectionStyle = UITableViewCellSelectionStyleDefault;
      break;
    case RowRaw:
      cell.textLabel.text = @"查看最近 session 响应";
      cell.detailTextLabel.text = s.lastSessionJSON.length ? @"已缓存" : @"暂无";
      cell.textLabel.textColor = UIColor.systemBlueColor;
      cell.selectionStyle = UITableViewCellSelectionStyleDefault;
      break;
    case RowDirect:
      cell.textLabel.text = @"自动启用直连";
      cell.detailTextLabel.text = CredentialBroker.shared.statusText;
      cell.detailTextLabel.numberOfLines = 2;
      cell.detailTextLabel.textColor = AuthStore.shared.hasDirectCredential ? UIColor.systemGreenColor : UIColor.secondaryLabelColor;
      cell.selectionStyle = UITableViewCellSelectionStyleDefault;
      break;
    case RowApiKey:
      cell.textLabel.text = @"官方 API Key（可选）";
      cell.detailTextLabel.text = AuthStore.shared.hasKey ? @"已设置" : @"未设置";
      cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
      cell.selectionStyle = UITableViewCellSelectionStyleDefault;
      break;
    case RowLocalKey:
      cell.textLabel.text = @"本地 API Key";
      cell.detailTextLabel.text = [[s.localToken substringToIndex:MIN(14, s.localToken.length)] stringByAppendingString:@"…"];
      cell.detailTextLabel.textColor = UIColor.systemBlueColor;
      cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
      cell.selectionStyle = UITableViewCellSelectionStyleDefault;
      break;
    case RowRequire: {
      cell.textLabel.text = @"要求本地 Key";
      UISwitch *sw = [UISwitch new];
      sw.on = s.requireLocalToken;
      [sw addTarget:self action:@selector(toggleRequire:) forControlEvents:UIControlEventValueChanged];
      cell.accessoryView = sw;
      break;
    }
    case RowLAN: {
      cell.textLabel.text = @"局域网访问";
      UISwitch *sw = [UISwitch new];
      sw.on = s.allowLAN;
      [sw addTarget:self action:@selector(toggleLAN:) forControlEvents:UIControlEventValueChanged];
      cell.accessoryView = sw;
      cell.detailTextLabel.text = s.allowLAN ? [ProxyService localIP] : @"仅本机";
      break;
    }
    case RowPort:
      cell.textLabel.text = @"端口";
      cell.detailTextLabel.text = [NSString stringWithFormat:@"%u", s.port];
      cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
      cell.selectionStyle = UITableViewCellSelectionStyleDefault;
      break;
    case RowToggle:
      cell.textLabel.text = s.running ? @"停止服务" : @"启动服务";
      cell.textLabel.textColor = s.running ? UIColor.systemRedColor : UIColor.systemBlueColor;
      cell.selectionStyle = UITableViewCellSelectionStyleDefault;
      break;
    case RowVerify:
      cell.textLabel.text = @"验证上游凭据";
      cell.textLabel.textColor = UIColor.systemBlueColor;
      cell.selectionStyle = UITableViewCellSelectionStyleDefault;
      break;
    case RowSelfTest:
      cell.textLabel.text = @"自检本地端点";
      cell.textLabel.textColor = UIColor.systemBlueColor;
      cell.selectionStyle = UITableViewCellSelectionStyleDefault;
      break;
    case RowReplyTest:
      cell.textLabel.text = self.testingReply ? @"正在等待真实回复…" : @"测试真实回复";
      cell.detailTextLabel.text = @"仅模型直连";
      cell.textLabel.textColor = UIColor.systemBlueColor;
      cell.selectionStyle = UITableViewCellSelectionStyleDefault;
      break;
    default:
      break;
  }
  return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
  [tv deselectRowAtIndexPath:ip animated:YES];
  ProxyService *s = ProxyService.shared;

  if (ip.section == 2) {
    NSMutableArray *lines = [NSMutableArray array];
    NSDateFormatter *f = [NSDateFormatter new];
    f.dateFormat = @"HH:mm:ss";
    for (ProxyLogLine *l in s.logs) [lines addObject:[NSString stringWithFormat:@"%@ %@", [f stringFromDate:l.time], l.text]];
    [UIPasteboard generalPasteboard].string = lines.count ? [lines componentsJoinedByString:@"\n"] : @"(空)";
    self.statusText = @"日志已复制";
    [self refresh];
    return;
  }

  NSArray *rows = [self rowsIn:ip.section];
  if (ip.row >= (NSInteger)rows.count) return;
  RowKind kind = (RowKind)[rows[ip.row] integerValue];

  switch (kind) {
    case RowAccounts:
    case RowUsage: {
      DashboardController *dashboard = [[DashboardController alloc] initWithUsage:kind == RowUsage];
      __weak RootController *weak = self;
      __weak DashboardController *weakDashboard = dashboard;
      dashboard.onAddAccount = ^{
        LoginController *login = [LoginController new]; login.isolatedAccount = YES;
        login.onFinished = ^{ [CredentialBroker.shared startAutomatic]; [weak refresh]; };
        login.modalPresentationStyle = UIModalPresentationFullScreen;
        [weakDashboard presentViewController:login animated:YES completion:nil];
      };
      [self.navigationController pushViewController:dashboard animated:YES];
      break;
    }
    case RowLogin: {
      LoginController *vc = [[LoginController alloc] init];
      vc.onFinished = ^{ [self refresh]; };
      vc.modalPresentationStyle = UIModalPresentationFullScreen;
      [self presentViewController:vc animated:YES completion:nil];
      break;
    }
    case RowOrg: [self pickOrg]; break;
    case RowLearn: [s absorbHeaders]; [self refresh]; break;
    case RowProbe: {
      self.statusText = @"正在只读检查直连凭据…";
      [self refresh];
      [s probeAsync:^(NSString *r) {
        dispatch_async(dispatch_get_main_queue(), ^{ self.statusText = r; [self refresh]; });
      }];
      break;
    }
    case RowRaw: {
      if (!s.lastSessionJSON.length) { self.statusText = @"还没有缓存"; [self refresh]; break; }
      [UIPasteboard generalPasteboard].string = s.lastSessionJSON;
      UIAlertController *a = [UIAlertController alertControllerWithTitle:@"session 响应（已复制）"
                                                                message:[s.lastSessionJSON substringToIndex:MIN(1000, s.lastSessionJSON.length)]
                                                         preferredStyle:UIAlertControllerStyleAlert];
      [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
      [self presentViewController:a animated:YES completion:nil];
      break;
    }
    case RowDirect: [CredentialBroker.shared enableDirect]; break;
    case RowApiKey: [self askApiKey]; break;
    case RowLocalKey: {
      [UIPasteboard generalPasteboard].string = s.localToken;
      self.statusText = @"本地 Key 已复制";
      [self refresh];
      break;
    }
    case RowPort: [self askPort]; break;
    case RowToggle:
      if (s.running) [s stop]; else [s start];
      [self refresh];
      break;
    case RowVerify: {
      self.statusText = @"验证中…";
      [self refresh];
      [s verifyAsync:^(NSString *r) {
        dispatch_async(dispatch_get_main_queue(), ^{ self.statusText = r; [self refresh]; });
      }];
      break;
    }
    case RowSelfTest: [s selfTest]; break;
    case RowReplyTest: {
      if (self.testingReply) break;
      self.testingReply = YES;
      self.statusText = @"正在通过本地接口请求一条真实回复…";
      [self refresh];
      __weak RootController *weakSelf = self;
      [s testReplyAsync:^(NSString *result) {
        dispatch_async(dispatch_get_main_queue(), ^{
          weakSelf.testingReply = NO;
          weakSelf.statusText = result;
          [weakSelf refresh];
        });
      }];
      break;
    }
    default: break;
  }
}

- (void)pickOrg {
  if (!AuthStore.shared.hasWeb) { self.statusText = @"先登录 devin.ai"; [self refresh]; return; }
  self.statusText = @"拉取组织…";
  [self refresh];
  [ProxyService.shared loadOrgsAsync:^(NSArray<DevinOrg *> *list) {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (!list.count) { self.statusText = @"没取到组织列表"; [self refresh]; return; }
      UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"选择组织" message:nil
                                                              preferredStyle:UIAlertControllerStyleActionSheet];
      for (DevinOrg *o in list) {
        [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"%@ · %@", o.name, o.orgId]
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *a) {
          [ProxyService.shared selectOrg:o.orgId];
          [CredentialBroker.shared startAutomatic];
          [self refresh];
        }]];
      }
      [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
      sheet.popoverPresentationController.sourceView = self.view;
      sheet.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
      [self presentViewController:sheet animated:YES completion:nil];
    });
  }];
}

- (void)askApiKey {
  UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Devin API Key"
                                                            message:@"apk_ 开头。留空则只用网页登录态"
                                                     preferredStyle:UIAlertControllerStyleAlert];
  [a addTextFieldWithConfigurationHandler:^(UITextField *f) {
    f.text = AuthStore.shared.apiKey;
    f.placeholder = @"apk_...";
    f.secureTextEntry = YES;
    f.autocapitalizationType = UITextAutocapitalizationTypeNone;
  }];
  [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
  [a addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
    AuthStore.shared.apiKey = a.textFields.firstObject.text ?: @"";
    [self refresh];
  }]];
  [self presentViewController:a animated:YES completion:nil];
}

- (void)askPort {
  UIAlertController *a = [UIAlertController alertControllerWithTitle:@"监听端口" message:@"修改后重启服务"
                                                     preferredStyle:UIAlertControllerStyleAlert];
  [a addTextFieldWithConfigurationHandler:^(UITextField *f) {
    f.text = [NSString stringWithFormat:@"%u", ProxyService.shared.preferredPort];
    f.keyboardType = UIKeyboardTypeNumberPad;
  }];
  [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
  [a addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
    NSInteger v = [a.textFields.firstObject.text integerValue];
    if (v > 1023 && v <= UINT16_MAX) {
      ProxyService.shared.preferredPort = (uint16_t)v;
      [ProxyService.shared stop];
      [ProxyService.shared start];
      [self refresh];
    }
  }]];
  [self presentViewController:a animated:YES completion:nil];
}

- (void)toggleRequire:(UISwitch *)sw { ProxyService.shared.requireLocalToken = sw.on; [self refresh]; }
- (void)toggleLAN:(UISwitch *)sw {
  ProxyService.shared.allowLAN = sw.on;
  [ProxyService.shared stop];
  [ProxyService.shared start];
  [self refresh];
}

- (void)copyEndpoint {
  [UIPasteboard generalPasteboard].string = ProxyService.shared.endpoint;
  self.statusText = [@"已复制 " stringByAppendingString:ProxyService.shared.endpoint];
  [self refresh];
}

- (void)openWeb { [self presentWebPath:@"/"]; }

- (void)presentWebPath:(NSString *)path {
  WebController *vc = [[WebController alloc] initWithPath:path];
  vc.modalPresentationStyle = UIModalPresentationFullScreen;
  [self presentViewController:vc animated:YES completion:nil];
}

@end

#pragma mark - 登录页

@interface LoginController () <WKNavigationDelegate, WKUIDelegate>
@property (nonatomic, strong) WKWebView *web;
@property (nonatomic, strong) UILabel *status;
@property (nonatomic, strong) AuthBridge *bridge;
@property (nonatomic, strong) id authObserver;
@property (nonatomic, assign) BOOL diagnosing;
@end

@implementation LoginController

- (void)viewDidLoad {
  [super viewDidLoad];
  self.view.backgroundColor = UIColor.systemBackgroundColor;

  WKWebViewConfiguration *cfg = [WKWebViewConfiguration new];
  cfg.websiteDataStore = self.isolatedAccount ? WKWebsiteDataStore.nonPersistentDataStore : WKWebsiteDataStore.defaultDataStore;
  WKUserContentController *uc = [WKUserContentController new];
  AuthBridge *bridge = [AuthBridge new];
  self.bridge = bridge;
  [uc addScriptMessageHandler:bridge name:@"devinAuth"];
  [uc addScriptMessageHandler:bridge name:@"devinTrace"];
  [uc addUserScript:[[WKUserScript alloc] initWithSource:[AuthBridge captureScript]
                                            injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                         forMainFrameOnly:NO]];
  [uc addUserScript:[[WKUserScript alloc] initWithSource:[AuthBridge traceScript]
                                            injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                         forMainFrameOnly:NO]];
  cfg.userContentController = uc;

  _web = [[WKWebView alloc] initWithFrame:CGRectZero configuration:cfg];
  _web.navigationDelegate = self;
  [self.view addSubview:_web];
  _web.translatesAutoresizingMaskIntoConstraints = NO;
  [NSLayoutConstraint activateConstraints:@[
    [_web.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
    [_web.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    [_web.topAnchor constraintEqualToAnchor:self.view.topAnchor],
    [_web.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
  ]];

  UIVisualEffectView *bar = [[UIVisualEffectView alloc] initWithEffect:DVGlassEffect()];
  bar.layer.cornerRadius = 26;
  bar.layer.cornerCurve = kCACornerCurveContinuous;
  bar.clipsToBounds = YES;
  bar.translatesAutoresizingMaskIntoConstraints = NO;
  [self.view addSubview:bar];

  _status = [UILabel new];
  _status.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
  _status.textColor = UIColor.secondaryLabelColor;
  _status.numberOfLines = 2;
  _status.text = @"登录后会自动取得凭据；未就绪时可点诊断";
  _status.translatesAutoresizingMaskIntoConstraints = NO;
  [bar.contentView addSubview:_status];

  UIButton *done = [UIButton buttonWithType:UIButtonTypeSystem];
  [done setTitle:@"完成" forState:UIControlStateNormal];
  done.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
  [done addTarget:self action:@selector(finish) forControlEvents:UIControlEventTouchUpInside];
  done.translatesAutoresizingMaskIntoConstraints = NO;
  [bar.contentView addSubview:done];

  UIButton *diag = [UIButton buttonWithType:UIButtonTypeSystem];
  [diag setTitle:@"诊断" forState:UIControlStateNormal];
  diag.titleLabel.font = [UIFont systemFontOfSize:14];
  [diag addTarget:self action:@selector(runDiag) forControlEvents:UIControlEventTouchUpInside];
  diag.translatesAutoresizingMaskIntoConstraints = NO;
  [bar.contentView addSubview:diag];

  [NSLayoutConstraint activateConstraints:@[
    [bar.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:12],
    [bar.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-12],
    [bar.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-8],
    [bar.heightAnchor constraintEqualToConstant:64],
    [_status.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor constant:16],
    [_status.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
    [_status.trailingAnchor constraintEqualToAnchor:diag.leadingAnchor constant:-8],
    [diag.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
    [done.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor constant:-16],
    [done.centerYAnchor constraintEqualToAnchor:bar.centerYAnchor],
    [done.leadingAnchor constraintEqualToAnchor:diag.trailingAnchor constant:8],
  ]];

  __weak LoginController *weakSelf = self;
  self.authObserver = [NSNotificationCenter.defaultCenter addObserverForName:kDevinAuthChanged object:nil queue:NSOperationQueue.mainQueue
                                                                 usingBlock:^(NSNotification *notification) { [weakSelf authChanged]; }];
  self.web.UIDelegate = self;
  [_web loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:@"https://app.devin.ai/"]]];
}

- (void)dealloc {
  if (_authObserver) [NSNotificationCenter.defaultCenter removeObserver:_authObserver];
  [_web.configuration.userContentController removeScriptMessageHandlerForName:@"devinAuth"];
  [_web.configuration.userContentController removeScriptMessageHandlerForName:@"devinTrace"];
}

- (WKWebView *)webView:(WKWebView *)webView createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
  forNavigationAction:(WKNavigationAction *)action windowFeatures:(WKWindowFeatures *)features {
  if (action.request.URL) [webView loadRequest:action.request];
  return nil;
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
  self.status.text = @"网页进程已结束，正在重新加载…";
  [webView reload];
}

- (void)authChanged {
  if (AuthStore.shared.hasWeb) {
    NSString *org = AuthStore.shared.orgId;
    _status.text = org.length ? [NSString stringWithFormat:@"已取得凭据 · %@", org] : @"已取得凭据，调用时自动识别组织";
    _status.textColor = UIColor.systemGreenColor;
  }
}

- (void)finish {
  [self dismissViewControllerAnimated:YES completion:^{ if (self.onFinished) self.onFinished(); }];
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)nav { [self authChanged]; }

- (void)runDiag {
  if (self.diagnosing || self.presentedViewController) return;
  NSString *script = DVResourceScript(@"diagnostics");
  if (!script.length) {
    self.status.text = @"诊断脚本缺失，请重新安装完整包";
    return;
  }
  self.diagnosing = YES;
  self.status.text = @"诊断中…";
  __weak LoginController *weakSelf = self;
  [self.web callAsyncJavaScript:script arguments:@{} inFrame:nil inContentWorld:WKContentWorld.pageWorld
             completionHandler:^(id result, NSError *error) {
    LoginController *controller = weakSelf;
    if (!controller) return;
    controller.diagnosing = NO;
    if (!controller.view.window) return;
    if (error || ![result isKindOfClass:NSDictionary.class]) {
      controller.status.text = error ? @"页面诊断失败，请等页面加载后重试" : @"页面返回格式异常";
      [ProxyService.shared note:@"页面诊断未返回有效对象" failed:YES];
      return;
    }
    NSDictionary *data = DVDictionary(result);
    NSString *token = [DVString(data[@"token"]) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *org = [DVString(data[@"org"]) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([token.lowercaseString hasPrefix:@"bearer "]) token = [token substringFromIndex:7];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:[@"URL: " stringByAppendingString:DVString(data[@"url"])]];
    [lines addObject:token.length ? [NSString stringWithFormat:@"token: 已取得（%lu 字符）", (unsigned long)token.length] : @"token: 暂未取得"];
    [lines addObject:[@"org: " stringByAppendingString:org.length ? org : @"暂未取得"]];
    NSArray *requests = DVArray(data[@"reqs"]);
    [lines addObject:[NSString stringWithFormat:@"最近 API 请求 %lu 条", (unsigned long)requests.count]];
    for (id value in [requests subarrayWithRange:NSMakeRange(0, MIN(12, requests.count))]) {
      NSString *path = DVString(value);
      if (path.length) [lines addObject:[@"  " stringByAppendingString:path]];
    }
    [lines addObject:@"localStorage 键:"];
    id storage = data[@"ls"];
    NSArray *keys = [storage isKindOfClass:NSDictionary.class] ? [storage allKeys] : DVArray(storage);
    NSMutableArray<NSString *> *safeKeys = [NSMutableArray array];
    for (id key in keys) if ([key isKindOfClass:NSString.class]) [safeKeys addObject:key];
    [safeKeys sortUsingSelector:@selector(compare:)];
    for (NSString *key in [safeKeys subarrayWithRange:NSMakeRange(0, MIN(12, safeKeys.count))]) {
      [lines addObject:[@"  " stringByAppendingString:key]];
    }
    for (id issue in DVArray(data[@"issues"])) {
      NSString *message = DVString(issue);
      if (message.length) [lines addObject:message];
    }
    if (token.length) {
      BOOL firstLogin = !AuthStore.shared.hasWeb;
      if (org.length) AuthStore.shared.orgId = org;
      AuthStore.shared.webToken = token;
      if (firstLogin && !ProxyService.shared.running) [ProxyService.shared start];
      [controller authChanged];
    } else {
      controller.status.text = @"诊断完成，登录凭据尚未就绪";
    }
    NSString *text = [lines componentsJoinedByString:@"\n"];
    [UIPasteboard generalPasteboard].string = text;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"诊断结果（已复制）"
                                                                message:text preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    if (!controller.presentedViewController) [controller presentViewController:alert animated:YES completion:nil];
  }];
}

@end

#pragma mark - Web 挂载

@interface WebController () <WKNavigationDelegate, WKUIDelegate>
@property (nonatomic, strong) WKWebView *web;
@property (nonatomic, copy) NSString *startPath;
@property (nonatomic, strong) UILabel *pill;
@property (nonatomic, strong) UIProgressView *progress;
@property (nonatomic, strong) UIButton *back;
@property (nonatomic, strong) UIButton *forward;
@property (nonatomic, strong) AuthBridge *bridge;
@end

@implementation WebController

- (instancetype)initWithPath:(NSString *)path {
  if ((self = [super init])) { _startPath = [path copy]; }
  return self;
}

- (void)viewDidLoad {
  [super viewDidLoad];
  self.view.backgroundColor = UIColor.systemBackgroundColor;
  WKWebViewConfiguration *cfg = [WKWebViewConfiguration new];
  cfg.websiteDataStore = WKWebsiteDataStore.defaultDataStore;
  cfg.allowsInlineMediaPlayback = YES;
  WKUserContentController *content = [WKUserContentController new];
  self.bridge = [AuthBridge new];
  [content addScriptMessageHandler:self.bridge name:@"devinAuth"];
  [content addScriptMessageHandler:self.bridge name:@"devinTrace"];
  [content addUserScript:[[WKUserScript alloc] initWithSource:AuthBridge.captureScript injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:NO]];
  [content addUserScript:[[WKUserScript alloc] initWithSource:AuthBridge.traceScript injectionTime:WKUserScriptInjectionTimeAtDocumentStart forMainFrameOnly:NO]];
  cfg.userContentController = content;
  _web = [[WKWebView alloc] initWithFrame:CGRectZero configuration:cfg];
  _web.navigationDelegate = self;
  _web.UIDelegate = self;
  _web.allowsBackForwardNavigationGestures = YES;
  [self.view addSubview:_web];
  _web.translatesAutoresizingMaskIntoConstraints = NO;
  [NSLayoutConstraint activateConstraints:@[
    [_web.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
    [_web.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
    [_web.topAnchor constraintEqualToAnchor:self.view.topAnchor],
    [_web.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
  ]];

  UIVisualEffectView *bar = [[UIVisualEffectView alloc] initWithEffect:DVGlassEffect()];
  bar.layer.cornerRadius = 26;
  bar.layer.cornerCurve = kCACornerCurveContinuous;
  bar.clipsToBounds = YES;
  bar.translatesAutoresizingMaskIntoConstraints = NO;
  [self.view addSubview:bar];

  _progress = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleBar];
  _progress.progressTintColor = UIColor.systemBlueColor;
  _progress.translatesAutoresizingMaskIntoConstraints = NO;
  [self.view addSubview:_progress];

  _back = [self iconButton:@"chevron.left" action:@selector(goBack)];
  _forward = [self iconButton:@"chevron.right" action:@selector(goForward)];
  UIButton *reload = [self iconButton:@"arrow.clockwise" action:@selector(doReload)];
  UIButton *close = [self iconButton:@"xmark" action:@selector(doClose)];

  _pill = [UILabel new];
  _pill.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
  _pill.textColor = UIColor.secondaryLabelColor;
  _pill.textAlignment = NSTextAlignmentCenter;
  _pill.lineBreakMode = NSLineBreakByTruncatingMiddle;
  _pill.text = @"devin.ai";

  UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[_back, _forward, _pill, reload, close]];
  row.spacing = 2;
  row.alignment = UIStackViewAlignmentCenter;
  row.translatesAutoresizingMaskIntoConstraints = NO;
  [bar.contentView addSubview:row];

  [NSLayoutConstraint activateConstraints:@[
    [row.leadingAnchor constraintEqualToAnchor:bar.contentView.leadingAnchor constant:12],
    [row.trailingAnchor constraintEqualToAnchor:bar.contentView.trailingAnchor constant:-12],
    [row.centerYAnchor constraintEqualToAnchor:bar.contentView.centerYAnchor constant:1],
    [bar.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:12],
    [bar.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-12],
    [bar.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-8],
    [bar.heightAnchor constraintEqualToConstant:56],
    [_progress.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor],
    [_progress.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor],
    [_progress.topAnchor constraintEqualToAnchor:bar.topAnchor],
    [_progress.heightAnchor constraintEqualToConstant:2],
  ]];

  [_web addObserver:self forKeyPath:@"estimatedProgress" options:NSKeyValueObservingOptionNew context:NULL];
  [_web addObserver:self forKeyPath:@"canGoBack" options:NSKeyValueObservingOptionNew context:NULL];
  [_web addObserver:self forKeyPath:@"canGoForward" options:NSKeyValueObservingOptionNew context:NULL];
  [_web addObserver:self forKeyPath:@"URL" options:NSKeyValueObservingOptionNew context:NULL];
  _back.enabled = NO;
  _forward.enabled = NO;
  [self load:_startPath];
}

- (UIButton *)iconButton:(NSString *)name action:(SEL)action {
  UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
  UIImage *img = [UIImage systemImageNamed:name withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightSemibold]];
  [b setImage:img forState:UIControlStateNormal];
  b.tintColor = UIColor.labelColor;
  [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
  [b.widthAnchor constraintEqualToConstant:42].active = YES;
  [b.heightAnchor constraintEqualToConstant:42].active = YES;
  return b;
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
  if ([keyPath isEqualToString:@"estimatedProgress"]) {
    float p = _web.estimatedProgress;
    [_progress setProgress:p animated:YES];
    _progress.hidden = p >= 1;
  } else if ([keyPath isEqualToString:@"canGoBack"]) {
    _back.enabled = _web.canGoBack;
  } else if ([keyPath isEqualToString:@"canGoForward"]) {
    _forward.enabled = _web.canGoForward;
  } else if ([keyPath isEqualToString:@"URL"]) {
    NSURL *u = _web.URL;
    if (u) _pill.text = [u.host isEqualToString:@"app.devin.ai"] ? u.path : [NSString stringWithFormat:@"%@%@", u.host ?: @"", u.path ?: @""];
  }
}

- (void)dealloc {
  [_web.configuration.userContentController removeScriptMessageHandlerForName:@"devinAuth"];
  [_web.configuration.userContentController removeScriptMessageHandlerForName:@"devinTrace"];
  @try {
    [_web removeObserver:self forKeyPath:@"estimatedProgress"];
    [_web removeObserver:self forKeyPath:@"canGoBack"];
    [_web removeObserver:self forKeyPath:@"canGoForward"];
    [_web removeObserver:self forKeyPath:@"URL"];
  } @catch (NSException *e) {}
}

- (void)load:(NSString *)path {
  NSString *p = path.length ? path : @"/";
  if (![p hasPrefix:@"/"] && ![p hasPrefix:@"http"]) p = [@"/" stringByAppendingString:p];
  NSString *full = [p hasPrefix:@"http"] ? p : [@"https://app.devin.ai" stringByAppendingString:p];
  NSURL *url = [NSURL URLWithString:full];
  if (!url || ![@[@"https", @"http"] containsObject:url.scheme.lowercaseString]) return;
  [_web loadRequest:[NSURLRequest requestWithURL:url]];
}

- (void)goBack { [_web goBack]; }
- (void)goForward { [_web goForward]; }
- (void)doReload { [_web reload]; }
- (void)doClose { [self dismissViewControllerAnimated:YES completion:nil]; }

- (WKWebView *)webView:(WKWebView *)wv createWebViewWithConfiguration:(WKWebViewConfiguration *)cfg
         forNavigationAction:(WKNavigationAction *)action windowFeatures:(WKWindowFeatures *)features {
  NSURL *u = action.request.URL;
  NSString *host = u.host.lowercaseString;
  if ([host isEqualToString:@"devin.ai"] || [host hasSuffix:@".devin.ai"]) [_web loadRequest:action.request];
  else if (u) [UIApplication.sharedApplication openURL:u options:@{} completionHandler:nil];
  return nil;
}

- (void)webView:(WKWebView *)wv decidePolicyForNavigationAction:(WKNavigationAction *)action
decisionHandler:(void (^)(WKNavigationActionPolicy))handler {
  NSURL *u = action.request.URL;
  if (!u) { handler(WKNavigationActionPolicyCancel); return; }
  NSString *s = u.scheme.lowercaseString ?: @"";
  if ([@[@"about", @"blob", @"data", @"https", @"http"] containsObject:s]) { handler(WKNavigationActionPolicyAllow); return; }
  [UIApplication.sharedApplication openURL:u options:@{} completionHandler:nil];
  handler(WKNavigationActionPolicyCancel);
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
  [webView reload];
}

@end

#pragma mark - 注入脚本与消息桥

@implementation AuthBridge

- (void)userContentController:(WKUserContentController *)uc didReceiveScriptMessage:(WKScriptMessage *)m {
  WKSecurityOrigin *origin = m.frameInfo.securityOrigin;
  NSString *host = origin.host.lowercaseString;
  if (![origin.protocol isEqualToString:@"https"] ||
      !([host isEqualToString:@"app.devin.ai"] || [host isEqualToString:@"devin.ai"])) return;
  if (![m.body isKindOfClass:NSDictionary.class]) return;
  if ([m.name isEqualToString:@"devinTrace"]) {
    [ProxyService.shared recordTrace:m.body];
    return;
  }
  if (![m.name isEqualToString:@"devinAuth"]) return;
  NSDictionary *data = DVDictionary(m.body);
  NSString *token = [DVString(data[@"token"]) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  NSString *org = [DVString(data[@"org"]) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  if ([token.lowercaseString hasPrefix:@"bearer "]) token = [token substringFromIndex:7];
  if (!token.length) return;
  if (![token isEqualToString:AuthStore.shared.webToken] || (org.length && ![org isEqualToString:AuthStore.shared.orgId])) {
    BOOL firstLogin = !AuthStore.shared.hasWeb;
    if (org.length) AuthStore.shared.orgId = org;
    AuthStore.shared.webToken = token;
    if (firstLogin && !ProxyService.shared.running) [ProxyService.shared start];
  }
}

+ (NSString *)captureScript { return DVResourceScript(@"auth-capture"); }

+ (NSString *)traceScript { return DVResourceScript(@"auth-trace"); }

@end

#pragma mark - main

int main(int argc, char *argv[]) {
  @autoreleasepool {
    return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
  }
}
