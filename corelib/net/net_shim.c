#ifndef _DEFAULT_SOURCE
#define _DEFAULT_SOURCE          /* glibc: expose getaddrinfo + struct addrinfo */
#endif
#ifndef _WIN32
#include <sys/types.h>
#include <sys/socket.h>
#include <sys/time.h>           /* struct timeval, for SO_RCVTIMEO */
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>          /* inet_ntop -- netx_peer_addr */
#include <netdb.h>
#include <unistd.h>
#include <fcntl.h>              /* fcntl: O_NONBLOCK */
#include <pthread.h>            /* TYCHO_NET_SIM lock/condvar waits */
#include <time.h>               /* clock_gettime: sim deadlines */
#define TY_CLOSE close
#define TY_INVALID (-1)
#else
/* Best-effort Windows path: Winsock2. WSAStartup runs once on first use; MSVC
 * auto-links ws2_32 via the pragma. Untested lane -- the CI/dev target is POSIX. */
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>            /* SRWLOCK/CONDITION_VARIABLE for TYCHO_NET_SIM */
#pragma comment(lib, "ws2_32.lib")
#define TY_CLOSE closesocket
#define TY_INVALID INVALID_SOCKET
static void ty_net_init(void) {
    static int done = 0;
    if (!done) { WSADATA w; WSAStartup(MAKEWORD(2, 2), &w); done = 1; }
}
#endif

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif

#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <stdint.h>
#include <errno.h>              /* EAGAIN/EWOULDBLOCK: SO_RCVTIMEO vs a real error */
#include <limits.h>
#include <stdatomic.h>
#include "../tycho.h"

/* TYCHO_NET_SIM=1 routes every core:net call to an in-process deterministic
 * network (see the nm_* block at the bottom). Read once, lazily, through the
 * same env-gate pattern as TYCHO_MEMFS; the default path is the original
 * socket code below, guarded by one cached branch per entry point. */
static atomic_int ty_netsim_flag = -1;
#ifndef _WIN32
static pthread_once_t ty_netsim_once = PTHREAD_ONCE_INIT;
static void ty_netsim_gate_init(void) {
    const char *e = getenv("TYCHO_NET_SIM");
    atomic_store_explicit(&ty_netsim_flag, (e && *e && strcmp(e, "0") != 0) ? 1 : 0, memory_order_release);
}
static int ty_netsim_on(void) {
    int v = atomic_load_explicit(&ty_netsim_flag, memory_order_acquire);
    if (v >= 0) return v;
    (void)pthread_once(&ty_netsim_once, ty_netsim_gate_init);
    return atomic_load_explicit(&ty_netsim_flag, memory_order_acquire);
}
#else
static INIT_ONCE ty_netsim_once = INIT_ONCE_STATIC_INIT;
static BOOL CALLBACK ty_netsim_gate_init_cb(PINIT_ONCE once, PVOID p, PVOID *ctx) {
    const char *e = getenv("TYCHO_NET_SIM");
    (void)once; (void)p; (void)ctx;
    atomic_store_explicit(&ty_netsim_flag, (e && *e && strcmp(e, "0") != 0) ? 1 : 0, memory_order_release);
    return TRUE;
}
static int ty_netsim_on(void) {
    int v = atomic_load_explicit(&ty_netsim_flag, memory_order_acquire);
    if (v >= 0) return v;
    (void)InitOnceExecuteOnce(&ty_netsim_once, ty_netsim_gate_init_cb, NULL, NULL);
    return atomic_load_explicit(&ty_netsim_flag, memory_order_acquire);
}
#endif

/* Deterministic in-memory network implementation (bottom of this file). */
static tycho_int nm_listen(const char *host, tycho_int port);
static tycho_int nm_accept(tycho_int fd);
static tycho_int nm_connect(const char *host, tycho_int port);
static tycho_int nm_port_of(tycho_int fd);
static void nm_peer_addr(tycho_int fd, char *buf, size_t cap);
static tycho_int nm_write(tycho_int fd, const unsigned char *data, tycho_int len, tycho_int *status);
static void nm_read(tycho_int fd, tycho_int max, tycho_int *status, unsigned char **out, tycho_int *outlen);
static tycho_int nm_set_read_timeout(tycho_int fd, tycho_int ms);
static tycho_int nm_set_write_timeout(tycho_int fd, tycho_int ms);
static void nm_close(tycho_int fd);
static tycho_int nm_udp_bind(const char *host, tycho_int port);
static tycho_int nm_udp_send(tycho_int fd, const char *host, tycho_int port, const unsigned char *data, tycho_int len);
static void nm_udp_read_status(tycho_int fd, tycho_int max, tycho_int *status, unsigned char **out, tycho_int *outlen);
static void nm_udp_recv_from(tycho_int fd, tycho_int max, tycho_int *status, tycho_int *addr, tycho_int *port, unsigned char **out, tycho_int *outlen);
static tycho_int nm_accept_wait(tycho_int fd, tycho_int ms);
static void nm_poll_readable(const tycho_int *fds, tycho_int nfds, tycho_int ms, tycho_int *status, tycho_int **out, tycho_int *outlen);
static char *nm_resolve(const char *host);
static tycho_int nm_set_reuse_addr(tycho_int fd, tycho_int on);
static tycho_int nm_set_nodelay(tycho_int fd, tycho_int on);
static tycho_int nm_set_keepalive(tycho_int fd, tycho_int on);
static tycho_int nm_set_broadcast(tycho_int fd, tycho_int on);
static tycho_int nm_set_nonblocking(tycho_int fd, tycho_int on);
static tycho_int nm_unix_listen(const char *path);
static tycho_int nm_unix_connect(const char *path);
static char *nm_interfaces(void);

static int netx_fd_ok(tycho_int fd) { return fd >= 0 && fd <= INT_MAX; }

/* Resolve host + port to a single IPv4 endpoint via getaddrinfo. A numeric IP
 * (e.g. "127.0.0.1") resolves offline -- no DNS -- so the loopback test stays
 * hermetic; a hostname uses the system resolver. `st` is SOCK_STREAM or
 * SOCK_DGRAM so the hints match the socket we are about to make. Returns 0 and
 * fills *out on success; -1 on any failure (fail closed). */
static int resolve4(const char *host, tycho_int port, int st, struct sockaddr_in *out) {
#ifdef _WIN32
    ty_net_init();
#endif
    if (!host || port < 0 || port > 65535) return -1;
    char portstr[16];
    snprintf(portstr, sizeof portstr, "%d", (int)port);   /* port validated 0..65535 above */
    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_INET;      /* IPv4 only in v1 -- IPv6 is a demand-gated follow-up */
    hints.ai_socktype = st;
    if (getaddrinfo(host, portstr, &hints, &res) != 0 || !res) return -1;
    memcpy(out, res->ai_addr, sizeof(struct sockaddr_in));
    freeaddrinfo(res);
    return 0;
}

/* socket(AF_INET, st, 0), returning the fd or -1. Centralizes the WSAStartup
 * touch on Windows so every entry point is covered. */
static tycho_int make_sock(int st) {
#ifdef _WIN32
    ty_net_init();
#endif
    tycho_int fd = (tycho_int)socket(AF_INET, st, 0);
    return fd;   /* socket() returns -1 / INVALID_SOCKET on failure; both are < 0 as a long on POSIX */
}

/* ---- TCP ---- */

/* Create a listening TCP socket bound to host:port. Passing port 0 asks the
 * kernel for an ephemeral port (recover it with netx_port_of) -- the hermetic
 * test relies on this so it never collides with a real service. SO_REUSEADDR is
 * set so a re-run does not trip TIME_WAIT "address already in use". */
tycho_int netx_listen(const char *host, tycho_int port) {
    if (ty_netsim_on()) return nm_listen(host, port);
    struct sockaddr_in a;
    if (resolve4(host, port, SOCK_STREAM, &a) != 0) return -1;
    tycho_int fd = make_sock(SOCK_STREAM);
    if (fd < 0) return -1;
    int on = 1;
    setsockopt((int)fd, SOL_SOCKET, SO_REUSEADDR, (const void *)&on, sizeof on);
    /* SOMAXCONN, not a literal 16. The accept queue is what holds connections
     * that have completed the handshake and are waiting for accept(), and the
     * two kernels disagree about what happens when it is FULL: Linux drops the
     * SYN and the client's TCP retries a second later, so an overflow costs
     * latency; Darwin and the BSDs RESET the connection, so an overflow costs
     * the connection. A backlog of 16 therefore looked fine on Linux and made
     * every Tycho server REFUSE peers on macOS under a burst it should only
     * have delayed. Measured 2026-09-19 (FRICTION 101) with server/run.sh's own
     * abuse suite -- 64 peers stalled mid-head against 4 workers, under 12
     * busy-loops on a 12-core machine so the accept loop cannot keep the queue
     * drained: backlog 16 failed 2 of 2 runs (ECONNRESET on the 28th peer),
     * SOMAXCONN passed 2 of 2. SOMAXCONN is defined by <sys/socket.h> and by
     * <winsock2.h>, and every kernel clamps it to its own ceiling, so this asks
     * each platform for its own answer instead of encoding one platform's. */
    if (bind((int)fd, (struct sockaddr *)&a, sizeof a) != 0 ||
        listen((int)fd, SOMAXCONN) != 0) {
        TY_CLOSE((int)fd);
        return -1;
    }
    return fd;
}

static void ty_tune_stream(tycho_int fd) {
    int on = 1;
#ifdef SO_NOSIGPIPE
    setsockopt((int)fd, SOL_SOCKET, SO_NOSIGPIPE, (const void *)&on, sizeof on);
#endif
#ifdef TCP_NODELAY
    setsockopt((int)fd, IPPROTO_TCP, TCP_NODELAY, (const void *)&on, sizeof on);
#endif
    (void)on;
    (void)fd;
}

/* Accept one pending connection off a listener; returns the connected fd or -1. */
tycho_int netx_accept(tycho_int fd) {
    if (ty_netsim_on()) return nm_accept(fd);
    if (!netx_fd_ok(fd)) return -1;
    tycho_int c = (tycho_int)accept((int)fd, NULL, NULL);
    if (c >= 0) ty_tune_stream(c);
    return c;
}

/* Connect a new TCP socket to host:port; returns the connected fd or -1. */
tycho_int netx_connect(const char *host, tycho_int port) {
    if (ty_netsim_on()) return nm_connect(host, port);
    struct sockaddr_in a;
    if (resolve4(host, port, SOCK_STREAM, &a) != 0) return -1;
    tycho_int fd = make_sock(SOCK_STREAM);
    if (fd < 0) return -1;
    if (connect((int)fd, (struct sockaddr *)&a, sizeof a) != 0) {
        TY_CLOSE((int)fd);
        return -1;
    }
    ty_tune_stream(fd);
    return fd;
}

/* The local port an fd is bound to (getsockname), or -1. Lets a caller that
 * bound port 0 learn the kernel-assigned ephemeral port. */
tycho_int netx_port_of(tycho_int fd) {
    if (ty_netsim_on()) return nm_port_of(fd);
    if (!netx_fd_ok(fd)) return -1;
    struct sockaddr_in a;
    socklen_t len = sizeof a;
    if (getsockname((int)fd, (struct sockaddr *)&a, &len) != 0) return -1;
    return (tycho_int)ntohs(a.sin_port);
}

/* The PEER's address as presentation text (getpeername + inet_ntop): "127.0.0.1"
 * for IPv4, the compressed form for IPv6, "" if the fd is not connected, is a
 * family this shim does not know (AF_UNIX), or the call fails. Fail closed on the
 * empty string: core:net turns it into Err(Failed) rather than logging a lie.
 *
 * The buffer is `__thread`, not `static`: N worker TASKS are N pthreads sharing
 * one listening fd, so a single shared buffer would be a data race on the one
 * field an access log wants most (crypto_shim.c:43 sets the same precedent). The
 * caller only ever sees a copy anyway -- an extern `-> string` return is wrapped
 * in tycho_str_copy at the call site (src/tychoc.c:10482-10517), so the borrow ends
 * before the next request can overwrite it. */
const char *netx_peer_addr(tycho_int fd) {
    static __thread char buf[INET6_ADDRSTRLEN];
    buf[0] = '\0';
    if (ty_netsim_on()) { nm_peer_addr(fd, buf, sizeof buf); return buf; }
    if (!netx_fd_ok(fd)) return buf;
    struct sockaddr_storage ss;
    socklen_t len = sizeof ss;
    if (getpeername((int)fd, (struct sockaddr *)&ss, &len) != 0) return buf;
    if (ss.ss_family == AF_INET) {
        struct sockaddr_in *v4 = (struct sockaddr_in *)&ss;
        if (!inet_ntop(AF_INET, &v4->sin_addr, buf, sizeof buf)) buf[0] = '\0';
    } else if (ss.ss_family == AF_INET6) {
        struct sockaddr_in6 *v6 = (struct sockaddr_in6 *)&ss;
        if (!inet_ntop(AF_INET6, &v6->sin6_addr, buf, sizeof buf)) buf[0] = '\0';
    }
    return buf;
}

#define TY_WR_OK  1
#define TY_WR_TMO 2
#define TY_WR_ERR 3

/* Did the last failed send expire a send timeout? POSIX SO_SNDTIMEO surfaces as
 * EAGAIN/EWOULDBLOCK; Winsock reports WSAETIMEDOUT. */
static int ty_send_timed_out(void) {
#ifndef _WIN32
    return errno == EAGAIN || errno == EWOULDBLOCK;
#else
    int e = WSAGetLastError();
    return e == WSAETIMEDOUT || e == WSAEWOULDBLOCK;
#endif
}

/* Send the whole buffer, looping over short writes; returns len or -1.
 * A 0-length payload is a valid no-op that returns 0. MSG_NOSIGNAL keeps a
 * vanished peer from becoming SIGPIPE (see the top of this file). `status`
 * separates an expired SO_SNDTIMEO from a real failure, so net.write can
 * answer Err(Timeout) instead of flattening both into Failed. */
tycho_int netx_write(tycho_int fd, const unsigned char *data, tycho_int len,
                     tycho_int *status) {
    if (ty_netsim_on()) return nm_write(fd, data, len, status);
    *status = TY_WR_ERR;
    if (!netx_fd_ok(fd) || len < 0) return -1;
    tycho_int off = 0;
    while (off < len) {
        errno = 0;
        tycho_int n = (tycho_int)send((int)fd, (const char *)data + off, (size_t)(len - off), MSG_NOSIGNAL);
        if (n <= 0) {
            if (ty_send_timed_out()) *status = TY_WR_TMO;
            return -1;   /* fail closed: report the partial-send as an error */
        }
        off += n;
    }
    *status = TY_WR_OK;
    return off;
}

#define TY_RD_EOF  0
#define TY_RD_DATA 1
#define TY_RD_TMO  2
#define TY_RD_ERR  3

/* Was the last failed recv a receive-timeout rather than a real error? On POSIX
 * SO_RCVTIMEO surfaces as EAGAIN/EWOULDBLOCK; Winsock reports WSAETIMEDOUT. */
static int ty_recv_timed_out(void) {
#ifndef _WIN32
    return errno == EAGAIN || errno == EWOULDBLOCK;
#else
    return WSAGetLastError() == WSAETIMEDOUT;
#endif
}

void netx_read(tycho_int fd, tycho_int max, tycho_int *status,
               unsigned char **out, tycho_int *outlen) {
    if (ty_netsim_on()) { nm_read(fd, max, status, out, outlen); return; }
    *out = NULL;
    *outlen = 0;
    *status = TY_RD_ERR;
    if (!netx_fd_ok(fd) || max <= 0) return;
    unsigned char *buf = (unsigned char *)malloc((size_t)max);
    if (!buf) return;                       /* fail closed: empty result, never a partial read */
    errno = 0;
    tycho_int n = (tycho_int)recv((int)fd, (char *)buf, (size_t)max, 0);
    if (n == 0) { free(buf); *status = TY_RD_EOF; return; }
    if (n < 0) {
        free(buf);
        *status = ty_recv_timed_out() ? TY_RD_TMO : TY_RD_ERR;
        return;
    }
    *out = buf;
    *outlen = n;
    *status = TY_RD_DATA;
}

/* Arm a receive timeout on `fd` (SO_RCVTIMEO). After `ms` milliseconds with no
 * data, recv() fails with EAGAIN/EWOULDBLOCK and netx_read reports TY_RD_TMO,
 * which net.read turns into Err(Timeout). ms <= 0 clears the timeout (block
 * forever, the default). Returns 1 on success, 0 on failure -- fail closed, so a
 * caller that ignores the result still gets the blocking default, never a
 * silently-half-armed socket. This is what lets a keep-alive loop refuse to be
 * pinned by an idle or slow-loris peer. */
tycho_int netx_set_read_timeout(tycho_int fd, tycho_int ms) {
    if (ty_netsim_on()) return nm_set_read_timeout(fd, ms);
    if (!netx_fd_ok(fd)) return 0;
    if (ms < 0) ms = 0;
#ifndef _WIN32
    struct timeval tv;
    tv.tv_sec = (time_t)(ms / 1000);
    tv.tv_usec = (suseconds_t)((ms % 1000) * 1000);
    if (setsockopt((int)fd, SOL_SOCKET, SO_RCVTIMEO, (const void *)&tv, sizeof tv) != 0) return 0;
#else
    DWORD tv = (DWORD)ms;   /* Winsock takes a DWORD of milliseconds, not a timeval */
    if (setsockopt((int)fd, SOL_SOCKET, SO_RCVTIMEO, (const char *)&tv, sizeof tv) != 0) return 0;
#endif
    return 1;
}

/* The send-side counterpart (SO_SNDTIMEO). A send that cannot make progress for
 * `ms` milliseconds fails with EAGAIN/EWOULDBLOCK and netx_write reports
 * TY_WR_TMO, which net.write turns into Err(Timeout). ms <= 0 clears it. Same
 * fail-closed return as the receive form. */
tycho_int netx_set_write_timeout(tycho_int fd, tycho_int ms) {
    if (ty_netsim_on()) return nm_set_write_timeout(fd, ms);
    if (!netx_fd_ok(fd)) return 0;
    if (ms < 0) ms = 0;
#ifndef _WIN32
    struct timeval tv;
    tv.tv_sec = (time_t)(ms / 1000);
    tv.tv_usec = (suseconds_t)((ms % 1000) * 1000);
    if (setsockopt((int)fd, SOL_SOCKET, SO_SNDTIMEO, (const void *)&tv, sizeof tv) != 0) return 0;
#else
    DWORD tv = (DWORD)ms;
    if (setsockopt((int)fd, SOL_SOCKET, SO_SNDTIMEO, (const char *)&tv, sizeof tv) != 0) return 0;
#endif
    return 1;
}

/* Close an fd (idempotent-safe on a negative fd). */
void netx_close(tycho_int fd) {
    if (ty_netsim_on()) { nm_close(fd); return; }
    if (netx_fd_ok(fd)) TY_CLOSE((int)fd);
}

/* ---- UDP ---- */

/* Bind a UDP socket to host:port (port 0 -> ephemeral, recover with port_of);
 * returns the fd or -1. */
tycho_int netx_udp_bind(const char *host, tycho_int port) {
    if (ty_netsim_on()) return nm_udp_bind(host, port);
    struct sockaddr_in a;
    if (resolve4(host, port, SOCK_DGRAM, &a) != 0) return -1;
    tycho_int fd = make_sock(SOCK_DGRAM);
    if (fd < 0) return -1;
    int on = 1;
    setsockopt((int)fd, SOL_SOCKET, SO_REUSEADDR, (const void *)&on, sizeof on);
    if (bind((int)fd, (struct sockaddr *)&a, sizeof a) != 0) {
        TY_CLOSE((int)fd);
        return -1;
    }
    return fd;
}

/* Send one datagram to host:port; returns the byte count sent or -1. */
tycho_int netx_udp_send(tycho_int fd, const char *host, tycho_int port, const unsigned char *data, tycho_int len) {
    if (ty_netsim_on()) return nm_udp_send(fd, host, port, data, len);
    if (!netx_fd_ok(fd) || len < 0) return -1;
    struct sockaddr_in a;
    if (resolve4(host, port, SOCK_DGRAM, &a) != 0) return -1;
    tycho_int n = (tycho_int)sendto((int)fd, (const char *)data, (size_t)len, 0,
                          (struct sockaddr *)&a, sizeof a);
    return n < 0 ? -1 : n;
}

/* Receive one datagram (up to `max` bytes) with the netx_read classification:
 * TY_RD_DATA (including a legal 0-length datagram), TY_RD_TMO, or TY_RD_ERR.
 * The sender address is discarded in v1. Same out-param bytes contract. */
void netx_udp_read_status(tycho_int fd, tycho_int max, tycho_int *status,
                          unsigned char **out, tycho_int *outlen) {
    if (ty_netsim_on()) { nm_udp_read_status(fd, max, status, out, outlen); return; }
    *out = NULL;
    *outlen = 0;
    *status = TY_RD_ERR;
    if (!netx_fd_ok(fd) || max <= 0) return;
    unsigned char *buf = (unsigned char *)malloc((size_t)max);
    if (!buf) return;
    errno = 0;
    tycho_int n = (tycho_int)recvfrom((int)fd, (char *)buf, (size_t)max, 0, NULL, NULL);
    if (n < 0) {
        free(buf);
        *status = ty_recv_timed_out() ? TY_RD_TMO : TY_RD_ERR;
        return;
    }
    *out = buf;
    *outlen = n;
    *status = TY_RD_DATA;                   /* n == 0 is a real datagram */
}

/* Receive one datagram and who sent it: the netx_udp_read_status contract,
 * plus the sender's IPv4 address (host byte order) and port in *addr and
 * *port (both 0 unless the status is data). What a server needs to tell its
 * clients apart. */
void netx_udp_recv_from(tycho_int fd, tycho_int max, tycho_int *status, tycho_int *addr, tycho_int *port,
                        unsigned char **out, tycho_int *outlen) {
    if (ty_netsim_on()) { nm_udp_recv_from(fd, max, status, addr, port, out, outlen); return; }
    *out = NULL;
    *outlen = 0;
    *status = TY_RD_ERR;
    *addr = 0;
    *port = 0;
    if (!netx_fd_ok(fd) || max <= 0) return;
    unsigned char *buf = (unsigned char *)malloc((size_t)max);
    if (!buf) return;
    struct sockaddr_in from;
    socklen_t fl = sizeof from;
    memset(&from, 0, sizeof from);
    errno = 0;
    tycho_int n = (tycho_int)recvfrom((int)fd, (char *)buf, (size_t)max, 0, (struct sockaddr *)&from, &fl);
    if (n < 0) {
        free(buf);
        *status = ty_recv_timed_out() ? TY_RD_TMO : TY_RD_ERR;
        return;
    }
    if (from.sin_family == AF_INET) {
        *addr = (tycho_int)ntohl(from.sin_addr.s_addr);
        *port = (tycho_int)ntohs(from.sin_port);
    }
    *out = buf;
    *outlen = n;
    *status = TY_RD_DATA;
}

/* The sentinel form kept for compatibility: an empty result still means
 * "nothing to hand back", which cannot tell the three outcomes apart. */
void netx_udp_read(tycho_int fd, tycho_int max, unsigned char **out, tycho_int *outlen) {
    tycho_int st;
    netx_udp_read_status(fd, max, &st, out, outlen);
}

/* Wait up to `ms` for one connection. The listener is made nonblocking before
 * select so two workers woken for one arrival cannot leave the loser stuck in
 * accept. Accepted sockets are forced back to blocking mode for net.read.
 * Returns -2 on timeout, -1 on failure, or the connected fd. */
#ifndef _WIN32
#include <fcntl.h>
#include <poll.h>               /* not select(): select cannot see a listener at fd >= FD_SETSIZE */
#endif
static int ty_set_nonblocking(int fd, int on) {
#ifndef _WIN32
    int flags = fcntl(fd, F_GETFL, 0);
    if (flags < 0) return 0;
    flags = on ? flags | O_NONBLOCK : flags & ~O_NONBLOCK;
    return fcntl(fd, F_SETFL, flags) == 0;
#else
    u_long mode = on ? 1 : 0;
    return ioctlsocket((SOCKET)fd, FIONBIO, &mode) == 0;
#endif
}

/* Serialises the toggle-accept-restore window below. O_NONBLOCK lives on the
 * shared open file description, not on the caller, so two threads waiting on
 * ONE listener can interleave: A wins the connection and restores blocking
 * mode while B sits between its poll() and its accept(), and B's accept() then
 * blocks forever on a listener with nothing pending. That is not theoretical --
 * a 4-worker tycho-httpd hung on SIGTERM about 1 run in 8 (macOS 15, arm64),
 * with the stuck worker parked in __accept, because a shutdown cannot be
 * noticed by a thread inside a blocking accept.
 * ponytail: one lock for every listener in the process. accept() under it is a
 * syscall on an already-ready descriptor, so the hold is short; make it a
 * per-fd lock table if a process ever serves many busy listeners at once. */
#ifdef _WIN32
static SRWLOCK ty_accept_lk = SRWLOCK_INIT;
#define TY_ACCEPT_LOCK()   AcquireSRWLockExclusive(&ty_accept_lk)
#define TY_ACCEPT_UNLOCK() ReleaseSRWLockExclusive(&ty_accept_lk)
#else
#include <pthread.h>
static pthread_mutex_t ty_accept_mu = PTHREAD_MUTEX_INITIALIZER;
#define TY_ACCEPT_LOCK()   (void)pthread_mutex_lock(&ty_accept_mu)
#define TY_ACCEPT_UNLOCK() (void)pthread_mutex_unlock(&ty_accept_mu)
#endif

/* Wait up to `ms` for a connection, then accept it. The listener is put into
 * non-blocking mode only for the accept and put BACK on every exit path: leaving
 * it non-blocking made a later plain `net.accept` on the same listener return
 * EAGAIN at once instead of waiting. poll() replaces select() because select's
 * fd_set cannot represent a descriptor at or above FD_SETSIZE (1024) at all, so
 * a busy process could not use this call.
 *
 * The wait happens BEFORE the lock and outside it: poll() does not care about
 * O_NONBLOCK, so nothing is gained by toggling first, and holding a lock across
 * a `ms`-long wait would serialise the workers instead of the flag. */
tycho_int netx_accept_wait(tycho_int fd, tycho_int ms) {
    if (ty_netsim_on()) return nm_accept_wait(fd, ms);
    if (!netx_fd_ok(fd) || ms < 0 || ms > INT_MAX) return -1;
#ifdef _WIN32
    fd_set ready;
    FD_ZERO(&ready);
    FD_SET((SOCKET)fd, &ready);
    struct timeval tv;
    tv.tv_sec = (long)(ms / 1000);
    tv.tv_usec = (long)((ms % 1000) * 1000);
    int selected = select(0, &ready, NULL, NULL, &tv);
#else
    struct pollfd pfd;
    pfd.fd = (int)fd; pfd.events = POLLIN; pfd.revents = 0;
    int selected;
    do { selected = poll(&pfd, 1, (int)ms); } while (selected < 0 && errno == EINTR);
#endif
    if (selected == 0) return -2;
    if (selected < 0)  return -1;

    tycho_int rc;
    TY_ACCEPT_LOCK();
#ifndef _WIN32
    int was_flags = fcntl((int)fd, F_GETFL, 0);
    if (was_flags < 0) { rc = -1; goto unlock; }
#endif
    if (!ty_set_nonblocking((int)fd, 1)) { rc = -1; goto unlock; }
    rc = netx_accept(fd);
    if (rc < 0) {
#ifndef _WIN32
        if (errno == EAGAIN || errno == EWOULDBLOCK) rc = -2;
#else
        if (WSAGetLastError() == WSAEWOULDBLOCK) rc = -2;
#endif
        else rc = -1;
        goto done;
    }
    if (!ty_set_nonblocking((int)rc, 0)) { TY_CLOSE((int)rc); rc = -1; }
done:
#ifndef _WIN32
    (void)fcntl((int)fd, F_SETFL, was_flags);   /* restore the listener exactly as it was */
#else
    (void)ty_set_nonblocking((int)fd, 0);
#endif
unlock:
    TY_ACCEPT_UNLOCK();
    return rc;
}

/* ---- readiness over a SET of descriptors ---- */

/* poll(2), not select(2): select's fd_set cannot represent a descriptor at or
 * above FD_SETSIZE (1024), which is the ceiling netx_accept_wait above was
 * rewritten to escape. A readiness call over a SET is exactly where that
 * ceiling bites -- a server holding a thousand keep-alive peers is the case
 * this exists for -- so reintroducing it here would undo that work. */
#define TY_PL_READY 0
#define TY_PL_TMO   1
#define TY_PL_ERR   2
#define TY_PL_MAX   1048576     /* refuse an absurd n rather than malloc it */

#ifdef _WIN32
typedef WSAPOLLFD ty_pollfd;
#define TY_POLL_IN   POLLRDNORM
static int ty_poll(ty_pollfd *p, tycho_int n, int ms) { return WSAPoll(p, (ULONG)n, ms); }
#else
typedef struct pollfd ty_pollfd;
#define TY_POLL_IN   POLLIN
static int ty_poll(ty_pollfd *p, tycho_int n, int ms) { return poll(p, (nfds_t)n, ms); }
#endif

/* Which of `fds` can be read without blocking, waiting at most `ms` for the
 * first. Writes the READY SUBSET (a fresh malloc'd buffer the caller's runtime
 * copies and frees) and one of TY_PL_*.
 *
 * A peer that closed counts as ready: POLLHUP/POLLERR mean the next recv
 * returns 0 or fails at once, which is an answer the caller needs, not a wait.
 * POLLNVAL is the opposite -- it means the caller handed over a descriptor that
 * is not open, so the whole call fails closed rather than naming it ready and
 * sending the caller into a recv on a stranger's fd.
 *
 * Fail closed on an empty set, a negative fd anywhere in it, or a negative
 * timeout: each is a caller bug, and returning "timed out" for any of them
 * turns it into a silent spin. */
void netx_poll_readable(const tycho_int *fds, tycho_int nfds, tycho_int ms,
                        tycho_int *status, tycho_int **out, tycho_int *outlen) {
    if (ty_netsim_on()) { nm_poll_readable(fds, nfds, ms, status, out, outlen); return; }
    *out = NULL;
    *outlen = 0;
    *status = TY_PL_ERR;
    if (!fds || nfds <= 0 || nfds > TY_PL_MAX || ms < 0 || ms > INT_MAX) return;
    for (tycho_int i = 0; i < nfds; i++) if (!netx_fd_ok(fds[i])) return;

    ty_pollfd *pf = (ty_pollfd *)calloc((size_t)nfds, sizeof *pf);
    if (!pf) return;
    for (tycho_int i = 0; i < nfds; i++) {
        pf[i].fd = (int)fds[i];
        pf[i].events = TY_POLL_IN;
        pf[i].revents = 0;
    }
    int r;
    do { r = ty_poll(pf, nfds, (int)ms); } while (r < 0 && errno == EINTR);
    if (r < 0)  { free(pf); return; }
    if (r == 0) { free(pf); *status = TY_PL_TMO; return; }

    tycho_int *res = (tycho_int *)malloc((size_t)nfds * sizeof *res);
    if (!res) { free(pf); return; }
    tycho_int k = 0;
    for (tycho_int i = 0; i < nfds; i++) {
        if (pf[i].revents & POLLNVAL) { free(pf); free(res); return; }
        if (pf[i].revents & (TY_POLL_IN | POLLHUP | POLLERR)) res[k++] = fds[i];
    }
    free(pf);
    if (k == 0) { free(res); *status = TY_PL_TMO; return; }   /* woken by nothing we asked for */
    *out = res;
    *outlen = k;
    *status = TY_PL_READY;
}

/* ---- DNS and socket options ---- */
static __thread char *g_resolve = NULL;
static __thread size_t g_resolve_cap = 0;

char *netx_resolve(const char *host) {
    if (ty_netsim_on()) return nm_resolve(host);
#ifdef _WIN32
    ty_net_init();
#endif
    struct addrinfo hints;
    memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    struct addrinfo *res = NULL;
    if (getaddrinfo(host, NULL, &hints, &res) != 0 || !res) return NULL;
    size_t len = 0;
    if (g_resolve_cap < 256) {
        char *p = realloc(g_resolve, 256);
        if (!p) { freeaddrinfo(res); return NULL; }
        g_resolve = p;
        g_resolve_cap = 256;
    }
    g_resolve[0] = 0;
    int seen = 0;
    for (struct addrinfo *ai = res; ai; ai = ai->ai_next) {
        char hb[1024];
        if (getnameinfo(ai->ai_addr, (socklen_t)ai->ai_addrlen, hb, sizeof hb,
                        NULL, 0, NI_NUMERICHOST) != 0) continue;
        size_t n = strlen(hb);
        size_t need = len + n + 2;
        if (need > g_resolve_cap) {
            size_t cap = g_resolve_cap;
            while (cap < need) cap *= 2;
            char *p = realloc(g_resolve, cap);
            if (!p) { freeaddrinfo(res); return NULL; }
            g_resolve = p;
            g_resolve_cap = cap;
        }
        if (seen) g_resolve[len++] = '\n';
        memcpy(g_resolve + len, hb, n);
        len += n;
        g_resolve[len] = 0;
        seen = 1;
    }
    freeaddrinfo(res);
    if (!seen) return NULL;
    return g_resolve;
}

tycho_int netx_set_reuse_addr(tycho_int fd, tycho_int on) {
    if (ty_netsim_on()) return nm_set_reuse_addr(fd, on);
    int v = on ? 1 : 0;
    return setsockopt((int)fd, SOL_SOCKET, SO_REUSEADDR, (const char *)&v, sizeof v) == 0 ? 1 : 0;
}

tycho_int netx_set_nodelay(tycho_int fd, tycho_int on) {
    if (ty_netsim_on()) return nm_set_nodelay(fd, on);
    int v = on ? 1 : 0;
    return setsockopt((int)fd, IPPROTO_TCP, TCP_NODELAY, (const char *)&v, sizeof v) == 0 ? 1 : 0;
}

tycho_int netx_set_keepalive(tycho_int fd, tycho_int on) {
    if (ty_netsim_on()) return nm_set_keepalive(fd, on);
    int v = on ? 1 : 0;
    return setsockopt((int)fd, SOL_SOCKET, SO_KEEPALIVE, (const char *)&v, sizeof v) == 0 ? 1 : 0;
}

tycho_int netx_set_broadcast(tycho_int fd, tycho_int on) {
    if (ty_netsim_on()) return nm_set_broadcast(fd, on);
    int v = on ? 1 : 0;
    return setsockopt((int)fd, SOL_SOCKET, SO_BROADCAST, (const char *)&v, sizeof v) == 0 ? 1 : 0;
}

tycho_int netx_set_nonblocking(tycho_int fd, tycho_int on) {
    if (ty_netsim_on()) return nm_set_nonblocking(fd, on);
#ifdef _WIN32
    u_long mode = on ? 1 : 0;
    return ioctlsocket((SOCKET)fd, FIONBIO, &mode) == 0 ? 1 : 0;
#else
    int flags = fcntl((int)fd, F_GETFL, 0);
    if (flags < 0) return 0;
    if (on) flags |= O_NONBLOCK;
    else flags &= ~O_NONBLOCK;
    return fcntl((int)fd, F_SETFL, flags) == 0 ? 1 : 0;
#endif
}

/* ---- Unix-domain sockets (POSIX only) ---- */
#ifndef _WIN32
#include <sys/un.h>
tycho_int netx_unix_listen(const char *path) {
    if (ty_netsim_on()) return nm_unix_listen(path);
    if (strlen(path) >= sizeof(((struct sockaddr_un *)0)->sun_path)) return -1;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct sockaddr_un a;
    memset(&a, 0, sizeof a);
    a.sun_family = AF_UNIX;
    strncpy(a.sun_path, path, sizeof a.sun_path - 1);
    if (bind(fd, (struct sockaddr *)&a, sizeof a) != 0 ||
        listen(fd, 16) != 0) { close(fd); return -1; }
    return fd;
}
tycho_int netx_unix_connect(const char *path) {
    if (ty_netsim_on()) return nm_unix_connect(path);
    if (strlen(path) >= sizeof(((struct sockaddr_un *)0)->sun_path)) return -1;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct sockaddr_un a;
    memset(&a, 0, sizeof a);
    a.sun_family = AF_UNIX;
    strncpy(a.sun_path, path, sizeof a.sun_path - 1);
    if (connect(fd, (struct sockaddr *)&a, sizeof a) != 0) { close(fd); return -1; }
    return fd;
}
#else
tycho_int netx_unix_listen(const char *path) {
    if (ty_netsim_on()) return nm_unix_listen(path);
    (void)path; return -1;
}
tycho_int netx_unix_connect(const char *path) {
    if (ty_netsim_on()) return nm_unix_connect(path);
    (void)path; return -1;
}
#endif

/* ---- interface enumeration (POSIX getifaddrs; Windows unsupported) ---- */
#ifndef _WIN32
#include <ifaddrs.h>
char *netx_interfaces(void) {
    if (ty_netsim_on()) return nm_interfaces();
    struct ifaddrs *ifs = NULL;
    if (getifaddrs(&ifs) != 0) return NULL;
    static __thread char *buf = NULL;
    static __thread size_t cap = 0;
    size_t len = 0;
    if (cap < 256) { buf = realloc(buf, 256); cap = 256; }
    if (!buf) { freeifaddrs(ifs); return NULL; }
    buf[0] = 0;
    for (struct ifaddrs *p = ifs; p; p = p->ifa_next) {
        if (!p->ifa_addr) continue;
        int fam = p->ifa_addr->sa_family;
        if (fam != AF_INET && fam != AF_INET6) continue;
        char host[1024];
        if (getnameinfo(p->ifa_addr,
                        fam == AF_INET ? sizeof(struct sockaddr_in) : sizeof(struct sockaddr_in6),
                        host, sizeof host, NULL, 0, NI_NUMERICHOST) != 0) continue;
        size_t need = len + strlen(p->ifa_name) + strlen(host) + 3;
        if (need > cap) { size_t n = cap; while (n < need) n *= 2; char *q = realloc(buf, n); if (!q) break; buf = q; cap = n; }
        if (len) buf[len++] = '\n';
        len += (size_t)sprintf(buf + len, "%s|%s", p->ifa_name, host);
    }
    freeifaddrs(ifs);
    return buf;
}
#else
char *netx_interfaces(void) {
    if (ty_netsim_on()) return nm_interfaces();
    return NULL;
}
#endif

/* ---- deterministic in-memory network service (TYCHO_NET_SIM=1) ----
 * Every core:net entry point branches here before touching an OS socket. State
 * lives in this process only: deterministic fd numbers and ephemeral ports,
 * FIFO stream buffers with EOF/timeouts, listener accept queues, UDP datagram
 * queues keyed by IPv4 host/port, fixed numeric/localhost resolve and one
 * fixed loopback interface. Blocking calls wait on one global mutex/condvar so
 * Tycho tasks (OS threads) can act as clients and servers. Every buffer, queue,
 * socket count and timeout is bounded; unsupported or exhausted operations fail
 * closed with the ordinary -1/error-status return. Semantics are documented in
 * docs/debugging.md. */
#define NM_FD_BASE 1000
#define NM_MAX_SOCKS 4096
#define NM_STREAM_CAP (1024 * 1024)
#define NM_GLOBAL_BYTES_CAP (32 * 1024 * 1024)
#define NM_UDP_DGRAMS_CAP 1024
#define NM_UDP_BYTES_CAP (4 * 1024 * 1024)
#define NM_UDP_DGRAM_MAX 65507
#define NM_ACCEPT_BACKLOG 128
#define NM_EPHEMERAL_LO 49152
#define NM_EPHEMERAL_HI 65535
#define NM_UNIX_PATH_MAX 108
#define NM_LINE_CAP 128

enum {
    NM_KIND_FREE = 0,
    NM_KIND_TCP_LISTEN,
    NM_KIND_UNIX_LISTEN,
    NM_KIND_STREAM,
    NM_KIND_UNIX_STREAM,
    NM_KIND_UDP
};

typedef struct NmBuf {
    unsigned char *data;
    size_t len;
    size_t off;
    size_t cap;
} NmBuf;

typedef struct NmDgram {
    unsigned char *data;
    size_t len;
    uint32_t addr;
    uint16_t port;
    struct NmDgram *next;
} NmDgram;

typedef struct NmSock {
    int kind;
    int closed;
    int fd;
    uint32_t addr;
    uint16_t port;
    uint32_t peer_addr;
    uint16_t peer_port;
    int peer;
    int peer_closed;
    NmBuf rx;
    int read_timeout_ms;
    int write_timeout_ms;
    int nonblock;
    int reuse_addr;
    int nodelay;
    int keepalive;
    int broadcast;
    int *acceptq;
    int accept_len;
    int accept_cap;
    char *path;
    NmDgram *dg_head;
    NmDgram *dg_tail;
    int dg_count;
    size_t dg_bytes;
} NmSock;

static NmSock *nm_socks[NM_MAX_SOCKS];
static int nm_next_sock = 0;
static size_t nm_queued_bytes = 0;
static unsigned int nm_next_ephemeral = NM_EPHEMERAL_LO;
static int nm_cleanup_registered = 0;

#ifdef _WIN32
static SRWLOCK nm_srw = SRWLOCK_INIT;
static CONDITION_VARIABLE nm_cv = CONDITION_VARIABLE_INIT;
static void nm_lock(void) { AcquireSRWLockExclusive(&nm_srw); }
static void nm_unlock(void) { ReleaseSRWLockExclusive(&nm_srw); }
static void nm_broadcast(void) { WakeAllConditionVariable(&nm_cv); }
static void nm_wait(void) { SleepConditionVariableSRW(&nm_cv, &nm_srw, INFINITE, 0); }
static unsigned long long nm_now_ms(void) { return (unsigned long long)GetTickCount64(); }
static void nm_wait_until_ms(unsigned long long deadline) {
    unsigned long long now = nm_now_ms();
    if (deadline <= now) return;
    unsigned long long rem = deadline - now;
    DWORD ms = rem > 0x7fffffffULL ? 0x7fffffffUL : (DWORD)rem;
    (void)SleepConditionVariableSRW(&nm_cv, &nm_srw, ms, 0);
}
#else
static pthread_mutex_t nm_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t nm_cv = PTHREAD_COND_INITIALIZER;
static void nm_lock(void) { (void)pthread_mutex_lock(&nm_mu); }
static void nm_unlock(void) { (void)pthread_mutex_unlock(&nm_mu); }
static void nm_broadcast(void) { (void)pthread_cond_broadcast(&nm_cv); }
static void nm_wait(void) { (void)pthread_cond_wait(&nm_cv, &nm_mu); }
static unsigned long long nm_now_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_REALTIME, &ts) != 0) return 0;
    return (unsigned long long)ts.tv_sec * 1000ULL + (unsigned long long)(ts.tv_nsec / 1000000L);
}
static void nm_wait_until_ms(unsigned long long deadline) {
    struct timespec ts;
    ts.tv_sec = (time_t)(deadline / 1000ULL);
    ts.tv_nsec = (long)((deadline % 1000ULL) * 1000000ULL);
    (void)pthread_cond_timedwait(&nm_cv, &nm_mu, &ts);
}
#endif

static void nm_buf_clear(NmBuf *b) {
    if (b->len <= nm_queued_bytes) nm_queued_bytes -= b->len;
    else nm_queued_bytes = 0;
    free(b->data);
    b->data = NULL;
    b->len = 0;
    b->off = 0;
    b->cap = 0;
}

static size_t nm_buf_append(NmBuf *b, const unsigned char *src, size_t n) {
    if (n == 0) return 0;
    if (b->len + n > NM_STREAM_CAP) return 0;
    if (b->off > 0 && b->off + b->len + n > b->cap) {
        if (b->len > 0) memmove(b->data, b->data + b->off, b->len);
        b->off = 0;
    }
    size_t need = b->len + n;
    if (need > b->cap) {
        size_t cap = b->cap ? b->cap : 256;
        while (cap < need) {
            if (cap > NM_STREAM_CAP / 2) { cap = NM_STREAM_CAP; break; }
            cap *= 2;
        }
        unsigned char *p = (unsigned char *)realloc(b->data, cap);
        if (!p) return 0;
        b->data = p;
        b->cap = cap;
    }
    memcpy(b->data + b->off + b->len, src, n);
    b->len += n;
    return n;
}

static void nm_dgram_clear(NmSock *s) {
    NmDgram *d = s->dg_head;
    while (d) {
        NmDgram *next = d->next;
        if (d->len <= nm_queued_bytes) nm_queued_bytes -= d->len;
        else nm_queued_bytes = 0;
        free(d->data);
        free(d);
        d = next;
    }
    s->dg_head = NULL;
    s->dg_tail = NULL;
    s->dg_count = 0;
    s->dg_bytes = 0;
}

static void nm_close_locked(NmSock *s) {
    if (!s || s->closed) return;
    s->closed = 1;
    if (s->kind == NM_KIND_STREAM || s->kind == NM_KIND_UNIX_STREAM) {
        if (s->peer >= 0 && s->peer < nm_next_sock) {
            NmSock *p = nm_socks[s->peer];
            if (p) {
                p->peer_closed = 1;
                p->peer = -1;
            }
        }
        s->peer = -1;
    } else if (s->kind == NM_KIND_TCP_LISTEN || s->kind == NM_KIND_UNIX_LISTEN) {
        for (int i = 0; i < s->accept_len; i++) {
            int idx = s->acceptq[i];
            if (idx >= 0 && idx < nm_next_sock) {
                NmSock *p = nm_socks[idx];
                if (p && !p->closed) nm_close_locked(p);
            }
        }
        free(s->acceptq);
        s->acceptq = NULL;
        s->accept_len = 0;
        s->accept_cap = 0;
    }
    nm_buf_clear(&s->rx);
    nm_dgram_clear(s);
    free(s->path);
    s->path = NULL;
}

static void nm_cleanup(void) {
    nm_lock();
    for (int i = 0; i < nm_next_sock && i < NM_MAX_SOCKS; i++) {
        NmSock *s = nm_socks[i];
        if (!s) continue;
        if (!s->closed) nm_close_locked(s);
        nm_buf_clear(&s->rx);
        nm_dgram_clear(s);
        free(s->acceptq);
        free(s->path);
        free(s);
        nm_socks[i] = NULL;
    }
    nm_next_sock = 0;
    nm_queued_bytes = 0;
    nm_next_ephemeral = NM_EPHEMERAL_LO;
    nm_unlock();
}

static void nm_register_cleanup(void) {
    if (nm_cleanup_registered) return;
    nm_cleanup_registered = 1;
    (void)atexit(nm_cleanup);
}

static int nm_idx_of(tycho_int fd) {
    if (fd < NM_FD_BASE || fd > (tycho_int)INT_MAX) return -1;
    long idx = (long)(fd - NM_FD_BASE);
    if (idx < 0 || idx >= nm_next_sock || idx >= NM_MAX_SOCKS) return -1;
    return (int)idx;
}

static NmSock *nm_sock(tycho_int fd) {
    int idx = nm_idx_of(fd);
    if (idx < 0) return NULL;
    NmSock *s = nm_socks[idx];
    if (!s || s->closed) return NULL;
    return s;
}

static NmSock *nm_new_sock_locked(int kind, int *out_idx) {
    if (nm_next_sock >= NM_MAX_SOCKS) return NULL;
    NmSock *s = (NmSock *)calloc(1, sizeof *s);
    if (!s) return NULL;
    int idx = nm_next_sock++;
    s->kind = kind;
    s->fd = NM_FD_BASE + idx;
    s->peer = -1;
    nm_socks[idx] = s;
    nm_register_cleanup();
    if (out_idx) *out_idx = idx;
    return s;
}

static int nm_make_pair_locked(int kind, int *a_idx, int *b_idx) {
    if (nm_next_sock + 2 > NM_MAX_SOCKS) return 0;
    NmSock *a = (NmSock *)calloc(1, sizeof *a);
    if (!a) return 0;
    NmSock *b = (NmSock *)calloc(1, sizeof *b);
    if (!b) { free(a); return 0; }
    int ia = nm_next_sock++;
    int ib = nm_next_sock++;
    a->kind = kind;
    b->kind = kind;
    a->fd = NM_FD_BASE + ia;
    b->fd = NM_FD_BASE + ib;
    a->peer = ib;
    b->peer = ia;
    nm_socks[ia] = a;
    nm_socks[ib] = b;
    nm_register_cleanup();
    *a_idx = ia;
    *b_idx = ib;
    return 1;
}

static int nm_parse_host(const char *host, uint32_t *out) {
    if (!host || !*host) return 0;
    if (strcmp(host, "localhost") == 0) {
        *out = 0x7f000001u;
        return 1;
    }
    struct in_addr a;
    if (inet_pton(AF_INET, host, &a) != 1) return 0;
    *out = (uint32_t)ntohl(a.s_addr);
    return 1;
}

static int nm_addr_match(uint32_t bind_addr, uint32_t dst_addr) {
    return bind_addr == 0u || bind_addr == dst_addr;
}

static int nm_port_valid(tycho_int port) {
    return port >= 0 && port <= 65535;
}

static int nm_tcp_port_conflict(uint32_t addr, uint16_t port) {
    for (int i = 0; i < nm_next_sock; i++) {
        NmSock *s = nm_socks[i];
        if (!s || s->closed || s->kind != NM_KIND_TCP_LISTEN) continue;
        if (s->port != port) continue;
        if (s->addr == 0u || addr == 0u || s->addr == addr) return 1;
    }
    return 0;
}

static int nm_udp_port_conflict(uint32_t addr, uint16_t port) {
    for (int i = 0; i < nm_next_sock; i++) {
        NmSock *s = nm_socks[i];
        if (!s || s->closed || s->kind != NM_KIND_UDP) continue;
        if (s->port != port) continue;
        if (s->addr == 0u || addr == 0u || s->addr == addr) return 1;
    }
    return 0;
}

static int nm_ephemeral_in_use(int tcp, uint16_t port) {
    for (int i = 0; i < nm_next_sock; i++) {
        NmSock *s = nm_socks[i];
        if (!s || s->closed || s->port != port) continue;
        if (tcp) {
            if (s->kind == NM_KIND_TCP_LISTEN || s->kind == NM_KIND_STREAM) return 1;
        } else {
            if (s->kind == NM_KIND_UDP) return 1;
        }
    }
    return 0;
}

static uint16_t nm_ephemeral_take(int tcp) {
    int span = NM_EPHEMERAL_HI - NM_EPHEMERAL_LO + 1;
    for (int i = 0; i < span; i++) {
        unsigned int v = nm_next_ephemeral;
        if (nm_next_ephemeral >= (unsigned int)NM_EPHEMERAL_HI) nm_next_ephemeral = NM_EPHEMERAL_LO;
        else nm_next_ephemeral++;
        if (v != 0 && !nm_ephemeral_in_use(tcp, (uint16_t)v)) return (uint16_t)v;
    }
    return 0;
}

static int nm_accept_reserve(NmSock *l) {
    if (l->accept_len >= NM_ACCEPT_BACKLOG) return 0;
    if (l->accept_len < l->accept_cap) return 1;
    int ncap = l->accept_cap ? l->accept_cap * 2 : 8;
    if (ncap > NM_ACCEPT_BACKLOG) ncap = NM_ACCEPT_BACKLOG;
    int *q = (int *)realloc(l->acceptq, (size_t)ncap * sizeof *q);
    if (!q) return 0;
    l->acceptq = q;
    l->accept_cap = ncap;
    return 1;
}

static void nm_accept_enqueue(NmSock *l, int idx) {
    l->acceptq[l->accept_len++] = idx;
}

static int nm_accept_pop(NmSock *l) {
    if (l->accept_len <= 0) return -1;
    int idx = l->acceptq[0];
    if (l->accept_len > 1) {
        memmove(l->acceptq, l->acceptq + 1, (size_t)(l->accept_len - 1) * sizeof *l->acceptq);
    }
    l->accept_len--;
    return idx;
}

static int nm_listener_find(uint32_t addr, uint16_t port) {
    int wild = -1;
    for (int i = 0; i < nm_next_sock; i++) {
        NmSock *s = nm_socks[i];
        if (!s || s->closed || s->kind != NM_KIND_TCP_LISTEN) continue;
        if (s->port != port) continue;
        if (s->addr == addr) return i;
        if (s->addr == 0u && wild < 0) wild = i;
    }
    return wild;
}

static int nm_unix_listener_find(const char *path) {
    for (int i = 0; i < nm_next_sock; i++) {
        NmSock *s = nm_socks[i];
        if (!s || s->closed || s->kind != NM_KIND_UNIX_LISTEN || !s->path) continue;
        if (strcmp(s->path, path) == 0) return i;
    }
    return -1;
}

static void nm_format_ipv4(uint32_t addr, char *buf, size_t cap) {
    if (!buf || cap == 0) return;
    (void)snprintf(buf, cap, "%u.%u.%u.%u",
                   (unsigned)((addr >> 24) & 255u),
                   (unsigned)((addr >> 16) & 255u),
                   (unsigned)((addr >> 8) & 255u),
                   (unsigned)(addr & 255u));
}

static int nm_is_stream(const NmSock *s) {
    return s->kind == NM_KIND_STREAM || s->kind == NM_KIND_UNIX_STREAM;
}

static int nm_is_listener(const NmSock *s) {
    return s->kind == NM_KIND_TCP_LISTEN || s->kind == NM_KIND_UNIX_LISTEN;
}

static tycho_int nm_listen(const char *host, tycho_int port) {
    if (!host || !nm_port_valid(port)) return -1;
    uint32_t addr = 0;
    if (!nm_parse_host(host, &addr)) return -1;
    nm_lock();
    uint16_t p = 0;
    if (port == 0) {
        p = nm_ephemeral_take(1);
        if (p == 0) { nm_unlock(); return -1; }
    } else {
        p = (uint16_t)port;
        if (nm_tcp_port_conflict(addr, p)) { nm_unlock(); return -1; }
    }
    int idx = -1;
    NmSock *s = nm_new_sock_locked(NM_KIND_TCP_LISTEN, &idx);
    if (!s) { nm_unlock(); return -1; }
    s->addr = addr;
    s->port = p;
    nm_unlock();
    return (tycho_int)NM_FD_BASE + idx;
}

static tycho_int nm_connect(const char *host, tycho_int port) {
    if (!host || !nm_port_valid(port)) return -1;
    uint32_t addr = 0;
    if (!nm_parse_host(host, &addr)) return -1;
    nm_lock();
    int li = nm_listener_find(addr, (uint16_t)port);
    if (li < 0) { nm_unlock(); return -1; }
    NmSock *l = nm_socks[li];
    if (l->accept_len >= NM_ACCEPT_BACKLOG || !nm_accept_reserve(l)) {
        nm_unlock();
        return -1;
    }
    uint16_t cport = nm_ephemeral_take(1);
    if (cport == 0) { nm_unlock(); return -1; }
    int ci = -1, si = -1;
    if (!nm_make_pair_locked(NM_KIND_STREAM, &ci, &si)) { nm_unlock(); return -1; }
    NmSock *c = nm_socks[ci];
    NmSock *sv = nm_socks[si];
    c->addr = 0x7f000001u;
    c->port = cport;
    c->peer_addr = addr;
    c->peer_port = (uint16_t)port;
    sv->addr = (l->addr == 0u) ? addr : l->addr;
    sv->port = l->port;
    sv->peer_addr = c->addr;
    sv->peer_port = c->port;
    nm_accept_enqueue(l, si);
    nm_broadcast();
    nm_unlock();
    return (tycho_int)c->fd;
}

static tycho_int nm_accept_wait(tycho_int fd, tycho_int ms) {
    if (ms < 0 || ms > INT_MAX) return -1;
    nm_lock();
    NmSock *s = nm_sock(fd);
    if (!s || !nm_is_listener(s)) { nm_unlock(); return -1; }
    unsigned long long deadline = nm_now_ms() + (unsigned long long)ms;
    for (;;) {
        if (s->closed) { nm_unlock(); return -1; }
        if (s->accept_len > 0) {
            int idx = nm_accept_pop(s);
            NmSock *p = (idx >= 0 && idx < nm_next_sock) ? nm_socks[idx] : NULL;
            tycho_int r = (p && !p->closed) ? (tycho_int)p->fd : -1;
            nm_unlock();
            return r;
        }
        if (ms == 0) { nm_unlock(); return -2; }
        if (nm_now_ms() >= deadline) { nm_unlock(); return -2; }
        nm_wait_until_ms(deadline);
    }
}

static tycho_int nm_accept(tycho_int fd) {
    nm_lock();
    NmSock *s = nm_sock(fd);
    if (!s || !nm_is_listener(s)) { nm_unlock(); return -1; }
    unsigned long long start = nm_now_ms();
    for (;;) {
        if (s->closed) { nm_unlock(); return -1; }
        if (s->accept_len > 0) {
            int idx = nm_accept_pop(s);
            NmSock *p = (idx >= 0 && idx < nm_next_sock) ? nm_socks[idx] : NULL;
            tycho_int r = (p && !p->closed) ? (tycho_int)p->fd : -1;
            nm_unlock();
            return r;
        }
        if (s->nonblock) { nm_unlock(); return -1; }
        if (s->read_timeout_ms > 0) {
            unsigned long long deadline = start + (unsigned long long)s->read_timeout_ms;
            if (nm_now_ms() >= deadline) { nm_unlock(); return -1; }
            nm_wait_until_ms(deadline);
        } else {
            nm_wait();
        }
    }
}

static tycho_int nm_port_of(tycho_int fd) {
    nm_lock();
    NmSock *s = nm_sock(fd);
    tycho_int r = -1;
    if (s && (s->kind == NM_KIND_TCP_LISTEN || s->kind == NM_KIND_STREAM || s->kind == NM_KIND_UDP)) {
        r = (tycho_int)s->port;
    }
    nm_unlock();
    return r;
}

static void nm_peer_addr(tycho_int fd, char *buf, size_t cap) {
    if (buf && cap > 0) buf[0] = '\0';
    nm_lock();
    NmSock *s = nm_sock(fd);
    if (s && s->kind == NM_KIND_STREAM && s->peer_port != 0 && buf && cap > 0) {
        nm_format_ipv4(s->peer_addr, buf, cap);
    }
    nm_unlock();
}

static tycho_int nm_write(tycho_int fd, const unsigned char *data, tycho_int len, tycho_int *status) {
    *status = TY_WR_ERR;
    if (len < 0) return -1;
    nm_lock();
    NmSock *s = nm_sock(fd);
    if (!s) { nm_unlock(); return -1; }
    if (len == 0) { *status = TY_WR_OK; nm_unlock(); return 0; }
    if (!nm_is_stream(s) || !data) { nm_unlock(); return -1; }
    unsigned long long start = nm_now_ms();
    tycho_int off = 0;
    while (off < len) {
        if (s->closed) { nm_unlock(); return -1; }
        NmSock *peer = (s->peer >= 0 && s->peer < nm_next_sock) ? nm_socks[s->peer] : NULL;
        if (!peer || peer->closed || s->peer_closed || peer->kind != s->kind) {
            nm_unlock();
            return -1;
        }
        size_t remaining = (size_t)(len - off);
        size_t per_sock = peer->rx.len < NM_STREAM_CAP ? (NM_STREAM_CAP - peer->rx.len) : 0;
        size_t glob = nm_queued_bytes < NM_GLOBAL_BYTES_CAP ? (NM_GLOBAL_BYTES_CAP - nm_queued_bytes) : 0;
        size_t free_n = per_sock < glob ? per_sock : glob;
        if (free_n == 0) {
            if (s->nonblock) { nm_unlock(); *status = TY_WR_TMO; return -1; }
            if (s->write_timeout_ms > 0) {
                unsigned long long deadline = start + (unsigned long long)s->write_timeout_ms;
                if (nm_now_ms() >= deadline) { nm_unlock(); *status = TY_WR_TMO; return -1; }
                nm_wait_until_ms(deadline);
            } else {
                nm_wait();
            }
            continue;
        }
        size_t chunk = remaining < free_n ? remaining : free_n;
        size_t appended = nm_buf_append(&peer->rx, data + off, chunk);
        if (appended == 0) { nm_unlock(); return -1; }
        off += (tycho_int)appended;
        nm_queued_bytes += appended;
        nm_broadcast();
    }
    *status = TY_WR_OK;
    nm_unlock();
    return off;
}

static void nm_read(tycho_int fd, tycho_int max, tycho_int *status,
                    unsigned char **out, tycho_int *outlen) {
    *out = NULL;
    *outlen = 0;
    *status = TY_RD_ERR;
    if (!netx_fd_ok(fd) || max <= 0) return;
    unsigned char *buf = (unsigned char *)malloc((size_t)max);
    if (!buf) return;
    nm_lock();
    NmSock *s = nm_sock(fd);
    if (!s || !nm_is_stream(s)) { nm_unlock(); free(buf); return; }
    unsigned long long start = nm_now_ms();
    for (;;) {
        if (s->closed) { nm_unlock(); free(buf); return; }
        if (s->rx.len > 0) {
            size_t take = s->rx.len < (size_t)max ? s->rx.len : (size_t)max;
            memcpy(buf, s->rx.data + s->rx.off, take);
            s->rx.off += take;
            s->rx.len -= take;
            if (s->rx.len == 0) s->rx.off = 0;
            if (take <= nm_queued_bytes) nm_queued_bytes -= take;
            else nm_queued_bytes = 0;
            nm_broadcast();
            nm_unlock();
            *out = buf;
            *outlen = (tycho_int)take;
            *status = TY_RD_DATA;
            return;
        }
        if (s->peer_closed || s->peer < 0) {
            nm_unlock();
            free(buf);
            *status = TY_RD_EOF;
            return;
        }
        if (s->nonblock) {
            nm_unlock();
            free(buf);
            *status = TY_RD_TMO;
            return;
        }
        if (s->read_timeout_ms > 0) {
            unsigned long long deadline = start + (unsigned long long)s->read_timeout_ms;
            if (nm_now_ms() >= deadline) {
                nm_unlock();
                free(buf);
                *status = TY_RD_TMO;
                return;
            }
            nm_wait_until_ms(deadline);
        } else {
            nm_wait();
        }
    }
}

static tycho_int nm_set_read_timeout(tycho_int fd, tycho_int ms) {
    if (ms < 0) ms = 0;
    if (ms > INT_MAX) ms = INT_MAX;
    nm_lock();
    NmSock *s = nm_sock(fd);
    tycho_int ok = 0;
    if (s) {
        s->read_timeout_ms = (int)ms;
        ok = 1;
        nm_broadcast();
    }
    nm_unlock();
    return ok;
}

static tycho_int nm_set_write_timeout(tycho_int fd, tycho_int ms) {
    if (ms < 0) ms = 0;
    if (ms > INT_MAX) ms = INT_MAX;
    nm_lock();
    NmSock *s = nm_sock(fd);
    tycho_int ok = 0;
    if (s) {
        s->write_timeout_ms = (int)ms;
        ok = 1;
        nm_broadcast();
    }
    nm_unlock();
    return ok;
}

static void nm_close(tycho_int fd) {
    nm_lock();
    NmSock *s = nm_sock(fd);
    if (s) {
        nm_close_locked(s);
        nm_broadcast();
    }
    nm_unlock();
}

static tycho_int nm_udp_bind(const char *host, tycho_int port) {
    if (!host || !nm_port_valid(port)) return -1;
    uint32_t addr = 0;
    if (!nm_parse_host(host, &addr)) return -1;
    nm_lock();
    uint16_t p = 0;
    if (port == 0) {
        p = nm_ephemeral_take(0);
        if (p == 0) { nm_unlock(); return -1; }
    } else {
        p = (uint16_t)port;
        if (nm_udp_port_conflict(addr, p)) { nm_unlock(); return -1; }
    }
    int idx = -1;
    NmSock *s = nm_new_sock_locked(NM_KIND_UDP, &idx);
    if (!s) { nm_unlock(); return -1; }
    s->addr = addr;
    s->port = p;
    nm_unlock();
    return (tycho_int)NM_FD_BASE + idx;
}

static tycho_int nm_udp_send(tycho_int fd, const char *host, tycho_int port,
                             const unsigned char *data, tycho_int len) {
    if (len < 0 || len > NM_UDP_DGRAM_MAX) return -1;
    if (len > 0 && !data) return -1;
    if (!host || !nm_port_valid(port)) return -1;
    uint32_t dst = 0;
    if (!nm_parse_host(host, &dst)) return -1;
    nm_lock();
    NmSock *s = nm_sock(fd);
    if (!s || s->kind != NM_KIND_UDP) { nm_unlock(); return -1; }
    NmSock *rx = NULL;
    for (int i = 0; i < nm_next_sock; i++) {
        NmSock *c = nm_socks[i];
        if (!c || c->closed || c->kind != NM_KIND_UDP) continue;
        if (c->port != (uint16_t)port) continue;
        if (c->addr == dst) { rx = c; break; }
        if (c->addr == 0u && !rx) rx = c;
    }
    if (rx) {
        if (rx->dg_count >= NM_UDP_DGRAMS_CAP ||
            rx->dg_bytes + (size_t)len > NM_UDP_BYTES_CAP ||
            nm_queued_bytes + (size_t)len > NM_GLOBAL_BYTES_CAP) {
            nm_unlock();
            return -1;
        }
        NmDgram *d = (NmDgram *)malloc(sizeof *d);
        unsigned char *payload = NULL;
        if (len > 0) {
            payload = (unsigned char *)malloc((size_t)len);
            if (!payload) { free(d); nm_unlock(); return -1; }
            memcpy(payload, data, (size_t)len);
        }
        if (!d) { free(payload); nm_unlock(); return -1; }
        d->data = payload;
        d->len = (size_t)len;
        d->addr = (s->addr == 0u) ? 0x7f000001u : s->addr;
        d->port = s->port;
        d->next = NULL;
        if (rx->dg_tail) rx->dg_tail->next = d;
        else rx->dg_head = d;
        rx->dg_tail = d;
        rx->dg_count++;
        rx->dg_bytes += (size_t)len;
        nm_queued_bytes += (size_t)len;
        nm_broadcast();
    }
    nm_unlock();
    return len;
}

static void nm_udp_read_common(tycho_int fd, tycho_int max, tycho_int *status,
                               tycho_int *addr, tycho_int *port,
                               unsigned char **out, tycho_int *outlen) {
    *out = NULL;
    *outlen = 0;
    *status = TY_RD_ERR;
    if (addr) *addr = 0;
    if (port) *port = 0;
    if (!netx_fd_ok(fd) || max <= 0) return;
    unsigned char *buf = (unsigned char *)malloc((size_t)max);
    if (!buf) return;
    nm_lock();
    NmSock *s = nm_sock(fd);
    if (!s || s->kind != NM_KIND_UDP) { nm_unlock(); free(buf); return; }
    unsigned long long start = nm_now_ms();
    for (;;) {
        if (s->closed) { nm_unlock(); free(buf); return; }
        if (s->dg_head) {
            NmDgram *d = s->dg_head;
            s->dg_head = d->next;
            if (!s->dg_head) s->dg_tail = NULL;
            s->dg_count--;
            if (d->len <= s->dg_bytes) s->dg_bytes -= d->len;
            else s->dg_bytes = 0;
            if (d->len <= nm_queued_bytes) nm_queued_bytes -= d->len;
            else nm_queued_bytes = 0;
            size_t n = d->len < (size_t)max ? d->len : (size_t)max;
            if (n > 0) memcpy(buf, d->data, n);
            if (addr) *addr = (tycho_int)d->addr;
            if (port) *port = (tycho_int)d->port;
            free(d->data);
            free(d);
            nm_broadcast();
            nm_unlock();
            *out = buf;
            *outlen = (tycho_int)n;
            *status = TY_RD_DATA;
            return;
        }
        if (s->nonblock) { nm_unlock(); free(buf); *status = TY_RD_TMO; return; }
        if (s->read_timeout_ms > 0) {
            unsigned long long deadline = start + (unsigned long long)s->read_timeout_ms;
            if (nm_now_ms() >= deadline) { nm_unlock(); free(buf); *status = TY_RD_TMO; return; }
            nm_wait_until_ms(deadline);
        } else {
            nm_wait();
        }
    }
}

static void nm_udp_read_status(tycho_int fd, tycho_int max, tycho_int *status,
                               unsigned char **out, tycho_int *outlen) {
    nm_udp_read_common(fd, max, status, NULL, NULL, out, outlen);
}

static void nm_udp_recv_from(tycho_int fd, tycho_int max, tycho_int *status,
                             tycho_int *addr, tycho_int *port,
                             unsigned char **out, tycho_int *outlen) {
    nm_udp_read_common(fd, max, status, addr, port, out, outlen);
}

static int nm_sock_readable(NmSock *s) {
    if (!s || s->closed) return 0;
    if (nm_is_listener(s)) return s->accept_len > 0;
    if (nm_is_stream(s)) return s->rx.len > 0 || s->peer_closed || s->peer < 0;
    if (s->kind == NM_KIND_UDP) return s->dg_head != NULL;
    return 0;
}

static int nm_all_open(const tycho_int *fds, tycho_int nfds) {
    for (tycho_int i = 0; i < nfds; i++) {
        if (!netx_fd_ok(fds[i]) || !nm_sock(fds[i])) return 0;
    }
    return 1;
}

static void nm_poll_readable(const tycho_int *fds, tycho_int nfds, tycho_int ms,
                             tycho_int *status, tycho_int **out, tycho_int *outlen) {
    *out = NULL;
    *outlen = 0;
    *status = TY_PL_ERR;
    if (!fds || nfds <= 0 || nfds > TY_PL_MAX || ms < 0 || ms > INT_MAX) return;
    nm_lock();
    if (!nm_all_open(fds, nfds)) { nm_unlock(); return; }
    unsigned long long deadline = nm_now_ms() + (unsigned long long)ms;
    for (;;) {
        if (!nm_all_open(fds, nfds)) { nm_unlock(); return; }
        int ready = 0;
        for (tycho_int i = 0; i < nfds; i++) {
            if (nm_sock_readable(nm_sock(fds[i]))) { ready = 1; break; }
        }
        if (ready) {
            tycho_int *res = (tycho_int *)malloc((size_t)nfds * sizeof *res);
            if (!res) { nm_unlock(); return; }
            tycho_int k = 0;
            for (tycho_int i = 0; i < nfds; i++) {
                if (nm_sock_readable(nm_sock(fds[i]))) res[k++] = fds[i];
            }
            nm_unlock();
            *out = res;
            *outlen = k;
            *status = TY_PL_READY;
            return;
        }
        if (ms == 0 || nm_now_ms() >= deadline) {
            nm_unlock();
            *status = TY_PL_TMO;
            return;
        }
        nm_wait_until_ms(deadline);
    }
}

static char *nm_resolve(const char *host) {
    if (!host || !*host) return NULL;
    static __thread char buf[NM_LINE_CAP];
    if (strcmp(host, "localhost") == 0) {
        memcpy(buf, "127.0.0.1", 10);
        return buf;
    }
    struct in_addr a4;
    if (inet_pton(AF_INET, host, &a4) == 1) {
        if (!inet_ntop(AF_INET, &a4, buf, sizeof buf)) return NULL;
        return buf;
    }
    struct in6_addr a6;
    if (inet_pton(AF_INET6, host, &a6) == 1) {
        if (!inet_ntop(AF_INET6, &a6, buf, sizeof buf)) return NULL;
        return buf;
    }
    return NULL;
}

static tycho_int nm_set_opt(tycho_int fd, tycho_int on, int which) {
    nm_lock();
    NmSock *s = nm_sock(fd);
    if (!s) { nm_unlock(); return 0; }
    int v = on ? 1 : 0;
    switch (which) {
        case 0: s->reuse_addr = v; break;
        case 1: s->nodelay = v; break;
        case 2: s->keepalive = v; break;
        case 3: s->broadcast = v; break;
        case 4: s->nonblock = v; break;
        default: break;
    }
    nm_unlock();
    return 1;
}

static tycho_int nm_set_reuse_addr(tycho_int fd, tycho_int on) { return nm_set_opt(fd, on, 0); }
static tycho_int nm_set_nodelay(tycho_int fd, tycho_int on) { return nm_set_opt(fd, on, 1); }
static tycho_int nm_set_keepalive(tycho_int fd, tycho_int on) { return nm_set_opt(fd, on, 2); }
static tycho_int nm_set_broadcast(tycho_int fd, tycho_int on) { return nm_set_opt(fd, on, 3); }
static tycho_int nm_set_nonblocking(tycho_int fd, tycho_int on) { return nm_set_opt(fd, on, 4); }

static char *nm_strdup(const char *s) {
    size_t n = strlen(s) + 1;
    char *p = (char *)malloc(n);
    if (p) memcpy(p, s, n);
    return p;
}

static tycho_int nm_unix_listen(const char *path) {
    if (!path || !*path) return -1;
    size_t n = strlen(path);
    if (n >= NM_UNIX_PATH_MAX) return -1;
    char *dup = nm_strdup(path);
    if (!dup) return -1;
    nm_lock();
    if (nm_unix_listener_find(path) >= 0) { nm_unlock(); free(dup); return -1; }
    int idx = -1;
    NmSock *s = nm_new_sock_locked(NM_KIND_UNIX_LISTEN, &idx);
    if (!s) { nm_unlock(); free(dup); return -1; }
    s->path = dup;
    nm_unlock();
    return (tycho_int)NM_FD_BASE + idx;
}

static tycho_int nm_unix_connect(const char *path) {
    if (!path || !*path) return -1;
    if (strlen(path) >= NM_UNIX_PATH_MAX) return -1;
    nm_lock();
    int li = nm_unix_listener_find(path);
    if (li < 0) { nm_unlock(); return -1; }
    NmSock *l = nm_socks[li];
    if (l->accept_len >= NM_ACCEPT_BACKLOG || !nm_accept_reserve(l)) {
        nm_unlock();
        return -1;
    }
    int ci = -1, si = -1;
    if (!nm_make_pair_locked(NM_KIND_UNIX_STREAM, &ci, &si)) { nm_unlock(); return -1; }
    nm_accept_enqueue(l, si);
    nm_broadcast();
    NmSock *c = nm_socks[ci];
    nm_unlock();
    return (tycho_int)c->fd;
}

static char *nm_interfaces(void) {
    static char iface[] = "lo|127.0.0.1";
    return iface;
}
