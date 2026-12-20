#ifndef WINSHOT_LEGACY_ARCHIVE_H
#define WINSHOT_LEGACY_ARCHIVE_H

#include <stddef.h>
#include <stdint.h>

typedef struct WinShotZip WinShotZip;
WinShotZip *winshot_zip_open(const char *path);
int winshot_zip_next(WinShotZip *, const char **name, int64_t *size);
int winshot_zip_read(WinShotZip *, void *bytes, size_t size);
int winshot_zip_close(WinShotZip *);

#endif
