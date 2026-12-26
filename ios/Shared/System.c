#include "Concord.h"

#include <CoreFoundation/CoreFoundation.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <netinet/in.h>
#include <resolv.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>

// The iOS SDK lacks <sys/kern_control.h>; the layout is the macOS SDK's.
struct ctl_info {
    uint32_t ctl_id;
    char ctl_name[96];
};
struct sockaddr_ctl {
    unsigned char sc_len;
    unsigned char sc_family;
    uint16_t ss_sysaddr;
    uint32_t sc_id;
    uint32_t sc_unit;
    uint32_t sc_reserved[5];
};
#define CTLIOCGINFO _IOWR('N', 3, struct ctl_info)

#ifndef SYSPROTO_CONTROL
#define SYSPROTO_CONTROL 2
#endif
#ifndef PF_SYSTEM
#define PF_SYSTEM AF_SYSTEM
#endif

int32_t flc_utun_fd(void) {
    struct ctl_info info = {0};
    strlcpy(info.ctl_name, "com.apple.net.utun_control", sizeof(info.ctl_name));
    for (int fd = 0; fd <= 1024; fd++) {
        struct sockaddr_ctl peer = {0};
        socklen_t len = sizeof(peer);
        if (getpeername(fd, (struct sockaddr *)&peer, &len) != 0 || peer.sc_family != AF_SYSTEM) continue;
        if (info.ctl_id == 0 && ioctl(fd, CTLIOCGINFO, &info) != 0) continue;
        if (peer.sc_id == info.ctl_id) return fd;
    }
    return -1;
}

int32_t flc_system_dns(char *buffer, size_t capacity) {
    if (capacity == 0) return 0;
    buffer[0] = 0;
    struct __res_state state = {0};
    if (res_ninit(&state) != 0) return 0;
    union res_sockaddr_union servers[MAXNS];
    int found = res_getservers(&state, servers, MAXNS);
    int count = 0;
    for (int i = 0; i < found; i++) {
        char host[INET6_ADDRSTRLEN], entry[INET6_ADDRSTRLEN + 16];
        if (servers[i].sin.sin_family == AF_INET) {
            inet_ntop(AF_INET, &servers[i].sin.sin_addr, host, sizeof(host));
            snprintf(entry, sizeof(entry), "%s:%d", host, ntohs(servers[i].sin.sin_port));
        } else if (servers[i].sin6.sin6_family == AF_INET6 && !IN6_IS_ADDR_LINKLOCAL(&servers[i].sin6.sin6_addr)) {
            inet_ntop(AF_INET6, &servers[i].sin6.sin6_addr, host, sizeof(host));
            snprintf(entry, sizeof(entry), "[%s]:%d", host, ntohs(servers[i].sin6.sin6_port));
        } else {
            continue;
        }
        if (strlen(buffer) + strlen(entry) + 2 > capacity) break;
        if (count > 0) strlcat(buffer, ",", capacity);
        strlcat(buffer, entry, capacity);
        count++;
    }
    res_ndestroy(&state);
    return count;
}

void flc_memory_report(char *buffer, size_t capacity) {
    enum { HEAP, UNTAGGED, STACKS, SCRIPTS, OTHER, KINDS };
    uint64_t bytes[KINDS] = {0};
    vm_address_t address = 0;
    vm_size_t size = 0;
    natural_t depth = 0;
    for (;; address += size) {
        vm_region_submap_info_data_64_t region;
        mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
        kern_return_t found = vm_region_recurse_64(mach_task_self(), &address, &size, &depth,
                                                   (vm_region_recurse_info_t)&region, &count);
        if (found != KERN_SUCCESS) break;
        if (region.is_submap) {
            depth++;
            size = 0;
            continue;
        }
        if (region.external_pager) continue;
        int kind = OTHER;
        unsigned int tag = region.user_tag;
        if (tag == 0) kind = UNTAGGED;
        else if (tag <= VM_MEMORY_MALLOC_PROB_GUARD) kind = HEAP;
        else if (tag == VM_MEMORY_STACK) kind = STACKS;
        else if (tag >= VM_MEMORY_JAVASCRIPT_CORE && tag <= VM_MEMORY_WEBCORE_PURGEABLE_BUFFERS) kind = SCRIPTS;
        uint64_t held = (uint64_t)region.pages_dirtied + region.pages_swapped_out;
        uint64_t reusable = region.pages_reusable;
        bytes[kind] += (held > reusable ? held - reusable : 0) * vm_kernel_page_size;
    }
    const double mib = 1 << 20;
    snprintf(buffer, capacity, "%.1f MiB: heap %.1f, untagged %.1f, stacks %.1f, web %.1f, other %.1f; in files %.1f",
             flc_footprint() / mib, bytes[HEAP] / mib, bytes[UNTAGGED] / mib, bytes[STACKS] / mib,
             bytes[SCRIPTS] / mib, bytes[OTHER] / mib, flc_file_memory_used() / mib);
}

uint64_t flc_footprint(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
    return info.phys_footprint;
}

// SecTask is in the Security framework but not in its public headers.
typedef const struct __SecTask *FlcSecTaskRef;
extern FlcSecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator);
extern CFTypeRef SecTaskCopyValueForEntitlement(FlcSecTaskRef task, CFStringRef entitlement, CFErrorRef *error);

int32_t flc_entitlement_groups(char *buffer, size_t capacity) {
    if (capacity == 0) return 0;
    buffer[0] = 0;
    FlcSecTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
    if (task == NULL) return 0;
    CFTypeRef value = SecTaskCopyValueForEntitlement(task, CFSTR("com.apple.security.application-groups"), NULL);
    CFRelease(task);
    if (value == NULL) return 0;
    int count = 0;
    if (CFGetTypeID(value) == CFArrayGetTypeID()) {
        CFArrayRef array = (CFArrayRef)value;
        for (CFIndex i = 0; i < CFArrayGetCount(array); i++) {
            CFStringRef item = CFArrayGetValueAtIndex(array, i);
            if (item == NULL || CFGetTypeID(item) != CFStringGetTypeID()) continue;
            char name[256];
            if (!CFStringGetCString(item, name, sizeof(name), kCFStringEncodingUTF8)) continue;
            if (strlen(buffer) + strlen(name) + 2 > capacity) break;
            if (count > 0) strlcat(buffer, ",", capacity);
            strlcat(buffer, name, capacity);
            count++;
        }
    }
    CFRelease(value);
    return count;
}

void flc_utun_report(char *buffer, size_t capacity) {
    if (capacity == 0) return;
    buffer[0] = 0;
    struct ctl_info info = {0};
    strlcpy(info.ctl_name, "com.apple.net.utun_control", sizeof(info.ctl_name));
    int probe_errno = 0;
    int probe = socket(PF_SYSTEM, SOCK_DGRAM, SYSPROTO_CONTROL);
    if (probe >= 0) {
        if (ioctl(probe, CTLIOCGINFO, &info) != 0) { probe_errno = errno; info.ctl_id = 0; }
        close(probe);
    } else {
        probe_errno = errno;
    }
    int open = 0, system_peers = 0, matched = 0;
    char seen[128] = "";
    for (int fd = 0; fd <= 1024; fd++) {
        if (fcntl(fd, F_GETFD) == -1) continue;
        open++;
        struct sockaddr_ctl peer = {0};
        socklen_t len = sizeof(peer);
        if (getpeername(fd, (struct sockaddr *)&peer, &len) != 0) continue;
        if (peer.sc_family != AF_SYSTEM) continue;
        system_peers++;
        if (info.ctl_id != 0 && peer.sc_id == info.ctl_id) matched++;
        char id[24];
        snprintf(id, sizeof(id), "%s%u", strlen(seen) ? "," : "", peer.sc_id);
        if (strlen(seen) + strlen(id) < sizeof(seen)) strlcat(seen, id, sizeof(seen));
    }
    snprintf(buffer, capacity,
             "open fds %d, AF_SYSTEM peers %d (ids %s), utun ctl id %u, matched %d, probe errno %d",
             open, system_peers, seen, info.ctl_id, matched, probe_errno);
}
