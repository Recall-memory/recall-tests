#include <errno.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/proc_info.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

static int start(const char *program) {
    pid_t child = 0;
    char *words[] = {(char *)program, NULL};
    return posix_spawn(&child, program, NULL, NULL, words, environ) == 0 ? child : -1;
}

int main(int count, char **words) {
    if (count == 4 && strcmp(words[1], "stay") == 0) {
        waitpid(start("/usr/bin/true"), NULL, 0);
        for (int left = 9000; left > 0; left--) {
            if (access(words[2], F_OK) == 0) {
                unlink(words[2]);
                start(words[3]);
            }
            waitpid(-1, NULL, WNOHANG);
            usleep(100000);
        }
        return 0;
    }
    if (count != 3 || strcmp(words[1], "ask") != 0) return 2;
    char path[4 * MAXPATHLEN];
    unsigned long long from = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    int answer = proc_pidpath(atoi(words[2]), path, sizeof path);
    int problem = answer <= 0 ? errno : 0;
    printf("answer %d error %d after %.0f ms\n", answer > 0, problem, (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - from) / 1e6);
    return 0;
}
