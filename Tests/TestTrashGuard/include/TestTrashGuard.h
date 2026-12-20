#ifndef TEST_TRASH_GUARD_H
#define TEST_TRASH_GUARD_H

#include <stdbool.h>

/// True if -[NSFileManager trashItemAtURL:resultingItemURL:error:] in this test process stops
/// the process instead of using the real Trash.
bool RCTestTrashGuardIsInstalled(void);

#endif
