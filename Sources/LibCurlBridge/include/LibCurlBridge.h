#ifndef LIB_CURL_BRIDGE_H
#define LIB_CURL_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

typedef struct RCFtpCancellation RCFtpCancellation;
/// One libcurl easy handle for one session. It keeps the session's control
/// connection between requests and must be used by one request at a time.
typedef struct RCFtpHandle RCFtpHandle;

/// Returns NULL if libcurl cannot be initialized.
RCFtpHandle *rc_ftp_handle_create(void);
/// Closes the handle's connections (QUIT, waiting at most a few seconds) and frees it.
/// Never call it while a request on the handle is running.
void rc_ftp_handle_destroy(RCFtpHandle *handle);

RCFtpCancellation *rc_ftp_cancellation_create(void);
typedef void (*RCFtpProgress)(void *, uint64_t);
void rc_ftp_cancellation_progress(RCFtpCancellation *, RCFtpProgress, void *);
void rc_ftp_cancellation_cancel(RCFtpCancellation *cancellation);
void rc_ftp_cancellation_destroy(RCFtpCancellation *cancellation);

/// Returns the bundled libcurl version, or NULL if initialization failed.
const char *rc_ftp_curl_version(void);

/// Returns non-zero when bundled libcurl supports FTP and, if requested, TLS.
/// The caller must still keep certificate verification enabled.
int rc_ftp_curl_supports(int require_tls);

/// Appends bytes to a descriptor without exceeding maximum_bytes. Returns 1
/// when the full chunk is written, 0 when it exceeds the cap, and -1 on I/O
/// failure. A zero maximum means unlimited output.
int rc_ftp_output_write(int file_descriptor,
                        const void *bytes,
                        size_t byte_count,
                        uint64_t maximum_bytes,
                        uint64_t *bytes_written);

/// Performs an FTP list or download to an already securely-created file
/// descriptor. Credentials are used only for the duration of this call; the
/// handle keeps only its connection, which libcurl reuses for the same server,
/// TLS settings and credentials.
/// `directory_listing` is 0 for a download, 1 for MLSD and 2 for LIST.
/// Returns 0 on success, a libcurl result code on transport failure, -1001
/// when required runtime support is unavailable, -1002 when output exceeds
/// the configured byte limit, or -1003 when the server rejects the MLSD
/// command itself (reply 500, 502 or 504).
int rc_ftp_curl_transfer(RCFtpHandle *handle,
                         const char *url,
                         const char *username,
                         const char *password,
                         const char *ca_file,
                         int passive_mode,
                         int require_tls,
                         int directory_listing,
                         int64_t timeout_milliseconds,
                         int64_t maximum_output_bytes,
                         int output_file_descriptor,
                         RCFtpCancellation *cancellation);

/// Streams an existing regular file descriptor to an FTP target using STOR.
int rc_ftp_curl_upload(RCFtpHandle *handle,
                       const char *url,
                       const char *username,
                       const char *password,
                       const char *ca_file,
                       int passive_mode,
                       int require_tls,
                       int64_t timeout_milliseconds,
                       int input_file_descriptor,
                       int64_t input_size,
                       RCFtpCancellation *cancellation);

/// Sends the newline-separated QUOTE commands. A command that starts with `*`
/// may fail without failing the request. With a non-NULL `response`, every
/// server response line of the request is copied there (at most
/// `response_capacity` bytes, or -1002) and its length stored in `response_length`.
int rc_ftp_curl_command(RCFtpHandle *handle,
                        const char *url,
                        const char *username,
                        const char *password,
                        const char *ca_file,
                        int passive_mode,
                        int require_tls,
                        int64_t timeout_milliseconds,
                        const char *command,
                        char *response,
                        size_t response_capacity,
                        size_t *response_length,
                        RCFtpCancellation *cancellation);

#endif
