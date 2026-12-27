// Stands for another program of the same user. Asks for what a window would, each request in a connection of its own, and
// prints the answers, one per line. "closed" is a connection the service ended.
#include <arpa/inet.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

enum { CONTROL = 1, INPUT = 2, HEADER = 5 };

static int receive(int descriptor, void *bytes, size_t size) {
    for (size_t done = 0; done < size;) {
        ssize_t count = read(descriptor, (char *)bytes + done, size - done);
        if (count <= 0) return -1;
        done += (size_t)count;
    }
    return 0;
}

static int ask(const char *path, unsigned char kind, const char *body) {
    struct sockaddr_un address = {.sun_family = AF_UNIX};
    if (strlcpy(address.sun_path, path, sizeof address.sun_path) >= sizeof address.sun_path) return -1;
    int descriptor = socket(AF_UNIX, SOCK_STREAM, 0);
    struct timeval limit = {.tv_sec = 5};
    setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, sizeof limit);
    if (connect(descriptor, (struct sockaddr *)&address, sizeof address) != 0) return -1;

    unsigned char header[HEADER];
    char text[4096] = {0};
    uint32_t size = htonl((uint32_t)strlen(body));
    memcpy(header, &size, 4);
    header[4] = kind;
    if (write(descriptor, header, HEADER) != HEADER || write(descriptor, body, strlen(body)) < 0) return -1;
    if (receive(descriptor, header, HEADER) != 0) {
        puts("closed");
    } else {
        memcpy(&size, header, 4);
        size = ntohl(size);
        if (size >= sizeof text || receive(descriptor, text, size) != 0) return -1;
        puts(text);
    }
    close(descriptor);
    return 0;
}

int main(int count, char *arguments[]) {
    if (count != 2) return 64;
    static const char *requests[] = {
        "{\"n\":1,\"body\":{\"hello\":{\"version\":9}}}", "{\"n\":1,\"body\":{\"list\":{}}}",
        "{\"n\":1,\"body\":{\"shutdownService\":{}}}",
    };
    for (size_t i = 0; i < sizeof requests / sizeof *requests; i++) {
        if (ask(arguments[1], CONTROL, requests[i]) != 0) return 1;
    }
    // Keys for a terminal that does not even have to exist.
    return ask(arguments[1], INPUT, "0123456789abcdefexit\n") == 0 ? 0 : 1;
}
