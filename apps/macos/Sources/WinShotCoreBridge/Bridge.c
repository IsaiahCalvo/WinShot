#include "WinShotCoreBridge.h"
#include <stdlib.h>
#include <sys/types.h>

// macOS exports libarchive in the SDK. The SDK does not ship its C headers.
struct archive;
struct archive_entry;
enum { ARCHIVE_OK = 0, ARCHIVE_EOF = 1, AE_IFREG = 0100000 };
extern struct archive *archive_write_new(void);
extern struct archive *archive_read_new(void);
extern int archive_write_set_format_zip(struct archive *);
extern int archive_read_support_format_zip(struct archive *);
extern int archive_write_open_filename(struct archive *, const char *);
extern int archive_read_open_filename(struct archive *, const char *, size_t);
extern int archive_write_free(struct archive *);
extern int archive_read_free(struct archive *);
extern struct archive_entry *archive_entry_new(void);
extern void archive_entry_set_pathname(struct archive_entry *, const char *);
extern void archive_entry_set_filetype(struct archive_entry *, unsigned int);
extern void archive_entry_set_perm(struct archive_entry *, mode_t);
extern void archive_entry_set_size(struct archive_entry *, int64_t);
extern int archive_write_header(struct archive *, struct archive_entry *);
extern ssize_t archive_write_data(struct archive *, const void *, size_t);
extern int archive_write_finish_entry(struct archive *);
extern void archive_entry_free(struct archive_entry *);
extern int archive_read_next_header(struct archive *, struct archive_entry **);
extern const char *archive_entry_pathname(struct archive_entry *);
extern int archive_entry_size_is_set(struct archive_entry *);
extern int64_t archive_entry_size(struct archive_entry *);
extern ssize_t archive_read_data(struct archive *, void *, size_t);

#ifdef WINSHOT_LINK_RUST
#include <winshot_core.h>

static int32_t (*const overlap_rgba8)(const uint8_t *, const uint8_t *, uint32_t, uint32_t, uint32_t)
    = winshot_ffi_overlap;
#endif

int32_t winshot_bridge_overlap(const uint8_t *previous, const uint8_t *next,
                               uint32_t width, uint32_t height, uint32_t axis) {
#ifdef WINSHOT_LINK_RUST
    return overlap_rgba8(previous, next, width, height, axis);
#else
    return -1;
#endif
}

struct WinShotZip {
    struct archive *archive;
    int writing;
};

WinShotZip *winshot_zip_open(const char *path, int writing) {
    struct archive *a = writing ? archive_write_new() : archive_read_new();
    if (!a) return NULL;
    int status = writing ? archive_write_set_format_zip(a) : archive_read_support_format_zip(a);
    if (status == ARCHIVE_OK) {
        status = writing ? archive_write_open_filename(a, path) : archive_read_open_filename(a, path, 16384);
    }
    WinShotZip *zip = status == ARCHIVE_OK ? malloc(sizeof(*zip)) : NULL;
    if (!zip) {
        if (writing) archive_write_free(a);
        else archive_read_free(a);
        return NULL;
    }
    *zip = (WinShotZip){a, writing};
    return zip;
}

int winshot_zip_add(WinShotZip *zip, const char *name, const void *bytes, size_t size) {
    struct archive_entry *entry = archive_entry_new();
    if (!entry) return 0;
    archive_entry_set_pathname(entry, name);
    archive_entry_set_filetype(entry, AE_IFREG);
    archive_entry_set_perm(entry, 0600);
    archive_entry_set_size(entry, (int64_t)size);
    int ok = archive_write_header(zip->archive, entry) == ARCHIVE_OK
        && archive_write_data(zip->archive, bytes, size) == (ssize_t)size
        && archive_write_finish_entry(zip->archive) == ARCHIVE_OK;
    archive_entry_free(entry);
    return ok;
}

int winshot_zip_next(WinShotZip *zip, const char **name, int64_t *size) {
    struct archive_entry *entry = NULL;
    int status = archive_read_next_header(zip->archive, &entry);
    if (status == ARCHIVE_EOF) return 0;
    if (status != ARCHIVE_OK) return -1;
    *name = archive_entry_pathname(entry);
    *size = archive_entry_size_is_set(entry) ? archive_entry_size(entry) : -1;
    return *name ? 1 : -1;
}

int winshot_zip_read(WinShotZip *zip, void *bytes, size_t size) {
    size_t offset = 0;
    while (offset < size) {
        ssize_t count = archive_read_data(zip->archive, (char *)bytes + offset, size - offset);
        if (count <= 0) return 0;
        offset += (size_t)count;
    }
    uint8_t extra;
    return archive_read_data(zip->archive, &extra, 1) == 0;
}

int winshot_zip_close(WinShotZip *zip) {
    int status = zip->writing ? archive_write_free(zip->archive) : archive_read_free(zip->archive);
    free(zip);
    return status == ARCHIVE_OK;
}
