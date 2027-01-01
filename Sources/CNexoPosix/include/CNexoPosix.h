#ifndef CNEXOPOSIX_H
#define CNEXOPOSIX_H

#include <mach/message.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

/// 1 only when the volume reports both atomic swap and exclusive rename.
int nexo_supports_copy_renames(const char *folder);

// On error, the functions return -1 and leave the reason in errno.

/// Opens a PTY and runs `path` in it, inside `folder`. Succeeds only after the exec has worked.
/// Returns the master side, non-blocking. The child inherits only descriptors 0, 1 and 2.
int nexo_open_pty(const char *path, char *const argv[], char *const envp[], const char *folder,
                  uint16_t columns, uint16_t rows, pid_t *pid);

int nexo_resize_pty(int master, uint16_t columns, uint16_t rows);

/// 1 while the program reads whole lines and does not show what is typed, as when it asks for a password. An editor or the
/// prompt of a shell reads key by key, and is not that.
int nexo_hides_input(int master);
/// 1 while each key goes at once to the program, as at the prompt of a shell, and also when the system does not tell.
int nexo_reads_keys(int master);

/// Starts a process in its own session, with 0, 1 and 2 on /dev/null.
/// The `inherited` descriptors become 3, 4, 5... in the child, and no other gets through.
int nexo_spawn_detached(const char *path, char *const argv[], char *const envp[],
                        const int *inherited, int count, pid_t *pid);

/// The same, with 0 and 1 on `standard`, for a program that is talked to by them. 2 stays on /dev/null, and nothing is inherited.
int nexo_spawn_answering(const char *path, char *const argv[], char *const envp[], int standard, pid_t *pid);

/// Launches in the caller's validated cwd, in a new session with only the three supplied standard descriptors.
/// Returns the errno value on failure.
int nexo_spawn_chat(const char *path, char *const argv[], char *const envp[], const int standard[3], pid_t *pid);

/// Reads exit evidence without releasing the child's PID. Returns 1 on exit, 0 while running, -1 on error.
int nexo_chat_exit(pid_t pid, int32_t *status);

/// 1 if the group has a live member, or if membership cannot be determined.
int nexo_chat_group_live(pid_t group);
int nexo_chat_snapshot(pid_t *members, int capacity);
int nexo_chat_same_user(pid_t pid);

int nexo_peer_uid(int descriptor, uid_t *uid);
/// Who used the other side of a Unix socket last, by reading or writing, as it is now. Fails when that process has exited.
int nexo_peer_token(int descriptor, audit_token_t *token);
/// 1 when `peer` opened the other side of the socket itself: it has it, and always to be closed by an exec. What a process
/// receives from whoever started it never is, since it went through one. 0 also when the system does not tell.
int nexo_peer_opened_socket(int descriptor, pid_t peer);
/// 1 also when the system does not tell.
int nexo_is_traced(pid_t pid);

/// A process as it is now, all from one look of the system. The number may be of another process later, and only together with
/// when it started does it tell which one this is.
struct nexo_process {
    pid_t pid, parent;
    int64_t start_seconds;
    int32_t start_microseconds;
    /// Of its controlling terminal, and -1 without one.
    int32_t terminal;
};
/// Reads the start time of a direct, unreaped chat child, even after it exits.
int nexo_chat_child_start(pid_t pid, int64_t *seconds, int32_t *microseconds);

/// Works for the processes of any user. With ESRCH the process has exited, even if nobody has noticed it yet.
int nexo_read_process(pid_t pid, struct nexo_process *found);

/// Puts /dev/null in the place of 0, 1 and 2 when they are sockets, so that this process never uses one it did not open.
int nexo_drop_standard_sockets(void);

/// Fills `children` with the live processes this one started, whoever they run as. Fails when the system does not tell or
/// when there are more than `capacity`: it never returns a part of them.
int nexo_children(pid_t parent, pid_t *children, int capacity);
/// The foreground group of the terminal of a process. Works for the processes of any user.
pid_t nexo_foreground_group_of(pid_t pid);

pid_t nexo_foreground_group(int master);
/// Fills `members` with the processes of the group and returns how many. Those past `capacity` are left out.
int nexo_group_members(pid_t group, pid_t *members, int capacity);
/// Works for the processes of any user. Only with ESRCH has the process exited, even if nobody has noticed it yet.
pid_t nexo_parent(pid_t pid);
/// With ESRCH the process has exited.
int nexo_process_folder(pid_t pid, char *folder, size_t size);
/// The executable that is running, wherever a link to it is.
int nexo_process_path(pid_t pid, char *path, size_t size);
int nexo_system_name(pid_t pid, char *name, size_t size);
/// Copies argc (int) followed by the executable path and the arguments, the way the system stores them.
/// May contain secrets: the caller must erase `block` right after extracting the name.
ssize_t nexo_process_arguments(pid_t pid, char *block, size_t size);

/// 1 if anything the shell started is alive, also in the background or suspended, or if the system does not tell.
int nexo_shell_has_programs(pid_t shell);

/// Fills `groups` with the process group of each job of the shell, in the foreground, in the background or suspended, and
/// returns how many, which may repeat. A job is what job control makes: a child of the shell, in its session and in a group of
/// its own. A helper is not one: it lost its parent, opened another session, or works for the prompt in the group of the shell.
/// Fails when the system does not tell or when the shell has more than `capacity` children.
int nexo_shell_jobs(pid_t shell, pid_t *groups, int capacity);

/// Fills `programs` with everything alive that the shell started: what is in its session, and the children of all of it. One
/// that opened another session and lost its parent is not found. Fails when the system does not tell or with more than
/// `capacity`.
int nexo_shell_programs(pid_t shell, pid_t *programs, int capacity);

/// Fills `programs` with everything alive of this user, whoever started it, but for this process and what descends from it.
/// Fails when the system does not tell or with more than `capacity`.
int nexo_other_programs(pid_t *programs, int capacity);

/// Sends the signal to every process of the session. Also works after the leader has exited.
void nexo_signal_session(pid_t session, int number);

#endif
