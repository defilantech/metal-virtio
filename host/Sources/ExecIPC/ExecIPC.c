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
#include <sys/uio.h>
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
    struct iovec iov = {&h, sizeof h};
    union {
        struct cmsghdr c;
        char           buf[CMSG_SPACE(sizeof(int))];
    } ctl;
    struct msghdr m = {0};
    m.msg_iov = &iov;
    m.msg_iovlen = 1;
    if (fd >= 0) {
        memset(&ctl, 0, sizeof ctl);
        m.msg_control = ctl.buf;
        m.msg_controllen = sizeof ctl.buf;
        struct cmsghdr* c = CMSG_FIRSTHDR(&m);
        c->cmsg_level = SOL_SOCKET;
        c->cmsg_type = SCM_RIGHTS;
        c->cmsg_len = CMSG_LEN(sizeof(int));
        memcpy(CMSG_DATA(c), &fd, sizeof(int));
    }
    ssize_t w;
    do w = sendmsg(sock, &m, 0);
    while (w < 0 && errno == EINTR);
    if (w < 0) return -errno;
    if ((size_t)w < sizeof h) {  // the rest of the header; the descriptor went with the first part
        int e = write_all(sock, (const uint8_t*)&h + w, sizeof h - (size_t)w);
        if (e) return e;
    }
    return len ? write_all(sock, payload, len) : 0;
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
    if (h.len > (1ull << 30)) return -EMSGSIZE;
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

pid_t exec_spawn(const char* path, int* sock) {
    int sv[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) return -errno;
    fcntl(sv[0], F_SETFD, FD_CLOEXEC);
    // A write to a peer that is gone must be an error, not SIGPIPE: on the VM process's side a
    // signal would take down every guest because one executor died.
    int one = 1;
    setsockopt(sv[0], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    setsockopt(sv[1], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, sv[1], 3);
    posix_spawnattr_t at;
    posix_spawnattr_init(&at);
    posix_spawnattr_setflags(&at, POSIX_SPAWN_CLOEXEC_DEFAULT);  // nothing else leaks into it
    posix_spawn_file_actions_addinherit_np(&fa, 0);
    posix_spawn_file_actions_addinherit_np(&fa, 1);
    posix_spawn_file_actions_addinherit_np(&fa, 2);
    posix_spawn_file_actions_addinherit_np(&fa, 3);
    char* argv[] = {(char*)path, NULL};
    pid_t pid = 0;
    int   e = posix_spawn(&pid, path, &fa, &at, argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    posix_spawnattr_destroy(&at);
    close(sv[1]);
    if (e) {
        close(sv[0]);
        return -e;
    }
    *sock = sv[0];
    return pid;
}
