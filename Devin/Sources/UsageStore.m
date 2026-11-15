#include <stdint.h>
#include <limits.h>
#include <math.h>

static uint64_t USAdd(uint64_t left, uint64_t right) {
  return right > (uint64_t)INT64_MAX - left ? (uint64_t)INT64_MAX : left + right;
}

typedef struct {
  uint64_t requests;
  uint64_t successes;
  uint64_t failures;
  uint64_t duration;
  uint64_t sources[3];
  uint64_t tokens[2][6];
  uint64_t observations[2][6];
} USCounter;

static uint64_t USDuration(double seconds) {
  if (!isfinite(seconds) || seconds <= 0) return 0;
  double milliseconds = seconds * 1000.0;
  return milliseconds >= (double)INT64_MAX ? (uint64_t)INT64_MAX : (uint64_t)milliseconds;
}

static void USApply(USCounter *counter, const uint64_t tokens[6], unsigned present,
                    unsigned source, int success, double duration) {
  if (source > 2 || !present) source = 2;
  counter->requests = USAdd(counter->requests,1);
  counter->successes = USAdd(counter->successes,success ? 1 : 0);
  counter->failures = USAdd(counter->failures,success ? 0 : 1);
  counter->duration = USAdd(counter->duration,USDuration(duration));
  counter->sources[source] = USAdd(counter->sources[source],1);
  if (source == 2) return;
  for (unsigned index = 0; index < 6; index++) {
    if (!(present & (1u << index))) continue;
    counter->tokens[source][index] = USAdd(counter->tokens[source][index],tokens[index]);
    counter->observations[source][index] = USAdd(counter->observations[source][index],1);
  }
}

#ifndef USAGESTORE_CORE_TEST
#import "UsageStore.h"
#import <CommonCrypto/CommonDigest.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>
#import <errno.h>

static const NSUInteger USMaximumBytes = 16 * 1024 * 1024;
static const NSUInteger USMaximumGroups = 1024;
static const NSUInteger USMaximumDays = 366;

static NSArray<NSString *> *USMetricNames(void) {
  return @[@"prompt_tokens",@"completion_tokens",@"total_tokens",@"cached_tokens",@"cache_write_tokens",@"reasoning_tokens"];
}

static BOOL USInteger(id value) {
  if (![value isKindOfClass:NSNumber.class]) return NO;
  CFTypeRef reference = (__bridge CFTypeRef)value;
  if (CFGetTypeID(reference) == CFBooleanGetTypeID() || CFNumberIsFloatType((CFNumberRef)reference)) return NO;
  return [value longLongValue] >= 0 && [value unsignedLongLongValue] <= INT64_MAX;
}

static NSDictionary<NSString *, id> *USObject(id value) {
  return [value isKindOfClass:NSDictionary.class] ? value : @{};
}

static NSString *USDigest(NSString *value) {
  NSData *data = [value dataUsingEncoding:NSUTF8StringEncoding];
  unsigned char digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(data.bytes,(CC_LONG)data.length,digest);
  NSMutableString *result = [NSMutableString stringWithCapacity:64];
  for (NSUInteger index = 0; index < sizeof(digest); index++) [result appendFormat:@"%02x",digest[index]];
  return result;
}

static BOOL USHex(NSString *value) {
  NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet];
  return value.length == 64 && [value rangeOfCharacterFromSet:invalid].location == NSNotFound;
}

static NSString *USModel(NSString *value) {
  if (![value isKindOfClass:NSString.class] || !value.length) return @"unknown";
  NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-/.:"] invertedSet];
  NSString *lower = value.lowercaseString;
  if (value.length <= 128 && [value rangeOfCharacterFromSet:invalid].location == NSNotFound &&
      ![lower hasPrefix:@"eyj"] && ![lower hasPrefix:@"sk-"] && ![lower containsString:@"token"] && ![lower containsString:@"bearer"] && ![lower containsString:@"secret"]) return value;
  return [@"sha256:" stringByAppendingString:USDigest(value)];
}

static NSMutableDictionary<NSString *, id> *USBucket(void) {
  return [@{@"requests":@0,@"successes":@0,@"failures":@0,@"duration_ms":@0,
    @"sources":[@{@"actual":@0,@"estimated":@0,@"unknown":@0} mutableCopy],
    @"actual":[NSMutableDictionary dictionary],@"estimated":[NSMutableDictionary dictionary],
    @"actual_observations":[NSMutableDictionary dictionary],@"estimated_observations":[NSMutableDictionary dictionary]} mutableCopy];
}

static NSMutableDictionary<NSString *, id> *USRoot(void) {
  return [@{@"version":@1,@"day_timezone":@"UTC",@"total":USBucket(),
    @"accounts":[NSMutableDictionary dictionary],@"models":[NSMutableDictionary dictionary],
    @"account_models":[NSMutableDictionary dictionary],@"days":[NSMutableDictionary dictionary]} mutableCopy];
}

static NSDictionary<NSString *, NSNumber *> *USMetrics(NSDictionary<NSString *, id> *usage) {
  NSMutableDictionary<NSString *, NSNumber *> *metrics = [NSMutableDictionary dictionary];
  NSDictionary<NSString *, id> *input = USObject(usage[@"prompt_tokens_details"]);
  NSDictionary<NSString *, id> *output = USObject(usage[@"completion_tokens_details"]);
  for (NSString *name in USMetricNames()) {
    id value = usage[name];
    if ([name isEqualToString:@"cached_tokens"] || [name isEqualToString:@"cache_write_tokens"]) value = input[name];
    if ([name isEqualToString:@"reasoning_tokens"]) value = output[name];
    if (USInteger(value)) metrics[name] = value;
  }
  return metrics;
}

static void USRecord(NSMutableDictionary<NSString *, id> *bucket, NSDictionary<NSString *, NSNumber *> *metrics,
                     NSString *source, BOOL success, NSTimeInterval duration) {
  USCounter counter = {0};
  NSArray<NSString *> *sources = @[@"actual",@"estimated",@"unknown"];
  NSArray<NSString *> *names = USMetricNames();
  counter.requests = [bucket[@"requests"] unsignedLongLongValue];
  counter.successes = [bucket[@"successes"] unsignedLongLongValue];
  counter.failures = [bucket[@"failures"] unsignedLongLongValue];
  counter.duration = [bucket[@"duration_ms"] unsignedLongLongValue];
  for (unsigned kind = 0; kind < 3; kind++) {
    counter.sources[kind] = [bucket[@"sources"][sources[kind]] unsignedLongLongValue];
    if (kind == 2) continue;
    for (unsigned index = 0; index < 6; index++) {
      counter.tokens[kind][index] = [bucket[sources[kind]][names[index]] unsignedLongLongValue];
      counter.observations[kind][index] = [bucket[[sources[kind] stringByAppendingString:@"_observations"]][names[index]] unsignedLongLongValue];
    }
  }
  uint64_t values[6] = {0};
  unsigned present = 0;
  for (unsigned index = 0; index < 6; index++) {
    if (!metrics[names[index]]) continue;
    values[index] = metrics[names[index]].unsignedLongLongValue;
    present |= 1u << index;
  }
  USApply(&counter,values,present,(unsigned)[sources indexOfObject:source],success,duration);
  bucket[@"requests"] = @(counter.requests);
  bucket[@"successes"] = @(counter.successes);
  bucket[@"failures"] = @(counter.failures);
  bucket[@"duration_ms"] = @(counter.duration);
  for (unsigned kind = 0; kind < 3; kind++) {
    bucket[@"sources"][sources[kind]] = @(counter.sources[kind]);
    if (kind == 2) continue;
    for (unsigned index = 0; index < 6; index++) {
      if (!counter.observations[kind][index]) continue;
      bucket[sources[kind]][names[index]] = @(counter.tokens[kind][index]);
      bucket[[sources[kind] stringByAppendingString:@"_observations"]][names[index]] = @(counter.observations[kind][index]);
    }
  }
}

static NSMutableDictionary<NSString *, id> *USGroup(NSMutableDictionary<NSString *, id> *groups, NSString *name) {
  if (!groups[name] && groups.count >= USMaximumGroups) name = @"other";
  if (!groups[name]) groups[name] = USBucket();
  return groups[name];
}

static BOOL USValidBucket(NSDictionary<NSString *, id> *bucket) {
  NSSet<NSString *> *expected = [NSSet setWithArray:USBucket().allKeys];
  if (![[NSSet setWithArray:bucket.allKeys] isEqualToSet:expected]) return NO;
  for (NSString *key in @[@"requests",@"successes",@"failures",@"duration_ms"]) if (!USInteger(bucket[key])) return NO;
  NSDictionary<NSString *, id> *sources = USObject(bucket[@"sources"]);
  if (sources.count != 3) return NO;
  for (NSString *source in @[@"actual",@"estimated",@"unknown"]) if (!USInteger(sources[source])) return NO;
  uint64_t requests = [bucket[@"requests"] unsignedLongLongValue];
  if (USAdd([bucket[@"successes"] unsignedLongLongValue],[bucket[@"failures"] unsignedLongLongValue]) != requests) return NO;
  if (USAdd(USAdd([sources[@"actual"] unsignedLongLongValue],[sources[@"estimated"] unsignedLongLongValue]),[sources[@"unknown"] unsignedLongLongValue]) != requests) return NO;
  for (NSString *source in @[@"actual",@"estimated"]) {
    id raw = bucket[source];
    id rawObservations = bucket[[source stringByAppendingString:@"_observations"]];
    if (![raw isKindOfClass:NSDictionary.class] || ![rawObservations isKindOfClass:NSDictionary.class]) return NO;
    NSDictionary<NSString *, id> *values = raw;
    NSDictionary<NSString *, id> *observations = rawObservations;
    if (![[NSSet setWithArray:values.allKeys] isEqualToSet:[NSSet setWithArray:observations.allKeys]]) return NO;
    for (NSString *name in values) {
      if (![USMetricNames() containsObject:name] || !USInteger(values[name]) || !USInteger(observations[name]) ||
          [observations[name] unsignedLongLongValue] > [sources[source] unsignedLongLongValue]) return NO;
    }
  }
  return YES;
}

static BOOL USValidGroupKey(NSString *key, NSString *kind) {
  if (![key isKindOfClass:NSString.class]) return NO;
  if ([key isEqualToString:@"other"]) return YES;
  if ([kind isEqualToString:@"accounts"]) return [key isEqualToString:@"unknown"] || ([key hasPrefix:@"sha256:"] && USHex([key substringFromIndex:7]));
  if ([kind isEqualToString:@"models"]) return [key isEqualToString:USModel(key)] || ([key hasPrefix:@"sha256:"] && USHex([key substringFromIndex:7]));
  if ([kind isEqualToString:@"account_models"]) {
    NSArray<NSString *> *parts = [key componentsSeparatedByString:@"|"];
    return parts.count == 2 && USValidGroupKey(parts[0],@"accounts") && USValidGroupKey(parts[1],@"models");
  }
  if (key.length != 10 || [key characterAtIndex:4] != '-' || [key characterAtIndex:7] != '-') return NO;
  NSString *digits = [key stringByReplacingOccurrencesOfString:@"-" withString:@""];
  return digits.length == 8 && [digits rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789"] invertedSet]].location == NSNotFound;
}

static BOOL USValidRoot(NSDictionary<NSString *, id> *root) {
  if (![[NSSet setWithArray:root.allKeys] isEqualToSet:[NSSet setWithArray:USRoot().allKeys]]) return NO;
  if (!USInteger(root[@"version"]) || [root[@"version"] integerValue] != 1 || ![root[@"day_timezone"] isEqual:@"UTC"]) return NO;
  if (!USValidBucket(USObject(root[@"total"]))) return NO;
  for (NSString *kind in @[@"accounts",@"models",@"account_models",@"days"]) {
    if (![root[kind] isKindOfClass:NSDictionary.class]) return NO;
    NSDictionary<NSString *, id> *groups = root[kind];
    NSUInteger limit = [kind isEqualToString:@"days"] ? USMaximumDays : USMaximumGroups + 1;
    if (groups.count > limit) return NO;
    for (NSString *key in groups) if (!USValidGroupKey(key,kind) || !USValidBucket(USObject(groups[key]))) return NO;
  }
  return YES;
}

@interface UsageStore ()
@property(nonatomic, strong) NSMutableDictionary<NSString *, id> *root;
@property(nonatomic, copy) NSString *path;
@property(nonatomic, copy) NSString *persistenceError;
@property(nonatomic) BOOL loadBlocked;
@property(nonatomic, strong) NSDateFormatter *dayFormatter;
- (void)load;
- (BOOL)save;
@end

@implementation UsageStore
+ (instancetype)shared {
  static UsageStore *store;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ store = [UsageStore new]; });
  return store;
}

+ (NSString *)accountKeyForIdentifier:(NSString *)identifier {
  if (![identifier isKindOfClass:NSString.class] || !identifier.length || identifier.length > 4096) return @"unknown";
  return [@"sha256:" stringByAppendingString:USDigest(identifier)];
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _root = USRoot();
    NSArray<NSString *> *directories = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,NSUserDomainMask,YES);
    _path = directories.firstObject ? [directories.firstObject stringByAppendingPathComponent:@"Devin/usage/usage-v1.json"] : @"";
    _dayFormatter = [NSDateFormatter new];
    _dayFormatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    _dayFormatter.calendar = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
    _dayFormatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    _dayFormatter.dateFormat = @"yyyy-MM-dd";
    [self load];
  }
  return self;
}

- (void)load {
  if (!self.path.length) {
    self.loadBlocked = YES;
    self.persistenceError = @"Application Support is unavailable";
    return;
  }
  struct stat state;
  NSString *directory = self.path.stringByDeletingLastPathComponent;
  for (NSString *candidate in @[directory.stringByDeletingLastPathComponent,directory]) {
    if (lstat(candidate.fileSystemRepresentation,&state) == 0 && !S_ISDIR(state.st_mode)) {
      self.loadBlocked = YES;
      self.persistenceError = @"Usage statistics directory is invalid";
      return;
    }
  }
  if (lstat(self.path.fileSystemRepresentation,&state) != 0) {
    if (errno == ENOENT) return;
    self.loadBlocked = YES;
    self.persistenceError = @"Usage statistics could not be inspected";
    return;
  }
  if (!S_ISREG(state.st_mode) || state.st_size < 0 || (uint64_t)state.st_size > USMaximumBytes) {
    self.loadBlocked = YES;
    self.persistenceError = @"Usage statistics file is invalid";
    return;
  }
  NSData *data = [NSData dataWithContentsOfFile:self.path options:0 error:NULL];
  id decoded = data ? [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:NULL] : nil;
  if (![decoded isKindOfClass:NSDictionary.class] || !USValidRoot(decoded)) {
    self.loadBlocked = YES;
    self.persistenceError = @"Usage statistics require reset or recovery";
    return;
  }
  NSFileManager *manager = NSFileManager.defaultManager;
  if (![manager setAttributes:@{NSFilePosixPermissions:@0700,NSFileProtectionKey:NSFileProtectionCompleteUntilFirstUserAuthentication} ofItemAtPath:directory error:NULL] ||
      ![manager setAttributes:@{NSFilePosixPermissions:@0600,NSFileProtectionKey:NSFileProtectionCompleteUntilFirstUserAuthentication} ofItemAtPath:self.path error:NULL]) {
    self.loadBlocked = YES;
    self.persistenceError = @"Usage statistics could not be protected";
    return;
  }
  self.root = decoded;
}

- (BOOL)save {
  if (self.loadBlocked) return NO;
  NSData *data = [NSJSONSerialization dataWithJSONObject:self.root options:NSJSONWritingSortedKeys error:NULL];
  if (!data || data.length > USMaximumBytes || !self.path.length) {
    self.persistenceError = @"Usage statistics exceed the persistence limit";
    return NO;
  }
  NSString *directory = self.path.stringByDeletingLastPathComponent;
  NSFileManager *manager = NSFileManager.defaultManager;
  NSDictionary<NSFileAttributeKey, id> *attributes = @{
    NSFilePosixPermissions:@0700,NSFileProtectionKey:NSFileProtectionCompleteUntilFirstUserAuthentication
  };
  struct stat state;
  for (NSString *candidate in @[directory.stringByDeletingLastPathComponent,directory]) {
    if (lstat(candidate.fileSystemRepresentation,&state) == 0 && !S_ISDIR(state.st_mode)) {
      self.persistenceError = @"Usage statistics directory is invalid";
      return NO;
    }
  }
  if (![manager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:attributes error:NULL] ||
      lstat(directory.fileSystemRepresentation,&state) != 0 || !S_ISDIR(state.st_mode) ||
      ![manager setAttributes:attributes ofItemAtPath:directory error:NULL]) {
    self.persistenceError = @"Usage statistics directory could not be protected";
    return NO;
  }
  NSMutableData *template = [[[directory stringByAppendingPathComponent:@".usage.XXXXXX"] dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
  [template appendBytes:"\0" length:1];
  char *temporary = template.mutableBytes;
  int descriptor = mkstemp(temporary);
  if (descriptor < 0) {
    self.persistenceError = @"Usage statistics temporary file could not be created";
    return NO;
  }
  NSString *temporaryPath = [manager stringWithFileSystemRepresentation:temporary length:strlen(temporary)];
  BOOL ok = fchmod(descriptor,0600) == 0;
  if (ok) ok = [manager setAttributes:@{NSFilePosixPermissions:@0600,NSFileProtectionKey:NSFileProtectionCompleteUntilFirstUserAuthentication} ofItemAtPath:temporaryPath error:NULL];
  const uint8_t *bytes = data.bytes;
  NSUInteger offset = 0;
  while (ok && offset < data.length) {
    ssize_t count = write(descriptor,bytes + offset,data.length - offset);
    if (count < 0 && errno == EINTR) continue;
    if (count <= 0) { ok = NO; break; }
    offset += (NSUInteger)count;
  }
  if (ok && fsync(descriptor) != 0) ok = NO;
  if (close(descriptor) != 0) ok = NO;
  if (ok && rename(temporary,self.path.fileSystemRepresentation) != 0) ok = NO;
  if (!ok) {
    unlink(temporary);
    self.persistenceError = @"Usage statistics atomic write failed";
    return NO;
  }
  NSURL *directoryURL = [NSURL fileURLWithPath:directory];
  [directoryURL setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:NULL];
  self.persistenceError = nil;
  return YES;
}

- (BOOL)recordAccount:(NSString *)account model:(NSString *)model usage:(NSDictionary<NSString *, id> *)usage
               source:(NSString *)source success:(BOOL)success duration:(NSTimeInterval)duration {
  @synchronized(self) {
    NSDictionary<NSString *, NSNumber *> *metrics = USMetrics(USObject(usage));
    NSString *provenance = [@[@"actual",@"estimated"] containsObject:source ?: @""] && metrics.count ? source : @"unknown";
    NSString *accountKey = [UsageStore accountKeyForIdentifier:account];
    NSString *modelKey = USModel(model);
    NSString *combinedKey = [NSString stringWithFormat:@"%@|%@",accountKey,modelKey];
    NSString *day = [self.dayFormatter stringFromDate:NSDate.date];
    NSMutableDictionary<NSString *, id> *days = self.root[@"days"];
    if (!days[day] && days.count >= USMaximumDays) {
      NSString *oldest = [[days.allKeys sortedArrayUsingSelector:@selector(compare:)] firstObject];
      if (oldest) [days removeObjectForKey:oldest];
    }
    NSArray<NSMutableDictionary<NSString *, id> *> *buckets = @[
      self.root[@"total"],USGroup(self.root[@"accounts"],accountKey),USGroup(self.root[@"models"],modelKey),
      USGroup(self.root[@"account_models"],combinedKey),USGroup(days,day)
    ];
    for (NSMutableDictionary<NSString *, id> *bucket in buckets) USRecord(bucket,metrics,provenance,success,duration);
    return [self save];
  }
}

- (NSDictionary<NSString *, id> *)snapshot {
  @synchronized(self) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:self.root options:0 error:NULL];
    NSDictionary<NSString *, id> *copy = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : @{};
    NSMutableDictionary<NSString *, id> *result = [copy mutableCopy];
    result[@"persistence_ok"] = @(!self.loadBlocked && !self.persistenceError.length);
    result[@"persistence_error"] = self.persistenceError ?: (id)NSNull.null;
    result[@"retained_days"] = @(USMaximumDays);
    result[@"group_limit"] = @(USMaximumGroups);
    return [result copy];
  }
}

- (BOOL)reset {
  @synchronized(self) {
    NSMutableDictionary<NSString *, id> *previous = self.root;
    BOOL blocked = self.loadBlocked;
    self.root = USRoot();
    self.loadBlocked = NO;
    if ([self save]) return YES;
    self.root = previous;
    self.loadBlocked = blocked;
    return NO;
  }
}
@end
#endif
