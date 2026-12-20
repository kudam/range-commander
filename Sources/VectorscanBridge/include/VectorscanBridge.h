#ifndef RANGE_COMMANDER_VECTORSCAN_BRIDGE_H
#define RANGE_COMMANDER_VECTORSCAN_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

typedef struct rc_vs_database rc_vs_database;
typedef struct rc_vs_stream rc_vs_stream;

/// Compiles a byte-oriented streaming expression. Returns zero on success.
/// Compile diagnostics are copied into error_buffer when supplied.
int rc_vs_database_create(const char *pattern, int case_sensitive,
                          rc_vs_database **database, char *error_buffer,
                          size_t error_buffer_size);
void rc_vs_database_destroy(rc_vs_database *database);

/// Each stream owns an independent Hyperscan scratch region and must be used
/// by one scan at a time. Offsets are absolute byte offsets in the stream.
int rc_vs_stream_create(const rc_vs_database *database, rc_vs_stream **stream);
/// Creates a stream that halts scanning inside Vectorscan immediately after the
/// first match when stop_on_first_match is non-zero.
int rc_vs_stream_create_with_mode(const rc_vs_database *database,
                                  int stop_on_first_match,
                                  rc_vs_stream **stream);
int rc_vs_stream_scan(rc_vs_stream *stream, const void *bytes, size_t byte_count);
int rc_vs_stream_finish(rc_vs_stream *stream);
int rc_vs_stream_match(const rc_vs_stream *stream, uint64_t *start, uint64_t *end);
int rc_vs_stream_is_terminated(const rc_vs_stream *stream);
void rc_vs_stream_destroy(rc_vs_stream *stream);

#endif
