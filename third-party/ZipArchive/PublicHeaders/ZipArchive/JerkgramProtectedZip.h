#ifndef JERKGRAM_PROTECTED_ZIP_H
#define JERKGRAM_PROTECTED_ZIP_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/* Standard WinZip AES-256 envelope with one opaque payload. 1 = supported
 * encrypted envelope, 0 = ordinary archive, -1 = invalid/unreadable. */
int JerkgramInspectProtectedArchive(const char *archivePath, uint64_t maximumPayloadBytes);
/* Inputs/output are caller-owned local scratch. Keys are generated 32-byte
 * recovery codes, canonical Base64, not arbitrary low-entropy passwords. */
int JerkgramCreateProtectedArchive(const char *payloadPath, const char *newArchivePath,
                                  const char *recoveryCode, uint64_t maximumPayloadBytes);
int JerkgramOpenProtectedArchive(const char *archivePath, const char *newPayloadPath,
                                const char *recoveryCode, uint64_t maximumPayloadBytes);
#ifdef __cplusplus
}
#endif
#endif
