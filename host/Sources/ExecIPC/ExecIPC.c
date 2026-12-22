#include "ExecIPC.h"

#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <signal.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <unistd.h>

extern char** environ;

typedef struct {
    uint32_t type, flags;
    uint64_t id, len;
} Header;

int exec_shm_create(size_t size) {
    static atomic_uint serial;
    char name[32];  // PSHMNAMLEN is 31
    snprintf(name, sizeof name, "/mvgpu.%d.%u", (int)getpid(), atomic_fetch_add(&serial, 1));
    int fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
    if (fd < 0) return -1;
    shm_unlink(name);
    if (ftruncate(fd, (off_t)size) != 0) {
        int e = errno;
        close(fd);
        errno = e;
        return -1;
    }
    return fd;
}

static int write_all(int sock, const void* p, size_t n) {
    const uint8_t* b = p;
    while (n) {
        ssize_t w = write(sock, b, n);
        if (w < 0) {
            if (errno == EINTR) continue;
            return -errno;
        }
        b += w;
        n -= (size_t)w;
    }
    return 0;
}

static int read_all(int sock, void* p, size_t n) {
    uint8_t* b = p;
    while (n) {
        ssize_t r = read(sock, b, n);
        if (r < 0) {
            if (errno == EINTR) continue;
            return -errno;
        }
        if (r == 0) return 1;
        b += r;
        n -= (size_t)r;
    }
    return 0;
}

int exec_send(int sock, uint32_t type, uint64_t id, const void* payload, size_t len, int fd) {
    Header       h = {type, 0, id, len};
    struct iovec iov[2] = {{&h, sizeof h}, {(void*)payload, len}};
    int          iovcnt = len ? 2 : 1;
    // Fast path (no descriptor): write header and payload in one writev syscall instead of two.
    if (fd < 0) {
        size_t sent = 0, total = sizeof h + len;
        while (sent < total) {
            struct iovec cur[2];
            int          n = 0;
            if (sent < sizeof h) {
                cur[n].iov_base = (uint8_t*)&h + sent;
                cur[n].iov_len = sizeof h - sent;
                n++;
                if (len) {
                    cur[n].iov_base = (void*)payload;
                    cur[n].iov_len = len;
                    n++;
                }
            } else {
                cur[n].iov_base = (uint8_t*)payload + (sent - sizeof h);
                cur[n].iov_len = total - sent;
                n++;
            }
            ssize_t w = writev(sock, cur, n);
            if (w < 0) {
                if (errno == EINTR) continue;
                return -errno;
            }
            sent += (size_t)w;
        }
        return 0;
    }
    union {
        struct cmsghdr c;
        char           buf[CMSG_SPACE(sizeof(int))];
    } ctl;
    struct msghdr m = {0};
    m.msg_iov = iov;
    m.msg_iovlen = iovcnt;
    memset(&ctl, 0, sizeof ctl);
    m.msg_control = ctl.buf;
    m.msg_controllen = sizeof ctl.buf;
    struct cmsghdr* c = CMSG_FIRSTHDR(&m);
    c->cmsg_level = SOL_SOCKET;
    c->cmsg_type = SCM_RIGHTS;
    c->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(c), &fd, sizeof(int));
    ssize_t w;
    do w = sendmsg(sock, &m, 0);
    while (w < 0 && errno == EINTR);
    if (w < 0) return -errno;
    size_t sent = (size_t)w;
    if (sent < sizeof h) {  // the rest of the header; the descriptor went with the first part
        int e = write_all(sock, (const uint8_t*)&h + sent, sizeof h - sent);
        if (e) return e;
        sent = sizeof h;
    }
    size_t pay_sent = sent - sizeof h;
    return pay_sent < len ? write_all(sock, (const uint8_t*)payload + pay_sent, len - pay_sent) : 0;
}

int exec_recv(int sock, uint32_t* type, uint64_t* id, void** payload, size_t* len, int* fd) {
    Header       h;
    struct iovec iov = {&h, sizeof h};
    union {
        struct cmsghdr c;
        char           buf[CMSG_SPACE(sizeof(int))];
    } ctl;
    struct msghdr m = {0};
    m.msg_iov = &iov;
    m.msg_iovlen = 1;
    m.msg_control = ctl.buf;
    m.msg_controllen = sizeof ctl.buf;
    *fd = -1;
    *payload = NULL;
    ssize_t r;
    do r = recvmsg(sock, &m, 0);
    while (r < 0 && errno == EINTR);
    if (r < 0) return -errno;
    if (r == 0) return 1;
    for (struct cmsghdr* c = CMSG_FIRSTHDR(&m); c; c = CMSG_NXTHDR(&m, c))
        if (c->cmsg_level == SOL_SOCKET && c->cmsg_type == SCM_RIGHTS) memcpy(fd, CMSG_DATA(c), sizeof(int));
    if ((size_t)r < sizeof h) {
        int e = read_all(sock, (uint8_t*)&h + r, sizeof h - (size_t)r);
        if (e) return e;
    }
    if (h.len > EXEC_MAX_MESSAGE) return -EMSGSIZE;
    void* p = malloc(h.len ? h.len : 1);
    if (!p) return -ENOMEM;
    if (h.len) {
        int e = read_all(sock, p, h.len);
        if (e) {
            free(p);
            return e;
        }
    }
    *type = h.type;
    *id = h.id;
    *payload = p;
    *len = h.len;
    return 0;
}

// Executors started and not yet collected. Lock-free so exec_kill_all can run in a signal handler; a slot
// is cleared only after waitpid has collected its pid, and exec_kill_all skips cleared slots.
#define EXEC_TRACKED 512
static _Atomic pid_t gTracked[EXEC_TRACKED];

static void track(pid_t pid) {
    for (int i = 0; i < EXEC_TRACKED; i++) {
        pid_t zero = 0;
        if (atomic_compare_exchange_strong(&gTracked[i], &zero, pid)) return;
    }
}

pid_t exec_reap(pid_t pid, int* status) {
    pid_t r = waitpid(pid, status, WNOHANG);
    if (r == pid || (r < 0 && errno == ECHILD)) {
        int e = errno;
        for (int i = 0; i < EXEC_TRACKED; i++) {
            pid_t want = pid;
            atomic_compare_exchange_strong(&gTracked[i], &want, 0);
        }
        errno = e;
    }
    return r;
}

void exec_kill_all(void) {
    for (int i = 0; i < EXEC_TRACKED; i++) {
        pid_t p = atomic_load(&gTracked[i]);
        if (p > 0) kill(p, SIGKILL);
    }
}

pid_t exec_spawn(const char* path, char* const envp[], int* sock, int* logfd) {
    int sv[2], lp[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) return -errno;
    if (pipe(lp) != 0) {
        int e = errno;
        close(sv[0]);
        close(sv[1]);
        return -e;
    }
    fcntl(sv[0], F_SETFD, FD_CLOEXEC);
    fcntl(lp[0], F_SETFD, FD_CLOEXEC);
    // A write to a peer that is gone must be an error, not SIGPIPE: on the VM process's side a
    // signal would take down every guest because one executor died. Raise the socket buffers from
    // macOS's 8 KiB default so batched MLX/metal-cpp frames (up to 128 KiB) cross in one wakeup.
    int one = 1, sockbuf = 256 << 10;
    setsockopt(sv[0], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    setsockopt(sv[1], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    setsockopt(sv[0], SOL_SOCKET, SO_SNDBUF, &sockbuf, sizeof sockbuf);
    setsockopt(sv[0], SOL_SOCKET, SO_RCVBUF, &sockbuf, sizeof sockbuf);
    setsockopt(sv[1], SOL_SOCKET, SO_SNDBUF, &sockbuf, sizeof sockbuf);
    setsockopt(sv[1], SOL_SOCKET, SO_RCVBUF, &sockbuf, sizeof sockbuf);
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, sv[1], 3);
    posix_spawnattr_t at;
    posix_spawnattr_init(&at);
    // Nothing else leaks into it; its own process group: the sandbox lets a process read others of its group.
    posix_spawnattr_setflags(&at, POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP);
    posix_spawnattr_setpgroup(&at, 0);
    posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_adddup2(&fa, lp[1], 1);
    posix_spawn_file_actions_adddup2(&fa, lp[1], 2);
    posix_spawn_file_actions_addinherit_np(&fa, 3);
    char* argv[] = {(char*)path, NULL};
    pid_t pid = 0;
    int   e = posix_spawn(&pid, path, &fa, &at, argv, envp);
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&at);
    close(sv[1]);
    close(lp[1]);
    if (e) {
        close(sv[0]);
        close(lp[0]);
        return -e;
    }
    track(pid);
    *sock = sv[0];
    *logfd = lp[0];
    return pid;
}
