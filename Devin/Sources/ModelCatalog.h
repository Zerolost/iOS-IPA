#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// A verified Devin web model/capability entry. `modelID` is the public OpenAI
/// compatible name; `upstreamVersion` is the value understood by Devin's web
/// session creator (devin_version_override).
@interface DevinModelSpec : NSObject
@property(nonatomic, copy, readonly) NSString *modelID;
@property(nonatomic, copy, readonly) NSString *displayName;
@property(nonatomic, copy, readonly) NSString *upstreamVersion;
@property(nonatomic, copy, readonly) NSString *family;
@property(nonatomic, copy, readonly) NSString *capability;
- (instancetype)initWithID:(NSString *)modelID displayName:(NSString *)displayName
           upstreamVersion:(NSString *)upstreamVersion family:(NSString *)family
                capability:(NSString *)capability;
- (NSDictionary *)openAIModelObject;
@end

@interface DevinModelCatalog : NSObject
/// Stable, local, evidence-based catalog. No account feature flags are inferred.
+ (NSArray<DevinModelSpec *> *)allModels;
+ (NSArray<NSDictionary *> *)openAIModelList;
/// Resolves an incoming id, accepting canonical ids and documented aliases.
+ (nullable DevinModelSpec *)resolveModel:(nullable NSString *)modelID;
/// Returns nil for unknown ids; never falls back to Devin.
/// The returned fields belong under POST /sessions `additional_args`.
+ (nullable NSDictionary *)upstreamFieldsForModel:(nullable NSString *)modelID;
@end

NS_ASSUME_NONNULL_END
