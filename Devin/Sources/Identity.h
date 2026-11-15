#pragma once
#import "Bridge.h"
NS_ASSUME_NONNULL_BEGIN
@interface DevinClient (DVStableIdentity)
// Synchronous, worker-thread only. Authenticated users/current-membership.
// Returns canonical non-secret user+account identity, never token/JWT/email.
// Nil on unsupported lane, network/auth failure, missing fields or org mismatch.
// Caller MUST refuse conversation lookup/creation on nil (no token fallback).
- (nullable NSString *)resolveStableIdentityWithError:(NSError * _Nullable * _Nullable)error;
@end
NS_ASSUME_NONNULL_END
