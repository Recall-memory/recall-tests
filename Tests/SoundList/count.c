#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

enum { FAILED, EMPTY, TEXT };

static AudioObjectPropertyAddress address(AudioObjectPropertySelector selector) {
    return (AudioObjectPropertyAddress){
        selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
}

static int bundle(AudioObjectID object, OSStatus *status) {
    AudioObjectPropertyAddress wanted = address(kAudioProcessPropertyBundleID);
    CFStringRef value = NULL;
    UInt32 size = sizeof(value);
    *status = AudioObjectGetPropertyData(object, &wanted, 0, NULL, &size, &value);
    if (*status != noErr) return FAILED;
    int answer = value != NULL && CFStringGetLength(value) > 0 ? TEXT : EMPTY;
    if (value != NULL) CFRelease(value);
    return answer;
}

static int look(pid_t player, int counts[3], int *own, OSStatus *ownStatus, int *plays) {
    AudioObjectPropertyAddress list = address(kAudioHardwarePropertyProcessObjectList);
    AudioObjectPropertyAddress number = address(kAudioProcessPropertyPID);
    AudioObjectPropertyAddress output = address(kAudioProcessPropertyIsRunningOutput);
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &list, 0, NULL, &size) != noErr)
        return -1;
    AudioObjectID *objects = calloc(size / sizeof(AudioObjectID) + 1, sizeof(AudioObjectID));
    if (objects == NULL) return -1;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &list, 0, NULL, &size, objects)
        != noErr) {
        free(objects);
        return -1;
    }
    int found = 0;
    counts[FAILED] = counts[EMPTY] = counts[TEXT] = 0;
    for (UInt32 index = 0; index < size / sizeof(AudioObjectID); index++) {
        OSStatus status;
        int answer = bundle(objects[index], &status);
        counts[answer]++;
        pid_t value = 0;
        UInt32 length = sizeof(value);
        if (AudioObjectGetPropertyData(objects[index], &number, 0, NULL, &length, &value) != noErr
            || value != player)
            continue;
        found = 1;
        *own = answer;
        *ownStatus = status;
        UInt32 running = 0;
        length = sizeof(running);
        *plays = AudioObjectGetPropertyData(objects[index], &output, 0, NULL, &length, &running)
                == noErr
            && running != 0;
    }
    free(objects);
    return found;
}

static int report(pid_t player, const char *label, const char *moment, int waits) {
    int counts[3], own = FAILED, plays = 0, found = 0;
    OSStatus status = noErr;
    for (int try = 0; try <= waits; try++) {
        found = look(player, counts, &own, &status, &plays);
        if (found == 1) break;
        if (try < waits) usleep(20000);
    }
    if (found < 0) {
        printf("%s, %s: the list could not be read\n", label, moment);
        return 0;
    }
    if (found == 0) {
        printf("%s, %s: not in the list", label, moment);
    } else {
        const char *names[] = {"error", "empty", "text"};
        printf("%s, %s: in the list, %s, %s", label, moment, plays ? "plays" : "quiet", names[own]);
        if (own == FAILED) printf(" %d", (int)status);
    }
    printf("; all: %d error, %d empty, %d text\n", counts[FAILED], counts[EMPTY], counts[TEXT]);
    return found;
}

int main(int argc, char **argv) {
    if (argc != 3) return 64;
    pid_t player = atoi(argv[1]);
    if (player <= 1) return 64;
    int first = report(player, argv[2], "at first", 500);
    fflush(stdout);
    sleep(1);
    int second = report(player, argv[2], "after a second", 0);
    return first == 1 && second == 1 ? 0 : 1;
}
