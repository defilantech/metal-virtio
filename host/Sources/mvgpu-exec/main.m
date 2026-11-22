// mvgpu-exec: the Metal executor for one guest context, in its own sandboxed process (design.md
// 7.2). mvgpu-host starts it on the context's first metal-cpp message and talks to it over a UNIX
// socket on descriptor 3 (ExecIPC.h). It runs MsgExec as mvgpu-host would in-process; it sees
// guest memory only as the blobs mvgpu-host hands it (those the context created).
//
// It enters its sandbox before touching Metal: no network, no starting processes, no reading
// under /Users or /Volumes, no writing outside the per-user temporary and cache directories (where
// Metal keeps its shader cache). It checks that and reports the result to mvgpu-host.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <arpa/inet.h>
#include <bootstrap.h>
#include <mach/mach.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <pthread.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <unistd.h>

#include "ExecIPC.h"
#include "MsgExec.h"

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
int sandbox_init(const char* profile, uint64_t flags, char** errorbuf);  // <sandbox.h>
void sandbox_free_error(char* errorbuf);
#pragma clang diagnostic pop

// Deny by default, modeled on Apple's own profile for the paravirtualized GPU process that serves
// macOS guests (com.apple.gpusw.ParavirtualizedGraphicsGPUTask.sb): the base system profile, the
// two IOKit user clients Metal opens, the shader compiler service, and reading its own directory
// (Metal's IOSurface setup reads the main bundle). Plus Metal's per-user shader cache and temp
// directories, including handing the compiler service an extension to write its cache there. The
// socket to mvgpu-host and the blob memory arrive as open descriptors.
static NSString* profile(const char* self_dir, const char* cache_dir, const char* temp_dir) {
    return [NSString stringWithFormat:
                         @"(version 1)\n"
                          "(deny default)\n"
                          "(import \"system.sb\")\n"
                          "(allow iokit-open (iokit-user-client-class \"IOSurfaceRootUserClient\")\n"
                          "                  (iokit-user-client-class \"IOGPUDeviceUserClient\"))\n"
                          "(allow mach-lookup (global-name \"com.apple.MTLCompilerService\")\n"
                          "                   (global-name \"com.apple.gpumemd.source\"))\n"
                          "(allow user-preference-read (preference-domain \"kCFPreferencesAnyApplication\"))\n"
                          "(allow file-read* (subpath \"%s\"))\n"
                          "(allow file-read* file-write* file-issue-extension (subpath \"%s\") (subpath \"%s\"))\n",
                         self_dir, cache_dir, temp_dir];
}

// A per-user directory from confstr, with symlinks resolved (/var is /private/var), for the profile.
static void user_dir(int name, char* out, size_t n) {
    char raw[PATH_MAX] = "";
    confstr(name, raw, sizeof raw);
    if (!realpath(raw, out)) strlcpy(out, raw, n);
    size_t len = strlen(out);
    if (len > 1 && out[len - 1] == '/') out[len - 1] = 0;
}

static const int kSock = 3;

static pthread_mutex_t gSendLock = PTHREAD_MUTEX_INITIALIZER;

static void send_msg(uint32_t type, uint64_t id, const void* p, size_t n, int fd) {
    pthread_mutex_lock(&gSendLock);
    int e = exec_send(kSock, type, id, p, n, fd);
    pthread_mutex_unlock(&gSendLock);
    if (e) _exit(0);  // mvgpu-host is gone
}

// ---- blobs: asked for by number, granted (or not) by mvgpu-host ---------------------------------------

static id<MTLDevice>        gDevice;
static NSMutableDictionary* gBlobs;    // NSNumber(res) -> id<MTLBuffer>
static NSMutableDictionary* gAnswers;  // NSNumber(request) -> NSNumber(ok)
static uint64_t             gNextRequest;
static pthread_mutex_t      gBlobLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t       gBlobCond = PTHREAD_COND_INITIALIZER;

// MsgExec's blob lookup (runs on the executor queue): from the cache, or asked for and waited on.
static void* blob_lookup(void* user, uint32_t res) {
    (void)user;
    pthread_mutex_lock(&gBlobLock);
    id buf = gBlobs[@(res)];
    if (!buf) {
        uint64_t req = ++gNextRequest;
        pthread_mutex_unlock(&gBlobLock);
        send_msg(EXEC_MSG_NEED_BLOB, req, &res, 4, -1);
        pthread_mutex_lock(&gBlobLock);
        while (!gAnswers[@(req)]) pthread_cond_wait(&gBlobCond, &gBlobLock);
        [gAnswers removeObjectForKey:@(req)];
        buf = gBlobs[@(res)];
    }
    pthread_mutex_unlock(&gBlobLock);
    return (void*)buf;  // unretained: the cache holds it, MsgExec retains what it binds
}

static void blob_answer(uint64_t req, const uint8_t* p, size_t n, int fd) {
    uint32_t res = 0, ok = 0;
    uint64_t size = 0;
    if (n >= 16) {
        memcpy(&res, p, 4);
        memcpy(&ok, p + 4, 4);
        memcpy(&size, p + 8, 8);
    }
    id<MTLBuffer> buf = nil;
    if (ok && fd >= 0 && size) {
        void* m = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        if (m != MAP_FAILED) {
            buf = [gDevice newBufferWithBytesNoCopy:m length:size options:MTLResourceStorageModeShared
                                        deallocator:^(void* ptr, NSUInteger len) {
                                            munmap(ptr, len);
                                            close(fd);
                                        }];
            if (!buf) munmap(m, size), close(fd);
        } else {
            close(fd);
        }
    } else if (fd >= 0) {
        close(fd);
    }
    pthread_mutex_lock(&gBlobLock);
    if (buf) gBlobs[@(res)] = buf;
    gAnswers[@(req)] = @(buf != nil);
    pthread_cond_broadcast(&gBlobCond);
    pthread_mutex_unlock(&gBlobLock);
    [buf release];
}

static void blob_gone(const uint8_t* p, size_t n) {
    uint32_t res = 0;
    if (n >= 4) memcpy(&res, p, 4);
    pthread_mutex_lock(&gBlobLock);
    [gBlobs removeObjectForKey:@(res)];  // MsgExec may still hold the buffer; the pages go with it
    pthread_mutex_unlock(&gBlobLock);
}

// ---- batches and events -------------------------------------------------------------------------------

static void*            gCtx;
static dispatch_queue_t gQueue;

static void batch_done(void* user, int32_t err, const uint8_t* reply, size_t len) {
    uint8_t* p = malloc(4 + len);
    memcpy(p, &err, 4);
    if (len) memcpy(p + 4, reply, len);
    send_msg(EXEC_MSG_REPLY, (uint64_t)(uintptr_t)user, p, 4 + len, -1);
    free(p);
}

typedef struct {
    uint64_t id;
    uint32_t cap;
} EventWait;

static void events_ready(void* user) {
    EventWait* w = user;
    dispatch_async(gQueue, ^{
        uint8_t* p = malloc(4 + (size_t)w->cap);
        size_t   len = 0;
        uint32_t count = msgexec_events_take(gCtx, p + 4, w->cap, &len);
        memcpy(p, &count, 4);
        send_msg(EXEC_MSG_EVENTS, w->id, p, 4 + len, -1);
        free(p);
        free(w);
    });
}

// ---- the sandbox and its self-check ----------------------------------------------------------------

static NSString* check(const char* what, BOOL denied) {
    return [NSString stringWithFormat:@"%s %s", what, denied ? "denied" : "ALLOWED"];
}

static NSString* self_check(void) {
    NSMutableArray* r = [NSMutableArray array];
    const char*     home = getenv("HOME");
    int             fd = home ? open(home, O_RDONLY) : -1;  // the user's home, under /Users
    [r addObject:check("reading the home directory", home && fd < 0 && errno == EPERM)];
    if (fd >= 0) close(fd);
    const char* probe = "/private/tmp/mvgpu-exec-sandbox-check";
    fd = open(probe, O_CREAT | O_WRONLY | O_EXCL, 0600);
    [r addObject:check("write outside the temp dirs", fd < 0 && errno == EPERM)];
    if (fd >= 0) close(fd), unlink(probe);
    int s = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(9), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    BOOL net_denied = s < 0 || (connect(s, (struct sockaddr*)&a, sizeof a) != 0 && errno == EPERM);
    [r addObject:check("network", net_denied)];
    if (s >= 0) close(s);
    pid_t       pid = 0;
    char*       argv[] = {"/usr/bin/true", NULL};
    int         e = posix_spawn(&pid, "/usr/bin/true", NULL, NULL, argv, NULL);
    [r addObject:check("starting processes", e != 0)];
    mach_port_t port = MACH_PORT_NULL;  // a service Metal has no use for: only deny-by-default stops it
    kern_return_t kr = bootstrap_look_up(bootstrap_port, "com.apple.pasteboard.1", &port);
    [r addObject:check("other Mach services (the pasteboard)", kr != KERN_SUCCESS)];
    if (port != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), port);
    return [r componentsJoinedByString:@", "];
}

int main(int argc, char** argv) {
    (void)argc;
    signal(SIGPIPE, SIG_IGN);  // a closed socket is an error to handle (exit), not a signal
    @autoreleasepool {
        char self_path[PATH_MAX];
        if (!realpath(argv[0], self_path)) strlcpy(self_path, argv[0], sizeof self_path);
        char* slash = strrchr(self_path, '/');
        if (slash) *slash = 0;  // its directory
        char cache_dir[PATH_MAX], temp_dir[PATH_MAX];
        user_dir(_CS_DARWIN_USER_CACHE_DIR, cache_dir, sizeof cache_dir);
        user_dir(_CS_DARWIN_USER_TEMP_DIR, temp_dir, sizeof temp_dir);
        if (strchr(self_path, '"') || strchr(cache_dir, '"') || strchr(temp_dir, '"')) return 1;  // would break the profile
        // CoreFoundation creates the main bundle on first use, reading the executable's path and its
        // parents; IOSurface (under Metal) asks for it and crashes on NULL. Create it before the
        // sandbox closes those reads off; later calls get the cached one.
        CFBundleRef main_bundle = CFBundleGetMainBundle();
        if (main_bundle) {
            CFURLRef u = CFBundleCopyBundleURL(main_bundle);
            if (u) CFRelease(u);
        }
        char* err = NULL;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        if (sandbox_init(profile(self_path, cache_dir, temp_dir).UTF8String, 0, &err) != 0) {
            NSString* msg = [NSString stringWithFormat:@"sandbox: could not apply the profile: %s", err ? err : "?"];
            send_msg(EXEC_MSG_HELLO, 0, msg.UTF8String, strlen(msg.UTF8String), -1);
            return 1;  // fail closed: never run guest messages unsandboxed
        }
#pragma clang diagnostic pop
        NSString* hello = [NSString stringWithFormat:@"pid %d, sandbox: %@", getpid(), self_check()];
        gDevice = MTLCreateSystemDefaultDevice();
        if (!gDevice) hello = [hello stringByAppendingString:@"; NO METAL DEVICE"];
        send_msg(EXEC_MSG_HELLO, 0, hello.UTF8String, strlen(hello.UTF8String), -1);
        gBlobs = [[NSMutableDictionary alloc] init];
        gAnswers = [[NSMutableDictionary alloc] init];
        gQueue = dispatch_queue_create("mvgpu-exec",
                                       dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        gCtx = msgexec_new(blob_lookup, NULL, gQueue);
    }
    for (;;) {
        uint32_t type;
        uint64_t id;
        void*    p;
        size_t   n;
        int      fd;
        if (exec_recv(kSock, &type, &id, &p, &n, &fd) != 0) _exit(0);  // mvgpu-host closed the context
        switch (type) {
        case EXEC_MSG_BATCH:
            dispatch_async(gQueue, ^{
                msgexec_run(gCtx, p, n, batch_done, (void*)(uintptr_t)id);  // copies the batch
                free(p);
            });
            continue;
        case EXEC_MSG_EVENTS_WAIT: {
            EventWait* w = malloc(sizeof *w);
            w->id = id;
            w->cap = 0;
            if (n >= 4) memcpy(&w->cap, p, 4);
            if (msgexec_events_wait(gCtx, events_ready, w) != 0) {  // one already pending: answer empty
                uint32_t zero = 0;
                send_msg(EXEC_MSG_EVENTS, id, &zero, 4, -1);
                free(w);
            }
            break;
        }
        case EXEC_MSG_BLOB:
            blob_answer(id, p, n, fd);
            fd = -1;
            break;
        case EXEC_MSG_BLOB_GONE:
            blob_gone(p, n);
            break;
        default:
            break;
        }
        if (fd >= 0) close(fd);
        free(p);
    }
}
