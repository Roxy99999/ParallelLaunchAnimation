#import <UIKit/UIKit.h>

// PSSpecifier 最小声明（运行时由 Preferences.framework 提供）
@interface PSSpecifier : NSObject
- (id)propertyForKey:(NSString *)key;
- (void)setProperty:(id)value forKey:(NSString *)key;
@end

// iOS Preferences framework 的真实继承链
@interface PSViewController : UIViewController
@end

@interface PSListController : PSViewController {
@protected
    NSArray *_specifiers;
}
- (NSBundle *)bundle;
- (NSArray *)loadSpecifiersFromPlistName:(NSString *)name target:(id)target;
- (void)reloadSpecifiers;
@end

@interface PLARootListController : PSListController
- (void)respring;
- (void)followAuthor;
@end
