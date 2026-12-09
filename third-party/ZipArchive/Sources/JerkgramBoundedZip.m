/* Foundation-independent C core; .m is included by ZipArchive's existing BUILD.
 * Existing general-purpose SSZipArchive APIs keep their historical behavior. */
#include <ZipArchive/JerkgramBoundedZip.h>
#include "minizip/mz_compat.h"
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define JG_PATH_LIMIT 1024
#define JG_ENTRY_LIMIT 65536
typedef struct {
    char *name;
    uint64_t size;
    int directory;
} JGZipEntry;

static int jg_utf8(const unsigned char *s, size_t length) {
    size_t i = 0;
    while (i < length) {
        uint32_t c = s[i++];
        if (c < 0x80) continue;
        int n;
        uint32_t minimum;
        if (c >= 0xc2 && c <= 0xdf) { n = 1; c &= 0x1f; minimum = 0x80; }
        else if (c >= 0xe0 && c <= 0xef) { n = 2; c &= 0x0f; minimum = 0x800; }
        else if (c >= 0xf0 && c <= 0xf4) { n = 3; c &= 7; minimum = 0x10000; }
        else return 0;
        if (length - i < (size_t)n) return 0;
        while (n--) {
            uint32_t next = s[i++];
            if ((next & 0xc0) != 0x80) return 0;
            c = (c << 6) | (next & 0x3f);
        }
        if (c < minimum || c > 0x10ffff || (c >= 0xd800 && c <= 0xdfff)) return 0;
    }
    return 1;
}

static int jg_name(char *name, size_t length, int directory) {
    if (!length || length > JG_PATH_LIMIT || memchr(name, 0, length) ||
        !jg_utf8((const unsigned char *)name, length)) return 0;
    if (directory) name[--length] = 0;
    if (!length || name[0] == '/' || name[length - 1] == '/') return 0;
    size_t component = 0;
    for (size_t i = 0; i <= length; i++) {
        unsigned char c = (unsigned char)name[i];
        if (c == '\\' || c == ':' || (c && c < 0x20)) return 0;
        if (c == '/' || !c) {
            size_t n = i - component;
            if (!n || (n == 1 && name[component] == '.') ||
                (n == 2 && name[component] == '.' && name[component + 1] == '.')) return 0;
            component = i + 1;
        }
    }
    return 1;
}

static int jg_compare(const void *left, const void *right) {
    const JGZipEntry *a = *(const JGZipEntry *const *)left;
    const JGZipEntry *b = *(const JGZipEntry *const *)right;
    return strcmp(a->name, b->name);
}

static const JGZipEntry *jg_find(JGZipEntry **sorted, uint32_t count, const char *name) {
    uint32_t low = 0, high = count;
    while (low < high) {
        uint32_t middle = low + (high - low) / 2;
        int order = strcmp(sorted[middle]->name, name);
        if (order < 0) low = middle + 1;
        else if (order > 0) high = middle;
        else return sorted[middle];
    }
    return NULL;
}

/* All path components are resolved relative to held directory descriptors.
 * O_NOFOLLOW protects even a staging directory changed by another process. */
static int jg_parent(int root, const char *name, char *leaf) {
    char path[JG_PATH_LIMIT + 1];
    strcpy(path, name);
    int current = dup(root);
    if (current < 0) return -1;
    char *part = path;
    char *slash;
    while ((slash = strchr(part, '/')) != NULL) {
        *slash = 0;
        if (mkdirat(current, part, 0700) != 0 && errno != EEXIST) { close(current); return -1; }
        int next = openat(current, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        close(current);
        if (next < 0) return -1;
        current = next;
        part = slash + 1;
    }
    strcpy(leaf, part);
    return current;
}

int JerkgramExtractBoundedZip(const char *archivePath, const char *newDestinationPath,
                             uint64_t maximumBytes, uint32_t maximumEntries) {
    if (!archivePath || !newDestinationPath || !maximumEntries || maximumEntries > JG_ENTRY_LIMIT) return 1;
    int result = 1, root = -1;
    uint64_t total = 0;
    uint32_t count = 0;
    JGZipEntry *entries = NULL;
    JGZipEntry **sorted = NULL;
    unzFile zip = unzOpen64(archivePath);
    if (!zip) return 1;
    unz_global_info64 global;
    if (unzGetGlobalInfo64(zip, &global) != UNZ_OK || !global.number_entry ||
        global.number_entry > maximumEntries) goto done;
    count = (uint32_t)global.number_entry;
    entries = calloc(count, sizeof(*entries));
    sorted = calloc(count, sizeof(*sorted));
    if (!entries || !sorted || unzGoToFirstFile(zip) != UNZ_OK) goto done;
    for (uint32_t i = 0; i < count; i++) {
        unz_file_info64 info;
        if (unzGetCurrentFileInfo64(zip, &info, NULL, 0, NULL, 0, NULL, 0) != UNZ_OK ||
            !info.size_filename || info.size_filename > JG_PATH_LIMIT || (info.flag & 1) ||
            (info.compression_method != 0 && info.compression_method != 8)) goto done;
        entries[i].name = calloc((size_t)info.size_filename + 1, 1);
        if (!entries[i].name || unzGetCurrentFileInfo64(zip, &info, entries[i].name,
            (uint32_t)info.size_filename + 1, NULL, 0, NULL, 0) != UNZ_OK) goto done;
        int directory = entries[i].name[info.size_filename - 1] == '/';
        unsigned mode = (info.external_fa >> 16) & S_IFMT;
        if ((directory && mode && mode != S_IFDIR) || (!directory && mode && mode != S_IFREG) ||
            (directory && info.uncompressed_size != 0) ||
            !jg_name(entries[i].name, (size_t)info.size_filename, directory)) goto done;
        entries[i].directory = directory;
        entries[i].size = info.uncompressed_size;
        if (info.uncompressed_size > maximumBytes - total) goto done;
        total += info.uncompressed_size;
        sorted[i] = &entries[i];
        int next = unzGoToNextFile(zip);
        if ((i + 1 < count && next != UNZ_OK) || (i + 1 == count && next != UNZ_END_OF_LIST_OF_FILE)) goto done;
    }
    qsort(sorted, count, sizeof(*sorted), jg_compare);
    for (uint32_t i = 1; i < count; i++) {
        const JGZipEntry *a = sorted[i - 1], *b = sorted[i];
        size_t length = strlen(a->name);
        if (!strcmp(a->name, b->name) || (!a->directory && !strncmp(a->name, b->name, length) && b->name[length] == '/')) goto done;
    }
    for (uint32_t i = 0; i < count; i++) {
        char name[JG_PATH_LIMIT + 1];
        strcpy(name, entries[i].name);
        for (char *part = name; *part; part++) if (*part == '/') {
            *part = 0;
            const JGZipEntry *ancestor = jg_find(sorted, count, name);
            *part = '/';
            if (ancestor && !ancestor->directory) goto done;
        }
    }
    /* No files/directories are created until all entries pass preflight. */
    if (mkdir(newDestinationPath, 0700) != 0) goto done;
    root = open(newDestinationPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (root < 0 || unzGoToFirstFile(zip) != UNZ_OK) goto done;
    total = 0;
    for (uint32_t i = 0; i < count; i++) {
        char leaf[JG_PATH_LIMIT + 1];
        int parent = jg_parent(root, entries[i].name, leaf);
        if (parent < 0) goto done;
        if (entries[i].directory) {
            if (mkdirat(parent, leaf, 0700) != 0 && errno != EEXIST) { close(parent); goto done; }
            int directory = openat(parent, leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            close(parent);
            if (directory < 0) goto done;
            close(directory);
        } else {
            int output = openat(parent, leaf, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
            close(parent);
            if (output < 0) goto done;
            if (unzOpenCurrentFile(zip) != UNZ_OK) { close(output); goto done; }
            uint64_t size = 0;
            unsigned char buffer[32768];
            int read, failure = 0;
            while ((read = unzReadCurrentFile(zip, buffer, sizeof(buffer))) > 0) {
                if ((uint64_t)read > maximumBytes - total || (uint64_t)read > entries[i].size - size) { failure = 1; break; }
                total += (uint64_t)read;
                size += (uint64_t)read;
                int offset = 0;
                while (offset < read) {
                    ssize_t written = write(output, buffer + offset, (size_t)(read - offset));
                    if (written < 0 && errno == EINTR) continue;
                    if (written <= 0) { failure = 1; break; }
                    offset += (int)written;
                }
                if (failure) break;
            }
            if (read < 0 || size != entries[i].size) failure = 1;
            if (unzCloseCurrentFile(zip) != UNZ_OK) failure = 1;
            if (!failure && fsync(output) != 0) failure = 1;
            if (close(output) != 0) failure = 1;
            if (failure) goto done;
        }
        int next = unzGoToNextFile(zip);
        if ((i + 1 < count && next != UNZ_OK) || (i + 1 == count && next != UNZ_END_OF_LIST_OF_FILE)) goto done;
    }
    result = 0;
done:
    if (root >= 0) close(root);
    if (unzClose(zip) != UNZ_OK) result = 1;
    if (entries) for (uint32_t i = 0; i < count; i++) free(entries[i].name);
    free(entries);
    free(sorted);
    return result;
}
