#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <sys/mount.h>
#import <sys/stat.h>
#import <unistd.h>
#import <string.h>

// A mount, APFS container or partition is not a failure domain. Only accept a
// single provider chain terminating at a local hardware block storage device.
// Registry IDs are compared within this audit batch only, never persisted.
static uint64_t physicalDeviceID(io_registry_entry_t device) {
    CFTypeRef properties = IORegistryEntryCreateCFProperty(
        device, CFSTR("Protocol Characteristics"), kCFAllocatorDefault, 0);
    id info = CFBridgingRelease(properties);
    if (![info isKindOfClass:[NSDictionary class]]) return 0;
    NSArray *buses = @[@"Apple Fabric", @"PCI-Express", @"PCI", @"SATA", @"ATA",
                       @"USB", @"Secure Digital", @"SAS", @"FireWire"];
    id bus = info[@"Physical Interconnect"];
    if (![bus isKindOfClass:[NSString class]] || ![buses containsObject:bus]) return 0;
    uint64_t identifier = 0;
    return IORegistryEntryGetRegistryEntryID(device, &identifier) == KERN_SUCCESS ? identifier : 0;
}

int potags_is_local_copy_readable(const char *path) {
    struct stat st;
    return lstat(path, &st) == 0 && S_ISREG(st.st_mode) &&
           !(st.st_flags & SF_DATALESS) && access(path, R_OK) == 0;
}

uint64_t potags_physical_disk_id(const char *path) {
    @autoreleasepool {
        struct statfs fs;
        if (statfs(path, &fs) != 0 || !(fs.f_flags & MNT_LOCAL) ||
            strncmp(fs.f_mntfromname, "/dev/disk", 9) != 0) return 0;
        CFMutableDictionaryRef match = IOBSDNameMatching(kIOMainPortDefault, 0, fs.f_mntfromname + 5);
        if (!match) return 0;
        io_registry_entry_t node = IOServiceGetMatchingService(kIOMainPortDefault, match);
        while (node) {
            if (IOObjectConformsTo(node, "IOBlockStorageDevice")) {
                uint64_t result = physicalDeviceID(node);
                IOObjectRelease(node);
                return result;
            }
            io_iterator_t parents = IO_OBJECT_NULL;
            kern_return_t status = IORegistryEntryGetParentIterator(node, kIOServicePlane, &parents);
            IOObjectRelease(node);
            if (status != KERN_SUCCESS) return 0;
            node = IOIteratorNext(parents);
            io_object_t other = IOIteratorNext(parents);
            BOOL ambiguous = other || !IOIteratorIsValid(parents);
            IOObjectRelease(parents);
            if (other) IOObjectRelease(other);
            if (ambiguous) {
                if (node) IOObjectRelease(node);
                return 0;
            }
        }
        return 0;
    }
}
