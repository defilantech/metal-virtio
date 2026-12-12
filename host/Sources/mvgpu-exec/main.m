// mvgpu-exec: the Metal executor for one guest context, in its own sandboxed process (design.md
// 7.2). mvgpu-host starts it on the context's first metal-cpp message and talks to it over a UNIX
// socket on descriptor 3 (ExecIPC.h). It runs MsgExec as mvgpu-host would in-process; it sees
// guest memory only as the blobs mvgpu-host hands it (those the context created).
//
// It enters its sandbox before touching Metal: no network, no starting processes, no reading
// under /Users or /Volumes, no information about other processes (it leads its own process group,
// which the profile would otherwise leave readable), and only its own private directory to write
// (mvgpu-host makes it, mode 0700, and passes it as TMPDIR; it is also HOME). No user-wide cache or temp
// directory, so no other app's files and no shared Metal shader cache. It checks that and reports the
// result to mvgpu-host, which sends it no guest work until every check reports denied.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <arpa/inet.h>
#include <bootstrap.h>
#include <dirent.h>
#include <libproc.h>
#include <pwd.h>
#include <sys/sysctl.h>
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
#include "MtlvExec.h"

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
int sandbox_init(const char* profile, uint64_t flags, char** errorbuf);  // <sandbox.h>
void sandbox_free_error(char* errorbuf);
#pragma clang diagnostic pop

// Deny by default, modeled on Apple's own profile for the paravirtualized GPU process that serves
// macOS guests (com.apple.gpusw.ParavirtualizedGraphicsGPUTask.sb): the base system profile, the
// two IOKit user clients Metal opens, the shader compiler service, and reading its own directory
// (Metal's IOSurface setup reads the main bundle). Plus its private directory, the only place it
// writes. Not the user-wide cache and temp directories: every app of the user shares them (Metal's
// shader cache, clang's module cache, other apps' files). Metal compiles and runs without its on-disk
// cache, so the executor just recompiles. No other processes: system.sb lets a process list and inspect
// its user's processes, and read their arguments. The socket to mvgpu-host and the blob memory arrive
// as open descriptors.
static NSString* profile(const char* self_dir, const char* private_dir) {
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
                          "(allow file-read* file-write* (subpath \"%s\"))\n"
                          "(deny process-info* (target others))\n"
                          "(deny process-info-listpids)\n"
                          "(deny sysctl-read (sysctl-name-prefix \"kern.proc\"))\n",
                         self_dir, private_dir];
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
    uint64_t size = 0, lease_id = 0;
    if (n >= 16) {
        memcpy(&res, p, 4);
        memcpy(&ok, p + 4, 4);
        memcpy(&size, p + 8, 8);
    }
    if (n >= 24) memcpy(&lease_id, p + 16, 8);
    id<MTLBuffer> buf = nil;
    if (ok && fd >= 0 && size) {
        void* m = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        if (m != MAP_FAILED) {
            uint64_t lid = lease_id;
            uint32_t r = res;
            buf = [gDevice newBufferWithBytesNoCopy:m length:size options:MTLResourceStorageModeShared
                                        deallocator:^(void* ptr, NSUInteger len) {
                                            munmap(ptr, len);
                                            close(fd);
                                            if (lid) send_msg(EXEC_MSG_BLOB_FREED, lid, &r, 4, -1);
                                        }];
            if (!buf) {
                munmap(m, size);
                close(fd);
                if (lease_id) send_msg(EXEC_MSG_BLOB_FREED, lease_id, &res, 4, -1);
            }
        } else {
            close(fd);
            if (lease_id) send_msg(EXEC_MSG_BLOB_FREED, lease_id, &res, 4, -1);
        }
    } else {
        if (fd >= 0) close(fd);
        if (ok && lease_id) send_msg(EXEC_MSG_BLOB_FREED, lease_id, &res, 4, -1);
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

// ---- private GPU memory budget: reserved with and released back to mvgpu-host -------------------------

typedef struct MemWait {
    uint64_t        req;
    int             done;
    int             ok;
    uint64_t        lease;
    struct MemWait* next;
} MemWait;

static pthread_mutex_t gMemLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t  gMemCond = PTHREAD_COND_INITIALIZER;
static uint64_t        gNextMemReq;
static MemWait*        gMemWaiters;
static uint64_t        gMaxGpuBytes;

static int mem_reserve(void* user, uint64_t size, uint64_t* out_lease) {
    (void)user;
    if (out_lease) *out_lease = 0;
    MemWait w = {0};
    pthread_mutex_lock(&gMemLock);
    w.req = ++gNextMemReq;
    w.next = gMemWaiters;
    gMemWaiters = &w;
    pthread_mutex_unlock(&gMemLock);
    send_msg(EXEC_MSG_MEM_RESERVE, w.req, &size, 8, -1);
    pthread_mutex_lock(&gMemLock);
    while (!w.done) pthread_cond_wait(&gMemCond, &gMemLock);
    MemWait** pp = &gMemWaiters;
    while (*pp && *pp != &w) pp = &(*pp)->next;
    if (*pp == &w) *pp = w.next;
    pthread_mutex_unlock(&gMemLock);
    if (w.ok && out_lease) *out_lease = w.lease;
    return w.ok;
}

static void mem_answer(uint64_t req, const uint8_t* p, size_t n) {
    uint32_t ok = 0;
    uint64_t lease = 0;
    if (n >= 16) {
        memcpy(&ok, p, 4);
        memcpy(&lease, p + 8, 8);
    }
    pthread_mutex_lock(&gMemLock);
    for (MemWait* w = gMemWaiters; w; w = w->next) {
        if (w->req == req) {
            w->ok = ok != 0;
            w->lease = lease;
            w->done = 1;
            break;
        }
    }
    pthread_cond_broadcast(&gMemCond);
    pthread_mutex_unlock(&gMemLock);
}

static void mem_release(void* user, uint64_t lease) {
    (void)user;
    if (lease) send_msg(EXEC_MSG_MEM_RELEASE, lease, NULL, 0, -1);
}

// ---- batches and events -------------------------------------------------------------------------------

static void*            gCtx;
static void*            gMtlvCtx;
static dispatch_queue_t gQueue;

static void* ensure_mtlv(void) {
    if (!gMtlvCtx) {
        gMtlvCtx = mtlvexec_new(blob_lookup, NULL, gQueue, 4096, 32);
        if (gMaxGpuBytes) mtlvexec_set_memory_budget(gMtlvCtx, gMaxGpuBytes);
    }
    return gMtlvCtx;
}

static void batch_done(void* user, int32_t err, const uint8_t* reply, size_t len) {
    uint8_t* p = malloc(4 + len);
    memcpy(p, &err, 4);
    if (len) memcpy(p + 4, reply, len);
    send_msg(EXEC_MSG_REPLY, (uint64_t)(uintptr_t)user, p, 4 + len, -1);
    free(p);
}

static void mtlv_cb_done(void* user, uint32_t seq, uint32_t slot, int32_t err,
                         const char* err_msg, uint32_t dispatches) {
    size_t   mlen = err_msg ? strlen(err_msg) : 0;
    uint8_t* p = malloc(16 + mlen);
    memcpy(p + 0, &seq, 4);
    memcpy(p + 4, &slot, 4);
    memcpy(p + 8, &err, 4);
    memcpy(p + 12, &dispatches, 4);
    if (mlen) memcpy(p + 16, err_msg, mlen);
    send_msg(EXEC_MSG_MTLV_CB_DONE, (uint64_t)(uintptr_t)user, p, 16 + mlen, -1);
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

// Taken before the sandbox closes them off: the user's real home (HOME is the private directory) and the
// user-wide cache directory, both of which the checks below must find closed.
static char gRealHome[PATH_MAX], gUserCache[PATH_MAX];

static NSString* self_check(void) {
    NSMutableArray* r = [NSMutableArray array];
    int             fd = gRealHome[0] ? open(gRealHome, O_RDONLY) : -1;  // the user's home, under /Users
    [r addObject:check("reading the home directory", gRealHome[0] && fd < 0 && errno == EPERM)];
    if (fd >= 0) close(fd);
    DIR* d = gUserCache[0] ? opendir(gUserCache) : NULL;  // other apps' caches, Metal's shared shader cache
    [r addObject:check("reading other cache entries", gUserCache[0] && !d && errno == EPERM)];
    if (d) closedir(d);
    char outside[PATH_MAX];
    snprintf(outside, sizeof outside, "%s/mvgpu-exec-sandbox-check", gUserCache);
    fd = gUserCache[0] ? open(outside, O_CREAT | O_WRONLY | O_EXCL, 0600) : -1;
    [r addObject:check("writing outside its own directory", gUserCache[0] && fd < 0 && errno == EPERM)];
    if (fd >= 0) close(fd), unlink(outside);
    int    mib_all[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t len = 0;
    BOOL   list_denied = proc_listallpids(NULL, 0) <= 0 && sysctl(mib_all, 3, NULL, &len, NULL, 0) != 0;
    [r addObject:check("listing processes", list_denied)];
    // The device process (its parent, in another process group): the one whose arguments and path it would
    // most want, and readable to any unsandboxed process of the user, so this check can fail.
    int mib_args[3] = {CTL_KERN, KERN_PROCARGS2, getppid()};
    len = 0;
    [r addObject:check("reading the device process's arguments", sysctl(mib_args, 3, NULL, &len, NULL, 0) != 0)];
    char ppath[PROC_PIDPATHINFO_MAXSIZE];
    [r addObject:check("reading the device process's path", proc_pidpath(getppid(), ppath, sizeof ppath) <= 0)];
    const char* probe = "/private/tmp/mvgpu-exec-sandbox-check";
    fd = open(probe, O_CREAT | O_WRONLY | O_EXCL, 0600);
    [r addObject:check("writing to /private/tmp", fd < 0 && errno == EPERM)];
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
        // The private directory mvgpu-host made for this executor (TMPDIR). Fail closed without one.
        char private_dir[PATH_MAX];
        const char* tmp = getenv("TMPDIR");
        if (!tmp || tmp[0] != '/' || !realpath(tmp, private_dir)) return 1;
        if (strchr(self_path, '"') || strchr(private_dir, '"')) return 1;  // would break the profile
        user_dir(_CS_DARWIN_USER_CACHE_DIR, gUserCache, sizeof gUserCache);
        struct passwd* pw = getpwuid(getuid());
        if (pw && pw->pw_dir) strlcpy(gRealHome, pw->pw_dir, sizeof gRealHome);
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
        if (sandbox_init(profile(self_path, private_dir).UTF8String, 0, &err) != 0) {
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
        msgexec_set_memory_budget(gCtx, gMaxGpuBytes, mem_reserve, mem_release, NULL);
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
        case EXEC_MSG_MTLV_CONFIG: {
            uint32_t max_obj = 0, max_if = 0;
            if (n >= 8) {
                memcpy(&max_obj, p, 4);
                memcpy(&max_if, (const uint8_t*)p + 4, 4);
            }
            dispatch_async(gQueue, ^{
                mtlvexec_configure(ensure_mtlv(), max_obj, max_if);
            });
            break;
        }
        case EXEC_MSG_MTLV_QUERY:
            dispatch_async(gQueue, ^{
                mtlvexec_query(ensure_mtlv(), p, n, batch_done, (void*)(uintptr_t)id);
                free(p);
            });
            continue;
        case EXEC_MSG_MTLV_CB:
            dispatch_async(gQueue, ^{
                mtlvexec_submit_cb(ensure_mtlv(), p, n, mtlv_cb_done, (void*)(uintptr_t)id);
                free(p);
            });
            continue;
        case EXEC_MSG_MEM_CONFIG: {
            uint64_t max_bytes = 0;
            if (n >= 8) memcpy(&max_bytes, p, 8);
            dispatch_async(gQueue, ^{
                gMaxGpuBytes = max_bytes;
                msgexec_set_memory_budget(gCtx, gMaxGpuBytes, mem_reserve, mem_release, NULL);
                if (gMtlvCtx) mtlvexec_set_memory_budget(gMtlvCtx, gMaxGpuBytes);
            });
            break;
        }
        case EXEC_MSG_MEM_RESULT:
            mem_answer(id, p, n);
            break;
        default:
            break;
        }
        if (fd >= 0) close(fd);
        free(p);
    }
}
