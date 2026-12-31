// Measure Unix stream EOF after a handshake-like exchange.
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/socket.h>
#include <sys/utsname.h>
#include <unistd.h>

struct trial {
    int fd, ready, done, use_poll, toggle;
    ssize_t result;
    int error;
};

static void require(int condition, const char *operation)
{
    if (!condition) {
        perror(operation);
        exit(2);
    }
}

static int wait_readable(int fd, int milliseconds, short *events)
{
    struct pollfd status = {.fd = fd, .events = POLLIN};
    int result;
    do {
        result = poll(&status, 1, milliseconds);
    } while (result < 0 && errno == EINTR);
    require(result >= 0, "poll");
    *events = status.revents;
    return result;
}

static void *receive_end(void *context)
{
    struct trial *trial = context;
    int flags = fcntl(trial->fd, F_GETFL);
    require(flags >= 0, "F_GETFL");
    if (trial->toggle) {
        require(fcntl(trial->fd, F_SETFL, flags | O_NONBLOCK) == 0, "enable O_NONBLOCK");
    }
    char byte = 0;
    short events;
    require(wait_readable(trial->fd, -1, &events) == 1, "handshake readiness");
    require(recv(trial->fd, &byte, 1, MSG_DONTWAIT) == 1 && byte == 'H', "receive handshake");
    if (trial->toggle) {
        require(fcntl(trial->fd, F_SETFL, flags) == 0, "restore flags");
    }
    require(write(trial->ready, &byte, 1) == 1, "signal reader ready");

    do {
        if (trial->use_poll) {
            wait_readable(trial->fd, -1, &events);
            trial->result = recv(trial->fd, &byte, 1, MSG_DONTWAIT);
        } else {
            trial->result = read(trial->fd, &byte, 1);
        }
        trial->error = trial->result < 0 ? errno : 0;
    } while (trial->error == EINTR || (trial->use_poll && trial->error == EAGAIN));
    require(write(trial->done, &byte, 1) == 1, "signal reader done");
    return NULL;
}

int main(int argc, char **argv)
{
    int rounds = argc > 1 ? atoi(argv[1]) : 1000;
    require(rounds > 0, "positive round count");
    struct utsname system;
    require(uname(&system) == 0, "uname");
    printf("%s %s %s\n", system.sysname, system.release, system.machine);
    const char *names[] = {"SHUT_WR", "SHUT_RDWR", "close"};
    for (int action = 0; action < 3; ++action) {
        for (int use_poll = 0; use_poll < 2; ++use_poll) {
            for (int toggle = 0; toggle < 2; ++toggle) {
                int timeouts = 0, errors = 0, end_errors = 0;
                for (int i = 0; i < rounds; ++i) {
                    alarm(5);
                    int pair[2], ready[2], done[2];
                    require(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0, "socketpair");
                    require(pipe(ready) == 0 && pipe(done) == 0, "pipe");
                    struct trial trial = {.fd = pair[1], .ready = ready[1], .done = done[1],
                                          .use_poll = use_poll, .toggle = toggle};
                    pthread_t reader;
                    require(pthread_create(&reader, NULL, receive_end, &trial) == 0, "pthread_create");
                    char byte = 'H';
                    require(send(pair[0], &byte, 1, 0) == 1, "send handshake");
                    require(read(ready[0], &byte, 1) == 1, "wait for reader");
                    if (i % 2) {
                        usleep(100);
                    }
                    int result = action == 2 ? close(pair[0])
                                             : shutdown(pair[0], action == 0 ? SHUT_WR : SHUT_RDWR);
                    int error = result < 0 ? errno : 0;
                    if (result != 0) {
                        ++end_errors;
                        printf("%s round=%d rc=%d errno=%d\n", names[action], i, result, error);
                    }
                    short events;
                    if (!wait_readable(done[0], 100, &events)) {
                        ++timeouts;
                        int ready_now = wait_readable(pair[1], 0, &events);
                        ssize_t peek = recv(pair[1], &byte, 1, MSG_PEEK | MSG_DONTWAIT);
                        int peek_error = peek < 0 ? errno : 0;
                        printf("%s %s toggle=%d round=%d rc=%d errno=%d poll=%d revents=%#x peek=%zd peek_errno=%d\n",
                               names[action], use_poll ? "poll+recv" : "read", toggle, i, result, error,
                               ready_now, (unsigned)events, peek, peek_error);
                        fflush(stdout);
                        shutdown(pair[1], SHUT_RDWR);
                    }
                    require(pthread_join(reader, NULL) == 0, "pthread_join");
                    errors += trial.result != 0;
                    if (action != 2) {
                        close(pair[0]);
                    }
                    close(pair[1]);
                    close(ready[0]);
                    close(ready[1]);
                    close(done[0]);
                    close(done[1]);
                    alarm(0);
                }
                printf("%s %s toggle=%d rounds=%d timeouts=%d read_errors=%d end_errors=%d\n",
                       names[action], use_poll ? "poll+recv" : "read", toggle, rounds, timeouts, errors, end_errors);
                fflush(stdout);
            }
        }
    }
}
