#define _GNU_SOURCE 1
#include "CDarwin.h"
#include <sqlite3.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/vfs.h>

int linux_renameatx_np(int from_fd, const char *from, int to_fd, const char *to, unsigned int flags) {
    unsigned int linux_flags;
    switch (flags) {
    case 0: linux_flags = 0; break;
    case 2: linux_flags = RENAME_EXCHANGE; break;
    case 4: linux_flags = RENAME_NOREPLACE; break;
    default: errno = EINVAL; return -1;
    }
    return renameat2(from_fd, from, to_fd, to, linux_flags);
}

int linux_volume_space(int fd, uint64_t *available_blocks, uint32_t *block_size) {
    struct statfs value;
    if (fstatfs(fd, &value) != 0) return -1;
    *available_blocks = value.f_bavail;
    *block_size = (uint32_t)value.f_bsize;
    return 0;
}

// The app ties a ledger's journal to the ledger file by creation time too. Linux keeps that
// time but leaves it out of stat, so these take the place of the C library's calls and put it
// where the last access time goes, which nothing here reads (st_birthtimespec is st_atim).
int fstatat(int fd, const char *restrict path, struct stat *restrict value, int flags) {
    static int (*real)(int, const char *, struct stat *, int);
    if (real == NULL) *(void **)&real = dlsym(RTLD_NEXT, "fstatat");
    int result = real(fd, path, value, flags);
    if (result != 0) return result;
    struct statx extra = {0};
    int saved = errno;
    statx(fd, path, flags, STATX_BTIME, &extra);
    errno = saved;
    value->st_atim.tv_sec = extra.stx_btime.tv_sec;
    value->st_atim.tv_nsec = extra.stx_btime.tv_nsec;
    return 0;
}

int fstat(int fd, struct stat *value) { return fstatat(fd, "", value, AT_EMPTY_PATH); }

int lstat(const char *restrict path, struct stat *restrict value) {
    return fstatat(AT_FDCWD, path, value, AT_SYMLINK_NOFOLLOW);
}

int stat(const char *restrict path, struct stat *restrict value) {
    return fstatat(AT_FDCWD, path, value, 0);
}

// LedgerKeychain asks whether it runs in a test. On Linux that question ends in
// Bundle.allBundles, which crashes (a CoreFoundation fault). `swift test` runs a program named
// *.xctest, so answer the question the way Xcode does, before any Swift code runs.
__attribute__((constructor)) static void mark_test_run(void) {
    const char *name = program_invocation_short_name;
    size_t length = strlen(name);
    if (length > 7 && strcmp(name + length - 7, ".xctest") == 0) {
        setenv("XCTestConfigurationFilePath", "swift-test-on-linux", 0);
    }
}

// The app opens a database again through /dev/fd/N, so that SQLite stays on the file it has
// checked. On a Mac that name is a device; here it is a link, and SQLite never follows links.
// Following just this one still ends at the file that is already open.
static sqlite3_syscall_ptr sqlite_open;

static int open_descriptor(const char *path, int flags, int mode) {
    if (strncmp(path, "/dev/fd/", 8) == 0) flags &= ~O_NOFOLLOW;
    return ((int (*)(const char *, int, int))sqlite_open)(path, flags, mode);
}

__attribute__((constructor)) static void let_sqlite_open_descriptors(void) {
    sqlite3_vfs *vfs = sqlite3_vfs_find("unix");
    if (vfs == NULL) return;
    sqlite_open = vfs->xGetSystemCall(vfs, "open");
    vfs->xSetSystemCall(vfs, "open", (sqlite3_syscall_ptr)open_descriptor);
}
