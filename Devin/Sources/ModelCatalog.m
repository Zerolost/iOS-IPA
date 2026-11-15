#import "ModelCatalog.h"

@implementation DevinModelSpec
- (instancetype)initWithID:(NSString *)modelID displayName:(NSString *)displayName
           upstreamVersion:(NSString *)upstreamVersion family:(NSString *)family
                capability:(NSString *)capability {
  if ((self = [super init])) { _modelID=[modelID copy]; _displayName=[displayName copy]; _upstreamVersion=[upstreamVersion copy]; _family=[family copy]; _capability=[capability copy]; }
  return self;
}
- (NSDictionary *)openAIModelObject {
  return @{ @"id": self.modelID, @"object": @"model", @"created": @0, @"owned_by": @"cognition", @"display_name": self.displayName };
}
@end

@implementation DevinModelCatalog
+ (NSArray<DevinModelSpec *> *)allModels {
  static NSArray *a; static dispatch_once_t once; dispatch_once(&once, ^{
    NSMutableArray *m=[NSMutableArray array];
    void (^add)(NSString *,NSString *,NSString *,NSString *,NSString *) = ^(NSString *id,NSString *name,NSString *up,NSString *family,NSString *cap){ [m addObject:[[DevinModelSpec alloc] initWithID:id displayName:name upstreamVersion:up family:family capability:cap]]; };
    add(@"devin", @"Devin · Flash Medium (Direct)", @"devin-2-5", @"devin", @"Normal");
    add(@"swe-2-lightning-medium", @"SWE-2 Lightning Medium", @"devin-swe-2-lightning-low", @"swe-2-lightning", @"medium");
    add(@"swe-2-lightning-high", @"SWE-2 Lightning High", @"devin-swe-2-lightning-high", @"swe-2-lightning", @"high");
    add(@"swe-2-lightning-max", @"SWE-2 Lightning Max", @"devin-swe-2-lightning-max", @"swe-2-lightning", @"max");
    add(@"swe-2-flash-medium", @"SWE-2 Flash Medium", @"devin-swe-2-flash-medium", @"swe-2-flash", @"medium");
    add(@"swe-2-flash-high", @"SWE-2 Flash High", @"devin-swe-2-flash-high", @"swe-2-flash", @"high");
    add(@"swe-2-flash-max", @"SWE-2 Flash Max", @"devin-swe-2-flash-max", @"swe-2-flash", @"max");
    add(@"fable-5.1", @"Fable 5.1", @"devin-fable-5-1", @"fable", @"default");
    // Fable 5.2 is not present in the fetched public JS; do not invent it.
    [m addObject:[[DevinModelSpec alloc] initWithID:@"capability-lite" displayName:@"Capability Lite" upstreamVersion:@"devin_lite" family:@"capability" capability:@"Lite"]];
    [m addObject:[[DevinModelSpec alloc] initWithID:@"capability-normal" displayName:@"Capability Normal" upstreamVersion:@"devin-2-5" family:@"capability" capability:@"Normal"]];
    [m addObject:[[DevinModelSpec alloc] initWithID:@"capability-ultra" displayName:@"Capability Ultra" upstreamVersion:@"devin-ultra" family:@"capability" capability:@"Ultra"]];
    [m addObject:[[DevinModelSpec alloc] initWithID:@"capability-fusion" displayName:@"Capability Fusion" upstreamVersion:@"devin-auto" family:@"capability" capability:@"Fusion"]];
    a = [m copy];
  }); return a;
}
+ (DevinModelSpec *)resolveModel:(NSString *)modelID {
  NSString *x=modelID.length?modelID.lowercaseString:@"devin";
  NSDictionary *aliases=@{@"swe-2-lightning":@"swe-2-lightning-medium", @"devin-swe-2-lightning-low":@"swe-2-lightning-medium", @"devin-swe-2-lightning-high":@"swe-2-lightning-high", @"devin-swe-2-lightning-max":@"swe-2-lightning-max", @"swe-2-flash":@"swe-2-flash-medium", @"devin-swe-2-flash-medium":@"swe-2-flash-medium", @"devin-swe-2-flash-high":@"swe-2-flash-high", @"devin-swe-2-flash-max":@"swe-2-flash-max", @"fable-5-1":@"fable-5.1", @"devin-fable-5-1":@"fable-5.1", @"lite":@"capability-lite", @"normal":@"capability-normal", @"ultra":@"capability-ultra", @"fusion":@"capability-fusion", @"devin-auto":@"capability-fusion"};
  NSString *canonical=aliases[x]?:x; for (DevinModelSpec *s in [self allModels]) if ([s.modelID isEqualToString:canonical]) return s; return nil;
}
+ (NSArray<NSDictionary *> *)openAIModelList { NSMutableArray *a=[NSMutableArray array]; for (DevinModelSpec *s in [self allModels]) [a addObject:[s openAIModelObject]]; return a; }
+ (NSDictionary *)upstreamFieldsForModel:(NSString *)modelID {
  DevinModelSpec *s=[self resolveModel:modelID];
  if (!s) return nil; // caller must reject unknown ids; never silently use Devin.
  // Direct website code evidence (latest app-initial-0Nwp9nke.js, uA):
  // N={devin_id:t,user_message:n,...}; N.additional_args={planning_mode:...,
  // planner_type:f,...oy({devinMode:h}),...}; POST(`/sessions`,{body:N}).
  // `devin_version_override` is only local/session metadata in the inspected
  // code; model selection is encoded by oy({devinMode:h}) in additional_args.
  NSString *mode = [s.modelID isEqualToString:@"devin"] ? @"normal" : s.modelID;
  if ([s.family isEqualToString:@"capability"]) {
    mode = [s.capability.lowercaseString isEqualToString:@"normal"] ? @"normal" : s.capability.lowercaseString;
  } else if ([s.family isEqualToString:@"fable"]) {
    mode = @"fable-5-1";
  }
  return @{ @"devin_mode": mode };
}
@end
