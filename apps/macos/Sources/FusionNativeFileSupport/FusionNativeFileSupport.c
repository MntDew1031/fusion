#include "FusionNativeFileSupport.h"
#include <sys/file.h>

int fusion_git_journal_try_lock(int descriptor) {
    return flock(descriptor, LOCK_EX | LOCK_NB);
}
