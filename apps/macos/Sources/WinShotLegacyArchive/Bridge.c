#include "WinShotLegacyArchive.h"
#include <stdlib.h>
#include <sys/types.h>

// The macOS SDK exports libarchive without its C headers.
struct archive;
struct archive_entry;
enum { ARCHIVE_OK = 0, ARCHIVE_EOF = 1 };
extern struct archive *archive_read_new(void);
extern int archive_read_support_format_zip(struct archive *);
extern int archive_read_open_filename(struct archive *, const char *, size_t);
extern int archive_read_free(struct archive *);
extern int archive_read_next_header(struct archive *, struct archive_entry **);
extern const char *archive_entry_pathname(struct archive_entry *);
extern int archive_entry_size_is_set(struct archive_entry *);
extern int64_t archive_entry_size(struct archive_entry *);
extern ssize_t archive_read_data(struct archive *, void *, size_t);

struct WinShotZip {
    struct archive *archive;
};

WinShotZip *winshot_zip_open(const char *path) {
    struct archive *a = archive_read_new();
    if (!a) return NULL;
    if (archive_read_support_format_zip(a) != ARCHIVE_OK
        || archive_read_open_filename(a, path, 16384) != ARCHIVE_OK) {
        archive_read_free(a);
        return NULL;
    }
    WinShotZip *zip = malloc(sizeof(*zip));
    if (!zip) {
        archive_read_free(a);
        return NULL;
    }
    *zip = (WinShotZip){a};
    return zip;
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
    int status = archive_read_free(zip->archive);
    free(zip);
    return status == ARCHIVE_OK;
}
