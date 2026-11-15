#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface UsageStore : NSObject
+ (instancetype)shared;
+ (NSString *)accountKeyForIdentifier:(nullable NSString *)identifier;
- (BOOL)recordAccount:(nullable NSString *)account
                model:(nullable NSString *)model
                usage:(nullable NSDictionary<NSString *, id> *)usage
               source:(nullable NSString *)source
              success:(BOOL)success
             duration:(NSTimeInterval)duration;
- (NSDictionary<NSString *, id> *)snapshot;
- (BOOL)reset;
@end

NS_ASSUME_NONNULL_END
