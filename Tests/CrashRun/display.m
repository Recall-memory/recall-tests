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

static uint32_t count(void) {
    uint32_t n = 0;
    CGGetActiveDisplayList(0, NULL, &n);
    return n;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (!getenv("RECALL_CLOUD_JOB")) return 3;
        if (argc == 3 && !strcmp(argv[1], "mode")) {
            CGDirectDisplayID main = CGMainDisplayID();
            NSArray *all = CFBridgingRelease(CGDisplayCopyAllDisplayModes(main, NULL));
            if (!all.count) { puts("DISPLAY no modes"); return 1; }
            CGDisplayModeRef mode = (__bridge CGDisplayModeRef)all[(NSUInteger)atoi(argv[2]) % all.count];
            CGDisplayConfigRef config;
            CGBeginDisplayConfiguration(&config);
            CGConfigureDisplayWithDisplayMode(config, main, mode, NULL);
            CGError error = CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
            printf("DISPLAY mode %zux%zu of %lu error %d\n", CGDisplayModeGetWidth(mode), CGDisplayModeGetHeight(mode), (unsigned long)all.count, error);
            return 0;
        }
        if (argc == 3 && !strcmp(argv[1], "add")) {
            Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
            Class displayClass = NSClassFromString(@"CGVirtualDisplay");
            Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
            Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
            if (!descriptorClass || !displayClass || !settingsClass || !modeClass) { puts("DISPLAY add not offered here"); return 1; }
            uint32_t before = count();
            CGVirtualDisplayDescriptor *descriptor = [descriptorClass new];
            descriptor.queue = dispatch_get_global_queue(0, 0);
            descriptor.name = @"Extra";
            descriptor.maxPixelsWide = 1920;
            descriptor.maxPixelsHigh = 1080;
            descriptor.sizeInMillimeters = CGSizeMake(530, 300);
            descriptor.productID = 4660;
            descriptor.vendorID = 13124;
            descriptor.serialNum = 1;
            CGVirtualDisplay *display = [[displayClass alloc] initWithDescriptor:descriptor];
            CGVirtualDisplaySettings *settings = [settingsClass new];
            settings.hiDPI = 0;
            settings.modes = @[ [[modeClass alloc] initWithWidth:1920 height:1080 refreshRate:60] ];
            BOOL applied = display && [display applySettings:settings];
            [NSThread sleepForTimeInterval:1.5];
            printf("DISPLAY add applied %d displays %u to %u\n", applied, before, count());
            fflush(stdout);
            [NSThread sleepForTimeInterval:atof(argv[2])];
            display = nil;
            return applied ? 0 : 1;
        }
    }
    return 2;
}
