#if defined(__linux__)
#define _GNU_SOURCE
#include "safe_tree_removal.h"
#include <fcntl.h>
#include <stdio.h>

int rp_directory_search_flags(void) {
    return O_PATH | O_DIRECTORY;
}

int rp_rename_noreplace_at(int from_fd, const char *from, int to_fd, const char *to) {
    return renameat2(from_fd, from, to_fd, to, RENAME_NOREPLACE);
}
#endif
