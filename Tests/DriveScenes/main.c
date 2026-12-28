#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/param.h>
#include <time.h>
#include <unistd.h>

int main(int count, char **words) {
    if (count != 3) return 2;
    char room[4 * MAXPATHLEN];
    unsigned long long from = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    long answer = -1;
    if (strcmp(words[1], "ask") == 0) {
        answer = proc_pidpath(atoi(words[2]), room, sizeof room);
    } else if (strcmp(words[1], "read") == 0) {
        int file = open(words[2], O_RDONLY);
        answer = file < 0 ? -1 : read(file, room, sizeof room);
    } else {
        return 2;
    }
    int problem = answer <= 0 ? errno : 0;
    printf("answer %d error %d after %.0f ms\n", answer > 0, problem, (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - from) / 1e6);
    return 0;
}
