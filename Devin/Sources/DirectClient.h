#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSString * const DirectClientErrorDomain;

typedef void (^DirectClientCompletion)(NSDictionary<NSString *, id> * _Nullable result,
                                      NSError * _Nullable error);

/// Stateless per-call Connect client. No credential persistence or logging.
@interface DirectClient : NSObject
/// Defaults to https://server.codeium.com. HTTP allowed only for loopback tests.
@property (nonatomic, copy) NSURL *baseURL;
@property (nonatomic, copy) NSString *contentType;
@property (nonatomic) NSTimeInterval timeout;       // total resource deadline, default 300s
@property (nonatomic) NSTimeInterval idleTimeout;   // URLSession idle timeout, default 60s
@property (nonatomic, copy, nullable) id toolChoice;
@property (nonatomic) BOOL disableParallelToolCalls;
@property (nonatomic, copy, nullable) NSNumber *maxOutputTokens;
@property (nonatomic, copy, nullable) NSNumber *temperature;
@property (nonatomic, copy, nullable) NSNumber *topP;
- (nullable NSURLSessionDataTask *)sendPrompt:(NSString *)prompt
                                      token:(NSString *)token
                                      model:(NSString *)model
                                     system:(NSString *)system
                                   messages:(NSArray<NSDictionary *> *)messages
                                      tools:(NSArray<NSDictionary *> *)tools
                                 completion:(DirectClientCompletion)completion;
@end
NS_ASSUME_NONNULL_END
