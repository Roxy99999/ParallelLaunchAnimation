#import "PLARootListController.h"
#import <UIKit/UIKit.h>
#import <spawn.h>
#import <unistd.h>

extern char **environ;

@implementation PLARootListController

- (NSBundle *)bundle {
    return [NSBundle bundleForClass:[self class]];
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

// 注销 SpringBoard（重启用户空间），执行前弹确认
- (void)respring {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"注销 SpringBoard"
                                                                 message:@"将重启用户空间使设置立即生效，确定继续？"
                                                          preferredStyle:UIAlertControllerStyleAlert];
    UIAlertAction *cancel = [UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil];
    __weak typeof(self) weakSelf = self;
    UIAlertAction *confirm = [UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDestructive handler:^(UIAlertAction * _Nonnull action) {
        [weakSelf doRespring];
    }];
    [alert addAction:cancel];
    [alert addAction:confirm];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)doRespring {
    char * const argv[] = { "killall", "-9", "SpringBoard", NULL };
    const char *paths[] = { "/var/jb/usr/bin/killall", "/usr/bin/killall", NULL };
    for (int i = 0; paths[i] != NULL; i++) {
        if (access(paths[i], X_OK) != 0) continue;
        pid_t pid = -1;
        posix_spawn(&pid, paths[i], NULL, NULL, argv, environ);
        break;
    }
}

// 关注插件作者：先试酷安 App，失败回退浏览器
- (void)followAuthor {
    NSURL *appURL = [NSURL URLWithString:@"coolmarket://u/3537755"];
    NSURL *webURL = [NSURL URLWithString:@"http://www.coolapk.com/u/3537755"];
    UIApplication *app = [UIApplication sharedApplication];
    [app openURL:appURL options:@{} completionHandler:^(BOOL success) {
        if (!success) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [app openURL:webURL options:@{} completionHandler:nil];
            });
        }
    }];
}

@end
