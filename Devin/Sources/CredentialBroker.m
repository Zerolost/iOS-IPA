#import "CredentialBroker.h"
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#import <dlfcn.h>
#import <stdlib.h>
#import <objc/runtime.h>
#import <math.h>

NSString *const DVCredentialStateChanged = @"devin.credentialStateChanged";
static NSString *CBString(id x) { return [x isKindOfClass:NSString.class] ? x : @""; }
static NSString *CBBase64URL(NSData *data) {
  return [[[[data base64EncodedStringWithOptions:0] stringByReplacingOccurrencesOfString:@"+" withString:@"-"] stringByReplacingOccurrencesOfString:@"/" withString:@"_"] stringByReplacingOccurrencesOfString:@"=" withString:@""];
}
static NSData *CBSHA(NSData *data) {
  unsigned char digest[CC_SHA256_DIGEST_LENGTH]; CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
  return [NSData dataWithBytes:digest length:sizeof(digest)];
}
static NSString *CBBinding(void) {
  return CBBase64URL(CBSHA([[NSString stringWithFormat:@"%@\n%@", AuthStore.shared.webToken, AuthStore.shared.orgId] dataUsingEncoding:NSUTF8StringEncoding]));
}
static NSString *CBRandom(void) { unsigned char b[32]; arc4random_buf(b, sizeof(b)); return CBBase64URL([NSData dataWithBytes:b length:sizeof(b)]); }
static BOOL CBWebURL(NSURL *url) {
  return [url.scheme.lowercaseString isEqualToString:@"https"] && [url.host.lowercaseString isEqualToString:@"app.devin.ai"] && (!url.port || url.port.integerValue == 443) && !url.user && !url.password;
}
static BOOL CBJWT(NSString *token) {
  if (!token.length || token.length > 16384) return NO;
  NSArray *parts = [token componentsSeparatedByString:@"."];
  NSCharacterSet *bad = [[NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"] invertedSet];
  if (parts.count != 3) return NO;
  for (NSString *p in parts) if (!p.length || [p rangeOfCharacterFromSet:bad].location != NSNotFound) return NO;
  NSString *payload = [[parts[1] stringByReplacingOccurrencesOfString:@"-" withString:@"+"] stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
  while (payload.length % 4) payload = [payload stringByAppendingString:@"="];
  NSData *bytes = [[NSData alloc] initWithBase64EncodedString:payload options:0];
  id json = bytes ? [NSJSONSerialization JSONObjectWithData:bytes options:0 error:NULL] : nil;
  if (![json isKindOfClass:NSDictionary.class]) return NO;
  id exp = json[@"exp"];
  return !exp || ([exp isKindOfClass:NSNumber.class] && [exp doubleValue] > NSDate.date.timeIntervalSince1970 + 30);
}
static void *CBSecurity(void) { static void *h; static dispatch_once_t once; dispatch_once(&once, ^{ h = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW); }); return h; }
static id CBKey(const char *name) { void *h = CBSecurity(); CFTypeRef *p = h ? dlsym(h, name) : NULL; return p ? (__bridge id)*p : nil; }
static NSMutableDictionary *CBQuery(void) {
  id cls = CBKey("kSecClass"), generic = CBKey("kSecClassGenericPassword"), service = CBKey("kSecAttrService"), account = CBKey("kSecAttrAccount");
  if (!cls || !generic || !service || !account) return nil;
  return [@{cls:generic, service:@"com.zerolost.devinapp.cli-pkce", account:@"direct-session-v1"} mutableCopy];
}
static NSDictionary *CBRead(void) {
  NSMutableDictionary *query = CBQuery();
  OSStatus (*copy)(CFDictionaryRef, CFTypeRef *) = CBSecurity() ? dlsym(CBSecurity(), "SecItemCopyMatching") : NULL;
  id ret = CBKey("kSecReturnData"), limit = CBKey("kSecMatchLimit"), one = CBKey("kSecMatchLimitOne");
  if (!query || !copy || !ret || !limit || !one) return nil;
  query[ret] = @YES; query[limit] = one;
  CFTypeRef raw = NULL; OSStatus status = copy((__bridge CFDictionaryRef)query, &raw);
  id data = raw ? CFBridgingRelease(raw) : nil;
  if (status != errSecSuccess || ![data isKindOfClass:NSData.class]) return nil;
  id record = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
  return [record isKindOfClass:NSDictionary.class] && CBString(record[@"token"]).length && [record[@"kind"] isEqualToString:@"cli-raw-jwt-v1"] ? record : nil;
}
static BOOL CBDeleteLegacy(void) {
  NSDictionary *query = CBQuery();
  OSStatus (*remove)(CFDictionaryRef) = CBSecurity() ? dlsym(CBSecurity(), "SecItemDelete") : NULL;
  if (!query || !remove) return NO;
  OSStatus status = remove((__bridge CFDictionaryRef)query);
  return status == errSecSuccess || status == errSecItemNotFound;
}
static void CBMigrate(void) {
  @synchronized (AuthStore.class) {
    NSDictionary *legacy = CBRead();
    if (legacy && [AccountPool.shared migrateLegacyCredential:legacy webToken:AuthStore.shared.webToken organizationID:AuthStore.shared.orgId error:NULL]) CBDeleteLegacy();
  }
}
static NSMutableDictionary *CBWebQuery(void) {
  NSMutableDictionary *query = CBQuery();
  if (query) query[CBKey("kSecAttrAccount")] = @"current-web-v1";
  return query;
}
static BOOL CBWriteWeb(NSString *token) {
  NSMutableDictionary *query = CBWebQuery();
  OSStatus (*add)(CFDictionaryRef, CFTypeRef *) = CBSecurity() ? dlsym(CBSecurity(), "SecItemAdd") : NULL;
  OSStatus (*update)(CFDictionaryRef, CFDictionaryRef) = CBSecurity() ? dlsym(CBSecurity(), "SecItemUpdate") : NULL;
  id value = CBKey("kSecValueData"), access = CBKey("kSecAttrAccessible"), device = CBKey("kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly");
  if (!query || !add || !update || !value || !access || !device) return NO;
  NSDictionary *attrs = @{value:[token dataUsingEncoding:NSUTF8StringEncoding], access:device};
  OSStatus result = update((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)attrs);
  if (result == errSecItemNotFound) { [query addEntriesFromDictionary:attrs]; result = add((__bridge CFDictionaryRef)query, NULL); }
  return result == errSecSuccess;
}
static NSString *CBReadWeb(void) {
  NSMutableDictionary *query = CBWebQuery();
  OSStatus (*copy)(CFDictionaryRef, CFTypeRef *) = CBSecurity() ? dlsym(CBSecurity(), "SecItemCopyMatching") : NULL;
  id ret = CBKey("kSecReturnData"), limit = CBKey("kSecMatchLimit"), one = CBKey("kSecMatchLimitOne");
  if (!query || !copy || !ret || !limit || !one) return nil;
  query[ret] = @YES; query[limit] = one;
  CFTypeRef raw = NULL; OSStatus result = copy((__bridge CFDictionaryRef)query, &raw);
  id data = raw ? CFBridgingRelease(raw) : nil;
  return result == errSecSuccess && [data isKindOfClass:NSData.class] ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
}
static NSString *CBWebMemory;
static BOOL CBWebMemorySet;

@implementation AuthStore (DirectCredentials)
+ (void)load {
  method_exchangeImplementations(class_getInstanceMethod(self, @selector(webToken)), class_getInstanceMethod(self, @selector(cb_secureWebToken)));
  method_exchangeImplementations(class_getInstanceMethod(self, @selector(setWebToken:)), class_getInstanceMethod(self, @selector(cb_setSecureWebToken:)));
}
- (NSString *)cb_secureWebToken {
  @synchronized (AuthStore.class) {
    if (CBWebMemorySet) {
      if (CBWriteWeb(CBWebMemory)) { [NSUserDefaults.standardUserDefaults removeObjectForKey:@"devin.webToken"]; CBWebMemorySet = NO; CBWebMemory = nil; }
      else return CBWebMemory ?: @"";
    }
    NSString *secure = CBReadWeb();
    NSString *legacy = [NSUserDefaults.standardUserDefaults stringForKey:@"devin.webToken"];
    if (secure != nil) { if (legacy) [NSUserDefaults.standardUserDefaults removeObjectForKey:@"devin.webToken"]; return secure; }
    if (legacy.length) {
      if (CBWriteWeb(legacy)) [NSUserDefaults.standardUserDefaults removeObjectForKey:@"devin.webToken"];
      return legacy;
    }
    return @"";
  }
}
- (void)cb_setSecureWebToken:(NSString *)value {
  @synchronized (AuthStore.class) {
    NSString *token = CBString(value);
    if (CBWriteWeb(token)) { CBWebMemorySet = NO; CBWebMemory = nil; }
    else { CBWebMemory = [token copy]; CBWebMemorySet = YES; }
    [NSUserDefaults.standardUserDefaults removeObjectForKey:@"devin.webToken"];
  }
  dispatch_async(dispatch_get_main_queue(), ^{ [NSNotificationCenter.defaultCenter postNotificationName:kDevinAuthChanged object:nil]; });
}
- (NSString *)directCLITokenWithError:(NSError **)error {
  CBMigrate();
  return [AccountPool.shared legacyCompatibleTokenWithError:error];
}
- (BOOL)hasDirectCredential { return [self directCLITokenWithError:NULL] != nil; }
- (void)clearDirectCredential {
  if (!NSThread.isMainThread) { dispatch_async(dispatch_get_main_queue(), ^{ [self clearDirectCredential]; }); return; }
  [CredentialBroker.shared cancel];
  CBMigrate();
  NSString *accountID = [AccountPool.shared accountIDForWebBinding:CBBinding()];
  if (accountID) [AccountPool.shared removeAccount:accountID error:NULL];
  [NSNotificationCenter.defaultCenter postNotificationName:DVCredentialStateChanged object:nil];
}
@end

@interface CredentialBroker () <NSURLSessionDataDelegate>
@property (nonatomic) DVCredentialState state;
@property (nonatomic, copy) NSString *statusText;
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSURLSessionDataTask *task;
@property (nonatomic, strong) NSMutableData *responseBytes;
@property (nonatomic, copy) void (^responseBlock)(NSDictionary *, NSInteger);
@property (nonatomic) NSInteger responseStatus;
@property (nonatomic, copy) NSString *verifier;
@property (nonatomic, copy) NSString *stateNonce;
@property (nonatomic, copy) NSString *attemptFingerprint;
@property (nonatomic, copy) NSString *completedFingerprint;
@property (nonatomic) NSUInteger generation;
@property (nonatomic) BOOL started;
@end

@implementation CredentialBroker
+ (instancetype)shared { static CredentialBroker *s; static dispatch_once_t once; dispatch_once(&once, ^{ s = [CredentialBroker new]; }); return s; }
- (instancetype)init { if ((self = [super init])) { _state = DVCredentialWaiting; _statusText = @"等待网页登录及组织"; } return self; }
- (void)setSafeState:(DVCredentialState)state text:(NSString *)text {
  self.state = state; self.statusText = text;
  if (self.onState) self.onState(state, text);
  [NSNotificationCenter.defaultCenter postNotificationName:DVCredentialStateChanged object:nil];
}
- (void)startAutomatic {
  if (!NSThread.isMainThread) { dispatch_async(dispatch_get_main_queue(), ^{ [self startAutomatic]; }); return; }
  if (!self.started) {
    self.started = YES;
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(authChanged:) name:kDevinAuthChanged object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(authChanged:) name:UIApplicationDidBecomeActiveNotification object:nil];
  }
  [self consider:NO];
}
- (void)authChanged:(NSNotification *)notification { if (NSThread.isMainThread) [self consider:NO]; else dispatch_async(dispatch_get_main_queue(), ^{ [self consider:NO]; }); }
- (void)enableDirect { dispatch_async(dispatch_get_main_queue(), ^{ [self consider:YES]; }); }
- (void)cancel {
  if (!NSThread.isMainThread) { dispatch_async(dispatch_get_main_queue(), ^{ [self cancel]; }); return; }
  self.generation++; [self.task cancel]; self.task = nil;
  self.responseBlock = nil; self.responseBytes = nil;
  [self.session invalidateAndCancel]; self.session = nil;
  self.verifier = nil; self.stateNonce = nil; self.attemptFingerprint = nil;
  [self setSafeState:DVCredentialWaiting text:@"直连授权已取消 / 未启用"];
}
- (void)fail:(NSString *)safe generation:(NSUInteger)generation {
  if (generation != self.generation) return;
  self.verifier = nil; self.stateNonce = nil; self.task = nil; self.responseBlock = nil; self.responseBytes = nil;
  [self.session finishTasksAndInvalidate]; self.session = nil;
  [self setSafeState:DVCredentialFailed text:safe];
}
- (void)consider:(BOOL)force {
  CBMigrate();
  NSString *web = AuthStore.shared.webToken, *org = AuthStore.shared.orgId;
  if (!web.length || !org.length) { if (self.task) [self cancel]; [self setSafeState:DVCredentialWaiting text:@"等待网页登录及组织"]; return; }
  NSString *fp = CBBinding();
  if (self.task && [self.attemptFingerprint isEqualToString:fp]) return;
  if (self.task) [self cancel];
  NSString *savedID = [AccountPool.shared accountIDForWebBinding:fp];
  if (!force && savedID.length && ![savedID isEqual:@"legacy-single-v1"]) {
    NSDictionary *saved = nil;
    for (NSDictionary *item in AccountPool.shared.snapshot) if ([item[@"accountID"] isEqual:savedID]) saved = item;
    if ([saved[@"needsLogin"] boolValue]) [self setSafeState:DVCredentialWaiting text:@"当前账号需要重新网页登录；其他已保存账号仍可使用"];
    else [self setSafeState:DVCredentialReady text:@"当前账号已加入账号池"];
    return;
  }
  if (!force && [self.completedFingerprint isEqualToString:fp]) return;
  [self cancel]; self.attemptFingerprint = fp; self.completedFingerprint = fp;
  self.verifier = CBRandom(); self.stateNonce = CBRandom();
  NSUInteger generation = self.generation; NSString *nonce = self.stateNonce;
  NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
  config.HTTPCookieStorage = nil; config.URLCache = nil; config.URLCredentialStorage = nil;
  config.timeoutIntervalForRequest = 30; config.timeoutIntervalForResource = 60;
  self.session = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:NSOperationQueue.mainQueue];
  [self setSafeState:DVCredentialAuthorizing text:@"正在请求 CLI PKCE 授权"];
  NSString *challenge = CBBase64URL(CBSHA([self.verifier dataUsingEncoding:NSASCIIStringEncoding]));
  [self postPath:@"/api/auth/cli/authorize" body:@{@"code_challenge":challenge, @"code_challenge_method":@"S256", @"redirect_uri":@"devin://oauth/callback", @"client_id":@"devin-cli"} web:web org:org completion:^(NSDictionary *json, NSInteger status) {
    if (generation != self.generation || ![self.stateNonce isEqualToString:nonce]) return;
    if (![fp isEqualToString:CBBinding()]) { [self cancel]; return; }
    NSString *code = CBString(json[@"code"]);
    if (status != 200 || !code.length || code.length > 8192) { [self fail:@"CLI 授权失败，请重新登录或手动重试" generation:generation]; return; }
    NSString *verifier = self.verifier;
    self.verifier = nil; self.stateNonce = nil;
    [self setSafeState:DVCredentialExchanging text:@"正在交换 CLI 凭据"];
    [self postPath:@"/api/auth/cli/token" body:@{@"code":code, @"code_verifier":verifier} web:nil org:nil completion:^(NSDictionary *result, NSInteger tokenStatus) {
      if (generation != self.generation) return;
      if (![fp isEqualToString:CBBinding()]) { [self cancel]; return; }
      NSString *token = CBString(result[@"token"]), *host = CBString(result[@"webapp_host"]);
      BOOL validHost = !host.length || [host isEqualToString:@"app.devin.ai"] || CBWebURL([NSURL URLWithString:host]);
      if (tokenStatus != 200 || !CBJWT(token) || !validHost) { [self fail:@"CLI 凭据响应无效，未保存" generation:generation]; return; }
      [self requestPath:@"/api/users/current-membership" method:@"GET" body:nil web:web org:org completion:^(NSDictionary *membership, NSInteger membershipStatus) {
        if (generation != self.generation) return;
        if (![fp isEqualToString:CBBinding()]) { [self cancel]; return; }
        NSError *saveError = nil;
        NSString *accountID = membershipStatus == 200 ? [AccountPool.shared upsertCLIToken:token webToken:web organizationID:org membership:membership error:&saveError] : nil;
        if (!accountID) { [self fail:saveError ? saveError.localizedDescription : @"稳定身份校验失败，原账号保留；请重新登录" generation:generation]; return; }
        [self.session finishTasksAndInvalidate]; self.session = nil;
        [self setSafeState:DVCredentialReady text:@"账号已加入账号池 · 可切换网页登录添加下一账号"];
      }];
    }];
  }];
}
- (void)postPath:(NSString *)path body:(NSDictionary *)body web:(NSString *)web org:(NSString *)org completion:(void (^)(NSDictionary *, NSInteger))done {
  [self requestPath:path method:@"POST" body:body web:web org:org completion:done];
}
- (void)requestPath:(NSString *)path method:(NSString *)method body:(NSDictionary *)body web:(NSString *)web org:(NSString *)org completion:(void (^)(NSDictionary *, NSInteger))done {
  NSURL *url = [NSURL URLWithString:[@"https://app.devin.ai" stringByAppendingString:path]];
  BOOL allowed = ([method isEqual:@"GET"] && [path isEqual:@"/api/users/current-membership"]) || ([method isEqual:@"POST"] && [@[@"/api/auth/cli/authorize", @"/api/auth/cli/token"] containsObject:path]);
  if (!CBWebURL(url) || !allowed) { done(@{}, 0); return; }
  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
  request.HTTPMethod = method; request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData; request.HTTPShouldHandleCookies = NO;
  [request setValue:@"web" forHTTPHeaderField:@"x-cog-client"];
  [request setValue:@"https://app.devin.ai" forHTTPHeaderField:@"Origin"];
  [request setValue:@"https://app.devin.ai/" forHTTPHeaderField:@"Referer"];
  [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
  [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
  if (web.length) [request setValue:[@"Bearer " stringByAppendingString:web] forHTTPHeaderField:@"Authorization"];
  if (org.length) [request setValue:org forHTTPHeaderField:@"x-cog-org-id"];
  request.HTTPBody = body ? [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL] : nil;
  self.responseBlock = done; self.responseBytes = [NSMutableData data]; self.responseStatus = 0;
  self.task = [self.session dataTaskWithRequest:request]; [self.task resume];
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))done {
  if (task != self.task || !CBWebURL(response.URL)) { done(NSURLSessionResponseCancel); return; }
  self.responseStatus = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
  done(response.expectedContentLength > 65536 ? NSURLSessionResponseCancel : NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
  if (task != self.task) return;
  if (data.length > 65536 - self.responseBytes.length) { [task cancel]; return; }
  [self.responseBytes appendData:data];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
  if (task != self.task) return;
  void (^done)(NSDictionary *, NSInteger) = self.responseBlock;
  NSInteger status = error ? 0 : self.responseStatus;
  id json = !error ? [NSJSONSerialization JSONObjectWithData:self.responseBytes options:0 error:NULL] : nil;
  self.responseBlock = nil; self.responseBytes = nil; self.task = nil;
  if (done) done([json isKindOfClass:NSDictionary.class] ? json : @{}, status);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))done { done(nil); }
@end
