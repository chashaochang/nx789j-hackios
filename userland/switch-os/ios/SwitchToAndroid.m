/*
 * SwitchToAndroid.m — Minimal native arm64e UIKit app for iOS 26.6.2 (0 PrivateFrameworks!).
 * Shows a clean confirmation UIAlertController and invokes /var/jb/usr/bin/nx-reboot-android.
 */
#import <UIKit/UIKit.h>
#include <spawn.h>
#include <sys/wait.h>

extern char **environ;

@interface SwitchVC : UIViewController
@end

@implementation SwitchVC {
    BOOL _presented;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.07 alpha:1.0];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (_presented) return;
    _presented = YES;

    UIAlertController *ac = [UIAlertController
        alertControllerWithTitle:@"切回安卓 17"
                         message:@"手机将立即重启并自动进入安卓系统。\n（引导界面 8 秒自动进安卓，也可轻触 Android 卡片秒进）"
                  preferredStyle:UIAlertControllerStyleAlert];

    [ac addAction:[UIAlertAction actionWithTitle:@"取消"
                                           style:UIAlertActionStyleCancel
                                         handler:^(UIAlertAction *a) {
        (void)a;
        exit(0);
    }]];

    [ac addAction:[UIAlertAction actionWithTitle:@"立即切回"
                                           style:UIAlertActionStyleDestructive
                                         handler:^(UIAlertAction *a) {
        (void)a;
        pid_t pid = 0;
        char *argv[] = { "/var/jb/usr/bin/nx-reboot-android", NULL };
        int rc = posix_spawn(&pid, "/var/jb/usr/bin/nx-reboot-android", NULL, NULL, argv, environ);
        if (rc == 0 && pid > 0) {
            int st = 0;
            waitpid(pid, &st, 0);
        }
        /* Fallback: try /var/jb/sbin/reboot if helper returned */
        char *argv2[] = { "/var/jb/sbin/reboot", NULL };
        (void)posix_spawn(&pid, "/var/jb/sbin/reboot", NULL, NULL, argv2, environ);
    }]];

    [self presentViewController:ac animated:YES completion:nil];
}
@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

@implementation AppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)opts {
    (void)application; (void)opts;
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.window.rootViewController = [[SwitchVC alloc] init];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
