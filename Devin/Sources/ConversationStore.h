// Portable decision core shared by Objective-C and executable regression tests.
#ifndef DV_CONVERSATION_POLICY_H
#define DV_CONVERSATION_POLICY_H
static inline int DVConversationCandidate(int explicitMatch, int explicitProvided,
                                         int recordExplicit, int retry, int ancestry) {
  return explicitProvided ? explicitMatch : (!recordExplicit && (retry || ancestry));
}
static inline int DVConversationCanFinish(int resumed, int continuation, int promptDone, int terminal) {
  return resumed && terminal && (!continuation || promptDone);
}
#endif
#ifdef __OBJC__
#import "Bridge.h"
#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN

// A lease is durable: callers must finish it on every path.  The stable
// identity is supplied by the authentication/service layer; this store never
// accepts or persists an access token.
@interface DVConversationLease : NSObject
@property(nonatomic, copy) NSString *identifier;
@property(nonatomic, copy) NSString *sessionID;
@property(nonatomic, assign) NSUInteger prefixCount;
@property(nonatomic, strong, nullable) NSDictionary *cachedMessage;
// Fingerprint of the successfully delivered tool/rules contract. This is a
// digest only; tool definitions are never persisted.
@property(nonatomic, copy) NSString *bridgeFingerprint;
@property(nonatomic, assign) BOOL bridgeInstalled;
@property(nonatomic, assign) BOOL formatCorrectionUsed;
@end
@interface DVConversationStore : NSObject
+ (instancetype)shared;
// Non-nil after any durable write failure; callers must surface this error.
@property(nonatomic, copy, readonly, nullable) NSString *durabilityError;
// Stable namespace helper. stableIdentity must be a non-secret account/user
// identifier (for example a provider subject); it is hashed before storage.
+ (nullable NSString *)namespaceForOrganization:(nullable NSString *)organization
                                  stableIdentity:(NSString *)stableIdentity
                                            lane:(NSString *)lane;
- (nullable DVConversationLease *)beginMessages:(NSArray *)messages
                                    namespace:(NSString *)scope
                                  modelConfig:(NSString *)modelConfig
                                   explicitID:(NSString *)explicitID
                                   requestID:(NSString *)requestID
                               requestConfig:(NSString *)requestConfig
                                        error:(NSString * _Nullable * _Nullable)error;
// Preferred API: stableIdentity is never written; it is used only to derive a
// stable account namespace. scope is retained for source compatibility.
- (nullable DVConversationLease *)beginMessages:(NSArray *)messages
                                    namespace:(NSString *)scope
                                  stableIdentity:(nullable NSString *)stableIdentity
                                  organization:(nullable NSString *)organization
                                  modelConfig:(NSString *)modelConfig
                                   explicitID:(NSString *)explicitID
                                   requestID:(NSString *)requestID
                               requestConfig:(NSString *)requestConfig
                                        error:(NSString * _Nullable * _Nullable)error;
- (void)attachSession:(NSString *)sid lease:(DVConversationLease *)lease;
- (BOOL)attachSession:(NSString *)sid lease:(DVConversationLease *)lease error:(NSString * _Nullable * _Nullable)error;
// Sets this request's candidate only; it becomes durable after successful reply.
- (void)setBridgeFingerprint:(nullable NSString *)fingerprint lease:(DVConversationLease *)lease;
- (BOOL)reserveFormatCorrectionForLease:(DVConversationLease *)lease error:(NSString * _Nullable * _Nullable)error;
- (void)finishLease:(DVConversationLease *)lease messages:(NSArray *)messages
             reply:(nullable NSDictionary *)reply uncertain:(BOOL)uncertain;
+ (NSString *)digest:(id)object;
@end
@class DevinClient;
@interface DevinClient (DVConversationTransport)
- (NSDictionary *)continueTask:(NSString *)sid prompt:(NSString *)prompt
                      timeout:(NSTimeInterval)timeout
                         tick:(void (^_Nullable)(NSDictionary *state, NSInteger n))tick;
@end
NS_ASSUME_NONNULL_END
#endif
