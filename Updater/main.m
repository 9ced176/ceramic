#import <unistd.h>
// Sparkle runs outside the microphone and Accessibility process. No privileged
// entitlements, no arguments or URLs from the network or command line.
#import <AppKit/AppKit.h>
#import <Sparkle/Sparkle.h>

static void report(NSString *s) { puts(s.UTF8String); fflush(stdout); }

@interface Updates : NSObject <SPUUpdaterDelegate, SPUStandardUserDriverDelegate>
@property(strong) SPUUpdater *updater;
@property(copy) dispatch_block_t pending;
@property BOOL beta;
@property BOOL automatic;
@end

@implementation Updates
- (NSSet<NSString *> *)allowedChannelsForUpdater:(SPUUpdater *)updater {
    return self.beta ? [NSSet setWithObject:@"beta"] : [NSSet set];
}
- (void)updater:(SPUUpdater *)updater didFinishLoadingAppcast:(SUAppcast *)appcast {
    report(@"feed");
}
- (void)updater:(SPUUpdater *)updater didFindValidUpdate:(SUAppcastItem *)item {
    report(@"available");
}
- (void)updater:(SPUUpdater *)updater didAbortWithError:(NSError *)error {
    if (error.code != SUNoUpdateError) {
        NSLog(@"Update error %@", error);
        report(@"error");
    }
}
- (void)updater:(SPUUpdater *)updater didFinishUpdateCycleForUpdateCheck:(SPUUpdateCheck)check error:(NSError *)error {
    if (!error || error.code == SUNoUpdateError) report(@"done");
}
- (BOOL)updater:(SPUUpdater *)updater shouldPostponeRelaunchForUpdate:(SUAppcastItem *)item untilInvokingBlock:(void (^)(void))handler {
    self.pending = handler;
    report(@"restart");
    return YES;
}
- (BOOL)updater:(SPUUpdater *)updater willInstallUpdateOnQuit:(SUAppcastItem *)item immediateInstallationBlock:(void (^)(void))install {
    if (!self.automatic) return NO;
    self.pending = install;
    report(@"idle");
    return YES;
}
- (void)command:(NSString *)cmd {
    if ([cmd isEqual:@"install"] && self.pending) {
        dispatch_block_t install = self.pending;
        self.pending = nil;
        install();
    } else if ([cmd isEqual:@"check"]) {
        [NSApp activateIgnoringOtherApps:YES];
        [self.updater checkForUpdates];
    } else if ([cmd isEqual:@"probe"]) {
        [self.updater checkForUpdateInformation];
    } else if ([cmd isEqual:@"background"]) {
        [self.updater checkForUpdatesInBackground];
    } else if ([cmd hasPrefix:@"settings "]) {
        NSArray *args = [cmd componentsSeparatedByString:@" "];
        if (args.count != 4) return;
        self.beta = [args[1] boolValue];
        self.automatic = [args[2] boolValue];
        self.updater.automaticallyChecksForUpdates = [args[3] boolValue];
        self.updater.automaticallyDownloadsUpdates = self.automatic;
    }
}
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        NSURL *url = NSProcessInfo.processInfo.arguments.firstObject ? [NSURL fileURLWithPath:NSProcessInfo.processInfo.arguments.firstObject] : nil;
        for (int i = 0; i < 3; ++i) url = url.URLByDeletingLastPathComponent;
        NSBundle *host = [NSBundle bundleWithURL:url];
        if (!host.bundleIdentifier) return 1;
        Updates *delegate = [Updates new];
        SPUStandardUserDriver *driver = [[SPUStandardUserDriver alloc] initWithHostBundle:host delegate:delegate];
        delegate.updater = [[SPUUpdater alloc] initWithHostBundle:host applicationBundle:host userDriver:driver delegate:delegate];
        FILE *commands = fdopen(dup(STDIN_FILENO), "r"); if (!commands) return 1;
        char initial[128];
        if (!fgets(initial, sizeof(initial), commands)) return 0;
        NSString *first = [[NSString stringWithUTF8String:initial] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        [delegate command:first];
        NSError *error = nil;
        if (![delegate.updater startUpdater:&error]) {
            NSLog(@"Cannot start updater %@",error); report(@"error"); return 2;
        }
        report(@"ready");
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            char line[128];
            while (fgets(line, sizeof(line), commands)) {
                NSString *value = [[NSString stringWithUTF8String:line] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
                dispatch_async(dispatch_get_main_queue(), ^{ [delegate command:value]; });
            }
            dispatch_async(dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });
        });
        [NSApp run];
    }
    return 0;
}
