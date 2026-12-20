#include "LibArchiveBridge.h"

#include <CoreFoundation/CoreFoundation.h>
#include <archive.h>
#include <archive_entry.h>
#include <errno.h>
#include <fcntl.h>
#include <locale.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#include <zlib.h>

#define RC_MAX_GZIP_MEMBERS 65536
#define RC_MAX_ZIP_CENTRAL_ENTRIES 100000
#define RC_MAX_ZIP64_CENTRAL_ENTRIES 250000
#define RC_MAX_ARCHIVE_INPUT_BYTES UINT64_C(68719476736)
/* libarchive's internal format and misc error codes (archive_platform.h on macOS). */
#define RC_ARCHIVE_ERRNO_FILE_FORMAT EFTYPE
#define RC_ARCHIVE_ERRNO_MISC (-1)

struct rc_cancel_token { atomic_int cancelled; };

typedef struct {
    int fd;
    rc_cancel_token *token;
    uint64_t offset;
    uint64_t input_limit;
    uint64_t raw_bytes_read;
    uint64_t zip_comment_start;
    uint64_t zip_comment_end;
    unsigned char buffer[64 * 1024];
} rc_source;

struct rc_tar_reader {
    struct archive *archive;
    rc_source source;
    int expected_gzip;
    int expected_zip;
    int format_checked;
    int unsafe_zip_path;
    int zip_cd_status;
    uint64_t consumed;
    uint64_t current_declared;
    uint64_t current_read;
    uint64_t entries_seen;
    uint32_t current_mode;
    int64_t current_mtime_seconds;
    int64_t current_mtime_nanoseconds;
    int current_mtime_set;
    int current_encrypted;
    int current_active;
    int has_passphrase;
    int encryption_failure;
    int converted_names;
    z_stream gzip_stream;
    int gzip_initialized;
    int gzip_stream_ended;
    int gzip_finished;
    int gzip_header_seen;
    int gzip_eof_input;
    unsigned int gzip_members;
    uint64_t gzip_expanded;
    unsigned char gzip_input[64 * 1024];
    locale_t utf8_locale;
    locale_t previous_locale;
    char *path_buffer;
    /* The current entry's symbolic link target as UTF-8, see rc_archive_reader_current_symlink. */
    char *symlink_buffer;
    int symlink_state;
    char error[256];
};

static int validate_zip_central_directory(rc_tar_reader *reader, int verify_entry_count);

struct rc_archive_writer {
    struct archive *archive;
    int fd;
    int write_errno;
    /* errno of a failed write to the 7z writer's own temporary file in $TMPDIR. */
    int temporary_errno;
    int format;
    int finished;
    locale_t utf8_locale;
    char error[256];
};

static int writer_open_callback(struct archive *archive, void *client_data) {
    (void)archive;
    rc_archive_writer *writer = client_data;
    return writer->fd >= 0 ? ARCHIVE_OK : ARCHIVE_FATAL;
}

static la_ssize_t writer_write_callback(struct archive *archive, void *client_data,
                                        const void *buffer, size_t size) {
    rc_archive_writer *writer = client_data;
    const unsigned char *bytes = buffer;
    size_t offset = 0;
    while (offset < size) {
        ssize_t count = write(writer->fd, bytes + offset, size - offset);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) {
            writer->write_errno = errno ? errno : EIO;
            archive_set_error(archive, writer->write_errno, "Unable to write staged archive");
            return -1;
        }
        offset += (size_t)count;
    }
    return (la_ssize_t)offset;
}

static int writer_close_callback(struct archive *archive, void *client_data) {
    (void)archive;
    (void)client_data;
    return ARCHIVE_OK;
}

static int writer_combination_is_valid(int format, int level) {
    switch (format) {
        case RC_ARCHIVE_WRITER_FORMAT_ZIP:
        case RC_ARCHIVE_WRITER_FORMAT_7ZIP:
            return level >= RC_ARCHIVE_WRITER_LEVEL_STORE && level <= RC_ARCHIVE_WRITER_LEVEL_BEST;
        case RC_ARCHIVE_WRITER_FORMAT_TAR:
            return level == RC_ARCHIVE_WRITER_LEVEL_NORMAL;
        case RC_ARCHIVE_WRITER_FORMAT_TAR_GZ:
        case RC_ARCHIVE_WRITER_FORMAT_TAR_XZ:
            return level >= RC_ARCHIVE_WRITER_LEVEL_FAST && level <= RC_ARCHIVE_WRITER_LEVEL_BEST;
        default:
            return 0;
    }
}

rc_archive_writer *rc_archive_writer_open_fd(int fd, int format) {
    return rc_archive_writer_open_fd_with_level(fd, format, RC_ARCHIVE_WRITER_LEVEL_NORMAL);
}

rc_archive_writer *rc_archive_writer_open_fd_with_level(int fd, int format, int level) {
    if (fd < 0 || !writer_combination_is_valid(format, level)) return NULL;
    rc_archive_writer *writer = calloc(1, sizeof(*writer));
    if (!writer) return NULL;
    writer->fd = fd;
    writer->format = format;
    /* libarchive converts names through the thread's locale and caches its
     * charset per archive. Under a UTF-8 locale names pass through unchanged;
     * under the app's default "C" locale non-ASCII names cannot be written. */
    writer->utf8_locale = newlocale(LC_CTYPE_MASK, "C.UTF-8", (locale_t)0);
    if (!writer->utf8_locale) { free(writer); return NULL; }
    locale_t previous_locale = uselocale(writer->utf8_locale);
    writer->archive = archive_write_new();
    if (!writer->archive) {
        uselocale(previous_locale);
        freelocale(writer->utf8_locale);
        free(writer);
        return NULL;
    }
    int status = ARCHIVE_OK;
    if (format == RC_ARCHIVE_WRITER_FORMAT_ZIP) {
        status = archive_write_set_format_zip(writer->archive);
        /* ZIP ends at its directory record; libarchive's default block padding
         * otherwise makes our strict search reader reject app-created ZIPs. */
        if (status == ARCHIVE_OK)
            status = archive_write_set_bytes_in_last_block(writer->archive, 1);
        /* Names are UTF-8: libarchive then sets the UTF-8 flag (bit 11) on
         * non-ASCII names, which other ZIP tools need to read them. */
        if (status == ARCHIVE_OK)
            status = archive_write_set_format_option(writer->archive, "zip", "hdrcharset", "UTF-8");
        /* Normal sets no extra compression option so ZIP bytes stay identical. */
        if (status == ARCHIVE_OK) {
            if (level == RC_ARCHIVE_WRITER_LEVEL_STORE) {
                status = archive_write_set_format_option(writer->archive, "zip", "compression", "store");
            } else if (level == RC_ARCHIVE_WRITER_LEVEL_FAST) {
                status = archive_write_set_format_option(writer->archive, "zip", "compression-level", "1");
            } else if (level == RC_ARCHIVE_WRITER_LEVEL_BEST) {
                status = archive_write_set_format_option(writer->archive, "zip", "compression-level", "9");
            }
        }
    } else if (format == RC_ARCHIVE_WRITER_FORMAT_TAR ||
               format == RC_ARCHIVE_WRITER_FORMAT_TAR_GZ ||
               format == RC_ARCHIVE_WRITER_FORMAT_TAR_XZ) {
        status = archive_write_set_format_pax_restricted(writer->archive);
        if (format == RC_ARCHIVE_WRITER_FORMAT_TAR_GZ) {
            /* Without zlib upstream would pipe through an external gzip program
             * (ARCHIVE_WARN); never write through a child process. */
            if (status == ARCHIVE_OK && !archive_zlib_version()) {
                archive_set_error(writer->archive, EINVAL, "Gzip compression codec is unsupported");
                status = ARCHIVE_FATAL;
            }
            if (status == ARCHIVE_OK)
                status = archive_write_add_filter_gzip(writer->archive);
            /* TAR's normal block padding must stay inside the gzip member. Leaving
             * zero padding after the gzip trailer makes strict TAR.GZ readers
             * reject otherwise valid archives as having trailing garbage. */
            if (status == ARCHIVE_OK)
                status = archive_write_set_bytes_in_last_block(writer->archive, 1);
            /* Normal sets no extra compression option so TAR.GZ bytes stay identical. */
            if (status == ARCHIVE_OK) {
                if (level == RC_ARCHIVE_WRITER_LEVEL_FAST) {
                    status = archive_write_set_filter_option(writer->archive, "gzip", "compression-level", "1");
                } else if (level == RC_ARCHIVE_WRITER_LEVEL_BEST) {
                    status = archive_write_set_filter_option(writer->archive, "gzip", "compression-level", "9");
                }
            }
        } else if (format == RC_ARCHIVE_WRITER_FORMAT_TAR_XZ) {
            /* Without liblzma upstream would pipe through an external xz program
             * (ARCHIVE_WARN); never write through a child process. */
            if (status == ARCHIVE_OK && !archive_liblzma_version()) {
                archive_set_error(writer->archive, EINVAL, "XZ compression codec is unsupported");
                status = ARCHIVE_FATAL;
            }
            if (status == ARCHIVE_OK)
                status = archive_write_add_filter_xz(writer->archive);
            if (status == ARCHIVE_OK)
                status = archive_write_set_bytes_in_last_block(writer->archive, 1);
            if (status == ARCHIVE_OK)
                status = archive_write_set_filter_option(writer->archive, "xz", "threads", "1");
            if (status == ARCHIVE_OK) {
                /* Best uses preset 7 (16 MiB dict, ~187 MiB peak RSS; preset 8 is ~371 MiB,
                 * exceeding the +256 MiB budget above Normal's ~95 MiB baseline). */
                const char *preset = level == RC_ARCHIVE_WRITER_LEVEL_FAST ? "1"
                                   : (level == RC_ARCHIVE_WRITER_LEVEL_BEST ? "7" : "6");
                status = archive_write_set_filter_option(writer->archive, "xz", "compression-level", preset);
            }
        }
    } else if (format == RC_ARCHIVE_WRITER_FORMAT_7ZIP) {
        status = archive_write_set_format_7zip(writer->archive);
        if (status == ARCHIVE_OK)
            status = archive_write_set_bytes_in_last_block(writer->archive, 1);
        if (status == ARCHIVE_OK) {
            if (level == RC_ARCHIVE_WRITER_LEVEL_STORE) {
                status = archive_write_set_format_option(writer->archive, "7zip", "compression", "store");
            } else {
                if (!archive_liblzma_version()) {
                    archive_set_error(writer->archive, EINVAL, "LZMA compression codec is unsupported");
                    status = ARCHIVE_FATAL;
                }
                if (status == ARCHIVE_OK)
                    status = archive_write_set_format_option(writer->archive, "7zip", "compression", "lzma2");
                if (status == ARCHIVE_OK) {
                    /* Same bounded preset as TAR.XZ (preset 7 at Best). */
                    const char *preset = level == RC_ARCHIVE_WRITER_LEVEL_FAST ? "1"
                                       : (level == RC_ARCHIVE_WRITER_LEVEL_BEST ? "7" : "6");
                    status = archive_write_set_format_option(writer->archive, "7zip", "compression-level", preset);
                }
            }
        }
    }
    if (status != ARCHIVE_OK || archive_write_open(writer->archive, writer,
            writer_open_callback, writer_write_callback, writer_close_callback) != ARCHIVE_OK) {
        snprintf(writer->error, sizeof(writer->error), "%s",
                 archive_error_string(writer->archive) ?: "Unable to open archive writer");
        archive_write_fail(writer->archive);
        archive_write_free(writer->archive);
        uselocale(previous_locale);
        freelocale(writer->utf8_locale);
        free(writer);
        return NULL;
    }
    uselocale(previous_locale);
    return writer;
}

static int is_write_io_errno(int code) {
    return code == EFBIG || code == ENOSPC || code == EDQUOT || code == EIO ||
           code == EROFS || code == EACCES || code == EPERM || code == EBADF;
}

static void record_writer_error(rc_archive_writer *writer, const char *fallback) {
    /* Writes to fd set write_errno in the write callback. Only the 7z writer also writes
     * elsewhere: it compresses into its own temporary file in $TMPDIR, so an I/O error
     * reported without write_errno is that file's, never the destination's. */
    if (writer->write_errno == 0 && writer->format == RC_ARCHIVE_WRITER_FORMAT_7ZIP) {
        int err = archive_errno(writer->archive);
        if (is_write_io_errno(err)) writer->temporary_errno = err;
    }
    snprintf(writer->error, sizeof(writer->error), "%s",
             archive_error_string(writer->archive) ?: fallback);
}

static int writer_add_entry(rc_archive_writer *writer, const char *utf8_path, mode_t filetype,
                            const char *utf8_target, int64_t size, int32_t mode,
                            int64_t mtime_seconds, int64_t mtime_nanoseconds) {
    if (!writer || !writer->archive || !utf8_path || size < 0) return ARCHIVE_FATAL;
    struct archive_entry *entry = archive_entry_new();
    if (!entry) return ARCHIVE_FATAL;
    locale_t previous_locale = uselocale(writer->utf8_locale);
    /* Store the bytes as the locale (UTF-8) form. A name given only as UTF-8
     * is converted to the locale form first, and on Apple platforms that
     * conversion rewrites it to Unicode NFD. The same holds for link targets. */
    archive_entry_copy_pathname(entry, utf8_path);
    archive_entry_set_filetype(entry, filetype);
    if (utf8_target) archive_entry_copy_symlink(entry, utf8_target);
    archive_entry_set_perm(entry, (mode_t)mode & 0777);
    archive_entry_set_size(entry, filetype == AE_IFREG ? size : 0);
    archive_entry_set_mtime(entry, mtime_seconds, mtime_nanoseconds);
    int status = archive_write_header(writer->archive, entry);
    if (status < ARCHIVE_OK) {
        record_writer_error(writer, "Unable to write archive header");
    }
    archive_entry_free(entry);
    uselocale(previous_locale);
    return status;
}

int rc_archive_writer_add_header(rc_archive_writer *writer, const char *utf8_path,
                                 int is_directory, int64_t size, int32_t mode,
                                 int64_t mtime_seconds, int64_t mtime_nanoseconds) {
    return writer_add_entry(writer, utf8_path, is_directory ? AE_IFDIR : AE_IFREG, NULL, size, mode,
                            mtime_seconds, mtime_nanoseconds);
}

int rc_archive_writer_add_symlink(rc_archive_writer *writer, const char *utf8_path, const char *utf8_target,
                                  int32_t mode, int64_t mtime_seconds, int64_t mtime_nanoseconds) {
    if (!utf8_target || !utf8_target[0]) return ARCHIVE_FATAL;
    return writer_add_entry(writer, utf8_path, AE_IFLNK, utf8_target, 0, mode, mtime_seconds, mtime_nanoseconds);
}

int64_t rc_archive_writer_write_data(rc_archive_writer *writer, const void *data, size_t size) {
    if (!writer || !writer->archive || (!data && size)) return -1;
    la_ssize_t written = archive_write_data(writer->archive, data, size);
    if (written < 0) {
        record_writer_error(writer, "Unable to write archive data");
        return -1;
    }
    return (int64_t)written;
}

int rc_archive_writer_finish_entry(rc_archive_writer *writer) {
    if (!writer || !writer->archive) return ARCHIVE_FATAL;
    locale_t previous_locale = uselocale(writer->utf8_locale);
    int status = archive_write_finish_entry(writer->archive);
    uselocale(previous_locale);
    if (status < ARCHIVE_OK) record_writer_error(writer, "Unable to finish archive entry");
    return status;
}

int rc_archive_writer_finish(rc_archive_writer *writer) {
    if (!writer || !writer->archive) return ARCHIVE_FATAL;
    writer->finished = 1;
    locale_t previous_locale = uselocale(writer->utf8_locale);
    int status = archive_write_close(writer->archive);
    uselocale(previous_locale);
    if (status < ARCHIVE_OK) record_writer_error(writer, "Unable to finish archive");
    return status;
}

const char *rc_archive_writer_error(rc_archive_writer *writer) {
    return writer ? writer->error : "Archive writer is unavailable";
}

int rc_archive_writer_errno(rc_archive_writer *writer) {
    return writer ? writer->write_errno : 0;
}

int rc_archive_writer_temporary_errno(rc_archive_writer *writer) {
    return writer ? writer->temporary_errno : 0;
}

void rc_archive_writer_close(rc_archive_writer *writer) {
    if (!writer) return;
    if (writer->archive) {
        locale_t previous_locale = uselocale(writer->utf8_locale);
        if (!writer->finished) archive_write_fail(writer->archive);
        archive_write_free(writer->archive);
        uselocale(previous_locale);
    }
    freelocale(writer->utf8_locale);
    free(writer);
}

rc_cancel_token *rc_cancel_token_create(void) {
    rc_cancel_token *token = calloc(1, sizeof(*token));
    if (token) atomic_init(&token->cancelled, 0);
    return token;
}

void rc_cancel_token_cancel(rc_cancel_token *token) {
    if (token) atomic_store_explicit(&token->cancelled, 1, memory_order_relaxed);
}

void rc_cancel_token_destroy(rc_cancel_token *token) { free(token); }

static int source_open(struct archive *archive, void *client_data) {
    (void)archive;
    rc_source *source = client_data;
    return source->fd >= 0 ? ARCHIVE_OK : ARCHIVE_FATAL;
}

static ssize_t read_raw_input(rc_source *source, unsigned char *dst, size_t capacity,
                              struct archive *archive, char *error_out, size_t error_size) {
    if (atomic_load_explicit(&source->token->cancelled, memory_order_relaxed)) {
        if (error_out && error_size) snprintf(error_out, error_size, "Scan cancelled");
        if (archive) archive_set_error(archive, ECANCELED, "Scan cancelled");
        return -1;
    }
    if (source->offset >= source->input_limit) {
        unsigned char extra;
        ssize_t count;
        do { count = pread(source->fd, &extra, 1, (off_t)source->offset); }
        while (count < 0 && errno == EINTR);
        if (count < 0) {
            if (error_out && error_size) snprintf(error_out, error_size, "Unable to read archive source");
            if (archive) archive_set_error(archive, errno, "Unable to read archive source");
            return -1;
        }
        if (count != 0) {
            if (error_out && error_size) snprintf(error_out, error_size, "Archive input limit exceeded");
            if (archive) archive_set_error(archive, EFBIG, "Archive input limit exceeded");
            return -1;
        }
        return 0;
    }
    size_t request = capacity;
    uint64_t remaining = source->input_limit - source->offset;
    if (remaining < request) request = (size_t)remaining;
    ssize_t count;
    do { count = pread(source->fd, dst, request, (off_t)source->offset); }
    while (count < 0 && errno == EINTR);
    if (count < 0) {
        if (error_out && error_size) snprintf(error_out, error_size, "Unable to read archive source");
        if (archive) archive_set_error(archive, errno, "Unable to read archive source");
        return -1;
    }
    source->offset += (uint64_t)count;
    source->raw_bytes_read += (uint64_t)count;
    return count;
}

static la_ssize_t source_read(struct archive *archive, void *client_data,
                              const void **buffer) {
    rc_source *source = client_data;
    uint64_t start_offset = source->offset;
    ssize_t count = read_raw_input(source, source->buffer, sizeof(source->buffer), archive, NULL, 0);
    if (count < 0) return -1;
    /* Comments are opaque metadata unused by our ZIP API. Mask their bytes in
     * libarchive's view so a signature inside a comment cannot win its reverse
     * EOCD scan. The original bytes are still validated with pread below;
     * offsets, entry contents and CRC verification are unchanged. */
    if (count > 0 && source->zip_comment_end > source->zip_comment_start) {
        uint64_t start = start_offset > source->zip_comment_start ? start_offset : source->zip_comment_start;
        uint64_t end = start_offset + (uint64_t)count;
        if (end > source->zip_comment_end) end = source->zip_comment_end;
        if (start < end) memset(source->buffer + (start - start_offset), 0, (size_t)(end - start));
    }
    *buffer = source->buffer;
    return (la_ssize_t)count;
}

static int source_open_gzip(struct archive *archive, void *client_data) {
    (void)archive;
    rc_tar_reader *reader = client_data;
    return reader && reader->source.fd >= 0 ? ARCHIVE_OK : ARCHIVE_FATAL;
}

/* Single-pass streaming gzip inflation: decompresses raw fd bytes directly into
 * libarchive's TAR parser so the gzip CRC32/ISIZE trailer can be verified by
 * draining only the unconsumed tail at TAR EOF instead of re-decompressing. */
static la_ssize_t source_read_gzip(struct archive *archive, void *client_data,
                                   const void **buffer) {
    rc_tar_reader *reader = client_data;
    rc_source *source = &reader->source;
    if (reader->gzip_finished) {
        *buffer = source->buffer;
        return 0;
    }
    const uint64_t max_stream_expanded = RC_MAX_ARCHIVE_INPUT_BYTES + UINT64_C(1073741824);
    for (;;) {
        if (atomic_load_explicit(&source->token->cancelled, memory_order_relaxed)) {
            snprintf(reader->error, sizeof(reader->error), "Scan cancelled");
            archive_set_error(archive, ECANCELED, "Scan cancelled");
            return -1;
        }
        if (reader->gzip_stream_ended) {
            if (reader->gzip_stream.avail_in == 0 && !reader->gzip_eof_input) {
                ssize_t count = read_raw_input(source, reader->gzip_input, sizeof(reader->gzip_input),
                                               archive, reader->error, sizeof(reader->error));
                if (count < 0) return -1;
                if (count == 0) {
                    reader->gzip_eof_input = 1;
                } else {
                    reader->gzip_stream.next_in = reader->gzip_input;
                    reader->gzip_stream.avail_in = (uInt)count;
                }
            }
            if (reader->gzip_stream.avail_in == 0 && reader->gzip_eof_input) {
                reader->gzip_finished = 1;
                *buffer = source->buffer;
                return 0;
            }
            if (reader->gzip_members >= RC_MAX_GZIP_MEMBERS) {
                snprintf(reader->error, sizeof(reader->error), "Gzip member count limit exceeded");
                archive_set_error(archive, EINVAL, "%s", reader->error);
                return -1;
            }
            Bytef *next_in = reader->gzip_stream.next_in;
            uInt avail_in = reader->gzip_stream.avail_in;
            if (inflateReset2(&reader->gzip_stream, MAX_WBITS + 16) != Z_OK) {
                snprintf(reader->error, sizeof(reader->error), "Unable to continue gzip decompression");
                archive_set_error(archive, EINVAL, "%s", reader->error);
                return -1;
            }
            reader->gzip_stream.next_in = next_in;
            reader->gzip_stream.avail_in = avail_in;
            reader->gzip_stream_ended = 0;
        }
        if (reader->gzip_stream.avail_in == 0) {
            ssize_t count = read_raw_input(source, reader->gzip_input, sizeof(reader->gzip_input),
                                           archive, reader->error, sizeof(reader->error));
            if (count < 0) return -1;
            if (count == 0) {
                reader->gzip_eof_input = 1;
                snprintf(reader->error, sizeof(reader->error), "Truncated gzip stream");
                archive_set_error(archive, EINVAL, "%s", reader->error);
                return -1;
            }
            reader->gzip_stream.next_in = reader->gzip_input;
            reader->gzip_stream.avail_in = (uInt)count;
        }
        reader->gzip_stream.next_out = source->buffer;
        reader->gzip_stream.avail_out = (uInt)sizeof(source->buffer);
        int status = inflate(&reader->gzip_stream, Z_NO_FLUSH);
        uint64_t produced = (uint64_t)sizeof(source->buffer) - reader->gzip_stream.avail_out;
        if (produced > max_stream_expanded - reader->gzip_expanded) {
            snprintf(reader->error, sizeof(reader->error), "Expanded gzip validation limit exceeded");
            archive_set_error(archive, EFBIG, "%s", reader->error);
            return -1;
        }
        reader->gzip_expanded += produced;
        if (status == Z_STREAM_END) {
            reader->gzip_header_seen = 1;
            reader->gzip_members++;
            reader->gzip_stream_ended = 1;
            if (produced > 0) {
                *buffer = source->buffer;
                return (la_ssize_t)produced;
            }
            continue;
        }
        if (status != Z_OK) {
            snprintf(reader->error, sizeof(reader->error), "%s",
                     reader->gzip_header_seen ? "Invalid gzip trailer or checksum"
                                              : "Archive compression does not match its extension");
            archive_set_error(archive, EINVAL, "%s", reader->error);
            return -1;
        }
        reader->gzip_header_seen = 1;
        if (produced > 0) {
            *buffer = source->buffer;
            return (la_ssize_t)produced;
        }
    }
}

static la_int64_t source_skip(struct archive *archive, void *client_data,
                              la_int64_t request) {
    (void)archive;
    (void)client_data;
    (void)request;
    return 0; /* Sequential reads remain bounded and cancellation-aware. */
}

static la_int64_t source_seek(struct archive *archive, void *client_data,
                              la_int64_t request, int whence) {
    rc_source *source = client_data;
    struct stat info;
    if (atomic_load_explicit(&source->token->cancelled, memory_order_relaxed) ||
        fstat(source->fd, &info) != 0 || info.st_size < 0) {
        archive_set_error(archive, errno ? errno : ECANCELED, "Unable to seek archive source");
        return ARCHIVE_FATAL;
    }
    int64_t base;
    switch (whence) {
        case SEEK_SET: base = 0; break;
        case SEEK_CUR: base = source->offset > INT64_MAX ? INT64_MAX : (int64_t)source->offset; break;
        case SEEK_END: base = (int64_t)info.st_size; break;
        default:
            archive_set_error(archive, EINVAL, "Invalid archive seek request");
            return ARCHIVE_FATAL;
    }
    if ((request > 0 && base > INT64_MAX - request) ||
        (request < 0 && base < INT64_MIN - request)) {
        archive_set_error(archive, EINVAL, "Archive seek is out of range");
        return ARCHIVE_FATAL;
    }
    int64_t target = base + request;
    if (target < 0 || target > info.st_size) {
        archive_set_error(archive, EINVAL, "Archive seek is out of range");
        return ARCHIVE_FATAL;
    }
    source->offset = (uint64_t)target;
    return target;
}

static int source_close(struct archive *archive, void *client_data) {
    (void)archive;
    (void)client_data;
    return ARCHIVE_OK;
}

/* Without a codec library, upstream libarchive registers a bidder that runs an
 * external program found through PATH (bzip2, zstd, lz4, lzop, lrzip, grzip,
 * gzip, xz, ...) and reports that with ARCHIVE_WARN. Register only filters
 * whose decoder is linked into this process, gated on libarchive's own codec
 * report so a rebuild without a library cannot bring a child process back. */
static int register_in_process_read_filters(struct archive *archive) {
    if (archive_read_support_filter_none(archive) != ARCHIVE_OK ||
        archive_read_support_filter_compress(archive) != ARCHIVE_OK ||
        archive_read_support_filter_uu(archive) != ARCHIVE_OK ||
        archive_read_support_filter_rpm(archive) != ARCHIVE_OK) return 0;
    if (archive_zlib_version() && archive_read_support_filter_gzip(archive) != ARCHIVE_OK) return 0;
    if (archive_bzlib_version() && archive_read_support_filter_bzip2(archive) != ARCHIVE_OK) return 0;
    if (archive_liblzma_version() &&
        (archive_read_support_filter_xz(archive) != ARCHIVE_OK ||
         archive_read_support_filter_lzma(archive) != ARCHIVE_OK ||
         archive_read_support_filter_lzip(archive) != ARCHIVE_OK)) return 0;
    return 1;
}

/* Names a compressed stream at the start of the file whose filter is not
 * registered, mirroring upstream's bidder signatures. libarchive would only
 * report an unrecognized format; the browser needs "codec is unsupported". */
static const char *unsupported_compression_name(int fd) {
    unsigned char p[16];
    ssize_t count;
    do { count = pread(fd, p, sizeof(p), 0); } while (count < 0 && errno == EINTR);
    if (count < 4) return NULL;
    size_t length = (size_t)count;
    uint32_t magic = (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
    if (magic == UINT32_C(0xFD2FB528)) return "Zstandard";
    /* Skippable frames are shared by Zstandard and LZ4 (pzstd starts with one). */
    if ((magic & UINT32_C(0xFFFFFFF0)) == UINT32_C(0x184D2A50) && length >= 8) return "Zstandard or LZ4";
    if (magic == UINT32_C(0x184D2204) && length >= 6 && (p[4] & 0xc0) == 0x40 && !(p[4] & 2) &&
        ((p[5] & 0x70) >> 4) >= 4 && !(p[5] & ~0x70)) return "LZ4";
    if (magic == UINT32_C(0x184C2102)) return "LZ4";
    if (length >= 9 && memcmp(p, "\x89\x4c\x5a\x4f\x00\x0d\x0a\x1a\x0a", 9) == 0) return "lzop";
    if (length >= 6 && memcmp(p, "LRZI", 4) == 0 && p[4] == 0 && p[5] >= 6 && p[5] <= 10) return "lrzip";
    if (length >= 12 && memcmp(p, "GRZipII\x00\x02\x04\x3a\x29", 12) == 0) return "grzip";
    if (!archive_zlib_version() && p[0] == 0x1f && p[1] == 0x8b && p[2] == 8) return "gzip";
    if (!archive_bzlib_version() && length >= 10 && memcmp(p, "BZh", 3) == 0 && p[3] >= '1' && p[3] <= '9' &&
        (memcmp(p + 4, "\x31\x41\x59\x26\x53\x59", 6) == 0 ||
         memcmp(p + 4, "\x17\x72\x45\x38\x50\x90", 6) == 0)) return "bzip2";
    if (!archive_liblzma_version() && length >= 6 &&
        (memcmp(p, "\xfd" "7zXZ\x00", 6) == 0 || (memcmp(p, "LZIP", 4) == 0 && p[4] == 1))) return "XZ";
    return NULL;
}

/* True when the file starts like a ZIP (local header, empty archive or
 * spanning marker). Every reader of one file decides alike, so browsing,
 * copying and extracting see the same entry name bytes. */
static int starts_like_zip(int fd) {
    unsigned char signature[4];
    ssize_t count;
    do { count = pread(fd, signature, sizeof(signature), 0); }
    while (count < 0 && errno == EINTR);
    return count == (ssize_t)sizeof(signature) && signature[0] == 'P' && signature[1] == 'K' &&
        ((signature[2] == 3 && signature[3] == 4) || (signature[2] == 5 && signature[3] == 6) ||
         (signature[2] == 7 && signature[3] == 8));
}

/* On Apple platforms libarchive rewrites names it converts from UTF-8 into
 * Unicode NFD, so a precomposed "č" in a ZIP would be extracted decomposed.
 * libarchive keeps one conversion object per charset pair and reuses it. A
 * UTF-8 to UTF-8 object created first in the "to charset" direction does not
 * normalize, so ZIP's later UTF-8 names keep their exact bytes. Call it under
 * the UTF-8 locale, before the archive is opened. */
static int keep_exact_utf8_names(struct archive *archive) {
    struct archive_entry *entry = archive_entry_new2(archive);
    if (!entry) return 0;
    archive_entry_copy_pathname(entry, "name");
    int ok = archive_entry_pathname_utf8(entry) != NULL;
    archive_entry_free(entry);
    return ok;
}

/* A ZIP name without the UTF-8 flag that is not UTF-8 comes from an old
 * DOS/Windows tool. It is decoded with a fixed order, CP852 then CP437, and
 * no guessing. Returns malloc'ed UTF-8, or NULL. */
static char *decode_legacy_zip_name(const char *bytes) {
    static const CFStringEncoding encodings[] = { kCFStringEncodingDOSLatin2, kCFStringEncodingDOSLatinUS };
    size_t length = strlen(bytes);
    if (length == 0 || length > 16384) return NULL;
    for (size_t index = 0; index < sizeof(encodings) / sizeof(encodings[0]); ++index) {
        CFStringRef name = CFStringCreateWithBytes(kCFAllocatorDefault, (const UInt8 *)bytes, (CFIndex)length,
                                                   encodings[index], false);
        if (!name) continue;
        CFIndex capacity = CFStringGetMaximumSizeForEncoding(CFStringGetLength(name), kCFStringEncodingUTF8) + 1;
        char *decoded = capacity > 1 ? malloc((size_t)capacity) : NULL;
        int ok = decoded && CFStringGetCString(name, decoded, capacity, kCFStringEncodingUTF8);
        CFRelease(name);
        if (ok && decoded[0]) return decoded;
        free(decoded);
    }
    return NULL;
}

static rc_tar_reader *reader_open_fd(int fd, int expected_gzip, int expected_zip, rc_cancel_token *token,
                                     const char *passphrase) {
    if (fd < 0 || !token) return NULL;
    rc_tar_reader *reader = calloc(1, sizeof(*reader));
    if (!reader) return NULL;
    reader->source.fd = fd;
    reader->source.token = token;
    reader->source.input_limit = RC_MAX_ARCHIVE_INPUT_BYTES;
    reader->expected_gzip = expected_gzip;
    reader->expected_zip = expected_zip;
    if (expected_zip == 1 && !validate_zip_central_directory(reader, 0)) return reader;
    reader->archive = archive_read_new();
    if (!reader->archive) { free(reader); return NULL; }
    reader->utf8_locale = newlocale(LC_CTYPE_MASK, "C.UTF-8", (locale_t)0);
    if (!reader->utf8_locale) {
        snprintf(reader->error, sizeof(reader->error), "UTF-8 locale is unavailable");
        return reader;
    }
    reader->previous_locale = uselocale(reader->utf8_locale);
    if (starts_like_zip(fd) && !keep_exact_utf8_names(reader->archive)) {
        snprintf(reader->error, sizeof(reader->error), "Unable to configure archive name conversion");
        return reader;
    }
    if (reader->expected_zip == 2) {
        const char *codec = unsupported_compression_name(fd);
        if (codec) {
            snprintf(reader->error, sizeof(reader->error), "%s compression codec is unsupported", codec);
            return reader;
        }
        if (!register_in_process_read_filters(reader->archive)) {
            snprintf(reader->error, sizeof(reader->error), "Unable to register in-process decompression");
            return reader;
        }
        archive_read_support_format_all(reader->archive);
        /* libarchive keeps its own copy until archive_read_free. Only ZIP
         * (ZipCrypto, WinZip AES) can use it; other formats report encryption. */
        if (passphrase) {
            if (!passphrase[0] || archive_read_add_passphrase(reader->archive, passphrase) != ARCHIVE_OK) {
                snprintf(reader->error, sizeof(reader->error), "Unable to use the archive password");
                return reader;
            }
            reader->has_passphrase = 1;
        }
    } else if (reader->expected_zip == 0 && reader->expected_gzip > 0) {
        if (inflateInit2(&reader->gzip_stream, MAX_WBITS + 16) != Z_OK) {
            snprintf(reader->error, sizeof(reader->error), "Unable to initialize gzip decompression");
            return reader;
        }
        reader->gzip_initialized = 1;
        archive_read_support_filter_none(reader->archive);
        archive_read_support_format_tar(reader->archive);
    } else {
        archive_read_support_filter_none(reader->archive);
        /* Gzip is registered only to report a mismatched extension; refuse
         * upstream's external-program fallback rather than register it. */
        if (reader->expected_zip != 1 &&
            (!archive_zlib_version() || archive_read_support_filter_gzip(reader->archive) != ARCHIVE_OK)) {
            snprintf(reader->error, sizeof(reader->error), "Gzip compression codec is unsupported");
            return reader;
        }
        if (reader->expected_zip == 1) archive_read_support_format_zip(reader->archive);
        else archive_read_support_format_tar(reader->archive);
    }
    if (reader->expected_zip != 1 && reader->expected_zip != 2 && archive_read_set_format_option(reader->archive, "tar", "hdrcharset", "UTF-8") < ARCHIVE_WARN) {
        snprintf(reader->error, sizeof(reader->error), "%s",
                 archive_error_string(reader->archive) ?: "Unable to configure TAR filename encoding");
        return reader;
    }
    int open_status;
    if (reader->expected_zip == 0 && reader->expected_gzip > 0) {
        open_status = (archive_read_set_open_callback(reader->archive, source_open_gzip) == ARCHIVE_OK &&
                       archive_read_set_read_callback(reader->archive, source_read_gzip) == ARCHIVE_OK &&
                       archive_read_set_skip_callback(reader->archive, source_skip) == ARCHIVE_OK &&
                       archive_read_set_close_callback(reader->archive, source_close) == ARCHIVE_OK &&
                       archive_read_set_callback_data(reader->archive, reader) == ARCHIVE_OK &&
                       archive_read_open1(reader->archive) == ARCHIVE_OK) ? ARCHIVE_OK : ARCHIVE_FATAL;
    } else {
        open_status = (archive_read_set_open_callback(reader->archive, source_open) == ARCHIVE_OK &&
                       archive_read_set_read_callback(reader->archive, source_read) == ARCHIVE_OK &&
                       archive_read_set_seek_callback(reader->archive, source_seek) == ARCHIVE_OK &&
                       archive_read_set_skip_callback(reader->archive, source_skip) == ARCHIVE_OK &&
                       archive_read_set_close_callback(reader->archive, source_close) == ARCHIVE_OK &&
                       archive_read_set_callback_data(reader->archive, &reader->source) == ARCHIVE_OK &&
                       archive_read_open1(reader->archive) == ARCHIVE_OK) ? ARCHIVE_OK : ARCHIVE_FATAL;
    }
    if (open_status != ARCHIVE_OK) {
        if (!reader->error[0]) {
            snprintf(reader->error, sizeof(reader->error), "%s",
                     archive_error_string(reader->archive) ?: "Unable to open TAR archive");
        }
        return reader;
    }
    return reader;
}

rc_tar_reader *rc_tar_reader_open_fd(int fd, int expected_gzip, rc_cancel_token *token) {
    return reader_open_fd(fd, expected_gzip, 0, token, NULL);
}

rc_zip_reader *rc_zip_reader_open_fd(int fd, rc_cancel_token *token) {
    return reader_open_fd(fd, 0, 1, token, NULL);
}

rc_tar_reader *rc_archive_reader_open_fd(int fd, rc_cancel_token *token) {
    return reader_open_fd(fd, -1, 2, token, NULL);
}

rc_tar_reader *rc_archive_reader_open_fd_with_passphrase(int fd, rc_cancel_token *token, const char *passphrase) {
    return reader_open_fd(fd, -1, 2, token, passphrase);
}

const char *rc_archive_reader_format_name(rc_tar_reader *reader) {
    if (!reader || !reader->archive || archive_format(reader->archive) == 0) return NULL;
    return archive_format_name(reader->archive);
}

int rc_archive_reader_is_zip(rc_tar_reader *reader) {
    return reader && reader->archive &&
        (archive_format(reader->archive) & ARCHIVE_FORMAT_BASE_MASK) == ARCHIVE_FORMAT_ZIP;
}

const char *rc_archive_reader_filter_name(rc_tar_reader *reader) {
    if (!reader || !reader->archive) return NULL;
    if (reader->expected_zip == 0 && reader->expected_gzip > 0) return "gzip";
    if (archive_filter_count(reader->archive) == 0) return NULL;
    return archive_filter_name(reader->archive, 0);
}

int rc_archive_reader_has_compression_filter(rc_tar_reader *reader) {
    if (!reader || !reader->archive) return 0;
    if (reader->expected_zip == 0 && reader->expected_gzip > 0) return 1;
    int count = archive_filter_count(reader->archive);
    for (int index = 0; index < count; ++index) {
        if (archive_filter_code(reader->archive, index) != ARCHIVE_FILTER_NONE) return 1;
    }
    return 0;
}

int rc_archive_reader_is_single_gzip_filter(rc_tar_reader *reader) {
    if (!reader || !reader->archive) return 0;
    if (reader->expected_zip == 0 && reader->expected_gzip > 0) return 1;
    int count = archive_filter_count(reader->archive);
    int gzip_count = 0;
    for (int index = 0; index < count; ++index) {
        int code = archive_filter_code(reader->archive, index);
        if (code == ARCHIVE_FILTER_NONE) continue;
        if (code == ARCHIVE_FILTER_GZIP) gzip_count++;
        else return 0;
    }
    return gzip_count == 1 ? 1 : 0;
}

int rc_archive_reader_zip_central_directory_status(rc_tar_reader *reader) {
    return reader ? reader->zip_cd_status : RC_ZIP_CD_NOT_APPLICABLE;
}

int rc_archive_reader_current_is_encrypted(rc_tar_reader *reader) {
    return reader ? reader->current_encrypted : -1;
}

int rc_archive_reader_encryption_failure(rc_tar_reader *reader) {
    return reader ? reader->encryption_failure : RC_ARCHIVE_ENCRYPTION_NONE;
}

int rc_archive_reader_converted_names(rc_tar_reader *reader) {
    return reader ? reader->converted_names : 0;
}

/* Called right after libarchive failed a header or data read. Only format
 * errors count: cancellation, input limits and I/O keep their own meaning.
 * ZIP can decrypt ZipCrypto and WinZip AES, so a failed encrypted ZIP entry
 * needs a password, or the one given is wrong. ZipCrypto checks a password
 * against one byte only, so a wrong one can also end as a CRC or inflate
 * failure. Other formats (7-Zip, RAR) cannot be decrypted by libarchive. */
static void note_encryption_failure(rc_tar_reader *reader, int entry_encrypted, int metadata_encrypted) {
    if (reader->expected_zip != 2 || reader->encryption_failure) return;
    if (atomic_load_explicit(&reader->source.token->cancelled, memory_order_relaxed)) return;
    /* An encrypted header (ZIP central directory, 7-Zip header) is never readable here.
     * libarchive marks the failed header's entry and may leave no error text or code. */
    if (metadata_encrypted) {
        reader->encryption_failure = RC_ARCHIVE_ENCRYPTION_UNSUPPORTED;
        return;
    }
    int code = archive_errno(reader->archive);
    if (code != RC_ARCHIVE_ERRNO_MISC && code != RC_ARCHIVE_ERRNO_FILE_FORMAT) return;
    int zip = (archive_format(reader->archive) & ARCHIVE_FORMAT_BASE_MASK) == ARCHIVE_FORMAT_ZIP;
    if (zip) {
        if (!entry_encrypted) return;
        const char *detail = archive_error_string(reader->archive);
        /* PKWARE strong encryption and unknown AES versions are not decryptable. */
        if (detail && (strstr(detail, "Encrypted file is unsupported") ||
                       strstr(detail, "Unknown encryption flag") ||
                       strstr(detail, "Unsupported encryption format") ||
                       strstr(detail, "lack of crypto library"))) {
            reader->encryption_failure = RC_ARCHIVE_ENCRYPTION_UNSUPPORTED;
        } else {
            reader->encryption_failure = reader->has_passphrase
                ? RC_ARCHIVE_PASSWORD_INCORRECT : RC_ARCHIVE_PASSWORD_REQUIRED;
        }
        return;
    }
    if (entry_encrypted || archive_read_has_encrypted_entries(reader->archive) == 1) {
        reader->encryption_failure = RC_ARCHIVE_ENCRYPTION_UNSUPPORTED;
    }
}

static int check_detected_format(rc_tar_reader *reader) {
    int format = archive_format(reader->archive);
    int filter = archive_filter_code(reader->archive, 0);
    if (reader->expected_zip == 2) {
        int base_format = format & ARCHIVE_FORMAT_BASE_MASK;
        if (format == 0 || base_format == ARCHIVE_FORMAT_RAW || base_format == ARCHIVE_FORMAT_EMPTY) {
            snprintf(reader->error, sizeof(reader->error), "Input is not a supported archive format in this libarchive build");
            return 0;
        }
        if (!reader->format_checked && base_format == ARCHIVE_FORMAT_ZIP) {
            /* libarchive rewrites DOS backslashes before exposing entry names.
             * Preserve the browser's raw-name rejection for classic ZIPs while
             * leaving ZIP64 and other supported variants to libarchive. */
            int classic_zip = validate_zip_central_directory(reader, 0);
            if (reader->unsafe_zip_path) {
                snprintf(reader->error, sizeof(reader->error), "ZIP entry path contains a backslash");
                return 0;
            }
            if (!classic_zip) {
                if (atomic_load_explicit(&reader->source.token->cancelled, memory_order_relaxed)) return 0;
                reader->error[0] = '\0';
            }
        }
    } else if (reader->expected_zip == 1) {
        if ((format & ARCHIVE_FORMAT_BASE_MASK) != ARCHIVE_FORMAT_ZIP || filter != ARCHIVE_FILTER_NONE) {
            snprintf(reader->error, sizeof(reader->error), "Input is not a valid ZIP archive");
            return 0;
        }
    } else if (format != ARCHIVE_FORMAT_TAR_USTAR &&
               (format & ARCHIVE_FORMAT_BASE_MASK) != ARCHIVE_FORMAT_TAR) {
        snprintf(reader->error, sizeof(reader->error), "Input is not a TAR archive");
        return 0;
    }
    if (reader->expected_zip == 0) {
        if (reader->expected_gzip > 0) {
            if (!reader->gzip_header_seen) {
                snprintf(reader->error, sizeof(reader->error), "Archive compression does not match its extension");
                return 0;
            }
        } else if (filter != ARCHIVE_FILTER_NONE) {
            snprintf(reader->error, sizeof(reader->error), "Archive compression does not match its extension");
            return 0;
        }
    }
    reader->format_checked = 1;
    return 1;
}

int rc_archive_reader_next_header(rc_tar_reader *reader, const char **path, int *type,
                                  int64_t *size, uint64_t maximum) {
    if (!reader || reader->expected_zip != 2) return -1;
    return rc_tar_reader_next_header(reader, path, type, size, maximum);
}

int64_t rc_archive_reader_read_data(rc_tar_reader *reader, void *buffer, size_t capacity,
                                    uint64_t maximum) {
    if (!reader || reader->expected_zip != 2) return -1;
    return rc_tar_reader_read_data(reader, buffer, capacity, maximum);
}

const char *rc_archive_reader_error(rc_tar_reader *reader) {
    return reader ? (reader->error[0] ? reader->error : archive_error_string(reader->archive)) : "Archive reader is unavailable";
}

void rc_archive_reader_close(rc_tar_reader *reader) { rc_tar_reader_close(reader); }

static uint16_t read_le16(const unsigned char *value) {
    return (uint16_t)value[0] | ((uint16_t)value[1] << 8);
}

static uint32_t read_le32(const unsigned char *value) {
    return (uint32_t)value[0] | ((uint32_t)value[1] << 8) |
           ((uint32_t)value[2] << 16) | ((uint32_t)value[3] << 24);
}

static uint64_t read_le64(const unsigned char *value) {
    return (uint64_t)read_le32(value) | ((uint64_t)read_le32(value + 4) << 32);
}

/* Validates a single-disk ZIP64 EOCD locator + ZIP64 EOCD record + central directory
 * chain immediately preceding a candidate classic EOCD at eocd_offset.
 * Returns 1 if valid ZIP64, 0 if not a valid ZIP64 directory, -1 if cancelled. */
static int validate_zip64_central_directory(rc_tar_reader *reader, uint64_t eocd_offset) {
    if (eocd_offset < 20) return 0;
    uint64_t locator_offset = eocd_offset - 20;
    unsigned char locator[20];
    ssize_t count;
    do { count = pread(reader->source.fd, locator, sizeof(locator), (off_t)locator_offset); }
    while (count < 0 && errno == EINTR);
    if (count != (ssize_t)sizeof(locator)) return 0;
    if (read_le32(locator) != UINT32_C(0x07064b50)) return 0;

    uint32_t locator_disk = read_le32(locator + 4);
    uint64_t z64_eocd_offset = read_le64(locator + 8);
    uint32_t total_disks = read_le32(locator + 16);
    if (locator_disk != 0 || total_disks > 1) return 0;
    if (z64_eocd_offset > locator_offset || locator_offset - z64_eocd_offset < 56) return 0;

    unsigned char z64[56];
    do { count = pread(reader->source.fd, z64, sizeof(z64), (off_t)z64_eocd_offset); }
    while (count < 0 && errno == EINTR);
    if (count != (ssize_t)sizeof(z64)) return 0;
    if (read_le32(z64) != UINT32_C(0x06064b50)) return 0;

    uint64_t z64_record_size = read_le64(z64 + 4);
    if (z64_record_size < 44 || z64_record_size > locator_offset - z64_eocd_offset - 12 ||
        z64_eocd_offset + 12 + z64_record_size != locator_offset) return 0;

    uint32_t z64_disk = read_le32(z64 + 16);
    uint32_t z64_cd_disk = read_le32(z64 + 20);
    uint64_t z64_disk_entries = read_le64(z64 + 24);
    uint64_t z64_total_entries = read_le64(z64 + 32);
    uint64_t z64_dir_size = read_le64(z64 + 40);
    uint64_t z64_dir_offset = read_le64(z64 + 48);
    if (z64_disk != 0 || z64_cd_disk != 0 || z64_disk_entries != z64_total_entries) return 0;
    if (z64_dir_offset > z64_eocd_offset || z64_dir_size != z64_eocd_offset - z64_dir_offset) return 0;

    uint64_t offset = z64_dir_offset;
    uint64_t end = z64_eocd_offset;
    uint64_t records = 0;
    unsigned char header[46];
    while (offset < end) {
        if (atomic_load_explicit(&reader->source.token->cancelled, memory_order_relaxed)) {
            snprintf(reader->error, sizeof(reader->error), "Scan cancelled");
            return -1;
        }
        if (records >= z64_total_entries || records >= RC_MAX_ZIP64_CENTRAL_ENTRIES) return 0;
        do { count = pread(reader->source.fd, header, sizeof(header), (off_t)offset); }
        while (count < 0 && errno == EINTR);
        if (count != (ssize_t)sizeof(header) || read_le32(header) != UINT32_C(0x02014b50)) return 0;
        uint64_t record_size = UINT64_C(46) + read_le16(header + 28) +
                               read_le16(header + 30) + read_le16(header + 32);
        if (record_size > end - offset) return 0;
        offset += record_size;
        records++;
    }
    return (offset == end && records == z64_total_entries) ? 1 : 0;
}

/* libarchive can stream local ZIP records to EOF even when the central
 * directory is truncated. Verify the directory terminator and every record. */
static int validate_zip_central_directory(rc_tar_reader *reader, int verify_entry_count) {
    reader->zip_cd_status = RC_ZIP_CD_MISSING;
    struct stat info;
    if (fstat(reader->source.fd, &info) != 0 || info.st_size < 22) {
        snprintf(reader->error, sizeof(reader->error), "ZIP end record is missing");
        return 0;
    }
    uint64_t file_size = (uint64_t)info.st_size;
    /* Older app writers padded ZIPs to libarchive's default 10 KiB block.
     * Accept that bounded zero padding while still validating every record. */
    const size_t maximum_padding = 10239;
    const size_t maximum_tail = 65557 + maximum_padding;
    size_t tail_size = file_size < maximum_tail ? (size_t)file_size : maximum_tail;
    unsigned char *tail = malloc(tail_size);
    if (!tail) {
        reader->zip_cd_status = RC_ZIP_CD_INVALID;
        snprintf(reader->error, sizeof(reader->error), "Unable to validate ZIP directory");
        return 0;
    }
    ssize_t count;
    do { count = pread(reader->source.fd, tail, tail_size, (off_t)(file_size - tail_size)); }
    while (count < 0 && errno == EINTR);
    if (count != (ssize_t)tail_size) {
        free(tail);
        reader->zip_cd_status = RC_ZIP_CD_INVALID;
        snprintf(reader->error, sizeof(reader->error), "Unable to read ZIP directory");
        return 0;
    }
    int found_signature = 0;
    int found_directory = 0;
    int found_zip64 = 0;
    uint64_t selected_records = 0;
    uint64_t selected_comment_start = 0;
    uint64_t selected_comment_end = 0;
    unsigned char header[46];
    for (ssize_t eocd = (ssize_t)tail_size - 22; eocd >= 0; --eocd) {
        if (read_le32(tail + eocd) != UINT32_C(0x06054b50)) continue;
        found_signature = 1;
        const unsigned char *record = tail + eocd;
        uint16_t comment_size = read_le16(record + 20);
        uint16_t disk = read_le16(record + 4);
        uint16_t central_disk = read_le16(record + 6);
        uint16_t disk_entries = read_le16(record + 8);
        uint16_t total_entries = read_le16(record + 10);
        uint32_t directory_size = read_le32(record + 12);
        uint32_t directory_offset = read_le32(record + 16);
        uint64_t eocd_offset = file_size - tail_size + (uint64_t)eocd;
        size_t record_end = (size_t)eocd + 22 + comment_size;
        if (record_end > tail_size || tail_size - record_end > maximum_padding) continue;
        int zero_padding = 1;
        for (size_t index = record_end; index < tail_size; ++index) {
            if (tail[index] != 0) { zero_padding = 0; break; }
        }
        if (!zero_padding) continue;
        if (disk || central_disk ||
            disk_entries != total_entries || total_entries == UINT16_MAX ||
            directory_size == UINT32_MAX || directory_offset == UINT32_MAX ||
            (uint64_t)directory_offset + directory_size != eocd_offset) {
            if (!found_zip64 &&
                (disk == 0 || disk == UINT16_MAX) &&
                (central_disk == 0 || central_disk == UINT16_MAX)) {
                int z64 = validate_zip64_central_directory(reader, eocd_offset);
                if (z64 < 0) {
                    free(tail);
                    return 0;
                }
                if (z64 == 1) found_zip64 = 1;
            }
            continue;
        }

        uint64_t offset = directory_offset;
        uint64_t end = offset + directory_size;
        uint64_t records = 0;
        int valid_directory = 1;
        while (offset < end) {
            if (atomic_load_explicit(&reader->source.token->cancelled, memory_order_relaxed)) {
                snprintf(reader->error, sizeof(reader->error), "Scan cancelled");
                free(tail);
                return 0;
            }
            if (records >= total_entries || records >= RC_MAX_ZIP_CENTRAL_ENTRIES) {
                valid_directory = 0;
                break;
            }
            do { count = pread(reader->source.fd, header, sizeof(header), (off_t)offset); }
            while (count < 0 && errno == EINTR);
            if (count != (ssize_t)sizeof(header) || read_le32(header) != UINT32_C(0x02014b50)) {
                valid_directory = 0;
                break;
            }
            uint64_t record_size = UINT64_C(46) + read_le16(header + 28) +
                                   read_le16(header + 30) + read_le16(header + 32);
            if (record_size > end - offset) {
                valid_directory = 0;
                break;
            }
            uint64_t name_offset = offset + 46;
            uint64_t name_remaining = read_le16(header + 28);
            unsigned char name_bytes[4096];
            while (name_remaining) {
                size_t request = name_remaining < sizeof(name_bytes) ? (size_t)name_remaining : sizeof(name_bytes);
                do { count = pread(reader->source.fd, name_bytes, request, (off_t)name_offset); }
                while (count < 0 && errno == EINTR);
                if (count == (ssize_t)request && memchr(name_bytes, '\\', request)) reader->unsafe_zip_path = 1;
                if (count != (ssize_t)request || reader->unsafe_zip_path) {
                    valid_directory = 0;
                    break;
                }
                name_offset += request;
                name_remaining -= request;
            }
            if (!valid_directory) break;
            offset += record_size;
            records++;
        }
        if (valid_directory && offset == end && records == total_entries &&
            (!verify_entry_count || records == reader->entries_seen)) {
            /* A comment may contain an independently plausible EOCD (even
             * an empty SFX archive). Inspect all candidates: prefer a complete
             * nonempty directory over an empty interpretation, then the earliest
             * EOCD within that class. Empty/SFX archives remain valid when no
             * nonempty directory exists. ZIP bytes alone cannot identify intent
             * for deliberately embedded valid archives: an empty outer ZIP whose
             * comment contains a valid nonempty ZIP selects that nonempty
             * interpretation. This is a deterministic nonempty-first policy,
             * with earliest EOCD breaking ties only within the same class. */
            if (!found_directory || records > 0 || selected_records == 0) {
                found_directory = 1;
                selected_records = records;
                selected_comment_start = eocd_offset + 22;
                selected_comment_end = selected_comment_start + comment_size;
            }
        }
    }
    free(tail);
    if (found_directory) {
        reader->zip_cd_status = RC_ZIP_CD_VALID;
        reader->source.zip_comment_start = selected_comment_start;
        reader->source.zip_comment_end = selected_comment_end;
        return 1;
    }
    if (found_zip64) {
        reader->zip_cd_status = RC_ZIP_CD_VALID_ZIP64;
    } else if (found_signature) {
        reader->zip_cd_status = RC_ZIP_CD_INVALID;
    } else {
        reader->zip_cd_status = RC_ZIP_CD_MISSING;
    }
    snprintf(reader->error, sizeof(reader->error), found_signature
             ? "ZIP central directory metadata or records are invalid"
             : "ZIP central directory terminator is missing");
    return 0;
}

/* Finishes validating the already-inflated gzip stream by draining only the
 * remaining tail (typically TAR zero-block padding + the 8-byte CRC32/ISIZE
 * trailer) without re-reading or re-decompressing earlier bytes. */
static int finish_gzip_stream(rc_tar_reader *reader, uint64_t maximum_output) {
    if (!reader->gzip_initialized) {
        snprintf(reader->error, sizeof(reader->error), "Gzip stream was not initialized");
        return 0;
    }
    if (reader->gzip_finished) {
        return reader->gzip_members > 0 ? 1 : 0;
    }
    if (reader->gzip_expanded > maximum_output) {
        snprintf(reader->error, sizeof(reader->error), "Expanded gzip validation limit exceeded");
        return 0;
    }

    unsigned char output[64 * 1024];
    for (;;) {
        if (atomic_load_explicit(&reader->source.token->cancelled, memory_order_relaxed)) {
            snprintf(reader->error, sizeof(reader->error), "Scan cancelled");
            return 0;
        }
        if (reader->gzip_stream_ended) {
            if (reader->gzip_stream.avail_in == 0 && !reader->gzip_eof_input) {
                ssize_t count = read_raw_input(&reader->source, reader->gzip_input, sizeof(reader->gzip_input),
                                               NULL, reader->error, sizeof(reader->error));
                if (count < 0) return 0;
                if (count == 0) {
                    reader->gzip_eof_input = 1;
                } else {
                    reader->gzip_stream.next_in = reader->gzip_input;
                    reader->gzip_stream.avail_in = (uInt)count;
                }
            }
            if (reader->gzip_stream.avail_in == 0 && reader->gzip_eof_input) {
                reader->gzip_finished = 1;
                return reader->gzip_members > 0 ? 1 : 0;
            }
            if (reader->gzip_members >= RC_MAX_GZIP_MEMBERS) {
                snprintf(reader->error, sizeof(reader->error), "Gzip member count limit exceeded");
                return 0;
            }
            Bytef *next_in = reader->gzip_stream.next_in;
            uInt avail_in = reader->gzip_stream.avail_in;
            if (inflateReset2(&reader->gzip_stream, MAX_WBITS + 16) != Z_OK) {
                snprintf(reader->error, sizeof(reader->error), "Unable to continue gzip validation");
                return 0;
            }
            reader->gzip_stream.next_in = next_in;
            reader->gzip_stream.avail_in = avail_in;
            reader->gzip_stream_ended = 0;
        }
        if (reader->gzip_stream.avail_in == 0) {
            ssize_t count = read_raw_input(&reader->source, reader->gzip_input, sizeof(reader->gzip_input),
                                           NULL, reader->error, sizeof(reader->error));
            if (count < 0) return 0;
            if (count == 0) {
                reader->gzip_eof_input = 1;
                snprintf(reader->error, sizeof(reader->error), "Truncated gzip stream");
                return 0;
            }
            reader->gzip_stream.next_in = reader->gzip_input;
            reader->gzip_stream.avail_in = (uInt)count;
        }

        reader->gzip_stream.next_out = output;
        reader->gzip_stream.avail_out = (uInt)sizeof(output);
        int status = inflate(&reader->gzip_stream, Z_NO_FLUSH);
        uint64_t produced = (uint64_t)sizeof(output) - reader->gzip_stream.avail_out;
        if (produced > maximum_output - reader->gzip_expanded) {
            snprintf(reader->error, sizeof(reader->error), "Expanded gzip validation limit exceeded");
            return 0;
        }
        reader->gzip_expanded += produced;
        if (status == Z_STREAM_END) {
            reader->gzip_members++;
            reader->gzip_stream_ended = 1;
            continue;
        }
        if (status != Z_OK) {
            snprintf(reader->error, sizeof(reader->error), "Invalid gzip trailer or checksum");
            return 0;
        }
    }
}

/* A link target is decoded like an entry name: UTF-8, or for ZIP CP852 then CP437. */
static void store_symlink_target(rc_tar_reader *reader, struct archive_entry *entry) {
    const char *target = archive_entry_symlink_utf8(entry);
    char *decoded = NULL;
    if (!target && (archive_format(reader->archive) & ARCHIVE_FORMAT_BASE_MASK) == ARCHIVE_FORMAT_ZIP) {
        const char *legacy = archive_entry_symlink(entry);
        decoded = legacy ? decode_legacy_zip_name(legacy) : NULL;
        target = decoded;
    }
    size_t length = target ? strlen(target) : 0;
    if (length == 0 || length > 16384) {
        free(decoded);
        reader->symlink_state = -1;
        return;
    }
    reader->symlink_buffer = decoded ? decoded : strdup(target);
    reader->symlink_state = reader->symlink_buffer ? 1 : -1;
}

int rc_archive_reader_current_symlink(rc_tar_reader *reader, const char **utf8_target) {
    if (utf8_target) *utf8_target = NULL;
    if (!reader || !reader->current_active) return 0;
    if (reader->symlink_state == 1 && utf8_target) *utf8_target = reader->symlink_buffer;
    return reader->symlink_state;
}

int rc_tar_reader_next_header(rc_tar_reader *reader, const char **utf8_path, int *type,
                              int64_t *declared_size, uint64_t maximum_total_bytes) {
    if (!reader || !reader->archive || !utf8_path || !type || !declared_size) return -1;
    if (reader->error[0]) return -1;
    if (reader->current_active) {
        snprintf(reader->error, sizeof(reader->error), "Previous archive entry data was not consumed");
        return -1;
    }
    struct archive_entry *entry = NULL;
    int status = archive_read_next_header(reader->archive, &entry);
    if (status == ARCHIVE_EOF) {
        if (!reader->format_checked && !check_detected_format(reader)) return -1;
        /* The legacy ZIP browser accepts classic single-disk ZIP only and
         * validates its central directory explicitly. Generic libarchive
         * reads support additional ZIP variants (including ZIP64); libarchive
         * validates entry data/CRC while it is consumed, so don't apply the
         * narrower legacy central-directory rules to those readers. */
        if (reader->expected_zip == 1 && !validate_zip_central_directory(reader, 1)) return -1;
        /* TAR zero blocks can end libarchive before it pulls gzip's trailer. */
        if (reader->expected_zip == 0 && reader->expected_gzip > 0) {
            uint64_t max_output = (maximum_total_bytes > UINT64_MAX - UINT64_C(1073741824))
                ? UINT64_MAX
                : maximum_total_bytes + UINT64_C(1073741824);
            if (!finish_gzip_stream(reader, max_output)) return -1;
        }
        return 0;
    }
    if (status != ARCHIVE_OK) {
        /* libarchive returns its entry even when the header read fails. */
        note_encryption_failure(reader, 0, entry && archive_entry_is_metadata_encrypted(entry) > 0);
        snprintf(reader->error, sizeof(reader->error), "%s",
                 archive_error_string(reader->archive) ?: "Malformed or truncated archive");
        return -1;
    }
    if (!check_detected_format(reader)) return -1;
    reader->entries_seen++;

    const char *raw_path = archive_entry_pathname_utf8(entry);
    char *decoded_path = NULL;
    /* A ZIP name flagged as UTF-8 that is not UTF-8 already failed the header
     * read above. Only unflagged ZIP names reach this decoding; the result
     * goes through the same path checks as any other name. TAR and the other
     * formats still require UTF-8. */
    if (!raw_path && (archive_format(reader->archive) & ARCHIVE_FORMAT_BASE_MASK) == ARCHIVE_FORMAT_ZIP) {
        const char *legacy_path = archive_entry_pathname(entry);
        decoded_path = legacy_path ? decode_legacy_zip_name(legacy_path) : NULL;
        if (decoded_path) {
            raw_path = decoded_path;
            reader->converted_names = 1;
        }
    }
    if (!raw_path) {
        snprintf(reader->error, sizeof(reader->error), "Entry name is not valid UTF-8");
        return -1;
    }
    size_t path_length = strlen(raw_path);
    if (path_length > 16384) {
        free(decoded_path);
        snprintf(reader->error, sizeof(reader->error), "Archive entry path exceeds the supported size");
        return -1;
    }
    free(reader->path_buffer);
    if (decoded_path) {
        reader->path_buffer = decoded_path;
    } else {
        reader->path_buffer = malloc(path_length + 1);
        if (!reader->path_buffer) {
            snprintf(reader->error, sizeof(reader->error), "Unable to allocate archive entry path");
            return -1;
        }
        memcpy(reader->path_buffer, raw_path, path_length + 1);
    }
    *utf8_path = reader->path_buffer;
    mode_t filetype = archive_entry_filetype(entry);
    free(reader->symlink_buffer);
    reader->symlink_buffer = NULL;
    reader->symlink_state = 0;
    if (!archive_entry_hardlink(entry) && archive_entry_symlink(entry)) store_symlink_target(reader, entry);
    if (archive_entry_symlink(entry) || archive_entry_hardlink(entry)) *type = RC_TAR_ENTRY_LINK;
    else if (filetype == AE_IFDIR) *type = RC_TAR_ENTRY_DIRECTORY;
    else if (filetype == AE_IFREG) *type = RC_TAR_ENTRY_REGULAR;
    else *type = RC_TAR_ENTRY_SPECIAL;
    *declared_size = archive_entry_size_is_set(entry) ? archive_entry_size(entry) : 0;
    reader->current_mode = (uint32_t)archive_entry_perm(entry);
    reader->current_mtime_seconds = archive_entry_mtime(entry);
    reader->current_mtime_nanoseconds = archive_entry_mtime_nsec(entry);
    reader->current_mtime_set = archive_entry_mtime_is_set(entry) ? 1 : 0;
    reader->current_encrypted = archive_entry_is_encrypted(entry);
    if (*declared_size < 0 || (uint64_t)*declared_size > maximum_total_bytes - reader->consumed) {
        snprintf(reader->error, sizeof(reader->error), "Expanded archive data limit exceeded");
        return -1;
    }

    reader->current_declared = (uint64_t)*declared_size;
    reader->current_read = 0;
    reader->current_active = 1;
    return 1;
}

int64_t rc_tar_reader_read_data(rc_tar_reader *reader, void *buffer, size_t capacity,
                                uint64_t maximum_total_bytes) {
    if (!reader || !reader->archive || !buffer || capacity == 0 || !reader->current_active) return -1;
    if (reader->error[0]) return -1;
    if (atomic_load_explicit(&reader->source.token->cancelled, memory_order_relaxed)) {
        snprintf(reader->error, sizeof(reader->error), "Scan cancelled");
        return -1;
    }
    /* A symbolic link has no payload: its target came with the header. libarchive's
     * ZIP reader inflates a deflated target there and counts it as entry data, so
     * archive_read_data would return that many zero bytes as a sparse hole. */
    la_ssize_t count = reader->symlink_state ? 0 : archive_read_data(reader->archive, buffer, capacity);
    if (count < 0) {
        note_encryption_failure(reader, reader->current_encrypted, 0);
        snprintf(reader->error, sizeof(reader->error), "%s",
                 archive_error_string(reader->archive) ?: "Malformed or truncated archive entry");
        return -1;
    }
    if (count > 0) {
        if ((uint64_t)count > reader->current_declared - reader->current_read) {
            snprintf(reader->error, sizeof(reader->error), "Archive data exceeds its declared size");
            return -1;
        }
        if ((uint64_t)count > maximum_total_bytes - reader->consumed) {
            snprintf(reader->error, sizeof(reader->error), "Expanded archive data limit exceeded");
            return -1;
        }
        reader->consumed += (uint64_t)count;
        reader->current_read += (uint64_t)count;
        return (int64_t)count;
    }
    if (reader->current_declared > reader->current_read) {
        uint64_t missing = reader->current_declared - reader->current_read;
        if (missing > maximum_total_bytes - reader->consumed) {
            snprintf(reader->error, sizeof(reader->error), "Expanded archive data limit exceeded");
            return -1;
        }
        reader->consumed += missing;
    }
    reader->current_active = 0;
    return 0;
}

int rc_tar_reader_next(rc_tar_reader *reader, const char **utf8_path, int *type,
                       int64_t *declared_size, uint64_t maximum_total_bytes) {
    int status = rc_tar_reader_next_header(reader, utf8_path, type, declared_size, maximum_total_bytes);
    if (status != 1) return status;
    unsigned char buffer[64 * 1024];
    int64_t count;
    do { count = rc_tar_reader_read_data(reader, buffer, sizeof(buffer), maximum_total_bytes); }
    while (count > 0);
    return count == 0 ? 1 : -1;
}

const char *rc_tar_reader_error(rc_tar_reader *reader) {
    if (!reader) return "Unable to initialize TAR reader";
    if (reader->error[0]) return reader->error;
    const char *detail = archive_error_string(reader->archive);
    return detail ? detail : "Invalid or truncated TAR archive";
}

uint64_t rc_tar_reader_raw_bytes_read(const rc_tar_reader *reader) {
    return reader ? reader->source.raw_bytes_read : 0;
}

void rc_tar_reader_close(rc_tar_reader *reader) {
    if (!reader) return;
    if (reader->archive) archive_read_free(reader->archive);
    if (reader->gzip_initialized) inflateEnd(&reader->gzip_stream);
    if (reader->utf8_locale) {
        uselocale(reader->previous_locale);
        freelocale(reader->utf8_locale);
    }
    free(reader->path_buffer);
    free(reader->symlink_buffer);
    memset(&reader->source, 0, sizeof(reader->source));
    free(reader);
}

int rc_zip_reader_next_header(rc_zip_reader *reader, const char **utf8_path, int *type,
                              int64_t *declared_size, uint64_t maximum_total_bytes) {
    return rc_tar_reader_next_header(reader, utf8_path, type, declared_size, maximum_total_bytes);
}

int64_t rc_zip_reader_read_data(rc_zip_reader *reader, void *buffer, size_t capacity,
                                uint64_t maximum_total_bytes) {
    return rc_tar_reader_read_data(reader, buffer, capacity, maximum_total_bytes);
}

void rc_archive_reader_current_metadata(rc_tar_reader *reader, uint32_t *mode,
                                        int64_t *mtime_seconds, int64_t *mtime_nanoseconds) {
    if (!reader) return;
    if (mode) *mode = reader->current_mode;
    if (mtime_seconds) *mtime_seconds = reader->current_mtime_seconds;
    if (mtime_nanoseconds) *mtime_nanoseconds = reader->current_mtime_nanoseconds;
}

int rc_archive_reader_current_mtime(rc_tar_reader *reader, int64_t *mtime_seconds, int64_t *mtime_nanoseconds) {
    if (!reader || !reader->current_mtime_set) return 0;
    if (mtime_seconds) *mtime_seconds = reader->current_mtime_seconds;
    if (mtime_nanoseconds) *mtime_nanoseconds = reader->current_mtime_nanoseconds;
    return 1;
}

const char *rc_zip_reader_error(rc_zip_reader *reader) { return rc_tar_reader_error(reader); }
void rc_zip_reader_close(rc_zip_reader *reader) { rc_tar_reader_close(reader); }

static void set_error_text(char *error, size_t error_size, const char *message) {
    if (error && error_size > 0) {
        snprintf(error, error_size, "%s", message ? message : "");
    }
}

/* 1 when `pending` and every byte of fd from `offset` to its end are zero, 0 when one is
 * not, -1 when cancelled, -2 on a read error. Reads at most RC_MAX_ARCHIVE_INPUT_BYTES. */
static int remaining_bytes_are_zero(int fd, rc_cancel_token *token, const unsigned char *pending,
                                    size_t pending_length, uint64_t offset) {
    for (size_t index = 0; index < pending_length; ++index) {
        if (pending[index] != 0) return 0;
    }
    unsigned char chunk[64 * 1024];
    while (offset < RC_MAX_ARCHIVE_INPUT_BYTES) {
        if (atomic_load_explicit(&token->cancelled, memory_order_relaxed)) return -1;
        uint64_t remaining = RC_MAX_ARCHIVE_INPUT_BYTES - offset;
        size_t request = remaining < sizeof(chunk) ? (size_t)remaining : sizeof(chunk);
        ssize_t count;
        do { count = pread(fd, chunk, request, (off_t)offset); }
        while (count < 0 && errno == EINTR);
        if (count < 0) return -2;
        if (count == 0) return 1;
        for (ssize_t index = 0; index < count; ++index) {
            if (chunk[index] != 0) return 0;
        }
        offset += (uint64_t)count;
    }
    return 0;
}

/* Reads up to `capacity` bytes from the start of the decompressed stream of fd (any
 * in-process filter, raw format). Returns the count, or -1 when nothing can be read. */
int rc_raw_stream_read_prefix(int fd, rc_cancel_token *token, void *buffer, size_t capacity) {
    if (!buffer || capacity == 0) return -1;
    rc_tar_reader *reader = rc_raw_stream_reader_open_fd(fd, token);
    if (!reader) return -1;
    if (reader->error[0]) { rc_tar_reader_close(reader); return -1; }
    struct archive_entry *entry = NULL;
    if (archive_read_next_header(reader->archive, &entry) != ARCHIVE_OK) {
        rc_tar_reader_close(reader);
        return -1;
    }
    size_t filled = 0;
    while (filled < capacity) {
        la_ssize_t count = archive_read_data(reader->archive, (unsigned char *)buffer + filled, capacity - filled);
        if (count <= 0) break;
        filled += (size_t)count;
    }
    rc_tar_reader_close(reader);
    return (int)filled;
}

int rc_verify_gzip_stream_fd(int fd, rc_cancel_token *token, uint64_t maximum_output,
                             uint64_t *output_bytes, char *error, size_t error_size) {
    if (output_bytes) *output_bytes = 0;
    set_error_text(error, error_size, "");
    if (fd < 0 || !token) {
        set_error_text(error, error_size, "Invalid gzip verification input");
        return RC_STREAM_VERIFY_IO_ERROR;
    }
    if (atomic_load_explicit(&token->cancelled, memory_order_relaxed)) {
        set_error_text(error, error_size, "Scan cancelled");
        return RC_STREAM_VERIFY_CANCELLED;
    }

    const size_t chunk_size = 64 * 1024;
    unsigned char *input = malloc(chunk_size);
    unsigned char *output = malloc(chunk_size);
    if (!input || !output) {
        free(input);
        free(output);
        set_error_text(error, error_size, "Unable to allocate gzip verification buffers");
        return RC_STREAM_VERIFY_IO_ERROR;
    }

    z_stream stream;
    memset(&stream, 0, sizeof(stream));
    if (inflateInit2(&stream, MAX_WBITS + 16) != Z_OK) {
        free(input);
        free(output);
        set_error_text(error, error_size, "Unable to initialize gzip decompression");
        return RC_STREAM_VERIFY_IO_ERROR;
    }

    uint64_t offset = 0;
    uint64_t expanded = 0;
    unsigned int members = 0;
    int stream_ended = 0;
    int eof_input = 0;
    int result = RC_STREAM_VERIFY_OK;

    for (;;) {
        if (atomic_load_explicit(&token->cancelled, memory_order_relaxed)) {
            set_error_text(error, error_size, "Scan cancelled");
            result = RC_STREAM_VERIFY_CANCELLED;
            break;
        }
        if (stream_ended) {
            if (stream.avail_in == 0 && !eof_input) {
                if (offset >= RC_MAX_ARCHIVE_INPUT_BYTES) {
                    unsigned char extra;
                    ssize_t extra_count;
                    do { extra_count = pread(fd, &extra, 1, (off_t)offset); }
                    while (extra_count < 0 && errno == EINTR);
                    if (extra_count < 0) {
                        set_error_text(error, error_size, "Unable to read archive source");
                        result = RC_STREAM_VERIFY_IO_ERROR;
                        break;
                    }
                    if (extra_count != 0) {
                        set_error_text(error, error_size, "Archive input limit exceeded");
                        result = RC_STREAM_VERIFY_INPUT_LIMIT;
                        break;
                    }
                    eof_input = 1;
                } else {
                    uint64_t remaining = RC_MAX_ARCHIVE_INPUT_BYTES - offset;
                    size_t request = remaining < chunk_size ? (size_t)remaining : chunk_size;
                    ssize_t count;
                    do { count = pread(fd, input, request, (off_t)offset); }
                    while (count < 0 && errno == EINTR);
                    if (count < 0) {
                        set_error_text(error, error_size, "Unable to read archive source");
                        result = RC_STREAM_VERIFY_IO_ERROR;
                        break;
                    }
                    if (count == 0) {
                        eof_input = 1;
                    } else {
                        offset += (uint64_t)count;
                        stream.next_in = input;
                        stream.avail_in = (uInt)count;
                    }
                }
            }
            if (stream.avail_in == 0 && eof_input) {
                if (members == 0) {
                    set_error_text(error, error_size, "Compressed stream is empty");
                    result = RC_STREAM_VERIFY_DAMAGED;
                } else {
                    result = RC_STREAM_VERIFY_OK;
                }
                break;
            }
            /* Zero bytes after the last complete member are block padding from tape-style
             * writers: extraction accepts them and `gzip -t` only warns, so they are not
             * damage. Anything else after a member must be another valid gzip member. */
            if (stream.next_in[0] == 0) {
                int zeros = remaining_bytes_are_zero(fd, token, stream.next_in, stream.avail_in, offset);
                if (zeros == 1) {
                    result = RC_STREAM_VERIFY_OK;
                } else if (zeros == -1) {
                    set_error_text(error, error_size, "Scan cancelled");
                    result = RC_STREAM_VERIFY_CANCELLED;
                } else if (zeros == -2) {
                    set_error_text(error, error_size, "Unable to read archive source");
                    result = RC_STREAM_VERIFY_IO_ERROR;
                } else {
                    set_error_text(error, error_size, "Compressed data is damaged (unexpected data after the last member)");
                    result = RC_STREAM_VERIFY_DAMAGED;
                }
                break;
            }
            if (members >= RC_MAX_GZIP_MEMBERS) {
                set_error_text(error, error_size, "Gzip member count limit exceeded");
                result = RC_STREAM_VERIFY_DAMAGED;
                break;
            }
            Bytef *next_in = stream.next_in;
            uInt avail_in = stream.avail_in;
            if (inflateReset(&stream) != Z_OK) {
                set_error_text(error, error_size, "Unable to continue gzip decompression");
                result = RC_STREAM_VERIFY_DAMAGED;
                break;
            }
            stream.next_in = next_in;
            stream.avail_in = avail_in;
            stream_ended = 0;
        }

        if (stream.avail_in == 0) {
            if (offset >= RC_MAX_ARCHIVE_INPUT_BYTES) {
                unsigned char extra;
                ssize_t extra_count;
                do { extra_count = pread(fd, &extra, 1, (off_t)offset); }
                while (extra_count < 0 && errno == EINTR);
                if (extra_count < 0) {
                    set_error_text(error, error_size, "Unable to read archive source");
                    result = RC_STREAM_VERIFY_IO_ERROR;
                    break;
                }
                if (extra_count != 0) {
                    set_error_text(error, error_size, "Archive input limit exceeded");
                    result = RC_STREAM_VERIFY_INPUT_LIMIT;
                    break;
                }
                set_error_text(error, error_size, "Compressed data is truncated");
                result = RC_STREAM_VERIFY_DAMAGED;
                break;
            }
            uint64_t remaining = RC_MAX_ARCHIVE_INPUT_BYTES - offset;
            size_t request = remaining < chunk_size ? (size_t)remaining : chunk_size;
            ssize_t count;
            do { count = pread(fd, input, request, (off_t)offset); }
            while (count < 0 && errno == EINTR);
            if (count < 0) {
                set_error_text(error, error_size, "Unable to read archive source");
                result = RC_STREAM_VERIFY_IO_ERROR;
                break;
            }
            if (count == 0) {
                set_error_text(error, error_size, "Compressed data is truncated");
                result = RC_STREAM_VERIFY_DAMAGED;
                break;
            }
            offset += (uint64_t)count;
            stream.next_in = input;
            stream.avail_in = (uInt)count;
        }

        stream.next_out = output;
        stream.avail_out = (uInt)chunk_size;
        int status = inflate(&stream, Z_NO_FLUSH);
        uint64_t produced = (uint64_t)chunk_size - stream.avail_out;
        if (produced > maximum_output - expanded) {
            set_error_text(error, error_size, "Expanded archive data limit exceeded");
            result = RC_STREAM_VERIFY_EXPANDED_LIMIT;
            break;
        }
        expanded += produced;

        if (status == Z_STREAM_END) {
            members++;
            stream_ended = 1;
            continue;
        }
        if (status == Z_OK) {
            continue;
        }
        if (error && error_size > 0) {
            const char *zmsg = stream.msg;
            if (zmsg && strstr(zmsg, "data check")) {
                snprintf(error, error_size, "Compressed data is damaged (CRC mismatch)");
            } else if (zmsg && strstr(zmsg, "length check")) {
                snprintf(error, error_size, "Compressed data is damaged (length mismatch)");
            } else if (zmsg && zmsg[0]) {
                snprintf(error, error_size, "Compressed data is damaged (%s)", zmsg);
            } else {
                snprintf(error, error_size, "Compressed data is damaged");
            }
        }
        result = RC_STREAM_VERIFY_DAMAGED;
        break;
    }

    inflateEnd(&stream);
    free(input);
    free(output);
    if (output_bytes) *output_bytes = expanded;
    return result;
}

rc_tar_reader *rc_raw_stream_reader_open_fd(int fd, rc_cancel_token *token) {
    if (fd < 0 || !token) return NULL;
    rc_tar_reader *reader = calloc(1, sizeof(*reader));
    if (!reader) return NULL;
    reader->source.fd = fd;
    reader->source.token = token;
    reader->source.input_limit = RC_MAX_ARCHIVE_INPUT_BYTES;
    reader->expected_gzip = -1;
    reader->expected_zip = 3;
    reader->archive = archive_read_new();
    if (!reader->archive) {
        free(reader);
        return NULL;
    }
    if (!register_in_process_read_filters(reader->archive)) {
        snprintf(reader->error, sizeof(reader->error), "Unable to register in-process decompression");
        return reader;
    }
    if (archive_read_support_format_raw(reader->archive) != ARCHIVE_OK) {
        snprintf(reader->error, sizeof(reader->error), "%s",
                 archive_error_string(reader->archive) ?: "Unable to configure raw stream reader");
        return reader;
    }
    int open_status = (archive_read_set_open_callback(reader->archive, source_open) == ARCHIVE_OK &&
                       archive_read_set_read_callback(reader->archive, source_read) == ARCHIVE_OK &&
                       archive_read_set_seek_callback(reader->archive, source_seek) == ARCHIVE_OK &&
                       archive_read_set_skip_callback(reader->archive, source_skip) == ARCHIVE_OK &&
                       archive_read_set_close_callback(reader->archive, source_close) == ARCHIVE_OK &&
                       archive_read_set_callback_data(reader->archive, &reader->source) == ARCHIVE_OK &&
                       archive_read_open1(reader->archive) == ARCHIVE_OK) ? ARCHIVE_OK : ARCHIVE_FATAL;
    if (open_status != ARCHIVE_OK && !reader->error[0]) {
        snprintf(reader->error, sizeof(reader->error), "%s",
                 archive_error_string(reader->archive) ?: "Unable to open compressed stream");
    }
    return reader;
}

int rc_verify_compressed_stream_fd(int fd, rc_cancel_token *token, uint64_t maximum_output,
                                   uint64_t *output_bytes, char *error, size_t error_size) {
    if (output_bytes) *output_bytes = 0;
    set_error_text(error, error_size, "");
    if (fd < 0 || !token) {
        set_error_text(error, error_size, "Invalid stream verification input");
        return RC_STREAM_VERIFY_IO_ERROR;
    }
    if (atomic_load_explicit(&token->cancelled, memory_order_relaxed)) {
        set_error_text(error, error_size, "Scan cancelled");
        return RC_STREAM_VERIFY_CANCELLED;
    }

    rc_tar_reader *reader = rc_raw_stream_reader_open_fd(fd, token);
    if (!reader) {
        set_error_text(error, error_size, "Unable to initialize stream verification reader");
        return RC_STREAM_VERIFY_IO_ERROR;
    }
    if (reader->error[0]) {
        int err = archive_errno(reader->archive);
        int cancelled = atomic_load_explicit(&token->cancelled, memory_order_relaxed) || err == ECANCELED;
        set_error_text(error, error_size, reader->error);
        rc_tar_reader_close(reader);
        if (cancelled) return RC_STREAM_VERIFY_CANCELLED;
        if (err == EFBIG) return RC_STREAM_VERIFY_INPUT_LIMIT;
        return RC_STREAM_VERIFY_DAMAGED;
    }

    const size_t chunk_size = 64 * 1024;
    unsigned char *output = malloc(chunk_size);
    if (!output) {
        rc_tar_reader_close(reader);
        set_error_text(error, error_size, "Unable to allocate stream verification buffer");
        return RC_STREAM_VERIFY_IO_ERROR;
    }

    uint64_t expanded = 0;
    int result = RC_STREAM_VERIFY_OK;
    for (;;) {
        if (atomic_load_explicit(&token->cancelled, memory_order_relaxed)) {
            set_error_text(error, error_size, "Scan cancelled");
            result = RC_STREAM_VERIFY_CANCELLED;
            break;
        }
        struct archive_entry *entry = NULL;
        int header_status = archive_read_next_header(reader->archive, &entry);
        if (header_status == ARCHIVE_EOF) {
            result = RC_STREAM_VERIFY_OK;
            break;
        }
        if (header_status != ARCHIVE_OK) {
            int err = archive_errno(reader->archive);
            if (atomic_load_explicit(&token->cancelled, memory_order_relaxed) || err == ECANCELED) {
                set_error_text(error, error_size, "Scan cancelled");
                result = RC_STREAM_VERIFY_CANCELLED;
            } else if (err == EFBIG) {
                set_error_text(error, error_size, "Archive input limit exceeded");
                result = RC_STREAM_VERIFY_INPUT_LIMIT;
            } else {
                set_error_text(error, error_size,
                               archive_error_string(reader->archive) ?: "Compressed data is damaged");
                result = RC_STREAM_VERIFY_DAMAGED;
            }
            break;
        }
        for (;;) {
            if (atomic_load_explicit(&token->cancelled, memory_order_relaxed)) {
                set_error_text(error, error_size, "Scan cancelled");
                result = RC_STREAM_VERIFY_CANCELLED;
                break;
            }
            la_ssize_t count = archive_read_data(reader->archive, output, chunk_size);
            if (count == 0) break;
            if (count < 0) {
                int err = archive_errno(reader->archive);
                if (atomic_load_explicit(&token->cancelled, memory_order_relaxed) || err == ECANCELED) {
                    set_error_text(error, error_size, "Scan cancelled");
                    result = RC_STREAM_VERIFY_CANCELLED;
                } else if (err == EFBIG) {
                    set_error_text(error, error_size, "Archive input limit exceeded");
                    result = RC_STREAM_VERIFY_INPUT_LIMIT;
                } else {
                    set_error_text(error, error_size,
                                   archive_error_string(reader->archive) ?: "Compressed data is damaged");
                    result = RC_STREAM_VERIFY_DAMAGED;
                }
                break;
            }
            if ((uint64_t)count > maximum_output - expanded) {
                set_error_text(error, error_size, "Expanded archive data limit exceeded");
                result = RC_STREAM_VERIFY_EXPANDED_LIMIT;
                break;
            }
            expanded += (uint64_t)count;
        }
        if (result != RC_STREAM_VERIFY_OK) break;
    }

    if (result == RC_STREAM_VERIFY_OK) {
        int close_status = archive_read_close(reader->archive);
        if (close_status != ARCHIVE_OK) {
            int err = archive_errno(reader->archive);
            if (atomic_load_explicit(&token->cancelled, memory_order_relaxed) || err == ECANCELED) {
                set_error_text(error, error_size, "Scan cancelled");
                result = RC_STREAM_VERIFY_CANCELLED;
            } else {
                set_error_text(error, error_size,
                               archive_error_string(reader->archive) ?: "Compressed data is damaged");
                result = RC_STREAM_VERIFY_DAMAGED;
            }
        }
    }

    free(output);
    rc_tar_reader_close(reader);
    if (output_bytes) *output_bytes = expanded;
    return result;
}
