#ifndef RANGE_COMMANDER_LIBARCHIVE_BRIDGE_H
#define RANGE_COMMANDER_LIBARCHIVE_BRIDGE_H

#include <stdint.h>
#include <stddef.h>

typedef struct rc_tar_reader rc_tar_reader;
typedef struct rc_tar_reader rc_zip_reader;
typedef struct rc_cancel_token rc_cancel_token;
typedef struct rc_archive_writer rc_archive_writer;

enum {
    RC_TAR_ENTRY_REGULAR = 1,
    RC_TAR_ENTRY_DIRECTORY = 2,
    RC_TAR_ENTRY_LINK = 3,
    RC_TAR_ENTRY_SPECIAL = 4
};

/// Why an encrypted archive failed, from rc_archive_reader_encryption_failure.
enum {
    RC_ARCHIVE_ENCRYPTION_NONE = 0,
    RC_ARCHIVE_PASSWORD_REQUIRED = 1,
    RC_ARCHIVE_PASSWORD_INCORRECT = 2,
    RC_ARCHIVE_ENCRYPTION_UNSUPPORTED = 3
};

/// Outcome of whole-stream decompression verification (rc_verify_gzip_stream_fd /
/// rc_verify_compressed_stream_fd).
enum {
    RC_STREAM_VERIFY_OK = 0,
    RC_STREAM_VERIFY_DAMAGED = 1,
    RC_STREAM_VERIFY_CANCELLED = 2,
    RC_STREAM_VERIFY_EXPANDED_LIMIT = 3,
    RC_STREAM_VERIFY_INPUT_LIMIT = 4,
    RC_STREAM_VERIFY_IO_ERROR = 5
};

/// ZIP central directory validation outcome recorded when libarchive detects a ZIP
/// archive, from rc_archive_reader_zip_central_directory_status.
enum {
    RC_ZIP_CD_NOT_APPLICABLE = 0,
    RC_ZIP_CD_VALID = 1,
    RC_ZIP_CD_VALID_ZIP64 = 2,
    RC_ZIP_CD_MISSING = 3,
    RC_ZIP_CD_INVALID = 4
};

rc_cancel_token *rc_cancel_token_create(void);
void rc_cancel_token_cancel(rc_cancel_token *token);
void rc_cancel_token_destroy(rc_cancel_token *token);

/// Takes ownership of neither fd nor token. Reads exclusively with pread(2).
/// expected_gzip must match the filename's declared format; actual format and
/// filter are checked after libarchive detects them.
rc_tar_reader *rc_tar_reader_open_fd(int fd, int expected_gzip, rc_cancel_token *token);
/// Returns 1 for an entry, 0 for a clean end, and -1 for any malformed or I/O error.
/// Entry data is fully consumed here so truncation and expansion limits can be checked.
int rc_tar_reader_next(rc_tar_reader *reader, const char **utf8_path, int *type,
                       int64_t *declared_size, uint64_t maximum_total_bytes);
/// Copy-out variant: exposes each header, then streams its payload via read_data.
/// The next header is rejected until the current payload has been consumed.
int rc_tar_reader_next_header(rc_tar_reader *reader, const char **utf8_path, int *type,
                              int64_t *declared_size, uint64_t maximum_total_bytes);
int64_t rc_tar_reader_read_data(rc_tar_reader *reader, void *buffer, size_t capacity,
                                uint64_t maximum_total_bytes);
const char *rc_tar_reader_error(rc_tar_reader *reader);
uint64_t rc_tar_reader_raw_bytes_read(const rc_tar_reader *reader);
void rc_tar_reader_close(rc_tar_reader *reader);

/// ZIP/JAR stream reader. Like the TAR reader, it borrows fd and token and
/// reports malformed central directories and entry CRC/read errors.
rc_zip_reader *rc_zip_reader_open_fd(int fd, rc_cancel_token *token);
/// Detects any archive format and filter compiled into this libarchive build.
/// Content is detected by libarchive; no filename extension is consulted.
rc_tar_reader *rc_archive_reader_open_fd(int fd, rc_cancel_token *token);
/// Same, with a non-empty password for encrypted ZIP entries. libarchive copies it;
/// the caller keeps ownership of its string.
rc_tar_reader *rc_archive_reader_open_fd_with_passphrase(int fd, rc_cancel_token *token, const char *passphrase);
const char *rc_archive_reader_format_name(rc_tar_reader *reader);
/// True only after libarchive has detected the ZIP base format.
int rc_archive_reader_is_zip(rc_tar_reader *reader);
const char *rc_archive_reader_filter_name(rc_tar_reader *reader);
/// Non-zero when at least one non-none compression filter was detected on this reader.
int rc_archive_reader_has_compression_filter(rc_tar_reader *reader);
/// Non-zero when the reader's only compression filter is gzip.
int rc_archive_reader_is_single_gzip_filter(rc_tar_reader *reader);
/// Returns RC_ZIP_CD_* recorded when libarchive detected the ZIP format.
/// Extraction and browsing keep tolerating non-classic directories; Test Archive uses
/// this to reject missing or damaged central directories while allowing valid ZIP64.
int rc_archive_reader_zip_central_directory_status(rc_tar_reader *reader);
/// Verifies a gzip-compressed file from offset 0 through its final trailer (CRC32 and
/// ISIZE) using zlib, supporting concatenated gzip members and discarding all output.
/// Reads exclusively with pread(2), honours token and maximum_output, and returns RC_STREAM_VERIFY_*.
int rc_verify_gzip_stream_fd(int fd, rc_cancel_token *token, uint64_t maximum_output,
                             uint64_t *output_bytes, char *error, size_t error_size);
/// Opens a raw-format libarchive reader on fd with the same in-process filters as
/// rc_archive_reader_open_fd (and archive_read_support_format_raw only).
rc_tar_reader *rc_raw_stream_reader_open_fd(int fd, rc_cancel_token *token);
/// Reads up to capacity bytes from the start of fd's decompressed stream through a raw-format
/// reader (for classifying content that is not a recognized archive). Returns the count or -1.
int rc_raw_stream_read_prefix(int fd, rc_cancel_token *token, void *buffer, size_t capacity);
/// Drains a compressed stream on fd to EOF through a raw-format libarchive reader so
/// filter decoders (bzip2, xz, lzma, lzip, compress, ...) run end-of-stream and block checks.
/// Discards all output, honours token and maximum_output, and returns RC_STREAM_VERIFY_*.
int rc_verify_compressed_stream_fd(int fd, rc_cancel_token *token, uint64_t maximum_output,
                                   uint64_t *output_bytes, char *error, size_t error_size);
int rc_archive_reader_current_is_encrypted(rc_tar_reader *reader);
/// After a failed header or data read of a detected-format reader: one of
/// RC_ARCHIVE_ENCRYPTION_*. NONE means the failure was not about encryption.
int rc_archive_reader_encryption_failure(rc_tar_reader *reader);
/// 1 once an entry name of a ZIP without the UTF-8 flag was not UTF-8 and was
/// decoded as CP852 (then CP437). Such names are returned as UTF-8.
int rc_archive_reader_converted_names(rc_tar_reader *reader);
int rc_archive_reader_next_header(rc_tar_reader *reader, const char **utf8_path, int *type,
                                  int64_t *declared_size, uint64_t maximum_total_bytes);
int64_t rc_archive_reader_read_data(rc_tar_reader *reader, void *buffer, size_t capacity,
                                    uint64_t maximum_total_bytes);
const char *rc_archive_reader_error(rc_tar_reader *reader);
void rc_archive_reader_close(rc_tar_reader *reader);
int rc_zip_reader_next_header(rc_zip_reader *reader, const char **utf8_path, int *type,
                              int64_t *declared_size, uint64_t maximum_total_bytes);
int64_t rc_zip_reader_read_data(rc_zip_reader *reader, void *buffer, size_t capacity,
                                uint64_t maximum_total_bytes);
/// For the current RC_TAR_ENTRY_LINK entry: 1 for a symbolic link, with its target as UTF-8
/// (a ZIP target that is not UTF-8 is decoded as CP852, then CP437, like names); 0 for a hard
/// link or no current entry; -1 for a symbolic link whose target is empty, too long or not
/// decodable. The target stays valid until the next header.
int rc_archive_reader_current_symlink(rc_tar_reader *reader, const char **utf8_target);
void rc_archive_reader_current_metadata(rc_tar_reader *reader, uint32_t *mode,
                                        int64_t *mtime_seconds, int64_t *mtime_nanoseconds);
/// For the current entry of either reader: 1 with its stored modification time, or 0 when the
/// archive stores none for it.
int rc_archive_reader_current_mtime(rc_tar_reader *reader, int64_t *mtime_seconds, int64_t *mtime_nanoseconds);
const char *rc_zip_reader_error(rc_zip_reader *reader);
void rc_zip_reader_close(rc_zip_reader *reader);

enum {
    RC_ARCHIVE_WRITER_FORMAT_ZIP = 0,
    RC_ARCHIVE_WRITER_FORMAT_TAR = 1,
    RC_ARCHIVE_WRITER_FORMAT_TAR_GZ = 2,
    RC_ARCHIVE_WRITER_FORMAT_TAR_XZ = 3,
    RC_ARCHIVE_WRITER_FORMAT_7ZIP = 4
};

enum {
    RC_ARCHIVE_WRITER_LEVEL_STORE = 0,
    RC_ARCHIVE_WRITER_LEVEL_FAST = 1,
    RC_ARCHIVE_WRITER_LEVEL_NORMAL = 2,
    RC_ARCHIVE_WRITER_LEVEL_BEST = 3
};

/// Streaming writer backed by the vendored libarchive build.
/// format is RC_ARCHIVE_WRITER_FORMAT_* (0=ZIP, 1=TAR/PAX, 2=TAR/PAX+gzip,
/// 3=TAR/PAX+xz, 4=7z). level is RC_ARCHIVE_WRITER_LEVEL_* (0=store, 1=fast,
/// 2=normal, 3=best). Invalid (format, level) combinations return NULL.
/// The caller retains ownership of fd.
rc_archive_writer *rc_archive_writer_open_fd_with_level(int fd, int format, int level);
/// Convenience overload using RC_ARCHIVE_WRITER_LEVEL_NORMAL.
rc_archive_writer *rc_archive_writer_open_fd(int fd, int format);
int rc_archive_writer_add_header(rc_archive_writer *writer, const char *utf8_path,
                                 int is_directory, int64_t size, int32_t mode,
                                 int64_t mtime_seconds, int64_t mtime_nanoseconds);
/// A symbolic link with a non-empty UTF-8 target; finish it with rc_archive_writer_finish_entry.
int rc_archive_writer_add_symlink(rc_archive_writer *writer, const char *utf8_path, const char *utf8_target,
                                  int32_t mode, int64_t mtime_seconds, int64_t mtime_nanoseconds);
int64_t rc_archive_writer_write_data(rc_archive_writer *writer, const void *data, size_t size);
int rc_archive_writer_finish_entry(rc_archive_writer *writer);
int rc_archive_writer_finish(rc_archive_writer *writer);
const char *rc_archive_writer_error(rc_archive_writer *writer);
/// Returns errno of a failed write to fd, or zero if no write failed.
int rc_archive_writer_errno(rc_archive_writer *writer);
/// Returns errno of a failed write to the 7z writer's temporary file in $TMPDIR, or zero.
int rc_archive_writer_temporary_errno(rc_archive_writer *writer);
void rc_archive_writer_close(rc_archive_writer *writer);

#endif
