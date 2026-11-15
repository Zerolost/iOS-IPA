#import "ConversationStore.h"
#import <CommonCrypto/CommonDigest.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>
#import <errno.h>

static BOOL DVStoreInteger(id value, unsigned long long maximum) {
  if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID() || CFNumberIsFloatType((__bridge CFNumberRef)value)) return NO;
  return [value longLongValue] >= 0 && [value unsignedLongLongValue] <= maximum;
}
static BOOL DVStoreDigest(NSString *value, BOOL allowEmpty) {
  if (allowEmpty && value.length == 0) return YES;
  return value.length == 64 && [value rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefABCDEF"] invertedSet]].location == NSNotFound;
}

@interface DVConversationRecord : NSObject
@property(nonatomic, copy) NSString *identifier, *scope, *modelConfig, *explicitID, *sessionID, *requestHash, *requestID, *tip, *bridgeFingerprint;
@property(nonatomic, assign) BOOL bridgeInstalled, formatCorrectionUsed;
@property(nonatomic, assign) NSUInteger count;
@property(nonatomic, strong) NSDictionary *reply;
@property(nonatomic, assign) BOOL busy, uncertain;
@end
@implementation DVConversationRecord @end
@implementation DVConversationLease
@end

@interface DVConversationStore ()
@property(nonatomic, strong) NSMutableArray<DVConversationRecord *> *records;
@property(nonatomic, assign) BOOL persistenceBroken;
@property(nonatomic, copy, readwrite) NSString *durabilityError;
@property(nonatomic, strong) NSFileHandle *unused;
@end

static const NSUInteger kDVMaxRecords = 1024;
static const NSUInteger kDVMaxBytes = 8 * 1024 * 1024;
static NSString *DVStorePath(void) {
  NSArray *dirs = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES);
  NSString *dir = dirs.firstObject ?: NSTemporaryDirectory();
  return [dir stringByAppendingPathComponent:@"Devin/conversation-store-v1.json"];
}
static BOOL DVSecretKey(NSString *k) {
  NSString *x = k.lowercaseString;
  return [x containsString:@"token"] || [x containsString:@"authorization"] || [x containsString:@"cookie"] || [x containsString:@"secret"] || [x containsString:@"password"];
}
static id DVSafe(id v) {
  if ([v isKindOfClass:NSDictionary.class]) {
    NSMutableDictionary *d=[NSMutableDictionary dictionary];
    for (id k in (NSDictionary *)v) if ([k isKindOfClass:NSString.class] && !DVSecretKey(k)) { id z=DVSafe(v[k]); if (z) d[k]=z; }
    return d;
  }
  if ([v isKindOfClass:NSArray.class]) { NSMutableArray *a=[NSMutableArray array]; for(id x in (NSArray *)v){ id z=DVSafe(x); if(z)[a addObject:z]; } return a; }
  return ([v isKindOfClass:NSString.class] || [v isKindOfClass:NSNumber.class] || [v isKindOfClass:NSNull.class]) ? v : nil;
}
@implementation DVConversationStore
+ (instancetype)shared { static DVConversationStore *s; static dispatch_once_t once; dispatch_once(&once, ^{ s=[self new]; }); return s; }
- (instancetype)init {
  if ((self=[super init])) { _records=[NSMutableArray array]; [self load]; }
  return self;
}
+ (NSString *)digest:(id)object {
  NSData *data=[NSJSONSerialization dataWithJSONObject:object ?: @"" options:NSJSONWritingSortedKeys|NSJSONWritingFragmentsAllowed error:NULL];
  if(!data)return @""; unsigned char b[CC_SHA256_DIGEST_LENGTH]; CC_SHA256(data.bytes,(CC_LONG)data.length,b); NSMutableString *s=[NSMutableString string]; for(NSUInteger i=0;i<sizeof(b);i++)[s appendFormat:@"%02x",b[i]]; return s;
}
+ (NSString *)namespaceForOrganization:(NSString *)org stableIdentity:(NSString *)identity lane:(NSString *)lane {
  if (!identity.length) return nil;
  return [self digest:@{ @"org":org ?: @"", @"account":identity, @"lane":lane ?: @"web" }];
}
- (void)load {
  NSError *readError=nil;
  NSData *data=[NSData dataWithContentsOfFile:DVStorePath() options:0 error:&readError];
  if(!data){
    if ([readError.domain isEqualToString:NSCocoaErrorDomain] && readError.code == NSFileReadNoSuchFileError) return;
    _persistenceBroken=YES; _durabilityError=readError.localizedDescription?:@"Could not read conversation store"; return;
  }
  if(data.length>kDVMaxBytes){ _persistenceBroken=YES; _durabilityError=@"Conversation store exceeds size limit"; return; }
  id root=[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
  if(![root isKindOfClass:NSDictionary.class] || !DVStoreInteger(root[@"version"],1) || [root[@"version"] unsignedLongLongValue]!=1){_persistenceBroken=YES;_durabilityError=@"Conversation store has unsupported format";return;}
  id rows=root[@"records"]; if(![rows isKindOfClass:NSArray.class] || [(NSArray*)rows count]>kDVMaxRecords){_persistenceBroken=YES;_durabilityError=@"Conversation store records are invalid";return;}
  NSMutableArray *loaded=[NSMutableArray array];
  NSMutableSet *ids=[NSMutableSet set], *bindings=[NSMutableSet set];
  for(id obj in (NSArray*)rows){
    if(![obj isKindOfClass:NSDictionary.class]){_persistenceBroken=YES;_durabilityError=@"Conversation store row is invalid";return;}
    NSDictionary*d=obj;
    NSArray *strings=@[@"identifier",@"scope",@"modelConfig",@"explicitID",@"sessionID",@"requestHash",@"requestID",@"tip",@"bridgeFingerprint"];
    for(NSString*k in strings) if(![d[k] isKindOfClass:NSString.class]){_persistenceBroken=YES;_durabilityError=@"Conversation store required string is missing or invalid";return;}
    if(![d[@"identifier"] length] || !DVStoreDigest(d[@"scope"],NO) || !DVStoreDigest(d[@"modelConfig"],NO) || !DVStoreDigest(d[@"requestHash"],NO) || !DVStoreDigest(d[@"tip"],YES) || !DVStoreDigest(d[@"bridgeFingerprint"],YES)){
      _persistenceBroken=YES;_durabilityError=@"Conversation store identity or digest is invalid";return;
    }
    if(!DVStoreInteger(d[@"count"],1000000)){_persistenceBroken=YES;_durabilityError=@"Conversation store count is invalid";return;}
    NSArray *bools=@[@"bridgeInstalled",@"formatCorrectionUsed",@"busy",@"uncertain"];
    for(NSString*k in bools) if(![d[k] isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)d[k])!=CFBooleanGetTypeID()){
      _persistenceBroken=YES;_durabilityError=@"Conversation store required boolean is missing or invalid";return;
    }
    if(![d[@"reply"] isKindOfClass:NSDictionary.class] && d[@"reply"]!=NSNull.null){_persistenceBroken=YES;_durabilityError=@"Conversation store reply is missing or invalid";return;}
    NSArray *binding=@[d[@"scope"],d[@"explicitID"]];
    if([ids containsObject:d[@"identifier"]] || ([d[@"explicitID"] length] && [bindings containsObject:binding])){
      _persistenceBroken=YES;_durabilityError=@"Conversation store contains duplicate IDs or explicit bindings";return;
    }
    [ids addObject:d[@"identifier"]]; if([d[@"explicitID"] length])[bindings addObject:binding];
    DVConversationRecord*r=[DVConversationRecord new];
    r.identifier=d[@"identifier"];r.scope=d[@"scope"];r.modelConfig=d[@"modelConfig"];r.explicitID=d[@"explicitID"];r.sessionID=d[@"sessionID"];r.requestHash=d[@"requestHash"];r.requestID=d[@"requestID"];r.tip=d[@"tip"];r.bridgeFingerprint=d[@"bridgeFingerprint"];r.bridgeInstalled=[d[@"bridgeInstalled"] boolValue];r.formatCorrectionUsed=[d[@"formatCorrectionUsed"] boolValue];r.count=[d[@"count"] unsignedIntegerValue];r.reply=d[@"reply"]==NSNull.null?nil:d[@"reply"];r.uncertain=[d[@"uncertain"] boolValue];r.busy=[d[@"busy"] boolValue];
    if(r.busy){r.busy=NO;r.uncertain=YES;} [loaded addObject:r];
  }
  _records=loaded;
}
- (NSDictionary *)dict:(DVConversationRecord *)r { return @{ @"identifier":r.identifier?:@"", @"scope":r.scope?:@"", @"modelConfig":r.modelConfig?:@"", @"explicitID":r.explicitID?:@"", @"sessionID":r.sessionID?:@"", @"requestHash":r.requestHash?:@"", @"requestID":r.requestID?:@"", @"tip":r.tip?:@"", @"bridgeFingerprint":r.bridgeFingerprint?:@"", @"bridgeInstalled":@(r.bridgeInstalled), @"formatCorrectionUsed":@(r.formatCorrectionUsed), @"count":@(r.count), @"reply":r.reply ? DVSafe(r.reply) : NSNull.null, @"busy":@(r.busy), @"uncertain":@(r.uncertain) }; }
- (BOOL)save {
  if(_persistenceBroken)return NO;
  if(_records.count>kDVMaxRecords){_persistenceBroken=YES;_durabilityError=@"Conversation store is full";return NO;}
  NSMutableArray*a=[NSMutableArray array];for(DVConversationRecord*r in _records)[a addObject:[self dict:r]];
  NSData*data=[NSJSONSerialization dataWithJSONObject:@{@"version":@1,@"records":a} options:0 error:NULL];
  if(!data||data.length>kDVMaxBytes){_persistenceBroken=YES;_durabilityError=@"Conversation store serialization exceeds limit";return NO;}
  NSString*path=DVStorePath(),*dir=[path stringByDeletingLastPathComponent];
  NSFileManager *fm=NSFileManager.defaultManager; NSError*e=nil;
  NSDictionary *dirAttributes=@{NSFilePosixPermissions:@0700,NSFileProtectionKey:NSFileProtectionCompleteUntilFirstUserAuthentication};
  if(![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:dirAttributes error:&e]){
    _persistenceBroken=YES;_durabilityError=e.localizedDescription?:@"Could not create protected store directory";return NO;
  }
  struct stat st;
  if(lstat(dir.fileSystemRepresentation,&st)!=0 || !S_ISDIR(st.st_mode)){
    _persistenceBroken=YES;_durabilityError=@"Conversation store directory is not a real directory";return NO;
  }
  // createDirectory does not update permissions on an existing directory.
  if(![fm setAttributes:dirAttributes ofItemAtPath:dir error:&e]){
    _persistenceBroken=YES;_durabilityError=e.localizedDescription?:@"Could not protect store directory";return NO;
  }
  NSMutableData *template=[[[dir stringByAppendingPathComponent:@".conversation-store.XXXXXX"] dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
  [template appendBytes:"\0" length:1];
  char *temporary=template.mutableBytes;
  int fd=mkstemp(temporary);
  if(fd<0){_persistenceBroken=YES;_durabilityError=@"Could not create private conversation store temporary file";return NO;}
  NSString *temporaryPath=[fm stringWithFileSystemRepresentation:temporary length:strlen(temporary)];
  BOOL ok=fchmod(fd,0600)==0;
  if(ok)ok=[fm setAttributes:@{NSFilePosixPermissions:@0600,NSFileProtectionKey:NSFileProtectionCompleteUntilFirstUserAuthentication} ofItemAtPath:temporaryPath error:&e];
  // Protection and 0600 are applied BEFORE any cached user content is written.
  const unsigned char *bytes=data.bytes; NSUInteger offset=0;
  while(ok && offset<data.length){
    ssize_t written=write(fd,bytes+offset,data.length-offset);
    if(written<0 && errno==EINTR)continue;
    if(written<=0){ok=NO;break;} offset+=(NSUInteger)written;
  }
  if(ok && fsync(fd)!=0)ok=NO;
  if(close(fd)!=0)ok=NO;
  // Same-directory rename preserves protection attributes and never exposes a partial file.
  if(ok && rename(temporary,path.fileSystemRepresentation)!=0)ok=NO;
  if(!ok){
    unlink(temporary);_persistenceBroken=YES;_durabilityError=e.localizedDescription?:@"Could not atomically persist protected conversation store";return NO;
  }
  return YES;
}
- (DVConversationRecord *)record:(DVConversationLease *)l { for(DVConversationRecord*r in _records)if([r.identifier isEqual:l.identifier])return r; return nil; }
- (DVConversationLease *)beginMessages:(NSArray *)messages namespace:(NSString *)scope modelConfig:(NSString *)modelConfig explicitID:(NSString *)explicitID requestID:(NSString *)requestID requestConfig:(NSString *)requestConfig error:(NSString **)error { return [self beginMessages:messages namespace:scope stableIdentity:nil organization:nil modelConfig:modelConfig explicitID:explicitID requestID:requestID requestConfig:requestConfig error:error]; }
- (DVConversationLease *)beginMessages:(NSArray *)messages namespace:(NSString *)scope stableIdentity:(NSString *)identity organization:(NSString *)org modelConfig:(NSString *)modelConfig explicitID:(NSString *)explicitID requestID:(NSString *)requestID requestConfig:(NSString *)requestConfig error:(NSString **)error {
  @synchronized(self){ if(_persistenceBroken){if(error)*error=@"Conversation store unavailable; refusing new binding until durable storage is repaired";return nil;} if(identity.length)scope=[self.class namespaceForOrganization:org stableIdentity:identity lane:@"web"]; if(!scope.length){if(error)*error=@"Stable account identity is required; refusing token-derived namespace";return nil;}
    NSMutableArray *chain=[NSMutableArray arrayWithObject:@""]; for(NSUInteger i=1;i<=messages.count;i++)[chain addObject:[self.class digest:[messages subarrayWithRange:NSMakeRange(0,i)]]]; NSString *hash=[self.class digest:@[chain.lastObject,requestConfig?:@""]]; NSMutableArray *cs=[NSMutableArray array];
    for(DVConversationRecord*r in _records)if([r.scope isEqual:scope]){BOOL retry=requestID.length&&[r.requestID isEqual:requestID]&&[r.requestHash isEqual:hash]; BOOL anc=r.reply&&r.count<chain.count&&[r.tip isEqual:chain[r.count]]; if(DVConversationCandidate([r.explicitID isEqual:explicitID],explicitID.length,r.explicitID.length,retry,anc))[cs addObject:r];}
    if(cs.count>1){if(error)*error=@"Ambiguous conversation ancestry; supply explicit conversation ID";return nil;} DVConversationRecord*r=cs.firstObject; if(r&&![r.modelConfig isEqual:modelConfig]){if(error)*error=@"Cannot change models in an existing conversation";return nil;} if(r.busy){if(error)*error=@"Conversation already has an in-flight request";return nil;} BOOL exact=r&&[r.requestHash isEqual:hash]; if(r.uncertain){if(error)*error=@"Previous upstream delivery is uncertain; resend disabled";return nil;} if(r&&requestID.length&&[r.requestID isEqual:requestID]&&!exact){if(error)*error=@"Idempotency key reused with different request";return nil;} BOOL anc=r&&r.reply&&r.count<chain.count&&[r.tip isEqual:chain[r.count]]; if(r&&!exact&&!anc){if(error)*error=@"Conversation history diverged; explicit new ID required";return nil;}
    if(!r){if(_records.count>=kDVMaxRecords){if(error)*error=@"Conversation store is full; refusing unbound conversation";return nil;} r=[DVConversationRecord new];r.identifier=NSUUID.UUID.UUIDString;r.scope=scope;r.modelConfig=modelConfig;r.explicitID=explicitID?:@"";r.sessionID=@"";[_records addObject:r];}
    DVConversationLease*l=[DVConversationLease new];l.identifier=r.identifier;l.sessionID=r.sessionID?:@"";l.prefixCount=exact?0:r.count;l.cachedMessage=exact?r.reply:nil;l.bridgeFingerprint=r.bridgeFingerprint?:@"";l.bridgeInstalled=r.bridgeInstalled;l.formatCorrectionUsed=r.formatCorrectionUsed; r.busy=YES;r.requestHash=hash;r.requestID=requestID?:@""; if(![self save]){r.busy=NO;if(error)*error=@"Could not durably reserve conversation; refusing upstream request";return nil;} return l;
  }
}
- (void)setBridgeFingerprint:(NSString *)fingerprint lease:(DVConversationLease *)l { @synchronized(self){ l.bridgeFingerprint=fingerprint?:@""; } }
- (BOOL)reserveFormatCorrectionForLease:(DVConversationLease *)l error:(NSString **)error { @synchronized(self){ DVConversationRecord*r=[self record:l]; if(!r){if(error)*error=@"Conversation lease not found";return NO;} if(self.persistenceBroken){if(error)*error=self.durabilityError?:@"Conversation persistence is unavailable";return NO;} if(l.formatCorrectionUsed||r.formatCorrectionUsed){if(error)*error=@"Format correction budget already consumed";return NO;} l.formatCorrectionUsed=YES; r.formatCorrectionUsed=YES; if(![self save]){if(error)*error=self.durabilityError?:@"Could not reserve format correction";return NO;} return YES; } }
- (BOOL)attachSession:(NSString *)sid lease:(DVConversationLease *)l error:(NSString **)error { @synchronized(self){DVConversationRecord*r=[self record:l];if(!r){if(error)*error=@"Conversation lease not found";return NO;}r.sessionID=sid?:@"";l.sessionID=r.sessionID;if(![self save]){if(error)*error=@"Could not durably bind upstream session";return NO;}return YES;} }
- (void)attachSession:(NSString *)sid lease:(DVConversationLease *)l { (void)[self attachSession:sid lease:l error:NULL]; }
- (void)finishLease:(DVConversationLease *)l messages:(NSArray *)messages reply:(NSDictionary *)reply uncertain:(BOOL)uncertain { @synchronized(self){DVConversationRecord*r=[self record:l];if(!r)return;r.formatCorrectionUsed = r.formatCorrectionUsed || l.formatCorrectionUsed; if(reply && !uncertain){ NSMutableArray*h=[messages mutableCopy];[h addObject:reply];r.tip=[self.class digest:h];r.count=h.count;r.reply=DVSafe(reply); r.bridgeInstalled=l.bridgeInstalled; if(l.bridgeFingerprint.length) r.bridgeFingerprint=l.bridgeFingerprint; } r.uncertain=uncertain;r.busy=NO;if(!reply&&!r.sessionID.length&&!uncertain)[_records removeObject:r];[self save];} }
@end
