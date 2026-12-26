// Pull the persistent FSEvents journal from the daemon's blocking poll thread.
// No observer outlives a poll and no event callback touches SQLite.
#import <Foundation/Foundation.h>
#import <CoreServices/CoreServices.h>
#include <sys/stat.h>
#include <sys/mount.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <dispatch/dispatch.h>

#define MAX_REPLAY_ENTRIES 128

static const uint32_t FULL_RESCAN_FLAGS =
    kFSEventStreamEventFlagMustScanSubDirs |
    kFSEventStreamEventFlagUserDropped |
    kFSEventStreamEventFlagKernelDropped |
    kFSEventStreamEventFlagEventIdsWrapped |
    kFSEventStreamEventFlagRootChanged |
    kFSEventStreamEventFlagMount |
    kFSEventStreamEventFlagUnmount;

uint64_t potags_event_cursor(const char *path, char *uuid) {
    struct stat st;
    if (stat(path, &st) != 0) return 0;
    CFUUIDRef streamID = FSEventsCopyUUIDForDevice(st.st_dev);
    if (!streamID) return 0; // no persistent history on this volume
    CFStringRef str = CFUUIDCreateString(NULL, streamID);
    CFRelease(streamID);
    if (!str) return 0;
    bool valid = CFStringGetCString(str, uuid, 37, kCFStringEncodingASCII);
    CFRelease(str);
    return valid ? FSEventsGetCurrentEventId() : 0;
}

typedef struct {
    char *path;
    uint8_t is_dir;
} ReplayEntry;

typedef struct {
    dispatch_semaphore_t done;
    uint32_t flags;
    bool overflow;
    size_t max_entries;
    size_t count;
    ReplayEntry entries[MAX_REPLAY_ENTRIES];
} Replay;

static void record_path(Replay *r, const char *raw, uint32_t changed) {
    if (!raw || r->overflow) return;
    char *copy = strdup(raw);
    if (!copy) {
        r->overflow = true;
        return;
    }
    size_t len = strlen(copy);
    while (len > 1 && copy[len - 1] == '/') {
        copy[--len] = '\0';
    }
    if (len == 0) {
        free(copy);
        r->overflow = true;
        return;
    }
    bool is_file_only = ((changed & kFSEventStreamEventFlagItemIsFile) != 0) &&
                        ((changed & kFSEventStreamEventFlagItemIsDir) == 0);
    if (is_file_only) {
        char *slash = strrchr(copy, '/');
        if (!slash) {
            free(copy);
            r->overflow = true;
            return;
        }
        if (slash == copy) {
            copy[1] = '\0';
        } else {
            *slash = '\0';
        }
    }
    uint8_t is_dir = is_file_only ? 0 : 1;
    for (size_t j = 0; j < r->count; ++j) {
        if (strcmp(r->entries[j].path, copy) == 0) {
            if (is_dir) r->entries[j].is_dir = 1;
            free(copy);
            return;
        }
    }
    if (r->count >= r->max_entries) {
        free(copy);
        r->overflow = true;
        return;
    }
    r->entries[r->count].path = copy;
    r->entries[r->count].is_dir = is_dir;
    r->count++;
}

static void record_changes(ConstFSEventStreamRef stream, void *info, size_t n, void *paths,
                           const FSEventStreamEventFlags flags[], const FSEventStreamEventId ids[]) {
    (void)stream; (void)ids;
    Replay *r = info;
    const char *const *event_paths = (const char *const *)paths;
    for (size_t i = 0; i < n; ++i) {
        uint32_t f = flags[i];
        uint32_t changed = f & ~kFSEventStreamEventFlagHistoryDone;
        if (!f) {
            r->flags |= kFSEventStreamEventFlagMustScanSubDirs;
            r->overflow = true;
        } else if (changed) {
            r->flags |= changed;
            if (changed & FULL_RESCAN_FLAGS) {
                r->overflow = true;
            } else if (!r->overflow) {
                record_path(r, event_paths ? event_paths[i] : NULL, changed);
            }
        }
        if (f & kFSEventStreamEventFlagHistoryDone) {
            dispatch_semaphore_signal(r->done);
        }
    }
}

static void free_replay_entries(Replay *r) {
    for (size_t i = 0; i < r->count; ++i) {
        free(r->entries[i].path);
        r->entries[i].path = NULL;
    }
    r->count = 0;
}

// Returns false when unavailable, dropped, or timed out (never interpret failure as clean).
// Output buffer encodes repeated [is_dir: u8][path_len: u32 LE][path_bytes].
bool potags_replay_events_paths(const char *path, uint64_t after, uint32_t *out_flags,
                                uint8_t *out_buf, size_t out_cap, size_t max_entries,
                                size_t *out_len, bool *out_overflow) {
    @autoreleasepool {
        if (out_flags) *out_flags = UINT32_MAX;
        if (out_len) *out_len = 0;
        if (out_overflow) *out_overflow = true;
        NSString *root = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:path length:strlen(path)];
        if (!root || !after) return false;
        size_t cap_entries = max_entries == 0 ? 0 : (max_entries > MAX_REPLAY_ENTRIES ? MAX_REPLAY_ENTRIES : max_entries);
        Replay replay;
        memset((void *)&replay, 0, sizeof(replay));
        replay.done = dispatch_semaphore_create(0);
        replay.max_entries = cap_entries;
        FSEventStreamContext ctx = {0, &replay, NULL, NULL, NULL};
        FSEventStreamRef stream = FSEventStreamCreate(NULL, record_changes, &ctx, (__bridge CFArrayRef)@[root],
            after, 0.01, kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot);
        if (!stream) return false;
        dispatch_queue_t q = dispatch_queue_create("potags.scan.replay", DISPATCH_QUEUE_SERIAL);
        FSEventStreamSetDispatchQueue(stream, q);
        bool ready = false;
        if (FSEventStreamStart(stream)) {
            ready = (dispatch_semaphore_wait(replay.done, dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC)) == 0);
            FSEventStreamStop(stream);
        }
        FSEventStreamInvalidate(stream);
        // Drain any callback still using the stack-backed context.
        dispatch_sync(q, ^{});
        FSEventStreamRelease(stream);
        if (!ready) {
            free_replay_entries(&replay);
            return false;
        }
        if (out_flags) *out_flags = replay.flags;
        size_t pos = 0;
        bool overflow = replay.overflow;
        if (!overflow && replay.count > 0) {
            if (!out_buf) {
                overflow = true;
            } else {
                for (size_t i = 0; i < replay.count; ++i) {
                    size_t plen = strlen(replay.entries[i].path);
                    if (plen > UINT32_MAX || pos + 5 + plen > out_cap) {
                        overflow = true;
                        break;
                    }
                    uint32_t plen32 = (uint32_t)plen;
                    out_buf[pos] = replay.entries[i].is_dir;
                    memcpy(out_buf + pos + 1, &plen32, sizeof(plen32));
                    memcpy(out_buf + pos + 5, replay.entries[i].path, plen);
                    pos += 5 + plen;
                }
            }
        }
        free_replay_entries(&replay);
        if (out_len) *out_len = overflow ? 0 : pos;
        if (out_overflow) *out_overflow = overflow;
        return true;
    }
}

// Device numbers can change across unplug/replug. A volume identifier survives it.
bool potags_volume_id(const char *path, char *uuid) {
    @autoreleasepool {
        NSURL *url = [NSURL fileURLWithFileSystemRepresentation:path isDirectory:YES relativeToURL:nil];
        NSString *volume = nil;
        return [url getResourceValue:&volume forKey:NSURLVolumeUUIDStringKey error:nil] &&
               [volume getCString:uuid maxLength:37 encoding:NSASCIIStringEncoding];
    }
}

bool potags_volume_fs_info(const char *path, char *fstype, size_t fstype_len, char *mnt_on, size_t mnt_on_len) {
    struct statfs fs;
    if (statfs(path, &fs) != 0) return false;
    if (fstype && fstype_len > 0) {
        strlcpy(fstype, fs.f_fstypename, fstype_len);
    }
    if (mnt_on && mnt_on_len > 0) {
        strlcpy(mnt_on, fs.f_mntonname, mnt_on_len);
    }
    return true;
}
