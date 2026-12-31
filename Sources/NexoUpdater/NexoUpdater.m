// Dedicated Sparkle 2.11.2 update helper for Nexo (production channel only).
//
// Security invariants:
// - The only binary in Nexo.app with com.apple.security.cs.disable-library-validation.
// - Rejects any command-line argument (exit 64) and ignores environment URL/path/key inputs.
// - Derives the host Nexo.app bundle strictly from its own resolved executable path.
// - Authenticates the peer on descriptor 3 against the exact CDHash of <Nexo.app>/Contents/MacOS/Nexo,
//   FD_CLOEXEC ownership (peer opened its own socket), non-debugged/non-traced status, and a 32-byte
//   mutual challenge-response handshake before touching Sparkle.
// - Keeps downloaded updates inert by blocking inside `updater:willExtractUpdate:` (before Autoupdate
//   is launched or any DMG is mounted) until an explicit `install` command arrives after `verify`.
// - Any `discard` or EOF on descriptor 3 (ordinary quit, crash, system exit) exits immediately without
//   ever releasing extraction or launching Autoupdate.
// - Enforces atomic replacement (NSURLVolumeSupportsSwapRenamingKey + VOL_CAP_INT_RENAME_SWAP),
//   a single installer lock (flock), and refuses to replace if Nexo opens again before swap.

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
#include <sysexits.h>
#include <time.h>
#include <unistd.h>

static const int kControlFD = 3;
static const uint8_t kHandshakeCall = 0xFF;
static const size_t kChallengeLength = 32;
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
        // Fail closed: do not replace if process list cannot be inspected.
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

static BOOL isValidPublicEDKey(id _Nullable value) {
    if (![value isKindOfClass:[NSString class]]) {
        return NO;
    }
    NSString *key = (NSString *)value;
    if (key.length != 44) {
        return NO;
    }
    NSData *decoded = [[NSData alloc] initWithBase64EncodedString:key options:0];
    return decoded != nil && decoded.length == 32;
}

static BOOL isValidFeedURL(id _Nullable value) {
    if (![value isKindOfClass:[NSString class]]) {
        return NO;
    }
    NSString *raw = (NSString *)value;
    if (raw.length == 0 || raw.length > 2048) {
        return NO;
    }
    NSURLComponents *parts = [NSURLComponents componentsWithString:raw];
    if (parts == nil || parts.user != nil || parts.password != nil) {
        return NO;
    }
    return [parts.scheme.lowercaseString isEqualToString:@"https"] && parts.host.length > 0;
}

static BOOL validateHostBundleInfo(NSDictionary * _Nullable info) {
    if (![info isKindOfClass:[NSDictionary class]]) {
        return NO;
    }
    if (![info[@"NexoChannel"] isEqual:@"production"]) {
        return NO;
    }
    if (![info[@"CFBundleIdentifier"] isEqual:@"local.nexo.desktop"]) {
        return NO;
    }
    if (!isValidPublicEDKey(info[@"SUPublicEDKey"]) || !isValidFeedURL(info[@"SUFeedURL"])) {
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
    // Wait briefly for any previous installer to finish, keeping strictly one installer at a time.
    for (int attempt = 0; attempt < 30; attempt++) {
        if (flock(fd, LOCK_EX | LOCK_NB) == 0) {
            return fd;
        }
        if (errno != EWOULDBLOCK) {
            close(fd);
            return -1;
        }
        usleep(100000);
    }
    close(fd);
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

static NSString *sanitizeNotes(SUAppcastItem *item) {
    if (item.itemDescriptionFormat != nil && ![item.itemDescriptionFormat isEqualToString:@"plain-text"]) {
        return @"";
    }
    NSString *raw = item.itemDescription;
    if (![raw isKindOfClass:[NSString class]] || raw.length == 0) {
        return @"";
    }
    if (raw.length > 4096) {
        raw = [raw substringToIndex:4096];
    }
    return raw;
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
    uint64_t _expectedBytes;
    uint64_t _receivedBytes;
    uint64_t _lastReportedBytes;

    _Atomic BOOL _waitingBeforeExtraction;
    _Atomic BOOL _verified;
    _Atomic BOOL _authorizedInstall;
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
        if (targetBundle == nil || !validateHostBundleInfo(targetBundle.infoDictionary)) {
            return nil;
        }
        _appBundlePath = [appBundlePath copy];
        _windowExecPath = [windowExecPath copy];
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

- (void)closeControlFD {
    dispatch_sync(_writeQueue, ^{
        if (self->_controlFD >= 0) {
            close(self->_controlFD);
            self->_controlFD = -1;
        }
    });
}

- (void)emitEvent:(NSDictionary<NSString *, id> *)payload {
    NSError *err = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:payload options:0 error:&err];
    if (json == nil || json.length + 1 > kMaxLineBytes) {
        return;
    }
    NSMutableData *line = [NSMutableData dataWithData:json];
    [line appendBytes:"\n" length:1];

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
                break;
            }
            bytes += written;
            remaining -= (size_t)written;
        }
    });
}

- (void)abortInertWithCode:(int)exitCode {
    [self closeControlFD];
    [self releaseLock];
    _exit(exitCode);
}

- (void)startListening {
    const int fd = _controlFD;
    dispatch_async(_ioQueue, ^{
        NSMutableData *buffer = [NSMutableData data];
        uint8_t chunk[2048];
        for (;;) {
            if (fd < 0 || self->_authorizedInstall) {
                return;
            }
            ssize_t n = recv(fd, chunk, sizeof(chunk), 0);
            if (n < 0) {
                if (errno == EINTR) {
                    continue;
                }
                if (!self->_authorizedInstall) {
                    [self abortInertWithCode:0];
                }
                return;
            }
            if (n == 0) {
                // Window closed the socket (ordinary quit, cancel, crash, or system exit).
                // Before explicit install authorization, exit immediately leaving the package inert.
                if (!self->_authorizedInstall) {
                    [self abortInertWithCode:0];
                }
                return;
            }
            [buffer appendBytes:chunk length:(NSUInteger)n];
            if (buffer.length > kMaxLineBytes) {
                if (!self->_authorizedInstall) {
                    [self abortInertWithCode:1];
                }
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
                if (self->_authorizedInstall) {
                    return;
                }
            }
        }
    });
}

- (void)handleCommandData:(NSData *)lineData {
    if (lineData.length == 0 || lineData.length > kMaxLineBytes) {
        [self abortInertWithCode:1];
        return;
    }
    NSError *err = nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:lineData options:0 error:&err];
    if (![parsed isKindOfClass:[NSDictionary class]]) {
        [self abortInertWithCode:1];
        return;
    }
    NSDictionary *cmd = (NSDictionary *)parsed;
    NSString *op = cmd[@"op"];
    if (![op isKindOfClass:[NSString class]]) {
        [self abortInertWithCode:1];
        return;
    }

    if ([op isEqualToString:@"discard"]) {
        if (!_authorizedInstall) {
            [self abortInertWithCode:0];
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
        if (![self verifyDownloadedMetadata]) {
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
        [self emitEvent:@{@"event": @"handoff"}];
        [self closeControlFD];
        // Release `updater:willExtractUpdate:` so Sparkle 2.11.2 verifies EdDSA before mounting the DMG,
        // extracts the bundle, and invokes `showReadyToInstallAndRelaunch:`.
        dispatch_semaphore_signal(_extractGate);
        return;
    }

    // Any unknown operation is rejected immediately.
    [self abortInertWithCode:1];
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

- (BOOL)verifyDownloadedMetadata {
    SUAppcastItem *item = _downloadedItem;
    if (![self isAcceptableItem:item]) {
        return NO;
    }
    if (_expectedBytes > 0 && _receivedBytes != _expectedBytes) {
        return NO;
    }
    NSDictionary *props = item.propertiesDictionary;
    NSDictionary *enclosure = [props[@"enclosure"] isKindOfClass:[NSDictionary class]] ? props[@"enclosure"] : nil;
    if (enclosure != nil) {
        NSString *edSig = enclosure[@"sparkle:edSignature"] ?: enclosure[@"edSignature"];
        if (edSig != nil) {
            if (![edSig isKindOfClass:[NSString class]]) {
                return NO;
            }
            NSData *sigData = [[NSData alloc] initWithBase64EncodedString:edSig options:0];
            if (sigData == nil || sigData.length != 64) {
                return NO;
            }
        }
    }
    NSBundle *reloaded = [NSBundle bundleWithPath:_appBundlePath];
    return reloaded != nil && validateHostBundleInfo(reloaded.infoDictionary);
}

- (void)stopPidPollTimer {
    if (_pidPollTimer != nil) {
        dispatch_source_cancel(_pidPollTimer);
        _pidPollTimer = nil;
    }
}

#pragma mark - SPUUpdaterDelegate

- (BOOL)updaterShouldPromptForPermissionToCheckForUpdates:(SPUUpdater *)__unused updater {
    return NO;
}

- (BOOL)updater:(SPUUpdater *)__unused updater shouldDownloadReleaseNotesForUpdate:(SUAppcastItem *)__unused item {
    return NO;
}

- (BOOL)updaterShouldRelaunchApplication:(SPUUpdater *)__unused updater {
    return _authorizedInstall;
}

- (BOOL)updater:(SPUUpdater *)__unused updater
willInstallUpdateOnQuit:(SUAppcastItem *)__unused item
immediateInstallationBlock:(void (^)(void))__unused immediateInstallHandler {
    // Ordinary quit must never install.
    return NO;
}

- (void)updater:(SPUUpdater *)__unused updater didFindValidUpdate:(SUAppcastItem *)item {
    if (_mode != HelperModeSearch) {
        return;
    }
    if (![self isAcceptableItem:item]) {
        [self emitEvent:@{@"event": @"error", @"code": @"badPackage"}];
        [self abortInertWithCode:1];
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
        [self emitEvent:@{@"event": @"none"}];
        [self abortInertWithCode:0];
    }
}

- (void)updater:(SPUUpdater *)__unused updater didDownloadUpdate:(SUAppcastItem *)item {
    _downloadedItem = item;
}

- (void)updater:(SPUUpdater *)__unused updater willExtractUpdate:(SUAppcastItem *)item {
    // Pause right before extraction (before Autoupdate starts or any DMG is mounted).
    // The package stays inert until the window explicitly sends `verify` followed by `install`.
    _downloadedItem = item;
    _waitingBeforeExtraction = YES;
    NSString *version = item.displayVersionString.length > 0 ? item.displayVersionString : item.versionString;
    [self emitEvent:@{
        @"event": @"downloaded",
        @"version": version ?: @"",
    }];
    dispatch_semaphore_wait(_extractGate, DISPATCH_TIME_FOREVER);
    if (!_authorizedInstall) {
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
            [self emitEvent:@{@"event": @"none"}];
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
                                 state:(SPUUserUpdateState *)__unused state
                                 reply:(void (^)(SPUUserUpdateChoice))reply {
    if (_mode != HelperModeDownload || ![self isAcceptableItem:appcastItem]) {
        reply(SPUUserUpdateChoiceDismiss);
        [self emitEvent:@{@"event": @"error", @"code": @"badPackage"}];
        [self abortInertWithCode:1];
    }
    NSString *version = appcastItem.displayVersionString.length > 0 ? appcastItem.displayVersionString : appcastItem.versionString;
    if (![version isEqualToString:_requestedVersion] && ![appcastItem.versionString isEqualToString:_requestedVersion]) {
        reply(SPUUserUpdateChoiceDismiss);
        [self emitEvent:@{@"event": @"error", @"code": @"badPackage"}];
        [self abortInertWithCode:1];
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
        [self emitEvent:@{@"event": @"none"}];
        [self abortInertWithCode:0];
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
    if (_expectedBytes > 0 &&
        (_lastReportedBytes == 0 || (_receivedBytes - _lastReportedBytes) >= (128 * 1024) || reachedEnd)) {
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
    if (!_authorizedInstall) {
        reply(SPUUserUpdateChoiceSkip);
        return;
    }
    _pendingInstallReply = [reply copy];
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

            // Replace only while Nexo is closed; give up if Nexo opened again or swap support disappeared.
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
    _enteredInstalling = YES;
    [self stopPidPollTimer];
    _pendingInstallReply = nil;
}

- (void)showUpdateInstalledAndRelaunched:(BOOL)__unused relaunched
                         acknowledgement:(void (^)(void))acknowledgement {
    _enteredInstalling = YES;
    [self stopPidPollTimer];
    _pendingInstallReply = nil;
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
            [self emitEvent:@{@"event": @"none"}];
            [self abortInertWithCode:0];
        }
    }
    if (!_authorizedInstall) {
        [self emitEvent:@{@"event": @"error", @"code": [self failureCodeForError:error]}];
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
    // Reject every command-line option or positional argument.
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
