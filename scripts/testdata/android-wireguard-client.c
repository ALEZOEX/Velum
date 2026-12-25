/* Guest-only probe for scripts/test-android-wireguard-peer.py. */
#if !defined(__ANDROID__) || !defined(__x86_64__) || __ANDROID_API__ != 34
#error "Build for the disposable Android 14 x86_64 emulator"
#endif

#include <arpa/inet.h>
#include <errno.h>
#include <netdb.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/random.h>
#include <sys/socket.h>
#include <sys/system_properties.h>
#include <sys/time.h>
#include <unistd.h>

#define PEER4 "10.77.0.1"
#define PEER6 "fd20::1"
#define MARKER "velum-android-wireguard"

enum operation { HTTP, ECHO, DNS_A, DNS_AAAA, SYSTEM_DNS, LOCKDOWN_UDP };
enum expectation { TRANSFER, OUTAGE, TRANSITION };
struct probe {
    const char *label;
    enum operation op;
    int family;
};
struct http_attempt {
    const char *nonce;
    const char *stage;
};

static const struct probe traffic[] = {
    {"HTTP4", HTTP, AF_INET}, {"HTTP6", HTTP, AF_INET6},
    {"UDP4", ECHO, AF_INET}, {"UDP6", ECHO, AF_INET6},
    {"DNS4-A", DNS_A, AF_INET}, {"DNS4-AAAA", DNS_AAAA, AF_INET},
    {"DNS6-A", DNS_A, AF_INET6}, {"DNS6-AAAA", DNS_AAAA, AF_INET6},
};
static const struct probe resolver = {"SYSTEM-DNS", SYSTEM_DNS, AF_UNSPEC};
static const struct probe lockdown = {"LOCKDOWN-UDP", LOCKDOWN_UDP, AF_INET};

static bool property_is(const char *key, const char *expected) {
    char value[PROP_VALUE_MAX];
    return __system_property_get(key, value) > 0 && strcmp(value, expected) == 0;
}

static void timeout_handler(int sig) {
    (void)sig;
    const ssize_t ignored = write(STDOUT_FILENO, "TIMEOUT\n", 8);
    (void)ignored;
    _exit(3);
}

static const char *io_error(const char *stage) {
    if (errno == EAGAIN || errno == ETIMEDOUT || errno == EINPROGRESS) return "TIMEOUT";
    if (errno == EACCES || errno == EPERM) return "FAIL permission";
    return stage;
}

/* Only observed network outcomes count. A failed socket setup, the process
 * deadline, a short write or a malformed response never demonstrate silence. */
static const char *network_error(bool observe, const char *stage) {
    if (!observe) return io_error(stage);
    switch (errno) {
        case EAGAIN: case ETIMEDOUT: case EINPROGRESS: return "NO-REPLY timeout";
        case ENETDOWN: case ENETUNREACH: case EHOSTUNREACH: return "NO-REPLY unreachable";
        case ECONNABORTED: case ECONNREFUSED: case ECONNRESET: case EPIPE: return "NO-REPLY closed";
        case EACCES: case EPERM: return "NO-REPLY denied";
        default: return stage;
    }
}

static bool expected_ip(int family, const void *actual) {
    uint8_t expected[16];
    return inet_pton(family, family == AF_INET ? PEER4 : PEER6, expected) == 1 &&
           memcmp(actual, expected, family == AF_INET ? 4u : 16u) == 0;
}

static const char *system_dns(void) {
    const struct addrinfo hints = {.ai_family = AF_UNSPEC, .ai_socktype = SOCK_STREAM};
    struct addrinfo *list = NULL;
    int status = getaddrinfo("wg-lab.test", NULL, &hints, &list);
    if (status != 0) return status == EAI_SYSTEM ? io_error("FAIL resolver") : "FAIL resolver";
    bool v4 = false, v6 = false, valid = true;
    for (const struct addrinfo *r = list; r; r = r->ai_next) {
        if (r->ai_addr && r->ai_family == AF_INET && r->ai_addrlen == sizeof(struct sockaddr_in)) {
            v4 = true;
            valid &= expected_ip(AF_INET, &((const struct sockaddr_in *)r->ai_addr)->sin_addr);
        } else if (r->ai_addr && r->ai_family == AF_INET6 && r->ai_addrlen == sizeof(struct sockaddr_in6)) {
            v6 = true;
            valid &= expected_ip(AF_INET6, &((const struct sockaddr_in6 *)r->ai_addr)->sin6_addr);
        } else {
            valid = false;
        }
    }
    freeaddrinfo(list);
    if (!valid) return "FAIL unexpected-address";
    if (!v4) return "FAIL missing-A";
    if (!v6) return "FAIL missing-AAAA";
    return "PASS";
}

static const char *http(int fd, int family, bool observe, struct http_attempt *attempt) {
    const char version = family == AF_INET ? '4' : '6';
    const char *host = family == AF_INET ? PEER4 : "[" PEER6 "]";
    char request[160], expected[256], reply[sizeof(expected)];
    int length = snprintf(request, sizeof(request),
                          "GET /%c-%s HTTP/1.1\r\nHost: %s:19808\r\nConnection: close\r\n\r\n",
                          version, attempt->nonce, host);
    _Static_assert(sizeof(MARKER) == 24, "Check the fixture's HTTP Content-Length");
    int size = snprintf(expected, sizeof(expected),
                        "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nCache-Control: no-store\r\n"
                        "Connection: close\r\nX-Velum-Probe: %c-%s\r\nContent-Length: 23\r\n\r\n" MARKER,
                        version, attempt->nonce);
    if (length <= 0 || (size_t)length >= sizeof(request) ||
        size <= 0 || (size_t)size >= sizeof(expected)) return "FAIL http-format";
    attempt->stage = "send";
    for (size_t sent = 0; sent < (size_t)length;) {
        ssize_t n = send(fd, request + sent, (size_t)length - sent, MSG_NOSIGNAL);
        if (n < 0) return network_error(observe, "FAIL send");
        if (n == 0) return "FAIL short-send";
        sent += (size_t)n;
    }
    attempt->stage = "receive";
    size_t used = 0;
    while (used < sizeof(reply)) {
        ssize_t n = recv(fd, reply + used, sizeof(reply) - used, 0);
        if (n < 0) return network_error(observe && used == 0, "FAIL receive");
        if (n == 0 && observe && used == 0) return "NO-REPLY closed";
        if (n == 0) break;
        used += (size_t)n;
    }
    return used == (size_t)size && memcmp(reply, expected, used) == 0
        ? "PASS" : "FAIL http-reply";
}

static const char *echo(int fd, bool observe) {
    uint8_t nonce[32], reply[sizeof(nonce) + 1];
    if (getrandom(nonce, sizeof(nonce), 0) != sizeof(nonce)) return "FAIL random";
    ssize_t sent = send(fd, nonce, sizeof(nonce), MSG_NOSIGNAL);
    if (sent < 0) return network_error(observe, "FAIL send");
    if (sent != sizeof(nonce)) return "FAIL short-send";
    ssize_t n = recv(fd, reply, sizeof(reply), 0);
    if (n < 0) return network_error(observe, "FAIL receive");
    return n == sizeof(nonce) && memcmp(nonce, reply, sizeof(nonce)) == 0
        ? "PASS" : "FAIL echo-reply";
}

static unsigned read16(const uint8_t *p) {
    return ((unsigned)p[0] << 8) | p[1];
}

/* Accept the peer's compressed owner or the uncompressed name from a DNS
 * proxy. Never follow arbitrary pointers. Require the exact single answer. */
static bool dns_matches(const uint8_t *q, size_t qlen, const uint8_t *r, size_t len, uint8_t type) {
    if (len < qlen || memcmp(q, r, 2) != 0 || (read16(r + 2) & 0xfa0f) != 0x8000 ||
        read16(r + 4) != 1 || read16(r + 6) != 1 || read16(r + 8) != 0 ||
        read16(r + 10) != 0 || memcmp(q + 12, r + 12, qlen - 12) != 0) return false;
    size_t pos = qlen;
    const size_t name_len = qlen - 16;
    if (len >= pos + 2 && read16(r + pos) == 0xc00c) pos += 2;
    else if (len >= pos + name_len && memcmp(q + 12, r + pos, name_len) == 0) pos += name_len;
    else return false;
    const size_t bytes = type == 1 ? 4u : 16u;
    return len == pos + 10 + bytes && read16(r + pos) == type && read16(r + pos + 2) == 1 &&
           read16(r + pos + 8) == bytes && expected_ip(type == 1 ? AF_INET : AF_INET6, r + pos + 10);
}

static const char *dns(int fd, uint8_t type) {
    uint8_t q[] = {0, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0,
                   6, 'w', 'g', '-', 'l', 'a', 'b', 4, 't', 'e', 's', 't', 0,
                   0, type, 0, 1};
    uint8_t r[513];
    if (getrandom(q, 2, 0) != 2) return "FAIL random";
    if (send(fd, q, sizeof(q), MSG_NOSIGNAL) != sizeof(q)) return io_error("FAIL send");
    ssize_t n = recv(fd, r, sizeof(r), 0);
    if (n < 0) return io_error("FAIL receive");
    return dns_matches(q, sizeof(q), r, (size_t)n, type) ? "PASS" : "FAIL dns-reply";
}

static const char *connect_and_probe(int fd, const struct probe *test, bool observe,
                                     struct http_attempt *attempt) {
    const struct timeval timeout = {.tv_sec = observe ? 3 : test->op == HTTP ? 12 : 5};
    if (setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) ||
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout))) return "FAIL socket-timeout";
    const bool negative = test->op == LOCKDOWN_UDP;
    int status;
    if (test->family == AF_INET) {
        struct sockaddr_in addr = {.sin_family = AF_INET};
        addr.sin_port = htons(negative ? 51820 : test->op == HTTP ? 19808 : test->op == ECHO ? 19809 : 53);
        if (inet_pton(AF_INET, negative ? "10.0.2.2" : PEER4, &addr.sin_addr) != 1) return "FAIL address";
        status = connect(fd, (const struct sockaddr *)&addr, sizeof(addr));
    } else {
        struct sockaddr_in6 addr = {.sin6_family = AF_INET6};
        addr.sin6_port = htons(test->op == HTTP ? 19808 : test->op == ECHO ? 19809 : 53);
        if (inet_pton(AF_INET6, PEER6, &addr.sin6_addr) != 1) return "FAIL address";
        status = connect(fd, (const struct sockaddr *)&addr, sizeof(addr));
    }
    if (negative) {
        /* The driver independently verifies Lockdown and absence of a TUN.
         * A successful datagram write fails the negative control even if
         * the peer would silently discard this single invalid byte. */
        if (status == 0 && send(fd, "\0", 1, MSG_NOSIGNAL) >= 0) return "FAIL udp-accepted";
        if (errno == EPERM) return "PASS EPERM";
        if (errno == EACCES) return "PASS EACCES";
        return io_error("FAIL no-explicit-denial");
    }
    if (status != 0) return network_error(observe, "FAIL connect");
    if (test->op == HTTP) return http(fd, test->family, observe, attempt);
    if (test->op == ECHO) return echo(fd, observe);
    return dns(fd, test->op == DNS_A ? 1 : 28);
}

static int run(const struct probe *test, enum expectation expected, const char *nonce) {
    struct http_attempt attempt = {.nonce = nonce, .stage = "connect"};
    printf("%s ", test->label);
    fflush(stdout);
    alarm(15);
    const char *result;
    if (test->op == SYSTEM_DNS) {
        result = system_dns();
    } else {
        int kind = test->op == HTTP ? SOCK_STREAM : SOCK_DGRAM;
        int fd = socket(test->family, kind | SOCK_CLOEXEC, 0);
        result = fd < 0 ? "FAIL socket" : connect_and_probe(fd, test, expected != TRANSFER, &attempt);
        if (fd >= 0) close(fd);
    }
    alarm(0);
    if (test->op == HTTP && strncmp(result, "NO-REPLY ", 9) == 0)
        printf("%s stage=%s\n", result, attempt.stage);
    else
        puts(result);
    fflush(stdout);
    if (strcmp(result, "TIMEOUT") == 0) return 3;
    if (expected != TRANSFER && strncmp(result, "NO-REPLY ", 9) == 0) return 0;
    return expected != OUTAGE && strncmp(result, "PASS", 4) == 0 ? 0 : 1;
}

int main(int argc, char **argv) {
    if (getuid() != 2000 || geteuid() != 2000 ||
        !property_is("ro.kernel.qemu", "1") || !property_is("ro.boot.qemu.avd_name", "VelumLab") ||
        !property_is("ro.build.version.sdk", "34")) {
        puts("REFUSED environment");
        return 2;
    }
    if (signal(SIGALRM, timeout_handler) == SIG_ERR) {
        puts("FAIL timer");
        return 1;
    }
    if (argc == 2 && strcmp(argv[1], "system-dns") == 0) return run(&resolver, TRANSFER, NULL);
    if (argc == 2 && strcmp(argv[1], "lockdown-udp") == 0) return run(&lockdown, TRANSFER, NULL);
    if (argc != 3 || strlen(argv[2]) != 32 || strspn(argv[2], "0123456789abcdef") != 32) {
        puts("REFUSED arguments");
        return 2;
    }
    printf("PROBE %s\n", argv[2]);
    if (strcmp(argv[1], "early-http4") == 0) return run(&traffic[0], TRANSITION, argv[2]);
    const bool outage = strcmp(argv[1], "outage") == 0;
    if (!outage && strcmp(argv[1], "traffic") != 0) return 2;
    int result = 0;
    for (size_t i = 0; i < sizeof(traffic) / sizeof(traffic[0]); ++i) {
        if (outage && traffic[i].op != HTTP && traffic[i].op != ECHO) continue;
        int status = run(&traffic[i], outage ? OUTAGE : TRANSFER, argv[2]);
        if (status > result) result = status;
    }
    return result;
}
