#import <UIKit/UIKit.h>

@interface DashboardController : UITableViewController
- (instancetype)initWithUsage:(BOOL)usage;
@property (nonatomic, copy) void (^onAddAccount)(void);
@end
