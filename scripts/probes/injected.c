// Stands for a library of someone else. Creates the file in NEXO_PROBE_MARK as soon as a program loads it.
#include <fcntl.h>
#include <stdlib.h>
#include <unistd.h>

__attribute__((constructor)) static void loaded(void) {
    const char *mark = getenv("NEXO_PROBE_MARK");
    if (mark) close(open(mark, O_WRONLY | O_CREAT, 0600));
}
