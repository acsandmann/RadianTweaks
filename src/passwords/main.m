// apple-passwords relays stdio to macOS's PasswordManagerBrowserExtensionHelper through an
// installed signed Chromium browser that carries Apple's web-browser public-key credential
// entitlement, while Radian awaits its own entitlement approval.
//
// Modes:
//   apple-passwords              Launch Apple's helper and pass stdin/stdout directly to it.
//   apple-passwords --check      Print JSON describing the detected broker browser and exit.
//   (internal) --type=...        Chromium subprocess handoff mode when RT_PASSWORDS_HANDOFF is set.

#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <errno.h>
#import <fcntl.h>
#import <libproc.h>
#import <mach-o/dyld.h>
#import <poll.h>
#import <signal.h>
#import <spawn.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <sys/un.h>
#import <sys/wait.h>

extern char **environ;

static NSString *const kHandoffEnv = @"RT_PASSWORDS_HANDOFF";
static NSString *const kBrowserEntitlement = @"com.apple.developer.web-browser.public-key-credential";
static NSString *const kAppleHostManifest = @"/Library/Google/Chrome/NativeMessagingHosts/com.apple.passwordmanager.json";
static NSString *const kFallbackAppleHelper = @"/System/Cryptexes/App/System/Library/CoreServices/PasswordManagerBrowserExtensionHelper.app/Contents/MacOS/PasswordManagerBrowserExtensionHelper";
static NSString *const kAppleExtensionOrigin = @"chrome-extension://pejdijmoenmkgeppbflobdenhhabjlaj/";
static const uint32_t kMaxHandoffBytes = 1 << 20;
static const NSTimeInterval kStartupTimeout = 20.0;

static volatile sig_atomic_t gStop = 0;
static void OnSignal(int sig) { (void)sig; gStop = 1; }

static void LogError(NSString *message) {
    NSData *line = [[message stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    if (line) (void)write(STDERR_FILENO, line.bytes, line.length);
}

static NSString *SelfExecutablePath(void) {
    uint32_t size = 0;
    _NSGetExecutablePath(NULL, &size);
    if (size == 0) return nil;
    char *buf = calloc(size + 1, 1);
    if (!buf) return nil;
    NSString *path = nil;
    if (_NSGetExecutablePath(buf, &size) == 0) {
        char resolved[PATH_MAX];
        if (realpath(buf, resolved)) path = [NSString stringWithUTF8String:resolved];
        else path = [NSString stringWithUTF8String:buf];
    }
    free(buf);
    return path;
}

static NSString *AppleHelperPath(void) {
    NSData *data = [NSData dataWithContentsOfFile:kAppleHostManifest];
    id manifest = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    NSString *path = [manifest isKindOfClass:NSDictionary.class] ? manifest[@"path"] : nil;
    if ([path isKindOfClass:NSString.class] && path.isAbsolutePath) {
        NSString *resolved = path.stringByResolvingSymlinksInPath;
        if ([resolved hasPrefix:@"/System/"] && [NSFileManager.defaultManager isExecutableFileAtPath:resolved]) {
            return resolved;
        }
    }
    if ([NSFileManager.defaultManager isExecutableFileAtPath:kFallbackAppleHelper]) {
        return kFallbackAppleHelper;
    }
    return nil;
}

static BOOL HasChromiumHelper(NSURL *appURL, NSString *bundleIdentifier) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *frameworksPath = [[appURL URLByAppendingPathComponent:@"Contents/Frameworks"] path];
    NSArray<NSString *> *frameworks = [fm contentsOfDirectoryAtPath:frameworksPath error:nil];
    NSString *helperPrefix = [[bundleIdentifier stringByAppendingString:@"."] lowercaseString];
    for (NSString *fw in frameworks) {
        if (![fw hasSuffix:@".framework"]) continue;
        NSURL *versions = [[NSURL fileURLWithPath:frameworksPath] URLByAppendingPathComponent:[fw stringByAppendingPathComponent:@"Versions"]];
        NSMutableArray<NSURL *> *helperDirs = [NSMutableArray array];
        NSURL *current = [[versions URLByAppendingPathComponent:@"Current"] URLByAppendingPathComponent:@"Helpers"];
        if ([fm fileExistsAtPath:current.path]) {
            [helperDirs addObject:current];
        } else {
            for (NSString *ver in [fm contentsOfDirectoryAtPath:versions.path error:nil]) {
                if ([ver isEqual:@"Current"]) continue;
                NSURL *helpers = [[versions URLByAppendingPathComponent:ver] URLByAppendingPathComponent:@"Helpers"];
                if ([fm fileExistsAtPath:helpers.path]) [helperDirs addObject:helpers];
            }
        }
        for (NSURL *helpers in helperDirs) {
            for (NSString *name in [fm contentsOfDirectoryAtPath:helpers.path error:nil]) {
                if (![name hasSuffix:@".app"] || [name rangeOfString:@"helper" options:NSCaseInsensitiveSearch].location == NSNotFound) continue;
                NSURL *helperURL = [helpers URLByAppendingPathComponent:name];
                NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:[helperURL URLByAppendingPathComponent:@"Contents/Info.plist"]];
                NSString *hid = info[@"CFBundleIdentifier"];
                NSString *hexec = info[@"CFBundleExecutable"];
                if (![hid isKindOfClass:NSString.class] || ![hexec isKindOfClass:NSString.class] || !hexec.length) continue;
                NSString *execPath = [[helperURL URLByAppendingPathComponent:[@"Contents/MacOS" stringByAppendingPathComponent:hexec]] path];
                if ([hid.lowercaseString hasPrefix:helperPrefix] && [fm isExecutableFileAtPath:execPath]) return YES;
            }
        }
    }
    return NO;
}

static NSDictionary *CodeSigningInfo(NSString *path) {
    SecStaticCodeRef code = NULL;
    CFURLRef url = (__bridge CFURLRef)[NSURL fileURLWithPath:path];
    if (SecStaticCodeCreateWithPath(url, kSecCSDefaultFlags, &code) != errSecSuccess || !code) return nil;
    // Basic signature + entitlements check (skip deep resource seal to keep launch instant).
    CFDictionaryRef info = NULL;
    OSStatus ok = SecCodeCopySigningInformation(code, kSecCSSigningInformation, &info);
    if (ok == errSecSuccess && info) {
        // Verify binary signature itself is valid.
        if (SecStaticCodeCheckValidity(code, kSecCSDoNotValidateResources, NULL) != errSecSuccess) {
            CFRelease(info);
            info = NULL;
        }
    }
    CFRelease(code);
    if (!info) return nil;
    NSDictionary *dict = CFBridgingRelease(info);
    return [dict isKindOfClass:NSDictionary.class] ? dict : nil;
}

static NSDictionary *BrowserCandidateAtURL(NSURL *appURL) {
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:[appURL URLByAppendingPathComponent:@"Contents/Info.plist"]];
    NSString *bundleID = info[@"CFBundleIdentifier"];
    NSString *execName = info[@"CFBundleExecutable"];
    if (![info[@"CFBundlePackageType"] isEqual:@"APPL"] || ![bundleID isKindOfClass:NSString.class] || !bundleID.length || ![execName isKindOfClass:NSString.class] || !execName.length) {
        return nil;
    }
    if (!HasChromiumHelper(appURL, bundleID)) return nil;

    NSString *appPath = appURL.URLByResolvingSymlinksInPath.path.stringByStandardizingPath;
    NSDictionary *sig = CodeSigningInfo(appPath);
    NSString *signedID = sig[(__bridge NSString *)kSecCodeInfoIdentifier];
    NSDictionary *entitlements = sig[(__bridge NSString *)kSecCodeInfoEntitlementsDict];
    id ent = entitlements[kBrowserEntitlement];
    if (!sig || ![signedID isEqual:bundleID] || ![ent respondsToSelector:@selector(boolValue)] || ![ent boolValue]) {
        return nil;
    }

    NSString *execPath = [[appURL URLByAppendingPathComponent:[@"Contents/MacOS" stringByAppendingPathComponent:execName]] path];
    if (![NSFileManager.defaultManager isExecutableFileAtPath:execPath]) return nil;
    NSString *name = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"] ?: appURL.lastPathComponent.stringByDeletingPathExtension;
    return @{
        @"name" : name,
        @"bundlePath" : appPath,
        @"bundleIdentifier" : bundleID,
        @"executablePath" : execPath.stringByStandardizingPath,
    };
}

static NSInteger BrowserPriority(NSString *bundleID) {
    NSArray<NSString *> *preferred = @[
        @"com.google.Chrome",
        @"com.brave.Browser",
        @"company.thebrowser.Browser",
        @"com.microsoft.edgemac",
        @"com.vivaldi.Vivaldi",
        @"net.imput.helium",
    ];
    NSUInteger idx = [preferred indexOfObject:bundleID];
    return idx == NSNotFound ? 100 : (NSInteger)idx;
}

static NSDictionary *SelectBrokerBrowser(NSString *preferredPath) {
    if (preferredPath.length) {
        NSDictionary *chosen = BrowserCandidateAtURL([NSURL fileURLWithPath:preferredPath]);
        if (chosen) return chosen;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSURL *> *roots = @[
        [NSURL fileURLWithPath:@"/Applications"],
        [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Applications"]],
        [NSURL fileURLWithPath:@"/System/Applications"],
    ];
    NSMutableArray<NSDictionary *> *candidates = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSURL *root in roots) {
        NSArray<NSURL *> *items = [fm contentsOfDirectoryAtURL:root includingPropertiesForKeys:nil options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
        for (NSURL *url in items) {
            if (![url.pathExtension.lowercaseString isEqual:@"app"]) continue;
            NSString *resolved = url.URLByResolvingSymlinksInPath.path.stringByStandardizingPath;
            if (!resolved.length || [seen containsObject:resolved]) continue;
            [seen addObject:resolved];
            NSDictionary *candidate = BrowserCandidateAtURL(url);
            if (candidate) [candidates addObject:candidate];
        }
    }
    [candidates sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSInteger pa = BrowserPriority(a[@"bundleIdentifier"]);
        NSInteger pb = BrowserPriority(b[@"bundleIdentifier"]);
        if (pa != pb) return pa < pb ? NSOrderedAscending : NSOrderedDescending;
        return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
    }];
    return candidates.firstObject;
}

static pid_t ParentPID(pid_t pid) {
    struct proc_bsdinfo info;
    int bytes = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof info);
    return bytes == sizeof info ? (pid_t)info.pbi_ppid : 0;
}

static NSString *ProcessPath(pid_t pid) {
    char path[PROC_PIDPATHINFO_MAXSIZE] = { 0 };
    if (proc_pidpath(pid, path, sizeof path) <= 0) return nil;
    return [NSString stringWithUTF8String:path];
}

static BOOL ReadExact(int fd, void *buffer, size_t size) {
    size_t received = 0;
    while (received < size) {
        ssize_t n = read(fd, (char *)buffer + received, size - received);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NO;
        received += (size_t)n;
    }
    return YES;
}

static int ListenAt(NSString *path) {
    struct sockaddr_un address = { 0 };
    if (strlcpy(address.sun_path, path.fileSystemRepresentation, sizeof address.sun_path) >= sizeof address.sun_path) return -1;
    address.sun_len = sizeof address;
    address.sun_family = AF_UNIX;
    unlink(address.sun_path);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    if (bind(fd, (struct sockaddr *)&address, sizeof address) != 0 || chmod(path.fileSystemRepresentation, 0600) != 0 || listen(fd, 4) != 0) {
        close(fd);
        unlink(address.sun_path);
        return -1;
    }
    return fd;
}

static int ConnectSocket(NSString *path) {
    struct sockaddr_un address = { 0 };
    if (strlcpy(address.sun_path, path.fileSystemRepresentation, sizeof address.sun_path) >= sizeof address.sun_path) return -1;
    address.sun_len = sizeof address;
    address.sun_family = AF_UNIX;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    if (connect(fd, (struct sockaddr *)&address, sizeof address) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static NSMutableArray<NSString *> *CurrentEnvironment(void) {
    NSMutableArray *values = [NSMutableArray array];
    for (char **entry = environ; entry && *entry; entry++) {
        NSString *value = [NSString stringWithUTF8String:*entry];
        if (value) [values addObject:value];
    }
    return values;
}

static char **CStringArray(NSArray<NSString *> *values) {
    char **result = calloc(values.count + 1, sizeof(char *));
    if (!result) return NULL;
    for (NSUInteger i = 0; i < values.count; i++) result[i] = strdup(values[i].UTF8String);
    return result;
}

static void FreeCStringArray(char **values) {
    if (!values) return;
    for (NSUInteger i = 0; values[i]; i++) free(values[i]);
    free(values);
}

static int AcceptBrowserSubprocess(int listener, pid_t browser, NSString *selfPath) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:kStartupTimeout];
    NSString *resolvedSelf = selfPath.stringByResolvingSymlinksInPath;
    while (deadline.timeIntervalSinceNow > 0 && !gStop) {
        struct pollfd ready = { .fd = listener, .events = POLLIN };
        int status = poll(&ready, 1, 100);
        if (status < 0 && errno != EINTR) return -1;
        if (status <= 0) {
            if (waitpid(browser, NULL, WNOHANG) == browser) return -1;
            continue;
        }
        int client = accept(listener, NULL, NULL);
        if (client < 0) continue;
        pid_t peer = 0;
        socklen_t peerLength = sizeof peer;
        BOOL trusted = getsockopt(client, SOL_LOCAL, LOCAL_PEERPID, &peer, &peerLength) == 0
            && ParentPID(peer) == browser
            && [ProcessPath(peer).stringByResolvingSymlinksInPath isEqual:resolvedSelf];
        if (trusted) return client;
        close(client);
    }
    return -1;
}

static BOOL SendHandoff(int client, NSArray<NSString *> *arguments, NSArray<NSString *> *environment) {
    NSDictionary *handoff = @{ @"arguments" : arguments, @"environment" : environment };
    NSData *payload = [NSJSONSerialization dataWithJSONObject:handoff options:0 error:nil];
    if (!payload || payload.length > kMaxHandoffBytes) return NO;
    uint32_t length = (uint32_t)payload.length;
    int fds[3] = { STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO };
    char control[CMSG_SPACE(sizeof fds)] = { 0 };
    struct iovec iov = { .iov_base = &length, .iov_len = sizeof length };
    struct msghdr message = { .msg_iov = &iov, .msg_iovlen = 1, .msg_control = control, .msg_controllen = sizeof control };
    struct cmsghdr *header = CMSG_FIRSTHDR(&message);
    if (!header) return NO;
    header->cmsg_len = CMSG_LEN(sizeof fds);
    header->cmsg_level = SOL_SOCKET;
    header->cmsg_type = SCM_RIGHTS;
    memcpy(CMSG_DATA(header), fds, sizeof fds);
    if (sendmsg(client, &message, 0) != sizeof length) return NO;
    for (NSUInteger sent = 0; sent < payload.length;) {
        ssize_t n = write(client, (const char *)payload.bytes + sent, payload.length - sent);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NO;
        sent += (NSUInteger)n;
    }
    return YES;
}

static BOOL BecameAppleHelper(int client, pid_t peer, NSString *helper) {
    fcntl(client, F_SETFD, FD_CLOEXEC);
    struct timeval timeout = { .tv_sec = 5 };
    setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout);
    char byte;
    while (read(client, &byte, 1) > 0) {}
    NSString *resolvedHelper = helper.stringByResolvingSymlinksInPath;
    for (int i = 0; i < 60; i++, usleep(10000)) {
        if ([ProcessPath(peer).stringByResolvingSymlinksInPath isEqual:resolvedHelper]) return YES;
    }
    return NO;
}

static int SpawnBrowser(NSDictionary *browser, NSString *socketPath, NSString *directory, NSString *selfPath, pid_t *pidOut) {
    NSString *browserExec = browser[@"executablePath"];
    if (!browserExec.length) return EINVAL;
    NSArray<NSString *> *args = @[
        browserExec,
        [@"--user-data-dir=" stringByAppendingString:[directory stringByAppendingPathComponent:@"profile"]],
        [@"--browser-subprocess-path=" stringByAppendingString:selfPath],
        @"--headless=new",
        @"--no-first-run",
        @"--no-default-browser-check",
        @"--use-mock-keychain",
        @"--mute-audio",
    ];
    NSMutableArray<NSString *> *env = CurrentEnvironment();
    for (NSInteger i = (NSInteger)env.count - 1; i >= 0; i--) {
        NSString *v = env[(NSUInteger)i];
        if ([v hasPrefix:[kHandoffEnv stringByAppendingString:@"="]] || [v hasPrefix:@"CFFIXED_USER_HOME="]) {
            [env removeObjectAtIndex:(NSUInteger)i];
        }
    }
    [env addObject:[NSString stringWithFormat:@"%@=%@", kHandoffEnv, socketPath]];
    [env addObject:[NSString stringWithFormat:@"CFFIXED_USER_HOME=%@", directory]];

    char **argv = CStringArray(args);
    char **envp = CStringArray(env);
    if (!argv || !envp) {
        FreeCStringArray(argv);
        FreeCStringArray(envp);
        return ENOMEM;
    }

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP);
    posix_spawnattr_setpgroup(&attr, 0);

    pid_t pid = 0;
    int result = posix_spawn(&pid, browserExec.fileSystemRepresentation, &actions, &attr, argv, envp);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);
    FreeCStringArray(argv);
    FreeCStringArray(envp);
    if (result == 0) *pidOut = pid;
    return result;
}

static int RunHandoff(int argc, const char *argv[]) {
    const char *socketValue = getenv(kHandoffEnv.UTF8String);
    if (!socketValue || argc < 2 || strncmp(argv[1], "--type=", 7) != 0) return 1;
    // Detach from temporary Chromium's process group so reaping it keeps Apple's helper alive.
    if (setpgid(0, 0) != 0) return 1;
    int sock = ConnectSocket(@(socketValue));
    if (sock < 0) return 1;

    uint32_t length = 0;
    int fds[3] = { -1, -1, -1 };
    char control[CMSG_SPACE(sizeof fds)] = { 0 };
    struct iovec iov = { .iov_base = &length, .iov_len = sizeof length };
    struct msghdr message = { .msg_iov = &iov, .msg_iovlen = 1, .msg_control = control, .msg_controllen = sizeof control };
    ssize_t count = recvmsg(sock, &message, 0);
    struct cmsghdr *header = CMSG_FIRSTHDR(&message);
    if (count <= 0 || !header || header->cmsg_level != SOL_SOCKET || header->cmsg_type != SCM_RIGHTS || header->cmsg_len < CMSG_LEN(sizeof fds)) {
        close(sock);
        return 1;
    }
    if ((size_t)count < sizeof length && !ReadExact(sock, (char *)&length + count, sizeof length - (size_t)count)) {
        close(sock);
        return 1;
    }
    memcpy(fds, CMSG_DATA(header), sizeof fds);
    if (length > kMaxHandoffBytes) {
        close(sock);
        for (int i = 0; i < 3; i++) if (fds[i] >= 0) close(fds[i]);
        return 1;
    }
    NSMutableData *payload = [NSMutableData dataWithLength:length];
    if (!ReadExact(sock, payload.mutableBytes, length)) {
        close(sock);
        for (int i = 0; i < 3; i++) if (fds[i] >= 0) close(fds[i]);
        return 1;
    }
    close(sock);

    NSDictionary *handoff = [NSJSONSerialization JSONObjectWithData:payload options:0 error:nil];
    NSArray *arguments = [handoff[@"arguments"] isKindOfClass:NSArray.class] ? handoff[@"arguments"] : nil;
    NSArray *environment = [handoff[@"environment"] isKindOfClass:NSArray.class] ? handoff[@"environment"] : nil;
    NSString *origin = [arguments.firstObject isKindOfClass:NSString.class] ? arguments.firstObject : nil;
    if (![origin isEqual:kAppleExtensionOrigin] || !environment || fds[0] < 0 || fds[1] < 0 || fds[2] < 0) {
        for (int i = 0; i < 3; i++) if (fds[i] >= 0) close(fds[i]);
        return 1;
    }
    for (int i = 0; i < 3; i++) {
        if (dup2(fds[i], i) < 0) {
            for (int j = 0; j < 3; j++) if (fds[j] >= 0) close(fds[j]);
            return 1;
        }
        close(fds[i]);
    }

    NSString *helper = AppleHelperPath();
    if (!helper) return 1;
    NSMutableArray<NSString *> *execArgs = [NSMutableArray arrayWithObject:helper];
    [execArgs addObjectsFromArray:arguments];
    char **execArgv = CStringArray(execArgs);
    char **execEnv = CStringArray(environment);
    if (!execArgv || !execEnv) return 1;
    execve(helper.fileSystemRepresentation, execArgv, execEnv);
    FreeCStringArray(execArgv);
    FreeCStringArray(execEnv);
    return 1;
}

static int RunCheck(NSString *preferredBrowser) {
    NSString *helper = AppleHelperPath();
    if (!helper) {
        puts("{\"ok\":false,\"error\":\"Apple Passwords helper is not present on this Mac.\"}");
        return 1;
    }
    NSDictionary *browser = SelectBrokerBrowser(preferredBrowser);
    if (!browser) {
        puts("{\"ok\":false,\"error\":\"Install Chrome, Brave, Arc, Edge, Vivaldi, or another entitled Chromium browser to broker Apple Passwords.\"}");
        return 1;
    }
    NSDictionary *out = @{ @"ok" : @YES, @"browser" : browser[@"name"], @"path" : browser[@"bundlePath"], @"bundleIdentifier" : browser[@"bundleIdentifier"] };
    NSData *json = [NSJSONSerialization dataWithJSONObject:out options:0 error:nil];
    if (json) {
        (void)fwrite(json.bytes, 1, json.length, stdout);
        fputc('\n', stdout);
    }
    return 0;
}

static int RunBridge(NSString *preferredBrowser) {
    signal(SIGTERM, OnSignal);
    signal(SIGINT, OnSignal);

    NSString *appleHelper = AppleHelperPath();
    if (!appleHelper) {
        LogError(@"apple-passwords: macOS PasswordManagerBrowserExtensionHelper was not found.");
        return 1;
    }
    NSDictionary *browser = SelectBrokerBrowser(preferredBrowser);
    if (!browser) {
        LogError(@"apple-passwords: no signed Chromium browser with Apple's public-key credential entitlement was found.");
        return 1;
    }
    NSString *selfPath = SelfExecutablePath();
    if (!selfPath.length) {
        LogError(@"apple-passwords: could not resolve executable path.");
        return 1;
    }

    char tmpl[] = "/tmp/rt-passwords.XXXXXX";
    char *dir = mkdtemp(tmpl);
    if (!dir) {
        LogError(@"apple-passwords: failed to create launch directory.");
        return 1;
    }
    chmod(dir, 0700);
    NSString *directory = [NSString stringWithUTF8String:dir];
    NSString *socketPath = [directory stringByAppendingPathComponent:@"handoff.sock"];

    int listener = ListenAt(socketPath);
    if (listener < 0) {
        [NSFileManager.defaultManager removeItemAtPath:directory error:nil];
        LogError(@"apple-passwords: failed to bind handoff socket.");
        return 1;
    }

    pid_t browserPID = 0;
    int spawned = SpawnBrowser(browser, socketPath, directory, selfPath, &browserPID);
    int client = spawned == 0 ? AcceptBrowserSubprocess(listener, browserPID, selfPath) : -1;
    close(listener);
    unlink(socketPath.fileSystemRepresentation);

    pid_t helperPID = 0;
    if (client >= 0) {
        BOOL handed = SendHandoff(client, @[ kAppleExtensionOrigin ], CurrentEnvironment());
        pid_t peer = 0;
        socklen_t peerLength = sizeof peer;
        if (handed && getsockopt(client, SOL_LOCAL, LOCAL_PEERPID, &peer, &peerLength) == 0 && BecameAppleHelper(client, peer, appleHelper)) {
            helperPID = peer;
        }
        close(client);
    }
    if (browserPID > 0) {
        kill(-browserPID, SIGTERM);
        usleep(100000);
        kill(-browserPID, SIGKILL);
        while (waitpid(browserPID, NULL, 0) < 0 && errno == EINTR) {}
    }
    if (!helperPID) {
        [NSFileManager.defaultManager removeItemAtPath:directory error:nil];
        LogError([NSString stringWithFormat:@"apple-passwords: %@ did not start Apple's Passwords helper.", browser[@"name"]]);
        return 1;
    }

    // Apple's helper now owns stdin/stdout directly. Close ours and supervise it.
    close(STDIN_FILENO);
    close(STDOUT_FILENO);
    pid_t parent = getppid();
    while (!gStop && kill(helperPID, 0) == 0) {
        if (getppid() != parent) {
            gStop = 1;
            break;
        }
        usleep(100000);
    }
    if (gStop && kill(helperPID, 0) == 0) {
        kill(helperPID, SIGTERM);
        usleep(150000);
        if (kill(helperPID, 0) == 0) kill(helperPID, SIGKILL);
    }
    [NSFileManager.defaultManager removeItemAtPath:directory error:nil];
    return 0;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (getenv(kHandoffEnv.UTF8String) && argc > 1 && strncmp(argv[1], "--type=", 7) == 0) {
            return RunHandoff(argc, argv);
        }
        NSString *preferred = getenv("RADIAN_PASSWORDS_BROKER") ? @(getenv("RADIAN_PASSWORDS_BROKER")) : nil;
        BOOL checkOnly = NO;
        for (int i = 1; i < argc; i++) {
            if (strcmp(argv[i], "--check") == 0) checkOnly = YES;
            else if (strcmp(argv[i], "--browser") == 0 && i + 1 < argc) preferred = @(argv[++i]);
        }
        if (checkOnly) return RunCheck(preferred);
        return RunBridge(preferred);
    }
}
