// Dedicated Sparkle 2.11.2 update helper for Nexo (production channel only).
//
// Security invariants:
// - The only binary in Nexo.app with com.apple.security.cs.disable-library-validation.
// - Rejects any command-line argument (exit 64) and ignores environment URL/path/key inputs.
// - Derives the host Nexo.app bundle strictly from its own resolved executable path and pins
//   `feedURLStringForUpdater:` to the validated Info.plist URL so NSUserDefaults cannot override it.
// - Authenticates the peer on descriptor 3 against the exact CDHash of <Nexo.app>/Contents/MacOS/Nexo,
//   FD_CLOEXEC ownership (peer opened its own socket), non-debugged/non-traced status, and a 32-byte
//   mutual challenge-response handshake before touching Sparkle.
// - Keeps downloaded updates inert by pausing inside `updater:willExtractUpdate:` (before Autoupdate
//   is launched or any DMG is mounted).
// - In `verify`, validates the real Ed25519 signature over the downloaded DMG bytes using the bundle's
//   `SUPublicEDKey` (via `O_NOFOLLOW`, regular file, exact length matching the signed enclosure) BEFORE
//   the window shuts down nexo-service or terminals.
// - Emits `handoff` only inside `showReadyToInstallAndRelaunch:` after Sparkle finishes preparing the
//   update, then waits for the window to exit. From then on Autoupdate replaces the app by itself: when Nexo has
//   opened again the helper asks it to stop, which may come too late.
// - `discard` before `handoff` refuses the update while the window is there. When the window itself is lost after
//   `install`, Autoupdate may finish the replacement. That is on purpose: the person asked for it, the service has saved
//   the text and is ending the terminals, and stopping Autoupdate halfway could leave less than a whole app.
// - Enforces a single installer via flock + live Sparkle Autoupdate/Updater process checks, and cleans
//   up discarded downloads and stale leftovers when no installer is active.

#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <Sparkle/Sparkle.h>
#import <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <limits.h>
#include <mach/message.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/file.h>
#include <sys/proc_info.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <sysexits.h>
#include <time.h>
#include <unistd.h>

extern int32_t nexo_verify_ed25519_file(const char *path,
                                        const uint8_t *publicKey,
                                        const uint8_t *signature,
                                        uint64_t expectedLength);

static const int kControlFD = 3;
static const uint8_t kHandshakeCall = 0xFF;
enum : size_t { kChallengeLength = 32 };
static const size_t kMaxLineBytes = 16384;
static const uint64_t kHandshakeTimeoutMs = 2000;
static const double kWindowExitWaitSeconds = 20.0;

static int dropStandardSockets(void) {
    for (int fd = 0; fd < 3; fd++) {
        struct stat info;
        if (fstat(fd, &info) != 0 || !S_ISSOCK(info.st_mode)) {
            continue;
        }
        int devNull = open("/dev/null", O_RDWR | O_CLOEXEC);
        if (devNull < 0) {
            return -1;
        }
        int res = dup2(devNull, fd);
        close(devNull);
        if (res < 0) {
            return -1;
        }
    }
    return 0;
}

static int wholeRecord(int size, size_t expected) {
    if (size == (int)expected) {
        return 0;
    }
    if (size > 0 || errno == 0) {
        errno = EIO;
    }
    return -1;
}

static int socketRecord(pid_t pid, int fd, struct socket_fdinfo *info) {
    errno = 0;
    return wholeRecord(proc_pidfdinfo(pid, fd, PROC_PIDFDSOCKETINFO, info, sizeof(*info)), sizeof(*info));
}

static BOOL peerOpenedSocket(int fd, pid_t peer) {
    struct socket_fdinfo info;
    if (socketRecord(getpid(), fd, &info) != 0 || info.psi.soi_kind != SOCKINFO_UN) {
        return NO;
    }
    uint64_t other = info.psi.soi_proto.pri_un.unsi_conn_so;
    if (other == 0) {
        return NO;
    }
    int bytes = proc_pidinfo(peer, PROC_PIDLISTFDS, 0, NULL, 0);
    if (bytes <= 0) {
        return NO;
    }
    int capacity = bytes + 64 * (int)sizeof(struct proc_fdinfo);
    struct proc_fdinfo *list = malloc((size_t)capacity);
    if (!list) {
        return NO;
    }
    bytes = proc_pidinfo(peer, PROC_PIDLISTFDS, 0, list, capacity);
    BOOL found = NO;
    BOOL opened = (bytes > 0 && bytes < capacity);
    int count = bytes / (int)sizeof(*list);
    for (int i = 0; opened && i < count; i++) {
        if (list[i].proc_fdtype != PROX_FDTYPE_SOCKET) {
            continue;
        }
        if (socketRecord(peer, list[i].proc_fd, &info) != 0) {
            if (errno != EBADF) {
                opened = NO;
            }
        } else if (info.psi.soi_so == other) {
            found = YES;
            if ((info.pfi.fi_status & PROC_FP_CLEXEC) == 0) {
                opened = NO;
            }
        }
    }
    free(list);
    return found && opened;
}

static BOOL isProcessTraced(pid_t pid) {
    struct kinfo_proc info;
    int query[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
    size_t size = sizeof(info);
    if (sysctl(query, 4, &info, &size, NULL, 0) != 0 || size != sizeof(info)) {
        return YES;
    }
    return (info.kp_proc.p_flag & P_TRACED) != 0;
}

static BOOL readPeerAuditToken(int fd, audit_token_t *outToken) {
    socklen_t size = sizeof(*outToken);
    return getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, outToken, &size) == 0 && size == sizeof(*outToken);
}

static NSData * _Nullable cdHashOfStaticCode(SecStaticCodeRef code) {
    CFDictionaryRef info = NULL;
    if (SecCodeCopySigningInformation(code, kSecCSDefaultFlags, &info) != errSecSuccess || info == NULL) {
        return nil;
    }
    NSData *hash = nil;
    NSDictionary *dict = (__bridge NSDictionary *)info;
    id value = dict[(__bridge NSString *)kSecCodeInfoUnique];
    if ([value isKindOfClass:[NSData class]] && ((NSData *)value).length > 0) {
        hash = [(NSData *)value copy];
    }
    CFRelease(info);
    return hash;
}

static NSData * _Nullable cdHashOfFile(NSString *path) {
    NSURL *url = [NSURL fileURLWithPath:path];
    SecStaticCodeRef staticCode = NULL;
    if (SecStaticCodeCreateWithPath((__bridge CFURLRef)url, kSecCSDefaultFlags, &staticCode) != errSecSuccess ||
        staticCode == NULL) {
        return nil;
    }
    NSData *hash = cdHashOfStaticCode(staticCode);
    CFRelease(staticCode);
    return hash;
}

static NSString *hexString(NSData *data) {
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    NSMutableString *out = [NSMutableString stringWithCapacity:data.length * 2];
    for (NSUInteger i = 0; i < data.length; i++) {
        [out appendFormat:@"%02x", bytes[i]];
    }
    return out;
}

static BOOL isDynamicCodeDebugged(SecCodeRef code) {
    CFDictionaryRef info = NULL;
    OSStatus status = SecCodeCopySigningInformation((SecStaticCodeRef)code, kSecCSDynamicInformation, &info);
    if (status != errSecSuccess || info == NULL) {
        return YES;
    }
    NSDictionary *dict = (__bridge NSDictionary *)info;
    NSNumber *flags = dict[(__bridge NSString *)kSecCodeInfoStatus];
    BOOL debugged = (flags == nil) || ((flags.unsignedIntValue & kSecCodeStatusDebugged) != 0);
    CFRelease(info);
    return debugged;
}

static BOOL isGuestRunningHash(audit_token_t peerAudit, NSData *expectedHash) {
    NSData *auditData = [NSData dataWithBytes:&peerAudit length:sizeof(peerAudit)];
    NSDictionary *attrs = @{(__bridge NSString *)kSecGuestAttributeAudit: auditData};
    SecCodeRef guest = NULL;
    if (SecCodeCopyGuestWithAttributes(NULL, (__bridge CFDictionaryRef)attrs, kSecCSDefaultFlags, &guest) != errSecSuccess ||
        guest == NULL) {
        return NO;
    }
    SecStaticCodeRef staticCode = NULL;
    BOOL ok = NO;
    if (SecCodeCopyStaticCode(guest, kSecCSDefaultFlags, &staticCode) == errSecSuccess && staticCode != NULL) {
        NSData *actual = cdHashOfStaticCode(staticCode);
        CFRelease(staticCode);
        if (actual != nil && [actual isEqualToData:expectedHash]) {
            NSString *reqString = [NSString stringWithFormat:@"cdhash H\"%@\"", hexString(expectedHash)];
            SecRequirementRef req = NULL;
            if (SecRequirementCreateWithString((__bridge CFStringRef)reqString, kSecCSDefaultFlags, &req) == errSecSuccess &&
                req != NULL) {
                if (SecCodeCheckValidity(guest, kSecCSDefaultFlags, req) == errSecSuccess) {
                    pid_t pid = (pid_t)peerAudit.val[5];
                    ok = !isDynamicCodeDebugged(guest) && !isProcessTraced(pid);
                }
                CFRelease(req);
            }
        }
    }
    CFRelease(guest);
    return ok;
}

static uint64_t nowMs(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1000000ULL;
}

static BOOL recvExact(int fd, uint8_t *buffer, size_t count, uint64_t deadlineMs) {
    size_t got = 0;
    while (got < count) {
        ssize_t n = recv(fd, buffer + got, count - got, MSG_DONTWAIT);
        if (n > 0) {
            got += (size_t)n;
            continue;
        }
        if (n == 0 || (errno != EAGAIN && errno != EINTR)) {
            return NO;
        }
        uint64_t now = nowMs();
        if (now >= deadlineMs) {
            return NO;
        }
        struct pollfd pfd = {.fd = fd, .events = POLLIN, .revents = 0};
        (void)poll(&pfd, 1, (int)(deadlineMs - now));
    }
    return YES;
}

static BOOL sendExact(int fd, const uint8_t *buffer, size_t count, uint64_t deadlineMs) {
    size_t sent = 0;
    while (sent < count) {
        ssize_t n = send(fd, buffer + sent, count - sent, MSG_NOSIGNAL);
        if (n > 0) {
            sent += (size_t)n;
            continue;
        }
        if (n == 0 || (errno != EAGAIN && errno != EINTR)) {
            return NO;
        }
        uint64_t now = nowMs();
        if (now >= deadlineMs) {
            return NO;
        }
        struct pollfd pfd = {.fd = fd, .events = POLLOUT, .revents = 0};
        (void)poll(&pfd, 1, (int)(deadlineMs - now));
    }
    return YES;
}

static BOOL authenticateWindowPeer(int fd, NSString *windowExecPath, pid_t *outWindowPid) {
    uid_t peerUid = (uid_t)-1;
    gid_t peerGid = (gid_t)-1;
    if (getpeereid(fd, &peerUid, &peerGid) != 0 || peerUid != getuid()) {
        return NO;
    }

    NSData *expectedHash = cdHashOfFile(windowExecPath);
    if (expectedHash == nil) {
        return NO;
    }

    int origFlags = fcntl(fd, F_GETFL);
    if (origFlags < 0 || fcntl(fd, F_SETFL, origFlags | O_NONBLOCK) != 0) {
        return NO;
    }

    BOOL authenticated = NO;
    uint64_t deadline = nowMs() + kHandshakeTimeoutMs;

    audit_token_t firstAudit;
    uint8_t callByte = 0;
    if (recvExact(fd, &callByte, 1, deadline) &&
        callByte == kHandshakeCall &&
        readPeerAuditToken(fd, &firstAudit)) {
        pid_t windowPid = (pid_t)firstAudit.val[5];
        uint32_t windowVersion = firstAudit.val[7];
        if (windowPid > 1 &&
            peerOpenedSocket(fd, windowPid) &&
            isGuestRunningHash(firstAudit, expectedHash)) {
            uint8_t helperNonce[kChallengeLength];
            arc4random_buf(helperNonce, sizeof(helperNonce));
            uint8_t greeting[1 + kChallengeLength];
            greeting[0] = kHandshakeCall;
            memcpy(greeting + 1, helperNonce, kChallengeLength);

            uint8_t reply[2 * kChallengeLength];
            audit_token_t secondAudit;
            if (sendExact(fd, greeting, sizeof(greeting), deadline) &&
                recvExact(fd, reply, sizeof(reply), deadline) &&
                timingsafe_bcmp(reply + kChallengeLength, helperNonce, kChallengeLength) == 0 &&
                readPeerAuditToken(fd, &secondAudit) &&
                (pid_t)secondAudit.val[5] == windowPid &&
                secondAudit.val[7] == windowVersion) {
                uint8_t extra = 0;
                ssize_t peeked = recv(fd, &extra, 1, MSG_PEEK | MSG_DONTWAIT);
                BOOL noTrailingBytes = (peeked < 0 && errno == EAGAIN);
                if (noTrailingBytes && sendExact(fd, reply, kChallengeLength, deadline)) {
                    *outWindowPid = windowPid;
                    authenticated = YES;
                }
            }
        }
    }

    (void)fcntl(fd, F_SETFL, origFlags);
    return authenticated;
}

static BOOL supportsAtomicSwap(NSString *appBundlePath) {
    NSURL *appURL = [NSURL fileURLWithPath:appBundlePath];
    NSURL *parentURL = [appURL URLByDeletingLastPathComponent];
    NSNumber *supportsSwap = nil;
    NSError *error = nil;
    if (![parentURL getResourceValue:&supportsSwap forKey:NSURLVolumeSupportsSwapRenamingKey error:&error] ||
        !supportsSwap.boolValue) {
        return NO;
    }

    struct attrlist attributes = {
        .bitmapcount = ATTR_BIT_MAP_COUNT,
        .volattr = ATTR_VOL_INFO | ATTR_VOL_CAPABILITIES,
    };
    struct {
        uint32_t length;
        vol_capabilities_attr_t volume;
    } result = {0};
    if (getattrlist(parentURL.fileSystemRepresentation, &attributes, &result, sizeof(result), FSOPT_NOFOLLOW) != 0 ||
        result.length != sizeof(result)) {
        return NO;
    }
    const uint32_t needed = VOL_CAP_INT_RENAME_SWAP;
    const int idx = VOL_CAPABILITIES_INTERFACES;
    return (result.volume.valid[idx] & result.volume.capabilities[idx] & needed) == needed;
}

static BOOL anotherWindowInstanceIsRunning(NSString *resolvedWindowPath, pid_t ignorePid) {
    int count = proc_listallpids(NULL, 0);
    if (count <= 0) {
        return YES;
    }
    size_t bytes = (size_t)(count + 256) * sizeof(pid_t);
    pid_t *pids = malloc(bytes);
    if (!pids) {
        return YES;
    }
    int actual = proc_listallpids(pids, (int)bytes);
    if (actual <= 0) {
        free(pids);
        return YES;
    }
    BOOL found = NO;
    char pathBuf[PROC_PIDPATHINFO_MAXSIZE];
    char realBuf[PATH_MAX];
    const char *target = resolvedWindowPath.fileSystemRepresentation;
    for (int i = 0; i < actual; i++) {
        pid_t pid = pids[i];
        if (pid <= 1 || pid == ignorePid || pid == getpid()) {
            continue;
        }
        int len = proc_pidpath(pid, pathBuf, sizeof(pathBuf));
        if (len <= 0) {
            continue;
        }
        if (strcmp(pathBuf, target) == 0) {
            found = YES;
            break;
        }
        if (realpath(pathBuf, realBuf) != NULL && strcmp(realBuf, target) == 0) {
            found = YES;
            break;
        }
    }
    free(pids);
    return found;
}

/// Checks whether a Sparkle Autoupdate/Updater process or another NexoUpdater belonging to this user is already active.
static BOOL isAnotherSparkleInstallerRunning(void) {
    int count = proc_listallpids(NULL, 0);
    if (count <= 0) {
        return YES;
    }
    size_t bytes = (size_t)(count + 256) * sizeof(pid_t);
    pid_t *pids = malloc(bytes);
    if (!pids) {
        return YES;
    }
    int actual = proc_listallpids(pids, (int)bytes);
    if (actual <= 0) {
        free(pids);
        return YES;
    }
    uid_t myUid = getuid();
    pid_t myPid = getpid();
    BOOL found = NO;
    char pathBuf[PROC_PIDPATHINFO_MAXSIZE];
    for (int i = 0; i < actual; i++) {
        pid_t pid = pids[i];
        if (pid <= 1 || pid == myPid) {
            continue;
        }
        struct proc_bsdshortinfo info;
        if (proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, sizeof(info)) != sizeof(info)) {
            continue;
        }
        if (info.pbsi_uid != myUid) {
            continue;
        }
        int len = proc_pidpath(pid, pathBuf, sizeof(pathBuf));
        if (len <= 0) {
            continue;
        }
        NSString *exe = [NSString stringWithUTF8String:pathBuf];
        if ([exe containsString:@"local.nexo.desktop"] &&
            ([exe hasSuffix:@"/Autoupdate"] ||
             [exe hasSuffix:@"/Updater"] ||
             [exe hasSuffix:@"/NexoUpdater"])) {
            found = YES;
            break;
        }
        if ([exe containsString:@"/NexoUpdater.app/Contents/"] &&
            ([exe hasSuffix:@"/Autoupdate"] ||
             [exe hasSuffix:@"/Updater"] ||
             [exe hasSuffix:@"/NexoUpdater"])) {
            found = YES;
            break;
        }
    }
    free(pids);
    return found;
}

static NSString * _Nullable sparklePersistentDownloadsDir(void) {
    NSString *home = NSHomeDirectory();
    if (home.length == 0) {
        return nil;
    }
    return [home stringByAppendingPathComponent:
            @"Library/Caches/local.nexo.desktop/org.sparkle-project.Sparkle/PersistentDownloads"];
}

static void removeSafeOwnedPath(NSString *path, NSString *allowedParent) {
    if (path.length == 0 || allowedParent.length == 0) {
        return;
    }
    struct stat st;
    if (lstat(path.fileSystemRepresentation, &st) != 0 || st.st_uid != getuid()) {
        return;
    }
    if (S_ISLNK(st.st_mode)) {
        return;
    }
    char parentReal[PATH_MAX];
    char targetParentReal[PATH_MAX];
    if (realpath(allowedParent.fileSystemRepresentation, parentReal) == NULL) {
        return;
    }
    NSString *dir = [path stringByDeletingLastPathComponent];
    if (realpath(dir.fileSystemRepresentation, targetParentReal) == NULL) {
        return;
    }
    NSString *allowedPrefix = [[NSString stringWithUTF8String:parentReal] stringByAppendingString:@"/"];
    NSString *actualDir = [NSString stringWithUTF8String:targetParentReal];
    if (![actualDir isEqualToString:[NSString stringWithUTF8String:parentReal]] &&
        ![actualDir hasPrefix:allowedPrefix]) {
        return;
    }
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}

static int tryAcquireLockNonBlocking(void) {
    NSString *home = NSHomeDirectory();
    if (home.length == 0) {
        return -1;
    }
    NSString *dir = [home stringByAppendingPathComponent:@"Library/Caches/local.nexo.desktop"];
    if (mkdir(dir.fileSystemRepresentation, 0700) != 0 && errno != EEXIST) {
        return -1;
    }
    struct stat dirStat;
    if (lstat(dir.fileSystemRepresentation, &dirStat) != 0 ||
        !S_ISDIR(dirStat.st_mode) ||
        dirStat.st_uid != getuid()) {
        return -1;
    }
    (void)chmod(dir.fileSystemRepresentation, 0700);
    NSString *lockPath = [dir stringByAppendingPathComponent:@"nexo-updater.lock"];
    int fd = open(lockPath.fileSystemRepresentation, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) {
        return -1;
    }
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

/// Sweeps stale leftovers from Sparkle's PersistentDownloads cache when no installer is running.
static void sweepStaleDownloadsIfIdle(void) {
    if (isAnotherSparkleInstallerRunning()) {
        return;
    }
    int lockFD = tryAcquireLockNonBlocking();
    if (lockFD < 0) {
        return;
    }
    NSString *downloadsDir = sparklePersistentDownloadsDir();
    if (downloadsDir.length > 0) {
        struct stat st;
        if (lstat(downloadsDir.fileSystemRepresentation, &st) == 0 &&
            S_ISDIR(st.st_mode) &&
            st.st_uid == getuid()) {
            NSArray<NSString *> *entries =
                [[NSFileManager defaultManager] contentsOfDirectoryAtPath:downloadsDir error:nil];
            for (NSString *name in entries) {
                NSString *entryPath = [downloadsDir stringByAppendingPathComponent:name];
                removeSafeOwnedPath(entryPath, downloadsDir);
            }
        }
    }
    flock(lockFD, LOCK_UN);
    close(lockFD);
}

static BOOL isValidVersionString(NSString * _Nullable value) {
    if (![value isKindOfClass:[NSString class]]) {
        return NO;
    }
    NSData *utf8 = [value dataUsingEncoding:NSUTF8StringEncoding];
    if (utf8.length == 0 || utf8.length > 32) {
        return NO;
    }
    const uint8_t *bytes = (const uint8_t *)utf8.bytes;
    if (bytes[0] < '0' || bytes[0] > '9') {
        return NO;
    }
    for (NSUInteger i = 0; i < utf8.length; i++) {
        uint8_t c = bytes[i];
        BOOL ok = (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
                  c == '.' || c == '-' || c == '+';
        if (!ok) {
            return NO;
        }
    }
    return YES;
}

static NSData * _Nullable decodedPublicEDKey(id _Nullable value) {
    if (![value isKindOfClass:[NSString class]]) {
        return nil;
    }
    NSString *key = (NSString *)value;
    if (key.length != 44) {
        return nil;
    }
    NSData *decoded = [[NSData alloc] initWithBase64EncodedString:key options:0];
    return (decoded != nil && decoded.length == 32) ? decoded : nil;
}

static NSString * _Nullable validatedFeedURLString(id _Nullable value) {
    if (![value isKindOfClass:[NSString class]]) {
        return nil;
    }
    NSString *raw = (NSString *)value;
    if (raw.length == 0 || raw.length > 2048) {
        return nil;
    }
    NSURLComponents *parts = [NSURLComponents componentsWithString:raw];
    if (parts == nil || parts.user != nil || parts.password != nil) {
        return nil;
    }
    if (![parts.scheme.lowercaseString isEqualToString:@"https"] || parts.host.length == 0) {
        return nil;
    }
    return [raw copy];
}

static BOOL validateHostBundleInfo(NSDictionary * _Nullable info,
                                   NSString ** _Nullable outFeedURL,
                                   NSData ** _Nullable outPublicKey) {
    if (![info isKindOfClass:[NSDictionary class]]) {
        return NO;
    }
    if (![info[@"NexoChannel"] isEqual:@"production"]) {
        return NO;
    }
    if (![info[@"CFBundleIdentifier"] isEqual:@"local.nexo.desktop"]) {
        return NO;
    }
    NSData *pubKey = decodedPublicEDKey(info[@"SUPublicEDKey"]);
    NSString *feedURL = validatedFeedURLString(info[@"SUFeedURL"]);
    if (pubKey == nil || feedURL == nil) {
        return NO;
    }
    NSArray<NSString *> *mustBeTrue = @[
        @"SURequireSignedFeed",
        @"SUVerifyUpdateBeforeExtraction",
        @"SURequireFeedBundleIdentifier",
    ];
    for (NSString *key in mustBeTrue) {
        NSNumber *val = info[key];
        if (![val isKindOfClass:[NSNumber class]] || !val.boolValue) {
            return NO;
        }
    }
    NSNumber *expiration = info[@"SUSignedFeedFailureExpirationInterval"];
    if (![expiration isKindOfClass:[NSNumber class]] || expiration.integerValue != 0) {
        return NO;
    }
    NSArray<NSString *> *mustBeFalse = @[
        @"SUAllowsKeyRotationBeforeExtraction",
        @"SUAllowsPackageUpdates",
        @"SUAllowsAutomaticUpdates",
        @"SUEnableAutomaticChecks",
        @"SUEnableSystemProfiling",
    ];
    for (NSString *key in mustBeFalse) {
        NSNumber *val = info[key];
        if (![val isKindOfClass:[NSNumber class]] || val.boolValue) {
            return NO;
        }
    }
    if (outFeedURL != NULL) {
        *outFeedURL = feedURL;
    }
    if (outPublicKey != NULL) {
        *outPublicKey = pubKey;
    }
    return YES;
}

static BOOL resolveBundlePaths(NSString **outAppBundle, NSString **outWindowExec) {
    char selfPathBuf[PROC_PIDPATHINFO_MAXSIZE];
    char resolvedBuf[PATH_MAX];
    if (proc_pidpath(getpid(), selfPathBuf, sizeof(selfPathBuf)) <= 0) {
        return NO;
    }
    if (realpath(selfPathBuf, resolvedBuf) == NULL) {
        return NO;
    }
    NSString *execPath = [NSString stringWithUTF8String:resolvedBuf];
    NSArray<NSString *> *parts = execPath.pathComponents;
    if (parts.count < 7) {
        return NO;
    }
    NSUInteger n = parts.count;
    if (![parts[n - 1] isEqualToString:@"NexoUpdater"] ||
        ![parts[n - 2] isEqualToString:@"MacOS"] ||
        ![parts[n - 3] isEqualToString:@"Contents"] ||
        ![parts[n - 4] isEqualToString:@"NexoUpdater.app"] ||
        ![parts[n - 5] isEqualToString:@"Helpers"] ||
        ![parts[n - 6] isEqualToString:@"Contents"]) {
        return NO;
    }
    NSString *appPath = [NSString pathWithComponents:[parts subarrayWithRange:NSMakeRange(0, n - 6)]];
    if (![appPath.pathExtension isEqualToString:@"app"]) {
        return NO;
    }
    NSString *windowCandidate = [appPath stringByAppendingPathComponent:@"Contents/MacOS/Nexo"];
    struct stat st;
    if (lstat(windowCandidate.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode)) {
        return NO;
    }
    char windowReal[PATH_MAX];
    if (realpath(windowCandidate.fileSystemRepresentation, windowReal) == NULL) {
        return NO;
    }
    *outAppBundle = appPath;
    *outWindowExec = [NSString stringWithUTF8String:windowReal];
    return YES;
}

static int acquireInstallerLock(void) {
    // Wait briefly for any previous installer/Autoupdate to finish, keeping strictly one installer at a time.
    for (int attempt = 0; attempt < 30; attempt++) {
        if (!isAnotherSparkleInstallerRunning()) {
            int fd = tryAcquireLockNonBlocking();
            if (fd >= 0) {
                if (!isAnotherSparkleInstallerRunning()) {
                    return fd;
                }
                flock(fd, LOCK_UN);
                close(fd);
            }
        }
        usleep(100000);
    }
    return -1;
}

static BOOL errorChainContainsCode(NSError * _Nullable error, NSString *domain, NSInteger code) {
    NSError *cursor = error;
    for (int depth = 0; cursor != nil && depth < 12; depth++) {
        if ([cursor.domain isEqualToString:domain] && cursor.code == code) {
            return YES;
        }
        NSArray<NSError *> *multiple = cursor.userInfo[NSMultipleUnderlyingErrorsKey];
        if ([multiple isKindOfClass:[NSArray class]]) {
            for (NSError *item in multiple) {
                if (errorChainContainsCode(item, domain, code)) {
                    return YES;
                }
            }
        }
        cursor = cursor.userInfo[NSUnderlyingErrorKey];
    }
    return NO;
}

static BOOL errorChainContainsDomain(NSError * _Nullable error, NSString *domain) {
    NSError *cursor = error;
    for (int depth = 0; cursor != nil && depth < 12; depth++) {
        if ([cursor.domain isEqualToString:domain]) {
            return YES;
        }
        cursor = cursor.userInfo[NSUnderlyingErrorKey];
    }
    return NO;
}

/// Truncates notes on whole composed character boundaries without splitting UTF-8 / emoji sequences.
static NSString *sanitizeNotes(SUAppcastItem *item) {
    if (item.itemDescriptionFormat != nil && ![item.itemDescriptionFormat isEqualToString:@"plain-text"]) {
        return @"";
    }
    NSString *raw = item.itemDescription;
    if (![raw isKindOfClass:[NSString class]] || raw.length == 0) {
        return @"";
    }
    const NSUInteger maxUTF8Bytes = 4096;
    if ([raw lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= maxUTF8Bytes) {
        return raw;
    }
    NSMutableString *trimmed = [NSMutableString string];
    NSUInteger usedBytes = 0;
    NSUInteger index = 0;
    while (index < raw.length) {
        NSRange cluster = [raw rangeOfComposedCharacterSequenceAtIndex:index];
        NSString *piece = [raw substringWithRange:cluster];
        NSUInteger pieceBytes = [piece lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        if (usedBytes + pieceBytes > maxUTF8Bytes) {
            break;
        }
        [trimmed appendString:piece];
        usedBytes += pieceBytes;
        index = NSMaxRange(cluster);
    }
    return trimmed;
}

/// Locates the unique regular archive file downloaded by Sparkle 2.11.2 inside PersistentDownloads.
/// Sparkle stores downloads in 3 levels (`PersistentDownloads/<token>/<App Version>/<suggestedFilename>`),
/// where `<suggestedFilename>` comes from the HTTP response and may differ from the URL's last path component.
/// Refuses any symlink or foreign-owned entry at every level, requires exactly one regular file, and returns
/// the first-level `<token>` directory as `outTokenDir` for cleanup.
static BOOL locateDownloadedArchive(NSString **outFilePath, NSString **outTokenDir) {
    NSString *downloadsDir = sparklePersistentDownloadsDir();
    if (downloadsDir.length == 0) {
        return NO;
    }
    struct stat rootStat;
    if (lstat(downloadsDir.fileSystemRepresentation, &rootStat) != 0 ||
        !S_ISDIR(rootStat.st_mode) ||
        rootStat.st_uid != getuid()) {
        return NO;
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *level1Entries = [fm contentsOfDirectoryAtPath:downloadsDir error:nil];
    if (level1Entries.count == 0) {
        return NO;
    }

    uid_t myUid = getuid();
    NSMutableArray<NSString *> *foundFiles = [NSMutableArray array];
    NSMutableArray<NSString *> *foundTokenDirs = [NSMutableArray array];

    for (NSString *tokenName in level1Entries) {
        NSString *tokenPath = [downloadsDir stringByAppendingPathComponent:tokenName];
        struct stat st1;
        if (lstat(tokenPath.fileSystemRepresentation, &st1) != 0 ||
            st1.st_uid != myUid ||
            S_ISLNK(st1.st_mode)) {
            return NO;
        }
        if (S_ISREG(st1.st_mode)) {
            [foundFiles addObject:tokenPath];
            [foundTokenDirs addObject:tokenPath];
            continue;
        }
        if (!S_ISDIR(st1.st_mode)) {
            return NO;
        }

        NSArray<NSString *> *level2Entries = [fm contentsOfDirectoryAtPath:tokenPath error:nil];
        if (level2Entries == nil) {
            return NO;
        }
        for (NSString *folderName in level2Entries) {
            NSString *folderPath = [tokenPath stringByAppendingPathComponent:folderName];
            struct stat st2;
            if (lstat(folderPath.fileSystemRepresentation, &st2) != 0 ||
                st2.st_uid != myUid ||
                S_ISLNK(st2.st_mode)) {
                return NO;
            }
            if (S_ISREG(st2.st_mode)) {
                [foundFiles addObject:folderPath];
                [foundTokenDirs addObject:tokenPath];
                continue;
            }
            if (!S_ISDIR(st2.st_mode)) {
                return NO;
            }

            NSArray<NSString *> *level3Entries = [fm contentsOfDirectoryAtPath:folderPath error:nil];
            if (level3Entries == nil) {
                return NO;
            }
            for (NSString *fileName in level3Entries) {
                NSString *filePath = [folderPath stringByAppendingPathComponent:fileName];
                struct stat st3;
                if (lstat(filePath.fileSystemRepresentation, &st3) != 0 ||
                    st3.st_uid != myUid ||
                    S_ISLNK(st3.st_mode) ||
                    !S_ISREG(st3.st_mode)) {
                    return NO;
                }
                [foundFiles addObject:filePath];
                [foundTokenDirs addObject:tokenPath];
            }
        }
    }

    if (foundFiles.count != 1) {
        return NO;
    }
    *outFilePath = foundFiles[0];
    *outTokenDir = foundTokenDirs[0];
    return YES;
}

/// Fallback relaunch via `/usr/bin/open` when Sparkle reports installation finished without relaunching.
/// Omits `-n` so macOS activates an already-running instance instead of spawning a duplicate, and
/// avoids injecting `LC_ALL=C` so the relaunched app inherits normal locale behavior.
static void relaunchAppBundle(NSString *appBundlePath) {
    if (appBundlePath.length == 0) {
        return;
    }
    const char *openPath = "/usr/bin/open";
    char *targetArg = strdup(appBundlePath.fileSystemRepresentation);
    if (targetArg == NULL) {
        return;
    }
    char *argv[] = {(char *)openPath, targetArg, NULL};
    char *envp[] = {(char *)"PATH=/usr/bin:/bin:/usr/sbin:/sbin", NULL};

    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    posix_spawn_file_actions_init(&actions);
    posix_spawnattr_init(&attr);
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT);

    pid_t pid = 0;
    int rc = posix_spawn(&pid, openPath, &actions, &attr, argv, envp);
    posix_spawnattr_destroy(&attr);
    posix_spawn_file_actions_destroy(&actions);
    free(targetArg);
    if (rc == 0 && pid > 0) {
        int status = 0;
        while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
    }
}

typedef NS_ENUM(NSInteger, HelperMode) {
    HelperModeIdle = 0,
    HelperModeSearch,
    HelperModeDownload,
};

@interface NexoUpdaterController : NSObject <SPUUserDriver, SPUUpdaterDelegate>
- (nullable instancetype)initWithAppBundlePath:(NSString *)appBundlePath
                                windowExecPath:(NSString *)windowExecPath
                                     windowPid:(pid_t)windowPid
                                     controlFD:(int)controlFD;
- (void)startListening;
@end

@implementation NexoUpdaterController {
    NSString *_appBundlePath;
    NSString *_windowExecPath;
    NSString *_validatedFeedURL;
    NSData *_pinnedPublicKey;
    pid_t _windowPid;
    int _controlFD;
    int _installerLockFD;
    dispatch_queue_t _ioQueue;
    dispatch_queue_t _writeQueue;
    dispatch_semaphore_t _extractGate;
    SPUUpdater *_updater;

    HelperMode _mode;
    NSString *_requestedVersion;
    SUAppcastItem *_downloadedItem;
    NSString *_downloadedFilePath;
    NSString *_downloadedCleanupPath;
    uint64_t _expectedBytes;
    uint64_t _receivedBytes;
    uint64_t _lastReportedBytes;

    _Atomic BOOL _waitingBeforeExtraction;
    _Atomic BOOL _verified;
    _Atomic BOOL _authorizedInstall;
    _Atomic BOOL _handoffSent;
    _Atomic BOOL _cancelledBeforeHandoff;
    /// Only of the I/O queue: after a cancellation nothing else is read, since the descriptor is about to be closed.
    BOOL _stoppedReading;
    BOOL _enteredInstalling;

    void (^_pendingInstallReply)(SPUUserUpdateChoice);
    dispatch_source_t _pidPollTimer;
    NSTimeInterval _waitStartTime;
}

- (nullable instancetype)initWithAppBundlePath:(NSString *)appBundlePath
                                windowExecPath:(NSString *)windowExecPath
                                     windowPid:(pid_t)windowPid
                                     controlFD:(int)controlFD {
    self = [super init];
    if (self != nil) {
        NSBundle *targetBundle = [NSBundle bundleWithPath:appBundlePath];
        NSString *feedURL = nil;
        NSData *pubKey = nil;
        if (targetBundle == nil || !validateHostBundleInfo(targetBundle.infoDictionary, &feedURL, &pubKey)) {
            return nil;
        }
        _appBundlePath = [appBundlePath copy];
        _windowExecPath = [windowExecPath copy];
        _validatedFeedURL = [feedURL copy];
        _pinnedPublicKey = [pubKey copy];
        _windowPid = windowPid;
        _controlFD = controlFD;
        _installerLockFD = -1;
        _ioQueue = dispatch_queue_create("local.nexo.updater.io", DISPATCH_QUEUE_SERIAL);
        _writeQueue = dispatch_queue_create("local.nexo.updater.write", DISPATCH_QUEUE_SERIAL);
        _extractGate = dispatch_semaphore_create(0);
        _mode = HelperModeIdle;
        _updater = [[SPUUpdater alloc] initWithHostBundle:targetBundle
                                        applicationBundle:targetBundle
                                               userDriver:self
                                                 delegate:self];
    }
    return self;
}

- (void)releaseLock {
    if (_installerLockFD >= 0) {
        flock(_installerLockFD, LOCK_UN);
        close(_installerLockFD);
        _installerLockFD = -1;
    }
}

- (void)cleanupDownloadedArtifact {
    NSString *downloadsDir = sparklePersistentDownloadsDir();
    if (_downloadedCleanupPath.length > 0 && downloadsDir.length > 0) {
        removeSafeOwnedPath(_downloadedCleanupPath, downloadsDir);
        _downloadedCleanupPath = nil;
        _downloadedFilePath = nil;
    }
}

- (void)closeControlFD {
    dispatch_sync(_writeQueue, ^{
        if (self->_controlFD >= 0) {
            close(self->_controlFD);
            self->_controlFD = -1;
        }
    });
}

- (BOOL)writeRawLine:(NSData *)line {
    __block BOOL wroteAll = NO;
    dispatch_sync(_writeQueue, ^{
        if (self->_controlFD < 0) {
            return;
        }
        const uint8_t *bytes = (const uint8_t *)line.bytes;
        size_t remaining = line.length;
        while (remaining > 0) {
            ssize_t written = send(self->_controlFD, bytes, remaining, MSG_NOSIGNAL);
            if (written <= 0) {
                if (errno == EINTR) {
                    continue;
                }
                return;
            }
            bytes += written;
            remaining -= (size_t)written;
        }
        wroteAll = YES;
    });
    return wroteAll;
}

- (void)emitEvent:(NSDictionary<NSString *, id> *)payload {
    NSError *err = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:payload options:0 error:&err];
    if (json == nil || json.length + 1 > kMaxLineBytes) {
        // Never drop an oversized or unserializable event silently; emit a bounded error and abort.
        static const char kOversizedError[] = "{\"event\":\"error\",\"code\":\"badPackage\"}\n";
        NSData *fallback = [NSData dataWithBytes:kOversizedError length:sizeof(kOversizedError) - 1];
        [self writeRawLine:fallback];
        if (!_handoffSent) {
            [self abortInertWithCode:1];
        }
        return;
    }
    NSMutableData *line = [NSMutableData dataWithData:json];
    [line appendBytes:"\n" length:1];
    [self writeRawLine:line];
}

- (void)abortInertWithCode:(int)exitCode {
    [self cleanupDownloadedArtifact];
    [self closeControlFD];
    [self releaseLock];
    exit(exitCode);
}

- (void)startListening {
    const int fd = _controlFD;
    dispatch_async(_ioQueue, ^{
        NSMutableData *buffer = [NSMutableData data];
        uint8_t chunk[2048];
        for (;;) {
            if (fd < 0 || self->_handoffSent) {
                return;
            }
            ssize_t n = recv(fd, chunk, sizeof(chunk), 0);
            if (n < 0) {
                if (errno == EINTR) {
                    continue;
                }
                [self handlePeerDisconnect];
                return;
            }
            if (n == 0) {
                [self handlePeerDisconnect];
                return;
            }
            [buffer appendBytes:chunk length:(NSUInteger)n];
            if (buffer.length > kMaxLineBytes) {
                [self handlePeerDisconnect];
                return;
            }
            for (;;) {
                const uint8_t *bytes = (const uint8_t *)buffer.bytes;
                const uint8_t *newline = memchr(bytes, '\n', buffer.length);
                if (newline == NULL) {
                    break;
                }
                NSUInteger lineLen = (NSUInteger)(newline - bytes);
                NSData *lineData = [NSData dataWithBytes:bytes length:lineLen];
                [buffer replaceBytesInRange:NSMakeRange(0, lineLen + 1) withBytes:NULL length:0];
                [self handleCommandData:lineData];
                if (self->_handoffSent || self->_stoppedReading) {
                    return;
                }
            }
        }
    });
}

- (void)handlePeerDisconnect {
    if (_handoffSent) {
        return;
    }
    if (_authorizedInstall) {
        [self cancelAuthorizedInstall];
        return;
    }
    [self abortInertWithCode:0];
}

/// Window disconnected/cancelled while Sparkle was extracting, before handoff: showReadyToInstallAndRelaunch: refuses.
/// Sparkle does not call that method once the window has exited, and then the replacement goes on.
/// Decided on the main queue, as the handoff is, so that only one of the two happens. After a handoff, a window that
/// stays open makes the update be refused when the wait for its exit ends.
- (void)cancelAuthorizedInstall {
    _stoppedReading = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_handoffSent) {
            return;
        }
        self->_cancelledBeforeHandoff = YES;
        [self closeControlFD];
    });
}

- (void)handleCommandData:(NSData *)lineData {
    if (lineData.length == 0 || lineData.length > kMaxLineBytes) {
        [self handlePeerDisconnect];
        return;
    }
    NSError *err = nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:lineData options:0 error:&err];
    if (![parsed isKindOfClass:[NSDictionary class]]) {
        [self handlePeerDisconnect];
        return;
    }
    NSDictionary *cmd = (NSDictionary *)parsed;
    NSString *op = cmd[@"op"];
    if (![op isKindOfClass:[NSString class]]) {
        [self handlePeerDisconnect];
        return;
    }

    if ([op isEqualToString:@"discard"]) {
        if (!_handoffSent) {
            if (_authorizedInstall) {
                [self cancelAuthorizedInstall];
            } else {
                [self abortInertWithCode:0];
            }
        }
        return;
    }

    if ([op isEqualToString:@"search"]) {
        if (_mode != HelperModeIdle || cmd.count != 1) {
            [self abortInertWithCode:1];
            return;
        }
        _mode = HelperModeSearch;
        dispatch_async(dispatch_get_main_queue(), ^{
            NSError *startError = nil;
            if (![self->_updater startUpdater:&startError]) {
                [self finishWithError:startError];
                return;
            }
            [self->_updater checkForUpdateInformation];
        });
        return;
    }

    if ([op isEqualToString:@"download"]) {
        NSString *version = cmd[@"version"];
        if (_mode != HelperModeIdle || cmd.count != 2 || !isValidVersionString(version)) {
            [self abortInertWithCode:1];
            return;
        }
        // Clean stale downloads before starting a fresh download so the artifact lookup is unambiguous.
        sweepStaleDownloadsIfIdle();
        _mode = HelperModeDownload;
        _requestedVersion = [version copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            NSError *startError = nil;
            if (![self->_updater startUpdater:&startError]) {
                [self finishWithError:startError];
                return;
            }
            [self->_updater checkForUpdates];
        });
        return;
    }

    if ([op isEqualToString:@"verify"]) {
        if (cmd.count != 1 || !_waitingBeforeExtraction || _authorizedInstall) {
            [self emitEvent:@{@"event": @"error", @"code": @"badPackage"}];
            [self abortInertWithCode:1];
            return;
        }
        if (![self verifyDownloadedPackageEd25519]) {
            [self emitEvent:@{@"event": @"error", @"code": @"badPackage"}];
            [self abortInertWithCode:1];
            return;
        }
        _verified = YES;
        [self emitEvent:@{@"event": @"verified"}];
        return;
    }

    if ([op isEqualToString:@"install"]) {
        if (cmd.count != 1 || !_waitingBeforeExtraction || !_verified || _authorizedInstall) {
            [self emitEvent:@{@"event": @"error", @"code": @"installation"}];
            [self abortInertWithCode:1];
            return;
        }
        if (!supportsAtomicSwap(_appBundlePath)) {
            [self emitEvent:@{@"event": @"error", @"code": @"installation"}];
            [self abortInertWithCode:1];
            return;
        }
        int lockFD = acquireInstallerLock();
        if (lockFD < 0) {
            [self emitEvent:@{@"event": @"error", @"code": @"installation"}];
            [self abortInertWithCode:1];
            return;
        }
        _installerLockFD = lockFD;
        _authorizedInstall = YES;
        // Release `updater:willExtractUpdate:` so Sparkle 2.11.2 verifies EdDSA again before mounting
        // and extracts the DMG. Keep `controlFD` open and emit `handoff` ONLY once Sparkle reaches
        // `showReadyToInstallAndRelaunch:`.
        dispatch_semaphore_signal(_extractGate);
        return;
    }

    [self handlePeerDisconnect];
}

- (BOOL)isAcceptableItem:(SUAppcastItem *)item {
    if (item == nil) {
        return NO;
    }
    if (item.isInformationOnlyUpdate || item.isDeltaUpdate || !item.isMacOsUpdate) {
        return NO;
    }
    if (!item.arm64HardwareRequirementIsOK || !item.minimumOperatingSystemVersionIsOK) {
        return NO;
    }
    if (![item.installationType isEqualToString:@"application"]) {
        return NO;
    }
    if (item.signingValidationStatus != SPUAppcastSigningValidationStatusSucceeded) {
        return NO;
    }
    NSURL *downloadURL = item.fileURL;
    if (downloadURL == nil || ![downloadURL.scheme.lowercaseString isEqualToString:@"https"]) {
        return NO;
    }
    NSString *version = item.displayVersionString.length > 0 ? item.displayVersionString : item.versionString;
    if (!isValidVersionString(version)) {
        return NO;
    }
    return YES;
}

/// Performs real Ed25519 signature verification over the downloaded DMG bytes before the window shuts down.
- (BOOL)verifyDownloadedPackageEd25519 {
    SUAppcastItem *item = _downloadedItem;
    if (![self isAcceptableItem:item]) {
        return NO;
    }

    // Require enclosure dictionary and valid 64-byte base64 Ed25519 signature.
    NSDictionary *props = item.propertiesDictionary;
    NSDictionary *enclosure = [props[@"enclosure"] isKindOfClass:[NSDictionary class]] ? props[@"enclosure"] : nil;
    if (enclosure == nil) {
        return NO;
    }
    NSString *edSigText = enclosure[@"sparkle:edSignature"] ?: enclosure[@"edSignature"];
    if (![edSigText isKindOfClass:[NSString class]] || edSigText.length == 0) {
        return NO;
    }
    NSData *sigData = [[NSData alloc] initWithBase64EncodedString:edSigText options:0];
    if (sigData == nil || sigData.length != 64) {
        return NO;
    }

    // Require exact expected length matching the signed appcast enclosure.
    uint64_t expectedLength = item.contentLength;
    id rawLength = enclosure[@"length"];
    if ([rawLength isKindOfClass:[NSString class]]) {
        char *endPtr = NULL;
        unsigned long long parsedLen = strtoull(((NSString *)rawLength).UTF8String, &endPtr, 10);
        if (endPtr == NULL || *endPtr != '\0' || parsedLen == 0) {
            return NO;
        }
        if (expectedLength > 0 && expectedLength != (uint64_t)parsedLen) {
            return NO;
        }
        expectedLength = (uint64_t)parsedLen;
    } else if ([rawLength isKindOfClass:[NSNumber class]]) {
        uint64_t numLen = ((NSNumber *)rawLength).unsignedLongLongValue;
        if (numLen == 0 || (expectedLength > 0 && expectedLength != numLen)) {
            return NO;
        }
        expectedLength = numLen;
    }
    if (expectedLength == 0) {
        return NO;
    }
    if (_receivedBytes > 0 && _receivedBytes != expectedLength) {
        return NO;
    }

    // Re-read the host bundle Info.plist and confirm the pinned public key has not changed.
    NSBundle *reloaded = [NSBundle bundleWithPath:_appBundlePath];
    NSString *reloadedFeed = nil;
    NSData *reloadedKey = nil;
    if (reloaded == nil ||
        !validateHostBundleInfo(reloaded.infoDictionary, &reloadedFeed, &reloadedKey) ||
        ![reloadedKey isEqualToData:_pinnedPublicKey] ||
        ![reloadedFeed isEqualToString:_validatedFeedURL]) {
        return NO;
    }

    if (_downloadedFilePath.length == 0) {
        return NO;
    }

    int32_t valid = nexo_verify_ed25519_file(_downloadedFilePath.fileSystemRepresentation,
                                             (const uint8_t *)reloadedKey.bytes,
                                             (const uint8_t *)sigData.bytes,
                                             expectedLength);
    return valid == 1;
}

- (void)stopPidPollTimer {
    if (_pidPollTimer != nil) {
        dispatch_source_cancel(_pidPollTimer);
        _pidPollTimer = nil;
    }
}

#pragma mark - SPUUpdaterDelegate

- (nullable NSString *)feedURLStringForUpdater:(SPUUpdater *)__unused updater {
    // Always return the validated Info.plist feed URL so NSUserDefaults cannot override it.
    return _validatedFeedURL;
}

- (BOOL)updaterShouldPromptForPermissionToCheckForUpdates:(SPUUpdater *)__unused updater {
    return NO;
}

- (BOOL)updater:(SPUUpdater *)__unused updater shouldDownloadReleaseNotesForUpdate:(SUAppcastItem *)__unused item {
    return NO;
}

- (BOOL)updaterShouldRelaunchApplication:(SPUUpdater *)__unused updater {
    return _authorizedInstall && _handoffSent && !_cancelledBeforeHandoff;
}

- (BOOL)updater:(SPUUpdater *)__unused updater
willInstallUpdateOnQuit:(SUAppcastItem *)__unused item
immediateInstallationBlock:(void (^)(void))__unused immediateInstallHandler {
    return NO;
}

- (void)updater:(SPUUpdater *)__unused updater didFindValidUpdate:(SUAppcastItem *)item {
    if (_mode != HelperModeSearch) {
        return;
    }
    if (![self isAcceptableItem:item]) {
        [self emitEvent:@{@"event": @"error", @"code": @"badPackage"}];
        [self abortInertWithCode:1];
        return;
    }
    NSString *version = item.displayVersionString.length > 0 ? item.displayVersionString : item.versionString;
    NSString *notes = sanitizeNotes(item);
    [self emitEvent:@{
        @"event": @"found",
        @"version": version,
        @"notes": notes,
    }];
    [self abortInertWithCode:0];
}

- (void)updaterDidNotFindUpdate:(SPUUpdater *)__unused updater error:(NSError *)__unused error {
    if (_mode == HelperModeSearch) {
        [self emitEvent:@{@"event": @"noUpdate"}];
        [self abortInertWithCode:0];
    }
}

- (void)updater:(SPUUpdater *)__unused updater didDownloadUpdate:(SUAppcastItem *)item {
    _downloadedItem = item;
}

- (void)updater:(SPUUpdater *)__unused updater willExtractUpdate:(SUAppcastItem *)item {
    // Pause right before extraction (before Autoupdate starts or any DMG is mounted).
    // Locate the downloaded archive across Sparkle's 3-level PersistentDownloads tree so `verify` can
    // validate its Ed25519 signature over the actual bytes.
    _downloadedItem = item;
    NSString *filePath = nil;
    NSString *tokenDir = nil;
    if (locateDownloadedArchive(&filePath, &tokenDir)) {
        _downloadedFilePath = [filePath copy];
        _downloadedCleanupPath = [tokenDir copy];
    }
    _waitingBeforeExtraction = YES;
    NSString *version = item.displayVersionString.length > 0 ? item.displayVersionString : item.versionString;
    [self emitEvent:@{
        @"event": @"downloaded",
        @"version": version ?: @"",
    }];
    dispatch_semaphore_wait(_extractGate, DISPATCH_TIME_FOREVER);
    if (!_authorizedInstall || _cancelledBeforeHandoff) {
        [self abortInertWithCode:0];
    }
}

- (void)updater:(SPUUpdater *)__unused updater
didFinishUpdateCycleForUpdateCheck:(SPUUpdateCheck)__unused updateCheck
          error:(nullable NSError *)error {
    [self stopPidPollTimer];
    _pendingInstallReply = nil;
    if (error == nil) {
        if (_mode == HelperModeSearch) {
            [self emitEvent:@{@"event": @"noUpdate"}];
        }
        [self closeControlFD];
        [self releaseLock];
        exit(0);
    }
    [self finishWithError:error];
}

#pragma mark - SPUUserDriver

- (void)showUpdatePermissionRequest:(SPUUpdatePermissionRequest *)__unused request
                              reply:(void (^)(SUUpdatePermissionResponse *))reply {
    reply([[SUUpdatePermissionResponse alloc] initWithAutomaticUpdateChecks:NO sendSystemProfile:NO]);
}

- (void)showUserInitiatedUpdateCheckWithCancellation:(void (^)(void))__unused cancellation {
}

- (void)showUpdateFoundWithAppcastItem:(SUAppcastItem *)appcastItem
                                 state:(SPUUserUpdateState *)state
                                 reply:(void (^)(SPUUserUpdateChoice))reply {
    // Reject any resumed/already-downloaded stage so nothing can bypass download -> verify -> install.
    if (_mode != HelperModeDownload ||
        state.stage != SPUUserUpdateStageNotDownloaded ||
        ![self isAcceptableItem:appcastItem]) {
        reply(SPUUserUpdateChoiceDismiss);
        [self emitEvent:@{@"event": @"error", @"code": @"badPackage"}];
        [self abortInertWithCode:1];
        return;
    }
    NSString *version = appcastItem.displayVersionString.length > 0 ? appcastItem.displayVersionString : appcastItem.versionString;
    if (![version isEqualToString:_requestedVersion] && ![appcastItem.versionString isEqualToString:_requestedVersion]) {
        reply(SPUUserUpdateChoiceDismiss);
        [self emitEvent:@{@"event": @"error", @"code": @"badPackage"}];
        [self abortInertWithCode:1];
        return;
    }
    reply(SPUUserUpdateChoiceInstall);
}

- (void)showUpdateReleaseNotesWithDownloadData:(SPUDownloadData *)__unused downloadData {
}

- (void)showUpdateReleaseNotesFailedToDownloadWithError:(NSError *)__unused error {
}

- (void)showUpdateNotFoundWithError:(NSError *)__unused error acknowledgement:(void (^)(void))acknowledgement {
    acknowledgement();
    if (_mode == HelperModeSearch) {
        [self emitEvent:@{@"event": @"noUpdate"}];
        [self abortInertWithCode:0];
        return;
    }
    [self emitEvent:@{@"event": @"error", @"code": @"interrupted"}];
    [self abortInertWithCode:1];
}

- (void)showUpdaterError:(NSError *)__unused error acknowledgement:(void (^)(void))acknowledgement {
    acknowledgement();
}

- (void)showDownloadInitiatedWithCancellation:(void (^)(void))__unused cancellation {
    _expectedBytes = 0;
    _receivedBytes = 0;
    _lastReportedBytes = 0;
}

- (void)showDownloadDidReceiveExpectedContentLength:(uint64_t)expectedContentLength {
    _expectedBytes = expectedContentLength;
    if (_expectedBytes > 0) {
        [self emitEvent:@{
            @"event": @"progress",
            @"received": @(_receivedBytes),
            @"total": @(_expectedBytes),
        }];
    }
}

- (void)showDownloadDidReceiveDataOfLength:(uint64_t)length {
    _receivedBytes += length;
    if (_expectedBytes > 0 && _receivedBytes > _expectedBytes) {
        _expectedBytes = _receivedBytes;
    }
    BOOL reachedEnd = (_expectedBytes > 0 && _receivedBytes >= _expectedBytes);
    // Report progress even when Content-Length is absent (_expectedBytes == 0) so large downloads never time out.
    if (_lastReportedBytes == 0 || (_receivedBytes - _lastReportedBytes) >= (128 * 1024) || reachedEnd) {
        _lastReportedBytes = _receivedBytes;
        [self emitEvent:@{
            @"event": @"progress",
            @"received": @(_receivedBytes),
            @"total": @(_expectedBytes),
        }];
    }
}

- (void)showDownloadDidStartExtractingUpdate {
}

- (void)showExtractionReceivedProgress:(double)__unused progress {
}

- (void)showReadyToInstallAndRelaunch:(void (^)(SPUUserUpdateChoice))reply {
    if (!_authorizedInstall || _cancelledBeforeHandoff || !supportsAtomicSwap(_appBundlePath)) {
        if (!_handoffSent && !_cancelledBeforeHandoff) {
            [self emitEvent:@{@"event": @"error", @"code": @"installation"}];
            [self closeControlFD];
        }
        reply(SPUUserUpdateChoiceSkip);
        return;
    }

    // Sparkle finished pre-extraction EdDSA validation, mounting, and staging.
    // Now emit `handoff` so the window exits cleanly while we watch for its termination.
    _pendingInstallReply = [reply copy];
    _handoffSent = YES;
    [self emitEvent:@{@"event": @"handoff"}];
    [self closeControlFD];
    _waitStartTime = [[NSDate date] timeIntervalSince1970];

    __weak typeof(self) weakSelf = self;
    _pidPollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(_pidPollTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(50 * NSEC_PER_MSEC)),
                              (uint64_t)(50 * NSEC_PER_MSEC),
                              (uint64_t)(10 * NSEC_PER_MSEC));
    dispatch_source_set_event_handler(_pidPollTimer, ^{
        __strong typeof(self) strongSelf = weakSelf;
        if (strongSelf == nil || strongSelf->_enteredInstalling || strongSelf->_pendingInstallReply == nil) {
            [strongSelf stopPidPollTimer];
            return;
        }
        BOOL originalExited = (kill(strongSelf->_windowPid, 0) != 0 && errno == ESRCH);
        if (originalExited) {
            void (^savedReply)(SPUUserUpdateChoice) = strongSelf->_pendingInstallReply;
            strongSelf->_pendingInstallReply = nil;
            [strongSelf stopPidPollTimer];

            // Ask for a cancellation if Nexo opened again or swap support disappeared. It is not a guarantee: Autoupdate
            // also sees the window exit and starts to replace the app without waiting for this answer, so a Nexo opened
            // meanwhile may be of the old version.
            if (anotherWindowInstanceIsRunning(strongSelf->_windowExecPath, strongSelf->_windowPid) ||
                !supportsAtomicSwap(strongSelf->_appBundlePath)) {
                savedReply(SPUUserUpdateChoiceSkip);
                return;
            }
            savedReply(SPUUserUpdateChoiceInstall);
            return;
        }

        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if ((now - strongSelf->_waitStartTime) >= kWindowExitWaitSeconds) {
            void (^savedReply)(SPUUserUpdateChoice) = strongSelf->_pendingInstallReply;
            strongSelf->_pendingInstallReply = nil;
            [strongSelf stopPidPollTimer];
            savedReply(SPUUserUpdateChoiceSkip);
        }
    });
    dispatch_resume(_pidPollTimer);
}

- (void)showInstallingUpdateWithApplicationTerminated:(BOOL)__unused applicationTerminated
                          retryTerminatingApplication:(void (^)(void))__unused retryTerminatingApplication {
    // Sparkle may transition directly into installation once the host app terminates, even before
    // `_pidPollTimer` fires our reply; record installation entry and tear down the poll timer.
    _enteredInstalling = YES;
    [self stopPidPollTimer];
    _pendingInstallReply = nil;
}

- (void)showUpdateInstalledAndRelaunched:(BOOL)relaunched
                         acknowledgement:(void (^)(void))acknowledgement {
    _enteredInstalling = YES;
    [self stopPidPollTimer];
    _pendingInstallReply = nil;
    // If Sparkle finished replacing the bundle without relaunching Nexo, relaunch it explicitly
    // unless a new Nexo instance is already running. (If installation failed or was skipped after
    // the window exited, the user reopens Nexo manually and sees the failure notice from UpdateHistory.)
    if (!relaunched &&
        _authorizedInstall &&
        _handoffSent &&
        !_cancelledBeforeHandoff &&
        !anotherWindowInstanceIsRunning(_windowExecPath, _windowPid)) {
        relaunchAppBundle(_appBundlePath);
    }
    acknowledgement();
}

- (void)dismissUpdateInstallation {
    [self stopPidPollTimer];
}

#pragma mark - Error classification

- (NSString *)failureCodeForError:(nullable NSError *)error {
    if (error == nil) {
        return @"installation";
    }
    if (errorChainContainsCode(error, SUSparkleErrorDomain, SUSignatureError) ||
        errorChainContainsCode(error, SUSparkleErrorDomain, SUValidationError) ||
        errorChainContainsCode(error, SUSparkleErrorDomain, SUInsufficientSigningError) ||
        errorChainContainsCode(error, SUSparkleErrorDomain, SUDowngradeError) ||
        errorChainContainsCode(error, SUSparkleErrorDomain, SUNotValidUpdateError) ||
        errorChainContainsCode(error, SUSparkleErrorDomain, SUAppcastParseError) ||
        errorChainContainsCode(error, SUSparkleErrorDomain, SUAppcastError)) {
        return @"badPackage";
    }
    if (errorChainContainsCode(error, SUSparkleErrorDomain, SUInstallationWriteNoPermissionError) ||
        errorChainContainsCode(error, SUSparkleErrorDomain, SUAuthenticationFailure) ||
        errorChainContainsCode(error, SUSparkleErrorDomain, SURunningFromDiskImageError) ||
        errorChainContainsCode(error, SUSparkleErrorDomain, SURunningTranslocated)) {
        return @"noAccess";
    }
    if (errorChainContainsCode(error, NSPOSIXErrorDomain, ENOSPC) ||
        errorChainContainsCode(error, NSCocoaErrorDomain, NSFileWriteOutOfSpaceError)) {
        return @"noSpace";
    }
    if (errorChainContainsCode(error, SUSparkleErrorDomain, SUDownloadError) ||
        errorChainContainsDomain(error, NSURLErrorDomain)) {
        return @"interrupted";
    }
    return @"installation";
}

- (void)finishWithError:(nullable NSError *)error __attribute__((noreturn)) {
    if (error != nil && [error.domain isEqualToString:SUSparkleErrorDomain] && error.code == SUNoUpdateError) {
        if (_mode == HelperModeSearch) {
            [self emitEvent:@{@"event": @"noUpdate"}];
            [self abortInertWithCode:0];
        }
    }
    if (!_handoffSent) {
        [self emitEvent:@{@"event": @"error", @"code": [self failureCodeForError:error]}];
        [self cleanupDownloadedArtifact];
    }
    [self closeControlFD];
    [self releaseLock];
    exit(1);
}

@end

int main(int argc, char **argv) {
    (void)argv;
    if (dropStandardSockets() != 0) {
        return EX_OSERR;
    }
    if (argc > 1) {
        return EX_USAGE;
    }
    signal(SIGPIPE, SIG_IGN);

    struct stat controlStat;
    if (fstat(kControlFD, &controlStat) != 0 || !S_ISSOCK(controlStat.st_mode)) {
        return EX_NOPERM;
    }
    if (fcntl(kControlFD, F_SETFD, FD_CLOEXEC) != 0) {
        return EX_OSERR;
    }

    @autoreleasepool {
        NSString *appBundlePath = nil;
        NSString *windowExecPath = nil;
        if (!resolveBundlePaths(&appBundlePath, &windowExecPath)) {
            close(kControlFD);
            return EX_CONFIG;
        }

        pid_t windowPid = 0;
        if (!authenticateWindowPeer(kControlFD, windowExecPath, &windowPid)) {
            close(kControlFD);
            return EX_NOPERM;
        }

        // Sweep stale cache leftovers on launch whenever no earlier installer is still running.
        sweepStaleDownloadsIfIdle();

        NexoUpdaterController *controller =
            [[NexoUpdaterController alloc] initWithAppBundlePath:appBundlePath
                                                  windowExecPath:windowExecPath
                                                       windowPid:windowPid
                                                       controlFD:kControlFD];
        if (controller == nil) {
            close(kControlFD);
            return EX_CONFIG;
        }

        [controller startListening];
        [[NSRunLoop currentRunLoop] run];
    }
    return 0;
}
