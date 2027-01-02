// Linux only: the macOS file calls Ledger Atlas uses, on top of their Linux counterparts.
#ifndef LEDGER_LINUX_CDARWIN_H
#define LEDGER_LINUX_CDARWIN_H
#include <stdint.h>

// macOS values: RENAME_SWAP 2, RENAME_EXCL 4. Others are refused with EINVAL.
int linux_renameatx_np(int from_fd, const char *from, int to_fd, const char *to, unsigned int flags);
int linux_volume_space(int fd, uint64_t *available_blocks, uint32_t *block_size);

#endif
