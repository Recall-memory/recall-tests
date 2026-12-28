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

static BOOL isActive(CGDirectDisplayID display) {
    CGDirectDisplayID all[16];
    uint32_t count = 0;
    CGGetActiveDisplayList(16, all, &count);
    for (uint32_t index = 0; index < count; index++) {
        if (all[index] == display) return YES;
    }
    return NO;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (!getenv("RECALL_CLOUD_JOB") || argc != 6) return 3;
        unsigned int width = atoi(argv[1]), height = atoi(argv[2]);
        Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
        Class displayClass = NSClassFromString(@"CGVirtualDisplay");
        Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
        Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
        if (!descriptorClass || !displayClass || !settingsClass || !modeClass) {
            puts("SECOND not offered here");
            return 1;
        }
        CGVirtualDisplayDescriptor *descriptor = [descriptorClass new];
        descriptor.queue = dispatch_get_global_queue(0, 0);
        descriptor.name = @"Test";
        descriptor.maxPixelsWide = width;
        descriptor.maxPixelsHigh = height;
        descriptor.sizeInMillimeters = CGSizeMake(width * 0.28, height * 0.28);
        descriptor.productID = 4660;
        descriptor.vendorID = 13124;
        descriptor.serialNum = atoi(argv[5]);
        CGVirtualDisplay *display = [[displayClass alloc] initWithDescriptor:descriptor];
        CGVirtualDisplaySettings *settings = [settingsClass new];
        settings.hiDPI = 0;
        settings.modes = @[ [[modeClass alloc] initWithWidth:width height:height refreshRate:60] ];
        BOOL applied = display && [display applySettings:settings];
        for (int wait = 0; wait < 100 && applied && !isActive(display.displayID); wait++) {
            [NSThread sleepForTimeInterval:0.1];
        }
        if (!applied || !isActive(display.displayID)) {
            printf("SECOND did not start, applied %d number %u\n", applied, display.displayID);
            return 1;
        }
        CGDisplayConfigRef change;
        CGBeginDisplayConfiguration(&change);
        CGConfigureDisplayOrigin(change, display.displayID, atoi(argv[3]), atoi(argv[4]));
        CGError error = CGCompleteDisplayConfiguration(change, kCGConfigureForSession);
        [NSThread sleepForTimeInterval:1];
        CGRect place = CGDisplayBounds(display.displayID);
        printf("SECOND %u %.0f %.0f %.0f %.0f error %d mirrored %d\n", display.displayID, place.size.width, place.size.height, place.origin.x, place.origin.y, error, CGDisplayIsInMirrorSet(display.displayID));
        fflush(stdout);
        while (getppid() != 1) [NSThread sleepForTimeInterval:0.5];
        display = nil;
    }
    return 0;
}
