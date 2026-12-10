#include "JerkgramNativeKeyFile.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

enum { KeyUnavailable = -1, KeyMissing = 0, KeyOld = 32, KeyCurrent = 48 };

static int readKey(const char *path, uint8_t data[48]) {
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return errno == ENOENT ? KeyMissing : KeyUnavailable;
    struct stat state;
    int result = KeyUnavailable;
    if (fstat(fd, &state) == 0 && S_ISREG(state.st_mode) &&
        (state.st_size == KeyOld || state.st_size == KeyCurrent)) {
        size_t offset = 0, expected = (size_t)state.st_size;
        while (offset < expected) {
            ssize_t count = read(fd, data + offset, expected - offset);
            if (count < 0 && errno == EINTR) continue;
            if (count <= 0) break;
            offset += (size_t)count;
        }
        if (offset == expected) {
            uint8_t extra;
            ssize_t count;
            do { count = read(fd, &extra, 1); } while (count < 0 && errno == EINTR);
            if (count == 0) result = (int)expected;
        }
    }
    close(fd);
    return result;
}

/* Build201/202 wrote categorical diagnostic receipts into the native root
 * before key creation. Recognize only that exact legacy non-database owner;
 * unknown names, directories, links, oversized data and unreadable entries
 * still fail closed. Do not remove or modify any legacy receipt. */
static bool legacyDiagnosticsOnly(int rootFD) {
    static const char *roles[] = {
        "app.json", "broadcast.json", "notificationContent.json",
        "notificationService.json", "share.json", "widget.json", "siri.json"
    };
    int fd = openat(rootFD, "jerkgram-extension-diagnostics", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return false;
    DIR *dir = fdopendir(fd);
    if (!dir) { close(fd); return false; }
    bool result = false;
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(dir);
        if (!entry) { result = errno == 0; break; }
        const char *name = entry->d_name;
        if (!strcmp(name, ".") || !strcmp(name, "..")) continue;
        bool known = false;
        for (size_t i = 0; i < sizeof(roles) / sizeof(roles[0]); i++) {
            if (!strcmp(name, roles[i])) { known = true; break; }
        }
        struct stat state;
        if (!known || fstatat(fd, name, &state, AT_SYMLINK_NOFOLLOW) != 0 ||
            !S_ISREG(state.st_mode) || state.st_nlink != 1 ||
            state.st_size < 0 || state.st_size > 8192) break;
    }
    closedir(dir);
    return result;
}

/* A keyless/missing-salt root must be provably fresh. Account metadata,
 * account-* directories, or any unknown owner make generation unsafe.
 * Plaintext-looking SQLite headers cannot prove absence of native encryption. */
static bool freshRoot(const char *root) {
    DIR *dir = opendir(root);
    if (dir == NULL) return false;
    bool result = false;
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(dir);
        if (entry == NULL) { result = errno == 0; break; }
        const char *name = entry->d_name;
        if (!strcmp(name, ".") || !strcmp(name, "..") ||
            !strcmp(name, "logs") || !strcmp(name, "temp") ||
            !strcmp(name, ".tempkey") || !strcmp(name, ".tempkey.lock") ||
            !strcmp(name, ".tempkey.stage")) continue;
        if (!strcmp(name, "jerkgram-extension-diagnostics") &&
            legacyDiagnosticsOnly(dirfd(dir))) continue;
        break;
    }
    closedir(dir);
    return result;
}

static bool makePath(char *path, size_t size, const char *root, const char *name) {
    int count = snprintf(path, size, "%s/%s", root, name);
    return count > 0 && (size_t)count < size;
}

static bool writeStage(const char *path, const uint8_t bytes[48]) {
    int fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) return false;
    size_t offset = 0;
    bool result = true;
    while (offset < KeyCurrent) {
        ssize_t count = write(fd, bytes + offset, KeyCurrent - offset);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) { result = false; break; }
        offset += (size_t)count;
    }
    if (result && fsync(fd) != 0) result = false;
    if (close(fd) != 0) result = false;
    if (!result) unlink(path);
    return result;
}

bool JerkgramLoadNativeKeyFile(const char *root, uint8_t output[48], JerkgramNativeKeyRandom randomBytes) {
    char path[PATH_MAX], lockPath[PATH_MAX], stagePath[PATH_MAX];
    struct stat rootState, lockState;
    if (!root || !output || !randomBytes || lstat(root, &rootState) != 0 || !S_ISDIR(rootState.st_mode) ||
        !makePath(path, sizeof(path), root, ".tempkey") ||
        !makePath(lockPath, sizeof(lockPath), root, ".tempkey.lock") ||
        !makePath(stagePath, sizeof(stagePath), root, ".tempkey.stage")) return false;

    uint8_t existing[48];
    int status = readKey(path, existing);
    // Normal launch is read-only and never blocks on an extension's lock.
    if (status == KeyCurrent) { memcpy(output, existing, KeyCurrent); return true; }
    if (status == KeyUnavailable) return false;

    int lock = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (lock < 0) return false;
    bool locked = false, result = false;
    if (fstat(lock, &lockState) != 0 || !S_ISREG(lockState.st_mode)) goto finish;
    for (int attempt = 0; attempt < 100; ++attempt) {
        if (flock(lock, LOCK_EX | LOCK_NB) == 0) { locked = true; break; }
        if (errno != EWOULDBLOCK && errno != EAGAIN && errno != EINTR) break;
        usleep(20 * 1000);
    }
    if (!locked) goto finish; // no unlocked generation or overwrite

    status = readKey(path, existing);
    if (status == KeyCurrent) { memcpy(output, existing, KeyCurrent); result = true; goto finish; }
    if (status == KeyUnavailable || !freshRoot(root)) goto finish;

    // A stale stage can only be removed if no persistent owner exists, and
    // its exact path is a regular file from this protocol.
    struct stat stageState;
    if (lstat(stagePath, &stageState) == 0) {
        if (!S_ISREG(stageState.st_mode) || unlink(stagePath) != 0) goto finish;
    } else if (errno != ENOENT) goto finish;

    uint8_t next[48];
    if (status == KeyOld) {
        memcpy(next, existing, KeyOld); // preserve native 32-byte key upgrade
        if (!randomBytes(next + KeyOld, KeyCurrent - KeyOld)) goto finish;
    } else {
        if (!randomBytes(next, KeyCurrent)) goto finish;
    }
    if (!writeStage(stagePath, next)) goto finish;

    // Recheck before committing, still under the native shared lock.
    uint8_t check[48];
    int latest = readKey(path, check);
    if (latest == KeyCurrent) {
        memcpy(output, check, KeyCurrent);
        result = true;
    } else if (freshRoot(root) && latest == status) {
        if (status == KeyMissing) {
            // Atomic no-replace publication, including nonparticipating readers.
            result = link(stagePath, path) == 0;
        } else if (status == KeyOld && !memcmp(existing, check, KeyOld)) {
            result = rename(stagePath, path) == 0;
        }
        if (result) {
            result = readKey(path, check) == KeyCurrent && !memcmp(next, check, KeyCurrent);
            if (result) memcpy(output, check, KeyCurrent);
        }
    }
    unlink(stagePath);
finish:
    if (locked) flock(lock, LOCK_UN);
    close(lock);
    return result;
}
