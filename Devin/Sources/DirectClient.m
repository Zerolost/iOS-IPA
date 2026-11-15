// Self-test: clang -x c -DDIRECTCLIENT_WIRE_TEST DirectClient.m -o /tmp/dc-wire && /tmp/dc-wire
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <limits.h>
#include <stdlib.h>

#define DC_FRAME_LIMIT (16u * 1024u * 1024u)
#define DC_TOTAL_LIMIT (64u * 1024u * 1024u)

static size_t DCVarintWrite(uint64_t value, uint8_t out[10]) {
    size_t n = 0;
    do { out[n++] = (uint8_t)((value & 127) | (value >= 128 ? 128 : 0)); value >>= 7; } while (value);
    return n;
}
static int DCVarintRead(const uint8_t *p, size_t n, size_t *offset, uint64_t *value) {
    uint64_t v = 0;
    for (unsigned i = 0; i < 10; ++i) {
        if (*offset >= n) return 0;
        uint8_t b = p[(*offset)++];
        if (i == 9 && b > 1) return 0;
        v |= (uint64_t)(b & 127) << (7 * i);
        if (!(b & 128)) { *value = v; return 1; }
    }
    return 0;
}
// 1=field, 0=end, -1=malformed. Supports all non-group protobuf wire types.
static int DCNext(const uint8_t *p, size_t n, size_t *o, uint32_t *field,
                  unsigned *wire, const uint8_t **bytes, size_t *length, uint64_t *value) {
    if (*o == n) return 0;
    uint64_t key = 0, size = 0;
    if (!DCVarintRead(p,n,o,&key) || (key >> 3) == 0 || (key >> 3) > 0x1fffffff) return -1;
    *field = (uint32_t)(key >> 3); *wire = key & 7; *bytes = NULL; *length = 0; *value = 0;
    switch (*wire) {
        case 0: return DCVarintRead(p,n,o,value) ? 1 : -1;
        case 1: size = 8; break;
        case 2: if (!DCVarintRead(p,n,o,&size)) return -1; break;
        case 5: size = 4; break;
        default: return -1;
    }
    if (size > n - *o) return -1;
    *bytes = p + *o; *length = (size_t)size; *o += (size_t)size;
    return 1;
}
// 0=incomplete, 1=complete, -1=unsupported/oversized; compressed frames fail closed.
static int DCFrame(const uint8_t *p, size_t n, uint8_t *flag, size_t *length) {
    if (n < 5) return 0;
    *flag = p[0];
    *length = ((size_t)p[1] << 24) | ((size_t)p[2] << 16) | ((size_t)p[3] << 8) | p[4];
    if ((*flag != 0 && *flag != 2) || *length > DC_FRAME_LIMIT) return -1;
    return n - 5 >= *length ? 1 : 0;
}

#if !defined(DIRECTCLIENT_WIRE_TEST) || defined(DIRECTCLIENT_USAGE_TEST)
typedef struct {
  uint64_t tokens[4];
  unsigned present;
} DCUsage;

static int DCUsageTotals(const DCUsage *usage, uint64_t *prompt, uint64_t *total) {
  uint64_t input = usage->tokens[0];
  if (usage->tokens[2] > INT64_MAX - input) return 0;
  input += usage->tokens[2];
  if (usage->tokens[3] > INT64_MAX - input) return 0;
  input += usage->tokens[3];
  if (usage->tokens[1] > INT64_MAX - input) return 0;
  *prompt = input;
  *total = input + usage->tokens[1];
  return 1;
}

static int DCUsageDecode(const uint8_t *data, size_t size, DCUsage *usage) {
  DCUsage next = *usage;
  size_t offset = 0, length = 0;
  uint32_t field = 0;
  unsigned wire = 0;
  const uint8_t *bytes = NULL;
  uint64_t value = 0;
  int status = 0;
  while ((status = DCNext(data,size,&offset,&field,&wire,&bytes,&length,&value)) > 0) {
    if (field < 2 || field > 5) continue;
    if (wire != 0 || value > INT64_MAX) return 0;
    unsigned index = field - 2;
    next.tokens[index] = value;
    next.present |= 1u << index;
  }
  if (status < 0) return 0;
  *usage = next;
  return 1;
}

static int DCUsageResponse(const uint8_t *data, size_t size, DCUsage *usage) {
  DCUsage decoded = {0};
  DCUsage next = *usage;
  size_t offset = 0, length = 0;
  uint32_t field = 0;
  unsigned wire = 0;
  const uint8_t *bytes = NULL;
  uint64_t value = 0;
  int status = 0;
  while ((status = DCNext(data,size,&offset,&field,&wire,&bytes,&length,&value)) > 0) {
    if (field == 7 && (wire != 2 || !DCUsageDecode(bytes,length,&decoded))) return 0;
  }
  for (unsigned index = 0; index < 4; index++) {
    if (!(decoded.present & (1u << index))) continue;
    if (decoded.tokens[index] || !next.tokens[index]) next.tokens[index] = decoded.tokens[index];
    next.present |= 1u << index;
  }
  uint64_t prompt = 0, total = 0;
  if (status < 0 || !DCUsageTotals(&next,&prompt,&total)) return 0;
  *usage = next;
  return 1;
}
#endif

#if !defined(DIRECTCLIENT_WIRE_TEST) || defined(DIRECTCLIENT_TOOL_TEST)
#define DC_TOOL_LIMIT 128u
#define DC_TOOL_FRAGMENT_LIMIT 65536u
#define DC_TOOL_ID_LIMIT 128u
#define DC_TOOL_NAME_LIMIT 64u

typedef struct {
  const uint8_t *bytes[4];
  size_t lengths[4];
} DCToolDelta;
typedef struct {
  char id[DC_TOOL_ID_LIMIT + 1];
  char upstreamID[DC_TOOL_ID_LIMIT + 1];
  char name[DC_TOOL_NAME_LIMIT + 1];
  uint8_t *arguments;
  size_t length, capacity;
} DCTool;
typedef struct {
  DCTool calls[DC_TOOL_LIMIT];
  size_t count, fragments;
  int active;
} DCToolTracker;
typedef int (*DCObjectValidator)(const uint8_t *, size_t);

static int DCIdentifier(const uint8_t *p, size_t n, int name) {
  if (!n || n > (name ? DC_TOOL_NAME_LIMIT : DC_TOOL_ID_LIMIT)) return 0;
  for (size_t i = 0; i < n; i++) {
    unsigned char c = p[i];
    if (name) {
      if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
            (c >= '0' && c <= '9') || c == '_' || c == '-')) return 0;
    } else if (c < 33 || c > 126) return 0;
  }
  return 1;
}
static int DCToolDecode(const uint8_t *p, size_t n, DCToolDelta *delta) {
  memset(delta, 0, sizeof(*delta));
  size_t offset = 0, length = 0;
  uint32_t field = 0;
  unsigned wire = 0, seen = 0;
  const uint8_t *bytes = NULL;
  uint64_t value = 0;
  int rc;
  while ((rc = DCNext(p,n,&offset,&field,&wire,&bytes,&length,&value)) > 0) {
    if (field < 1 || field > 4) continue;
    if (wire != 2 || (seen & (1u << field))) return 0;
    seen |= 1u << field;
    delta->bytes[field-1] = bytes;
    delta->lengths[field-1] = length;
  }
  return rc == 0;
}
static void DCToolClear(DCToolTracker *tracker) {
  for (size_t i = 0; i < tracker->count; i++) free(tracker->calls[i].arguments);
  memset(tracker, 0, sizeof(*tracker));
  tracker->active = -1;
}
static int DCToolFeed(DCToolTracker *tracker, const DCToolDelta *delta, DCObjectValidator object) {
  if (++tracker->fragments > DC_TOOL_FRAGMENT_LIMIT || delta->lengths[3]) return 0;
  char id[DC_TOOL_ID_LIMIT+1] = {0}, name[DC_TOOL_NAME_LIMIT+1] = {0};
  if (delta->lengths[0]) {
    if (!DCIdentifier(delta->bytes[0],delta->lengths[0],0)) return 0;
    memcpy(id,delta->bytes[0],delta->lengths[0]);
  }
  if (delta->lengths[1]) {
    if (!DCIdentifier(delta->bytes[1],delta->lengths[1],1)) return 0;
    memcpy(name,delta->bytes[1],delta->lengths[1]);
  }
  if (!id[0] && !name[0] && !delta->lengths[2]) return 1;
  int index = -1;
  for (size_t i = 0; id[0] && i < tracker->count; i++) {
    if (!strcmp(id,tracker->calls[i].upstreamID)) { index = (int)i; break; }
  }
  if (index < 0 && tracker->active >= 0) {
    DCTool *current = &tracker->calls[tracker->active];
    int continues = !(id[0] && current->upstreamID[0]);
    if (continues && name[0] && current->name[0]) {
      if (strcmp(name,current->name) || object(current->arguments,current->length)) continues = 0;
      size_t end = current->length, start = 0;
      while (end && strchr(" \t\r\n",current->arguments[end-1])) end--;
      while (start < delta->lengths[2] && strchr(" \t\r\n",delta->bytes[2][start])) start++;
      if (end && !strchr("[,:",current->arguments[end-1]) && start < delta->lengths[2] && delta->bytes[2][start] == '{') continues = 0;
    }
    if (continues) index = tracker->active;
  }
  if (index < 0) {
    if (tracker->count == DC_TOOL_LIMIT) return 0;
    index = (int)tracker->count++;
  }
  DCTool *call = &tracker->calls[index];
  if (name[0] && call->name[0] && strcmp(name,call->name)) return 0;
  if (call->length && delta->lengths[2]) {
    size_t end = call->length, start = 0;
    while (end && (call->arguments[end-1] == ' ' || call->arguments[end-1] == '\t' || call->arguments[end-1] == '\r' || call->arguments[end-1] == '\n')) end--;
    while (start < delta->lengths[2] && (delta->bytes[2][start] == ' ' || delta->bytes[2][start] == '\t' || delta->bytes[2][start] == '\r' || delta->bytes[2][start] == '\n')) start++;
    if (start < delta->lengths[2] && end && call->arguments[end-1] == '}' && object(call->arguments,call->length)) return 0;
  }
  if (id[0]) {
    memcpy(call->upstreamID,id,sizeof(id));
    memcpy(call->id,id,sizeof(id));
  }
  if (name[0]) memcpy(call->name,name,sizeof(name));
  if (delta->lengths[2] > DC_FRAME_LIMIT - call->length) return 0;
  size_t needed = call->length + delta->lengths[2];
  if (needed > call->capacity) {
    size_t capacity = call->capacity ? call->capacity : 256;
    while (capacity < needed) capacity *= 2;
    uint8_t *next = realloc(call->arguments,capacity);
    if (!next) return 0;
    call->arguments = next;
    call->capacity = capacity;
  }
  if (delta->lengths[2]) memcpy(call->arguments+call->length,delta->bytes[2],delta->lengths[2]);
  call->length = needed;
  tracker->active = index;
  return 1;
}
static int DCToolValidate(const DCToolTracker *tracker, DCObjectValidator object) {
  for (size_t i = 0; i < tracker->count; i++) {
    const DCTool *call = &tracker->calls[i];
    if (!DCIdentifier((const uint8_t *)call->name,strlen(call->name),1) || !object(call->arguments,call->length)) return 0;
    for (size_t j = 0; call->id[0] && j < i; j++) if (!strcmp(call->id,tracker->calls[j].id)) return 0;
  }
  return 1;
}

#endif

#ifdef DIRECTCLIENT_WIRE_TEST
#include <assert.h>
#include <stdio.h>
int main(void) {
    uint8_t b[10]; uint64_t values[] = {0,1,127,128,255,16384,UINT64_MAX};
    for (size_t i=0;i<sizeof(values)/sizeof(*values);i++) {
        size_t n=DCVarintWrite(values[i],b),o=0; uint64_t v=0;
        assert(DCVarintRead(b,n,&o,&v) && o==n && v==values[i]);
        if(n>1) { o=0; assert(!DCVarintRead(b,n-1,&o,&v)); }
    }
    uint32_t f; unsigned w; const uint8_t *p; size_t l,o=0; uint64_t v;
    const uint8_t fields[]={0xfa,1,3,'i','o','s',0xa0,1,1,0xad,1,0,0,0,0};
    assert(DCNext(fields,sizeof(fields),&o,&f,&w,&p,&l,&v)==1 && f==31 && w==2 && l==3 && !memcmp(p,"ios",3));
    assert(DCNext(fields,sizeof(fields),&o,&f,&w,&p,&l,&v)==1 && f==20 && w==0 && v==1);
    assert(DCNext(fields,sizeof(fields),&o,&f,&w,&p,&l,&v)==1 && w==5);
    assert(DCNext(fields,sizeof(fields),&o,&f,&w,&p,&l,&v)==0);
    const uint8_t bad[][3]={{0,0,0},{0x0a,5,0},{0x0b,0,0}};
    for(size_t i=0;i<3;i++){o=0;assert(DCNext(bad[i],3,&o,&f,&w,&p,&l,&v)==-1);}
    memset(b,0xff,10); o=0; assert(!DCVarintRead(b,10,&o,&v));
    uint8_t flag; size_t len;
    const uint8_t frame[]={0,0,0,0,3,0x1a,1,'x',2,0,0,0,2,'{','}'};
    for(size_t n=0;n<8;n++) assert(DCFrame(frame,n,&flag,&len)==0);
    assert(DCFrame(frame,sizeof(frame),&flag,&len)==1 && flag==0 && len==3);
    assert(DCFrame(frame+8,sizeof(frame)-8,&flag,&len)==1 && flag==2 && len==2);
    const uint8_t oversized[]={0,1,0,0,1}, compressed[]={1,0,0,0,0}, flags[]={4,0,0,0,0};
    assert(DCFrame(oversized,5,&flag,&len)==-1);
    assert(DCFrame(compressed,5,&flag,&len)==-1);
    assert(DCFrame(flags,5,&flag,&len)==-1);
    puts("DirectClient wire tests PASS: varint, overflow, tags 20/31, fixed32, truncation, frames, limits, flags");
    return 0;
}
#else
#import "DirectClient.h"
#import <CommonCrypto/CommonDigest.h>
#import <math.h>

NSString * const DirectClientErrorDomain = @"DirectClientErrorDomain";
static NSString *DCString(id x) { return [x isKindOfClass:NSString.class] ? x : @""; }
static NSError *DCError(NSInteger code, NSInteger status, NSString *message, NSString *connectCode) {
    NSMutableDictionary *info = [@{NSLocalizedDescriptionKey:message, @"http_status":@(status)} mutableCopy];
    if (connectCode.length) info[@"connect_code"] = connectCode;
    return [NSError errorWithDomain:DirectClientErrorDomain code:code userInfo:info];
}
static void DCV(NSMutableData *d, uint64_t v) { uint8_t b[10]; size_t n=DCVarintWrite(v,b); [d appendBytes:b length:n]; }
static void DCInt(NSMutableData *d, unsigned f, uint64_t v) { DCV(d,((uint64_t)f<<3)); DCV(d,v); }
static void DCBytes(NSMutableData *d, unsigned f, NSData *v) { DCV(d,((uint64_t)f<<3)|2); DCV(d,v.length); [d appendData:v]; }
static void DCText(NSMutableData *d, unsigned f, NSString *s) { DCBytes(d,f,[s dataUsingEncoding:NSUTF8StringEncoding]); }
static void DCDouble(NSMutableData *d, unsigned f, double v) {
    DCV(d,((uint64_t)f<<3)|1); uint64_t bits=0; memcpy(&bits,&v,8);
    uint8_t b[8]; for(unsigned i=0;i<8;i++) b[i]=(uint8_t)(bits>>(8*i)); [d appendBytes:b length:8];
}
static NSString *DCFingerprint(NSString *token) {
    NSMutableString *out=[NSMutableString string];
    for(unsigned i=0;out.length<732;i++) {
        NSData *seed=[[NSString stringWithFormat:@"devin2api-%@-%u",token,i] dataUsingEncoding:NSUTF8StringEncoding];
        unsigned char hash[CC_SHA256_DIGEST_LENGTH]; CC_SHA256(seed.bytes,(CC_LONG)seed.length,hash);
        for(unsigned j=0;j<sizeof(hash);j++) [out appendFormat:@"%02x",hash[j]];
    }
    return [out substringToIndex:732];
}
static NSString *DCSessionToken(NSString *value) {
  NSString *prefix = @"devin-session-token$";
  NSString *raw = [value hasPrefix:prefix] ? [value substringFromIndex:prefix.length] : value;
  NSArray<NSString *> *parts = [raw componentsSeparatedByString:@"."];
  if (parts.count != 3) return nil;
  NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"] invertedSet];
  for (NSString *part in parts) if (!part.length || [part rangeOfCharacterFromSet:invalid].location != NSNotFound) return nil;
  return [prefix stringByAppendingString:raw];
}
static int DCJSONObject(const uint8_t *bytes, size_t length) {
  if (!length) return 0;
  NSData *data = [NSData dataWithBytes:bytes length:length];
  NSString *string = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
  if (!string) return 0;
  return [[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] isKindOfClass:NSDictionary.class];
}
static BOOL DCValidIdentifier(id value, BOOL name) {
  if (![value isKindOfClass:NSString.class]) return NO;
  NSData *data = [value dataUsingEncoding:NSUTF8StringEncoding];
  return data && DCIdentifier(data.bytes,data.length,name);
}
static BOOL DCValidArguments(id value) {
  if (![value isKindOfClass:NSString.class]) return NO;
  NSData *data = [value dataUsingEncoding:NSUTF8StringEncoding];
  return data.length <= DC_FRAME_LIMIT && DCJSONObject(data.bytes,data.length);
}
static NSDictionary *DCFunction(NSDictionary *tool) {
  return tool[@"function"] ?: tool;
}
static NSArray *DCHistory(NSArray *messages, NSString *prompt) {
  NSMutableArray *turns = [NSMutableArray array];
  NSMutableDictionary *calls = [NSMutableDictionary dictionary], *results = [NSMutableDictionary dictionary];
  for (id item in messages) {
    if (![item isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *message = item;
    if (message[@"images"]) return nil;
    NSString *role = DCString(message[@"role"]);
    NSUInteger source = 0;
    if ([role isEqualToString:@"user"]) source = 1;
    else if ([role isEqualToString:@"assistant"]) source = 2;
    else if ([role isEqualToString:@"tool"]) source = 4;
    else if (message[@"role"]) return nil;
    if (message[@"source"]) {
      id value = message[@"source"];
      if (![value isKindOfClass:NSNumber.class]) return nil;
      double raw = [value doubleValue];
      if ((raw != 1 && raw != 2 && raw != 4) || (source && raw != source)) return nil;
      source = [value unsignedIntegerValue];
    }
    if (!source) return nil;
    id rawCalls = message[@"tool_calls"];
    if (rawCalls && (source != 2 || ![rawCalls isKindOfClass:NSArray.class])) return nil;
    NSArray *toolCalls = rawCalls ?: @[];
    if (toolCalls.count > DC_TOOL_LIMIT) return nil;
    id text = message[@"text"] ?: message[@"content"];
    if (source == 2 && toolCalls.count && (!text || text == NSNull.null)) text = @"";
    if (![text isKindOfClass:NSString.class] || ![text dataUsingEncoding:NSUTF8StringEncoding]) return nil;
    NSMutableDictionary *turn = [@{@"source":@(source),@"text":text} mutableCopy];
    for (id raw in toolCalls) {
      if (![raw isKindOfClass:NSDictionary.class]) return nil;
      NSDictionary *call = raw;
      if (![DCString(call[@"type"]) isEqualToString:@"function"] || ![call[@"function"] isKindOfClass:NSDictionary.class]) return nil;
      NSDictionary *function = call[@"function"];
      NSString *callID = call[@"id"];
      if (!DCValidIdentifier(callID,NO) || !DCValidIdentifier(function[@"name"],YES) ||
          !DCValidArguments(function[@"arguments"]) || calls[callID]) return nil;
      calls[callID] = call;
    }
    if (toolCalls.count) turn[@"tool_calls"] = toolCalls;
    if (source == 4) {
      NSString *callID = message[@"tool_call_id"];
      if (!DCValidIdentifier(callID,NO) || results[callID]) return nil;
      turn[@"tool_call_id"] = callID;
      results[callID] = turn;
    } else if (message[@"tool_call_id"]) return nil;
    [turns addObject:turn];
  }
  if (calls.count != results.count) return nil;
  for (NSString *callID in calls) if (!results[callID]) return nil;
  NSMutableArray *ordered = [NSMutableArray array];
  for (NSDictionary *turn in turns) {
    if ([turn[@"source"] unsignedIntegerValue] == 4) continue;
    [ordered addObject:turn];
    for (NSDictionary *call in turn[@"tool_calls"]) [ordered addObject:results[call[@"id"]]];
  }
  if (prompt.length) [ordered addObject:@{@"source":@1,@"text":prompt}];
  return ordered.count ? ordered : nil;
}
static NSData *DCChoice(id value, NSSet *names) {
  NSMutableData *choice = [NSMutableData data];
  if (!value || [value isEqual:@"auto"]) {
    if (!names.count) DCText(choice,1,@"none");
  } else if ([value isEqual:@"none"]) DCText(choice,1,@"none");
  else if ([value isEqual:@"required"]) {
    if (!names.count) return nil;
    DCText(choice,1,@"required");
  } else if ([value isKindOfClass:NSDictionary.class]) {
    if (![DCString(value[@"type"]) isEqualToString:@"function"] || ![value[@"function"] isKindOfClass:NSDictionary.class]) return nil;
    NSString *name = value[@"function"][@"name"];
    if (!DCValidIdentifier(name,YES) || ![names containsObject:name]) return nil;
    DCText(choice,2,name);
  } else return nil;
  return choice;
}

static BOOL DCGenerationNumber(NSNumber *value, BOOL integer, double maximum) {
  if (!value) return YES;
  if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) return NO;
  if (integer) return !CFNumberIsFloatType((__bridge CFNumberRef)value) && value.longLongValue > 0 && value.unsignedLongLongValue <= INT64_MAX;
  return isfinite(value.doubleValue) && value.doubleValue >= 0 && value.doubleValue <= maximum;
}

static NSData *DCBuild(NSString *prompt, NSString *token, NSString *model, NSString *system,
                       NSArray *messages, NSArray *tools, NSString *sessionID, id toolChoice, BOOL disableParallel,
                       uint64_t maxOutputTokens, double temperature, double topP, NSError **error) {
    NSMutableData *out=[NSMutableData data], *meta=[NSMutableData data];
    NSMutableData *cfg=nil, *sess=nil, *body=nil, *cache=[NSMutableData data];
    DCInt(cache,1,1);
    DCText(meta,1,@"chisel"); DCText(meta,2,@"3000.2.17"); DCText(meta,3,token);
    DCText(meta,4,@"en"); DCText(meta,5,@"ios"); DCText(meta,7,@"3000.2.17");
    DCText(meta,12,@"chisel"); DCText(meta,31,DCFingerprint(token)); DCBytes(out,1,meta);
    DCText(out,2,system.length ? system : @"You are a helpful assistant.");
    DCBytes(out,13,cache);
  NSArray *turns = DCHistory(messages,prompt);
  NSUInteger lastSource = 0, turnIndex = 0;
  NSMutableSet *names = [NSMutableSet set];
  NSData *choice = nil;
  if (!turns) goto invalid;
  for (NSDictionary *turn in turns) {
    NSUInteger source = [turn[@"source"] unsignedIntegerValue];
    NSMutableData *p = [NSMutableData data];
    DCText(p,1,NSUUID.UUID.UUIDString.lowercaseString);
    DCInt(p,2,source); DCText(p,3,turn[@"text"]);
    for (NSDictionary *call in turn[@"tool_calls"]) {
      NSDictionary *function = call[@"function"];
      NSMutableData *encoded = [NSMutableData data];
      DCText(encoded,1,call[@"id"]); DCText(encoded,2,function[@"name"]);
      DCText(encoded,3,function[@"arguments"]); DCBytes(p,6,encoded);
    }
    if (source == 4) DCText(p,7,turn[@"tool_call_id"]);
    if (++turnIndex == turns.count) DCBytes(p,8,cache);
    DCBytes(out,3,p); lastSource = source;
  }
    DCInt(out,7,5);
    cfg=[NSMutableData data];
  DCInt(cfg,1,1); DCInt(cfg,2,maxOutputTokens); DCInt(cfg,3,400); DCDouble(cfg,5,temperature);
  DCInt(cfg,7,40); DCDouble(cfg,8,topP); DCBytes(out,8,cfg);
    for(id item in tools) {
        if(![item isKindOfClass:NSDictionary.class]) goto invalid;
        NSDictionary *t=item;
        if (t[@"function"]) {
          if (![DCString(t[@"type"]) isEqualToString:@"function"] || ![t[@"function"] isKindOfClass:NSDictionary.class]) goto invalid;
          t = DCFunction(t);
        } else if (t[@"type"] && ![DCString(t[@"type"]) isEqualToString:@"function"]) goto invalid;
        NSString *name = t[@"name"];
        if (!DCValidIdentifier(name,YES) || [names containsObject:name]) goto invalid;
        [names addObject:name];
        id schema=t[@"parameters"] ?: @{@"type":@"object",@"properties":@{}};
        NSData *json=nil;
        if([schema isKindOfClass:NSString.class]) {
            json=[schema dataUsingEncoding:NSUTF8StringEncoding];
            if(![[NSJSONSerialization JSONObjectWithData:json options:0 error:NULL] isKindOfClass:NSDictionary.class]) goto invalid;
        } else if([schema isKindOfClass:NSDictionary.class] && [NSJSONSerialization isValidJSONObject:schema]) {
            json=[NSJSONSerialization dataWithJSONObject:schema options:0 error:NULL];
        }
        if(!json) goto invalid;
        NSMutableData *tdata=[NSMutableData data]; DCText(tdata,1,name);
        if(DCString(t[@"description"]).length) DCText(tdata,2,t[@"description"]);
        DCBytes(tdata,3,json);
        if (![toolChoice isEqual:@"none"]) DCBytes(out,10,tdata);
    }
  choice = DCChoice(toolChoice,names);
  if (!choice) goto invalid;
  if (choice.length) DCBytes(out,12,choice);
  if (disableParallel) DCInt(out,11,1);
    sess=[NSMutableData data]; DCText(sess,1,sessionID); DCInt(sess,2,1); DCInt(sess,3,4);
    if(lastSource==1) DCInt(sess,4,14);
    DCBytes(out,15,sess); DCText(out,16,NSUUID.UUID.UUIDString.lowercaseString);
    DCInt(out,20,1); DCText(out,21,model); DCText(out,22,NSUUID.UUID.UUIDString.lowercaseString);
    DCText(out,27,[sessionID stringByReplacingOccurrencesOfString:@"-" withString:@""]);
    if(out.length>DC_FRAME_LIMIT) { *error=DCError(413,0,@"Request exceeds 16 MiB",nil); return nil; }
    uint32_t n=(uint32_t)out.length;
    uint8_t header[5]={0,(uint8_t)(n>>24),(uint8_t)(n>>16),(uint8_t)(n>>8),(uint8_t)n};
    body=[NSMutableData dataWithBytes:header length:5]; [body appendData:out]; return body;
invalid:
    *error=DCError(400,0,@"Invalid text/tool history, call-result association, tool schema or tool choice",nil); return nil;
}

static NSDictionary<NSString *, id> *DCUsageDictionary(const DCUsage *usage) {
  uint64_t prompt = 0, total = 0;
  if (!usage->present || !DCUsageTotals(usage,&prompt,&total)) return nil;
  NSMutableDictionary<NSString *, id> *result = [@{
    @"prompt_tokens":(usage->present & 13u) == 13u ? (id)@(prompt) : NSNull.null,
    @"completion_tokens":(usage->present & 2u) ? (id)@(usage->tokens[1]) : NSNull.null,
    @"total_tokens":usage->present == 15u ? (id)@(total) : NSNull.null
  } mutableCopy];
  NSMutableDictionary<NSString *, NSNumber *> *details = [NSMutableDictionary dictionary];
  if (usage->present & (1u << 2)) details[@"cache_write_tokens"] = @(usage->tokens[2]);
  if (usage->present & (1u << 3)) details[@"cached_tokens"] = @(usage->tokens[3]);
  if (details.count) result[@"prompt_tokens_details"] = details;
  return result;
}

static NSArray<NSString *> *DCUsageFields(const DCUsage *usage) {
  NSArray<NSString *> *names = @[@"input_tokens",@"output_tokens",@"cache_write_tokens",@"cache_read_tokens"];
  NSMutableArray<NSString *> *fields = [NSMutableArray array];
  for (unsigned index = 0; index < 4; index++) {
    if (usage->present & (1u << index)) [fields addObject:names[index]];
  }
  return [fields copy];
}

@interface DCCall : NSObject <NSURLSessionDataDelegate, NSURLSessionTaskDelegate> {
  DCToolTracker _tracker;
  DCUsage _usage;
}
@property(nonatomic,copy) NSSet *toolNames;
@property(nonatomic,copy) id toolChoice;
@property(nonatomic) BOOL disableParallelToolCalls;
@property(nonatomic,strong) NSURLSession *session;
@property(nonatomic,strong) NSURLSessionDataTask *task;
@property(nonatomic,copy) DirectClientCompletion completion;
@property(nonatomic,copy) NSString *sessionID;
@property(nonatomic,strong) NSMutableData *buffer;
@property(nonatomic,strong) NSMutableData *text;
@property(nonatomic,strong) NSMutableData *thinking;
@property(nonatomic,strong) NSMutableArray *toolDeltas;
@property(nonatomic,strong) NSError *failure;
@property(nonatomic) NSInteger status;
@property(nonatomic) uint64_t stop;
@property(nonatomic) NSUInteger received;
@property(nonatomic) BOOL ended;
@property(nonatomic) BOOL finished;
- (void)finish:(NSError *)error;
@end

@implementation DCCall
- (instancetype)init {
    if((self=[super init])) {
        _buffer=[NSMutableData data]; _text=[NSMutableData data]; _thinking=[NSMutableData data];
        _toolDeltas=[NSMutableArray array];
        _tracker.active = -1;
    }
    return self;
}
- (void)dealloc { DCToolClear(&_tracker); }
- (NSError *)protocolError:(NSString *)message { return DCError(502,self.status,message,nil); }
- (NSArray *)assembledTools {
  if (!DCToolValidate(&_tracker,DCJSONObject)) return nil;
  if (self.stop == 7 || self.stop == 13 || (self.stop == 10 && !_tracker.count)) return nil;
  if (_tracker.count && (self.stop == 1 || self.stop == 3 || self.stop == 5 || self.stop == 9 || self.stop == 11)) return nil;
  if (([self.toolChoice isEqual:@"required"] || [self.toolChoice isKindOfClass:NSDictionary.class]) && !_tracker.count) return nil;
  if ([self.toolChoice isEqual:@"none"] && _tracker.count) return nil;
  if (self.disableParallelToolCalls && _tracker.count > 1) return nil;
  NSString *forced = [self.toolChoice isKindOfClass:NSDictionary.class] ? self.toolChoice[@"function"][@"name"] : nil;
  NSMutableArray *calls = [NSMutableArray array];
  NSMutableSet *ids = [NSMutableSet set];
  for (size_t i = 0; i < _tracker.count; i++) {
    if (_tracker.calls[i].id[0]) [ids addObject:[NSString stringWithUTF8String:_tracker.calls[i].id]];
  }
  for (size_t i = 0; i < _tracker.count; i++) {
    DCTool *call = &_tracker.calls[i];
    NSString *name = [NSString stringWithUTF8String:call->name];
    if (![self.toolNames containsObject:name] || (forced && ![forced isEqual:name])) return nil;
    NSString *callID = [NSString stringWithUTF8String:call->id];
    if (!callID.length) {
      do { callID = [@"call_" stringByAppendingString:NSUUID.UUID.UUIDString.lowercaseString]; } while ([ids containsObject:callID]);
      [ids addObject:callID];
    }
    NSString *arguments = [[NSString alloc] initWithBytes:call->arguments length:call->length encoding:NSUTF8StringEncoding];
    if (!arguments) return nil;
    [calls addObject:@{@"id":callID,@"type":@"function",@"function":@{@"name":name,@"arguments":arguments}}];
  }
  return calls;
}
- (BOOL)parseProto:(NSData *)frame {
  DCUsage nextUsage = _usage;
  if (!DCUsageResponse(frame.bytes,frame.length,&nextUsage)) return NO;
    size_t o=0,len=0; uint32_t field=0; unsigned wire=0; uint64_t value=0; const uint8_t *bytes=NULL; int rc;
    while((rc=DCNext(frame.bytes,frame.length,&o,&field,&wire,&bytes,&len,&value))>0) {
      if (((field == 3 || field == 6 || field == 9) && wire != 2) || (field == 5 && wire != 0)) return NO;
        if(wire==2 && (field==3 || field==9)) {
            [(field==3 ? self.text : self.thinking) appendBytes:bytes length:len];
        } else if(field==5 && wire==0 && value) self.stop=value;
        else if(field==6 && wire==2) {
          DCToolDelta decoded;
          if (!DCToolDecode(bytes,len,&decoded) || !DCToolFeed(&_tracker,&decoded,DCJSONObject)) {
            self.failure = [self protocolError:@"Invalid tool fragment or tool limit exceeded"];
            return NO;
          }
          if (self.toolDeltas.count < 128) {
            NSMutableDictionary *delta = [NSMutableDictionary dictionary];
            for (NSUInteger i = 0; i < 4; i++) {
              if (!decoded.bytes[i]) continue;
              NSString *key = @[@"id",@"name",@"arguments",@"invalid_arguments"][i];
              NSData *raw = [NSData dataWithBytes:decoded.bytes[i] length:decoded.lengths[i]];
              NSString *string = [[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding];
              delta[key] = string ?: @"";
              if (!string) delta[[key stringByAppendingString:@"_base64"]] = [raw base64EncodedStringWithOptions:0];
            }
            [self.toolDeltas addObject:delta];
          }
        }
    }
  if (rc == 0) _usage = nextUsage;
  return rc == 0;
}
- (void)consume {
    while(self.buffer.length && !self.failure) {
        if(self.ended) { self.failure=[self protocolError:@"Bytes after Connect end-of-stream"]; break; }
        uint8_t flag=0; size_t len=0;
        int rc=DCFrame(self.buffer.bytes,self.buffer.length,&flag,&len);
        if(rc==0) break;
        if(rc<0) { self.failure=[self protocolError:@"Unsupported flags/compression or oversized Connect frame"]; break; }
        NSData *payload=[self.buffer subdataWithRange:NSMakeRange(5,len)];
        [self.buffer replaceBytesInRange:NSMakeRange(0,5+len) withBytes:NULL length:0];
        if(flag==2) {
            self.ended=YES;
            id json=[NSJSONSerialization JSONObjectWithData:payload options:0 error:NULL];
            if(![json isKindOfClass:NSDictionary.class]) { self.failure=[self protocolError:@"Invalid Connect end-of-stream JSON"]; break; }
            id upstream=json[@"error"];
            if(upstream && upstream!=NSNull.null) {
                NSString *code=[upstream isKindOfClass:NSDictionary.class] ? DCString(upstream[@"code"]) : @"";
                // Do not forward arbitrary server messages: they may echo credentials.
                NSSet *known=[NSSet setWithArray:@[@"canceled",@"unknown",@"invalid_argument",@"deadline_exceeded",@"not_found",@"already_exists",@"permission_denied",@"resource_exhausted",@"failed_precondition",@"aborted",@"out_of_range",@"unimplemented",@"internal",@"unavailable",@"data_loss",@"unauthenticated"]];
                if(![known containsObject:code]) code=@"unknown";
                self.failure=DCError(502,self.status,@"Upstream Connect error",code);
            }
        } else if(![self parseProto:payload]) {
            if(!self.failure) self.failure=[self protocolError:@"Malformed response protobuf"];
        }
    }
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task
 didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))handler {
    if(![response isKindOfClass:NSHTTPURLResponse.class]) {
        self.failure=[self protocolError:@"Expected HTTP response"]; handler(NSURLSessionResponseCancel); return;
    }
    self.status=((NSHTTPURLResponse *)response).statusCode;
    if(self.status!=200) {
        self.failure=DCError(self.status,self.status,[NSString stringWithFormat:@"Upstream HTTP %ld",(long)self.status],nil);
        handler(NSURLSessionResponseCancel); return;
    }
    handler(NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    if(self.failure || self.finished) return;
    if(data.length>DC_TOTAL_LIMIT-self.received) {
        self.failure=[self protocolError:@"Response exceeds 64 MiB"]; [task cancel]; return;
    }
    self.received+=data.length;
    [self.buffer appendData:data]; [self consume];
    if(self.failure) [task cancel];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
 willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest * _Nullable))handler {
    // Never forward Authorization or the token-bearing body to a redirected host/path.
    self.status=response.statusCode;
    self.failure=DCError(response.statusCode,response.statusCode,@"Redirect refused",nil); handler(nil);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    NSError *failure=self.failure;
    if(!failure && error) {
        NSString *message=error.code==NSURLErrorTimedOut ? @"Direct request timed out" :
                          error.code==NSURLErrorCancelled ? @"Direct request cancelled" : @"Direct transport failed";
        // Deliberately omit underlying URLSession error/userInfo, requests, and bodies.
        failure=DCError(error.code,self.status,message,nil);
    }
    if(!failure && (!self.ended || self.buffer.length)) failure=[self protocolError:@"Truncated Connect stream or missing end-of-stream"];
    [self finish:failure];
}
- (void)finish:(NSError *)error {
    if(self.finished) return; self.finished=YES;
    NSString *text=[[NSString alloc] initWithData:self.text encoding:NSUTF8StringEncoding];
    NSString *thinking=[[NSString alloc] initWithData:self.thinking encoding:NSUTF8StringEncoding];
    if(!error && (!text || !thinking)) error=[self protocolError:@"Invalid UTF-8 output"];
  NSArray *calls = error ? nil : [self assembledTools];
  if (!error && !calls) error = [self protocolError:@"Incomplete, invalid or disallowed tool output"];
  NSString *finish = calls.count ? @"tool_calls" : @"stop";
  if (self.stop == 1 || self.stop == 3 || self.stop == 5 || self.stop == 9) finish = @"length";
  else if (self.stop == 11) finish = @"content_filter";
  NSDictionary<NSString *, id> *usage = DCUsageDictionary(&_usage);
  NSDictionary *result = @{@"text":text ?: @"",@"thinking":thinking ?: @"",@"stop_reason":@(self.stop),
    @"usage":usage ?: (id)NSNull.null, @"usage_source":usage ? @"actual" : @"unknown",
    @"usage_fields":DCUsageFields(&_usage),
    @"http_status":@(self.status),@"session_id":self.sessionID,@"tool_deltas":[self.toolDeltas copy],
    @"tool_calls":error ? @[] : calls,@"finish_reason":error ? (id)NSNull.null : finish,
    @"tool_deltas_truncated":@(self.toolDeltas.count < _tracker.fragments)};
    DirectClientCompletion callback=self.completion; self.completion=nil;
    [self.session finishTasksAndInvalidate]; self.session=nil; self.task=nil;
    dispatch_async(dispatch_get_main_queue(), ^{ callback(result,error); });
}
@end

@implementation DirectClient
- (instancetype)init {
    if((self=[super init])) {
        _baseURL=[NSURL URLWithString:@"https://server.codeium.com"];
        _contentType=@"application/connect+proto"; _timeout=300; _idleTimeout=60;
    }
    return self;
}
- (NSURLSessionDataTask *)sendPrompt:(NSString *)prompt token:(NSString *)token model:(NSString *)model
                             system:(NSString *)system messages:(NSArray<NSDictionary *> *)messages
                              tools:(NSArray<NSDictionary *> *)tools completion:(DirectClientCompletion)completion {
    if(!completion) return nil;
    NSURL *base=[self.baseURL copy];
    NSString *host=base.host.lowercaseString;
    BOOL local=[@[@"localhost",@"127.0.0.1",@"::1",@"[::1]"] containsObject:host ?: @""];
    BOOL urlOK=host.length && !base.user && !base.password && !base.query && !base.fragment &&
        ([base.scheme.lowercaseString isEqualToString:@"https"] || (local && [base.scheme.lowercaseString isEqualToString:@"http"]));
    BOOL tokenOK=[token isKindOfClass:NSString.class] && token.length && token.length<=65536 &&
        [token rangeOfCharacterFromSet:[NSCharacterSet characterSetWithRange:NSMakeRange(0,33)]].location==NSNotFound &&
        [token rangeOfCharacterFromSet:[NSCharacterSet characterSetWithRange:NSMakeRange(127,65536-127)]].location==NSNotFound;
    BOOL typesOK=[prompt isKindOfClass:NSString.class] && [system isKindOfClass:NSString.class] &&
        [model isKindOfClass:NSString.class] && [messages isKindOfClass:NSArray.class] && [tools isKindOfClass:NSArray.class];
    BOOL configOK=isfinite(self.timeout) && self.timeout>0 && isfinite(self.idleTimeout) && self.idleTimeout>0 &&
        [@[@"application/proto",@"application/connect+proto"] containsObject:self.contentType];
    if(!urlOK || !tokenOK || !typesOK || !configOK) {
        NSError *error=DCError(400,0,@"Invalid direct-client configuration or arguments",nil);
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil,error); }); return nil;
    }
    token = DCSessionToken(token);
    if (!token.length) {
      NSError *invalidToken = DCError(400,0,@"Expected CLI session JWT",nil);
      dispatch_async(dispatch_get_main_queue(), ^{ completion(nil,invalidToken); }); return nil;
    }
    NSString *sessionID=NSUUID.UUID.UUIDString.lowercaseString;
    NSError *error=nil;
  id toolChoice = [self.toolChoice copy];
  BOOL disableParallel = self.disableParallelToolCalls;
  NSNumber *maxOutputTokens = [self.maxOutputTokens copy];
  NSNumber *temperature = [self.temperature copy];
  NSNumber *topP = [self.topP copy];
  if (!DCGenerationNumber(maxOutputTokens,YES,0) || !DCGenerationNumber(temperature,NO,2) || !DCGenerationNumber(topP,NO,1)) {
    NSError *invalidGeneration = DCError(400,0,@"Invalid maxOutputTokens, temperature or topP",nil);
    dispatch_async(dispatch_get_main_queue(), ^{ completion(nil,invalidGeneration); });
    return nil;
  }
  NSData *body = DCBuild(prompt,token,model,system,messages,tools,sessionID,toolChoice,disableParallel,
    maxOutputTokens ? maxOutputTokens.unsignedLongLongValue : 128000,
    temperature ? temperature.doubleValue : 1.0,topP ? topP.doubleValue : 0.95,&error);
    if(!body) { dispatch_async(dispatch_get_main_queue(), ^{ completion(nil,error); }); return nil; }
    NSURL *url=[base URLByAppendingPathComponent:@"exa.api_server_pb.ApiServerService/GetChatMessage"];
    NSMutableURLRequest *request=[NSMutableURLRequest requestWithURL:url]; request.HTTPMethod=@"POST"; request.HTTPBody=body;
    request.timeoutInterval=self.idleTimeout;
    [request setValue:self.contentType forHTTPHeaderField:@"Content-Type"];
    [request setValue:[NSString stringWithFormat:@"Basic %@-%@",token,token] forHTTPHeaderField:@"Authorization"];
    [request setValue:@"1" forHTTPHeaderField:@"Connect-Protocol-Version"];
    [request setValue:@"identity" forHTTPHeaderField:@"Connect-Accept-Encoding"];
    [request setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
    [request setValue:@"*/*" forHTTPHeaderField:@"Accept"];
    NSURLSessionConfiguration *config=NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.timeoutIntervalForRequest=self.idleTimeout; config.timeoutIntervalForResource=self.timeout;
    config.HTTPCookieStorage=nil; config.HTTPShouldSetCookies=NO; config.URLCredentialStorage=nil; config.URLCache=nil;
    config.requestCachePolicy=NSURLRequestReloadIgnoringLocalCacheData;
    DCCall *call=[DCCall new]; call.sessionID=sessionID; call.completion=completion;
  NSMutableSet *toolNames = [NSMutableSet set];
  for (NSDictionary *tool in tools) [toolNames addObject:DCFunction(tool)[@"name"]];
  call.toolNames = toolNames; call.toolChoice = toolChoice; call.disableParallelToolCalls = disableParallel;
    NSOperationQueue *queue=[NSOperationQueue new]; queue.maxConcurrentOperationCount=1;
    call.session=[NSURLSession sessionWithConfiguration:config delegate:call delegateQueue:queue];
    call.task=[call.session dataTaskWithRequest:request];
    NSURLSessionDataTask *task=call.task; [task resume]; return task;
}
@end
#endif

