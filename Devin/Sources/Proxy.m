#import "Bridge.h"
#import "ConversationStore.h"
#import "ModelCatalog.h"
#import "Identity.h"
#import <CommonCrypto/CommonDigest.h>

// Digest is ONLY a volatile lookup key, NEVER an identity or fallback scope.
static NSString *DVIdentityCacheKey(NSString *token, NSString *org) {
  NSData *data = [NSJSONSerialization dataWithJSONObject:@[token, org] options:0 error:NULL];
  unsigned char hash[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(data.bytes, (CC_LONG)data.length, hash);
  NSMutableString *key = [NSMutableString string];
  for (NSUInteger i = 0; i < sizeof(hash); i++) [key appendFormat:@"%02x", hash[i]];
  return key;
}
static BOOL DVIdentityField(id value) {
  return [value isKindOfClass:NSString.class] && [value length] > 0 && [value length] <= 2048 &&
    [value rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location == NSNotFound &&
    [value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound;
}
static NSError *DVIdentityError(NSInteger code, NSString *message) {
  return [NSError errorWithDomain:@"devin.identity" code:code userInfo:@{NSLocalizedDescriptionKey:message}];
}

#pragma mark - 上游客户端

@interface DevinClient ()
@property (nonatomic, strong) NSURLSession *session;
@end

@implementation DevinOrg
@end

// Web protocol evidence: app-initial-C-rTgaEO.js (connectSocket/bI),
// app-initial-Pfy6rLTA.js (Ab/Hw/bg/Cs/Ts), captured from app.devin.ai.
static NSString *DVString(id v) { return [v isKindOfClass:NSString.class] ? v : @""; }
static NSDictionary *DVDict(id v) { return [v isKindOfClass:NSDictionary.class] ? v : @{}; }
static NSArray *DVArray(id v) { return [v isKindOfClass:NSArray.class] ? v : @[]; }
static double DVNow(void) { return NSProcessInfo.processInfo.systemUptime; }
static NSString *DVText(id content) {
  if ([content isKindOfClass:NSArray.class]) {
    NSMutableString *s = [NSMutableString string];
    for (id item in content) [s appendString:DVText(item)];
    return s;
  }
  NSDictionary *d = DVDict(content);
  return [DVString(d[@"type"]) isEqual:@"text"] ? DVString(d[@"text"]) : @"";
}
static NSDictionary *DVFailure(NSDictionary *state, NSString *message, NSInteger status) {
  NSMutableDictionary *s = [state mutableCopy] ?: [NSMutableDictionary dictionary];
  s[@"_error"] = @{@"message": message, @"status": @(status)};
  return s;
}

// One outstanding receive. Callbacks only enqueue, the waiting worker owns state.
@interface DVACPWire : NSObject
@property(nonatomic, strong) NSURLSessionWebSocketTask *socket;
@property(nonatomic, strong) NSMutableArray *inbox;
@property(nonatomic, strong) dispatch_semaphore_t signal;
- (void)receive;
- (void)send:(NSDictionary *)object;
- (id)next:(double)seconds;
@end
@implementation DVACPWire
- (instancetype)init {
  if ((self = [super init])) { _inbox = [NSMutableArray array]; _signal = dispatch_semaphore_create(0); }
  return self;
}
- (void)enqueue:(id)value {
  @synchronized (self.inbox) { [self.inbox addObject:value]; }
  dispatch_semaphore_signal(self.signal);
}
- (void)receive {
  __weak DVACPWire *weak = self;
  [self.socket receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage *message, NSError *error) {
    DVACPWire *s = weak; if (!s) return;
    if (error) [s enqueue:@{@"_wire_error": @(error.code)}];
    else if (message) [s enqueue:message];
    else [s enqueue:@{@"_wire_error": @0}];
  }];
}
- (void)send:(NSDictionary *)object {
  NSData *data = [NSJSONSerialization dataWithJSONObject:object options:0 error:NULL];
  NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
  if (!json) { [self enqueue:@{@"_wire_error": @0}]; return; }
  __weak DVACPWire *weak = self;
  [self.socket sendMessage:[[NSURLSessionWebSocketMessage alloc] initWithString:json] completionHandler:^(NSError *error) {
    if (error) [weak enqueue:@{@"_wire_error": @(error.code)}];
  }];
}
- (id)next:(double)seconds {
  if (dispatch_semaphore_wait(self.signal, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0, seconds) * NSEC_PER_SEC)))) return nil;
  @synchronized (self.inbox) {
    if (!self.inbox.count) return nil;
    id value = self.inbox.firstObject; [self.inbox removeObjectAtIndex:0]; return value;
  }
}
@end

@interface DVACPState : NSObject
@property(nonatomic, strong) NSMutableDictionary *state;
@property(nonatomic, strong) NSMutableArray<NSMutableDictionary *> *messages;
@property(nonatomic, copy) NSString *sid;
@property(nonatomic, assign) NSInteger anonymous;
@property(nonatomic, strong) NSMutableSet *historicalIDs;
- (void)update:(NSDictionary *)params;
- (void)meta:(NSDictionary *)meta;
- (NSDictionary *)snapshot;
@end
@implementation DVACPState
- (instancetype)init {
  if ((self = [super init])) {
    _messages = [NSMutableArray array];
    _historicalIDs = [NSMutableSet set];
    _state = [@{@"_transport": @"acp_websocket", @"_phase": @"initialize", @"_updates": @0} mutableCopy];
  }
  return self;
}
- (void)meta:(NSDictionary *)meta {
  NSDictionary *nested = DVDict(meta[@"cognition.ai/session"]);
  if (nested.count) [self meta:nested];
  NSString *status = DVString(meta[@"cognition.ai/statusEnum"]);
  if (status.length) self.state[@"status_enum"] = status;
  NSString *outcome = DVString(meta[@"cognition.ai/finishedOutcome"]);
  if (outcome.length) self.state[@"_outcome"] = outcome;
  NSString *disabled = DVString(meta[@"cognition.ai/inputDisabledReason"]);
  if (disabled.length) self.state[@"_error"] = @{@"message": [@"Devin 会话不可用: " stringByAppendingString:disabled], @"status": @502};
  if ([@[@"crashed", @"stopped", @"suspended", @"expired"] containsObject:outcome]) self.state[@"_error"] = @{@"message": [@"Devin 会话未正常完成: " stringByAppendingString:outcome], @"status": @502};
  NSDictionary *turn = DVDict(meta[@"cognition.ai/sessionTurn"]);
  NSString *kind = DVString(turn[@"kind"]);
  if (kind.length) self.state[@"_turn"] = kind;
}
- (void)update:(NSDictionary *)params {
  if (![DVString(params[@"sessionId"]) isEqual:self.sid]) return;
  NSDictionary *u = DVDict(params[@"update"]), *meta = DVDict(u[@"_meta"]);
  // Nested agent/thread/workflow text must never leak into the root assistant.
  for (NSString *k in @[@"cognition.ai/subagent_context", @"cognition.ai/replyThread", @"cognition.ai/scripted_run", @"cognition.ai/workflow_run"]) {
    if (meta[k] && meta[k] != NSNull.null) return;
  }
  // A delayed historical message must not restore its old terminal/error meta.
  NSString *fencedID = DVString(meta[@"cognition.ai/streamingMessageId"]);
  if (!fencedID.length) fencedID = DVString(u[@"messageId"]);
  if (!fencedID.length) fencedID = DVString(meta[@"cognition.ai/eventId"]);
  if (fencedID.length && [self.historicalIDs containsObject:fencedID]) return;
  self.state[@"_updates"] = @([self.state[@"_updates"] integerValue] + 1);
  [self meta:meta];
  NSString *kind = DVString(u[@"sessionUpdate"]);
  if ([kind isEqual:@"user_message"] || [kind isEqual:@"user_message_chunk"]) { self.anonymous++; return; }
  BOOL chunk = [kind isEqual:@"agent_message_chunk"];
  if (!chunk && ![kind isEqual:@"agent_message"]) return;
  if ([meta[@"cognition.ai/abort"] isEqual:@YES]) {
    self.state[@"_error"] = @{@"message": @"Devin 撤回了回复", @"status": @502}; return;
  }
  if (!u[@"content"] || u[@"content"] == NSNull.null) return;
  NSString *text = DVText(u[@"content"]);
  NSString *mid = DVString(meta[@"cognition.ai/streamingMessageId"]);
  if (!mid.length) mid = DVString(u[@"messageId"]);
  if (!mid.length) mid = DVString(meta[@"cognition.ai/eventId"]);
  if (!mid.length) mid = [NSString stringWithFormat:@"anonymous-%ld", (long)self.anonymous];
  if ([self.historicalIDs containsObject:mid]) return;
  NSMutableDictionary *entry = nil;
  for (NSMutableDictionary *m in self.messages) if ([m[@"id"] isEqual:mid]) { entry = m; break; }
  if (!entry) { entry = [@{@"id": mid, @"text": @""} mutableCopy]; [self.messages addObject:entry]; }
  BOOL overwrite = !chunk || [meta[@"cognition.ai/overwrite"] isEqual:@YES];
  entry[@"text"] = overwrite ? text : [DVString(entry[@"text"]) stringByAppendingString:text];
}
- (NSDictionary *)snapshot {
  NSMutableArray *parts = [NSMutableArray array];
  for (NSDictionary *m in self.messages) if (DVString(m[@"text"]).length) [parts addObject:m[@"text"]];
  self.state[@"_assistant_text"] = [parts componentsJoinedByString:@"\n\n"];
  self.state[@"_message_count"] = @(parts.count);
  return [self.state copy];
}
@end

@implementation DevinClient

- (instancetype)init {
  if ((self = [super init])) {
    NSURLSessionConfiguration *c = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    c.timeoutIntervalForRequest = 60;
    c.timeoutIntervalForResource = 3600;
    _session = [NSURLSession sessionWithConfiguration:c];
    _extraHeaders = @{};
  }
  return self;
}

- (NSString *)resolveStableIdentityWithError:(NSError **)error {
  if (error) *error = nil;
  // Never infer identity from auth1 JWT claims, email, org alone or token hash.
  NSString *token = [self.token copy], *org = [self.org copy];
  if (!self.webLane || !token.length || !DVIdentityField(org)) {
    if (error) *error = DVIdentityError(401, @"无法验证稳定账户身份：需要网页登录态及组织；拒绝复用上下文");
    return nil;
  }
  static NSString *cachedKey = nil, *cachedIdentity = nil;
  static NSTimeInterval cachedAt = 0;
  NSString *key = DVIdentityCacheKey(token, org);
  @synchronized (DevinClient.class) {
    if ([cachedKey isEqual:key] && cachedIdentity.length && DVNow() - cachedAt < 60) return cachedIdentity;
  }
  // Web JS: vV/Qf -> authenticated get(`users/current-membership`).
  // Response evidence: user.id, org.org_id, org.account_id (DHE_PfKb xV).
  // The web API proxy defaults to /api on app.devin.ai (Hj / getBaseUrl).
  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:
    [NSURL URLWithString:@"https://app.devin.ai/api/users/current-membership"]];
  request.HTTPMethod = @"GET";
  [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
  [request setValue:@"web" forHTTPHeaderField:@"x-cog-client"];
  [request setValue:@"https://app.devin.ai" forHTTPHeaderField:@"Origin"];
  [request setValue:@"https://app.devin.ai/" forHTTPHeaderField:@"Referer"];
  request.HTTPShouldHandleCookies = NO;
  [request setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
  [request setValue:org forHTTPHeaderField:@"x-cog-org-id"];
  [request setValue:@"no-cache" forHTTPHeaderField:@"Cache-Control"];
  request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
  NSError *upstreamError = nil;
  NSDictionary *response = [self send:request error:&upstreamError];
  NSDictionary *user = DVDict(response[@"user"]), *membership = DVDict(response[@"org"]);
  NSString *userID = DVString(user[@"id"]), *accountID = DVString(membership[@"account_id"]);
  NSString *responseOrg = DVString(membership[@"org_id"]);
  NSError *failure = nil;
  if (upstreamError) {
    NSInteger status = upstreamError.code;
    failure = DVIdentityError(status == 401 || status == 403 ? status : 502,
      @"Devin 认证身份接口失败；拒绝使用旧账户或 token 派生上下文");
  } else if (!DVIdentityField(userID) || !DVIdentityField(accountID) || !DVIdentityField(responseOrg)) {
    failure = DVIdentityError(502, @"Devin 身份响应缺少有效 user.id、org.account_id 或 org.org_id；拒绝猜测账户");
  } else if (![responseOrg isEqual:org]) {
    failure = DVIdentityError(409, @"Devin 身份响应组织与请求组织不符；拒绝串用上下文");
  } else if (![self.token isEqual:token] || ![self.org isEqual:org] || !self.webLane) {
    failure = DVIdentityError(409, @"验证期间登录态发生变化；拒绝绑定上下文，请重新请求");
  }
  if (failure) {
    @synchronized (DevinClient.class) {
      if ([cachedKey isEqual:key]) { cachedKey = nil; cachedIdentity = nil; cachedAt = 0; }
    }
    if (error) *error = failure;
    return nil;
  }
  // Fixed-order JSON array is collision-free framing of opaque identifiers.
  // org is additionally included by ConversationStore's namespace helper.
  NSData *data = [NSJSONSerialization dataWithJSONObject:@[@"devin.identity.v1", userID, accountID]
    options:0 error:NULL];
  NSString *identity = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
  if (!identity.length) {
    if (error) *error = DVIdentityError(502, @"无法规范化 Devin 身份；拒绝绑定上下文");
    return nil;
  }
  @synchronized (DevinClient.class) { cachedKey = key; cachedIdentity = identity; cachedAt = DVNow(); }
  return identity;
}

+ (instancetype)current {
  AuthStore *s = AuthStore.shared;
  if (s.hasWeb) {
    DevinClient *c = [DevinClient new];
    c.webLane = YES;
    c.token = s.webToken;
    c.org = s.orgId;
    c.extraHeaders = ProxyService.shared.learnedHeaders ?: @{};
    return c;
  }
  if (s.hasKey) {
    DevinClient *c = [DevinClient new];
    c.webLane = NO;
    c.token = s.apiKey;
    return c;
  }
  return nil;
}

- (NSURLRequest *)make:(NSString *)path method:(NSString *)method body:(nullable NSDictionary *)body {
  NSString *full = [@"https://api.devin.ai" stringByAppendingString:path];
  NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:full]];
  r.HTTPMethod = method;
  [r setValue:[@"Bearer " stringByAppendingString:self.token ?: @""] forHTTPHeaderField:@"Authorization"];
  [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
  if (self.webLane) {
    [r setValue:self.org ?: @"" forHTTPHeaderField:@"x-cog-org-id"];
    [r setValue:@"web" forHTTPHeaderField:@"x-cog-client"];
    [r setValue:@"https://app.devin.ai" forHTTPHeaderField:@"Origin"];
    [r setValue:@"https://app.devin.ai/" forHTTPHeaderField:@"Referer"];
    for (NSString *k in self.extraHeaders) {
      if (k.length) [r setValue:self.extraHeaders[k] forHTTPHeaderField:k];
    }
  }
  if (body) r.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
  return r;
}

- (NSDictionary *)send:(NSURLRequest *)req error:(NSError **)error {
  if (error) *error = nil;
  __block NSDictionary *result = nil;
  __block NSError *err = nil;
  dispatch_semaphore_t sem = dispatch_semaphore_create(0);
  NSURLSessionDataTask *t = [self.session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *e) {
    NSInteger code = [resp isKindOfClass:NSHTTPURLResponse.class] ? [(NSHTTPURLResponse *)resp statusCode] : 0;
    id obj = data.length ? [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingFragmentsAllowed error:NULL] : nil;
    NSDictionary *dict = DVDict(obj);
    if (e) {
      // NSURLSession errors may contain the token-bearing URL in userInfo.
      err = [NSError errorWithDomain:@"devin" code:e.code userInfo:@{NSLocalizedDescriptionKey: e.code == NSURLErrorTimedOut ? @"上游请求超时" : @"上游网络连接失败"}];
    } else if (code < 200 || code >= 300 || ![obj isKindOfClass:NSDictionary.class]) {
      NSString *detail = DVString(dict[@"detail"]);
      if (!detail.length) detail = DVString(DVDict(dict[@"error"])[@"message"]);
      NSString *safe = [detail.lowercaseString containsString:@"out_of_quota"] ? @"out_of_quota" : [NSString stringWithFormat:@"上游 HTTP %ld 或 JSON 格式错误", (long)code];
      err = [NSError errorWithDomain:@"devin" code:(code >= 400 ? code : 502) userInfo:@{NSLocalizedDescriptionKey: safe, @"status": @(code)}];
    }
    result = dict;
    dispatch_semaphore_signal(sem);
  }];
  [t resume];
  if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(90 * NSEC_PER_SEC)))) {
    [t cancel];
    if (error) *error = [NSError errorWithDomain:@"devin" code:NSURLErrorTimedOut userInfo:@{NSLocalizedDescriptionKey: @"上游请求超时"}];
    return @{};
  }
  if (err && error) *error = err;
  return result ?: @{};
}

- (NSDictionary *)verifyWithError:(NSError **)error {
  if (self.webLane) {
    NSDictionary *r = [self send:[self make:@"/sessions/folder" method:@"GET" body:nil] error:error];
    if (error && *error && ((NSError *)*error).code == 401) {
      return [self send:[self make:@"/organizations" method:@"GET" body:nil] error:error];
    }
    return r;
  }
  return [self send:[self make:@"/v1/sessions?limit=1" method:@"GET" body:nil] error:error];
}

- (NSArray<DevinOrg *> *)organizationsWithError:(NSError **)error {
  NSDictionary *obj = [self send:[self make:@"/organizations" method:@"GET" body:nil] error:error];
  NSArray *list = obj[@"organizations"] ?: obj[@"items"] ?: obj[@"orgs"];
  if (![list isKindOfClass:[NSArray class]]) {
    for (id v in obj.allValues) { if ([v isKindOfClass:[NSArray class]]) { list = v; break; } }
  }
  NSMutableArray *out = [NSMutableArray array];
  for (NSDictionary *o in list) {
    if (![o isKindOfClass:[NSDictionary class]]) continue;
    NSString *oid = o[@"org_id"] ?: o[@"id"];
    if (![oid isKindOfClass:[NSString class]] || oid.length == 0) continue;
    DevinOrg *org = [DevinOrg new];
    org.orgId = oid;
    org.name = o[@"name"] ?: o[@"display_name"] ?: oid;
    [out addObject:org];
  }
  return out;
}

// 网页版请求体：platform=web 决定走网页会话额度，缺了会被判成 API 调用而报 out_of_quota
+ (NSDictionary *)webBody:(NSString *)devinId prompt:(NSString *)prompt {
  return @{
    @"devin_id": devinId,
    @"user_message": prompt,
    @"snapshot_id": [NSNull null],
    @"username": @"user",
    @"additional_args": @{
      @"planning_mode": @"automatic",
      @"planner_type": @"fast",
      @"platform": @"web",
    },
  };
}

- (NSString *)startTask:(NSString *)prompt error:(NSError **)error {
  if (error) *error = [NSError errorWithDomain:@"devin" code:403 userInfo:@{NSLocalizedDescriptionKey: @"本版本禁用网页 agent 会话创建，仅支持模型直连"}];
  return nil;
}

- (NSDictionary *)detail:(NSString *)sid error:(NSError **)error {
  NSString *path = self.webLane
    ? [NSString stringWithFormat:@"/sessions/%@", sid]
    : [NSString stringWithFormat:@"/v1/sessions/%@", sid];
  return [self send:[self make:path method:@"GET" body:nil] error:error];
}

- (NSDictionary *)wait:(NSString *)sid timeout:(NSTimeInterval)timeout tick:(void (^)(NSDictionary *, NSInteger))tick {
  return [self acpTask:sid prompt:nil timeout:timeout tick:tick];
}

- (NSDictionary *)continueTask:(NSString *)sid prompt:(NSString *)prompt timeout:(NSTimeInterval)timeout tick:(void (^)(NSDictionary *, NSInteger))tick {
  if (!prompt.length) return DVFailure(nil, @"续发 prompt 不能为空", 400);
  return [self acpTask:sid prompt:prompt timeout:timeout tick:tick];
}

- (NSDictionary *)acpTask:(NSString *)sid prompt:(NSString *)prompt timeout:(NSTimeInterval)timeout tick:(void (^)(NSDictionary *, NSInteger))tick {
  if (!self.webLane) return DVFailure(nil, @"此回复链路仅支持 Devin 网页登录态", 400);
  if (!self.token.length || !self.org.length || !sid.length) return DVFailure(nil, @"缺少网页登录态、组织或 session ID", 401);
  double deadline = DVNow() + MAX(5, MIN(1800, timeout));
  // Bj/Uj in app-initial-DHE_PfKb.js resolves API_PROXY_URL ?? '/api'
  // against the web origin. Public HTML provides no override.
  NSURLComponents *url = [NSURLComponents componentsWithString:@"wss://app.devin.ai/api/acp/live"];
  url.queryItems = @[[NSURLQueryItem queryItemWithName:@"token" value:self.token], [NSURLQueryItem queryItemWithName:@"org_id" value:self.org]];
  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url.URL];
  request.timeoutInterval = MIN(30, MAX(5, timeout));
  [request setValue:@"https://app.devin.ai" forHTTPHeaderField:@"Origin"];
  NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
  config.timeoutIntervalForRequest = MIN(30, MAX(5, timeout));
  config.timeoutIntervalForResource = MAX(5, MIN(1800, timeout));
  NSURLSession *session = [NSURLSession sessionWithConfiguration:config];
  DVACPWire *wire = [DVACPWire new];
  wire.socket = [session webSocketTaskWithRequest:request];
  wire.socket.maximumMessageSize = 16 * 1024 * 1024;
  [wire.socket resume]; [wire receive];
  [wire send:@{@"jsonrpc": @"2.0", @"id": @1, @"method": @"initialize", @"params": @{
    @"protocolVersion": @2, @"clientInfo": @{@"name": @"devin2api-ios", @"version": @"1"},
    @"info": @{@"name": @"devin2api-ios", @"version": @"1"},
    @"clientCapabilities": @{@"fs": @{@"readTextFile": @NO, @"writeTextFile": @NO}, @"terminal": @NO, @"_meta": @{@"cognition.ai/ephemeralState": @YES}},
    @"capabilities": @{@"fs": @{@"readTextFile": @NO, @"writeTextFile": @NO}, @"terminal": @NO, @"_meta": @{@"cognition.ai/ephemeralState": @YES}}
  }}];
  DVACPState *acc = [DVACPState new]; acc.sid = sid;
  BOOL resumed = NO, promptDone = NO; double heartbeat = 0, serverHeartbeat = 0, terminalAt = 0, lastMessage = DVNow(); NSInteger count = 0;
  NSDictionary *result = nil;
  while (DVNow() < deadline) {
    double now = DVNow();
    if (now - heartbeat >= 5) {
      heartbeat = now; acc.state[@"_elapsed"] = @(MAX(0, timeout - (deadline - now)));
      acc.state[@"_idle"] = @(now - lastMessage);
      if (tick && (!prompt.length || resumed)) tick([acc snapshot], ++count);
    }
    if (resumed && now - serverHeartbeat >= 20) {
      serverHeartbeat = now;
      [wire send:@{@"jsonrpc": @"2.0", @"id": @((NSInteger)now + 100), @"method": @"_cognition.ai/session/heartbeat", @"params": @{@"sessionId": sid}}];
    }
    if (acc.state[@"_error"] && (!prompt.length || resumed)) { result = [acc snapshot]; break; }
    // Completion requires resume ACK (history is delivered before it), a real
    // terminal status, and a short drain window for the last text notification.
    NSString *status = [DVString(acc.state[@"status_enum"]) lowercaseString];
    BOOL terminal = [@[@"finished", @"blocked", @"failed", @"error", @"cancelled", @"canceled", @"expired", @"stopped", @"suspended", @"exit"] containsObject:status] || [DVString(acc.state[@"_outcome"]) isEqual:@"completed"] || ([DVString(acc.state[@"_turn"]) isEqual:@"waiting"] && acc.messages.count > 0);
    if (DVConversationCanFinish(resumed, prompt.length > 0, promptDone, terminal)) {
      if (!terminalAt) terminalAt = now;
      if (now - terminalAt >= 1) {
        result = [acc snapshot];
        if ([@[@"failed", @"error", @"cancelled", @"canceled", @"expired", @"stopped", @"suspended", @"exit"] containsObject:status]) result = DVFailure(result, @"Devin 会话以错误状态结束", 502);
        else if (!DVString(result[@"_assistant_text"]).length) result = DVFailure(result, @"Devin 已停止，但未返回助手文本", 502);
        break;
      }
    } else terminalAt = 0;
    id incoming = [wire next:MIN(0.5, MAX(0, deadline - now))];
    if (!incoming) continue;
    if ([incoming isKindOfClass:NSDictionary.class]) { result = DVFailure([acc snapshot], @"Devin ACP WebSocket 连接失败或断开，请检查网页登录态和网络", 502); break; }
    NSURLSessionWebSocketMessage *message = incoming;
    NSData *data = message.type == NSURLSessionWebSocketMessageTypeString ? [message.string dataUsingEncoding:NSUTF8StringEncoding] : message.data;
    id decoded = data ? [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingFragmentsAllowed error:NULL] : nil;
    [wire receive]; lastMessage = DVNow();
    if (![decoded isKindOfClass:NSDictionary.class]) { result = DVFailure([acc snapshot], @"Devin ACP 返回了无效 JSON-RPC 消息", 502); break; }
    NSDictionary *rpc = decoded; id rid = rpc[@"id"]; NSString *method = DVString(rpc[@"method"]);
    if ([rid isEqual:@1] && !method.length) {
      if (rpc[@"error"] || ![rpc[@"result"] isKindOfClass:NSDictionary.class]) { result = DVFailure([acc snapshot], @"Devin ACP initialize 被拒绝", 502); break; }
      acc.state[@"_phase"] = @"resume";
      [wire send:@{@"jsonrpc": @"2.0", @"id": @2, @"method": @"session/resume", @"params": @{@"sessionId": sid, @"cwd": @"/", @"mcpServers": @[], @"replayFrom": @{@"type": @"start"}}}];
    } else if ([rid isEqual:@2] && !method.length) {
      if (rpc[@"error"] || ![rpc[@"result"] isKindOfClass:NSDictionary.class]) { result = DVFailure([acc snapshot], @"Devin ACP session/resume 被拒绝（可能是权限或协议变化）", 502); break; }
      resumed = YES; acc.state[@"_phase"] = @"live";
      NSDictionary *meta = DVDict(DVDict(rpc[@"result"])[@"_meta"]);
      if ([DVDict(meta[@"cognition.ai/replay"])[@"hasMore"] isEqual:@YES]) { result = DVFailure([acc snapshot], @"Devin 回放超过单页上限，未续发消息", 502); break; }
      if (prompt.length) {
        // Resume replays the OLD turn before its ACK. Keep only its IDs as a
        // fence, clear text/status/errors, then send a new prompt on THIS socket.
        for (NSDictionary *m in acc.messages) [acc.historicalIDs addObject:m[@"id"]];
        [acc.messages removeAllObjects]; acc.anonymous++;
        for (NSString *key in @[@"_error", @"_outcome", @"_turn", @"status_enum", @"_assistant_text", @"_message_count"])
          [acc.state removeObjectForKey:key];
        acc.state[@"_phase"] = @"prompt";
        // n_(e,t,n) in app-initial-Pfy6rLTA.js: sessionId + text block prompt.
        [wire send:@{@"jsonrpc": @"2.0", @"id": @3, @"method": @"session/prompt",
          @"params": @{@"sessionId": sid, @"prompt": @[@{@"type": @"text", @"text": prompt}]}}];
      } else [acc meta:meta];
    } else if ([rid isEqual:@3] && !method.length && prompt.length) {
      if (rpc[@"error"] || ![rpc[@"result"] isKindOfClass:NSDictionary.class]) {
        result = DVFailure([acc snapshot], @"Devin ACP session/prompt 被拒绝；未自动重发以避免重复消息", 502); break;
      }
      promptDone = YES;
      // Prompt response is the per-turn completion fence (ko in web JS).
      // An old session waiting/completed snapshot alone must never finish it.
      if (DVString(DVDict(rpc[@"result"])[@"stopReason"]).length) acc.state[@"_turn"] = @"waiting";
    } else if ([method isEqual:@"session/update"]) {
      [acc update:DVDict(rpc[@"params"])];
    } else if ([method isEqual:@"ext/notification"] && [DVString(DVDict(rpc[@"params"])[@"method"]) isEqual:@"_cognition.ai/session_update_batch"]) {
      NSDictionary *batch = DVDict(DVDict(rpc[@"params"])[@"params"]);
      for (id item in DVArray(batch[@"updates"])) [acc update:DVDict(item)];
    } else if ([method isEqual:@"session/request_permission"] && rid && rid != NSNull.null) {
      [wire send:@{@"jsonrpc": @"2.0", @"id": rid, @"result": @{@"outcome": @{@"outcome": @"cancelled"}}}];
    } else if ([method isEqual:@"_cognition.ai/session/heartbeat"]) {
      NSDictionary *p = DVDict(rpc[@"params"]);
      if ([DVString(p[@"sessionId"]) isEqual:sid]) {
        NSDictionary *turn = DVDict(p[@"turn"]);
        NSString *kind = DVString(turn[@"kind"]); if (kind.length) acc.state[@"_turn"] = kind;
      }
    } else if (method.length && rid && rid != NSNull.null) {
      // A local API cannot interactively approve tools or grant filesystem access.
      [wire send:@{@"jsonrpc": @"2.0", @"id": rid, @"error": @{@"code": @(-32601), @"message": @"Interactive client requests are unavailable"}}];
    }
    if (tick && (!prompt.length || resumed)) tick([acc snapshot], ++count);
  }
  if (!result) result = DVFailure([acc snapshot], @"等待 Devin 真实助手回复超时，请在 App 日志查看 ACP 阶段、心跳和更新计数", 504);
  [wire.socket cancelWithCloseCode:NSURLSessionWebSocketCloseCodeNormalClosure reason:nil];
  [session invalidateAndCancel];
  if (tick) tick(result, ++count);
  return result;
}

+ (NSString *)statusOf:(NSDictionary *)d {
  if (![d isKindOfClass:NSDictionary.class]) return @"";
  for (NSString *key in @[@"status_enum", @"status", @"state"]) {
    NSString *v = DVString(d[key]); if (v.length) return v;
  }
  return @"";
}

+ (BOOL)isTerminal:(NSDictionary *)d {
  if (![d isKindOfClass:NSDictionary.class]) return NO;
  if ([d[@"_error"] isKindOfClass:NSDictionary.class]) return YES;
  NSString *status = [[self statusOf:d] lowercaseString];
  return [@[@"finished", @"blocked", @"failed", @"error", @"cancelled", @"canceled", @"expired", @"stopped", @"suspended", @"exit"] containsObject:status] || [DVString(d[@"_outcome"]) isEqual:@"completed"] || ([DVString(d[@"_turn"]) isEqual:@"waiting"] && [self allTextOf:d].length > 0);
}

+ (NSString *)textOf:(NSDictionary *)d { return [self allTextOf:d]; }

+ (NSString *)allTextOf:(NSDictionary *)d {
  if (![d isKindOfClass:NSDictionary.class]) return @"";
  if ([d[@"_assistant_text"] isKindOfClass:NSString.class]) return d[@"_assistant_text"];
  // Strict role filtering for any diagnostic REST payload. Never stringify an
  // arbitrary object or return status, thought, tool, or user text as assistant.
  NSMutableArray *parts = [NSMutableArray array];
  for (id raw in DVArray(d[@"messages"])) {
    NSDictionary *m = DVDict(raw);
    if (![DVString(m[@"role"]) isEqual:@"assistant"]) continue;
    NSString *text = DVString(m[@"content"]);
    if (!text.length) text = DVText(m[@"content"]);
    if (text.length) [parts addObject:text];
  }
  return [parts componentsJoinedByString:@"\n\n"];
}

+ (NSString *)friendlyError:(NSString *)msg status:(NSInteger)code {
  NSString *m = msg.lowercaseString;
  if ([m containsString:@"out_of_quota"] || [m containsString:@"out of quota"]) {
    return @"Devin 组织额度不足（out_of_quota）：该组织已用完 ACU，请到 app.devin.ai 查看用量或升级订阅；若有其它组织可在首页切换";
  }
  if ([m containsString:@"billing"]) return [@"Devin 计费异常：" stringByAppendingString:msg];
  if (code == 401 || code == 403) return [NSString stringWithFormat:@"凭据被拒绝（HTTP %ld）：%@", (long)code, msg];
  return [NSString stringWithFormat:@"上游 %ld：%@", (long)code, msg];
}

+ (NSString *)pretty:(NSDictionary *)o {
  NSData *d = [NSJSONSerialization dataWithJSONObject:o options:NSJSONWritingPrettyPrinted error:NULL];
  if (!d) return @"";
  NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"";
  return s.length > 4000 ? [s substringToIndex:4000] : s;
}

@end
