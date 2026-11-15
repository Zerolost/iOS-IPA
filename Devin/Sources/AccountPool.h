#pragma once
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
FOUNDATION_EXPORT NSString *const DVAccountPoolDidChange;

@interface DVAccountLease : NSObject
@property (nonatomic, readonly, copy) NSString *accountID;
@property (nonatomic, readonly, copy) NSString *token;
@property (nonatomic, readonly, copy) NSString *model;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

@interface AccountPool : NSObject
+ (instancetype)shared;
@property (nonatomic) NSUInteger maxInflightPerAccount;
@property (nonatomic, readonly) BOOL hasUsableCredential;
- (NSArray<NSDictionary<NSString *, id> *> *)snapshot;
- (nullable DVAccountLease *)acquireForModel:(NSString *)model error:(NSError * _Nullable * _Nullable)error;
- (BOOL)releaseLease:(DVAccountLease *)lease success:(BOOL)success status:(NSInteger)status connectCode:(nullable NSString *)connectCode elapsed:(NSTimeInterval)elapsed cooldown:(NSTimeInterval)cooldown;
- (BOOL)setEnabled:(BOOL)enabled accountID:(NSString *)accountID error:(NSError * _Nullable * _Nullable)error;
- (BOOL)removeAccount:(NSString *)accountID error:(NSError * _Nullable * _Nullable)error;
- (BOOL)renameAccount:(NSString *)accountID name:(NSString *)name error:(NSError * _Nullable * _Nullable)error;
- (void)startKeepAlive;
- (void)stopKeepAlive;
- (void)setKeepAliveAuthorized:(BOOL)authorized;
- (void)setExistingAudioKeepAliveActive:(BOOL)active;
- (BOOL)resumeKeepAliveForAccount:(NSString *)accountID error:(NSError * _Nullable * _Nullable)error;
- (nullable NSString *)upsertCLIToken:(NSString *)token webToken:(NSString *)webToken organizationID:(NSString *)organizationID membership:(NSDictionary *)membership error:(NSError * _Nullable * _Nullable)error;
- (BOOL)migrateLegacyCredential:(NSDictionary *)record webToken:(NSString *)webToken organizationID:(NSString *)organizationID error:(NSError * _Nullable * _Nullable)error;
- (nullable NSString *)accountIDForWebBinding:(NSString *)binding;
- (nullable NSString *)legacyCompatibleTokenWithError:(NSError * _Nullable * _Nullable)error;
@end
NS_ASSUME_NONNULL_END
