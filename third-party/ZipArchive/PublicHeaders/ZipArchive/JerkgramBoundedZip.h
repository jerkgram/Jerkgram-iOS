#ifndef JERKGRAM_BOUNDED_ZIP_H
#define JERKGRAM_BOUNDED_ZIP_H
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
/* Extract only regular files/directories to a NEW destination directory.
 * Return 0 on success, nonzero on rejection or I/O error. A failed destination
 * is disposable staging and must be removed by the caller. No existing path is
 * overwritten. Every entry is preflighted; actual streamed bytes are bounded.
 * Caller must validate the manifest, declared set and hashes before any import.
 * No authentication, archive password, recursive ZIP or attribute restoration.
 */
int JerkgramExtractBoundedZip(const char *archivePath, const char *newDestinationPath,
                             uint64_t maximumBytes, uint32_t maximumEntries);
#ifdef __cplusplus
}
#endif
#endif
