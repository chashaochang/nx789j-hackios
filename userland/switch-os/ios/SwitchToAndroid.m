/*
 * SwitchToAndroid.m -- Native Apple iOS 26 System-style Dual-OS Switcher (0 PrivateFrameworks).
 * Adapts automatically to Light & Dark Mode via InsetGrouped UITableViewController + SF Symbols.
 */
#import <UIKit/UIKit.h>
#include <spawn.h>
#include <sys/wait.h>

extern char **environ;

@interface SwitchToAndroidVC : UITableViewController
@end

@implementation SwitchToAndroidVC {
    BOOL _switching;
}

- (instancetype)init
{
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = @"切回安卓";
    self.navigationController.navigationBar.prefersLargeTitles = YES;
    self.tableView.backgroundColor = [UIColor systemGroupedBackgroundColor];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView
{
    (void)tableView;
    return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section
{
    (void)tableView;
    return (section == 0) ? 3 : 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section
{
    (void)tableView;
    return (section == 0) ? @"双系统状态" : nil;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section
{
    (void)tableView;
    if (section == 1) {
        return @"重启后将进入引导界面并自动切回 Android 17，不会改动安卓系统分区与数据。";
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath
{
    (void)tableView;
    if (indexPath.section == 0) {
        UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UIListContentConfiguration *cfg = [cell defaultContentConfiguration];
        if (indexPath.row == 0) {
            cfg.image = [UIImage systemImageNamed:@"iphone"];
            cfg.imageProperties.tintColor = [UIColor systemBlueColor];
            cfg.text = @"当前系统";
            cfg.secondaryText = @"iOS 26.6.2 (Slot A)";
        } else if (indexPath.row == 1) {
            cfg.image = [UIImage systemImageNamed:@"arrow.triangle.2.circlepath"];
            cfg.imageProperties.tintColor = [UIColor systemGreenColor];
            cfg.text = @"目标系统";
            cfg.secondaryText = @"Android 17 (Slot B)";
        } else {
            cfg.image = [UIImage systemImageNamed:@"checkmark.shield"];
            cfg.imageProperties.tintColor = [UIColor systemIndigoColor];
            cfg.text = @"引导策略";
            cfg.secondaryText = @"安全只读切槽";
        }
        cell.contentConfiguration = cfg;
        return cell;
    }

    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    UIListContentConfiguration *cfg = [cell defaultContentConfiguration];
    cfg.text = _switching ? @"正在重启至安卓..." : @"立即重启并切回安卓";
    cfg.textProperties.alignment = UIListContentTextAlignmentCenter;
    cfg.textProperties.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightSemibold];
    cfg.textProperties.color = _switching ? [UIColor secondaryLabelColor] : [UIColor systemRedColor];
    cell.contentConfiguration = cfg;
    if (_switching) {
        UIActivityIndicatorView *sp = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        [sp startAnimating];
        cell.accessoryView = sp;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath
{
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section != 1 || _switching) {
        return;
    }

    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@"切回 Android 17"
                         message:@"设备将立即重启并切换至 Slot B，未保存的内容可能丢失。"
                  preferredStyle:UIAlertControllerStyleActionSheet];
    sheet.popoverPresentationController.sourceView = [tableView cellForRowAtIndexPath:indexPath];
    sheet.popoverPresentationController.sourceRect = [tableView cellForRowAtIndexPath:indexPath].bounds;

    [sheet addAction:[UIAlertAction actionWithTitle:@"立即重启并切回安卓"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *a) {
        (void)a;
        [self _triggerSwitch];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)_triggerSwitch
{
    _switching = YES;
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:1] withRowAnimation:UITableViewRowAnimationNone];

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        pid_t pid = 0;
        int exitCode = -1;
        char *argv[] = { "/var/jb/usr/bin/nx-reboot-android", NULL };
        int rc = posix_spawn(&pid, "/var/jb/usr/bin/nx-reboot-android", NULL, NULL, argv, environ);
        if (rc == 0 && pid > 0) {
            int st = 0;
            while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
            exitCode = WIFEXITED(st) ? WEXITSTATUS(st) : -1;
        } else {
            exitCode = rc;
        }
        if (exitCode != 0) {
            pid_t pid2 = 0;
            char *argv2[] = { "/var/jb/usr/sbin/reboot", NULL };
            int rc2 = posix_spawn(&pid2, "/var/jb/usr/sbin/reboot", NULL, NULL, argv2, environ);
            if (rc2 == 0 && pid2 > 0) {
                int st2 = 0;
                while (waitpid(pid2, &st2, 0) < 0 && errno == EINTR) {}
            }
        }
        /* If still alive after 1.5s, reboot did not happen — unlock UI and surface error. */
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1500 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            __strong typeof(self) ss = weakSelf;
            if (!ss) return;
            ss->_switching = NO;
            [ss.tableView reloadSections:[NSIndexSet indexSetWithIndex:1] withRowAnimation:UITableViewRowAnimationNone];
            UIAlertController *ac = [UIAlertController
                alertControllerWithTitle:@"切回安卓失败"
                                 message:[NSString stringWithFormat:@"引导切槽命令未完成重启（返回码 %d）。请检查 /var/jb/usr/bin/nx-reboot-android 权限或稍后重试。", exitCode]
                          preferredStyle:UIAlertControllerStyleAlert];
            [ac addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [ss presentViewController:ac animated:YES completion:nil];
        });
    });
}

@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

@implementation AppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)opts
{
    (void)application;
    (void)opts;
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:[[SwitchToAndroidVC alloc] init]];
    self.window.rootViewController = nav;
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char *argv[])
{
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}
