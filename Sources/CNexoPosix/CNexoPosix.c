#include "CNexoPosix.h"

#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/ioctl.h>
#include <sys/proc.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>
#include <util.h>

int nexo_supports_copy_renames(const char *folder) {
    struct attrlist attributes = {
        .bitmapcount = ATTR_BIT_MAP_COUNT,
        .volattr = ATTR_VOL_INFO | ATTR_VOL_CAPABILITIES
    };
    struct {
        uint32_t length;
        vol_capabilities_attr_t volume;
    } result = {0};
    if (getattrlist(folder, &attributes, &result, sizeof result, FSOPT_NOFOLLOW) != 0 ||
        result.length != sizeof result) return 0;
    const uint32_t needed = VOL_CAP_INT_RENAME_SWAP | VOL_CAP_INT_RENAME_EXCL;
    const int index = VOL_CAPABILITIES_INTERFACES;
    return (result.volume.valid[index] & result.volume.capabilities[index] & needed) == needed;
}

// Only system calls run between fork and exec: the parent process has several threads.
static void run_in_child(const char *path, char *const argv[], char *const envp[],
                         const char *folder, int report, int limit) {
    for (int descriptor = 3; descriptor < limit; descriptor++) {
        if (descriptor != report) close(descriptor);
    }
    for (int number = 1; number < NSIG; number++) signal(number, SIG_DFL);
    sigset_t none;
    sigemptyset(&none);
    sigprocmask(SIG_SETMASK, &none, NULL);

    // Without IUTF8, erasing an accented letter on the command line would erase only half of it.
    struct termios mode;
    if (tcgetattr(0, &mode) == 0) {
        mode.c_iflag |= IUTF8;
        tcsetattr(0, TCSANOW, &mode);
    }

    if (chdir(folder) == 0) execve(path, argv, envp);
    int reason = errno;
    (void)write(report, &reason, sizeof reason);
    _exit(127);
}

int nexo_open_pty(const char *path, char *const argv[], char *const envp[], const char *folder,
                  uint16_t columns, uint16_t rows, pid_t *pid) {
    int report[2];
    if (pipe(report) != 0) return -1;
    fcntl(report[0], F_SETFD, FD_CLOEXEC);
    fcntl(report[1], F_SETFD, FD_CLOEXEC);

    struct winsize size = {.ws_row = rows, .ws_col = columns};
    int limit = getdtablesize();
    int master = -1;
    pid_t child = forkpty(&master, NULL, NULL, &size);
    if (child == 0) run_in_child(path, argv, envp, folder, report[1], limit);

    int reason = child < 0 ? errno : 0;
    close(report[1]);
    if (child > 0) {
        // A successful exec closes the pipe without writing anything.
        ssize_t received;
        do received = read(report[0], &reason, sizeof reason);
        while (received < 0 && errno == EINTR);
        if (received != sizeof reason) reason = 0;
        if (reason != 0) {
            close(master);
            while (waitpid(child, NULL, 0) < 0 && errno == EINTR) {}
        }
    }
    close(report[0]);
    if (reason != 0) {
        errno = reason;
        return -1;
    }

    fcntl(master, F_SETFD, FD_CLOEXEC);
    fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK);
    *pid = child;
    return master;
}

int nexo_resize_pty(int master, uint16_t columns, uint16_t rows) {
    struct winsize size = {.ws_row = rows, .ws_col = columns};
    return ioctl(master, TIOCSWINSZ, &size);
}

int nexo_hides_input(int master) {
    struct termios mode;
    return tcgetattr(master, &mode) == 0 && (mode.c_lflag & ICANON) != 0 && (mode.c_lflag & ECHO) == 0;
}

int nexo_reads_keys(int master) {
    struct termios mode;
    return tcgetattr(master, &mode) != 0 || (mode.c_lflag & ICANON) == 0;
}

static int spawn_in_own_session(const char *path, char *const argv[], char *const envp[], int standard,
                                const int *inherited, int count, pid_t *pid) {
    // To high numbers first: an inherited descriptor may sit exactly where another one has to go.
    enum { MAX_INHERITED = 8 };
    int high[MAX_INHERITED];
    if (count > MAX_INHERITED) {
        errno = EINVAL;
        return -1;
    }
    for (int i = 0; i < count; i++) high[i] = fcntl(inherited[i], F_DUPFD_CLOEXEC, 100);

    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attributes;
    posix_spawn_file_actions_init(&actions);
    posix_spawnattr_init(&attributes);
    if (standard >= 0) {
        posix_spawn_file_actions_adddup2(&actions, standard, 0);
        posix_spawn_file_actions_adddup2(&actions, standard, 1);
    } else {
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0);
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0);
    }
    posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0);
    for (int i = 0; i < count; i++) posix_spawn_file_actions_adddup2(&actions, high[i], 3 + i);

    sigset_t all, none;
    sigfillset(&all);
    sigemptyset(&none);
    posix_spawnattr_setsigdefault(&attributes, &all);
    posix_spawnattr_setsigmask(&attributes, &none);
    posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT |
                                             POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK);

    int reason = posix_spawn(pid, path, &actions, &attributes, argv, envp);
    posix_spawnattr_destroy(&attributes);
    posix_spawn_file_actions_destroy(&actions);
    for (int i = 0; i < count; i++) close(high[i]);
    errno = reason;
    return reason == 0 ? 0 : -1;
}

int nexo_spawn_detached(const char *path, char *const argv[], char *const envp[],
                        const int *inherited, int count, pid_t *pid) {
    return spawn_in_own_session(path, argv, envp, -1, inherited, count, pid);
}

int nexo_spawn_answering(const char *path, char *const argv[], char *const envp[], int standard, pid_t *pid) {
    // The first copy would close it for the second one.
    if (standard < 3) {
        errno = EBADF;
        return -1;
    }
    return spawn_in_own_session(path, argv, envp, standard, NULL, 0, pid);
}

int nexo_spawn_chat(const char *path, char *const argv[], char *const envp[], const int standard[3], pid_t *pid) {
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attributes;
    int reason = posix_spawn_file_actions_init(&actions);
    if (reason != 0) return reason;
    reason = posix_spawnattr_init(&attributes);
    if (reason == 0) {
        sigset_t all, none;
        sigfillset(&all);
        sigemptyset(&none);
        reason = posix_spawnattr_setsigdefault(&attributes, &all);
        if (!reason) reason = posix_spawnattr_setsigmask(&attributes, &none);
        if (!reason) reason = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT |
                                                                  POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK);
        for (int i = 0; i < 3 && !reason; i++) reason = posix_spawn_file_actions_adddup2(&actions, standard[i], i);
        if (!reason) reason = posix_spawn(pid, path, &actions, &attributes, argv, envp);
        posix_spawnattr_destroy(&attributes);
    }
    posix_spawn_file_actions_destroy(&actions);
    return reason;
}

int nexo_chat_exit(pid_t pid, int32_t *status) {
    siginfo_t info = {0};
    int result;
    do result = waitid(P_PID, (id_t)pid, &info, WEXITED | WNOHANG | WNOWAIT);
    while (result < 0 && errno == EINTR);
    if (result < 0 || info.si_pid == 0) return result;
    *status = info.si_code == CLD_EXITED ? (info.si_status & 0xff) : -info.si_status;
    return 1;
}

int nexo_chat_group_live(pid_t group) {
    pid_t members[1024];
    errno = 0;
    int bytes = proc_listpids(PROC_PGRP_ONLY, (uint32_t)group, members, sizeof members);
    if (bytes < 0 || (bytes == 0 && errno != 0) || (size_t)bytes >= sizeof members) return 1;
    for (int i = 0; i < bytes / sizeof(pid_t); i++) {
        struct nexo_process found;
        if (members[i] > 0 && (nexo_read_process(members[i], &found) == 0 || errno != ESRCH)) return 1;
    }
    return 0;
}

int nexo_peer_uid(int descriptor, uid_t *uid) {
    gid_t group;
    return getpeereid(descriptor, uid, &group);
}

int nexo_peer_token(int descriptor, audit_token_t *token) {
    socklen_t size = sizeof *token;
    if (getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, token, &size) != 0) return -1;
    return size == sizeof *token ? 0 : -1;
}

// libproc answers how much it read, and zero for an error. Part of a record is an error too, and must not leave in errno the
// reason of an older one, which could say that something is gone.
static int whole_record(int size, size_t expected) {
    if (size == (int)expected) return 0;
    if (size > 0 || errno == 0) errno = EIO;
    return -1;
}

static int socket_record(pid_t pid, int descriptor, struct socket_fdinfo *info) {
    errno = 0;
    return whole_record(proc_pidfdinfo(pid, descriptor, PROC_PIDFDSOCKETINFO, info, sizeof *info), sizeof *info);
}

int nexo_peer_opened_socket(int descriptor, pid_t peer) {
    struct socket_fdinfo info;
    if (socket_record(getpid(), descriptor, &info) != 0 || info.psi.soi_kind != SOCKINFO_UN) return 0;
    uint64_t other = info.psi.soi_proto.pri_un.unsi_conn_so;
    if (other == 0) return 0;

    int bytes = proc_pidinfo(peer, PROC_PIDLISTFDS, 0, NULL, 0);
    if (bytes <= 0) return 0;
    // Slack for descriptors opened between the two calls. A full list may be missing some.
    int capacity = bytes + 64 * (int)sizeof(struct proc_fdinfo);
    struct proc_fdinfo *list = malloc((size_t)capacity);
    if (!list) return 0;
    bytes = proc_pidinfo(peer, PROC_PIDLISTFDS, 0, list, capacity);
    int found = 0, opened = bytes > 0 && bytes < capacity;
    for (int i = 0; opened && i < bytes / (int)sizeof *list; i++) {
        if (list[i].proc_fdtype != PROX_FDTYPE_SOCKET) continue;
        if (socket_record(peer, list[i].proc_fd, &info) != 0) {
            // Closed in the meantime.
            if (errno != EBADF) opened = 0;
        } else if (info.psi.soi_so == other) {
            found = 1;
            if ((info.pfi.fi_status & PROC_FP_CLEXEC) == 0) opened = 0;
        }
    }
    free(list);
    return found && opened;
}

// Works for the processes of any user, as `ps` does.
static int process_record(pid_t pid, struct kinfo_proc *info) {
    int query[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
    size_t size = sizeof *info;
    if (sysctl(query, 4, info, &size, NULL, 0) != 0) return -1;
    if (size == sizeof *info) return 0;
    // Nothing at all is how the system says that there is no such process.
    errno = size == 0 ? ESRCH : EIO;
    return -1;
}

int nexo_is_traced(pid_t pid) {
    struct kinfo_proc info;
    return process_record(pid, &info) != 0 || (info.kp_proc.p_flag & P_TRACED) != 0;
}

int nexo_chat_child_start(pid_t pid, int64_t *seconds, int32_t *microseconds) {
    struct kinfo_proc info;
    if (process_record(pid, &info) != 0 || info.kp_eproc.e_ppid != getpid()) return -1;
    *seconds = info.kp_proc.p_starttime.tv_sec;
    *microseconds = info.kp_proc.p_starttime.tv_usec;
    return 0;
}

int nexo_read_process(pid_t pid, struct nexo_process *found) {
    struct kinfo_proc info;
    if (process_record(pid, &info) != 0) return -1;
    if (info.kp_proc.p_stat == SZOMB || (info.kp_proc.p_flag & P_WEXIT) != 0) {
        errno = ESRCH;
        return -1;
    }
    found->pid = info.kp_proc.p_pid;
    found->parent = info.kp_eproc.e_ppid;
    found->start_seconds = info.kp_proc.p_starttime.tv_sec;
    found->start_microseconds = info.kp_proc.p_starttime.tv_usec;
    found->terminal = info.kp_eproc.e_tdev;
    return 0;
}

int nexo_drop_standard_sockets(void) {
    for (int descriptor = 0; descriptor < 3; descriptor++) {
        struct stat info;
        if (fstat(descriptor, &info) != 0 || !S_ISSOCK(info.st_mode)) continue;
        int null = open("/dev/null", O_RDWR | O_CLOEXEC);
        if (null < 0) return -1;
        int result = dup2(null, descriptor);
        close(null);
        if (result < 0) return -1;
    }
    return 0;
}

int nexo_children(pid_t parent, pid_t *children, int capacity) {
    // `proc_listpids` answers zero both for no children and for an error: only errno tells.
    errno = 0;
    int bytes = proc_listpids(PROC_PPID_ONLY, (uint32_t)parent, children, capacity * (int)sizeof(pid_t));
    if (bytes < 0 || (bytes == 0 && errno != 0)) return -1;
    int count = bytes / (int)sizeof(pid_t), alive = 0;
    if (count >= capacity) {
        errno = E2BIG;
        return -1;
    }
    for (int i = 0; i < count; i++) {
        struct kinfo_proc info;
        if (children[i] <= 0) continue;
        if (process_record(children[i], &info) != 0) {
            if (errno == ESRCH) continue;
            return -1;
        }
        if (info.kp_proc.p_stat != SZOMB) children[alive++] = children[i];
    }
    return alive;
}

pid_t nexo_foreground_group_of(pid_t pid) {
    struct kinfo_proc info;
    return process_record(pid, &info) == 0 ? info.kp_eproc.e_tpgid : -1;
}

pid_t nexo_foreground_group(int master) {
    return tcgetpgrp(master);
}

int nexo_group_members(pid_t group, pid_t *members, int capacity) {
    int bytes = proc_listpids(PROC_PGRP_ONLY, (uint32_t)group, members, capacity * (int)sizeof(pid_t));
    return bytes < 0 ? -1 : bytes / (int)sizeof(pid_t);
}

pid_t nexo_parent(pid_t pid) {
    struct proc_bsdshortinfo info;
    errno = 0;
    if (whole_record(proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, sizeof info), sizeof info) != 0) return -1;
    return (pid_t)info.pbsi_ppid;
}

int nexo_process_folder(pid_t pid, char *folder, size_t size) {
    struct proc_vnodepathinfo info;
    errno = 0;
    if (whole_record(proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, sizeof info), sizeof info) != 0) return -1;
    if (info.pvi_cdir.vip_path[0] != 0 && strlcpy(folder, info.pvi_cdir.vip_path, size) < size) return 0;
    errno = EIO;
    return -1;
}

int nexo_process_path(pid_t pid, char *path, size_t size) {
    // The function wants room for the longest one, and answers zero when it fails.
    char found[PROC_PIDPATHINFO_MAXSIZE];
    int length = proc_pidpath(pid, found, sizeof found);
    if (length <= 0) return -1;
    if ((size_t)length >= size) {
        errno = ENAMETOOLONG;
        return -1;
    }
    memcpy(path, found, (size_t)length);
    path[length] = 0;
    return 0;
}

int nexo_system_name(pid_t pid, char *name, size_t size) {
    struct proc_bsdinfo info;
    if (proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof info) != sizeof info) return -1;
    strlcpy(name, info.pbi_name[0] ? info.pbi_name : info.pbi_comm, size);
    return 0;
}

ssize_t nexo_process_arguments(pid_t pid, char *block, size_t size) {
    int query[] = {CTL_KERN, KERN_PROCARGS2, pid};
    if (sysctl(query, 3, block, &size, NULL, 0) != 0) return -1;
    return (ssize_t)size;
}

// The caller frees the list. NULL when the system does not give it.
static pid_t *all_processes(int *count) {
    *count = proc_listallpids(NULL, 0);
    if (*count <= 0) return NULL;
    // Slack for processes born between the two calls.
    size_t bytes = (size_t)(*count + 256) * sizeof(pid_t);
    pid_t *all = malloc(bytes);
    if (all) *count = proc_listallpids(all, (int)bytes);
    return all;
}

int nexo_shell_has_programs(pid_t shell) {
    // A child may have left the session, and a grandchild may have lost its parent.
    pid_t children[64] = {0};
    int bytes = proc_listpids(PROC_PPID_ONLY, (uint32_t)shell, children, sizeof children);
    if (bytes < 0) return 1;
    for (int i = 0; i < bytes / (int)sizeof(pid_t); i++) {
        if (children[i] > 0) return 1;
    }
    int count;
    pid_t *all = all_processes(&count);
    if (!all) return 1;
    int found = count <= 0;
    for (int i = 0; i < count && !found; i++) {
        found = all[i] > 1 && all[i] != shell && getsid(all[i]) == shell;
    }
    free(all);
    return found;
}

int nexo_shell_jobs(pid_t shell, pid_t *groups, int capacity) {
    if (capacity <= 0) {
        errno = EINVAL;
        return -1;
    }
    int count = nexo_children(shell, groups, capacity), jobs = 0;
    if (count < 0) return -1;
    for (int i = 0; i < count; i++) {
        // Each group goes to a place already read.
        pid_t child = groups[i], group = getpgid(child), session = group < 0 ? -1 : getsid(child);
        if (session < 0) {
            // It has just exited.
            if (errno == ESRCH) continue;
            return -1;
        }
        if (session == shell && group != shell) groups[jobs++] = group;
    }
    return jobs;
}

// Adds to a list what is not there yet. -1 when it does not fit.
static int add_process(pid_t *list, int count, int capacity, pid_t pid) {
    for (int i = 0; i < count; i++) {
        if (list[i] == pid) return count;
    }
    if (count == capacity) {
        errno = E2BIG;
        return -1;
    }
    list[count] = pid;
    return count + 1;
}

int nexo_chat_snapshot(pid_t *members, int capacity) {
    int total, found = 0;
    pid_t *all = all_processes(&total);
    if (!all) return -1;
    if (total <= 0) found = -1;
    for (int i = 0; i < total && found >= 0; i++) {
        if (all[i] > 1 && nexo_chat_same_user(all[i])) found = add_process(members, found, capacity, all[i]);
    }
    free(all);
    return found;
}

int nexo_chat_same_user(pid_t pid) {
    struct proc_bsdshortinfo info;
    return proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, sizeof info) == sizeof info &&
           info.pbsi_uid == getuid();
}

int nexo_shell_programs(pid_t shell, pid_t *programs, int capacity) {
    int total, found = 0;
    pid_t *all = all_processes(&total);
    if (!all) return -1;
    if (total <= 0) found = -1;
    for (int i = 0; i < total && found >= 0; i++) {
        if (all[i] > 1 && all[i] != shell && getsid(all[i]) == shell) found = add_process(programs, found, capacity, all[i]);
    }
    free(all);
    // What one of them started may have opened another session.
    for (int i = -1; i < found; i++) {
        pid_t children[256];
        int count = nexo_children(i < 0 ? shell : programs[i], children, 256);
        if (count < 0) return -1;
        for (int j = 0; j < count && found >= 0; j++) found = add_process(programs, found, capacity, children[j]);
    }
    return found;
}

static int is_ours(pid_t pid) {
    // A number may be used again while this looks, and the way up would have no end.
    for (int i = 0; i < 64 && pid > 1; i++) {
        if (pid == getpid()) return 1;
        pid = nexo_parent(pid);
    }
    return 0;
}

int nexo_other_programs(pid_t *programs, int capacity) {
    int total, found = 0;
    pid_t *all = all_processes(&total);
    if (!all) return -1;
    if (total <= 0) found = -1;
    for (int i = 0; i < total && found >= 0; i++) {
        struct proc_bsdshortinfo info;
        // One that has just exited, or that is not to be known.
        if (all[i] <= 1 || proc_pidinfo(all[i], PROC_PIDT_SHORTBSDINFO, 0, &info, sizeof info) != sizeof info) continue;
        if (info.pbsi_uid == getuid() && !is_ours(all[i])) found = add_process(programs, found, capacity, all[i]);
    }
    free(all);
    return found;
}

void nexo_signal_session(pid_t session, int number) {
    int count;
    pid_t *all = all_processes(&count);
    if (!all) return;
    for (int i = 0; i < count; i++) {
        if (all[i] > 1 && getsid(all[i]) == session) kill(all[i], number);
    }
    free(all);
}
