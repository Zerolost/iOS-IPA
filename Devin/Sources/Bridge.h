#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>

NS_ASSUME_NONNULL_BEGIN

#pragma mark - 凭据

@interface AuthStore : NSObject
+ (instancetype)shared;
@property (nonatomic, copy) NSString *webToken;
@property (nonatomic, copy) NSString *orgId;
@property (nonatomic, copy) NSString *apiKey;
@property (nonatomic, readonly) BOOL hasWeb;
@property (nonatomic, readonly) BOOL hasKey;
@property (nonatomic, readonly) BOOL ready;
- (void)clearWeb;
@end

extern NSString *const kDevinAuthChanged;

#pragma mark - HTTP 请求/响应

@interface HttpRequest : NSObject
@property (nonatomic, copy) NSString *method;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *query;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *headers;
@property (nonatomic, strong) NSData *body;
@property (nonatomic, assign) BOOL keepAlive;
@property (nonatomic, readonly) BOOL cancelled;
- (void)whenCancelled:(nullable void (^)(void))handler;
- (void)cancel;
- (void)finishHandling;
- (NSDictionary *)json;
- (nullable NSString *)header:(NSString *)name;
@end

@interface HttpResponse : NSObject
@property (nonatomic, assign) NSInteger status;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *headers;
@property (nonatomic, strong) NSData *body;
// 流式：streamBlock 拿到 write/finish 两个回调
@property (nonatomic, copy, nullable) void (^streamBlock)(void (^write)(NSData *), void (^finish)(void));
+ (instancetype)json:(id)obj status:(NSInteger)status;
@end

#pragma mark - HTTP 服务器

@interface HttpServer : NSObject
- (instancetype)initWithHandler:(HttpResponse * (^)(HttpRequest *))handler;
- (BOOL)startOnPort:(uint16_t)port loopbackOnly:(BOOL)loopback error:(NSError **)error;
- (void)stop;
@property (nonatomic, copy, nullable) void (^onState)(BOOL ok);
@property (nonatomic, readonly) uint16_t port;
@end

#pragma mark - 上游

@interface DevinOrg : NSObject
@property (nonatomic, copy) NSString *orgId;
@property (nonatomic, copy) NSString *name;
@end

@interface DevinClient : NSObject
@property (nonatomic, assign) BOOL webLane;
@property (nonatomic, copy) NSString *token;
@property (nonatomic, copy) NSString *org;
@property (nonatomic, copy) NSString *modelID;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *extraHeaders;
+ (nullable instancetype)current;
- (NSDictionary *)verifyWithError:(NSError **)error;
- (NSArray<DevinOrg *> *)organizationsWithError:(NSError **)error;
- (nullable NSString *)startTask:(NSString *)prompt error:(NSError **)error;
- (NSDictionary *)detail:(NSString *)sid error:(NSError **)error;
// 轮询到终态；tick 每次回调当前状态
- (NSDictionary *)wait:(NSString *)sid timeout:(NSTimeInterval)timeout
                  tick:(void (^_Nullable)(NSDictionary *state, NSInteger n))tick;
+ (NSString *)statusOf:(NSDictionary *)s;
+ (BOOL)isTerminal:(NSDictionary *)s;
+ (NSString *)textOf:(NSDictionary *)s;
+ (NSString *)allTextOf:(NSDictionary *)s;
+ (NSString *)friendlyError:(NSString *)msg status:(NSInteger)code;
+ (NSDictionary *)webBody:(NSString *)devinId prompt:(NSString *)prompt;
+ (NSString *)pretty:(NSDictionary *)o;
@end

#pragma mark - 服务

@interface ProxyLogLine : NSObject
@property (nonatomic, strong) NSDate *time;
@property (nonatomic, copy) NSString *text;
@property (nonatomic, assign) BOOL failed;
@end

@interface ProxyService : NSObject
+ (instancetype)shared;
@property (nonatomic, readonly) BOOL running;
@property (nonatomic, readonly) uint16_t port;
@property (nonatomic, readonly) NSString *endpoint;
@property (nonatomic, copy) void (^onChange)(void);
@property (nonatomic, copy) NSString *localToken;
@property (nonatomic, assign) BOOL requireLocalToken;
@property (nonatomic, assign) BOOL allowLAN;
@property (nonatomic, assign) NSTimeInterval timeout;
@property (nonatomic, assign) uint16_t preferredPort;
@property (nonatomic, readonly) NSArray<ProxyLogLine *> *logs;
@property (nonatomic, copy) NSString *lastSessionJSON;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *learnedHeaders;
@property (nonatomic, readonly) NSArray<DevinOrg *> *orgs;

- (void)start;
- (void)stop;
- (void)note:(NSString *)text failed:(BOOL)failed;
- (void)verifyAsync:(void (^)(NSString *))done;
- (void)probeAsync:(void (^)(NSString *))done;
- (void)selfTest;
- (void)testReplyAsync:(void (^)(NSString *))done;
- (void)loadOrgsAsync:(void (^)(NSArray<DevinOrg *> *))done;
- (void)selectOrg:(NSString *)orgId;
- (void)recordTrace:(NSDictionary *)d;
- (void)absorbHeaders;
- (void)regenerateToken;
+ (NSString *)localIP;
@end

#pragma mark - 界面

@interface RootController : UITableViewController
- (void)presentWebPath:(NSString *)path;
@end

@interface LoginController : UIViewController
@property (nonatomic) BOOL isolatedAccount;
@property (nonatomic, copy, nullable) void (^onFinished)(void);
@end

@interface AuthBridge : NSObject <WKScriptMessageHandler>
+ (NSString *)captureScript;
+ (NSString *)traceScript;
@end

@class RootController;

@interface SceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) RootController *root;
@end

@interface WebController : UIViewController
- (instancetype)initWithPath:(NSString *)path;
@end

NS_ASSUME_NONNULL_END
