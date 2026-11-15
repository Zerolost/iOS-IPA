#import "Bridge.h"
#import "ToolBridge.h"
#import "ModelCatalog.h"
#import "CredentialBroker.h"
#import "DirectClient.h"
#import "AccountPool.h"
#import "UsageStore.h"
#import <ifaddrs.h>
#import <net/if.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <netdb.h>
#import <string.h>
#import <stdlib.h>
#import <unistd.h>

static NSString *SVString(id v) { return [v isKindOfClass:NSString.class] ? v : @""; }
static NSDictionary *SVDict(id v) { return [v isKindOfClass:NSDictionary.class] ? v : @{}; }
static NSArray *SVArray(id v) { return [v isKindOfClass:NSArray.class] ? v : @[]; }
static NSNumber *SVNumber(id v) { return [v isKindOfClass:NSNumber.class] ? v : @0; }
// Diagnostics are local enums, never upstream messages or credential data.
static NSDictionary *SVDiagnosticCatalog(void) {
  static NSDictionary *catalog; static dispatch_once_t once;
  dispatch_once(&once, ^{
    catalog = @{
      @"direct_worker_required": @[@"direct", @"prepare", @"Direct 必须在服务工作线程执行"],
      @"direct_credential_missing": @[@"direct", @"credential", @"直连凭据不可用，请登录并启用直连；不会创建网页会话"],
      @"direct_not_started": @[@"direct", @"prepare", @"Direct 请求未启动"],
      @"direct_timeout": @[@"direct", @"transport", @"Direct 超时，投递状态不确定"],
      @"direct_cancelled": @[@"direct", @"transport", @"Direct 请求取消，投递状态不确定"],
      @"direct_transport_failed": @[@"direct", @"transport", @"Direct 传输失败"],
      @"direct_http_error": @[@"direct", @"http", @"Direct 上游 HTTP 拒绝或失败"],
      @"direct_redirect_refused": @[@"direct", @"http", @"Direct 拒绝上游重定向"],
      @"direct_connect_error": @[@"direct", @"connect", @"Direct 上游 Connect 错误"],
      @"direct_frame_invalid": @[@"direct", @"decode", @"Direct 帧标志、压缩或帧长度不受支持"],
      @"direct_stream_truncated": @[@"direct", @"decode", @"Direct 流截断或缺少结束帧"],
      @"direct_end_invalid": @[@"direct", @"decode", @"Direct 结束帧无效"],
      @"direct_protobuf_invalid": @[@"direct", @"decode", @"Direct protobuf 响应无效"],
      @"direct_utf8_invalid": @[@"direct", @"decode", @"Direct 响应编码无效"],
      @"direct_response_limit": @[@"direct", @"decode", @"Direct 响应超过本地限制"],
      @"direct_response_invalid": @[@"direct", @"response", @"Direct 未返回受支持的助手文本"],
      @"direct_failed": @[@"direct", @"response", @"Direct 失败，投递状态不确定"],
      @"acp_credential_missing": @[@"acp", @"credential", @"ACP 需要网页登录态"],
      @"acp_identity_rejected": @[@"acp", @"identity", @"ACP 身份验证被拒绝"],
      @"acp_identity_conflict": @[@"acp", @"identity", @"ACP 身份验证冲突"],
      @"acp_identity_failed": @[@"acp", @"identity", @"ACP 无法验证稳定账号身份"],
      @"acp_namespace_failed": @[@"acp", @"identity", @"ACP 无法建立稳定账号命名空间"],
      @"acp_lease_conflict": @[@"acp", @"conversation", @"ACP 会话绑定冲突"],
      @"acp_prefix_conflict": @[@"acp", @"conversation", @"ACP 会话历史前缀不匹配"],
      @"acp_reply_failed": @[@"acp", @"reply", @"ACP 会话回复失败，禁止自动重发"],
      @"acp_reply_timeout": @[@"acp", @"reply", @"ACP 会话回复超时，禁止自动重发"],
      @"local_auth_failed": @[@"local", @"authorization", @"本地 API Key 验证失败"],
      @"local_transport_failed": @[@"local", @"transport", @"本地测试连接失败或超时"],
      @"local_response_invalid": @[@"local", @"response", @"本地服务未返回可识别的诊断或有效助手回复"]
    };
  });
  return catalog;
}
static NSInteger SVHTTPCode(id value) {
  NSInteger code = [SVNumber(value) integerValue];
  return code >= 100 && code <= 599 ? code : 0;
}
static NSInteger SVTransportCode(id value) {
  NSInteger code = [SVNumber(value) integerValue];
  switch (code) {
    case NSURLErrorUnknown: case NSURLErrorCancelled: case NSURLErrorBadURL:
    case NSURLErrorTimedOut: case NSURLErrorUnsupportedURL: case NSURLErrorCannotFindHost:
    case NSURLErrorCannotConnectToHost: case NSURLErrorNetworkConnectionLost:
    case NSURLErrorDNSLookupFailed: case NSURLErrorHTTPTooManyRedirects:
    case NSURLErrorResourceUnavailable: case NSURLErrorNotConnectedToInternet:
    case NSURLErrorBadServerResponse: case NSURLErrorUserCancelledAuthentication:
    case NSURLErrorUserAuthenticationRequired: case NSURLErrorZeroByteResource:
    case NSURLErrorCannotDecodeRawData: case NSURLErrorCannotDecodeContentData:
    case NSURLErrorCannotParseResponse: case NSURLErrorSecureConnectionFailed:
    case NSURLErrorServerCertificateHasBadDate: case NSURLErrorServerCertificateUntrusted:
    case NSURLErrorServerCertificateHasUnknownRoot: case NSURLErrorServerCertificateNotYetValid:
    case NSURLErrorClientCertificateRejected: case NSURLErrorClientCertificateRequired:
    case NSURLErrorAppTransportSecurityRequiresSecureConnection: return code;
    default: return 0;
  }
}
static NSString *SVConnectCode(id value) {
  NSString *code = SVString(value);
  if (!code.length || [code isEqual:@"none"]) return @"none";
  return [@[@"canceled", @"unknown", @"invalid_argument", @"deadline_exceeded", @"not_found", @"already_exists", @"permission_denied", @"resource_exhausted", @"failed_precondition", @"aborted", @"out_of_range", @"unimplemented", @"internal", @"unavailable", @"data_loss", @"unauthenticated"] containsObject:code] ? code : @"unknown";
}
static NSDictionary *SVDiagnostic(NSString *code, NSInteger http, NSInteger transport, NSString *connect) {
  NSArray *entry = SVDiagnosticCatalog()[code];
  if (!entry) { code = @"local_response_invalid"; entry = SVDiagnosticCatalog()[code]; }
  return @{@"lane": entry[0], @"stage": entry[1], @"code": code, @"message": entry[2],
           @"upstream_http": @(SVHTTPCode(@(http))), @"transport_code": @(SVTransportCode(@(transport))),
           @"connect_code": SVConnectCode(connect)};
}
static NSString *SVDiagnosticSummary(NSDictionary *raw) {
  // Reconstruct all displayed text from local enums, even for a loopback response.
  NSString *code = SVString(raw[@"code"]);
  NSArray *entry = SVDiagnosticCatalog()[code];
  if (!entry || ![entry[0] isEqual:raw[@"lane"]] || ![entry[1] isEqual:raw[@"stage"]]) code = @"local_response_invalid";
  NSDictionary *d = SVDiagnostic(code, SVHTTPCode(raw[@"upstream_http"]), SVTransportCode(raw[@"transport_code"]), SVConnectCode(raw[@"connect_code"]));
  return [NSString stringWithFormat:@"lane=%@ stage=%@ code=%@ · upstream_http=%@ transport_code=%@ connect_code=%@ · %@", d[@"lane"], d[@"stage"], d[@"code"], d[@"upstream_http"], d[@"transport_code"], d[@"connect_code"], d[@"message"]];
}
static HttpResponse *SVError(id detail, NSInteger status) {
  NSDictionary *diagnostic = [detail isKindOfClass:NSDictionary.class] ? detail : nil;
  NSMutableDictionary *error = [@{@"message": SVString(detail), @"type": status == 400 ? @"invalid_request_error" : (status == 504 ? @"upstream_timeout" : @"upstream_error")} mutableCopy];
  if (diagnostic) [error addEntriesFromDictionary:SVDiagnostic(SVString(diagnostic[@"code"]), SVHTTPCode(diagnostic[@"upstream_http"]), SVTransportCode(diagnostic[@"transport_code"]), SVConnectCode(diagnostic[@"connect_code"]))];
  return [HttpResponse json:@{@"error": error} status:status];
}
static NSString *SVSafeModel(DevinModelSpec *model) {
  for (DevinModelSpec *known in [DevinModelCatalog allModels])
    if ([model.modelID isEqual:known.modelID]) return known.modelID;
  return @"unknown";
}
static NSString *SVDirectFailureCode(NSError *error) {
  if (![error.domain isEqual:DirectClientErrorDomain]) return @"direct_failed";
  if (SVString(error.userInfo[@"connect_code"]).length) return @"direct_connect_error";
  // DirectClient uses fixed local messages. Match exact known values; never echo them.
  NSDictionary *known = @{
    @"Redirect refused": @"direct_redirect_refused",
    @"Direct request timed out": @"direct_timeout", @"Direct request cancelled": @"direct_cancelled",
    @"Direct transport failed": @"direct_transport_failed",
    @"Unsupported flags/compression or oversized Connect frame": @"direct_frame_invalid",
    @"Truncated Connect stream or missing end-of-stream": @"direct_stream_truncated",
    @"Invalid Connect end-of-stream JSON": @"direct_end_invalid", @"Bytes after Connect end-of-stream": @"direct_end_invalid",
    @"Malformed response protobuf": @"direct_protobuf_invalid", @"Invalid UTF-8 output": @"direct_utf8_invalid",
    @"Too many tool fragments": @"direct_response_limit", @"Response exceeds 64 MiB": @"direct_response_limit",
    @"Expected HTTP response": @"direct_response_invalid",
    @"Invalid tool fragment or tool limit exceeded": @"direct_response_invalid",
    @"Incomplete, invalid or disallowed tool output": @"direct_response_invalid",
    @"Invalid text/tool history, call-result association, tool schema or tool choice": @"direct_not_started",
    @"Expected CLI session JWT": @"direct_credential_missing"
  };
  NSString *code = known[SVString(error.userInfo[NSLocalizedDescriptionKey])];
  if (code) return code;
  if (SVTransportCode(@(error.code))) return @"direct_transport_failed";
  NSInteger http = SVHTTPCode(error.userInfo[@"http_status"]);
  return http && http != 200 ? @"direct_http_error" : @"direct_failed";
}
@implementation ProxyLogLine
@end

@interface ProxyService ()
@property (nonatomic, strong) HttpServer *server;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, assign) uint16_t port;
@property (nonatomic, strong) NSMutableArray<ProxyLogLine *> *logLines;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *traces;
@property (nonatomic, strong) NSArray<DevinOrg *> *orgs;
@property (nonatomic) BOOL replyTestInFlight;
@end

@implementation ProxyService

+ (instancetype)shared {
  static ProxyService *s;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ s = [ProxyService new]; });
  return s;
}

- (instancetype)init {
  if ((self = [super init])) {
    _logLines = [NSMutableArray array];
    _traces = [NSMutableArray array];
    _learnedHeaders = @{};
    _orgs = @[];
    _port = 8788;
    _lastSessionJSON = @"";
  }
  return self;
}

#pragma mark 配置

- (NSString *)localToken {
  NSString *t = [[NSUserDefaults standardUserDefaults] stringForKey:@"devin.localToken"];
  if (t.length) return t;
  t = [@"sk-devin-" stringByAppendingString:[ProxyService randomToken]];
  [[NSUserDefaults standardUserDefaults] setObject:t forKey:@"devin.localToken"];
  return t;
}
- (void)setLocalToken:(NSString *)v { [[NSUserDefaults standardUserDefaults] setObject:v forKey:@"devin.localToken"]; }

+ (NSString *)randomToken {
  NSString *chars = @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
  NSMutableString *s = [NSMutableString string];
  for (int i = 0; i < 32; i++) [s appendFormat:@"%C", [chars characterAtIndex:arc4random_uniform((uint32_t)chars.length)]];
  return s;
}

- (void)regenerateToken {
  self.localToken = [@"sk-devin-" stringByAppendingString:[ProxyService randomToken]];
  [self notify];
}

- (BOOL)requireLocalToken {
  NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
  if ([d objectForKey:@"devin.requireLocalToken"] == nil) return YES;
  return [d boolForKey:@"devin.requireLocalToken"];
}
- (void)setRequireLocalToken:(BOOL)v { [[NSUserDefaults standardUserDefaults] setBool:v forKey:@"devin.requireLocalToken"]; [self notify]; }

- (BOOL)allowLAN { return [[NSUserDefaults standardUserDefaults] boolForKey:@"devin.allowLAN"]; }
- (void)setAllowLAN:(BOOL)v { [[NSUserDefaults standardUserDefaults] setBool:v forKey:@"devin.allowLAN"]; [self notify]; }

- (NSTimeInterval)timeout {
  double v = [[NSUserDefaults standardUserDefaults] doubleForKey:@"devin.timeout"];
  return v > 0 ? v : 900;
}
- (void)setTimeout:(NSTimeInterval)v { [[NSUserDefaults standardUserDefaults] setDouble:v forKey:@"devin.timeout"]; }

- (uint16_t)preferredPort {
  NSInteger v = [[NSUserDefaults standardUserDefaults] integerForKey:@"devin.port"];
  return v > 0 ? (uint16_t)v : 8788;
}
- (void)setPreferredPort:(uint16_t)v { [[NSUserDefaults standardUserDefaults] setInteger:v forKey:@"devin.port"]; }

- (NSString *)endpoint {
  return self.allowLAN
    ? [NSString stringWithFormat:@"http://%@:%u/v1", [ProxyService localIP], self.port]
    : [NSString stringWithFormat:@"http://127.0.0.1:%u/v1", self.port];
}

+ (NSString *)localIP {
  NSString *addr = @"127.0.0.1";
  struct ifaddrs *ifa = NULL;
  if (getifaddrs(&ifa) != 0 || !ifa) return addr;
  for (struct ifaddrs *p = ifa; p; p = p->ifa_next) {
    if (!p->ifa_addr || p->ifa_addr->sa_family != AF_INET) continue;
    if (strcmp(p->ifa_name, "en0") != 0) continue;
    char host[NI_MAXHOST];
    if (getnameinfo(p->ifa_addr, sizeof(struct sockaddr_in), host, sizeof(host), NULL, 0, NI_NUMERICHOST) == 0) {
      addr = [NSString stringWithUTF8String:host];
    }
  }
  freeifaddrs(ifa);
  return addr;
}

- (void)notify { if (self.onChange) self.onChange(); }

- (void)note:(NSString *)text failed:(BOOL)failed {
  ProxyLogLine *l = [ProxyLogLine new];
  l.time = [NSDate date];
  l.text = text ?: @"";
  l.failed = failed;
  @synchronized (self.logLines) {
    [self.logLines addObject:l];
    if (self.logLines.count > 200) [self.logLines removeObjectsInRange:NSMakeRange(0, self.logLines.count - 200)];
  }
  dispatch_async(dispatch_get_main_queue(), ^{ [self notify]; });
}

- (NSArray<ProxyLogLine *> *)logs {
  @synchronized (self.logLines) { return [self.logLines copy]; }
}

#pragma mark 生命周期

- (void)start {
  if (self.running) return;
  [self bind:self.preferredPort];
}

- (void)bind:(uint16_t)tryPort {
  __weak ProxyService *weakSelf = self;
  HttpServer *s = [[HttpServer alloc] initWithHandler:^HttpResponse *(HttpRequest *req) {
    return [weakSelf route:req];
  }];
  s.onState = ^(BOOL ok) {
    ProxyService *sself = weakSelf;
    if (!sself) return;
    if (ok) {
      sself.port = tryPort;
      sself.running = YES;
      [sself note:[NSString stringWithFormat:@"监听 %@", sself.endpoint] failed:NO];
    } else {
      [sself note:@"启动失败：端口不可用" failed:YES];
    }
    dispatch_async(dispatch_get_main_queue(), ^{ [sself notify]; });
  };
  NSError *err = nil;
  if ([s startOnPort:tryPort loopbackOnly:!self.allowLAN error:&err]) {
    self.server = s;
    self.running = YES;
    self.port = tryPort;
    // onState owns the listening log; retain both existing state updates.
  } else if (tryPort == self.preferredPort) {
    [self note:[NSString stringWithFormat:@"端口 %u 占用，换端口", tryPort] failed:YES];
    [self bind:(uint16_t)(18800 + arc4random_uniform(90))];
  } else {
    self.running = NO;
    [self note:[NSString stringWithFormat:@"启动失败：%@", err.localizedDescription] failed:YES];
  }
}

- (void)stop {
  [self.server stop];
  self.server = nil;
  self.running = NO;
  [self note:@"已停止" failed:NO];
}

#pragma mark 路由

- (HttpResponse *)route:(HttpRequest *)req {
  if ([req.method isEqualToString:@"OPTIONS"]) return [HttpResponse json:@{} status:204];

  NSString *path = SVString(req.path);
  if (path.length > 1 && [path hasSuffix:@"/"]) path = [path substringToIndex:path.length - 1];
  BOOL isModels = [path isEqualToString:@"/v1/models"] || [path isEqualToString:@"/models"];
  if (!isModels) [self note:[NSString stringWithFormat:@"%@ %@", req.method, path] failed:NO];

  if ([path isEqualToString:@"/health"]) {
    DevinClient *c = [DevinClient current];
    return [HttpResponse json:@{@"ok": @(c != nil), @"service": @"devin2api",
                                @"lane": @"direct", @"direct_ready": @(AccountPool.shared.hasUsableCredential), @"agent_sessions": @NO, @"version": @"3.0", @"build": @"12"} status:200];
  }

  BOOL isManagement = [@[@"/usage", @"/v1/usage", @"/v1/accounts"] containsObject:path];
  if ((self.requireLocalToken && !isModels) || isManagement) {
    NSString *auth = SVString([req header:@"authorization"]);
    NSString *given = [auth.lowercaseString hasPrefix:@"bearer "] ? [auth substringFromIndex:7] : auth;
    NSString *alt = SVString([req header:@"x-api-key"]);
    if (![given isEqualToString:self.localToken] && ![alt isEqualToString:self.localToken]) {
      return [HttpResponse json:@{@"error": @{@"message": @"本地 API Key 不正确，请使用 App 首页显示的 sk-devin-… 密钥",
                                              @"type": @"invalid_api_key"}} status:401];
    }
  }

  NSString *method = [req.method isEqualToString:@"HEAD"] ? @"GET" : req.method;

  if ([method isEqual:@"GET"] && ([@[@"/usage", @"/v1/usage"] containsObject:path])) return [HttpResponse json:UsageStore.shared.snapshot status:200];
  if ([method isEqual:@"GET"] && [path isEqual:@"/v1/accounts"]) return [HttpResponse json:@{@"accounts":AccountPool.shared.snapshot, @"policy":@"round_robin_no_retry"} status:200];

  if ([method isEqualToString:@"GET"] && isModels) {
    NSMutableArray *models = [NSMutableArray array];
    for (DevinModelSpec *spec in [DevinModelCatalog allModels])
      if (![spec.family isEqual:@"capability"]) [models addObject:[spec openAIModelObject]];
    [self note:[NSString stringWithFormat:@"→ /v1/models 返回 %lu 个模型", (unsigned long)models.count] failed:NO];
    return [HttpResponse json:@{@"object": @"list", @"data": models} status:200];
  }

  if ([method isEqualToString:@"POST"] &&
      ([path isEqualToString:@"/v1/chat/completions"] || [path isEqualToString:@"/chat/completions"])) {
    return [self chat:req];
  }

  if ([path hasPrefix:@"/v1/sessions/"] || [path hasPrefix:@"/v1/tasks/"]) {
    NSString *sid = [[path componentsSeparatedByString:@"/"] lastObject];
    DevinClient *c = [DevinClient current];
    if (!c) return [HttpResponse json:@{@"error": @"no credential"} status:401];
    NSError *e = nil;
    NSDictionary *d = [c detail:sid error:&e];
    return [HttpResponse json:(e ? @{@"error": e.localizedDescription} : d) status:(e ? 502 : 200)];
  }

  return [HttpResponse json:@{@"error": @{@"message": [NSString stringWithFormat:@"not found: %@", path],
                                          @"type": @"invalid_request_error"}} status:404];
}

#pragma mark chat

- (HttpResponse *)directJSONForBody:(NSDictionary *)body context:(NSDictionary *)context model:(DevinModelSpec *)model request:(HttpRequest *)request {
  if (request.cancelled) return SVError(SVDiagnostic(@"direct_cancelled", 0, NSURLErrorCancelled, nil), 499);
  if (NSThread.isMainThread) return SVError(SVDiagnostic(@"direct_worker_required", 0, 0, nil), 502);
  NSMutableArray<NSDictionary *> *history = [NSMutableArray array];
  NSMutableArray<NSString *> *systems = [NSMutableArray array];
  for (NSDictionary *message in context[@"messages"]) {
    NSString *role = SVString(message[@"role"]);
    NSString *text = [ProxyService contentText:message[@"content"]];
    if ([role isEqual:@"system"] || [role isEqual:@"developer"]) [systems addObject:text];
    else {
      NSMutableDictionary *entry = [message mutableCopy];
      entry[@"content"] = message[@"content"] == NSNull.null ? NSNull.null : text;
      [history addObject:entry];
    }
  }
  if (!history.count) return SVError(@"At least one user, assistant or tool message is required", 400);
  NSDictionary *directModels = @{
    @"devin": @"swe-2-flash-medium",
    @"swe-2-lightning-medium": @"swe-2-medium-lightning",
    @"swe-2-lightning-high": @"swe-2-high-lightning",
    @"swe-2-lightning-max": @"swe-2-max-lightning",
    @"swe-2-flash-medium": @"swe-2-flash-medium",
    @"swe-2-flash-high": @"swe-2-flash-high",
    @"swe-2-flash-max": @"swe-2-flash-max",
    @"fable-5.1": @"claude-fable-5-1-medium"
  };
  NSString *directModel = directModels[model.modelID];
  if (!directModel.length) return SVError(@"This model has no supported direct mapping", 400);
  NSError *leaseError = nil;
  DVAccountLease *lease = [AccountPool.shared acquireForModel:directModel error:&leaseError];
  if (!lease) {
    NSInteger code = [@[@401, @403, @429, @503] containsObject:@(leaseError.code)] ? leaseError.code : 503;
    return SVError(@{ @"lane": @"direct", @"stage": @"account_pool", @"code": @"account_unavailable", @"message": @"没有当前模型可用的空闲账号，请检查账号池状态或稍后重试" }, code);
  }
  NSString *token = lease.token;
  NSTimeInterval started = NSProcessInfo.processInfo.systemUptime;
  NSObject *leaseGate = [NSObject new];
  __block BOOL leaseReleased = NO;
  void (^completeLease)(BOOL, NSInteger, NSString *, NSDictionary *) = ^(BOOL success, NSInteger status, NSString *connect, NSDictionary *reply) {
    @synchronized (leaseGate) {
      if (leaseReleased) return;
      leaseReleased = YES;
    }
    NSTimeInterval elapsed = NSProcessInfo.processInfo.systemUptime - started;
    [AccountPool.shared releaseLease:lease success:success status:status connectCode:connect elapsed:elapsed cooldown:0];
    BOOL saved = [UsageStore.shared recordAccount:lease.accountID model:directModel usage:SVDict(reply[@"usage"]) source:SVString(reply[@"usage_source"]) success:success duration:elapsed];
    if (!saved) [self note:@"用量已记入内存，持久化失败；请检查统计页状态" failed:YES];
  };
  DirectClient *direct = [DirectClient new];
  NSTimeInterval timeout = self.timeout;
  if (!isfinite(timeout) || timeout <= 0) timeout = 300;
  direct.timeout = MIN(timeout, 86400); direct.idleTimeout = MIN(60, direct.timeout);
  direct.toolChoice = body[@"tool_choice"] ?: context[@"choice"];
  direct.disableParallelToolCalls = ![context[@"parallel"] boolValue];
  direct.maxOutputTokens = body[@"max_completion_tokens"] ?: body[@"max_tokens"];
  direct.temperature = body[@"temperature"];
  direct.topP = body[@"top_p"];
  NSArray *tools = [context[@"choice"] isEqual:@"none"] ? @[] : context[@"tools"];
  [self note:[NSString stringWithFormat:@"→ Direct-only · model=%@ · direct_model=%@ · agent_session=disabled", SVSafeModel(model), directModel] failed:NO];
  dispatch_semaphore_t ready = dispatch_semaphore_create(0);
  NSObject *gate = [NSObject new];
  __block BOOL closed = NO;
  __block NSDictionary *result = nil;
  __block NSError *failure = nil;
  __block NSURLSessionDataTask *task = nil;
  [request whenCancelled:^{
    NSURLSessionDataTask *active = nil;
    @synchronized (gate) {
      if (closed) return;
      closed = YES; active = task; dispatch_semaphore_signal(ready);
    }
    [active cancel];
  }];
  @synchronized (gate) {
    if (closed || request.cancelled) {
      [request whenCancelled:nil]; completeLease(NO, 499, @"canceled", nil);
      return SVError(SVDiagnostic(@"direct_cancelled", 0, NSURLErrorCancelled, nil), 499);
    }
    task = [direct sendPrompt:@"" token:token model:directModel
    system:[systems componentsJoinedByString:@"\n\n"] messages:history tools:tools
    completion:^(NSDictionary *reply, NSError *error) {
      @synchronized (gate) {
        if (closed) return;
        result = reply; failure = error; dispatch_semaphore_signal(ready);
      }
    }];
  }
  long waited = dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((task ? direct.timeout : 5) * NSEC_PER_SEC)));
  @synchronized (gate) { closed = YES; }
  [request whenCancelled:nil];
  if (request.cancelled) { [task cancel]; completeLease(NO, 499, @"canceled", result); return SVError(SVDiagnostic(@"direct_cancelled", 0, NSURLErrorCancelled, nil), 499); }
  if (waited) {
    [task cancel]; completeLease(NO, 504, @"deadline_exceeded", result);
    NSDictionary *diagnostic = SVDiagnostic(@"direct_timeout", 0, NSURLErrorTimedOut, nil);
    [self note:[SVDiagnosticSummary(diagnostic) stringByAppendingString:@" · fallback=disabled"] failed:YES];
    return SVError(diagnostic, 504);
  }
  if (failure) {
    BOOL trusted = [failure.domain isEqual:DirectClientErrorDomain];
    NSInteger upstream = trusted ? SVHTTPCode(failure.userInfo[@"http_status"]) : 0;
    NSString *connect = trusted ? SVConnectCode(failure.userInfo[@"connect_code"]) : @"none";
    NSDictionary *diagnostic = SVDiagnostic(SVDirectFailureCode(failure), upstream, trusted ? failure.code : 0, connect);
    [self note:[SVDiagnosticSummary(diagnostic) stringByAppendingString:@" · fallback=disabled"] failed:YES];
    NSInteger status = 502;
    if ([connect isEqual:@"permission_denied"] || upstream == 403) status = 403;
    else if ([connect isEqual:@"unauthenticated"] || upstream == 401) status = 401;
    else if ([connect isEqual:@"resource_exhausted"] || upstream == 429) status = 429;
    else if ([connect isEqual:@"deadline_exceeded"] || failure.code == NSURLErrorTimedOut) status = 504;
    completeLease(NO, status, connect, result);
    return SVError(diagnostic, status);
  }
  NSString *text = SVString(result[@"text"]);
  NSArray *calls = SVArray(result[@"tool_calls"]);
  BOOL none = [context[@"choice"] isEqual:@"none"], required = [context[@"choice"] isEqual:@"required"];
  NSString *finishReason = SVString(result[@"finish_reason"]);
  BOOL valid = (text.length || calls.count || [finishReason isEqual:@"content_filter"] || [finishReason isEqual:@"length"]) && DVToolPolicy(none, required, calls.count > 0, calls.count, [context[@"parallel"] boolValue]);
  if (!calls.count && SVArray(result[@"tool_deltas"]).count) valid = NO;
  NSMutableSet<NSString *> *ids = [NSMutableSet set];
  for (NSDictionary *call in calls) {
    NSDictionary *function = SVDict(call[@"function"]);
    NSString *name = SVString(function[@"name"]), *identifier = SVString(call[@"id"]);
    id arguments = DVParseJSON(SVString(function[@"arguments"]));
    NSString *validation = nil;
    NSDictionary *definition = SVDict(context[@"names"])[name];
    if (!identifier.length || [ids containsObject:identifier] || ![call[@"type"] isEqual:@"function"] ||
        !definition || ![arguments isKindOfClass:NSDictionary.class] ||
        ([context[@"forced"] length] && ![context[@"forced"] isEqual:name]) ||
        !DVArguments(arguments, definition[@"parameters"] ?: @{}, 0, &validation)) valid = NO;
    if (identifier.length) [ids addObject:identifier];
  }
  if (!valid) { completeLease(NO, 502, nil, result); return SVError(SVDiagnostic(@"direct_response_invalid", 200, 0, nil), 502); }
  NSMutableDictionary *message = [@{@"role": @"assistant", @"content": text.length ? (id)text : NSNull.null} mutableCopy];
  if (calls.count) message[@"tool_calls"] = calls;
  NSString *reason = calls.count ? @"tool_calls" : ([@[@"length", @"content_filter"] containsObject:finishReason] ? finishReason : @"stop");
  NSString *identifier = [@"chatcmpl-" stringByAppendingString:NSUUID.UUID.UUIDString];
  [self note:[NSString stringWithFormat:@"← Direct 完成 · text=%lu tools=%lu · agent_session=disabled", (unsigned long)text.length, (unsigned long)calls.count] failed:NO];
  completeLease(YES, 200, nil, result);
  NSMutableDictionary *reply = [@{@"id":identifier, @"object":@"chat.completion",
    @"created":@((NSInteger)NSDate.date.timeIntervalSince1970), @"model":model.modelID,
    @"choices":@[@{@"index":@0, @"message":message, @"finish_reason":reason}],
    @"usage_source":SVString(result[@"usage_source"]).length ? result[@"usage_source"] : @"unknown"} mutableCopy];
  reply[@"usage"] = [result[@"usage"] isKindOfClass:NSDictionary.class] ? result[@"usage"] : NSNull.null;
  reply[@"usage_fields"] = [result[@"usage_fields"] isKindOfClass:NSArray.class] ? result[@"usage_fields"] : @[];
  return [HttpResponse json:reply status:200];
}

- (HttpResponse *)chat:(HttpRequest *)req {
  id raw = [req json];
  if (![raw isKindOfClass:NSDictionary.class]) return SVError(@"JSON body must be an object", 400);
  NSDictionary *body = raw;
  id streamValue = body[@"stream"];
  if (streamValue && (![streamValue isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)streamValue) != CFBooleanGetTypeID())) return SVError(@"stream must be a boolean", 400);
  if (body[@"model"] && ![body[@"model"] isKindOfClass:NSString.class]) return SVError(@"model must be a string", 400);
  if (body[@"max_tokens"] && body[@"max_completion_tokens"]) return SVError(@"Set only max_tokens or max_completion_tokens", 400);
  for (NSString *key in @[@"max_tokens", @"max_completion_tokens", @"temperature", @"top_p"]) {
    id value = body[key]; if (!value) continue;
    if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID() || !isfinite([value doubleValue])) return SVError(@"Generation parameters must be finite numbers", 400);
    double number = [value doubleValue];
    if (([key hasPrefix:@"max_"] && (number < 1 || number > 128000 || floor(number) != number)) || ([key isEqual:@"temperature"] && (number < 0 || number > 2)) || ([key isEqual:@"top_p"] && (number < 0 || number > 1))) return SVError(@"Generation parameter outside supported range", 400);
  }
  id streamOptions = body[@"stream_options"];
  if (streamOptions) {
    if (![streamOptions isKindOfClass:NSDictionary.class] || [[streamOptions allKeys] count] > 1 || (![streamOptions objectForKey:@"include_usage"] && [streamOptions count])) return SVError(@"Only stream_options.include_usage is supported", 400);
    id include = streamOptions[@"include_usage"];
    if (include && (![include isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)include) != CFBooleanGetTypeID())) return SVError(@"stream_options.include_usage must be a boolean", 400);
  }
  if (SVString([req header:@"idempotency-key"]).length) return SVError(@"Idempotency-Key is not supported in direct-only mode; no upstream request was sent", 400);
  NSString *validation = nil;
  NSDictionary *context = DVPrepare(body, &validation);
  if (!context) return SVError(validation, 400);
  DevinModelSpec *model = [DevinModelCatalog resolveModel:SVString(body[@"model"])];
  if (!model || [model.family isEqual:@"capability"]) return SVError(@"Choose a direct model from /v1/models; web agent capability models are disabled", 400);
  if (![streamValue boolValue]) return [self directJSONForBody:body context:context model:model request:req];
  HttpResponse *response = [HttpResponse new];
  response.headers[@"Content-Type"] = @"text/event-stream; charset=utf-8";
  response.headers[@"Cache-Control"] = @"no-cache";
  __weak ProxyService *weak = self;
  response.streamBlock = ^(void (^write)(NSData *), void (^finish)(void)) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      ProxyService *service = weak;
      if (!service || req.cancelled) { finish(); return; }
      NSObject *gate = [NSObject new]; __block BOOL closed = NO;
      dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
      dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 0), 5 * NSEC_PER_SEC, NSEC_PER_SEC / 10);
      dispatch_source_set_event_handler(timer, ^{ @synchronized(gate) { if (!closed && !req.cancelled) write([@": direct heartbeat\n\n" dataUsingEncoding:NSUTF8StringEncoding]); } });
      dispatch_resume(timer);
      HttpResponse *reply = [service directJSONForBody:body context:context model:model request:req];
      NSDictionary *object = SVDict([NSJSONSerialization JSONObjectWithData:reply.body options:0 error:NULL]);
      NSMutableData *payload = [NSMutableData data];
      if (reply.status != 200 || object[@"error"]) {
        NSDictionary *diagnostic = SVDict(object[@"error"]);
        NSDictionary *safe = SVDiagnostic(SVString(diagnostic[@"code"]), SVHTTPCode(diagnostic[@"upstream_http"]), SVTransportCode(diagnostic[@"transport_code"]), SVConnectCode(diagnostic[@"connect_code"]));
        NSMutableDictionary *event = [safe mutableCopy]; event[@"http_status"] = @(reply.status);
        [payload appendData:[[NSString stringWithFormat:@"data: %@\n\n", DVJSON(@{@"error":event})] dataUsingEncoding:NSUTF8StringEncoding]];
      } else {
        NSDictionary *choice = SVDict(SVArray(object[@"choices"]).firstObject);
        NSDictionary *message = SVDict(choice[@"message"]);
        NSString *identifier = SVString(object[@"id"]);
        [payload appendData:DVChunk(@{@"role":@"assistant"}, nil, identifier, model.modelID, NO)];
        NSMutableDictionary *delta = [NSMutableDictionary dictionary];
        if (SVString(message[@"content"]).length) delta[@"content"] = message[@"content"];
        NSArray *calls = SVArray(message[@"tool_calls"]);
        if (calls.count) {
          NSMutableArray *indexed = [NSMutableArray array];
          for (NSUInteger index = 0; index < calls.count; index++) {
            NSMutableDictionary *call = [calls[index] mutableCopy]; call[@"index"] = @(index); [indexed addObject:call];
          }
          delta[@"tool_calls"] = indexed;
        }
        [payload appendData:DVChunk(delta, nil, identifier, model.modelID, NO)];
        [payload appendData:DVChunk(@{}, choice[@"finish_reason"], identifier, model.modelID, NO)];
        if ([SVDict(body[@"stream_options"])[@"include_usage"] boolValue]) {
          NSDictionary *usageEvent = @{@"id":identifier, @"object":@"chat.completion.chunk", @"created":object[@"created"] ?: @0, @"model":model.modelID, @"choices":@[], @"usage":object[@"usage"] ?: NSNull.null, @"usage_source":object[@"usage_source"] ?: @"unknown", @"usage_fields":object[@"usage_fields"] ?: @[]};
          [payload appendData:[[NSString stringWithFormat:@"data: %@\n\n", DVJSON(usageEvent)] dataUsingEncoding:NSUTF8StringEncoding]];
        }
        [payload appendData:[@"data: [DONE]\n\n" dataUsingEncoding:NSUTF8StringEncoding]];
      }
      if (payload.length > 1024u * 1024u) {
        NSMutableDictionary *limit = [SVDiagnostic(@"direct_response_limit", 200, 0, nil) mutableCopy]; limit[@"http_status"] = @502;
        payload = [[[NSString stringWithFormat:@"data: %@\n\n", DVJSON(@{@"error":limit})] dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
      }
      @synchronized(gate) { if (!closed && !req.cancelled) write(payload); closed = YES; }
      dispatch_source_cancel(timer); finish();
    });
  };
  return response;
}

+ (NSString *)contentText:(id)content {
  if ([content isKindOfClass:[NSString class]]) return content;
  if ([content isKindOfClass:[NSArray class]]) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *item in content) {
      if (![item isKindOfClass:[NSDictionary class]]) continue;
      if ([SVString(item[@"type"]) isEqualToString:@"text"] && [item[@"text"] isKindOfClass:[NSString class]]) {
        [out addObject:item[@"text"]];
      }
    }
    return [out componentsJoinedByString:@"\n"];
  }
  return @"";
}

+ (NSData *)chunk:(NSString *)text done:(BOOL)done id:(NSString *)sid {
  NSMutableDictionary *delta = [NSMutableDictionary dictionary];
  if (text.length) delta[@"content"] = text;
  else if (!done) delta[@"role"] = @"assistant";
  NSDictionary *obj = @{
    @"id": sid,
    @"object": @"chat.completion.chunk",
    @"created": @([[NSDate date] timeIntervalSince1970]),
    @"model": @"devin",
    @"choices": @[@{@"index": @0,
                    @"delta": done ? @{} : delta,
                    @"finish_reason": done ? @"stop" : [NSNull null]}],
  };
  NSData *json = [NSJSONSerialization dataWithJSONObject:obj options:0 error:NULL] ?: [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
  NSMutableData *out = [[@"data: " dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
  [out appendData:json];
  [out appendData:[@"\n\n" dataUsingEncoding:NSUTF8StringEncoding]];
  if (done) [out appendData:[@"data: [DONE]\n\n" dataUsingEncoding:NSUTF8StringEncoding]];
  return out;
}

- (void)traceState:(NSDictionary *)raw tick:(NSInteger)n {
  NSDictionary *st = SVDict(raw);
  [self note:[NSString stringWithFormat:@"ACP %@ · status=%@ turn=%@ · updates=%ld · text=%lu · idle=%.0fs", SVString(st[@"_phase"]), [DevinClient statusOf:st], SVString(st[@"_turn"]), (long)[SVNumber(st[@"_updates"]) integerValue], (unsigned long)[DevinClient allTextOf:st].length, [SVNumber(st[@"_idle"]) doubleValue]] failed:NO];
}

#pragma mark 诊断

- (void)verifyAsync:(void (^)(NSString *))done {
  DevinClient *c = [DevinClient current];
  if (!c) { done(@"未登录：点「登录 devin.ai」登录，或填官方 API Key"); return; }
  if (c.webLane && c.org.length == 0) {
    NSError *e = nil;
    NSArray<DevinOrg *> *orgs = [c organizationsWithError:&e];
    if (orgs.count) { AuthStore.shared.orgId = orgs.firstObject.orgId; c.org = orgs.firstObject.orgId; }
  }
  NSError *e = nil;
  [c verifyWithError:&e];
  NSString *result;
  if (e) result = [DevinClient friendlyError:e.localizedDescription status:e.code];
  else result = c.webLane ? [NSString stringWithFormat:@"网页登录态可用 · org %@", c.org] : @"API Key 可用";
  [self note:[@"验证：" stringByAppendingString:result] failed:(e != nil)];
  done(result);
}

- (void)probeAsync:(void (^)(NSString *))done {
  BOOL ready = AuthStore.shared.hasDirectCredential;
  NSString *result = ready ? @"直连凭据可读；本检查不发起推理、不创建任务" : @"直连凭据不可用，请登录并点击自动启用直连；已禁止 ACP 回退";
  [self note:result failed:!ready];
  if (done) done(result);
}

- (void)selfTest {
  NSString *url = [NSString stringWithFormat:@"http://127.0.0.1:%u/v1/models", self.port];
  NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
  r.timeoutInterval = 8;
  if (self.requireLocalToken) [r setValue:[@"Bearer " stringByAppendingString:self.localToken] forHTTPHeaderField:@"Authorization"];
  [self note:[@"自检 → " stringByAppendingString:url] failed:NO];
  __weak ProxyService *weakSelf = self;
  [[[NSURLSession sharedSession] dataTaskWithRequest:r completionHandler:^(NSData *data, NSURLResponse *resp, NSError *e) {
    ProxyService *s = weakSelf;
    if (e) { [s note:[@"自检失败：" stringByAppendingString:e.localizedDescription] failed:YES]; return; }
    NSInteger code = [resp isKindOfClass:NSHTTPURLResponse.class] ? [(NSHTTPURLResponse *)resp statusCode] : 0;
    NSDictionary *body = SVDict(data.length ? [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingFragmentsAllowed error:NULL] : nil);
    [s note:[NSString stringWithFormat:@"模型端点自检 HTTP %ld · %lu 个模型（不代表真实回复成功）", (long)code, (unsigned long)SVArray(body[@"data"]).count] failed:(code != 200)];
  }] resume];
}

- (void)loadOrgsAsync:(void (^)(NSArray<DevinOrg *> *))done {
  DevinClient *c = [DevinClient current];
  if (!c || !c.webLane) { done(@[]); return; }
  NSError *e = nil;
  NSArray *list = [c organizationsWithError:&e];
  self.orgs = list;
  dispatch_async(dispatch_get_main_queue(), ^{ [self notify]; });
  done(list);
}

- (void)selectOrg:(NSString *)orgId {
  AuthStore.shared.orgId = orgId ?: @"";
  [self note:[@"切换组织 " stringByAppendingString:orgId ?: @""] failed:NO];
  [self notify];
}

- (void)testReplyAsync:(void (^)(NSString *))done {
  if (!self.running || !self.port) { if (done) done(@"请先启动本地服务"); return; }
  @synchronized (self) {
    if (self.replyTestInFlight) { if (done) dispatch_async(dispatch_get_main_queue(), ^{ done(@"已有真实测试正在进行，本次未发送请求"); }); return; }
    self.replyTestInFlight = YES;
  }
  NSString *url = [NSString stringWithFormat:@"http://127.0.0.1:%u/v1/chat/completions", self.port];
  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
  request.HTTPMethod = @"POST"; request.timeoutInterval = self.timeout + 100;
  [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
  if (self.requireLocalToken) [request setValue:[@"Bearer " stringByAppendingString:self.localToken] forHTTPHeaderField:@"Authorization"];
  request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"model": @"devin", @"stream": @NO, @"messages": @[@{@"role": @"user", @"content": @"Reply with just OK."}]} options:0 error:NULL];
  [self note:@"真实回复测试 → Direct-only（不创建 Devin 任务）" failed:NO];
  [[[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
    NSInteger code = [response isKindOfClass:NSHTTPURLResponse.class] ? [(NSHTTPURLResponse *)response statusCode] : 0;
    NSDictionary *body = SVDict(data.length ? [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingFragmentsAllowed error:NULL] : nil);
    NSArray *choices = SVArray(body[@"choices"]); NSDictionary *choice = SVDict(choices.firstObject);
    NSDictionary *message = SVDict(choice[@"message"]);
    NSString *text = [SVString(message[@"content"]) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    BOOL ok = !error && code >= 200 && code < 300 && [SVString(message[@"role"]) isEqual:@"assistant"] && text.length && !body[@"error"];
    NSDictionary *diagnostic = SVDict(body[@"error"]);
    if (error) {
      NSInteger transport = [error.domain isEqual:NSURLErrorDomain] ? SVTransportCode(@(error.code)) : 0;
      diagnostic = SVDiagnostic(@"local_transport_failed", 0, transport, nil);
    } else if (code == 401 && [SVString(diagnostic[@"type"]) isEqual:@"invalid_api_key"]) {
      diagnostic = SVDiagnostic(@"local_auth_failed", 0, 0, nil);
    }
    // Never display response error.message or any NSError localizedDescription.
    NSString *result = ok ? [NSString stringWithFormat:@"真实回复成功：HTTP %ld，assistant %lu 字", (long)code, (unsigned long)text.length] : [NSString stringWithFormat:@"真实回复失败：HTTP %ld · %@", (long)code, SVDiagnosticSummary(diagnostic)];
    [self note:result failed:!ok];
    @synchronized (self) { self.replyTestInFlight = NO; }
    if (done) dispatch_async(dispatch_get_main_queue(), ^{ done(result); });
  }] resume];
}

- (void)recordTrace:(NSDictionary *)raw {
  NSDictionary *d = SVDict(raw), *req = SVDict(d[@"req"]);
  NSURLComponents *url = [NSURLComponents componentsWithString:SVString(req[@"url"])];
  if (!url.host.length) return;
  // Keep only allowlisted headers; no query, authorization, body or reply text.
  NSMutableDictionary *headers = [NSMutableDictionary dictionary];
  NSDictionary *input = SVDict(req[@"headers"]);
  for (id rawKey in input) {
    if (![rawKey isKindOfClass:NSString.class]) continue;
    NSString *key = [rawKey lowercaseString], *value = SVString(input[rawKey]);
    if (([key hasPrefix:@"x-cog-"] || [@[@"origin", @"referer", @"user-agent"] containsObject:key]) && ![key containsString:@"token"] && ![key containsString:@"key"] && ![key containsString:@"secret"] && ![key containsString:@"auth"]) {
      if ([key isEqual:@"referer"] || [key isEqual:@"origin"]) value = @"https://app.devin.ai/";
      if (value.length) headers[key] = value;
    }
  }
  NSDictionary *safe = @{@"req": @{@"url": [NSString stringWithFormat:@"https://%@%@", url.host, url.path ?: @""], @"method": SVString(req[@"method"]), @"headers": headers}, @"status": SVNumber(d[@"status"])};
  @synchronized(self.traces) { [self.traces addObject:safe]; if (self.traces.count > 6) [self.traces removeObjectAtIndex:0]; }
  [self note:[NSString stringWithFormat:@"网页 %@ %@ → %ld（仅摘要）", SVString(req[@"method"]), url.path ?: @"/", (long)[SVNumber(d[@"status"]) integerValue]] failed:[SVNumber(d[@"status"]) integerValue] >= 400];
}

- (void)absorbHeaders {
  NSMutableDictionary *best = [NSMutableDictionary dictionary];
  @synchronized(self.traces) {
    for (id raw in self.traces.reverseObjectEnumerator) {
      NSDictionary *headers = SVDict(SVDict(SVDict(raw)[@"req"])[@"headers"]);
      for (id key in headers) if ([key isKindOfClass:NSString.class] && [headers[key] isKindOfClass:NSString.class]) best[key] = headers[key];
      if (best.count) break;
    }
  }
  if (best.count) { self.learnedHeaders = best; [self note:[NSString stringWithFormat:@"已学习 %lu 个安全网页头", (unsigned long)best.count] failed:NO]; }
  else [self note:@"没抓到网页请求，先在网页发一条消息" failed:YES];
}

@end
