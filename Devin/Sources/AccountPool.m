#include <math.h>
#include <stdbool.h>
#include <stddef.h>

#define AP_MIN_KEEPALIVE 300.0

typedef struct {
  bool enabled;
  bool needsLogin;
  bool keepAliveBlocked;
  unsigned inflight;
  double expiresAt;
  double cooldownUntil;
} APPolicy;

static bool APAvailable(APPolicy p, bool modelBlocked, double now, unsigned limit, bool maintenance) {
  return p.enabled && !p.needsLogin && !modelBlocked && p.inflight < limit &&
    (!p.expiresAt || p.expiresAt > now + 30) && p.cooldownUntil <= now &&
    (!maintenance || (!p.keepAliveBlocked && p.inflight == 0));
}

static size_t APNextIndex(size_t cursor, size_t step, size_t count) {
  return count ? (cursor % count + step % count) % count : 0;
}

static bool APFinish(APPolicy *p, bool *released, bool success, int status, int code, double now, double cooldown) {
  if (*released) return false;
  *released = true;
  if (p->inflight) p->inflight--;
  if (status == 499) return true;
  if (status == 401 || code == 16) p->needsLogin = true;
  else if (status == 429 || code == 8) {
    double delay = isfinite(cooldown) && cooldown > 0 ? fmin(cooldown, 86400) : 60;
    p->cooldownUntil = fmax(p->cooldownUntil, now + fmax(5, delay));
    p->keepAliveBlocked = true;
  } else if (!success && (status == 0 || status >= 500) && code != 7) {
    p->cooldownUntil = fmax(p->cooldownUntil, now + 15);
  }
  return true;
}

static bool APKeepAliveAllowed(bool authorized, bool requested, bool foreground, bool audio, bool busy, double now, double last) {
  return authorized && requested && (foreground || audio) && !busy && now - last >= AP_MIN_KEEPALIVE;
}

#ifndef DV_ACCOUNT_POLICY_TEST
#import "AccountPool.h"
#import <UIKit/UIKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>
#import <dlfcn.h>

NSString *const DVAccountPoolDidChange = @"devin.accountPoolDidChange";
static NSString *APString(id x) { return [x isKindOfClass:NSString.class] ? x : @""; }
static NSError *APError(NSInteger code, NSString *text) { return [NSError errorWithDomain:@"AccountPool" code:code userInfo:@{NSLocalizedDescriptionKey:text}]; }
static BOOL APField(NSString *s) {
  NSCharacterSet *bad = [[NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_:-."] invertedSet];
  return s.length && s.length <= 256 && [s rangeOfCharacterFromSet:bad].location == NSNotFound;
}
static NSString *APHash(NSData *bytes) {
  unsigned char digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(bytes.bytes, (CC_LONG)bytes.length, digest);
  NSMutableString *s = [NSMutableString string];
  for (NSUInteger i = 0; i < sizeof(digest); i++) [s appendFormat:@"%02x", digest[i]];
  return s;
}
static NSString *APBinding(NSString *web, NSString *org) {
  NSData *data = [[NSString stringWithFormat:@"%@\n%@", web, org] dataUsingEncoding:NSUTF8StringEncoding];
  unsigned char digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
  NSString *s = [[NSData dataWithBytes:digest length:sizeof(digest)] base64EncodedStringWithOptions:0];
  return [[[s stringByReplacingOccurrencesOfString:@"+" withString:@"-"] stringByReplacingOccurrencesOfString:@"/" withString:@"_"] stringByReplacingOccurrencesOfString:@"=" withString:@""];
}
static NSDictionary *APClaims(NSString *token) {
  if (!token.length || token.length > 16384) return nil;
  NSArray *parts = [token componentsSeparatedByString:@"."];
  NSCharacterSet *bad = [[NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"] invertedSet];
  if (parts.count != 3) return nil;
  for (NSString *part in parts) if (!part.length || [part rangeOfCharacterFromSet:bad].location != NSNotFound) return nil;
  NSString *s = [[parts[1] stringByReplacingOccurrencesOfString:@"-" withString:@"+"] stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
  while (s.length % 4) s = [s stringByAppendingString:@"="];
  NSData *data = [[NSData alloc] initWithBase64EncodedString:s options:0];
  id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
  if (![json isKindOfClass:NSDictionary.class]) return nil;
  id exp = json[@"exp"];
  if (exp && (![exp isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)exp) == CFBooleanGetTypeID() || !isfinite([exp doubleValue]) || [exp doubleValue] <= 0)) return nil;
  return json;
}
static void *APSecurity(void) {
  static void *handle; static dispatch_once_t once;
  dispatch_once(&once, ^{ handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW); });
  return handle;
}
static id APKey(const char *name) { CFTypeRef *p = APSecurity() ? dlsym(APSecurity(), name) : NULL; return p ? (__bridge id)*p : nil; }
static NSMutableDictionary *APQuery(NSString *accountID) {
  id cls = APKey("kSecClass"), generic = APKey("kSecClassGenericPassword"), service = APKey("kSecAttrService"), account = APKey("kSecAttrAccount");
  if (!cls || !generic || !service || !account) return nil;
  return [@{cls:generic, service:@"com.zerolost.devinapp.account-pool.v1", account:accountID} mutableCopy];
}
static NSDictionary *APRead(NSString *accountID) {
  NSMutableDictionary *query = APQuery(accountID);
  OSStatus (*copy)(CFDictionaryRef, CFTypeRef *) = APSecurity() ? dlsym(APSecurity(), "SecItemCopyMatching") : NULL;
  id ret = APKey("kSecReturnData"), limit = APKey("kSecMatchLimit"), one = APKey("kSecMatchLimitOne");
  if (!query || !copy || !ret || !limit || !one) return nil;
  query[ret] = @YES; query[limit] = one;
  CFTypeRef raw = NULL; OSStatus result = copy((__bridge CFDictionaryRef)query, &raw);
  id bytes = raw ? CFBridgingRelease(raw) : nil;
  if (result != errSecSuccess || ![bytes isKindOfClass:NSData.class]) return nil;
  id json = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:NULL];
  return [json isKindOfClass:NSDictionary.class] ? json : nil;
}
static BOOL APWrite(NSString *accountID, NSDictionary *record) {
  NSMutableDictionary *query = APQuery(accountID);
  OSStatus (*add)(CFDictionaryRef, CFTypeRef *) = APSecurity() ? dlsym(APSecurity(), "SecItemAdd") : NULL;
  OSStatus (*update)(CFDictionaryRef, CFDictionaryRef) = APSecurity() ? dlsym(APSecurity(), "SecItemUpdate") : NULL;
  id value = APKey("kSecValueData"), access = APKey("kSecAttrAccessible"), device = APKey("kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly");
  if (!query || !add || !update || !value || !access || !device) return NO;
  NSData *data = [NSJSONSerialization dataWithJSONObject:record options:0 error:NULL];
  if (!data) return NO;
  NSDictionary *attrs = @{value:data, access:device};
  OSStatus result = update((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)attrs);
  if (result == errSecItemNotFound) { [query addEntriesFromDictionary:attrs]; result = add((__bridge CFDictionaryRef)query, NULL); }
  return result == errSecSuccess;
}
static BOOL APDelete(NSString *accountID) {
  NSDictionary *query = APQuery(accountID);
  OSStatus (*remove)(CFDictionaryRef) = APSecurity() ? dlsym(APSecurity(), "SecItemDelete") : NULL;
  if (!query || !remove) return NO;
  OSStatus result = remove((__bridge CFDictionaryRef)query);
  return result == errSecSuccess || result == errSecItemNotFound;
}

@interface DVAccountLease ()
@property (nonatomic, readwrite, copy) NSString *accountID;
@property (nonatomic, readwrite, copy) NSString *token;
@property (nonatomic, readwrite, copy) NSString *model;
@property (nonatomic, copy) NSString *leaseID;
@property (nonatomic, copy) NSString *revision;
@property (nonatomic) BOOL released;
@property (nonatomic) BOOL maintenance;
- (instancetype)initPrivate;
@end
@implementation DVAccountLease
- (instancetype)initPrivate { return [super init]; }
- (NSString *)description { return @"<DVAccountLease private>"; }
- (NSString *)debugDescription { return self.description; }
@end

@interface AccountPool () <NSURLSessionDataDelegate>
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *records;
@property (nonatomic, strong) NSMutableDictionary<NSString *, DVAccountLease *> *leases;
@property (nonatomic, strong) NSURL *metadataURL;
@property (nonatomic) NSUInteger cursor;
@property (nonatomic) NSUInteger maintenanceCursor;
@property (nonatomic) NSUInteger inflightLimit;
@property (nonatomic) BOOL storageFailed;
@property (nonatomic) BOOL metadataInvalid;
@property (nonatomic) BOOL legacyMigrated;
@property (nonatomic) BOOL keepAliveAuthorized;
@property (nonatomic) BOOL keepAliveRequested;
@property (nonatomic) BOOL foreground;
@property (nonatomic) BOOL audioActive;
@property (nonatomic) NSTimeInterval lastKeepAlive;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) NSURLSession *checkSession;
@property (nonatomic, strong) NSURLSessionDataTask *checkTask;
@property (nonatomic, strong) DVAccountLease *checkLease;
@property (nonatomic, strong) NSMutableData *checkBytes;
@property (nonatomic) NSInteger checkStatus;
@property (nonatomic) NSTimeInterval retryAfter;
@property (nonatomic) NSTimeInterval checkStarted;
@end

@implementation AccountPool
+ (instancetype)shared {
  static AccountPool *pool; static dispatch_once_t once;
  dispatch_once(&once, ^{ pool = [AccountPool new]; });
  return pool;
}
- (instancetype)init {
  if ((self = [super init])) {
    _records = [NSMutableArray array]; _leases = [NSMutableDictionary dictionary]; _inflightLimit = 1;
    NSURL *base = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    _metadataURL = [[base URLByAppendingPathComponent:@"DevinAccounts" isDirectory:YES] URLByAppendingPathComponent:@"accounts-v1.json"];
    NSData *data = [NSData dataWithContentsOfURL:_metadataURL];
    id root = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    if (data && (![root isKindOfClass:NSDictionary.class] || [root[@"version"] integerValue] != 1 || ![root[@"accounts"] isKindOfClass:NSArray.class])) _storageFailed = YES;
    if (!data && [NSFileManager.defaultManager fileExistsAtPath:_metadataURL.path]) _storageFailed = YES;
    if (!_storageFailed && root) {
      _legacyMigrated = [root[@"legacyMigrated"] isKindOfClass:NSNumber.class] && [root[@"legacyMigrated"] boolValue];
      NSMutableSet *seen = [NSMutableSet set];
      for (id item in root[@"accounts"]) {
        if (![item isKindOfClass:NSDictionary.class] || !APField(APString(item[@"accountID"])) || ![item[@"blockedModels"] isKindOfClass:NSArray.class] || [seen containsObject:item[@"accountID"]]) { _storageFailed = YES; break; }
        BOOL valid = YES;
        for (NSString *key in @[@"enabled", @"needsLogin", @"keepAliveBlocked", @"expiresAt", @"cooldownUntil"]) if (![item[key] isKindOfClass:NSNumber.class] || !isfinite([item[key] doubleValue])) valid = NO;
        for (NSString *key in @[@"name", @"identitySource", @"revision"]) if (![item[key] isKindOfClass:NSString.class]) valid = NO;
        for (id model in item[@"blockedModels"]) if (!APField(APString(model))) valid = NO;
        if (!valid) { _storageFailed = YES; break; }
        [seen addObject:item[@"accountID"]];
        NSMutableDictionary *record = [[self publicRecord:item] mutableCopy];
        record[@"inflight"] = @0;
        [_records addObject:record];
      }
    }
    _metadataInvalid = _storageFailed;
    dispatch_async(dispatch_get_main_queue(), ^{
      self.foreground = UIApplication.sharedApplication.applicationState != UIApplicationStateBackground;
      [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(becameActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
      [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(enteredBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
    });
  }
  return self;
}
- (NSDictionary *)publicRecord:(NSDictionary *)record {
  NSMutableDictionary *safe = [NSMutableDictionary dictionary];
  for (NSString *key in @[@"accountID", @"name", @"userID", @"organizationID", @"providerAccountID", @"identitySource", @"revision", @"enabled", @"needsLogin", @"keepAliveBlocked", @"expiresAt", @"cooldownUntil", @"blockedModels", @"lastStatus", @"lastElapsed", @"lastUsedAt", @"lastCheckedAt", @"createdAt", @"updatedAt"]) {
    if (record[key]) safe[key] = record[key];
  }
  return [safe copy];
}
- (BOOL)persist:(NSError **)error {
  if (self.metadataInvalid) { if (error) *error = APError(507, @"账号元数据不可读，保留原文件等待恢复"); return NO; }
  NSMutableArray *safe = [NSMutableArray array];
  for (NSDictionary *record in self.records) [safe addObject:[self publicRecord:record]];
  NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"version":@1, @"accounts":safe, @"legacyMigrated":@(self.legacyMigrated)} options:0 error:NULL];
  NSURL *directory = [self.metadataURL URLByDeletingLastPathComponent];
  BOOL ok = data && [NSFileManager.defaultManager createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:@{NSFileProtectionKey:NSFileProtectionCompleteUntilFirstUserAuthentication} error:NULL] && [data writeToURL:self.metadataURL options:NSDataWritingAtomic | NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication error:NULL];
  self.storageFailed = !ok;
  if (!ok && error) *error = APError(507, @"账号元数据未安全保存，已暂停调度");
  return ok;
}
- (void)notify {
  dispatch_async(dispatch_get_main_queue(), ^{ [NSNotificationCenter.defaultCenter postNotificationName:DVAccountPoolDidChange object:nil]; });
}
- (NSMutableDictionary *)recordForID:(NSString *)accountID {
  for (NSMutableDictionary *record in self.records) if ([record[@"accountID"] isEqual:accountID]) return record;
  return nil;
}
- (APPolicy)policy:(NSDictionary *)record {
  return (APPolicy){[record[@"enabled"] boolValue], [record[@"needsLogin"] boolValue], [record[@"keepAliveBlocked"] boolValue], [record[@"inflight"] unsignedIntValue], [record[@"expiresAt"] doubleValue], [record[@"cooldownUntil"] doubleValue]};
}
- (void)applyPolicy:(APPolicy)p record:(NSMutableDictionary *)record {
  record[@"enabled"] = @(p.enabled); record[@"needsLogin"] = @(p.needsLogin);
  record[@"keepAliveBlocked"] = @(p.keepAliveBlocked); record[@"inflight"] = @(p.inflight);
  record[@"cooldownUntil"] = @(p.cooldownUntil);
}
- (NSUInteger)maxInflightPerAccount { @synchronized (self) { return self.inflightLimit; } }
- (void)setMaxInflightPerAccount:(NSUInteger)value { @synchronized (self) { self.inflightLimit = MAX(1, MIN(8, value)); } }
- (NSArray<NSDictionary<NSString *, id> *> *)snapshot {
  @synchronized (self) {
    NSMutableArray *result = [NSMutableArray array];
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    for (NSDictionary *record in self.records) {
      NSMutableDictionary *safe = [[self publicRecord:record] mutableCopy];
      APPolicy p = [self policy:record];
      NSString *state = !p.enabled ? @"disabled" : p.needsLogin ? @"needs_login" : (p.expiresAt && p.expiresAt <= now + 30) ? @"expired" : p.cooldownUntil > now ? @"cooling" : p.inflight >= self.inflightLimit ? @"busy" : @"ready";
      safe[@"state"] = self.storageFailed ? @"storage_error" : state;
      safe[@"needsLogin"] = @(p.needsLogin || (p.expiresAt && p.expiresAt <= now + 30));
      safe[@"inflight"] = @(p.inflight); safe[@"maxInflight"] = @(self.inflightLimit);
      safe[@"keepAliveAuthorized"] = @(self.keepAliveAuthorized);
      [result addObject:[safe copy]];
    }
    return [result copy];
  }
}
- (NSString *)upsertCLIToken:(NSString *)token webToken:(NSString *)webToken organizationID:(NSString *)organizationID membership:(NSDictionary *)membership error:(NSError **)error {
  if (error) *error = nil;
  NSDictionary *claims = APClaims(token);
  NSDictionary *user = [membership[@"user"] isKindOfClass:NSDictionary.class] ? membership[@"user"] : @{};
  NSDictionary *org = [membership[@"org"] isKindOfClass:NSDictionary.class] ? membership[@"org"] : @{};
  NSString *uid = APString(user[@"id"]), *aid = APString(org[@"account_id"]), *oid = APString(org[@"org_id"]);
  if (!claims || !webToken.length || !APField(uid) || !APField(aid) || !APField(oid) || ![oid isEqual:organizationID] || (claims[@"exp"] && [claims[@"exp"] doubleValue] <= NSDate.date.timeIntervalSince1970 + 30)) {
    if (error) *error = APError(401, @"授权身份或 CLI 凭据无效，需要重新登录");
    return nil;
  }
  NSString *accountID = APHash([NSJSONSerialization dataWithJSONObject:@[@"devin.account.v1", uid, aid, oid] options:0 error:NULL]);
  @synchronized (self) {
    if (self.storageFailed) { if (error) *error = APError(507, @"账号元数据不可用"); return nil; }
    NSMutableDictionary *existing = [self recordForID:accountID];
    NSDictionary *oldSecret = existing ? APRead(accountID) : nil;
    if (existing && !oldSecret) { if (error) *error = APError(423, @"Keychain 不可用，未覆盖原凭据"); return nil; }
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    NSMutableDictionary *record = existing ? [existing mutableCopy] : [@{@"accountID":accountID, @"name":[NSString stringWithFormat:@"账号 %lu", (unsigned long)self.records.count + 1], @"enabled":@YES, @"createdAt":@(now), @"inflight":@0} mutableCopy];
    NSUInteger activeLeases = 0;
    for (DVAccountLease *active in self.leases.allValues) if ([active.accountID isEqual:accountID]) activeLeases++;
    record[@"inflight"] = @(activeLeases);
    [record addEntriesFromDictionary:@{@"userID":uid, @"providerAccountID":aid, @"organizationID":oid, @"identitySource":@"authenticated_membership", @"revision":NSUUID.UUID.UUIDString, @"needsLogin":@NO, @"keepAliveBlocked":@NO, @"expiresAt":claims[@"exp"] ?: @0, @"cooldownUntil":@0, @"blockedModels":@[], @"updatedAt":@(now)}];
    NSDictionary *secret = @{@"token":token, @"webToken":webToken, @"organizationID":oid, @"binding":APBinding(webToken, oid), @"kind":@"cli-raw-jwt-v1"};
    if (!APWrite(accountID, secret)) { if (error) *error = APError(423, @"Keychain 保存失败，原凭据保留"); return nil; }
    NSUInteger index = existing ? [self.records indexOfObjectIdenticalTo:existing] : self.records.count;
    if (existing) self.records[index] = record; else [self.records addObject:record];
    if (![self persist:error]) {
      if (existing) { self.records[index] = existing; APWrite(accountID, oldSecret); }
      else { [self.records removeObjectIdenticalTo:record]; APDelete(accountID); }
      return nil;
    }
    NSMutableDictionary *legacy = [self recordForID:@"legacy-single-v1"];
    NSDictionary *legacySecret = legacy ? APRead(@"legacy-single-v1") : nil;
    if ([legacySecret[@"binding"] isEqual:secret[@"binding"]]) [self removeAccount:@"legacy-single-v1" error:NULL];
    [self notify];
    return accountID;
  }
}
- (BOOL)migrateLegacyCredential:(NSDictionary *)record webToken:(NSString *)webToken organizationID:(NSString *)organizationID error:(NSError **)error {
  if (error) *error = nil;
  @synchronized (self) {
    if (self.legacyMigrated || [self recordForID:@"legacy-single-v1"]) return YES;
    if (self.storageFailed || ![record[@"kind"] isEqual:@"cli-raw-jwt-v1"] || !APClaims(APString(record[@"token"]))) {
      if (error) *error = APError(409, @"旧凭据无法迁移，保留原 Keychain 项");
      return NO;
    }
    BOOL bindingMatches = webToken.length && organizationID.length && [record[@"binding"] isEqual:APBinding(webToken, organizationID)];
    NSMutableDictionary *secret = [record mutableCopy];
    if (bindingMatches) { secret[@"webToken"] = webToken; secret[@"organizationID"] = organizationID; }
    NSDictionary *claims = APClaims(record[@"token"]);
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    NSMutableDictionary *metadata = [@{@"accountID":@"legacy-single-v1", @"name":@"已迁移账号", @"identitySource":@"legacy_pending_membership", @"revision":NSUUID.UUID.UUIDString, @"enabled":@YES, @"needsLogin":@([claims[@"exp"] doubleValue] > 0 && [claims[@"exp"] doubleValue] <= now + 30), @"keepAliveBlocked":@NO, @"expiresAt":claims[@"exp"] ?: @0, @"cooldownUntil":@0, @"blockedModels":@[], @"inflight":@0, @"createdAt":@(now), @"updatedAt":@(now)} mutableCopy];
    if (!APWrite(@"legacy-single-v1", secret)) { if (error) *error = APError(423, @"旧凭据迁移失败，保留原 Keychain 项"); return NO; }
    [self.records addObject:metadata];
    self.legacyMigrated = YES;
    if (![self persist:error]) { self.legacyMigrated = NO; [self.records removeObjectIdenticalTo:metadata]; return NO; }
    [self notify];
    return YES;
  }
}
- (NSString *)accountIDForWebBinding:(NSString *)binding {
  @synchronized (self) {
    if (self.storageFailed || !binding.length) return nil;
    for (NSDictionary *record in self.records) {
      NSDictionary *secret = APRead(record[@"accountID"]);
      if ([secret[@"binding"] isEqual:binding]) return record[@"accountID"];
    }
    return nil;
  }
}
- (DVAccountLease *)acquireModel:(NSString *)model maintenance:(BOOL)maintenance error:(NSError **)error {
  if (error) *error = nil;
  if (!APField(model)) { if (error) *error = APError(400, @"模型标识无效"); return nil; }
  @synchronized (self) {
    if (self.storageFailed) { if (error) *error = APError(507, @"账号元数据不可用，调度已暂停"); return nil; }
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    NSUInteger count = self.records.count, start = maintenance ? self.maintenanceCursor : self.cursor;
    BOOL dirty = NO;
    for (NSUInteger step = 0; step < count; step++) {
      NSUInteger index = APNextIndex(start, step, count);
      NSMutableDictionary *record = self.records[index];
      APPolicy p = [self policy:record];
      if (p.expiresAt && p.expiresAt <= now + 30) { record[@"needsLogin"] = @YES; dirty = YES; }
      if (!APAvailable(p, [record[@"blockedModels"] containsObject:model], now, (unsigned)self.inflightLimit, maintenance)) continue;
      NSDictionary *secret = APRead(record[@"accountID"]);
      NSString *token = APString(secret[@"token"]);
      NSDictionary *claims = APClaims(token);
      if (!claims) continue;
      if (claims[@"exp"] && [claims[@"exp"] doubleValue] <= now + 30) { record[@"needsLogin"] = @YES; dirty = YES; continue; }
      if (dirty && ![self persist:error]) return nil;
      DVAccountLease *lease = [[DVAccountLease alloc] initPrivate];
      lease.accountID = record[@"accountID"]; lease.token = token; lease.model = model;
      lease.leaseID = NSUUID.UUID.UUIDString; lease.revision = record[@"revision"]; lease.maintenance = maintenance;
      self.leases[lease.leaseID] = lease;
      record[@"inflight"] = @(p.inflight + 1);
      if (maintenance) self.maintenanceCursor = (index + 1) % count; else self.cursor = (index + 1) % count;
      [self notify];
      return lease;
    }
    if (dirty) [self persist:NULL];
    if (error) *error = APError(503, @"暂无可用账号：检查登录、启用状态、模型权限、冷却或并发上限");
    return nil;
  }
}
- (DVAccountLease *)acquireForModel:(NSString *)model error:(NSError **)error {
  return [self acquireModel:model maintenance:NO error:error];
}
- (NSString *)legacyCompatibleTokenWithError:(NSError **)error {
  if (error) *error = nil;
  @synchronized (self) {
    if (!self.storageFailed) for (NSDictionary *record in self.records) {
      APPolicy p = [self policy:record];
      if (!APAvailable(p, NO, NSDate.date.timeIntervalSince1970, (unsigned)self.inflightLimit, NO)) continue;
      NSString *token = APString(APRead(record[@"accountID"])[@"token"]);
      NSDictionary *claims = APClaims(token);
      if (claims && (!claims[@"exp"] || [claims[@"exp"] doubleValue] > NSDate.date.timeIntervalSince1970 + 30)) return token;
    }
    if (error) *error = APError(401, @"没有可用的已保存 CLI 凭据");
    return nil;
  }
}
- (BOOL)hasUsableCredential { return [self legacyCompatibleTokenWithError:NULL] != nil; }
- (BOOL)releaseLease:(DVAccountLease *)lease success:(BOOL)success status:(NSInteger)status connectCode:(NSString *)connectCode elapsed:(NSTimeInterval)elapsed cooldown:(NSTimeInterval)cooldown {
  @synchronized (self) {
    if (![lease isKindOfClass:DVAccountLease.class] || !lease.leaseID || self.leases[lease.leaseID] != lease || lease.released) return NO;
    NSMutableDictionary *record = [self recordForID:lease.accountID];
    APPolicy p = record ? [self policy:record] : (APPolicy){0};
    NSInteger code = [connectCode isEqual:@"unauthenticated"] ? 16 : [connectCode isEqual:@"permission_denied"] ? 7 : [connectCode isEqual:@"resource_exhausted"] ? 8 : 0;
    BOOL sameRevision = [record[@"revision"] isEqual:lease.revision];
    bool released = false;
    APFinish(&p, &released, sameRevision ? success : YES, sameRevision ? (int)status : 200, sameRevision ? (int)code : 0, NSDate.date.timeIntervalSince1970, cooldown);
    lease.released = YES; lease.token = @"";
    [self.leases removeObjectForKey:lease.leaseID];
    if (record) {
      [self applyPolicy:p record:record];
      if (sameRevision) {
        if (status != 499 && (code == 7 || status == 403)) {
          NSMutableArray *blocked = [record[@"blockedModels"] mutableCopy];
          if (![blocked containsObject:lease.model]) [blocked addObject:lease.model];
          record[@"blockedModels"] = [blocked copy];
        }
        record[@"lastStatus"] = @(MAX(0, MIN(599, status)));
        record[@"lastElapsed"] = @(isfinite(elapsed) ? MAX(0, MIN(86400, elapsed)) : 0);
        record[lease.maintenance ? @"lastCheckedAt" : @"lastUsedAt"] = @(NSDate.date.timeIntervalSince1970);
      }
      [self persist:NULL];
    }
    [self notify];
    return YES;
  }
}
- (BOOL)setEnabled:(BOOL)enabled accountID:(NSString *)accountID error:(NSError **)error {
  if (error) *error = nil;
  @synchronized (self) {
    NSMutableDictionary *record = [self recordForID:accountID];
    if (!record) { if (error) *error = APError(404, @"账号不存在"); return NO; }
    record[@"enabled"] = @(enabled);
    BOOL ok = [self persist:error];
    if (!enabled) dispatch_async(dispatch_get_main_queue(), ^{ if ([self.checkLease.accountID isEqual:accountID]) [self cancelCheck]; });
    [self notify]; return ok;
  }
}
- (BOOL)removeAccount:(NSString *)accountID error:(NSError **)error {
  if (error) *error = nil;
  @synchronized (self) {
    NSMutableDictionary *record = [self recordForID:accountID];
    if (!record) { if (error) *error = APError(404, @"账号不存在"); return NO; }
    record[@"enabled"] = @NO;
    if (![self persist:error]) return NO;
    if (!APDelete(accountID)) { if (error) *error = APError(423, @"账号已禁用，Keychain 删除待解锁后重试"); [self notify]; return NO; }
    [self.records removeObjectIdenticalTo:record];
    BOOL ok = [self persist:error];
    dispatch_async(dispatch_get_main_queue(), ^{ if ([self.checkLease.accountID isEqual:accountID]) [self cancelCheck]; });
    [self notify]; return ok;
  }
}
- (BOOL)renameAccount:(NSString *)accountID name:(NSString *)name error:(NSError **)error {
  if (error) *error = nil;
  @synchronized (self) {
    NSString *clean = [APString(name) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!clean.length || clean.length > 80 || [clean rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) { if (error) *error = APError(400, @"名称应为 1–80 个可显示字符"); return NO; }
    NSMutableDictionary *record = [self recordForID:accountID];
    if (!record) { if (error) *error = APError(404, @"账号不存在"); return NO; }
    record[@"name"] = clean;
    BOOL ok = [self persist:error]; [self notify]; return ok;
  }
}
- (void)startKeepAlive {
  if (!NSThread.isMainThread) { dispatch_async(dispatch_get_main_queue(), ^{ [self startKeepAlive]; }); return; }
  self.keepAliveRequested = YES;
  [self updateTimer];
}
- (void)stopKeepAlive {
  if (!NSThread.isMainThread) { dispatch_async(dispatch_get_main_queue(), ^{ [self stopKeepAlive]; }); return; }
  self.keepAliveRequested = NO;
  [self updateTimer];
}
- (void)setKeepAliveAuthorized:(BOOL)authorized {
  if (!NSThread.isMainThread) { dispatch_async(dispatch_get_main_queue(), ^{ [self setKeepAliveAuthorized:authorized]; }); return; }
  @synchronized (self) { _keepAliveAuthorized = authorized; }
  [self updateTimer]; [self notify];
}
- (void)setExistingAudioKeepAliveActive:(BOOL)active {
  if (!NSThread.isMainThread) { dispatch_async(dispatch_get_main_queue(), ^{ [self setExistingAudioKeepAliveActive:active]; }); return; }
  self.audioActive = active;
  [self updateTimer];
}
- (BOOL)resumeKeepAliveForAccount:(NSString *)accountID error:(NSError **)error {
  if (error) *error = nil;
  @synchronized (self) {
    NSMutableDictionary *record = [self recordForID:accountID];
    if (!record) { if (error) *error = APError(404, @"账号不存在"); return NO; }
    if ([record[@"cooldownUntil"] doubleValue] > NSDate.date.timeIntervalSince1970) { if (error) *error = APError(429, @"仍在冷却，不能恢复保活"); return NO; }
    record[@"keepAliveBlocked"] = @NO;
    BOOL ok = [self persist:error]; [self notify]; return ok;
  }
}
- (void)becameActive:(NSNotification *)notification { self.foreground = YES; [self updateTimer]; }
- (void)enteredBackground:(NSNotification *)notification { self.foreground = NO; [self updateTimer]; }
- (void)updateTimer {
  BOOL allowed = self.keepAliveAuthorized && self.keepAliveRequested && (self.foreground || self.audioActive);
  if (!allowed) { [self.timer invalidate]; self.timer = nil; [self cancelCheck]; return; }
  if (self.timer) return;
  __weak AccountPool *weakSelf = self;
  self.timer = [NSTimer timerWithTimeInterval:AP_MIN_KEEPALIVE repeats:YES block:^(NSTimer *timer) { [weakSelf keepAliveTick]; }];
  self.timer.tolerance = 30;
  [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
}
- (void)cancelCheck {
  [self.checkTask cancel]; self.checkTask = nil;
  [self.checkSession invalidateAndCancel]; self.checkSession = nil;
  @synchronized (self) {
    DVAccountLease *lease = self.checkLease;
    if (lease && self.leases[lease.leaseID] == lease) {
      NSMutableDictionary *record = [self recordForID:lease.accountID];
      NSUInteger inflight = [record[@"inflight"] unsignedIntegerValue];
      if (record) record[@"inflight"] = @(inflight ? inflight - 1 : 0);
      lease.released = YES; lease.token = @"";
      [self.leases removeObjectForKey:lease.leaseID];
    }
  }
  self.checkLease = nil; self.checkBytes = nil;
}
static void APVarint(NSMutableData *data, uint64_t value) {
  uint8_t bytes[10]; NSUInteger length = 0;
  do { bytes[length++] = (uint8_t)((value & 127) | (value > 127 ? 128 : 0)); value >>= 7; } while (value);
  [data appendBytes:bytes length:length];
}
static void APBytes(NSMutableData *data, unsigned field, NSData *value) {
  APVarint(data, ((uint64_t)field << 3) | 2); APVarint(data, value.length); [data appendData:value];
}
static void APText(NSMutableData *data, unsigned field, NSString *value) { APBytes(data, field, [value dataUsingEncoding:NSUTF8StringEncoding]); }
- (void)keepAliveTick {
  NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
  if (!APKeepAliveAllowed(self.keepAliveAuthorized, self.keepAliveRequested, self.foreground, self.audioActive, self.checkTask != nil, now, self.lastKeepAlive)) return;
  @synchronized (self) {
    for (NSDictionary *record in self.records) if ([record[@"keepAliveBlocked"] boolValue]) return;
  }
  DVAccountLease *lease = [self acquireModel:@"__keepalive_configs__" maintenance:YES error:NULL];
  if (!lease) return;
  self.lastKeepAlive = now; self.checkStarted = now;
  NSString *token = [@"devin-session-token$" stringByAppendingString:lease.token];
  NSMutableData *metadata = [NSMutableData data], *body = [NSMutableData data];
  APText(metadata, 1, @"chisel"); APText(metadata, 2, @"3000.10.21"); APText(metadata, 3, token);
  APText(metadata, 4, @"en"); APText(metadata, 5, @"ios"); APText(metadata, 7, @"3000.10.21"); APText(metadata, 12, @"chisel");
  NSMutableString *fingerprint = [NSMutableString string];
  for (unsigned i = 0; fingerprint.length < 732; i++) [fingerprint appendString:APHash([[NSString stringWithFormat:@"devin2api-%@-%u", token, i] dataUsingEncoding:NSUTF8StringEncoding])];
  APText(metadata, 31, [fingerprint substringToIndex:732]); APBytes(body, 1, metadata);
  NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://server.codeium.com/exa.api_server_pb.ApiServerService/GetCliModelConfigs"]];
  request.HTTPMethod = @"POST"; request.HTTPBody = body; request.HTTPShouldHandleCookies = NO;
  request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
  [request setValue:@"application/proto" forHTTPHeaderField:@"Content-Type"];
  [request setValue:@"application/proto" forHTTPHeaderField:@"Accept"];
  [request setValue:[NSString stringWithFormat:@"Basic %@-%@", token, token] forHTTPHeaderField:@"Authorization"];
  [request setValue:@"1" forHTTPHeaderField:@"Connect-Protocol-Version"];
  [request setValue:@"identity" forHTTPHeaderField:@"Connect-Accept-Encoding"];
  [request setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
  NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
  config.HTTPCookieStorage = nil; config.HTTPShouldSetCookies = NO; config.URLCache = nil; config.URLCredentialStorage = nil;
  config.timeoutIntervalForRequest = 20; config.timeoutIntervalForResource = 30;
  self.checkSession = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:NSOperationQueue.mainQueue];
  self.checkLease = lease; self.checkBytes = [NSMutableData data]; self.checkStatus = 0; self.retryAfter = 0;
  @synchronized (self) {
    NSDictionary *record = [self recordForID:lease.accountID];
    APPolicy p = [self policy:record];
    BOOL hardBlocked = NO;
    for (NSDictionary *candidate in self.records) if ([candidate[@"keepAliveBlocked"] boolValue]) hardBlocked = YES;
    if (hardBlocked || !record || !p.enabled || p.needsLogin || p.keepAliveBlocked || p.cooldownUntil > NSDate.date.timeIntervalSince1970 || (p.expiresAt && p.expiresAt <= NSDate.date.timeIntervalSince1970 + 30)) { [self cancelCheck]; return; }
    self.checkTask = [self.checkSession dataTaskWithRequest:request];
    [self.checkTask resume];
  }
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))done {
  if (task != self.checkTask || ![response.URL.scheme isEqual:@"https"] || ![response.URL.host isEqual:@"server.codeium.com"]) { done(NSURLSessionResponseCancel); return; }
  NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
  self.checkStatus = http.statusCode;
  NSString *retry = [http valueForHTTPHeaderField:@"Retry-After"];
  if (retry.length) {
    NSScanner *scanner = [NSScanner scannerWithString:retry]; double seconds = 0;
    if ([scanner scanDouble:&seconds] && scanner.isAtEnd && isfinite(seconds) && seconds > 0) self.retryAfter = MIN(seconds, 86400);
    else {
      NSDateFormatter *formatter = [NSDateFormatter new]; formatter.locale = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"];
      formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0]; formatter.dateFormat = @"EEE, dd MMM yyyy HH:mm:ss zzz";
      NSDate *date = [formatter dateFromString:retry];
      if (date) self.retryAfter = MAX(0, MIN(86400, date.timeIntervalSinceNow));
    }
  }
  done(response.expectedContentLength > 4 * 1024 * 1024 ? NSURLSessionResponseCancel : NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
  if (task != self.checkTask) return;
  if (data.length > 4 * 1024 * 1024 - self.checkBytes.length) { [task cancel]; return; }
  [self.checkBytes appendData:data];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
  if (task != self.checkTask) return;
  NSInteger status = self.checkStatus;
  NSString *code = nil;
  if (self.checkBytes.length && self.checkBytes.length <= 65536) {
    id json = [NSJSONSerialization JSONObjectWithData:self.checkBytes options:0 error:NULL];
    if ([json isKindOfClass:NSDictionary.class]) {
      NSString *candidate = APString(json[@"code"]);
      if ([@[@"permission_denied", @"unauthenticated", @"resource_exhausted"] containsObject:candidate]) code = candidate;
    }
  }
  BOOL success = !error && status == 200 && !code.length;
  if (error && status != 401 && status != 403 && status != 429) status = 0;
  [self releaseLease:self.checkLease success:success status:status connectCode:code elapsed:NSProcessInfo.processInfo.systemUptime - self.checkStarted cooldown:self.retryAfter];
  self.checkLease = nil; self.checkTask = nil; self.checkBytes = nil;
  [self.checkSession finishTasksAndInvalidate]; self.checkSession = nil;
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))done { done(nil); }
@end
#endif
