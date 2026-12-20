#include "VectorscanBridge.h"

#include <hs/hs.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>

struct rc_vs_database {
    hs_database_t *value;
};

struct rc_vs_stream {
    hs_stream_t *value;
    hs_scratch_t *scratch;
    uint64_t start;
    uint64_t end;
    int matched;
    int stop_on_first_match;
    int terminated;
};

static void copy_compile_error(char *buffer, size_t size, const char *message) {
    if (buffer == NULL || size == 0) return;
    snprintf(buffer, size, "%s", message != NULL ? message : "Unknown expression error");
}

static int HS_CDECL record_match(unsigned int id, unsigned long long from,
                                 unsigned long long to, unsigned int flags,
                                 void *context) {
    (void)id;
    (void)flags;
    struct rc_vs_stream *stream = (struct rc_vs_stream *)context;
    uint64_t effective_from = (from == HS_OFFSET_PAST_HORIZON) ? 0 : (uint64_t)from;
    if (!stream->matched || effective_from < stream->start || (effective_from == stream->start && to > stream->end)) {
        stream->start = effective_from;
        stream->end = (uint64_t)to;
        stream->matched = 1;
    }
    return stream->stop_on_first_match ? 1 : 0;
}

int rc_vs_database_create(const char *pattern, int case_sensitive,
                          rc_vs_database **database, char *error_buffer,
                          size_t error_buffer_size) {
    if (database == NULL || pattern == NULL) return HS_INVALID;
    *database = NULL;
    unsigned int flags = HS_FLAG_SOM_LEFTMOST;
    if (!case_sensitive) flags |= HS_FLAG_CASELESS;
    hs_compile_error_t *compile_error = NULL;
    hs_database_t *compiled = NULL;
    hs_error_t status = hs_compile(pattern, flags,
                                   HS_MODE_STREAM | HS_MODE_SOM_HORIZON_LARGE,
                                   NULL, &compiled, &compile_error);
    if (status != HS_SUCCESS) {
        copy_compile_error(error_buffer, error_buffer_size,
                           compile_error != NULL ? compile_error->message : NULL);
        if (compile_error != NULL) hs_free_compile_error(compile_error);
        return status;
    }
    if (compile_error != NULL) hs_free_compile_error(compile_error);
    struct rc_vs_database *wrapper = calloc(1, sizeof(*wrapper));
    if (wrapper == NULL) {
        hs_free_database(compiled);
        return HS_NOMEM;
    }
    wrapper->value = compiled;
    *database = wrapper;
    return HS_SUCCESS;
}

void rc_vs_database_destroy(rc_vs_database *database) {
    if (database == NULL) return;
    if (database->value != NULL) hs_free_database(database->value);
    free(database);
}

int rc_vs_stream_create_with_mode(const rc_vs_database *database,
                                  int stop_on_first_match,
                                  rc_vs_stream **stream) {
    if (database == NULL || database->value == NULL || stream == NULL) return HS_INVALID;
    *stream = NULL;
    struct rc_vs_stream *wrapper = calloc(1, sizeof(*wrapper));
    if (wrapper == NULL) return HS_NOMEM;
    wrapper->stop_on_first_match = stop_on_first_match ? 1 : 0;
    hs_error_t status = hs_alloc_scratch(database->value, &wrapper->scratch);
    if (status == HS_SUCCESS) status = hs_open_stream(database->value, 0, &wrapper->value);
    if (status != HS_SUCCESS) {
        if (wrapper->scratch != NULL) hs_free_scratch(wrapper->scratch);
        free(wrapper);
        return status;
    }
    *stream = wrapper;
    return HS_SUCCESS;
}

int rc_vs_stream_create(const rc_vs_database *database, rc_vs_stream **stream) {
    return rc_vs_stream_create_with_mode(database, 0, stream);
}

int rc_vs_stream_scan(rc_vs_stream *stream, const void *bytes, size_t byte_count) {
    if (stream == NULL || stream->value == NULL || (bytes == NULL && byte_count != 0)) return HS_INVALID;
    if (byte_count > UINT_MAX) return HS_INVALID;
    if (byte_count == 0 || stream->terminated) return HS_SUCCESS;
    hs_error_t status = hs_scan_stream(stream->value, (const char *)bytes,
                                       (unsigned int)byte_count, 0,
                                       stream->scratch, record_match, stream);
    if (status == HS_SCAN_TERMINATED) {
        stream->terminated = 1;
        return HS_SUCCESS;
    }
    return status;
}

int rc_vs_stream_finish(rc_vs_stream *stream) {
    if (stream == NULL || stream->value == NULL) return HS_INVALID;
    hs_stream_t *value = stream->value;
    stream->value = NULL;
    if (stream->terminated) {
        return hs_close_stream(value, NULL, NULL, NULL);
    }
    hs_error_t status = hs_close_stream(value, stream->scratch, record_match, stream);
    if (status == HS_SCAN_TERMINATED) {
        stream->terminated = 1;
        return HS_SUCCESS;
    }
    return status;
}

int rc_vs_stream_match(const rc_vs_stream *stream, uint64_t *start, uint64_t *end) {
    if (stream == NULL || start == NULL || end == NULL) return 0;
    if (!stream->matched) return 0;
    *start = stream->start;
    *end = stream->end;
    return 1;
}

int rc_vs_stream_is_terminated(const rc_vs_stream *stream) {
    return stream != NULL && stream->terminated ? 1 : 0;
}

void rc_vs_stream_destroy(rc_vs_stream *stream) {
    if (stream == NULL) return;
    if (stream->value != NULL) hs_close_stream(stream->value, stream->scratch, NULL, NULL);
    if (stream->scratch != NULL) hs_free_scratch(stream->scratch);
    free(stream);
}
