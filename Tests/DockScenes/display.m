#import <Cocoa/Cocoa.h>

@interface CGVirtualDisplayDescriptor : NSObject
@property(retain) dispatch_queue_t queue;
@property(retain) NSString *name;
@property unsigned int maxPixelsWide, maxPixelsHigh, productID, vendorID, serialNum;
@property CGSize sizeInMillimeters;
@end
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)rate;
@end
@interface CGVirtualDisplaySettings : NSObject
@property(retain) NSArray *modes;
@property unsigned int hiDPI;
@end
@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property(readonly) unsigned int displayID;
@end

static void step(const char *name, int answer) {
    uint32_t active = 0;
    CGGetActiveDisplayList(0, NULL, &active);
    printf("{\"what\":\"step\",\"name\":\"%s\",\"answer\":%d,\"active\":%u,\"at\":%.3f}\n", name, answer, active, [NSDate date].timeIntervalSince1970);
    fflush(stdout);
}

static CGVirtualDisplay *extra(void) {
    CGVirtualDisplayDescriptor *descriptor = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
    CGVirtualDisplaySettings *settings = [NSClassFromString(@"CGVirtualDisplaySettings") new];
    Class mode = NSClassFromString(@"CGVirtualDisplayMode");
    if (!descriptor || !settings || !mode) return nil;
    descriptor.queue = dispatch_get_global_queue(0, 0);
    descriptor.name = @"Extra";
    descriptor.maxPixelsWide = 1920;
    descriptor.maxPixelsHigh = 1080;
    descriptor.sizeInMillimeters = CGSizeMake(530, 300);
    descriptor.productID = 4660;
    descriptor.vendorID = 13124;
    descriptor.serialNum = 1;
    CGVirtualDisplay *display = [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:descriptor];
    settings.hiDPI = 0;
    settings.modes = @[ [[mode alloc] initWithWidth:1920 height:1080 refreshRate:60], [[mode alloc] initWithWidth:1280 height:720 refreshRate:60] ];
    return display && [display applySettings:settings] ? display : nil;
}

static int change(CGError (^work)(CGDisplayConfigRef)) {
    CGDisplayConfigRef config;
    CGError error = CGBeginDisplayConfiguration(&config);
    if (error) return error;
    error = work(config);
    if (error) {
        CGCancelDisplayConfiguration(config);
        return error;
    }
    return CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (!getenv("GITHUB_ACTIONS") || argc < 2) return 3;
        CGDirectDisplayID main = CGMainDisplayID();
        if (!strcmp(argv[1], "mode")) {
            CGDisplayModeRef old = CGDisplayCopyDisplayMode(main);
            NSArray *all = CFBridgingRelease(CGDisplayCopyAllDisplayModes(main, NULL));
            for (id one in all) {
                CGDisplayModeRef mode = (__bridge CGDisplayModeRef)one;
                if (CGDisplayModeGetWidth(mode) == CGDisplayModeGetWidth(old) || CGDisplayModeGetWidth(mode) < 1024) continue;
                step("other size", change(^(CGDisplayConfigRef config) { return CGConfigureDisplayWithDisplayMode(config, main, mode, NULL); }));
                [NSThread sleepForTimeInterval:5];
                step("old size", change(^(CGDisplayConfigRef config) { return CGConfigureDisplayWithDisplayMode(config, main, old, NULL); }));
                [NSThread sleepForTimeInterval:5];
                return 0;
            }
            step("no other size", (int)all.count);
            return 1;
        }
        if (!strcmp(argv[1], "blink") && argc == 3) {
            CGVirtualDisplay *display = extra();
            step("appeared", display ? 0 : 1);
            usleep((useconds_t)atoi(argv[2]) * 1000);
            display = nil;
            step("let go", 0);
            [NSThread sleepForTimeInterval:5];
            return 0;
        }
        if (!strcmp(argv[1], "back") && argc == 3) {
            CGVirtualDisplay *display = extra();
            step("appeared", display ? 0 : 1);
            if (!display) return 1;
            [NSThread sleepForTimeInterval:12];
            int old = (int)display.displayID;
            step("let go of", old);
            display = nil;
            usleep((useconds_t)atoi(argv[2]) * 1000);
            display = extra();
            step("back as", display ? (int)display.displayID : -1);
            [NSThread sleepForTimeInterval:14];
            display = nil;
            step("let go", 0);
            [NSThread sleepForTimeInterval:4];
            return 0;
        }
        if (!strcmp(argv[1], "extra")) {
            CGVirtualDisplay *display = extra();
            step("appeared", display ? 0 : 1);
            if (!display) return 1;
            [NSThread sleepForTimeInterval:5];
            CGDirectDisplayID id = display.displayID;
            step("moved", change(^(CGDisplayConfigRef config) { return CGConfigureDisplayOrigin(config, id, 0, -1080); }));
            [NSThread sleepForTimeInterval:5];
            step("mirrored", change(^(CGDisplayConfigRef config) { return CGConfigureDisplayMirrorOfDisplay(config, id, main); }));
            [NSThread sleepForTimeInterval:5];
            step("not mirrored", change(^(CGDisplayConfigRef config) { return CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay); }));
            [NSThread sleepForTimeInterval:5];
            display = nil;
            step("let go", 0);
            [NSThread sleepForTimeInterval:5];
            return 0;
        }
    }
    return 2;
}
