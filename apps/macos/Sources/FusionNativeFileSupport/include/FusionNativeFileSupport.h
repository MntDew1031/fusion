#ifndef FUSION_NATIVE_FILE_SUPPORT_H
#define FUSION_NATIVE_FILE_SUPPORT_H

// Narrow bridge: Darwin's Swift import also names the flock record type.
// Returns the native result and preserves errno for the synchronous caller.
int fusion_git_journal_try_lock(int descriptor);

#endif
