#ifndef JERKGRAM_BOUNDED_ZIP_H
#define JERKGRAM_BOUNDED_ZIP_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef int (*JGZipCancellation)(void *context);
/* Optional streaming validation. A non-null name starts a regular file, followed
 * by chunks and one (NULL, NULL, 0) end event. Return nonzero to reject. No
 * output or digest may be used unless the complete stage operation succeeds. */
typedef int (*JGZipConsume)(void *context, const char *name, const uint8_t *bytes, uint32_t count);
typedef enum {
    JGZipStaged = 0,
    JGZipFailed = 1,
    JGZipCancelled = 2
} JGZipStageResult;

/* Read-only check of private writer input, including empty directories.
 * Reject missing, extra, linked or altered files before provider handoff. */
int JerkgramVerifyZip(const char *archivePath, const char *sourcePath,
                      JGZipCancellation cancelled, void *context);

/* Synchronous. Input must be an immutable local copy in caller-owned scratch.
 * Creates a new "contents" directory under the caller's private, disposable
 * directory descriptor. Never consumes the descriptor. Caller retains the
 * entire scratch lease until return, including cancellation and I/O failure.
 * Staging is NOT import. Validate the exact manifest, hashes and admission
 * before consuming anything. No passwords, nested extraction or overwrites. */
JGZipStageResult JGStageDocumentZip(const char *archivePath, int scratch,
                                    uint64_t maximumBytes, uint32_t maximumEntries,
                                    JGZipCancellation cancelled, JGZipConsume consume, void *context);

/* Inventory only. Count canonical export paths in subtree order. Use empty
 * placeholders for other names to detect filesystem aliases. Keep the node
 * limit on both paths. Never write decoded payload bytes. The
 * consumer must validate all records before using any selected value. */
JGZipStageResult JGInspectDocumentZip(const char *archivePath, int scratch,
                                    uint64_t maximumBytes, uint32_t maximumEntries,
                                    JGZipCancellation cancelled, JGZipConsume consume, void *context);
/* Standard WinZip AES-256 envelope with one opaque payload. 1 = supported
 * encrypted envelope, 0 = ordinary archive, -1 = invalid/unreadable. */
int JerkgramInspectProtectedArchive(const char *archivePath, uint64_t maximumPayloadBytes);
/* Inputs/output are caller-owned local scratch. Keys are generated 32-byte
 * recovery codes, canonical Base64, not arbitrary low-entropy passwords. */
int JerkgramCreateProtectedArchive(const char *payloadPath, const char *newArchivePath,
                                  const char *recoveryCode, uint64_t maximumPayloadBytes);
int JGOpenPortableArchive(const char *archivePath, const char *newPayloadPath,
                          const char *recoveryCode, uint64_t maximumPayloadBytes,
                          JGZipCancellation cancelled, void *context);
#ifdef __cplusplus
}
#endif
#endif
