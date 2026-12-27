#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/proc_info.h>
#include <sys/stat.h>
#include <unistd.h>

int main(int count, char **words) {
    if (count == 2 && strcmp(words[1], "hold") == 0) {
        for (int left = 900; left > 0; left--) sleep(1);
        return 0;
    }
    if (count != 4 || strcmp(words[1], "ask") != 0) return 2;
    const char *kind = words[2];
    int process = atoi(words[3]);
    char path[4 * MAXPATHLEN];
    long answer = -1;
    unsigned long long from = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (strcmp(kind, "path") == 0) {
        answer = proc_pidpath(process, path, sizeof path);
    } else if (strcmp(kind, "parent") == 0) {
        struct proc_bsdshortinfo info;
        answer = proc_pidinfo(process, PROC_PIDT_SHORTBSDINFO, 0, &info, sizeof info);
    } else if (strcmp(kind, "start") == 0) {
        struct proc_bsdinfo info;
        answer = proc_pidinfo(process, PROC_PIDTBSDINFO, 0, &info, sizeof info);
    } else if (strcmp(kind, "file") == 0) {
        struct stat info;
        answer = stat(words[3], &info);
    } else {
        return 2;
    }
    int problem = answer < 0 || (answer == 0 && strcmp(kind, "file") != 0) ? errno : 0;
    double took = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - from) / 1e6;
    printf("answer %ld error %d after %.2f ms\n", answer, problem, took);
    return 0;
}
