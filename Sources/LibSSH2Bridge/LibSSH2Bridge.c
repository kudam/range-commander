#define _DARWIN_C_SOURCE
#include "LibSSH2Bridge.h"
#include <libssh2.h>
#include <libssh2_sftp.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <netdb.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

struct RCSftpOperation {
    RCSftpProgress progress;
    void *progress_context;
    RCSftpReleased released;
    void *released_context;
    _Atomic int cancelled;
    _Atomic int aborted;
    /* Connection thread only: a download or upload runs (`soft`) and has seen its
     * cancellation (`draining`). See `check`. */
    int soft;
    int draining;
    int local_error;
    int64_t deadline;
    int64_t timeout;
};
struct RCSftpConnection {
    int socket; LIBSSH2_SESSION *session; LIBSSH2_SFTP *sftp;
    /* Only while `rc_sftp_connect_agent` runs (#220): the agent, the operation its socket
     * waits obey, and the length prefix of the agent's current reply. */
    LIBSSH2_AGENT *agent; RCSftpOperation *agent_operation;
    unsigned char agent_length[4]; size_t agent_length_bytes;
};
static pthread_once_t initialization = PTHREAD_ONCE_INIT;
static int initialization_result = -1;
static void initialize(void) { initialization_result = libssh2_init(0); }
static int ready(void) { return pthread_once(&initialization, initialize) == 0 && initialization_result == 0; }
const char *rc_sftp_version(void) { return LIBSSH2_VERSION; }
static int64_t now_ms(void) {
    struct timespec value;
    clock_gettime(CLOCK_MONOTONIC, &value);
    return (int64_t)value.tv_sec * 1000 + value.tv_nsec / 1000000;
}
RCSftpOperation *rc_sftp_operation_create(int64_t timeout_ms) {
    RCSftpOperation *op = calloc(1, sizeof(*op));
    if(op) {
        op->timeout = timeout_ms > 0 && timeout_ms <= INT_MAX ? timeout_ms : 30000;
        op->deadline = now_ms() + op->timeout;
    }
    return op;
}
void rc_sftp_operation_progress(RCSftpOperation *op, RCSftpProgress progress, void *context) { op->progress = progress; op->progress_context = context; }
void rc_sftp_operation_released(RCSftpOperation *op, RCSftpReleased released, void *context) { op->released = released; op->released_context = context; }
int rc_sftp_operation_local_error(const RCSftpOperation *op) { return op->local_error; }
void rc_sftp_operation_begin(RCSftpOperation *op) { op->deadline = now_ms() + op->timeout; op->draining = 0; op->local_error = 0; }
void rc_sftp_operation_cancel(RCSftpOperation *op) { if(op) atomic_store(&op->cancelled, 1); }
void rc_sftp_operation_abort(RCSftpOperation *op) { if(op) { atomic_store(&op->aborted, 1); atomic_store(&op->cancelled, 1); } }
void rc_sftp_operation_destroy(RCSftpOperation *op) { free(op); }

/* How long a cancelled download or upload may take to leave its session usable (#217). */
#define RC_SFTP_DRAIN_MS 5000
/* Cancellation ends most requests at once, which leaves libssh2 in the middle of a call:
 * the session is discarded. A download or upload instead drains (#217): its running
 * libssh2 call completes with the same arguments, no new data request starts, and the
 * open handle is closed. The drain has its own short deadline, and `abort` ends it. */
static int check(RCSftpOperation *op) {
    if(!op || atomic_load(&op->aborted)) return RC_SFTP_CANCELLED;
    if(atomic_load(&op->cancelled)) {
        if(!op->soft) return RC_SFTP_CANCELLED;
        if(!op->draining) {
            op->draining = 1;
            int64_t end = now_ms() + RC_SFTP_DRAIN_MS;
            if(end < op->deadline) op->deadline = end;
            /* From here on the transfer never touches its local descriptor again. */
            if(op->released) op->released(op->released_context);
        }
        return now_ms() >= op->deadline ? RC_SFTP_CANCELLED : 0;
    }
    return now_ms() >= op->deadline ? RC_SFTP_TIMEOUT : 0;
}
/* Between two libssh2 calls of a transfer: 0 to go on, RC_SFTP_CANCELLED_USABLE when a
 * cancellation stops it at this request boundary, or another error. */
static int stopping(RCSftpOperation *op) {
    int status = check(op);
    return status ? status : op->draining ? RC_SFTP_CANCELLED_USABLE : 0;
}
static int wait_socket(RCSftpConnection *c, RCSftpOperation *op, short events) {
    int status = check(op);
    if(status) return status;
    if(!events) {
        int directions = libssh2_session_block_directions(c->session);
        if(directions & LIBSSH2_SESSION_BLOCK_INBOUND) events |= POLLIN;
        if(directions & LIBSSH2_SESSION_BLOCK_OUTBOUND) events |= POLLOUT;
        if(!events) events = POLLIN;
    }
    struct pollfd fd = { .fd = c->socket, .events = events };
    int64_t remaining = op->deadline - now_ms();
    int result = poll(&fd, 1, remaining <= 0 ? 0 : remaining < 100 ? (int)remaining : 100);
    if(result < 0 && errno != EINTR) return RC_SFTP_IO;
    return check(op);
}

/* A resolver owns its arguments/results even when the caller times out. It
 * never captures a connection or secret and cannot delay cancellation. */
typedef struct { _Atomic int refs; _Atomic int done; char *host; char port[6]; struct addrinfo *addresses; } Resolver;
static void release_resolver(Resolver *r) {
    if(atomic_fetch_sub(&r->refs, 1) == 1) {
        if(r->addresses) freeaddrinfo(r->addresses);
        free(r->host); free(r);
    }
}
static void *resolve(void *context) {
    Resolver *r = context;
    struct addrinfo hints = { .ai_family = AF_UNSPEC, .ai_socktype = SOCK_STREAM, .ai_protocol = IPPROTO_TCP };
    getaddrinfo(r->host, r->port, &hints, &r->addresses);
    atomic_store(&r->done, 1);
    release_resolver(r);
    return NULL;
}
static int connect_socket(RCSftpConnection *c, const char *host, int port, RCSftpOperation *op) {
    if(!host || !*host || port < 1 || port > 65535) return RC_SFTP_IO;
    Resolver *r = calloc(1, sizeof(*r));
    if(!r) return RC_SFTP_IO;
    atomic_init(&r->refs, 2);
    r->host = strdup(host);
    snprintf(r->port, sizeof(r->port), "%d", port);
    pthread_t worker;
    if(!r->host || pthread_create(&worker, NULL, resolve, r)) {
        release_resolver(r); release_resolver(r); return RC_SFTP_IO;
    }
    pthread_detach(worker);
    int status = 0;
    while(!atomic_load(&r->done)) {
        if((status = check(op))) { release_resolver(r); return status; }
        poll(NULL, 0, 10);
    }
    struct addrinfo *addresses = r->addresses;
    r->addresses = NULL;
    release_resolver(r);
    status = RC_SFTP_IO;
    for(struct addrinfo *a = addresses; a; a = a->ai_next) {
        if((status = check(op))) break;
        c->socket = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
        if(c->socket < 0) { status = RC_SFTP_IO; continue; }
        int one = 1;
        setsockopt(c->socket, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        fcntl(c->socket, F_SETFD, FD_CLOEXEC);
        fcntl(c->socket, F_SETFL, O_NONBLOCK);
        if(connect(c->socket, a->ai_addr, a->ai_addrlen) == 0) { status = 0; break; }
        if(errno == EINPROGRESS) {
            for(;;) {
                status = check(op);
                if(status) break;
                struct pollfd fd = { .fd = c->socket, .events = POLLOUT };
                int count = poll(&fd, 1, 100);
                if(count < 0 && errno == EINTR) continue;
                if(count <= 0) { if(count < 0) { status = RC_SFTP_IO; break; } continue; }
                int error = 0; socklen_t length = sizeof(error);
                status = getsockopt(c->socket, SOL_SOCKET, SO_ERROR, &error, &length) == 0 && !error ? 0 : RC_SFTP_IO;
                break;
            }
            if(!status) break;
        } else status = RC_SFTP_IO;
        close(c->socket); c->socket = -1;
    }
    if(addresses) freeaddrinfo(addresses);
    return status;
}
RCSftpConnection *rc_sftp_create(void) {
    if(!ready()) return NULL;
    RCSftpConnection *c = calloc(1, sizeof(*c));
    if(c) c->socket = -1;
    return c;
}
void rc_sftp_destroy(RCSftpConnection *c) {
    if(!c) return;
    /* Break transport waits before disposal. No pathname-based remote cleanup. */
    if(c->socket >= 0) shutdown(c->socket, SHUT_RDWR);
    if(c->agent) { libssh2_agent_free(c->agent); c->agent = NULL; }
    if(c->session) {
        libssh2_session_set_blocking(c->session, 1);
        libssh2_session_set_timeout(c->session, 100);
        if(c->sftp) libssh2_sftp_shutdown(c->sftp);
        libssh2_session_free(c->session);
    }
    if(c->socket >= 0) close(c->socket);
    free(c);
}
#define RETRY_INT(c, op, expression, result) do { \
    for(;;) { if((result = check(op))) break; result = (expression); \
        if(result != LIBSSH2_ERROR_EAGAIN) break; \
        if((result = wait_socket(c, op, 0))) break; } \
} while(0)
static int handshake(RCSftpConnection *c, const char *host, int port, const char *host_algorithm, RCSftpOperation *op) {
    if(!c || c->session) return RC_SFTP_IO;
    int status = connect_socket(c, host, port, op);
    if(status) return status;
    c->session = libssh2_session_init();
    if(!c->session) return RC_SFTP_IO;
    libssh2_session_set_blocking(c->session, 0);
    /* Preserve the prior client's ECDH/Curve25519 and AES-GCM transport floor;
     * do not inherit libssh2's legacy DSA, CBC, SHA1-DH or 3DES fallbacks. */
    if(libssh2_session_method_pref(c->session, LIBSSH2_METHOD_KEX,
       "ecdh-sha2-nistp384,ecdh-sha2-nistp256,ecdh-sha2-nistp521,curve25519-sha256,curve25519-sha256@libssh.org") ||
       libssh2_session_method_pref(c->session, LIBSSH2_METHOD_CRYPT_CS, "aes256-gcm@openssh.com,aes128-gcm@openssh.com") ||
       libssh2_session_method_pref(c->session, LIBSSH2_METHOD_CRYPT_SC, "aes256-gcm@openssh.com,aes128-gcm@openssh.com")) return RC_SFTP_IO;
    if(libssh2_session_method_pref(c->session, LIBSSH2_METHOD_HOSTKEY, host_algorithm ? host_algorithm :
       "ssh-ed25519,ecdsa-sha2-nistp384,ecdsa-sha2-nistp256,ecdsa-sha2-nistp521,rsa-sha2-512,rsa-sha2-256,ssh-rsa")) return RC_SFTP_HOST_KEY;
    RETRY_INT(c, op, libssh2_session_handshake(c->session, c->socket), status);
    return status <= -2000 ? status : (status ? RC_SFTP_IO : 0);
}
int rc_sftp_observe(RCSftpConnection *c, const char *host, int port, const char *host_algorithm, RCSftpOperation *op) {
    /* Stop at the handshake. Never authenticate or open SFTP on first contact. */
    return handshake(c, host, port, host_algorithm && *host_algorithm ? host_algorithm : NULL, op);
}
const void *rc_sftp_host_key(RCSftpConnection *c, size_t *length) {
    int type;
    return c && c->session ? libssh2_session_hostkey(c->session, length, &type) : NULL;
}

/* Pinned 1.11.1 OpenSSL decoder, also used internally by the public frommemory
 * authentication API. It preserves synchronous profile-import validation;
 * libssh2 has no public standalone decoder. No custom key/cipher parser. */
extern int _libssh2_pub_priv_keyfilememory(LIBSSH2_SESSION *, unsigned char **, size_t *, unsigned char **, size_t *, const char *, size_t, const char *);
/* The decoder reads only the oldest queued OpenSSL error to tell a wrong PEM passphrase;
 * an error left on this thread by an earlier call must not stand in for it. */
extern void ERR_clear_error(void);
static int usable_key_method(const unsigned char *method, size_t length) {
    static const char *const names[] = { "ssh-rsa", "ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521" };
    for(size_t i = 0; method && i < sizeof(names) / sizeof(names[0]); i++)
        if(strlen(names[i]) == length && !memcmp(method, names[i], length)) return 1;
    return 0;
}
/* libssh2 1.11.1 `_libssh2_openssh_pem_parse_data` frees its derived-key buffer twice when an
 * encrypted OpenSSH key's bcrypt options are malformed (a salt length past the options, no
 * room for the rounds, an empty salt, zero rounds) and a passphrase is given: the process
 * aborts. Every decoder entry (this function, and `libssh2_userauth_publickey_frommemory`
 * after it in `rc_sftp_connect`) therefore first checks the container exactly as libssh2
 * will read it: its line reader (`readline_memory`, 127-byte chunks, the 128th byte of a
 * longer line dropped, text after a NUL ignored) and its lenient base64 decoder, which also
 * overflows its buffer on unpadded input (see below). Only the framing is read; nothing is
 * decrypted. */
#define RC_SFTP_BCRYPT_MAX_ROUNDS 1024 /* about 5 s on Apple silicon; ssh-keygen defaults to 16 */
#define RC_SFTP_LIBSSH2_LINE 128
typedef struct { const unsigned char *data; size_t length, offset; } Frame;
static int frame_u32(Frame *f, uint32_t *value) {
    if(f->length - f->offset < 4) return 0;
    const unsigned char *p = f->data + f->offset;
    *value = ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
    f->offset += 4;
    return 1;
}
static int frame_blob(Frame *f, size_t minimum, size_t maximum, const unsigned char **blob, size_t *size) {
    uint32_t length;
    if(!frame_u32(f, &length) || length < minimum || length > maximum || length > f->length - f->offset) return 0;
    *blob = f->data + f->offset; *size = length;
    f->offset += length;
    return 1;
}
static int frame_name(Frame *f, const unsigned char **name, size_t *size) {
    if(!frame_blob(f, 1, 64, name, size)) return 0;
    for(size_t i = 0; i < *size; i++) if((*name)[i] < 0x21 || (*name)[i] > 0x7e) return 0;
    return 1;
}
static int frame_is(const unsigned char *name, size_t size, const char *text) {
    return strlen(text) == size && !memcmp(name, text, size);
}
/* One line as `readline_memory` returns it; `strcmp` and `strlen` then stop at a NUL. */
static size_t libssh2_line(const char *text, size_t length, size_t *offset, const char **line) {
    size_t start = *offset, count = 0;
    while(start + count < length && count < RC_SFTP_LIBSSH2_LINE - 1 && text[start + count] != '\n' && text[start + count] != '\r') count++;
    *offset = start + count + 1;
    *line = text + start;
    size_t visible = 0;
    while(visible < count && text[start + visible]) visible++;
    return visible;
}
static int libssh2_line_is(const char *line, size_t size, const char *expected) {
    return strlen(expected) == size && !memcmp(line, expected, size);
}
static int base64_value(unsigned char c) {
    if(c >= 'A' && c <= 'Z') return c - 'A';
    if(c >= 'a' && c <= 'z') return c - 'a' + 26;
    if(c >= '0' && c <= '9') return c - '0' + 52;
    return c == '+' ? 62 : c == '/' ? 63 : -1;
}
/* 0 when libssh2 would not reach the container parser or the frame is sound;
 * RC_SFTP_KEY_DAMAGED or RC_SFTP_KEY_UNSUPPORTED when the decoder must not run. */
static int check_openssh_frame(const char *text, size_t length) {
    size_t offset = 0, size;
    const char *line;
    do {
        if(offset >= length) return 0; /* No OpenSSH header: libssh2 stops at once. */
        size = libssh2_line(text, length, &offset, &line);
    } while(!libssh2_line_is(line, size, "-----BEGIN OPENSSH PRIVATE KEY-----"));
    unsigned char *decoded = malloc(length / 4 * 3 + 3);
    if(!decoded) return RC_SFTP_KEY_DAMAGED;
    size_t produced = 0, symbols = 0, source = 0;
    unsigned int accumulator = 0;
    for(;;) {
        if(offset >= length) { free(decoded); return 0; } /* No end line: libssh2 stops before decoding. */
        size = libssh2_line(text, length, &offset, &line);
        if(libssh2_line_is(line, size, "-----END OPENSSH PRIVATE KEY-----")) break;
        source += size;
        for(size_t i = 0; i < size; i++) {
            int value = base64_value((unsigned char)line[i]);
            if(value < 0) continue;
            accumulator = (accumulator << 6) | (unsigned int)value;
            if(++symbols % 4 == 0) {
                decoded[produced++] = (unsigned char)(accumulator >> 16);
                decoded[produced++] = (unsigned char)(accumulator >> 8);
                decoded[produced++] = (unsigned char)accumulator;
                accumulator = 0;
            }
        }
    }
    /* `_libssh2_base64_decode` (misc.c:389) allocates (source / 4) * 3 + 1 bytes for the joined
     * line text, `=` and other skipped characters included, and after `symbols` base64 symbols
     * has written 3 * (symbols / 4) + symbols % 4 of them (misc.c:401-414): unpadded base64
     * ending in 2 or 3 symbols writes past its buffer. */
    if(symbols / 4 * 3 + symbols % 4 > source / 4 * 3 + 1 || symbols % 4 == 1) { free(decoded); return RC_SFTP_KEY_DAMAGED; }
    if(symbols % 4 == 2) decoded[produced++] = (unsigned char)(accumulator >> 4);
    if(symbols % 4 == 3) { decoded[produced++] = (unsigned char)(accumulator >> 10); decoded[produced++] = (unsigned char)(accumulator >> 2); }
    Frame f = { decoded, produced, 0 };
    const unsigned char *cipher, *kdf, *options, *blob;
    size_t cipher_size, kdf_size, options_size, blob_size;
    int status = RC_SFTP_KEY_DAMAGED;
    uint32_t keys;
    static const char magic[] = "openssh-key-v1"; /* With its NUL: 15 bytes. */
    if(produced < sizeof(magic) || memcmp(decoded, magic, sizeof(magic))) goto done;
    f.offset = sizeof(magic);
    if(!frame_name(&f, &cipher, &cipher_size) || !frame_name(&f, &kdf, &kdf_size) ||
       !frame_blob(&f, 0, 1024 + 8, &options, &options_size)) goto done;
    int unencrypted = frame_is(cipher, cipher_size, "none");
    if(frame_is(kdf, kdf_size, "none")) {
        if(!unencrypted || options_size) goto done;
    } else if(frame_is(kdf, kdf_size, "bcrypt")) {
        Frame o = { options, options_size, 0 };
        const unsigned char *salt;
        size_t salt_size;
        uint32_t rounds;
        if(unencrypted || !frame_blob(&o, 1, 1024, &salt, &salt_size) || !frame_u32(&o, &rounds) ||
           o.offset != o.length || !rounds) goto done;
        if(rounds > RC_SFTP_BCRYPT_MAX_ROUNDS) { status = RC_SFTP_KEY_UNSUPPORTED; goto done; }
    } else if(!unencrypted) {
        status = RC_SFTP_KEY_UNSUPPORTED; /* An unknown KDF never reaches bcrypt. */
        goto done;
    } else goto done;
    if(!frame_u32(&f, &keys) || keys != 1 || !frame_blob(&f, 1, 16384, &blob, &blob_size) ||
       !frame_blob(&f, 1, SIZE_MAX, &blob, &blob_size)) goto done;
    /* AES-GCM and ChaCha20-Poly1305 append a 16-byte tag; nothing else may follow. */
    int tagged = (cipher_size > 16 && !memcmp(cipher + cipher_size - 16, "-gcm@openssh.com", 16)) ||
                 frame_is(cipher, cipher_size, "chacha20-poly1305@openssh.com");
    if(f.length - f.offset != (tagged ? 16u : 0u)) goto done;
    status = 0;
done:
    memset(decoded, 0, produced);
    free(decoded);
    return status;
}
int rc_sftp_validate_private_key(const void *key, size_t length, const char *passphrase) {
    if(!ready() || !key || !length || length > 1024 * 1024) return RC_SFTP_INVALID_KEY;
    int framing = check_openssh_frame(key, length);
    if(framing) return framing;
    LIBSSH2_SESSION *session = libssh2_session_init();
    if(!session) return RC_SFTP_IO;
    unsigned char *method = NULL, *public_key = NULL;
    size_t method_length = 0, public_length = 0;
    ERR_clear_error();
    int result = _libssh2_pub_priv_keyfilememory(session, &method, &method_length, &public_key, &public_length,
                                               key, length, passphrase ? passphrase : "");
    ERR_clear_error();
    int status = !result ? (usable_key_method(method, method_length) ? 0 : RC_SFTP_KEY_UNSUPPORTED)
        : result == LIBSSH2_ERROR_KEYFILE_AUTH_FAILED ? RC_SFTP_KEY_PASSPHRASE : RC_SFTP_INVALID_KEY;
    if(method) libssh2_free(session, method);
    if(public_key) libssh2_free(session, public_key);
    libssh2_session_free(session);
    return status;
}
/* The handshake, then the trusted host key check: nothing authenticates before it passes. */
static int verified_handshake(RCSftpConnection *c, const char *host, int port, const char *user,
                              const void *trusted, size_t trusted_length, RCSftpOperation *op) {
    if(!trusted || !trusted_length || !user || !*user) return RC_SFTP_HOST_KEY;
    /* Select the previously trusted algorithm before key exchange. A server
     * offering several keys must not appear changed just because client
     * preference order changed when migrating from NIOSSH. */
    const unsigned char *wire = trusted;
    if(trusted_length < 4) return RC_SFTP_HOST_KEY;
    size_t algorithm_length = ((size_t)wire[0] << 24) | ((size_t)wire[1] << 16) | ((size_t)wire[2] << 8) | wire[3];
    if(!algorithm_length || algorithm_length > 64 || algorithm_length > trusted_length - 4) return RC_SFTP_HOST_KEY;
    char algorithm[65];
    memcpy(algorithm, wire + 4, algorithm_length); algorithm[algorithm_length] = 0;
    const char *preference = !strcmp(algorithm, "ssh-rsa") ? "rsa-sha2-512,rsa-sha2-256,ssh-rsa" : algorithm;
    int status = handshake(c, host, port, preference, op);
    if(status) return status;
    size_t actual_length = 0;
    const void *actual = rc_sftp_host_key(c, &actual_length);
    if(!actual || actual_length != trusted_length || memcmp(actual, trusted, trusted_length)) return RC_SFTP_HOST_KEY;
    return 0;
}
static int open_sftp(RCSftpConnection *c, RCSftpOperation *op) {
    int status;
    for(;;) {
        if((status = check(op))) return status;
        c->sftp = libssh2_sftp_init(c->session);
        if(c->sftp) return 0;
        if(libssh2_session_last_errno(c->session) != LIBSSH2_ERROR_EAGAIN) return RC_SFTP_IO;
        if((status = wait_socket(c, op, 0))) return status;
    }
}
int rc_sftp_connect(RCSftpConnection *c, const char *host, int port, const char *user, const char *password, size_t password_length,
                    const void *key, size_t key_length, const char *passphrase,
                    const void *trusted, size_t trusted_length, RCSftpOperation *op) {
    int status = verified_handshake(c, host, port, user, trusted, trusted_length, op);
    if(status) return status;
    if(key) {
        if((status = rc_sftp_validate_private_key(key, key_length, passphrase))) return status;
        RETRY_INT(c, op, libssh2_userauth_publickey_frommemory(c->session, user, strlen(user), NULL, 0,
                                                             key, key_length, passphrase ? passphrase : ""), status);
    } else {
        if(!password) return RC_SFTP_AUTH;
        RETRY_INT(c, op, libssh2_userauth_password_ex(c->session, user, (unsigned int)strlen(user), password,
                                                    (unsigned int)password_length, NULL), status);
    }
    if(status) return status <= -2000 ? status : RC_SFTP_AUTH;
    return open_sftp(c, op);
}

/* SSH agent (#220). libssh2 1.11.1 talks to the agent over a blocking Unix socket through
 * the session's send/recv callbacks. While the agent is in use these callbacks replace the
 * defaults: the SSH socket keeps exactly libssh2's default behaviour, and every agent wait
 * polls in steps of at most 100 ms against the operation's deadline and cancellation. They
 * never return -EAGAIN for the agent: libssh2 would restart a partly sent request. A
 * cancelled or expired wait fails hard, and the caller discards the session. */
#define RC_SFTP_AGENT_MAX_REPLY (256 * 1024)
static ssize_t agent_io(RCSftpConnection *c, int fd, void *buffer, size_t length, int sending) {
    RCSftpOperation *op = c->agent_operation;
    if(!op) return -ECANCELED;
    if(sending) {
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
        fcntl(fd, F_SETFD, FD_CLOEXEC);
        c->agent_length_bytes = 0;
    } else if(c->agent_length_bytes < sizeof(c->agent_length) && length > sizeof(c->agent_length) - c->agent_length_bytes) {
        /* The first four bytes of a reply are its length: read them alone to check it. */
        length = sizeof(c->agent_length) - c->agent_length_bytes;
    }
    for(;;) {
        if(check(op)) return -ECANCELED;
        ssize_t result = sending ? send(fd, buffer, length, MSG_DONTWAIT) : recv(fd, buffer, length, MSG_DONTWAIT);
        if(result > 0) {
            if(!sending && c->agent_length_bytes < sizeof(c->agent_length)) {
                memcpy(c->agent_length + c->agent_length_bytes, buffer, (size_t)result);
                c->agent_length_bytes += (size_t)result;
                if(c->agent_length_bytes == sizeof(c->agent_length)) {
                    uint32_t reply = ((uint32_t)c->agent_length[0] << 24) | ((uint32_t)c->agent_length[1] << 16) |
                                     ((uint32_t)c->agent_length[2] << 8) | c->agent_length[3];
                    if(reply > RC_SFTP_AGENT_MAX_REPLY) return -EMSGSIZE;
                }
            }
            return result;
        }
        if(result == 0) return sending ? -EIO : -ECONNRESET;
        if(errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) return errno ? -errno : -EIO;
        struct pollfd wait = { .fd = fd, .events = sending ? POLLOUT : POLLIN };
        int64_t remaining = op->deadline - now_ms();
        if(poll(&wait, 1, remaining <= 0 ? 0 : remaining < 100 ? (int)remaining : 100) < 0 && errno != EINTR) return -EIO;
    }
}
static LIBSSH2_SEND_FUNC(agent_session_send) {
    RCSftpConnection *c = abstract ? *abstract : NULL;
    if(c && socket != c->socket) return agent_io(c, socket, (void *)buffer, length, 1);
    /* libssh2's default `_libssh2_send`. */
    ssize_t result = send(socket, buffer, length, flags);
    if(result >= 0) return result;
    int error = errno;
    return error == EINTR || error == EAGAIN || error == EWOULDBLOCK ? -EAGAIN : -error;
}
static LIBSSH2_RECV_FUNC(agent_session_recv) {
    RCSftpConnection *c = abstract ? *abstract : NULL;
    if(c && socket != c->socket) return agent_io(c, socket, buffer, length, 0);
    /* libssh2's default `_libssh2_recv`. */
    ssize_t result = recv(socket, buffer, length, flags);
    if(result >= 0) return result;
    int error = errno;
    return error == EINTR || error == ENOENT || error == EAGAIN || error == EWOULDBLOCK ? -EAGAIN : -error;
}
static int agent_authenticate(RCSftpConnection *c, const char *user, const char *path, RCSftpOperation *op) {
    /* Without a path libssh2 would read SSH_AUTH_SOCK itself; a longer one it would truncate. */
    if(!path || !*path || strlen(path) >= sizeof(((struct sockaddr_un *)0)->sun_path)) return RC_SFTP_AGENT_UNAVAILABLE;
    if(!(c->agent = libssh2_agent_init(c->session))) return RC_SFTP_IO;
    libssh2_agent_set_identity_path(c->agent, path);
    const char *stored = libssh2_agent_get_identity_path(c->agent);
    if(!stored || strcmp(stored, path)) return RC_SFTP_IO;
    if(libssh2_agent_connect(c->agent)) return RC_SFTP_AGENT_UNAVAILABLE;
    int status;
    RETRY_INT(c, op, libssh2_agent_list_identities(c->agent), status);
    /* A wait the operation ended reports its timeout or cancellation, not a missing agent. */
    if(status) { int ended = check(op); return status <= -2000 ? status : ended ? ended : RC_SFTP_AGENT_UNAVAILABLE; }
    struct libssh2_agent_publickey *identity = NULL, *previous = NULL;
    int tried = 0;
    for(;;) {
        if((status = check(op))) return status;
        int next = libssh2_agent_get_identity(c->agent, &identity, previous);
        if(next == 1) break;
        if(next < 0) return RC_SFTP_AGENT_UNAVAILABLE;
        previous = identity; tried = 1;
        RETRY_INT(c, op, libssh2_agent_userauth(c->agent, user, identity), status);
        if(!status) return 0;
        if(status <= -2000) return status;
        /* Refused by the server or the agent: try the next identity. */
    }
    return tried ? RC_SFTP_AGENT_REJECTED : RC_SFTP_AGENT_EMPTY;
}
int rc_sftp_connect_agent(RCSftpConnection *c, const char *host, int port, const char *user, const char *path,
                          const void *trusted, size_t trusted_length, RCSftpOperation *op) {
    int status = verified_handshake(c, host, port, user, trusted, trusted_length, op);
    if(status) return status;
    if(c->agent) return RC_SFTP_IO;
    void **abstract = libssh2_session_abstract(c->session);
    void *previous_abstract = *abstract;
    *abstract = c;
    c->agent_operation = op;
    c->agent_length_bytes = 0;
    libssh2_cb_generic *default_send = libssh2_session_callback_set2(c->session, LIBSSH2_CALLBACK_SEND, (libssh2_cb_generic *)agent_session_send);
    libssh2_cb_generic *default_recv = libssh2_session_callback_set2(c->session, LIBSSH2_CALLBACK_RECV, (libssh2_cb_generic *)agent_session_recv);
    status = agent_authenticate(c, user, path, op);
    if(c->agent) {
        libssh2_agent_disconnect(c->agent);
        libssh2_agent_free(c->agent);
        c->agent = NULL;
    }
    libssh2_session_callback_set2(c->session, LIBSSH2_CALLBACK_SEND, default_send);
    libssh2_session_callback_set2(c->session, LIBSSH2_CALLBACK_RECV, default_recv);
    c->agent_operation = NULL;
    *abstract = previous_abstract;
    if(status) return status <= -2000 ? status : RC_SFTP_AUTH;
    return open_sftp(c, op);
}
/* Only a complete status reply distinguishes a refusal from a protocol error. */
static int answered(RCSftpConnection *c, int result) {
    if(!result) return 1;
    if(result != LIBSSH2_ERROR_SFTP_PROTOCOL) return 0;
    unsigned long code = libssh2_sftp_last_error(c->sftp);
    return code != LIBSSH2_FX_OK && code != LIBSSH2_FX_NO_CONNECTION && code != LIBSSH2_FX_CONNECTION_LOST;
}
static int remote_error(RCSftpConnection *c, int result) {
    if(!result || result <= -2000) return result;
    if(!answered(c, result)) return RC_SFTP_IO;
    switch(libssh2_sftp_last_error(c->sftp)) {
        case LIBSSH2_FX_NO_SUCH_FILE:
        case LIBSSH2_FX_NO_SUCH_PATH: return RC_SFTP_MISSING;
        case LIBSSH2_FX_PERMISSION_DENIED:
        case LIBSSH2_FX_WRITE_PROTECT: return RC_SFTP_PERMISSION_DENIED;
        case LIBSSH2_FX_FILE_ALREADY_EXISTS: return RC_SFTP_COLLISION;
        case LIBSSH2_FX_NO_SPACE_ON_FILESYSTEM: return RC_SFTP_SERVER_NO_SPACE;
        case LIBSSH2_FX_QUOTA_EXCEEDED: return RC_SFTP_QUOTA_EXCEEDED;
        case LIBSSH2_FX_OP_UNSUPPORTED: return RC_SFTP_UNSUPPORTED;
        /* OpenSSH also sends BAD_MESSAGE for ordinary invalid names. */
        default: return RC_SFTP_REFUSED;
    }
}
/* `mode` is requested only when `flags` create a file; the server applies its umask. */
static LIBSSH2_SFTP_HANDLE *open_remote(RCSftpConnection *c, const char *path, unsigned long flags, long mode, int kind,
                                       RCSftpOperation *op, int *status) {
    for(;;) {
        if((*status = check(op))) return NULL;
        LIBSSH2_SFTP_HANDLE *handle = libssh2_sftp_open_ex(c->sftp, path, (unsigned int)strlen(path), flags, mode & 0777, kind);
        if(handle) { *status = 0; return handle; }
        int result = libssh2_session_last_errno(c->session);
        if(result != LIBSSH2_ERROR_EAGAIN) { *status = result ? remote_error(c, result) : RC_SFTP_IO; return NULL; }
        if((*status = wait_socket(c, op, 0))) return NULL;
    }
}
static int close_remote(RCSftpConnection *c, LIBSSH2_SFTP_HANDLE *file, RCSftpOperation *op) {
    int status;
    RETRY_INT(c, op, libssh2_sftp_close_handle(file), status);
    return status <= -2000 ? status : (status ? RC_SFTP_IO : 0);
}
/* A refusal or local failure is recoverable only after an acknowledged CLOSE.
 * Never append a CLOSE to a possibly half-sent request. */
static int failed_handle(RCSftpConnection *c, LIBSSH2_SFTP_HANDLE *file, RCSftpOperation *op,
                         int status, int uncertain, int uploading) {
    int closed = check(op);
    if(!closed) closed = uncertain ? RC_SFTP_IO : close_remote(c, file, op);
    if(op->draining && closed) return RC_SFTP_CANCELLED;
    /* These end the session anyway and say more than the failed close. */
    if(status == RC_SFTP_SIZE_CHANGED || status == RC_SFTP_LIMIT) return status;
    if(closed) return uploading ? RC_SFTP_INCOMPLETE : closed;
    return status;
}
/* On an interrupted protocol request the session is no longer reusable. The
 * Swift owner discards it; shutdown/free releases all outstanding handles. */
void rc_sftp_listing_destroy(RCSftpListing *listing) {
    if(!listing) return;
    for(size_t i = 0; i < listing->count; i++) free(listing->entries[i].name);
    free(listing->entries); listing->entries = NULL; listing->count = 0;
}
int rc_sftp_list(RCSftpConnection *c, const char *path, RCSftpListing *listing, RCSftpOperation *op) {
    if(!c || !c->sftp) return RC_SFTP_NOT_CONNECTED;
    int status = 0;
    LIBSSH2_SFTP_HANDLE *directory = open_remote(c, path, 0, 0600, LIBSSH2_SFTP_OPENDIR, op, &status);
    if(!directory) return status;
    char name[16385]; size_t total = 0, capacity = 0;
    for(;;) {
        LIBSSH2_SFTP_ATTRIBUTES attrs;
        int length;
        RETRY_INT(c, op, libssh2_sftp_readdir_ex(directory, name, sizeof(name) - 1, NULL, 0, &attrs), length);
        if(length <= 0) { status = remote_error(c, length); break; }
        if((length == 1 && name[0] == '.') || (length == 2 && !memcmp(name, "..", 2))) continue;
        total += (size_t)length;
        if(listing->count >= 100000 || total > 16 * 1024 * 1024) { status = RC_SFTP_LIMIT; break; }
        if(listing->count == capacity) {
            size_t next = capacity ? capacity * 2 : 64;
            void *entries = realloc(listing->entries, next * sizeof(*listing->entries));
            if(!entries) { status = RC_SFTP_IO; break; }
            listing->entries = entries; capacity = next;
        }
        char *copy = malloc((size_t)length + 1);
        if(!copy) { status = RC_SFTP_IO; break; }
        memcpy(copy, name, (size_t)length); copy[length] = 0;
        listing->entries[listing->count++] = (RCSftpEntry){ .name = copy, .name_length = (size_t)length,
            .size = attrs.filesize, .mode = (uint32_t)attrs.permissions,
            .modified = attrs.mtime, .has_modified = !!(attrs.flags & LIBSSH2_SFTP_ATTR_ACMODTIME),
            .has_size = !!(attrs.flags & LIBSSH2_SFTP_ATTR_SIZE), .has_mode = !!(attrs.flags & LIBSSH2_SFTP_ATTR_PERMISSIONS) };
    }
    return status ? failed_handle(c, directory, op, status, status == RC_SFTP_IO, 0) : close_remote(c, directory, op);
}
/* The end of a cancelled transfer (#217). `clean`: every libssh2 call ran to its end
 * without leaving a request half sent. Only then, and only when the open handle closes
 * with the server's OK, does the session stay usable. A server answers the requests on
 * one handle in order (OpenSSH sftp-server does), so the replies to earlier reads and
 * writes arrived before that OK; `libssh2_sftp_close_handle` drops them with the handle,
 * and libssh2 discards any later reply by its request id. Otherwise the caller discards
 * the session, which releases the handle without any remote pathname operation. */
static int cancelled_end(RCSftpConnection *c, LIBSSH2_SFTP_HANDLE *file, int clean, RCSftpOperation *op) {
    if(!clean) return RC_SFTP_CANCELLED;
    if(file && close_remote(c, file, op)) return RC_SFTP_CANCELLED;
    return RC_SFTP_CANCELLED_USABLE;
}
/* The most a single `libssh2_sftp_read` sends: at most ten pipelined READ requests of
 * up to 281 bytes each (a 256-byte handle). With at least this much send window before
 * the call, libssh2 never splits one of them, so a cancelled download stops without a
 * half-sent request. A smaller window keeps the old rule: cancellation discards the session. */
#define RC_SFTP_READ_WINDOW 16384
static int read_window_low(RCSftpConnection *c) {
    LIBSSH2_CHANNEL *channel = libssh2_sftp_get_channel(c->sftp);
    return !channel || libssh2_channel_window_write_ex(channel, NULL) < RC_SFTP_READ_WINDOW;
}
/* OpenSSH may report only FAILURE for an existing destination. Probe once,
 * never truncate or unlink. An unanswered probe takes precedence. */
static int probe_collision(RCSftpConnection *c, const char *path, int refusal, RCSftpOperation *op) {
    LIBSSH2_SFTP_ATTRIBUTES existing;
    int result;
    RETRY_INT(c, op, libssh2_sftp_stat_ex(c->sftp, path, (unsigned int)strlen(path), LIBSSH2_SFTP_LSTAT, &existing), result);
    if(op->draining) return cancelled_end(c, NULL, answered(c, result), op);
    if(!result) return RC_SFTP_COLLISION;
    return answered(c, result) ? refusal : remote_error(c, result);
}
static int download(RCSftpConnection *c, const char *path, int fd, uint64_t *bytes, int follow, RCSftpOperation *op) {
    if(!c || !c->sftp) return RC_SFTP_NOT_CONNECTED;
    LIBSSH2_SFTP_ATTRIBUTES attrs;
    int status;
    RETRY_INT(c, op, libssh2_sftp_stat_ex(c->sftp, path, (unsigned int)strlen(path), follow ? LIBSSH2_SFTP_STAT : LIBSSH2_SFTP_LSTAT, &attrs), status);
    if(op->draining) return cancelled_end(c, NULL, answered(c, status), op);
    if(status) return remote_error(c, status);
    if(!(attrs.flags & LIBSSH2_SFTP_ATTR_PERMISSIONS) || !LIBSSH2_SFTP_S_ISREG(attrs.permissions)) return RC_SFTP_NOT_REGULAR;
    if((status = stopping(op))) return status;
    LIBSSH2_SFTP_HANDLE *file = open_remote(c, path, LIBSSH2_FXF_READ, 0600, LIBSSH2_SFTP_OPENFILE, op, &status);
    if(op->draining) return cancelled_end(c, file, file || answered(c, libssh2_session_last_errno(c->session)), op);
    if(!file) return status;
    LIBSSH2_SFTP_ATTRIBUTES opened;
    uint64_t count = 0;
    /* Once set, a cancellation discards the session: a request may be half sent. */
    int uncertain = 0;
    if((status = stopping(op))) goto done;
    RETRY_INT(c, op, libssh2_sftp_fstat(file, &opened), status);
    if(op->draining) return cancelled_end(c, file, answered(c, status), op);
    if(status) { status = remote_error(c, status); goto done; }
    if(!(opened.flags & LIBSSH2_SFTP_ATTR_PERMISSIONS) || !LIBSSH2_SFTP_S_ISREG(opened.permissions)) {
        status = RC_SFTP_NOT_REGULAR;
        goto done;
    }
    if((attrs.flags & opened.flags & LIBSSH2_SFTP_ATTR_SIZE) && attrs.filesize != opened.filesize) {
        status = RC_SFTP_SIZE_CHANGED;
        goto done;
    }
    char buffer[65536];
    for(;;) {
        ssize_t length;
        if((status = stopping(op))) goto done;
        RETRY_INT(c, op, (uncertain |= read_window_low(c), libssh2_sftp_read(file, buffer, sizeof(buffer))), length);
        /* The data of a cancelled read is dropped: never written, never reported. */
        if(op->draining) return cancelled_end(c, file, length >= 0 && !uncertain, op);
        if(length < 0) { status = remote_error(c, (int)length); goto done; }
        if(!length) break;
        if((opened.flags & LIBSSH2_SFTP_ATTR_SIZE) && (count > opened.filesize || (uint64_t)length > opened.filesize - count)) {
            status = RC_SFTP_SIZE_CHANGED;
            goto done;
        }
        size_t offset = 0;
        while(offset < (size_t)length) {
            if((status = stopping(op))) goto done;
            ssize_t written = write(fd, buffer + offset, (size_t)length - offset);
            if(written <= 0) {
                int error = written < 0 ? errno : EIO;
                if(error == EINTR) continue;
                op->local_error = error;
                status = RC_SFTP_LOCAL_WRITE;
                goto done;
            }
            offset += (size_t)written;
        }
        count += (uint64_t)length;
        op->deadline = now_ms() + op->timeout;
        if(op->progress) op->progress(op->progress_context, count);
    }
    if((opened.flags & LIBSSH2_SFTP_ATTR_SIZE) && count != opened.filesize) {
        status = RC_SFTP_SIZE_CHANGED;
        goto done;
    }
done:
    if(status == RC_SFTP_CANCELLED_USABLE) return cancelled_end(c, file, !uncertain, op);
    if(!status) {
        status = close_remote(c, file, op);
        /* Cancelled while the handle closed: the session is usable only after the server's OK. */
        if(op->draining) return status ? RC_SFTP_CANCELLED : RC_SFTP_CANCELLED_USABLE;
        if(status) return status;
        *bytes = count;
        return 0;
    }
    return failed_handle(c, file, op, status, uncertain || status == RC_SFTP_IO, 0);
}
/* Download and upload drain after a cancellation (`check`); nothing else does. */
static void soft(RCSftpOperation *op, int enable) { if(op) op->soft = enable; }
int rc_sftp_download(RCSftpConnection *c, const char *path, int fd, uint64_t *bytes, RCSftpOperation *op) {
    soft(op, 1);
    int status = download(c, path, fd, bytes, 0, op);
    soft(op, 0);
    return status;
}
int rc_sftp_download_target(RCSftpConnection *c, const char *path, int fd, uint64_t *bytes, RCSftpOperation *op) {
    soft(op, 1);
    int status = download(c, path, fd, bytes, 1, op);
    soft(op, 0);
    return status;
}
/* `mode` < 0 requests the local file's bits; otherwise exactly `mode & 0777`, also set on the
 * open handle so that the server's umask does not narrow it (#219). */
static int upload(RCSftpConnection *c, const char *path, int fd, long mode, int *time_kept, RCSftpOperation *op) {
    if(time_kept) *time_kept = 0;
    if(!c || !c->sftp) return RC_SFTP_NOT_CONNECTED;
    struct stat attrs;
    if(fstat(fd, &attrs) || !S_ISREG(attrs.st_mode)) return RC_SFTP_NOT_REGULAR;
    int status;
    if((status = stopping(op))) return status;
    /* Request the local permission bits (never setuid, setgid or sticky). */
    LIBSSH2_SFTP_HANDLE *file = open_remote(c, path, LIBSSH2_FXF_WRITE | LIBSSH2_FXF_CREAT | LIBSSH2_FXF_EXCL,
                                           mode < 0 ? (long)(attrs.st_mode & 0777) : (mode & 0777), LIBSSH2_SFTP_OPENFILE, op, &status);
    if(op->draining) return cancelled_end(c, file, file || answered(c, libssh2_session_last_errno(c->session)), op);
    if(!file) {
        if(status == RC_SFTP_MISSING || status == RC_SFTP_IO || status == RC_SFTP_TIMEOUT || status == RC_SFTP_CANCELLED)
            return status;
        return probe_collision(c, path, status, op);
    }
    int uncertain = 0;
    if(mode >= 0) {
        /* A server that refuses it keeps the bits it created the file with; the caller
         * compares them afterwards. An interrupted request leaves an unusable session. */
        LIBSSH2_SFTP_ATTRIBUTES bits = { .flags = LIBSSH2_SFTP_ATTR_PERMISSIONS, .permissions = (unsigned long)(mode & 0777) };
        int set;
        if((status = stopping(op))) goto done;
        RETRY_INT(c, op, libssh2_sftp_fsetstat(file, &bits), set);
        if(op->draining) return cancelled_end(c, file, answered(c, set), op);
        if(!answered(c, set)) { uncertain = 1; status = RC_SFTP_INCOMPLETE; goto done; }
    }
    char buffer[65536];
    uint64_t count = 0;
    status = 0;
    for(;;) {
        /* Blocks start and end with every write acknowledged: nothing is in flight here. */
        if((status = stopping(op))) goto done;
        ssize_t length = read(fd, buffer, sizeof(buffer));
        if(length < 0) {
            int error = errno;
            if(error == EINTR) continue;
            op->local_error = error;
            status = RC_SFTP_LOCAL_READ;
            goto done;
        }
        if(!length) break;
        size_t offset = 0;
        /* libssh2 drops pending writes after a refusal. A whole block plus up to
         * three request headers must fit or a dropped write may be half sent. */
        LIBSSH2_CHANNEL *channel = libssh2_sftp_get_channel(c->sftp);
        int low_window = !channel || libssh2_channel_window_write_ex(channel, NULL) < (size_t)length + 3 * 281;
        /* A cancellation finishes this block (at most 64 KiB, already read) and no more:
         * libssh2 completes a pipelined write only when it is called again with the rest. */
        while(offset < (size_t)length) {
            ssize_t written;
            RETRY_INT(c, op, libssh2_sftp_write(file, buffer + offset, (size_t)length - offset), written);
            if(written <= 0) {
                if(op->draining) return RC_SFTP_CANCELLED;
                uncertain = low_window || !written || !answered(c, (int)written);
                status = uncertain ? RC_SFTP_INCOMPLETE : remote_error(c, (int)written);
                goto done;
            }
            offset += (size_t)written;
            if(op->draining) continue;
            count += (uint64_t)written;
            op->deadline = now_ms() + op->timeout;
            if(op->progress) op->progress(op->progress_context, count);
        }
    }
    struct stat finished;
    if(count != (uint64_t)attrs.st_size || fstat(fd, &finished) || finished.st_size != attrs.st_size ||
       finished.st_mtimespec.tv_sec != attrs.st_mtimespec.tv_sec || finished.st_mtimespec.tv_nsec != attrs.st_mtimespec.tv_nsec) {
        status = RC_SFTP_INCOMPLETE;
        goto done;
    }
    /* After the last write, on the open handle: never through a name that could be a
     * link. The time comes from the open local descriptor. A server that refuses it
     * leaves a complete upload; an interrupted request leaves an unusable session. */
    if(attrs.st_mtimespec.tv_sec >= 0 && attrs.st_mtimespec.tv_sec <= UINT32_MAX) {
        /* SFTP v3 carries unsigned 32-bit seconds. */
        time_t accessed = attrs.st_atimespec.tv_sec >= 0 && attrs.st_atimespec.tv_sec <= UINT32_MAX
            ? attrs.st_atimespec.tv_sec : attrs.st_mtimespec.tv_sec;
        LIBSSH2_SFTP_ATTRIBUTES times = { .flags = LIBSSH2_SFTP_ATTR_ACMODTIME,
            .atime = (unsigned long)accessed, .mtime = (unsigned long)attrs.st_mtimespec.tv_sec };
        int set;
        if((status = stopping(op))) goto done;
        RETRY_INT(c, op, libssh2_sftp_fsetstat(file, &times), set);
        if(op->draining) return cancelled_end(c, file, answered(c, set), op);
        if(!answered(c, set)) { uncertain = 1; status = RC_SFTP_INCOMPLETE; goto done; }
        if(time_kept) *time_kept = set == 0;
    }
    if((status = stopping(op))) goto done;
    status = close_remote(c, file, op);
    /* Cancelled while the handle closed: the session is usable only after the server's OK. */
    if(op->draining) return status ? RC_SFTP_CANCELLED : RC_SFTP_CANCELLED_USABLE;
    return status ? RC_SFTP_INCOMPLETE : 0;
done:
    /* The file on the server stays as it is, under its own name (#44). */
    if(status == RC_SFTP_CANCELLED_USABLE) return cancelled_end(c, file, 1, op);
    return failed_handle(c, file, op, status, uncertain, 1);
}
int rc_sftp_upload(RCSftpConnection *c, const char *path, int fd, int *time_kept, RCSftpOperation *op) {
    soft(op, 1);
    int status = upload(c, path, fd, -1, time_kept, op);
    soft(op, 0);
    return status;
}
int rc_sftp_upload_mode(RCSftpConnection *c, const char *path, int fd, long mode, int *time_kept, RCSftpOperation *op) {
    if(mode < 0) return RC_SFTP_IO;
    soft(op, 1);
    int status = upload(c, path, fd, mode, time_kept, op);
    soft(op, 0);
    return status;
}

/* An idle session: answer what the server sent meanwhile (its own keep-alive
 * requests, window or rekey traffic), then send one keep-alive that asks for no
 * reply. A zero-length channel read only processes pending transport packets; it
 * consumes no SFTP payload. A closed peer, a server disconnect or a send error is
 * an error, after which the caller discards the session. */
int rc_sftp_keepalive(RCSftpConnection *c, RCSftpOperation *op) {
    if(!c || !c->session || !c->sftp) return RC_SFTP_NOT_CONNECTED;
    LIBSSH2_CHANNEL *channel = libssh2_sftp_get_channel(c->sftp);
    if(!channel) return RC_SFTP_NOT_CONNECTED;
    int status;
    char unused;
    for(;;) {
        if((status = check(op))) return status;
        ssize_t result = libssh2_channel_read_ex(channel, 0, &unused, 0);
        /* 0 is the end of the SFTP channel; anything but EAGAIN a transport failure. */
        if(result != LIBSSH2_ERROR_EAGAIN) return RC_SFTP_IO;
        /* EAGAIN while writing (a reply or window adjustment) must finish first. */
        if(!(libssh2_session_block_directions(c->session) & LIBSSH2_SESSION_BLOCK_OUTBOUND)) break;
        if((status = wait_socket(c, op, 0))) return status;
    }
    /* libssh2 keeps a partially written keep-alive that no later request could
     * complete, so send it only when the socket has room for it. */
    for(;;) {
        struct pollfd fd = { .fd = c->socket, .events = POLLOUT };
        int ready = poll(&fd, 1, 0);
        if(ready < 0 && errno != EINTR) return RC_SFTP_IO;
        if(ready > 0 && (fd.revents & (POLLERR | POLLHUP | POLLNVAL))) return RC_SFTP_IO;
        if(ready > 0 && (fd.revents & POLLOUT)) break;
        if((status = wait_socket(c, op, POLLOUT))) return status;
    }
    libssh2_keepalive_config(c->session, 0, 1);
    if(libssh2_keepalive_send(c->session, NULL)) return RC_SFTP_IO;
    return libssh2_session_block_directions(c->session) & LIBSSH2_SESSION_BLOCK_OUTBOUND ? RC_SFTP_IO : 0;
}

static int stat_path(RCSftpConnection *c, const char *path, RCSftpEntry *entry, int follow, RCSftpOperation *op) {
    if(!c || !c->sftp) return RC_SFTP_NOT_CONNECTED;
    LIBSSH2_SFTP_ATTRIBUTES attrs;
    int status;
    RETRY_INT(c, op, libssh2_sftp_stat_ex(c->sftp, path, (unsigned int)strlen(path), follow ? LIBSSH2_SFTP_STAT : LIBSSH2_SFTP_LSTAT, &attrs), status);
    if(status) return remote_error(c, status);
    *entry = (RCSftpEntry){ .size = attrs.filesize, .mode = (uint32_t)attrs.permissions,
        .has_size = !!(attrs.flags & LIBSSH2_SFTP_ATTR_SIZE), .has_mode = !!(attrs.flags & LIBSSH2_SFTP_ATTR_PERMISSIONS),
        .modified = attrs.mtime, .has_modified = !!(attrs.flags & LIBSSH2_SFTP_ATTR_ACMODTIME) };
    return 0;
}
int rc_sftp_stat(RCSftpConnection *c, const char *path, RCSftpEntry *entry, RCSftpOperation *op) {
    return stat_path(c, path, entry, 0, op);
}
int rc_sftp_stat_target(RCSftpConnection *c, const char *path, RCSftpEntry *entry, RCSftpOperation *op) {
    return stat_path(c, path, entry, 1, op);
}
int rc_sftp_mkdir(RCSftpConnection *c, const char *path, long mode, RCSftpOperation *op) {
    if(!c || !c->sftp) return RC_SFTP_NOT_CONNECTED;
    int status;
    RETRY_INT(c, op, libssh2_sftp_mkdir_ex(c->sftp, path, (unsigned int)strlen(path), mode & 0777), status);
    status = remote_error(c, status);
    return status == RC_SFTP_REFUSED ? probe_collision(c, path, status, op) : status;
}
int rc_sftp_rename(RCSftpConnection *c, const char *source, const char *target, int replace, RCSftpOperation *op) {
    if(!c || !c->sftp) return RC_SFTP_NOT_CONNECTED;
    int status;
    /* Standard SFTP rename with flags=0 must fail if the destination exists.
       Replacement uses the explicitly requested OpenSSH atomic extension only. */
    if(replace) {
        /* Unlike other calls, libssh2 1.11.1 posix_rename does not clear last_error.
         * A stale refusal would disguise a malformed reply as a complete status. */
        if(libssh2_sftp_last_error(c->sftp) != LIBSSH2_FX_OK) {
            RCSftpEntry entry;
            status = rc_sftp_stat(c, source, &entry, op);
            if(status) return status;
        }
        RETRY_INT(c, op, libssh2_sftp_posix_rename_ex(c->sftp, source, (unsigned int)strlen(source), target, (unsigned int)strlen(target)), status);
        /* No extension advertised: libssh2 returns a positive status without sending. */
        return status == LIBSSH2_FX_OP_UNSUPPORTED ? RC_SFTP_UNSUPPORTED : remote_error(c, status);
    } else {
        RETRY_INT(c, op, libssh2_sftp_rename_ex(c->sftp, source, (unsigned int)strlen(source), target, (unsigned int)strlen(target), 0), status);
    }
    status = remote_error(c, status);
    return status == RC_SFTP_REFUSED ? probe_collision(c, target, status, op) : status;
}
int rc_sftp_remove(RCSftpConnection *c, const char *path, int directory, RCSftpOperation *op) {
    if(!c || !c->sftp) return RC_SFTP_NOT_CONNECTED;
    int status;
    if(directory) {
        RETRY_INT(c, op, libssh2_sftp_rmdir_ex(c->sftp, path, (unsigned int)strlen(path)), status);
    } else {
        RETRY_INT(c, op, libssh2_sftp_unlink_ex(c->sftp, path, (unsigned int)strlen(path)), status);
    }
    return remote_error(c, status);
}
