#ifndef CSQLITE_H
#define CSQLITE_H

#include <stddef.h>
#include <stdint.h>
#include <sqlite3.h>

int csqlite_inflate_raw(
    const uint8_t *source,
    size_t source_length,
    uint8_t *destination,
    size_t destination_length
);
uint32_t csqlite_crc32(const uint8_t *source, size_t source_length);

/// 1 when the volume holding `descriptor` is APFS on macOS, whose change times are kept to the
/// nanosecond, so that any write to a file moves its change time. 0 otherwise, including on
/// Linux, whose change times come from a coarse clock tick.
int csqlite_has_fine_timestamps(int descriptor);

/// Turns on SQLite's defensive mode and stops trusting functions named in the file's schema, for
/// a connection to a file that came from elsewhere. A damaged or hostile file then can't change
/// its own schema or shadow tables through ordinary SQL. Returns an SQLite result code. Swift
/// can't call sqlite3_db_config itself, because it is variadic.
int csqlite_set_defensive(sqlite3 *database);

int csqlite_open_pinned_rw(
    const char *canonical_path,
    int authenticated_fd,
    int parent_directory_fd,
    int authenticated_journal_fd,
    const char *leaf_name,
    sqlite3 **database_out,
    void **registration_out
);
int csqlite_close_pinned(sqlite3 *database, void *registration);
/// Test diagnostics only: describes the main database file descriptor SQLite holds for this
/// connection (number, open flags or errno, inode) and every other open descriptor on the same
/// inode (scanning at most 65,536 descriptors). Writes at most `size` bytes, NUL-terminated.
void csqlite_debug_describe_main_descriptor(sqlite3 *database, char *output, size_t size);

#endif
