#import <AVFoundation/AVFoundation.h>
#import <stdatomic.h>
#import <sys/mman.h>
#import <fcntl.h>
#import <unistd.h>
#import "RecallAudioEngine.h"

typedef struct {
    _Atomic uint64_t starts, stops, heard, silentStarts, duringStop, afterStop, failed;
    _Atomic double longestStop;
} Counts;

int main(int argc, char **argv) {
    if (argc != 4) return 2;
    int file = open(argv[1], O_RDWR | O_CREAT, 0600);
    if (file < 0 || ftruncate(file, 4096) != 0) return 3;
    Counts *counts = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, file, 0);
    if (counts == MAP_FAILED) return 3;
    double end = CFAbsoluteTimeGetCurrent() + atof(argv[2]);
    srand48(atol(argv[3]));
    printf("ACCESS %ld\n", (long)[AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]);
    fflush(stdout);
    int failures = 0;
    while (CFAbsoluteTimeGetCurrent() < end) {
        @autoreleasepool {
            NSError *error = nil;
            AVAudioEngine *engine = [AVAudioEngine new];
            AVAudioInputNode *input = [SafeAudioEngine inputOf:engine error:&error];
            AVAudioFormat *format = input ? [SafeAudioEngine outputFormatOf:input error:&error] : nil;
            __block _Atomic int phase = 0;
            __block _Atomic int buffers = 0;
            BOOL ready = format && format.sampleRate > 0 && format.channelCount > 0 &&
                [SafeAudioEngine installTapOn:input bufferSize:4096 format:format block:^(AVAudioPCMBuffer *buffer, AVAudioTime *time) {
                    int now = atomic_load(&phase);
                    atomic_fetch_add(&buffers, 1);
                    if (now == 1) atomic_fetch_add(&counts->duringStop, 1);
                    if (now == 2) atomic_fetch_add(&counts->afterStop, 1);
                } error:&error] && [SafeAudioEngine start:engine error:&error];
            if (!ready) {
                atomic_fetch_add(&counts->failed, 1);
                if (++failures <= 3 || failures % 500 == 0) {
                    printf("FAILED %s\n", error.localizedDescription.UTF8String ?: "no format");
                    fflush(stdout);
                }
                [SafeAudioEngine stop:engine];
                usleep(200000);
                continue;
            }
            atomic_fetch_add(&counts->starts, 1);
            double limit = CFAbsoluteTimeGetCurrent() + 2;
            while (atomic_load(&buffers) == 0 && CFAbsoluteTimeGetCurrent() < limit) usleep(2000);
            atomic_fetch_add(atomic_load(&buffers) ? &counts->heard : &counts->silentStarts, 1);
            usleep((useconds_t)(drand48() * 60000));
            double began = CFAbsoluteTimeGetCurrent();
            atomic_store(&phase, 1);
            [SafeAudioEngine stop:engine];
            atomic_store(&phase, 2);
            double took = CFAbsoluteTimeGetCurrent() - began;
            if (took > atomic_load(&counts->longestStop)) atomic_store(&counts->longestStop, took);
            atomic_fetch_add(&counts->stops, 1);
            usleep(20000);
        }
    }
    return 0;
}
