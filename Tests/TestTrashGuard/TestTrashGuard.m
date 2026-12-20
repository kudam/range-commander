// Test-only safety net. Tests pass their own Trash through `FileOperationCalls`, so the real one
// must never be called. When the test bundle loads, this replaces
// -[NSFileManager trashItemAtURL:resultingItemURL:error:] for the whole test process: a call
// prints the item's path and stops the process before anything is moved.

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <stdio.h>
#import <stdlib.h>
#import "TestTrashGuard.h"

static BOOL refuseTrashItem(id self, SEL _cmd, NSURL *url, NSURL * __autoreleasing *resultingURL,
                            NSError * __autoreleasing *error) {
    fprintf(stderr, "TestTrashGuard: a test tried to move %s to the real Trash; inject calls.trash instead\n",
            url.fileSystemRepresentation);
    fflush(stderr);
    abort();
}

static Method trashMethod(void) {
    return class_getInstanceMethod([NSFileManager class], @selector(trashItemAtURL:resultingItemURL:error:));
}

__attribute__((constructor)) static void installTestTrashGuard(void) {
    Method method = trashMethod();
    if (method == NULL) {
        fprintf(stderr, "TestTrashGuard: NSFileManager has no Trash method to replace\n");
        abort();
    }
    method_setImplementation(method, (IMP)refuseTrashItem);
}

bool RCTestTrashGuardIsInstalled(void) {
    Method method = trashMethod();
    return method != NULL && method_getImplementation(method) == (IMP)refuseTrashItem;
}
