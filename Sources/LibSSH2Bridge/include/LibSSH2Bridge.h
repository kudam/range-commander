#ifndef RC_LIBSSH2_BRIDGE_H
#define RC_LIBSSH2_BRIDGE_H
#include <stddef.h>
#include <stdint.h>

typedef struct RCSftpConnection RCSftpConnection;
typedef struct RCSftpOperation RCSftpOperation;
enum {
    RC_SFTP_IO = -2001, RC_SFTP_CANCELLED = -2002, RC_SFTP_TIMEOUT = -2003,
    RC_SFTP_AUTH = -2004, RC_SFTP_HOST_KEY = -2005, RC_SFTP_INVALID_KEY = -2006,
    RC_SFTP_COLLISION = -2007, RC_SFTP_NOT_REGULAR = -2008, RC_SFTP_SIZE_CHANGED = -2009,
    RC_SFTP_INCOMPLETE = -2010, RC_SFTP_NOT_CONNECTED = -2011, RC_SFTP_MISSING = -2012,
    RC_SFTP_LIMIT = -2013,
    /* A download or upload stopped after its cancellation, and the session stays usable (#217). */
    RC_SFTP_CANCELLED_USABLE = -2014,
    /* A private key that decodes to an algorithm the client cannot use (#220). */
    RC_SFTP_KEY_UNSUPPORTED = -2015,
    /* The pinned decoder reports a wrong passphrase (PEM and PKCS#8 only, #220). */
    RC_SFTP_KEY_PASSPHRASE = -2016,
    /* SSH agent (#220): no usable socket, no identity, or no identity the server accepted. */
    RC_SFTP_AGENT_UNAVAILABLE = -2017, RC_SFTP_AGENT_EMPTY = -2018, RC_SFTP_AGENT_REJECTED = -2019,
    /* An OpenSSH key container whose framing is broken: never given to the decoder (#220). */
    RC_SFTP_KEY_DAMAGED = -2020,
    /* Like MISSING, COLLISION and NOT_REGULAR, these leave the session usable.
     * With an open handle they require a clean channel and an acknowledged close. */
    RC_SFTP_PERMISSION_DENIED = -2021, RC_SFTP_REFUSED = -2022, RC_SFTP_SERVER_NO_SPACE = -2023,
    RC_SFTP_QUOTA_EXCEEDED = -2024, RC_SFTP_UNSUPPORTED = -2025,
    RC_SFTP_LOCAL_READ = -2026, RC_SFTP_LOCAL_WRITE = -2027
};
typedef struct {
    char *name;
    size_t name_length;
    uint64_t size;
    uint32_t mode;
    int has_size;
    int has_mode;
    uint64_t modified;
    int has_modified;
} RCSftpEntry;
typedef struct { RCSftpEntry *entries; size_t count; } RCSftpListing;

const char *rc_sftp_version(void);
RCSftpOperation *rc_sftp_operation_create(int64_t timeout_ms);
typedef void (*RCSftpProgress)(void *, uint64_t);
void rc_sftp_operation_progress(RCSftpOperation *, RCSftpProgress, void *);
/* Called at most once, on the connection's thread, when a cancelled download or upload
 * stops using its local descriptor. Its libssh2 calls may still run for a short time. */
typedef void (*RCSftpReleased)(void *);
void rc_sftp_operation_released(RCSftpOperation *, RCSftpReleased, void *);
/* errno for LOCAL_READ or LOCAL_WRITE since the last begin. */
int rc_sftp_operation_local_error(const RCSftpOperation *);
void rc_sftp_operation_begin(RCSftpOperation *);
/* A download or upload finishes its running libssh2 call, closes its remote handle and
 * returns RC_SFTP_CANCELLED_USABLE, or RC_SFTP_CANCELLED when that fails or takes longer
 * than a few seconds. Every other request returns at once and leaves the session unusable. */
void rc_sftp_operation_cancel(RCSftpOperation *operation);
/* Ends any request at once, a draining download or upload too; the session is then unusable. */
void rc_sftp_operation_abort(RCSftpOperation *operation);
void rc_sftp_operation_destroy(RCSftpOperation *operation);
RCSftpConnection *rc_sftp_create(void);
/* All connection functions, including destroy, must be serialized off the main thread. */
void rc_sftp_destroy(RCSftpConnection *connection);
int rc_sftp_observe(RCSftpConnection *, const char *host, int port, const char *host_algorithm, RCSftpOperation *);
const void *rc_sftp_host_key(RCSftpConnection *, size_t *length);
int rc_sftp_connect(RCSftpConnection *, const char *host, int port, const char *username,
                    const char *password, size_t password_length, const void *private_key, size_t private_key_length,
                    const char *passphrase, const void *trusted_key, size_t trusted_key_length,
                    RCSftpOperation *);
/* Signs in with the SSH agent at `agent_path` (never the environment), after the same host key
 * check as `rc_sftp_connect`. Agent requests use the operation's deadline and cancellation;
 * the agent connection is closed before this returns. */
int rc_sftp_connect_agent(RCSftpConnection *, const char *host, int port, const char *username, const char *agent_path,
                          const void *trusted_key, size_t trusted_key_length, RCSftpOperation *);
int rc_sftp_list(RCSftpConnection *, const char *path, RCSftpListing *, RCSftpOperation *);
/* lstat: a link is reported as itself. */
int rc_sftp_stat(RCSftpConnection *, const char *, RCSftpEntry *, RCSftpOperation *);
/* stat: follows a final link. Only for a path the user explicitly opened or selected. */
int rc_sftp_stat_target(RCSftpConnection *, const char *, RCSftpEntry *, RCSftpOperation *);
/* Requests `mode & 0777`; the server applies its umask. */
int rc_sftp_mkdir(RCSftpConnection *, const char *, long mode, RCSftpOperation *);
int rc_sftp_rename(RCSftpConnection *, const char *, const char *, int replace, RCSftpOperation *);
int rc_sftp_remove(RCSftpConnection *, const char *, int directory, RCSftpOperation *);
void rc_sftp_listing_destroy(RCSftpListing *);
/* Refuses a link: `path` itself must be a regular file. */
int rc_sftp_download(RCSftpConnection *, const char *path, int destination_fd, uint64_t *bytes, RCSftpOperation *);
/* Follows a final link of an explicitly selected item; its target must be a regular file. */
int rc_sftp_download_target(RCSftpConnection *, const char *path, int destination_fd, uint64_t *bytes, RCSftpOperation *);
/* Creates `path` exclusively, requesting the source file's permission bits & 0777, and
 * sets the source's modification time on the open handle. `time_kept` (may be NULL) is
 * 0 when the server refused the time; the upload itself still succeeded. */
int rc_sftp_upload(RCSftpConnection *, const char *path, int source_fd, int *time_kept, RCSftpOperation *);
/* The same upload, requesting `mode & 0777` instead of the source's bits and setting them on
 * the open handle, so the server's umask does not apply (#219: an edited copy keeps the remote
 * file's permissions). A server that refuses the bits leaves those it created the file with. */
int rc_sftp_upload_mode(RCSftpConnection *, const char *path, int source_fd, long mode, int *time_kept, RCSftpOperation *);
/* For an idle session only: answers pending server messages and sends one SSH
 * keep-alive without a reply. Any error leaves the session unusable. */
int rc_sftp_keepalive(RCSftpConnection *, RCSftpOperation *);
/* Uses the pinned library's own decoder. No network, files, logs or credential stores.
 * 0 for an RSA, Ed25519 or ECDSA nistp256/384/521 key; RC_SFTP_KEY_UNSUPPORTED for another
 * algorithm; RC_SFTP_KEY_PASSPHRASE when the decoder reports a wrong passphrase; otherwise
 * RC_SFTP_INVALID_KEY (the caller tells a damaged file from a wrong OpenSSH passphrase).
 * An OpenSSH container is checked first: a broken frame returns RC_SFTP_KEY_DAMAGED, a bcrypt
 * cost above RC_SFTP_BCRYPT_MAX_ROUNDS RC_SFTP_KEY_UNSUPPORTED, both without decoding. */
int rc_sftp_validate_private_key(const void *key, size_t length, const char *passphrase);
#endif
