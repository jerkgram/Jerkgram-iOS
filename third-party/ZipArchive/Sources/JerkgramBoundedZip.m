/* Ordinary ZIP staging, adapted from the Build203 bounded reader.
 * Existing general-purpose SSZipArchive APIs keep their historical behavior. */
#include <ZipArchive/JerkgramBoundedZip.h>
#include "minizip/mz_compat.h"
#include "minizip/mz_strm_os.h"
#include "minizip/mz_strm.h"
#include "minizip/mz_zip.h"
#include "minizip/mz_zip_rw.h"
#include <errno.h>
#include <dirent.h>
#include <stdio.h>
#include <zlib.h>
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
    uint32_t crc;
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
            if (!n || n > 255 || (n == 1 && name[component] == '.') ||
                (n == 2 && name[component] == '.' && name[component + 1] == '.')) return 0;
            component = i + 1;
        }
    }
    return 1;
}

// Order end-of-name, then '/', then all other bytes. Every subtree
// immediately follows its parent, even for "a", "a-", "a/b". One adjacent
// comparison per entry then suffices for both duplicate and ancestor checks.
static int jg_compare(const void *left, const void *right) {
    const unsigned char *a = (const unsigned char *)(*(const JGZipEntry *const *)left)->name;
    const unsigned char *b = (const unsigned char *)(*(const JGZipEntry *const *)right)->name;
    while (*a && *a == *b) { ++a; ++b; }
    if (!*a || !*b) return *a - *b;
    if (*a == '/') return -1;
    if (*b == '/') return 1;
    return *a - *b;
}

// unzOpen64 drops its OS stream without closing the FILE on a malformed
// central directory. Keep ownership until unzOpen_MZ succeeds. From that
// point unzClose owns both the archive and stream on every exit path.
static unzFile jg_open(const char *path) {
    void *stream = NULL;
    if (!mz_stream_os_create(&stream)) return NULL;
    if (mz_stream_os_open(stream, path, MZ_OPEN_MODE_READ) == MZ_OK) {
        unzFile zip = unzOpen_MZ(stream);
        if (zip) return zip;
        mz_stream_os_close(stream);
    }
    mz_stream_os_delete(&stream);
    return NULL;
}

// Implicit parents count toward the same physical tree budget. Once it
// is full, an explicit entry can still name an existing directory.
static int jg_directory(int parent, const char *leaf, uint32_t *nodes) {
    if (nodes && *nodes < JG_ENTRY_LIMIT) {
        if (mkdirat(parent, leaf, 0700) == 0) {
            ++*nodes;
        } else if (errno != EEXIST) {
            return -1;
        }
    }
    return openat(parent, leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
}

/* All path components are resolved relative to held directory descriptors.
 * O_NOFOLLOW protects even a staging directory changed by another process. */
static int jg_parent(int root, const char *name, char *leaf, uint32_t *nodes) {
    char path[JG_PATH_LIMIT + 1];
    strcpy(path, name);
    int current = dup(root);
    if (current < 0) return -1;
    char *part = path;
    char *slash;
    while ((slash = strchr(part, '/')) != NULL) {
        *slash = 0;
        int next = jg_directory(current, part, nodes);
        close(current);
        if (next < 0) return -1;
        current = next;
        part = slash + 1;
    }
    strcpy(leaf, part);
    return current;
}

static JGZipStageResult jg_stream(unzFile zip, int output, int compare, const JGZipEntry *entry,
                                  JGZipCancellation cancelled, JGZipConsume consume, void *context) {
    if (consume && consume(context, entry->name, NULL, 0)) return JGZipFailed;
    if (unzOpenCurrentFile(zip) != UNZ_OK) return JGZipFailed;
    JGZipStageResult result = JGZipFailed;
    unsigned char buffer[32768], expected[32768];
    uint64_t remaining = entry->size;
    uLong crc = crc32(0, Z_NULL, 0);
    for (;;) {
        if (cancelled && cancelled(context)) {
            result = JGZipCancelled;
            break;
        }
        int count = unzReadCurrentFile(zip, buffer, sizeof(buffer));
        if (count < 0 || (uint64_t)count > remaining) break;
        if (count == 0) {
            if (remaining == 0 && crc == entry->crc && (output < 0 || (compare ? read(output, expected, 1) == 0 : fsync(output) == 0))) result = JGZipStaged;
            break;
        }
        crc = crc32(crc, buffer, (uInt)count);
        remaining -= (uint64_t)count;
        if (consume && consume(context, NULL, buffer, (uint32_t)count)) break;
        if (output < 0) continue;
        for (int offset = 0; offset < count;) {
            ssize_t n = compare ? read(output, expected, (size_t)(count - offset))
                                : write(output, buffer + offset, (size_t)(count - offset));
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0 || (compare && memcmp(buffer + offset, expected, (size_t)n))) goto done;
            offset += (int)n;
        }
    }
done:
    if (unzCloseCurrentFile(zip) != UNZ_OK && result == JGZipStaged) result = JGZipFailed;
    if (result == JGZipStaged && consume && consume(context, NULL, NULL, 0)) result = JGZipFailed;
    return result;
}

// Preflight has rejected duplicates and file ancestors. In the export
// alphabet there are no case or Unicode aliases. In subtree order a parent
// already counted must also be a prefix of the immediately previous name.
// Keep the filesystem check for the entire archive if any name is ambiguous.
static int jg_inventory_nodes(JGZipEntry *const *sorted, uint32_t count, JGZipCancellation cancelled, void *context) {
    uint32_t nodes = count;
    for (uint32_t i = 0; i < count; ++i) {
        if (cancelled && cancelled(context)) return -2;
        const char *name = sorted[i]->name;
        const char *previous = i ? sorted[i - 1]->name : NULL;
        for (size_t j = 0; name[j]; ++j) {
            unsigned char c = (unsigned char)name[j];
            if (c == '/') {
                if (!previous || (previous[j] != '/' && previous[j] != 0)) {
                    if (++nodes > JG_ENTRY_LIMIT) return -1;
                }
            } else if (!(c >= 'a' && c <= 'z') && !(c >= '0' && c <= '9') &&
                       c != '.' && c != '_' && c != '-') {
                return 0;
            }
            if (previous && previous[j] != name[j]) previous = NULL;
        }
    }
    return 1;
}

// Use the reader's subtree ordering for exact lookup, including names such as
// "a-", "a/x" whose order differs from strcmp. Share one path buffer per walk.
static int jg_match(int fd, char *path, size_t length, JGZipEntry **sorted, uint32_t count,
                    uint32_t *seen, JGZipCancellation cancelled, void *context) {
    DIR *dir = fdopendir(fd);
    if (!dir) { close(fd); return 0; }
    int ok = 1, empty = 1;
    while (ok) {
        if (cancelled && cancelled(context)) { ok = 0; break; }
        errno = 0;
        struct dirent *entry = readdir(dir);
        if (!entry) { ok = !errno; break; }
        const char *part = entry->d_name;
        if (!strcmp(part, ".") || !strcmp(part, "..")) continue;
        empty = 0;
        int n = snprintf(path + length, JG_PATH_LIMIT + 1 - length, "%s%s", length ? "/" : "", part);
        struct stat st;
        if (n <= 0 || (size_t)n > JG_PATH_LIMIT - length || fstatat(fd, part, &st, AT_SYMLINK_NOFOLLOW)) {
            ok = 0; break;
        }
        if (S_ISDIR(st.st_mode)) {
            int sub = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
            ok = sub >= 0 && jg_match(sub, path, length + (size_t)n, sorted, count, seen, cancelled, context);
        } else {
            JGZipEntry key = {.name = path}, *probe = &key;
            JGZipEntry **match = bsearch(&probe, sorted, count, sizeof(*sorted), jg_compare);
            ok = S_ISREG(st.st_mode) && match && !(*match)->directory &&
                 (*match)->size == (uint64_t)st.st_size && ++*seen <= count;
        }
    }
    if (ok && empty) {
        path[length] = 0;
        JGZipEntry key = {.name = path}, *probe = &key;
        JGZipEntry **match = bsearch(&probe, sorted, count, sizeof(*sorted), jg_compare);
        ok = match && (*match)->directory && ++*seen <= count;
    }
    return closedir(dir) == 0 && ok;
}

typedef enum { JGInspect, JGPersist, JGCompare } JGZipMode;

static JGZipStageResult jg_process(JGZipMode mode, const char *archivePath, int scratch,
                                    uint64_t maximumBytes, uint32_t maximumEntries,
                                    JGZipCancellation cancelled, JGZipConsume consume, void *context) {
    if (!archivePath || scratch < 0 || !maximumEntries || maximumEntries > JG_ENTRY_LIMIT) return JGZipFailed;
    if (cancelled && cancelled(context)) return JGZipCancelled;
    struct stat input;
    // Build203 caps the selected file at the expanded budget plus 16 MiB
    // of archive overhead and a further 32 MiB at the picker boundary.
    const uint64_t overhead = 48u * 1024u * 1024u;
    if (lstat(archivePath, &input) != 0 || !S_ISREG(input.st_mode) || input.st_size <= 0 ||
        ((uint64_t)input.st_size > maximumBytes && (uint64_t)input.st_size - maximumBytes > overhead))
        return JGZipFailed;
    JGZipStageResult result = JGZipFailed;
    int root = -1;
    uint64_t total = 0;
    uint32_t count = 0, nodes = 0;
    JGZipEntry *entries = NULL;
    JGZipEntry **sorted = NULL;
    unzFile zip = jg_open(archivePath);
    if (!zip) return JGZipFailed;
    unz_global_info64 global;
    if (unzGetGlobalInfo64(zip, &global) != UNZ_OK || !global.number_entry ||
        global.number_entry > maximumEntries) goto done;
    count = (uint32_t)global.number_entry;
    entries = calloc(count, sizeof(*entries));
    sorted = calloc(count, sizeof(*sorted));
    if (!entries || !sorted || unzGoToFirstFile(zip) != UNZ_OK) goto done;
    for (uint32_t i = 0; i < count; i++) {
        if (cancelled && cancelled(context)) { result = JGZipCancelled; goto done; }
        unz_file_info64 info;
        if (unzGetCurrentFileInfo64(zip, &info, NULL, 0, NULL, 0, NULL, 0) != UNZ_OK ||
            !info.size_filename || info.size_filename > JG_PATH_LIMIT || (info.flag & 1) ||
            (info.compression_method != 0 && info.compression_method != 8)) goto done;
        entries[i].name = calloc((size_t)info.size_filename + 1, 1);
        if (!entries[i].name || unzGetCurrentFileInfo64(zip, &info, entries[i].name,
            (uint32_t)info.size_filename + 1, NULL, 0, NULL, 0) != UNZ_OK) goto done;
        int directory = entries[i].name[info.size_filename - 1] == '/';
        unsigned fileType = (info.external_fa >> 16) & S_IFMT;
        if ((directory && fileType && fileType != S_IFDIR) || (!directory && fileType && fileType != S_IFREG) ||
            (directory && (info.uncompressed_size != 0 || (mode == JGCompare && info.crc))) ||
            !jg_name(entries[i].name, (size_t)info.size_filename, directory)) goto done;
        entries[i].directory = directory;
        entries[i].size = info.uncompressed_size;
        entries[i].crc = info.crc;
        if (info.uncompressed_size > maximumBytes - total) goto done;
        total += info.uncompressed_size;
        sorted[i] = &entries[i];
        int next = unzGoToNextFile(zip);
        if ((i + 1 < count && next != UNZ_OK) || (i + 1 == count && next != UNZ_END_OF_LIST_OF_FILE)) goto done;
    }
    qsort(sorted, count, sizeof(*sorted), jg_compare);
    for (uint32_t i = 1; i < count; i++) {
        if (cancelled && cancelled(context)) { result = JGZipCancelled; goto done; }
        const JGZipEntry *a = sorted[i - 1], *b = sorted[i];
        size_t length = strlen(a->name);
        if (!strncmp(a->name, b->name, length) &&
            (!b->name[length] || (!a->directory && b->name[length] == '/'))) goto done;
    }
    /* No files/directories are created until all entries pass preflight. */
    if (cancelled && cancelled(context)) { result = JGZipCancelled; goto done; }
    int streamOnly = mode != JGInspect ? 0 : jg_inventory_nodes(sorted, count, cancelled, context);
    if (streamOnly == -2) { result = JGZipCancelled; goto done; }
    if (mode == JGCompare) {
        char path[JG_PATH_LIMIT + 1] = {0};
        uint32_t seen = 0;
        root = dup(scratch);
        if (root < 0 || !jg_match(dup(root), path, 0, sorted, count, &seen, cancelled, context) || seen != count) goto done;
    } else {
        if (streamOnly < 0 || mkdirat(scratch, "contents", 0700) != 0) goto done;
        root = openat(scratch, "contents", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    }
    if (root < 0 || unzGoToFirstFile(zip) != UNZ_OK) goto done;
    /* Each stream is bounded by its own size. Their verified sum is <= maximumBytes. */
    for (uint32_t i = 0; i < count; i++) {
        if (cancelled && cancelled(context)) { result = JGZipCancelled; goto done; }
        int output = -1;
        if (!streamOnly) {
            char leaf[JG_PATH_LIMIT + 1];
            int parent = jg_parent(root, entries[i].name, leaf, mode == JGCompare ? NULL : &nodes);
            if (parent < 0) goto done;
            if (entries[i].directory) {
                int directory = jg_directory(parent, leaf, mode == JGCompare ? NULL : &nodes);
                close(parent);
                if (directory < 0) goto done;
                close(directory);
            } else if (mode == JGCompare) {
                output = openat(parent, leaf, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC);
                close(parent);
                struct stat st;
                if (output < 0) goto done;
                if (fstat(output, &st) || !S_ISREG(st.st_mode) || (uint64_t)st.st_size != entries[i].size) {
                    close(output);
                    goto done;
                }
            } else {
                if (nodes >= JG_ENTRY_LIMIT) { close(parent); goto done; }
                ++nodes;
                output = openat(parent, leaf, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
                close(parent);
                if (output < 0) goto done;
            }
        }
        if (!entries[i].directory) {
            JGZipStageResult streamed = jg_stream(zip, mode == JGInspect ? -1 : output, mode == JGCompare, &entries[i], cancelled, consume, context);
            if (output >= 0 && close(output) != 0) goto done;
            if (streamed != JGZipStaged) { result = streamed; goto done; }
        }
        int next = unzGoToNextFile(zip);
        if ((i + 1 < count && next != UNZ_OK) || (i + 1 == count && next != UNZ_END_OF_LIST_OF_FILE)) goto done;
    }
    result = cancelled && cancelled(context) ? JGZipCancelled : JGZipStaged;
done:
    if (root >= 0 && close(root) != 0) result = JGZipFailed;
    if (unzClose(zip) != UNZ_OK) result = JGZipFailed;
    if (result == JGZipStaged) {
        struct stat finalInput;
        if (lstat(archivePath, &finalInput) != 0 || input.st_dev != finalInput.st_dev ||
            input.st_ino != finalInput.st_ino || input.st_size != finalInput.st_size ||
#ifdef __APPLE__
            input.st_ctimespec.tv_sec != finalInput.st_ctimespec.tv_sec ||
            input.st_ctimespec.tv_nsec != finalInput.st_ctimespec.tv_nsec
#else
            input.st_ctim.tv_sec != finalInput.st_ctim.tv_sec ||
            input.st_ctim.tv_nsec != finalInput.st_ctim.tv_nsec
#endif
        ) result = JGZipFailed;
    }
    if (entries) for (uint32_t i = 0; i < count; i++) free(entries[i].name);
    free(entries);
    free(sorted);
    return result;
}

int JerkgramVerifyZip(const char *archivePath, const char *sourcePath, JGZipCancellation cancelled, void *context) {
    if (!sourcePath) return JGZipFailed;
    int fd = open(sourcePath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return JGZipFailed;
    JGZipStageResult result = jg_process(JGCompare, archivePath, fd, UINT64_MAX, JG_ENTRY_LIMIT, cancelled, NULL, context);
    return close(fd) ? JGZipFailed : result;
}

JGZipStageResult JGStageDocumentZip(const char *archivePath, int scratch,
                                    uint64_t maximumBytes, uint32_t maximumEntries,
                                    JGZipCancellation cancelled, JGZipConsume consume, void *context) {
    return jg_process(JGPersist, archivePath, scratch, maximumBytes, maximumEntries, cancelled, consume, context);
}

JGZipStageResult JGInspectDocumentZip(const char *archivePath, int scratch,
                                    uint64_t maximumBytes, uint32_t maximumEntries,
                                    JGZipCancellation cancelled, JGZipConsume consume, void *context) {
    if (!consume) return JGZipFailed;
    return jg_process(JGInspect, archivePath, scratch, maximumBytes, maximumEntries, cancelled, consume, context);
}

// Build203 portable envelope. This is separate from the ordinary ZIP reader:
// never pass a password to the general decoder or consume unauthenticated
// bytes. Only one fixed, opaque inner ZIP may cross this boundary.
static const char jg_payload_name[] = "Jerkgram-Encrypted-Payload";
static int jg_recovery_code(const char *code) {
    if (!code || strlen(code) != 44 || code[43] != '=') return 0;
    for (size_t i = 0; i < 43; i++) {
        const unsigned char c = (unsigned char)code[i];
        if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '+' || c == '/')) return 0;
    }
    // 32 byte Base64 has two unused zero bits in the final data character.
    return strchr("AEIMQUYcgkosw048", code[42]) != NULL;
}
static int jg_fixed_member(mz_zip_file *info) {
    return info && info->filename && info->filename_size == sizeof(jg_payload_name) - 1 &&
        !memcmp(info->filename, jg_payload_name, sizeof(jg_payload_name) - 1);
}
static int jg_valid_info(mz_zip_file *info, uint64_t maximum) {
    if (!jg_fixed_member(info)) return 0;
    const unsigned mode = (info->external_fa >> 16) & S_IFMT;
    return (info->flag & MZ_ZIP_FLAG_ENCRYPTED) && (info->aes_version == 1 || info->aes_version == 2) &&
        info->aes_encryption_mode == MZ_AES_ENCRYPTION_MODE_256 &&
        info->compression_method == MZ_COMPRESS_METHOD_STORE && info->disk_number == 0 &&
        (!mode || mode == S_IFREG) && info->uncompressed_size > 0 && (uint64_t)info->uncompressed_size <= maximum &&
        info->uncompressed_size <= INT64_MAX - 28 && info->compressed_size == info->uncompressed_size + 28;
}

typedef struct { void *stream; void *zip; int opened; } JGArchiveReader;

static void jg_close_reader(JGArchiveReader *reader) {
    if (reader->zip) {
        if (reader->opened) mz_zip_close(reader->zip);
        mz_zip_delete(&reader->zip);
    }
    if (reader->stream) { mz_stream_close(reader->stream); mz_stream_delete(&reader->stream); }
}

static int jg_open_reader(JGArchiveReader *reader, const char *path, uint64_t maximum) {
    struct stat attributes;
    uint64_t count = 0;
    uint32_t disk = 0;
    const uint64_t overhead = 32u * 1024u * 1024u;
    if (!path || !maximum || maximum > UINT64_MAX - overhead || lstat(path, &attributes) != 0 ||
        !S_ISREG(attributes.st_mode) || attributes.st_size <= 0 || (uint64_t)attributes.st_size > maximum + overhead) return 0;
    if (!mz_stream_os_create(&reader->stream) || mz_stream_open(reader->stream, path, MZ_OPEN_MODE_READ) != MZ_OK ||
        !mz_zip_create(&reader->zip)) return 0;
    // Low-level reader: no recovery scan, no expanded/memory central-directory
    // stream and no multi-disk reader from the high-level ZIP reader API.
    if (mz_zip_set_recover(reader->zip, 0) != MZ_OK || mz_zip_open(reader->zip, reader->stream, MZ_OPEN_MODE_READ) != MZ_OK) return 0;
    reader->opened = 1;
    if (mz_zip_get_number_entry(reader->zip, &count) != MZ_OK || !count || count > 65536 ||
        mz_zip_get_disk_number_with_cd(reader->zip, &disk) != MZ_OK || disk != 0 ||
        mz_zip_goto_first_entry(reader->zip) != MZ_OK) return 0;
    return 1;
}

int JerkgramInspectProtectedArchive(const char *archivePath, uint64_t maximumPayloadBytes) {
    JGArchiveReader reader = {0};
    mz_zip_file *info = NULL;
    int result = -1;
    if (!jg_open_reader(&reader, archivePath, maximumPayloadBytes) || mz_zip_entry_get_info(reader.zip, &info) != MZ_OK) goto done;
    if (!jg_fixed_member(info)) { result = 0; goto done; }
    if (!jg_valid_info(info, maximumPayloadBytes) || mz_zip_goto_next_entry(reader.zip) != MZ_END_OF_LIST) goto done;
    result = 1;
done:
    jg_close_reader(&reader);
    return result;
}

int JerkgramCreateProtectedArchive(const char *payloadPath, const char *newArchivePath,
                                  const char *recoveryCode, uint64_t maximumPayloadBytes) {
#if !defined(HAVE_WZAES) || defined(MZ_ZIP_NO_ENCRYPTION)
    (void)payloadPath; (void)newArchivePath; (void)recoveryCode; (void)maximumPayloadBytes;
    return 1;
#else
    void *writer = NULL;
    struct stat attributes;
    int result = 1;
    if (!payloadPath || !newArchivePath || !jg_recovery_code(recoveryCode) ||
        lstat(payloadPath, &attributes) != 0 || !S_ISREG(attributes.st_mode) ||
        attributes.st_size <= 0 || (uint64_t)attributes.st_size > maximumPayloadBytes) return 1;
    int reserved = open(newArchivePath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (reserved < 0) return 1;
    if (close(reserved) != 0) goto done;
    if (!mz_zip_writer_create(&writer)) goto done;
    mz_zip_writer_set_password(writer, recoveryCode);
    mz_zip_writer_set_aes(writer, 1);
    // The opaque inner archive is already compressed.
    mz_zip_writer_set_compress_method(writer, MZ_COMPRESS_METHOD_STORE);
    if (mz_zip_writer_open_file(writer, newArchivePath, 0, 0) != MZ_OK ||
        mz_zip_writer_add_file(writer, payloadPath, jg_payload_name) != MZ_OK ||
        mz_zip_writer_close(writer) != MZ_OK) goto done;
    if (chmod(newArchivePath, 0600) != 0 || JerkgramInspectProtectedArchive(newArchivePath, maximumPayloadBytes) != 1) goto done;
    result = 0;
done:
    if (writer) mz_zip_writer_delete(&writer);
    if (result) unlink(newArchivePath);
    return result;
#endif
}

int JGOpenPortableArchive(const char *archivePath, const char *newPayloadPath,
                          const char *recoveryCode, uint64_t maximumPayloadBytes,
                          JGZipCancellation cancelled, void *context) {
#if !defined(HAVE_WZAES) || defined(MZ_ZIP_NO_ENCRYPTION)
    (void)cancelled; (void)context; (void)archivePath; (void)newPayloadPath; (void)recoveryCode; (void)maximumPayloadBytes;
    return 1;
#else
    JGArchiveReader reader = {0};
    mz_zip_file *info = NULL;
    int output = -1, created = 0, result = 1;
    uint64_t expected = 0, actual = 0;
    if ((cancelled && cancelled(context)) || !archivePath || !newPayloadPath || !jg_recovery_code(recoveryCode)) return 1;
    if (!jg_open_reader(&reader, archivePath, maximumPayloadBytes) || mz_zip_entry_get_info(reader.zip, &info) != MZ_OK ||
        !jg_valid_info(info, maximumPayloadBytes)) goto done;
    expected = (uint64_t)info->uncompressed_size;
    // Validate the complete one-member envelope before reading any payload.
    if (mz_zip_goto_next_entry(reader.zip) != MZ_END_OF_LIST || mz_zip_goto_first_entry(reader.zip) != MZ_OK ||
        mz_zip_entry_read_open(reader.zip, 0, recoveryCode) != MZ_OK) goto done;
    output = open(newPayloadPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (output < 0) goto done;
    created = 1;
    unsigned char buffer[32768];
    int32_t count;
    while ((count = mz_zip_entry_read(reader.zip, buffer, sizeof(buffer))) > 0) {
        if ((cancelled && cancelled(context)) || (uint64_t)count > expected - actual) goto done;
        actual += (uint64_t)count;
        int32_t offset = 0;
        while (offset < count) {
            ssize_t written = write(output, buffer + offset, (size_t)(count - offset));
            if (written < 0 && errno == EINTR) continue;
            if (written <= 0) goto done;
            offset += (int32_t)written;
        }
    }
    // MiniZip validates the AES authentication code when closing the entry.
    // No caller may consume the output unless all bytes and auth succeeded.
    if ((cancelled && cancelled(context)) || count < 0 || actual != expected || mz_zip_entry_read_close(reader.zip, NULL, NULL, NULL) != MZ_OK ||
        mz_zip_goto_next_entry(reader.zip) != MZ_END_OF_LIST || fsync(output) != 0) goto done;
    if (close(output) != 0) { output = -1; goto done; }
    output = -1;
    result = 0;
done:
    if (output >= 0) close(output);
    jg_close_reader(&reader);
    if (created && result) unlink(newPayloadPath);
    return result;
#endif
}
