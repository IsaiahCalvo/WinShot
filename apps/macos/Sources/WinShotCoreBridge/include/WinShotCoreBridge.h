#ifndef WINSHOT_CORE_BRIDGE_H
#define WINSHOT_CORE_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

// Bridge adapter. The optional Rust ABI comes from winshot_core.h at build time.
// RGBA8 input uses width * 4 bytes per row.
// Returns positive overlap, zero for no confident match, or -1 if unavailable.
int32_t winshot_bridge_overlap(const uint8_t *previous, const uint8_t *next,
                               uint32_t width, uint32_t height, uint32_t axis);

typedef struct WinShotZip WinShotZip;
WinShotZip *winshot_zip_open(const char *path, int writing);
int winshot_zip_add(WinShotZip *, const char *name, const void *bytes, size_t size);
int winshot_zip_next(WinShotZip *, const char **name, int64_t *size);
int winshot_zip_read(WinShotZip *, void *bytes, size_t size);
int winshot_zip_close(WinShotZip *);

#endif
