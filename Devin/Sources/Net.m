#import "Bridge.h"
#import <sys/socket.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <netdb.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <string.h>
#import <stdlib.h>
#import <errno.h>
#import <fcntl.h>
#import <stdint.h>
#import <math.h>

NSString *const kDevinAuthChanged = @"devin.authChanged";

@implementation AuthStore

+ (instancetype)shared {
  static AuthStore *s;
  static dispatch_once_t once;
  dispatch_once(&once, ^{ s = [AuthStore new]; });
  return s;
}

- (NSString *)webToken { return [[NSUserDefaults standardUserDefaults] stringForKey:@"devin.webToken"] ?: @""; }
- (void)setWebToken:(NSString *)v {
  [[NSUserDefaults standardUserDefaults] setObject:v ?: @"" forKey:@"devin.webToken"];
  dispatch_async(dispatch_get_main_queue(), ^{
    [[NSNotificationCenter defaultCenter] postNotificationName:kDevinAuthChanged object:nil];
  });
}

- (NSString *)orgId { return [[NSUserDefaults standardUserDefaults] stringForKey:@"devin.orgId"] ?: @""; }
- (void)setOrgId:(NSString *)v {
  [[NSUserDefaults standardUserDefaults] setObject:v ?: @"" forKey:@"devin.orgId"];
}

- (NSString *)apiKey { return [[NSUserDefaults standardUserDefaults] stringForKey:@"devin.apiKey"] ?: @""; }
- (void)setApiKey:(NSString *)v {
  [[NSUserDefaults standardUserDefaults] setObject:v ?: @"" forKey:@"devin.apiKey"];
  dispatch_async(dispatch_get_main_queue(), ^{
    [[NSNotificationCenter defaultCenter] postNotificationName:kDevinAuthChanged object:nil];
  });
}

- (BOOL)hasWeb { return self.webToken.length > 0; }
- (BOOL)hasKey { return self.apiKey.length > 0; }
- (BOOL)ready { return self.hasWeb || self.hasKey; }

- (void)clearWeb { self.webToken = @""; self.orgId = @""; }

@end

#pragma mark - 请求

@interface HttpRequest ()
@property (nonatomic) BOOL cancellationFlag;
@property (nonatomic) BOOL handlingFinished;
@property (nonatomic, copy) void (^cancellationHandler)(void);
@end

@implementation HttpRequest
- (BOOL)cancelled { @synchronized (self) { return self.cancellationFlag; } }
- (void)whenCancelled:(void (^)(void))handler {
  BOOL invoke = NO;
  @synchronized (self) {
    if (self.handlingFinished) return;
    invoke = self.cancellationFlag;
    if (!invoke) self.cancellationHandler = handler;
  }
  if (invoke && handler) handler();
}
- (void)cancel {
  void (^handler)(void) = nil;
  @synchronized (self) {
    if (self.cancellationFlag || self.handlingFinished) return;
    self.cancellationFlag = YES; handler = self.cancellationHandler; self.cancellationHandler = nil;
  }
  if (handler) handler();
}
- (void)finishHandling {
  @synchronized (self) { self.handlingFinished = YES; self.cancellationHandler = nil; }
}
- (NSDictionary *)json {
  if (self.body.length == 0) return @{};
  id o = [NSJSONSerialization JSONObjectWithData:self.body options:0 error:NULL];
  return [o isKindOfClass:[NSDictionary class]] ? o : @{};
}
- (NSString *)header:(NSString *)name { return self.headers[name.lowercaseString]; }
@end

@implementation HttpResponse
- (instancetype)init {
  if ((self = [super init])) {
    _status = 200;
    _headers = [NSMutableDictionary dictionary];
    _body = [NSData data];
  }
  return self;
}
+ (instancetype)json:(id)obj status:(NSInteger)status {
  HttpResponse *r = [HttpResponse new];
  r.status = status;
  r.headers[@"Content-Type"] = @"application/json; charset=utf-8";
  NSData *d = [NSJSONSerialization isValidJSONObject:obj]
    ? [NSJSONSerialization dataWithJSONObject:obj options:0 error:NULL]
    : [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
  r.body = d ?: [NSData data];
  return r;
}
@end

#pragma mark - HTTP

#define HTTP_HEADER_LIMIT (64u * 1024u)
#define HTTP_BODY_LIMIT (12u * 1024u * 1024u)
#define HTTP_WIRE_LIMIT (HTTP_BODY_LIMIT + 256u * 1024u)

/* HTTP_C_BEGIN */
typedef struct {
  size_t headerEnd, bodyStart, consumed, bodyLength;
  size_t methodLength, targetStart, targetLength;
  int chunked, expectContinue, keepAlive, http11;
} HTTPFrame;

static int HTTPToken(unsigned char c) {
  return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
    (c >= '0' && c <= '9') || (c && strchr("!#$%&'*+-.^_`|~", c) != NULL);
}
static int HTTPEqual(const unsigned char *p, size_t n, const char *s) {
  if (strlen(s) != n) return 0;
  for (size_t i = 0; i < n; i++) {
    unsigned char c = p[i];
    if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
    if (c != (unsigned char)s[i]) return 0;
  }
  return 1;
}
static size_t HTTPLine(const unsigned char *p, size_t n, size_t start) {
  for (size_t i = start; i + 1 < n; i++)
    if (p[i] == '\r' && p[i + 1] == '\n') return i;
  return SIZE_MAX;
}
static void HTTPTrim(const unsigned char *p, size_t *a, size_t *z) {
  while (*a < *z && (p[*a] == ' ' || p[*a] == '\t')) ++*a;
  while (*z > *a && (p[*z - 1] == ' ' || p[*z - 1] == '\t')) --*z;
}
static int HTTPHasToken(const unsigned char *p, size_t n, const char *token) {
  for (size_t a = 0; a < n;) {
    size_t z = a;
    while (z < n && p[z] != ',') z++;
    size_t next = z + 1, start = a;
    HTTPTrim(p, &start, &z);
    if (HTTPEqual(p + start, z - start, token)) return 1;
    a = next;
  }
  return 0;
}
static int HTTPHeader(const unsigned char *p, size_t a, size_t z, size_t *colon) {
  size_t c = a;
  while (c < z && p[c] != ':') {
    if (!p[c] || !HTTPToken(p[c])) return 0;
    c++;
  }
  if (c == a || c == z) return 0;
  for (size_t i = c + 1; i < z; i++)
    if ((p[i] < 32 && p[i] != '\t') || p[i] == 127) return 0;
  *colon = c;
  return 1;
}
static int HTTPChunkSize(const unsigned char *p, size_t a, size_t z, size_t *size) {
  size_t value = 0, digits = 0;
  while (a < z && p[a] != ';') {
    unsigned char c = p[a++];
    int d = c >= '0' && c <= '9' ? c - '0' :
      c >= 'a' && c <= 'f' ? c - 'a' + 10 :
      c >= 'A' && c <= 'F' ? c - 'A' + 10 : -1;
    if (d < 0) return 400;
    if (value > (HTTP_BODY_LIMIT - (size_t)d) / 16) return 413;
    value = value * 16 + (size_t)d;
    digits++;
  }
  if (!digits) return 400;
  for (; a < z; a++) if (p[a] < 32 || p[a] == 127) return 400;
  *size = value;
  return 0;
}
static int HTTPScan(const unsigned char *p, size_t n, HTTPFrame *f) {
  memset(f, 0, sizeof(*f));
  size_t sep = SIZE_MAX;
  for (size_t i = 0; i + 3 < n && i <= HTTP_HEADER_LIMIT; i++) {
    if (!memcmp(p + i, "\r\n\r\n", 4)) { sep = i; break; }
  }
  if (sep == SIZE_MAX) return n > HTTP_HEADER_LIMIT ? -431 : 0;
  if (sep + 4 > HTTP_HEADER_LIMIT) return -431;
  f->headerEnd = sep;
  f->bodyStart = sep + 4;
  size_t line = HTTPLine(p, sep + 2, 0), a = 0;
  if (line == SIZE_MAX) return -400;
  while (a < line && p[a] != ' ') {
    if (!p[a] || !HTTPToken(p[a])) return -400;
    a++;
  }
  if (!a || a == line) return -400;
  f->methodLength = a++;
  f->targetStart = a;
  while (a < line && p[a] != ' ') {
    if (p[a] <= 32 || p[a] == 127) return -400;
    a++;
  }
  f->targetLength = a - f->targetStart;
  if (!f->targetLength || a == line) return -400;
  a++;
  if (line - a != 8 || memcmp(p + a, "HTTP/1.", 7) || (p[a + 7] != '0' && p[a + 7] != '1')) return -400;
  f->http11 = p[a + 7] == '1';
  int seenLength = 0, seenTE = 0, closeToken = 0, keepToken = 0;
  size_t length = 0;
  a = line + 2;
  while (a < sep) {
    size_t z = HTTPLine(p, sep + 2, a), colon;
    if (z == SIZE_MAX || !HTTPHeader(p, a, z, &colon)) return -400;
    size_t v = colon + 1, end = z;
    HTTPTrim(p, &v, &end);
    if (HTTPEqual(p + a, colon - a, "content-length")) {
      if (seenLength++ || v == end) return -400;
      for (size_t i = v; i < end; i++) {
        if (p[i] < '0' || p[i] > '9') return -400;
        unsigned digit = p[i] - '0';
        if (length > (HTTP_BODY_LIMIT - digit) / 10) return -413;
        length = length * 10 + digit;
      }
    } else if (HTTPEqual(p + a, colon - a, "transfer-encoding")) {
      if (seenTE++ || !HTTPEqual(p + v, end - v, "chunked")) return -400;
      f->chunked = 1;
    } else if (HTTPEqual(p + a, colon - a, "expect")) {
      if (!HTTPEqual(p + v, end - v, "100-continue") || !f->http11) return -417;
      f->expectContinue = 1;
    } else if (HTTPEqual(p + a, colon - a, "connection")) {
      closeToken |= HTTPHasToken(p + v, end - v, "close");
      keepToken |= HTTPHasToken(p + v, end - v, "keep-alive");
    }
    a = z + 2;
  }
  if (seenTE && (seenLength || !f->http11)) return -400;
  f->keepAlive = !closeToken && (f->http11 || keepToken);
  if (!f->chunked) {
    if (n - f->bodyStart < length) return 0;
    f->bodyLength = length;
    f->consumed = f->bodyStart + length;
    return 1;
  }
  size_t cursor = f->bodyStart, decoded = 0;
  for (;;) {
    size_t z = HTTPLine(p, n, cursor), size = 0;
    if (z == SIZE_MAX) return n - cursor > HTTP_HEADER_LIMIT || n > HTTP_WIRE_LIMIT ? -413 : 0;
    if (z - cursor > HTTP_HEADER_LIMIT || z > HTTP_WIRE_LIMIT) return -413;
    int e = HTTPChunkSize(p, cursor, z, &size);
    if (e) return -e;
    cursor = z + 2;
    if (!size) {
      size_t trailers = cursor;
      for (;;) {
        z = HTTPLine(p, n, cursor);
        if (z == SIZE_MAX) return n - trailers > HTTP_HEADER_LIMIT ? -431 : 0;
        if (z + 2 - trailers > HTTP_HEADER_LIMIT || z + 2 > HTTP_WIRE_LIMIT) return -431;
        if (z == cursor) {
          f->bodyLength = decoded;
          f->consumed = z + 2;
          return 1;
        }
        size_t colon;
        if (!HTTPHeader(p, cursor, z, &colon)) return -400;
        if (HTTPEqual(p + cursor, colon - cursor, "content-length") ||
            HTTPEqual(p + cursor, colon - cursor, "transfer-encoding")) return -400;
        cursor = z + 2;
      }
    }
    if (size > HTTP_BODY_LIMIT - decoded) return -413;
    if (size + 2 > n - cursor) return n > HTTP_WIRE_LIMIT ? -413 : 0;
    if (p[cursor + size] != '\r' || p[cursor + size + 1] != '\n') return -400;
    decoded += size;
    cursor += size + 2;
    if (cursor > HTTP_WIRE_LIMIT) return -413;
  }
}
/* HTTP_C_END */

@class HTTPConnection;
@interface HttpServer ()
@property (nonatomic, copy) HttpResponse * (^handler)(HttpRequest *);
@property (nonatomic, assign) int listenFd;
@property (nonatomic, strong) dispatch_queue_t netQueue;
@property (nonatomic, strong) dispatch_queue_t workQueue;
@property (nonatomic, strong) NSMutableSet<HTTPConnection *> *conns;
@property (nonatomic, strong) dispatch_source_t acceptSource;
@property (nonatomic, strong) dispatch_source_t timer;
@property (nonatomic, strong) dispatch_group_t resources;
@property (nonatomic, assign) uint16_t port;
- (void)acceptLoop:(int)fd;
@end

@interface HTTPConnection : NSObject
@property (nonatomic, weak) HttpServer *server;
@property (nonatomic) int fd;
@property (nonatomic, strong) dispatch_source_t reader;
@property (nonatomic, strong) dispatch_source_t writer;
@property (nonatomic, strong) NSMutableData *input;
@property (nonatomic, strong) NSMutableData *output;
@property (nonatomic, strong) HttpRequest *activeRequest;
@property (nonatomic) NSUInteger offset;
@property (nonatomic) BOOL closed, busy, continued, readEOF, writing, finishing, keepAlive, http11, streaming, streamEnded;
@property (nonatomic) NSTimeInterval activity, progress, deadline;
- (void)close;
- (void)read;
- (void)process;
- (void)flush;
- (void)enqueue:(NSData *)data;
- (void)respond:(HttpResponse *)response request:(HttpRequest *)request;
@end

static NSTimeInterval HTTPNow(void) { return NSProcessInfo.processInfo.systemUptime; }
static NSString *HTTPReason(NSInteger code) {
  switch (code) {
    case 200: return @"OK"; case 201: return @"Created"; case 204: return @"No Content";
    case 304: return @"Not Modified"; case 400: return @"Bad Request";
    case 401: return @"Unauthorized"; case 403: return @"Forbidden"; case 404: return @"Not Found";
    case 405: return @"Method Not Allowed"; case 408: return @"Request Timeout";
    case 413: return @"Payload Too Large"; case 417: return @"Expectation Failed";
    case 429: return @"Too Many Requests"; case 431: return @"Request Header Fields Too Large";
    case 500: return @"Internal Server Error"; case 502: return @"Bad Gateway";
    case 504: return @"Gateway Timeout"; default: return @"Response";
  }
}

@implementation HTTPConnection
- (void)close {
  if (self.closed) return;
  self.closed = YES;
  [self.activeRequest cancel]; self.activeRequest = nil;
  if (self.reader) { dispatch_source_cancel(self.reader); self.reader = nil; }
  if (self.writer) {
    if (!self.writing) dispatch_resume(self.writer);
    dispatch_source_cancel(self.writer);
    self.writer = nil;
  }
  [self.server.conns removeObject:self];
  self.input = nil;
  self.output = nil;
}
- (void)enqueue:(NSData *)data {
  if (self.closed || !data.length) return;
  NSUInteger pending = self.output.length - self.offset;
  NSUInteger limit = self.streaming ? 2u * 1024u * 1024u : 32u * 1024u * 1024u;
  if (data.length > limit || pending > limit - data.length) { [self close]; return; }
  if (!pending) { [self.output setLength:0]; self.offset = 0; self.progress = HTTPNow(); }
  else if (self.offset > 65536) { [self.output replaceBytesInRange:NSMakeRange(0, self.offset) withBytes:NULL length:0]; self.offset = 0; }
  [self.output appendData:data];
  [self flush];
}
- (void)flush {
  if (self.closed) return;
  NSUInteger budget = 256u * 1024u;
  while (self.offset < self.output.length && budget) {
    size_t count = MIN(budget, self.output.length - self.offset);
    ssize_t n = send(self.fd, (const uint8_t *)self.output.bytes + self.offset, count, 0);
    if (n > 0) { self.offset += (NSUInteger)n; budget -= (NSUInteger)n; self.progress = HTTPNow(); continue; }
    if (n < 0 && errno == EINTR) continue;
    if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) break;
    [self close]; return;
  }
  BOOL pending = self.offset < self.output.length;
  if (pending && !self.writing) { self.writing = YES; dispatch_resume(self.writer); }
  else if (!pending && self.writing) { self.writing = NO; dispatch_suspend(self.writer); }
  if (!pending) {
    [self.output setLength:0]; self.offset = 0;
    if (self.finishing) {
      self.finishing = NO;
      [self.activeRequest finishHandling]; self.activeRequest = nil;
      if (!self.keepAlive) { [self close]; return; }
      self.busy = NO;
      self.continued = NO;
      self.activity = HTTPNow();
      [self process];
    }
  }
}
- (void)read {
  if (self.closed || self.readEOF) return;
  uint8_t bytes[16384];
  NSUInteger budget = 256u * 1024u;
  while (budget) {
    ssize_t n = recv(self.fd, bytes, MIN(sizeof(bytes), budget), 0);
    if (n > 0) {
      [self.input appendBytes:bytes length:(NSUInteger)n];
      self.activity = HTTPNow(); budget -= (NSUInteger)n;
      if (self.input.length > HTTP_WIRE_LIMIT) { [self close]; return; }
      [self process];
      if (self.closed) return;
      continue;
    }
    if (n < 0 && errno == EINTR) continue;
    if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return;
    if (n < 0) { [self close]; return; }
    self.readEOF = YES;
    dispatch_source_cancel(self.reader); self.reader = nil;
    if (!self.busy) [self process];
    return;
  }
}
- (void)process {
  if (self.closed || self.busy) return;
  HttpServer *server = self.server;
  if (!server) { [self close]; return; }
  HTTPFrame frame;
  int result = HTTPScan(self.input.bytes, self.input.length, &frame);
  if (result < 0) {
    HttpRequest *req = [HttpRequest new]; req.method = @"GET"; req.keepAlive = NO;
    self.busy = YES; self.http11 = YES;
    [self respond:[HttpResponse json:@{@"error": HTTPReason(-result)} status:-result] request:req];
    return;
  }
  if (!result) {
    if (self.readEOF) { [self close]; return; }
    if (!self.continued && frame.expectContinue) {
      self.continued = YES;
      [self enqueue:[@"HTTP/1.1 100 Continue\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding]];
    }
    return;
  }
  const uint8_t *p = self.input.bytes;
  HttpRequest *req = [HttpRequest new];
  req.method = [[NSString alloc] initWithBytes:p length:frame.methodLength encoding:NSASCIIStringEncoding];
  NSString *target = [[NSString alloc] initWithBytes:p + frame.targetStart length:frame.targetLength encoding:NSUTF8StringEncoding];
  if (!target) target = [[NSString alloc] initWithBytes:p + frame.targetStart length:frame.targetLength encoding:NSISOLatin1StringEncoding];
  NSString *head = [[NSString alloc] initWithBytes:p length:frame.headerEnd encoding:NSISOLatin1StringEncoding];
  NSArray<NSString *> *lines = [head componentsSeparatedByString:@"\r\n"];
  NSMutableDictionary *headers = [NSMutableDictionary dictionary];
  for (NSUInteger i = 1; i < lines.count; i++) {
    NSRange colon = [lines[i] rangeOfString:@":"];
    NSString *key = [lines[i] substringToIndex:colon.location].lowercaseString;
    NSString *value = [[lines[i] substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    headers[key] = headers[key] ? [NSString stringWithFormat:@"%@, %@", headers[key], value] : value;
  }
  req.headers = headers; req.keepAlive = frame.keepAlive;
  NSMutableData *body = [NSMutableData dataWithCapacity:frame.bodyLength];
  if (!frame.chunked) [body appendBytes:p + frame.bodyStart length:frame.bodyLength];
  else {
    size_t cursor = frame.bodyStart;
    for (;;) {
      size_t z = HTTPLine(p, frame.consumed, cursor), size = 0;
      HTTPChunkSize(p, cursor, z, &size); cursor = z + 2;
      if (!size) break;
      [body appendBytes:p + cursor length:size]; cursor += size + 2;
    }
  }
  req.body = body;
  NSRange q = [target rangeOfString:@"?"];
  req.path = q.location == NSNotFound ? target : [target substringToIndex:q.location];
  NSMutableDictionary *query = [NSMutableDictionary dictionary];
  if (q.location != NSNotFound) for (NSString *pair in [[target substringFromIndex:q.location + 1] componentsSeparatedByString:@"&"]) {
    NSRange equal = [pair rangeOfString:@"="];
    NSString *key = equal.location == NSNotFound ? pair : [pair substringToIndex:equal.location];
    NSString *value = equal.location == NSNotFound ? @"" : [pair substringFromIndex:equal.location + 1];
    query[key.stringByRemovingPercentEncoding ?: key] = value.stringByRemovingPercentEncoding ?: value;
  }
  req.query = query;
  [self.input replaceBytesInRange:NSMakeRange(0, frame.consumed) withBytes:NULL length:0];
  self.busy = YES; self.http11 = frame.http11;
  double timeout = [NSUserDefaults.standardUserDefaults doubleForKey:@"devin.timeout"];
  self.deadline = HTTPNow() + (isfinite(timeout) && timeout > 0 ? timeout : 900) + 180;
  self.activeRequest = req;
  dispatch_async(server.workQueue, ^{
    @autoreleasepool {
      if (req.cancelled) return;
      HttpResponse *response = server.handler(req) ?: [HttpResponse json:@{@"error": @"No response"} status:500];
      dispatch_async(server.netQueue, ^{ if (!self.closed) [self respond:response request:req]; });
    }
  });
}
- (void)respond:(HttpResponse *)response request:(HttpRequest *)request {
  HttpServer *server = self.server;
  if (self.closed || !server) return;
  BOOL noBody = [request.method isEqualToString:@"HEAD"] || response.status == 204 || response.status == 304 || response.status < 200;
  self.streaming = response.streamBlock != nil && !noBody;
  self.keepAlive = request.keepAlive && !self.streaming;
  NSMutableDictionary *headers = [NSMutableDictionary dictionary];
  for (NSString *key in response.headers) {
    id value = response.headers[key];
    if (![key isKindOfClass:NSString.class] || ![value isKindOfClass:NSString.class]) continue;
    NSData *name = [key dataUsingEncoding:NSASCIIStringEncoding];
    BOOL valid = name.length > 0;
    for (NSUInteger i = 0; i < name.length; i++) if (!HTTPToken(((const uint8_t *)name.bytes)[i])) valid = NO;
    if (!valid || [value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) continue;
    NSString *lower = key.lowercaseString;
    if ([@[@"content-length", @"transfer-encoding", @"connection", @"keep-alive", @"trailer"] containsObject:lower]) continue;
    headers[lower] = value;
  }
  headers[@"access-control-allow-origin"] = @"*";
  headers[@"access-control-allow-headers"] = @"*";
  headers[@"access-control-allow-methods"] = @"GET, POST, HEAD, OPTIONS";
  headers[@"connection"] = self.keepAlive ? @"keep-alive" : @"close";
  if (self.streaming) {
    headers[@"content-type"] = headers[@"content-type"] ?: @"text/event-stream; charset=utf-8";
    headers[@"cache-control"] = @"no-cache";
    if (self.http11) headers[@"transfer-encoding"] = @"chunked";
  } else if (response.status >= 200 && response.status != 204 && response.status != 304) {
    headers[@"content-length"] = [NSString stringWithFormat:@"%lu", (unsigned long)response.body.length];
  }
  NSMutableString *head = [NSMutableString stringWithFormat:@"HTTP/1.%d %ld %@\r\n", self.http11 ? 1 : 0, (long)response.status, HTTPReason(response.status)];
  for (NSString *key in headers) [head appendFormat:@"%@: %@\r\n", key, headers[key]];
  [head appendString:@"\r\n"];
  [self enqueue:[head dataUsingEncoding:NSUTF8StringEncoding]];
  if (self.closed) return;
  if (!self.streaming) {
    if (!noBody) [self enqueue:response.body];
    self.finishing = YES;
    [self flush];
    return;
  }
  __weak HTTPConnection *weakSelf = self;
  dispatch_queue_t queue = server.netQueue;
  dispatch_async(server.workQueue, ^{
    @autoreleasepool {
      if (request.cancelled) return;
      response.streamBlock(^(NSData *chunk) {
        NSData *copy = [chunk copy];
        if (!copy.length) return;
        dispatch_sync(queue, ^{
          HTTPConnection *c = weakSelf;
          if (!c || c.closed || c.streamEnded) return;
          if (!c.http11) { [c enqueue:copy]; return; }
          NSMutableData *out = [[NSString stringWithFormat:@"%lx\r\n", (unsigned long)copy.length] dataUsingEncoding:NSASCIIStringEncoding].mutableCopy;
          [out appendData:copy]; [out appendBytes:"\r\n" length:2];
          [c enqueue:out];
        });
      }, ^{
        dispatch_sync(queue, ^{
          HTTPConnection *c = weakSelf;
          if (!c || c.closed || c.streamEnded) return;
          c.streamEnded = YES;
          if (c.http11) [c enqueue:[@"0\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding]];
          c.finishing = YES; [c flush];
        });
      });
    }
  });
}
@end

@implementation HttpServer
- (instancetype)initWithHandler:(HttpResponse * (^)(HttpRequest *))handler {
  if ((self = [super init])) {
    _handler = [handler copy]; _listenFd = -1;
    _netQueue = dispatch_queue_create("devin.http", DISPATCH_QUEUE_SERIAL);
    dispatch_queue_set_specific(_netQueue, (__bridge const void *)self, (void *)1, NULL);
    _workQueue = dispatch_queue_create("devin.http.work", DISPATCH_QUEUE_CONCURRENT);
    _conns = [NSMutableSet set];
    _resources = dispatch_group_create();
  }
  return self;
}
- (BOOL)startOnPort:(uint16_t)port loopbackOnly:(BOOL)loopback error:(NSError **)error {
  [self stop];
  __block BOOL ok = NO;
  __block int failure = 0;
  void (^start)(void) = ^{
    int fd = socket(AF_INET, SOCK_STREAM, 0), on = 1;
    if (fd < 0) { failure = errno; return; }
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on));
    if (fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK) < 0) { failure = errno; close(fd); return; }
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET; addr.sin_port = htons(port);
    addr.sin_addr.s_addr = htonl(loopback ? INADDR_LOOPBACK : INADDR_ANY);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) || listen(fd, 32)) { failure = errno; close(fd); return; }
    socklen_t length = sizeof(addr);
    if (!getsockname(fd, (struct sockaddr *)&addr, &length)) self.port = ntohs(addr.sin_port);
    self.listenFd = fd;
    __weak HttpServer *weakSelf = self;
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, self.netQueue);
    dispatch_source_set_event_handler(source, ^{ [weakSelf acceptLoop:fd]; });
    dispatch_group_t resources = self.resources;
    dispatch_group_enter(resources);
    dispatch_source_set_cancel_handler(source, ^{ close(fd); dispatch_group_leave(resources); });
    self.acceptSource = source; dispatch_resume(source);
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.netQueue);
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), 5 * NSEC_PER_SEC, NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{
      HttpServer *s = weakSelf;
      NSTimeInterval now = HTTPNow();
      for (HTTPConnection *c in s.conns.allObjects) {
        if ((!c.busy && now - c.activity > 30) ||
            (c.busy && c.deadline > 0 && now > c.deadline) ||
            (c.output.length > c.offset && now - c.progress > 30)) { [c close]; continue; }
        if (c.streaming && !c.streamEnded && now - c.progress >= 15) {
          [c enqueue:[(c.http11 ? @"3\r\n:\n\n\r\n" : @":\n\n") dataUsingEncoding:NSASCIIStringEncoding]];
        }
      }
    });
    self.timer = timer; dispatch_resume(timer); ok = YES;
  };
  if (dispatch_get_specific((__bridge const void *)self)) start(); else dispatch_sync(self.netQueue, start);
  if (!ok && error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:failure userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"监听失败：%s", strerror(failure)]}];
  if (ok && self.onState) self.onState(YES);
  return ok;
}
- (void)acceptLoop:(int)fd {
  if (fd != self.listenFd) return;
  for (unsigned count = 0; count < 32; count++) {
    int client = accept(fd, NULL, NULL);
    if (client < 0) { if (errno == EINTR) { count--; continue; } return; }
    int on = 1;
    if (self.conns.count >= 32 ||
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on)) ||
        fcntl(client, F_SETFL, fcntl(client, F_GETFL, 0) | O_NONBLOCK) < 0) { close(client); continue; }
    setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &on, sizeof(on));
    HTTPConnection *c = [HTTPConnection new];
    c.server = self; c.fd = client;
    c.input = [NSMutableData data]; c.output = [NSMutableData data];
    c.activity = c.progress = HTTPNow();
    dispatch_source_t reader = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)client, 0, self.netQueue);
    dispatch_source_t writer = dispatch_source_create(DISPATCH_SOURCE_TYPE_WRITE, (uintptr_t)client, 0, self.netQueue);
    __block int sources = 2;
    dispatch_group_t resources = self.resources;
    dispatch_group_enter(resources);
    void (^releaseFd)(void) = ^{ if (--sources == 0) { close(client); dispatch_group_leave(resources); } };
    __weak HTTPConnection *weakConn = c;
    dispatch_source_set_event_handler(reader, ^{ @autoreleasepool { [weakConn read]; } });
    dispatch_source_set_event_handler(writer, ^{ @autoreleasepool { [weakConn flush]; } });
    dispatch_source_set_cancel_handler(reader, releaseFd);
    dispatch_source_set_cancel_handler(writer, releaseFd);
    c.reader = reader; c.writer = writer;
    [self.conns addObject:c]; dispatch_resume(reader);
  }
}
- (void)stop {
  void (^stop)(void) = ^{
    self.listenFd = -1;
    if (self.acceptSource) { dispatch_source_cancel(self.acceptSource); self.acceptSource = nil; }
    if (self.timer) { dispatch_source_cancel(self.timer); self.timer = nil; }
    for (HTTPConnection *c in self.conns.allObjects) [c close];
  };
  if (dispatch_get_specific((__bridge const void *)self)) stop();
  else {
    dispatch_sync(self.netQueue, stop);
    dispatch_group_wait(self.resources, DISPATCH_TIME_FOREVER);
  }
}
- (void)dealloc {
  dispatch_source_t acceptSource = _acceptSource, timer = _timer;
  NSArray *connections = _conns.allObjects;
  dispatch_async(_netQueue, ^{
    if (acceptSource) dispatch_source_cancel(acceptSource);
    if (timer) dispatch_source_cancel(timer);
    for (HTTPConnection *c in connections) [c close];
  });
}
@end
