#pragma once
#import "Bridge.h"
#import "AccountPool.h"
NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSString *const DVCredentialStateChanged;
typedef NS_ENUM(NSInteger, DVCredentialState) {
  DVCredentialWaiting, DVCredentialAuthorizing, DVCredentialExchanging,
  DVCredentialReady, DVCredentialFailed
};
@interface AuthStore (DirectCredentials)
@property (nonatomic, readonly) BOOL hasDirectCredential;
- (nullable NSString *)directCLITokenWithError:(NSError * _Nullable * _Nullable)error;
- (void)clearDirectCredential;
@end
@interface CredentialBroker : NSObject
+ (instancetype)shared;
@property (nonatomic, readonly) DVCredentialState state;
@property (nonatomic, readonly, copy) NSString *statusText;
@property (nonatomic, copy, nullable) void (^onState)(DVCredentialState state, NSString *safeStatus);
- (void)startAutomatic;
- (void)enableDirect;
- (void)cancel;
@end
NS_ASSUME_NONNULL_END
