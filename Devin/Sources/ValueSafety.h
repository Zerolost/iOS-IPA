#import <objc/message.h>
#import <UIKit/UIKit.h>

static inline NSString *DVString(id value) {
  return [value isKindOfClass:NSString.class] ? value : @"";
}

static inline NSDictionary *DVDictionary(id value) {
  return [value isKindOfClass:NSDictionary.class] ? value : @{};
}

static inline NSArray *DVArray(id value) {
  return [value isKindOfClass:NSArray.class] ? value : @[];
}

static inline UIVisualEffect *DVGlassEffect(void) {
  Class glassClass = NSClassFromString(@"UIGlassEffect");
  if (glassClass && [glassClass respondsToSelector:NSSelectorFromString(@"effectWithStyle:")]) {
    id effect = ((id (*)(id, SEL, NSInteger))objc_msgSend)(glassClass, NSSelectorFromString(@"effectWithStyle:"), 0);
    SEL interactiveSelector = NSSelectorFromString(@"setInteractive:");
    if ([effect respondsToSelector:interactiveSelector]) ((void (*)(id, SEL, BOOL))objc_msgSend)(effect, interactiveSelector, YES);
    return effect;
  }
  return [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterial];
}

static inline NSString *DVResourceScript(NSString *name) {
  NSString *path = [NSBundle.mainBundle pathForResource:name ofType:@"js"];
  if (!path.length) return @"";
  return [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL] ?: @"";
}
