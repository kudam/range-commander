#define _DARWIN_C_SOURCE
#include "LibCurlBridge.h"

#include <curl/curl.h>
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

struct RCFtpCancellation {
    _Atomic int cancelled;
    RCFtpProgress progress;
    void *progress_context;
};

struct RCFtpHandle {
    CURL *curl;
    int used;
};

typedef struct {
    char *bytes;
    size_t capacity;
    size_t length;
    int exceeded;
} RCFtpResponseCapture;

typedef struct {
    int file_descriptor;
    uint64_t maximum_bytes;
    uint64_t bytes_written;
    int output_limit_exceeded;
} RCFtpOutputContext;

/// A connection idle for longer is not reused: libcurl does not repeat an FTP request
/// that fails on a reused connection the server has closed. FTP servers usually keep an
/// idle session for 2 to 15 minutes, and libcurl's own check finds one the server closed.
#define RC_FTP_MAXIMUM_IDLE_SECONDS 60L

static pthread_once_t curl_initialization = PTHREAD_ONCE_INIT;
static CURLcode curl_initialization_result = CURLE_FAILED_INIT;

static void initialize_curl(void) {
    curl_initialization_result = curl_global_init(CURL_GLOBAL_DEFAULT);
}

static int ensure_curl_initialized(void) {
    if (pthread_once(&curl_initialization, initialize_curl) != 0) return 0;
    return curl_initialization_result == CURLE_OK;
}

RCFtpCancellation *rc_ftp_cancellation_create(void) {
    return calloc(1, sizeof(RCFtpCancellation));
}

void rc_ftp_cancellation_progress(RCFtpCancellation *c, RCFtpProgress progress, void *context) {
    if (!c) return;
    c->progress = progress;
    c->progress_context = context;
}

void rc_ftp_cancellation_cancel(RCFtpCancellation *cancellation) {
    if (cancellation) atomic_store_explicit(&cancellation->cancelled, 1, memory_order_release);
}

void rc_ftp_cancellation_destroy(RCFtpCancellation *cancellation) {
    free(cancellation);
}

RCFtpHandle *rc_ftp_handle_create(void) {
    if (!ensure_curl_initialized()) return NULL;
    RCFtpHandle *handle = calloc(1, sizeof(RCFtpHandle));
    if (!handle) return NULL;
    handle->curl = curl_easy_init();
    if (!handle->curl) {
        free(handle);
        return NULL;
    }
    return handle;
}

void rc_ftp_handle_destroy(RCFtpHandle *handle) {
    if (!handle) return;
    if (handle->used) {
        // Closing a healthy control connection sends QUIT and waits for the reply.
        // libcurl closes pooled connections with an internal handle that copies the
        // response timeout of the handle that last touched the pool; the upkeep call
        // makes that this short limit instead of libcurl's default of 60 seconds.
        curl_easy_reset(handle->curl);
        curl_easy_setopt(handle->curl, CURLOPT_NOSIGNAL, 1L);
        curl_easy_setopt(handle->curl, CURLOPT_SERVER_RESPONSE_TIMEOUT_MS, 5000L);
        curl_easy_upkeep(handle->curl);
    }
    curl_easy_cleanup(handle->curl);
    free(handle);
}

/// Starts a request on the session's handle: no option, callback or credential of
/// an earlier request survives, but its live connection does.
static CURL *begin_request(RCFtpHandle *handle) {
    curl_easy_reset(handle->curl);
    handle->used = 1;
    return handle->curl;
}

/// Drops this request's options, including credentials and callbacks that point to
/// its stack, before the handle waits for the next request.
static void end_request(CURL *curl) {
    curl_easy_reset(curl);
}

const char *rc_ftp_curl_version(void) {
    if (!ensure_curl_initialized()) return NULL;
    const curl_version_info_data *info = curl_version_info(CURLVERSION_NOW);
    return info ? info->version : NULL;
}

static int has_protocol(const curl_version_info_data *info, const char *name) {
    if (!info || !info->protocols) return 0;
    for (const char *const *protocol = info->protocols; *protocol; ++protocol) {
        if (curl_strequal(*protocol, name)) return 1;
    }
    return 0;
}

int rc_ftp_output_write(int file_descriptor,
                        const void *bytes,
                        size_t byte_count,
                        uint64_t maximum_bytes,
                        uint64_t *bytes_written) {
    if (file_descriptor < 0 || (!bytes && byte_count > 0) || !bytes_written) return -1;
    if (maximum_bytes > 0 &&
        (*bytes_written > maximum_bytes || (uint64_t)byte_count > maximum_bytes - *bytes_written)) {
        return 0;
    }

    size_t written = 0;
    const char *source = bytes;
    while (written < byte_count) {
        ssize_t result = write(file_descriptor, source + written, byte_count - written);
        if (result < 0 && errno == EINTR) continue;
        if (result <= 0) {
            *bytes_written += (uint64_t)written;
            return -1;
        }
        written += (size_t)result;
    }
    *bytes_written += (uint64_t)written;
    return 1;
}

int rc_ftp_curl_supports(int require_tls) {
    if (!ensure_curl_initialized()) return 0;
    const curl_version_info_data *info = curl_version_info(CURLVERSION_NOW);
    if (!has_protocol(info, "ftp")) return 0;
    if (require_tls && (!info->ssl_version ||
                        (info->features & CURL_VERSION_SSL) == 0)) return 0;
    return 1;
}

static size_t write_to_file(char *bytes, size_t size, size_t count, void *context) {
    RCFtpOutputContext *output = context;
    if (size != 0 && count > SIZE_MAX / size) return 0;
    size_t remaining = size * count;
    int write_result = rc_ftp_output_write(output->file_descriptor, bytes, remaining,
                                           output->maximum_bytes, &output->bytes_written);
    if (write_result == 0) {
        output->output_limit_exceeded = 1;
        return 0;
    }
    return write_result == 1 ? remaining : 0;
}

static size_t read_from_file(char *bytes, size_t size, size_t count, void *context) {
    int file_descriptor = *(int *)context;
    if (size != 0 && count > SIZE_MAX / size) return CURL_READFUNC_ABORT;
    size_t capacity = size * count;
    ssize_t result;
    do {
        result = read(file_descriptor, bytes, capacity);
    } while (result < 0 && errno == EINTR);
    return result < 0 ? CURL_READFUNC_ABORT : (size_t)result;
}

static int transfer_progress(void *context,
                             curl_off_t download_total,
                             curl_off_t download_now,
                             curl_off_t upload_total,
                             curl_off_t upload_now) {
    (void)download_total;
    (void)download_now;
    (void)upload_total;
    (void)upload_now;
    RCFtpCancellation *cancellation = context;
    if(cancellation && cancellation->progress) cancellation->progress(cancellation->progress_context, (uint64_t)(download_now + upload_now));
    return cancellation && atomic_load_explicit(&cancellation->cancelled, memory_order_acquire) ? 1 : 0;
}

// Some servers parse a whitespace-only RETR/STOR argument as missing.
// Keep the absolute path for leading spaces (including a root-level /%2F%20).
static long ftp_file_method(const char *url) {
    const char *leaf = strrchr(url, '/');
    if (leaf && (!strncmp(leaf, "/%20", 4) || !strncmp(leaf, "/%2F%20", 7)))
        return CURLFTPMETHOD_NOCWD;
    return CURLFTPMETHOD_SINGLECWD;
}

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
                         RCFtpCancellation *cancellation) {
    if (!handle || !url || !username || !password || output_file_descriptor < 0 ||
        timeout_milliseconds <= 0 || maximum_output_bytes < 0 ||
        directory_listing < 0 || directory_listing > 2 ||
        (directory_listing && maximum_output_bytes == 0)) {
        return (int)CURLE_BAD_FUNCTION_ARGUMENT;
    }
    if (!rc_ftp_curl_supports(require_tls)) return -1001;

    CURL *curl = begin_request(handle);
    CURLcode result = CURLE_OK;
    RCFtpOutputContext output = {
        .file_descriptor = output_file_descriptor,
        .maximum_bytes = (uint64_t)maximum_output_bytes,
        .bytes_written = 0,
        .output_limit_exceeded = 0
    };
#define SET_OPTION(option, value) \
    do { \
        result = curl_easy_setopt(curl, option, value); \
        if (result != CURLE_OK) goto cleanup; \
    } while (0)

    SET_OPTION(CURLOPT_URL, url);
    SET_OPTION(CURLOPT_USERNAME, username);
    SET_OPTION(CURLOPT_PASSWORD, password);
    SET_OPTION(CURLOPT_PROTOCOLS_STR, "ftp");
    SET_OPTION(CURLOPT_CONNECTTIMEOUT_MS, (long)timeout_milliseconds);
    // Also bounds each reply on a reused connection, which needs no connect.
    SET_OPTION(CURLOPT_SERVER_RESPONSE_TIMEOUT_MS, (long)timeout_milliseconds);
    SET_OPTION(CURLOPT_MAXAGE_CONN, RC_FTP_MAXIMUM_IDLE_SECONDS);
    SET_OPTION(CURLOPT_MAXCONNECTS, 1L);
    SET_OPTION(CURLOPT_LOW_SPEED_LIMIT, 1L);
    SET_OPTION(CURLOPT_LOW_SPEED_TIME, (long)((timeout_milliseconds + 999) / 1000));
    // Requests run off the main thread. Avoid process-wide signal handlers in libcurl.
    SET_OPTION(CURLOPT_NOSIGNAL, 1L);
    SET_OPTION(CURLOPT_FAILONERROR, 1L);
    SET_OPTION(CURLOPT_VERBOSE, 0L);
    SET_OPTION(CURLOPT_FTP_FILEMETHOD, ftp_file_method(url));
    SET_OPTION(CURLOPT_FTP_USE_EPSV, passive_mode ? 1L : 0L);
    if (!passive_mode) SET_OPTION(CURLOPT_FTPPORT, "-");
    SET_OPTION(CURLOPT_SSL_VERIFYPEER, 1L);
    SET_OPTION(CURLOPT_SSL_VERIFYHOST, 2L);
    if (ca_file && ca_file[0] != '\0') SET_OPTION(CURLOPT_CAINFO, ca_file);
    if (require_tls) {
        SET_OPTION(CURLOPT_USE_SSL, (long)CURLUSESSL_ALL);
        SET_OPTION(CURLOPT_FTPSSLAUTH, (long)CURLFTPAUTH_TLS);
    }
    SET_OPTION(CURLOPT_XFERINFOFUNCTION, transfer_progress);
    SET_OPTION(CURLOPT_XFERINFODATA, cancellation);
    SET_OPTION(CURLOPT_NOPROGRESS, 0L);
    SET_OPTION(CURLOPT_WRITEFUNCTION, write_to_file);
    SET_OPTION(CURLOPT_WRITEDATA, &output);
    SET_OPTION(CURLOPT_DIRLISTONLY, 0L);
    if (directory_listing) SET_OPTION(CURLOPT_CUSTOMREQUEST, directory_listing == 2 ? "LIST" : "MLSD");

    result = curl_easy_perform(curl);
    if (output.output_limit_exceeded) result = (CURLcode)-1002;
    // Only a server that rejects the MLSD command itself may be listed with LIST.
    // A refused directory (550) or any other failure keeps its own result.
    if (directory_listing == 1 && result == CURLE_FTP_COULDNT_RETR_FILE) {
        long response = 0;
        if (curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &response) == CURLE_OK &&
            (response == 500 || response == 502 || response == 504)) {
            result = (CURLcode)-1003;
        }
    }

cleanup:
    end_request(curl);
#undef SET_OPTION
    return (int)result;
}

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
                       RCFtpCancellation *cancellation) {
    if (!handle || !url || !username || !password || input_file_descriptor < 0 ||
        input_size < 0 || timeout_milliseconds <= 0) {
        return (int)CURLE_BAD_FUNCTION_ARGUMENT;
    }
    if (!rc_ftp_curl_supports(require_tls)) return -1001;

    CURL *curl = begin_request(handle);
    CURLcode result = CURLE_OK;
#define SET_UPLOAD_OPTION(option, value) \
    do { \
        result = curl_easy_setopt(curl, option, value); \
        if (result != CURLE_OK) goto upload_cleanup; \
    } while (0)
    SET_UPLOAD_OPTION(CURLOPT_URL, url);
    SET_UPLOAD_OPTION(CURLOPT_USERNAME, username);
    SET_UPLOAD_OPTION(CURLOPT_PASSWORD, password);
    SET_UPLOAD_OPTION(CURLOPT_PROTOCOLS_STR, "ftp");
    SET_UPLOAD_OPTION(CURLOPT_CONNECTTIMEOUT_MS, (long)timeout_milliseconds);
    SET_UPLOAD_OPTION(CURLOPT_SERVER_RESPONSE_TIMEOUT_MS, (long)timeout_milliseconds);
    SET_UPLOAD_OPTION(CURLOPT_MAXAGE_CONN, RC_FTP_MAXIMUM_IDLE_SECONDS);
    SET_UPLOAD_OPTION(CURLOPT_MAXCONNECTS, 1L);
    SET_UPLOAD_OPTION(CURLOPT_LOW_SPEED_LIMIT, 1L);
    SET_UPLOAD_OPTION(CURLOPT_LOW_SPEED_TIME, (long)((timeout_milliseconds + 999) / 1000));
    SET_UPLOAD_OPTION(CURLOPT_NOSIGNAL, 1L);
    SET_UPLOAD_OPTION(CURLOPT_FAILONERROR, 1L);
    SET_UPLOAD_OPTION(CURLOPT_VERBOSE, 0L);
    SET_UPLOAD_OPTION(CURLOPT_FTP_FILEMETHOD, ftp_file_method(url));
    SET_UPLOAD_OPTION(CURLOPT_FTP_USE_EPSV, passive_mode ? 1L : 0L);
    if (!passive_mode) SET_UPLOAD_OPTION(CURLOPT_FTPPORT, "-");
    SET_UPLOAD_OPTION(CURLOPT_SSL_VERIFYPEER, 1L);
    SET_UPLOAD_OPTION(CURLOPT_SSL_VERIFYHOST, 2L);
    if (ca_file && ca_file[0] != '\0') SET_UPLOAD_OPTION(CURLOPT_CAINFO, ca_file);
    if (require_tls) {
        SET_UPLOAD_OPTION(CURLOPT_USE_SSL, (long)CURLUSESSL_ALL);
        SET_UPLOAD_OPTION(CURLOPT_FTPSSLAUTH, (long)CURLFTPAUTH_TLS);
    }
    SET_UPLOAD_OPTION(CURLOPT_UPLOAD, 1L);
    SET_UPLOAD_OPTION(CURLOPT_INFILESIZE_LARGE, (curl_off_t)input_size);
    SET_UPLOAD_OPTION(CURLOPT_READFUNCTION, read_from_file);
    SET_UPLOAD_OPTION(CURLOPT_READDATA, &input_file_descriptor);
    SET_UPLOAD_OPTION(CURLOPT_XFERINFOFUNCTION, transfer_progress);
    SET_UPLOAD_OPTION(CURLOPT_XFERINFODATA, cancellation);
    SET_UPLOAD_OPTION(CURLOPT_NOPROGRESS, 0L);
    result = curl_easy_perform(curl);

upload_cleanup:
    end_request(curl);
#undef SET_UPLOAD_OPTION
    return (int)result;
}

/// libcurl passes every FTP response line to the header callback.
static size_t capture_response(char *bytes, size_t size, size_t count, void *context) {
    RCFtpResponseCapture *capture = context;
    if (size != 0 && count > SIZE_MAX / size) return 0;
    size_t length = size * count;
    if (length > capture->capacity - capture->length) {
        capture->exceeded = 1;
        return 0;
    }
    memcpy(capture->bytes + capture->length, bytes, length);
    capture->length += length;
    return length;
}

static size_t discard_response(void *bytes, size_t size, size_t count, void *context) {
    (void)bytes;
    (void)context;
    return size * count;
}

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
                        RCFtpCancellation *cancellation) {
    if (!handle || !url || !username || !password || !command || timeout_milliseconds <= 0 ||
        (response && !response_length)) {
        return (int)CURLE_BAD_FUNCTION_ARGUMENT;
    }
    if (response_length) *response_length = 0;
    RCFtpResponseCapture capture = { .bytes = response, .capacity = response_capacity, .length = 0, .exceeded = 0 };
    if (!rc_ftp_curl_supports(require_tls)) return -1001;

    struct curl_slist *quote = NULL;
    char *commands = strdup(command);
    if(!commands) return (int)CURLE_OUT_OF_MEMORY;
    char *save = NULL;
    for(char *part = strtok_r(commands, "\n", &save); part; part = strtok_r(NULL, "\n", &save)) {
        struct curl_slist *next = curl_slist_append(quote, part);
        if(!next) { curl_slist_free_all(quote); free(commands); return (int)CURLE_OUT_OF_MEMORY; }
        quote = next;
    }
    free(commands);
    if (!quote) return (int)CURLE_OUT_OF_MEMORY;

    CURL *curl = begin_request(handle);
    CURLcode result = CURLE_OK;
#define SET_COMMAND_OPTION(option, value) \
    do { \
        result = curl_easy_setopt(curl, option, value); \
        if (result != CURLE_OK) goto command_cleanup; \
    } while (0)
    SET_COMMAND_OPTION(CURLOPT_URL, url);
    SET_COMMAND_OPTION(CURLOPT_USERNAME, username);
    SET_COMMAND_OPTION(CURLOPT_PASSWORD, password);
    SET_COMMAND_OPTION(CURLOPT_PROTOCOLS_STR, "ftp");
    SET_COMMAND_OPTION(CURLOPT_CONNECTTIMEOUT_MS, (long)timeout_milliseconds);
    SET_COMMAND_OPTION(CURLOPT_TIMEOUT_MS, (long)timeout_milliseconds);
    SET_COMMAND_OPTION(CURLOPT_SERVER_RESPONSE_TIMEOUT_MS, (long)timeout_milliseconds);
    SET_COMMAND_OPTION(CURLOPT_MAXAGE_CONN, RC_FTP_MAXIMUM_IDLE_SECONDS);
    SET_COMMAND_OPTION(CURLOPT_MAXCONNECTS, 1L);
    SET_COMMAND_OPTION(CURLOPT_NOSIGNAL, 1L);
    SET_COMMAND_OPTION(CURLOPT_FAILONERROR, 1L);
    SET_COMMAND_OPTION(CURLOPT_VERBOSE, 0L);
    SET_COMMAND_OPTION(CURLOPT_FTP_FILEMETHOD, (long)CURLFTPMETHOD_SINGLECWD);
    SET_COMMAND_OPTION(CURLOPT_FTP_USE_EPSV, passive_mode ? 1L : 0L);
    if (!passive_mode) SET_COMMAND_OPTION(CURLOPT_FTPPORT, "-");
    SET_COMMAND_OPTION(CURLOPT_SSL_VERIFYPEER, 1L);
    SET_COMMAND_OPTION(CURLOPT_SSL_VERIFYHOST, 2L);
    if (ca_file && ca_file[0] != '\0') SET_COMMAND_OPTION(CURLOPT_CAINFO, ca_file);
    if (require_tls) {
        SET_COMMAND_OPTION(CURLOPT_USE_SSL, (long)CURLUSESSL_ALL);
        SET_COMMAND_OPTION(CURLOPT_FTPSSLAUTH, (long)CURLFTPAUTH_TLS);
    }
    SET_COMMAND_OPTION(CURLOPT_QUOTE, quote);
    SET_COMMAND_OPTION(CURLOPT_NOBODY, 1L);
    SET_COMMAND_OPTION(CURLOPT_CUSTOMREQUEST, "NOOP");
    SET_COMMAND_OPTION(CURLOPT_WRITEFUNCTION, discard_response);
    if (response) {
        SET_COMMAND_OPTION(CURLOPT_HEADERFUNCTION, capture_response);
        SET_COMMAND_OPTION(CURLOPT_HEADERDATA, &capture);
    }
    SET_COMMAND_OPTION(CURLOPT_XFERINFOFUNCTION, transfer_progress);
    SET_COMMAND_OPTION(CURLOPT_XFERINFODATA, cancellation);
    SET_COMMAND_OPTION(CURLOPT_NOPROGRESS, 0L);
    result = curl_easy_perform(curl);
    if (capture.exceeded) result = (CURLcode)-1002;

command_cleanup:
    // The handle refers to the list until its options are reset.
    end_request(curl);
    curl_slist_free_all(quote);
    if (response_length) *response_length = capture.length;
#undef SET_COMMAND_OPTION
    return (int)result;
}
