// Pull the persistent FSEvents journal from the daemon's blocking poll thread.
// No observer outlives a poll and no event callback touches SQLite.
#import <Foundation/Foundation.h>
#import <CoreServices/CoreServices.h>
#include <sys/stat.h>
#include <sys/mount.h>
#include <string.h>
#include <dispatch/dispatch.h>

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
    dispatch_semaphore_t done;
    uint32_t flags;
} Replay;

static void record_changes(ConstFSEventStreamRef stream, void *info, size_t n, void *paths,
                           const FSEventStreamEventFlags flags[], const FSEventStreamEventId ids[]) {
    (void)stream; (void)paths; (void)ids;
    Replay *r = info;
    for (size_t i = 0; i < n; ++i) {
        uint32_t changed = flags[i] & ~kFSEventStreamEventFlagHistoryDone;
        if (changed || !flags[i]) r->flags |= changed ? changed : kFSEventStreamEventFlagMustScanSubDirs;
        if (flags[i] & kFSEventStreamEventFlagHistoryDone) dispatch_semaphore_signal(r->done);
    }
}

// UINT32_MAX = unavailable, dropped or timed out. Never interpret failure as clean.
uint32_t potags_replay_events(const char *path, uint64_t after) {
    @autoreleasepool {
        NSString *root = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:path length:strlen(path)];
        if (!root || !after) return UINT32_MAX;
        Replay replay = { dispatch_semaphore_create(0), 0 };
        FSEventStreamContext ctx = {0, &replay, NULL, NULL, NULL};
        FSEventStreamRef stream = FSEventStreamCreate(NULL, record_changes, &ctx, (__bridge CFArrayRef)@[root],
            after, 0.01, kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot);
        if (!stream) return UINT32_MAX;
        dispatch_queue_t q = dispatch_queue_create("potags.scan.replay", DISPATCH_QUEUE_SERIAL);
        FSEventStreamSetDispatchQueue(stream, q);
        bool ready = false;
        if (FSEventStreamStart(stream)) {
            ready = (dispatch_semaphore_wait(replay.done, dispatch_time(DISPATCH_TIME_NOW, 350 * NSEC_PER_MSEC)) == 0);
            FSEventStreamStop(stream);
        }
        FSEventStreamInvalidate(stream);
        // Drain any callback still using the stack-backed context.
        dispatch_sync(q, ^{});
        FSEventStreamRelease(stream);
        return ready ? replay.flags : UINT32_MAX;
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
