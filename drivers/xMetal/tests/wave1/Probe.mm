// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <UIKit/UIKit.h>
#include "Wave1.hpp"

static void probe(NSURL *root)
{
    if (![NSFileManager.defaultManager createDirectoryAtURL:root withIntermediateDirectories:YES
                                               attributes:nil error:nil]) return;
    for (NSString *name in @[@"fixture", @"quartzcore", @"fifo"]) @autoreleasepool {
        auto file = [&](NSString *ext) {
            return [root URLByAppendingPathComponent:[name stringByAppendingPathExtension:ext]];
        };
        if (!std::freopen(file(@"stdout").fileSystemRepresentation, "w", stdout) ||
            !std::freopen(file(@"stderr").fileSystemRepresentation, "w", stderr)) return;
        std::setvbuf(stdout, nullptr, _IOLBF, 0);
        auto csv = std::fopen(file(@"csv").fileSystemRepresentation, "w");
        if (!csv) return;
        int status;
        if ([name isEqualToString:@"fifo"]) {
            status = fifo(csv);
        } else {
            bool stock = [name isEqualToString:@"quartzcore"];
            NSString *path = stock ? @"/System/Library/Frameworks/QuartzCore.framework/default.metallib"
                                   : [NSBundle.mainBundle pathForResource:@"gradients" ofType:@"metallib"];
            const char *args[] = {"xMetal-gradients", stock ? "--verify-system-modes" : "--verify-modes",
                                  path.fileSystemRepresentation};
            status = path ? runWave1(3, args, csv) : 2;
        }
        if (std::fclose(csv) || std::fflush(stdout) || std::fflush(stderr) ||
            std::ferror(stdout) || std::ferror(stderr)) status = 10;
        [[NSString stringWithFormat:@"%d\n", status] writeToURL:file(@"exit-status") atomically:YES
                                                       encoding:NSUTF8StringEncoding error:nil];
    }
}

@interface Probe : UIResponder <UIApplicationDelegate, UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end

@implementation Probe
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options
{
    NSString *key = NSProcessInfo.processInfo.environment[@"XMETAL_RUN"];
    if (!key || ![[NSUUID alloc] initWithUUIDString:key]) return YES;
    NSURL *documents = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory
                                                           inDomains:NSUserDomainMask].firstObject;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        probe([documents URLByAppendingPathComponent:key]);
    });
    return YES;
}

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options
{
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [UIViewController new];
    [self.window makeKeyAndVisible];
}
@end

int main(int argc, char **argv)
{
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(Probe.class));
    }
}
