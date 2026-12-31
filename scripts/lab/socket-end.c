// Counts how often a reader of a Unix stream socket never learns that the other side ended it.
//
// The end comes at a moment that sweeps over the start of the read, a few microseconds long, and every loss tells what the
// kernel knows: what `shutdown` returned, what `poll` and `recv` see, and whether closing the other side wakes the reader.
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/utsname.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <dispatch/dispatch.h>
#endif

enum action { WRITE_END, BOTH_ENDS, CLOSE, OWN_ENDS, ACTIONS };
enum reader { BLOCKING, POLLED, SOURCE, READERS };
static const char *const action_names[] = {"SHUT_WR", "SHUT_RDWR", "close", "own SHUT_RDWR"};
static const char *const reader_names[] = {"read", "poll+recv", "DispatchSource"};

static struct {
    int fd, toggle;
    enum reader reader;
    ssize_t result;
    int error;
} trial;
static atomic_int turn, ready, done, abandoned;

static void require(int condition, const char *operation)
{
    if (!condition) {
        perror(operation);
        exit(2);
    }
}

static long long now(void)
{
    struct timespec time;
    clock_gettime(CLOCK_MONOTONIC, &time);
    return time.tv_sec * 1000000000LL + time.tv_nsec;
}

static void spin(long long nanoseconds)
{
    for (long long end = now() + nanoseconds; now() < end;) {}
}

static int finished(int milliseconds)
{
    for (long long end = now() + milliseconds * 1000000LL; !atomic_load(&done);) {
        if (now() > end) return 0;
    }
    return 1;
}

static void interrupted(int number) { (void)number; }

static void read_end(void)
{
    char byte;
    do {
        if (trial.reader == POLLED) {
            struct pollfd status = {.fd = trial.fd, .events = POLLIN};
            poll(&status, 1, -1);
            trial.result = recv(trial.fd, &byte, 1, MSG_DONTWAIT);
        } else {
            trial.result = read(trial.fd, &byte, 1);
        }
        trial.error = trial.result < 0 ? errno : 0;
    } while (!atomic_load(&abandoned) && trial.result < 0 && (trial.error == EINTR || trial.error == EAGAIN));
    atomic_store(&done, 1);
}

#ifdef __APPLE__
// As in `Channel`: a socket that never blocks, and a source that is the only one to read.
static dispatch_source_t start_source(dispatch_queue_t queue, dispatch_semaphore_t over)
{
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)trial.fd, 0, queue);
    int fd = trial.fd;
    dispatch_source_set_event_handler(source, ^{
        char byte;
        ssize_t count = read(fd, &byte, 1);
        if (count < 0 && (errno == EAGAIN || errno == EINTR)) return;
        trial.result = count;
        trial.error = count < 0 ? errno : 0;
        atomic_store(&done, 1);
    });
    dispatch_source_set_cancel_handler(source, ^{ dispatch_semaphore_signal(over); });
    dispatch_resume(source);
    return source;
}
#endif

static void *read_ends(void *context)
{
    (void)context;
#ifdef __APPLE__
    dispatch_queue_t queue = dispatch_queue_create("lab", NULL);
    dispatch_semaphore_t over = dispatch_semaphore_create(0);
#endif
    for (int seen = 0;;) {
        int next;
        while ((next = atomic_load(&turn)) == seen) {}
        seen = next;
        if (next < 0) return NULL;
        int flags = fcntl(trial.fd, F_GETFL);
        if (trial.toggle) require(fcntl(trial.fd, F_SETFL, flags | O_NONBLOCK) == 0, "O_NONBLOCK");
        atomic_store(&ready, 1);
        // As `PeerCheck` does once it is over, with the other side already free to leave.
        if (trial.toggle) require(fcntl(trial.fd, F_SETFL, flags) == 0, "restore the flags");
#ifdef __APPLE__
        if (trial.reader == SOURCE) {
            fcntl(trial.fd, F_SETFL, flags | O_NONBLOCK);
            dispatch_source_t source = start_source(queue, over);
            while (!atomic_load(&done) && !atomic_load(&abandoned)) {}
            dispatch_source_cancel(source);
            dispatch_semaphore_wait(over, DISPATCH_TIME_FOREVER);
            dispatch_release(source);
            atomic_store(&done, 2);
            continue;
        }
#endif
        read_end();
        atomic_store(&done, 2);
    }
}

int main(int argc, char **argv)
{
    int rounds = argc > 1 ? atoi(argv[1]) : 1000, most = argc > 2 ? atoi(argv[2]) : 20;
    struct utsname system;
    require(uname(&system) == 0, "uname");
    printf("%s %s %s\n", system.sysname, system.release, system.machine);
    struct sigaction quiet = {.sa_handler = interrupted};
    sigaction(SIGUSR1, &quiet, NULL);
    signal(SIGPIPE, SIG_IGN);
    pthread_t thread;
    require(pthread_create(&thread, NULL, read_ends, NULL) == 0, "pthread_create");
    int number = 0;
    for (int action = 0; action < ACTIONS; ++action) {
        for (int reader = 0; reader < READERS; ++reader) {
#ifndef __APPLE__
            if (reader == SOURCE) continue;
#endif
            for (int toggle = 0; toggle < 2; ++toggle) {
                int lost = 0, failed_ends = 0, wrong = 0, woken = 0, round = 0;
                for (; round < rounds && lost < most; ++round) {
                    int pair[2];
                    require(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0, "socketpair");
                    // Either end may be the one that comes first in memory.
                    int near = pair[round & 1], far = pair[!(round & 1)];
                    trial.fd = far, trial.toggle = toggle, trial.reader = reader;
                    atomic_store(&ready, 0);
                    atomic_store(&done, 0);
                    atomic_store(&abandoned, 0);
                    atomic_store(&turn, ++number);
                    while (!atomic_load(&ready)) {}
                    spin(round / 2 % 200 * (reader == SOURCE ? 100 : 20));
                    int result = action == CLOSE ? close(near)
                        : shutdown(action == OWN_ENDS ? far : near, action == WRITE_END ? SHUT_WR : SHUT_RDWR);
                    int reason = result < 0 ? errno : 0;
                    failed_ends += result != 0;
                    if (!finished(200)) {
                        ++lost;
                        struct pollfd status = {.fd = far, .events = POLLIN};
                        int seen = poll(&status, 1, 0);
                        char byte;
                        ssize_t peek = recv(far, &byte, 1, MSG_PEEK | MSG_DONTWAIT);
                        int peek_reason = peek < 0 ? errno : 0, after = 0;
                        if (action != CLOSE) {
                            close(near);
                            after = finished(1000);
                            woken += after;
                        }
                        if (lost <= 2) {
                            printf("  lost in round %d: rc=%d errno=%d poll=%d revents=%#x peek=%zd peek_errno=%d woken_by_close=%d\n",
                                   round, result, reason, seen, (unsigned)status.revents, peek, peek_reason, after);
                        }
                        atomic_store(&abandoned, 1);
                        while (atomic_load(&done) != 2) {
                            pthread_kill(thread, SIGUSR1);
                            usleep(1000);
                        }
                    } else {
                        while (atomic_load(&done) != 2) {}
                        wrong += trial.result != 0;
                        if (action != CLOSE) close(near);
                    }
                    close(far);
                }
                printf("RESULT %-13s %-14s toggle=%d rounds=%d lost=%d woken_by_close=%d failed_ends=%d wrong_reads=%d\n",
                       action_names[action], reader_names[reader], toggle, round, lost, woken, failed_ends, wrong);
                fflush(stdout);
            }
        }
    }
    atomic_store(&turn, -1);
    pthread_join(thread, NULL);
}
