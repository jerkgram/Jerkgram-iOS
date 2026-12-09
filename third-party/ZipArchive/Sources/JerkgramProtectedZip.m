#include <ZipArchive/JerkgramProtectedZip.h>
#include "minizip/mz.h"
#include "minizip/mz_zip.h"
#include "minizip/mz_strm.h"
#include "minizip/mz_strm_os.h"
#include "minizip/mz_zip_rw.h"
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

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

int JerkgramOpenProtectedArchive(const char *archivePath, const char *newPayloadPath,
                                const char *recoveryCode, uint64_t maximumPayloadBytes) {
#if !defined(HAVE_WZAES) || defined(MZ_ZIP_NO_ENCRYPTION)
    (void)archivePath; (void)newPayloadPath; (void)recoveryCode; (void)maximumPayloadBytes;
    return 1;
#else
    JGArchiveReader reader = {0};
    mz_zip_file *info = NULL;
    int output = -1, created = 0, result = 1;
    uint64_t expected = 0, actual = 0;
    if (!archivePath || !newPayloadPath || !jg_recovery_code(recoveryCode)) return 1;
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
        if ((uint64_t)count > expected - actual) goto done;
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
    if (count < 0 || actual != expected || mz_zip_entry_read_close(reader.zip, NULL, NULL, NULL) != MZ_OK ||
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
