//
//  main.m
//  makerw_apfs
//
//  Created by untether
//

#include <Foundation/Foundation.h>
#include <CoreFoundation/CoreFoundation.h>
#include <copyfile.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/param.h>
#include <sys/stat.h>
#include <unistd.h>
#include <sys/sysctl.h>
#include <dlfcn.h>
#include "dirutils.h"
#include <sys/param.h>
#include "apfs_utils.h"

/*
Idea:
1) Create new APFS partition
2) Mount it to /var/mnt/<name_of_volume>/
3) Copy staff recursively from provided path to /var/mnt/<name_of_volume>/
4) Unmount /var/mnt/<name_of_volume>/
5) Mount partition over provided path
Profit?
*/

void printf_error(char *format, ...) {
    printf("\x1b[1;31m");
    va_list args;
    va_start(args, format);
    vprintf(format, args);
    va_end(args);
    printf("\x1b[0m");
    return;
}

void printf_success(char* format, ...) {
    printf("\x1b[1;32m");
    va_list args;
    va_start(args, format);
    vprintf(format, args);
    va_end(args);
    printf("\x1b[0m");
    return;
}

#import <Foundation/Foundation.h>
#import <stdio.h>
#import <string.h>
#import <stdbool.h>
#import <stdlib.h>

char* walkPartitions(const char* volumeNameIn) {
    if (!volumeNameIn) return NULL;
    const char* devicveSample = "disk0s1s%d";
    if (@available(iOS 16.0, *)) {
        devicveSample = "disk1s%d";
    }
    for (int partNum = 1; ; partNum++) {
        char currentPartition[64];
        snprintf(currentPartition, sizeof(currentPartition), devicveSample, partNum);
        char* volumeName = getName(currentPartition);
        if (!volumeName) {
            debug("Reached the end of volumes, exiting\n");
            break; 
        }
        printf("%s -> %s\n", currentPartition, volumeName);
        if (strcmp(volumeNameIn, volumeName) == 0) {
            char* device = malloc(256);
            if (!device) {
                printf_error("[-] FAIL: failed to allocate memory at device detection.");
                exit(-1);
            }
            snprintf(device, 256, "/dev/%s", currentPartition);
            debug("Found partition: %s\n", device);
            return device; 
        }
    }
    return "";
}


bool check_partition(char* path) {
    char path_internal[512] = {0};
    strcpy(path_internal, path);
    strcat(path_internal, "/.Dopamine_Rootful/fsPrepared");
    debug("Checking partition at path: %s\n", &path_internal);
    if (access(path_internal, F_OK) == 0) {
        debug("Partition ok\n");
        return true;
    } else {
        debug("Partition corrupted\n");
        return false;
    }
    return true; // ???
}

int prepare_dopamine_partition(char* path, char* volumeNameIn) {
    // path - where to mount, volumeNameIn - name of device to mount
    int ret;
    char device[256] = {0};
    char* ptr = walkPartitions(volumeNameIn);
    if (!ptr || ptr[0] == '\0') {
        printf_error("[-] FAIL: volume %s was not found in /dev\n", volumeNameIn);
        return -1;
    }
    snprintf(device, sizeof(device), "%s", ptr);

    char tempMount[256] = "/var/mnt/";
    strncat(tempMount, volumeNameIn, sizeof(tempMount) - strlen(tempMount) - 1);

    ret = ensure_directory_exists(tempMount);
    if (ret != 0) {
        printf_error("[-] FAIL: could not create %s\n", tempMount);
        return -1;
    }

    debug("preparing partition: %s\n", tempMount);
    debug("going to mount %s device over %s tempdir\n", device, tempMount);

    ret = mount_apfs(tempMount, 0, device);
    debug("tempdir APFS ret: %i\n", ret);
    if (ret != KERN_SUCCESS) {
        printf_error("[-] FAIL: could not mount %s over %s (ret %i)\n", device, tempMount, ret);
        return -1;
    }

    char rootfulDir[512] = {0};
    snprintf(rootfulDir, sizeof(rootfulDir), "%s/.Dopamine_Rootful", tempMount);
    debug(".Dopamine_Rootful at: %s\n", rootfulDir);

    ret = ensure_directory_exists(rootfulDir);
    if (ret != 0) {
        printf_error("[-] FAIL: could not create %s\n", rootfulDir);
        return -1;
    }

    ret = copy_dir_recursive(path, tempMount); // copy all direcory from <path> to tempMount
    debug("copy dir recursive returned %i\n", ret);
    if (ret != 0) {
        printf_error("[-] FAIL: copying %s to %s failed (ret %i)\n", path, tempMount, ret);
        return -1;
    }

    // Mark the volume as prepared only after the copy is complete
    char prepared_flag[512] = {0};
    snprintf(prepared_flag, sizeof(prepared_flag), "%s/fsPrepared", rootfulDir);
    debug("fsPrepared at: %s\n", prepared_flag);

    int fd = open(prepared_flag, O_RDWR | O_CREAT, 0644);
    if (fd < 0) {
        printf_error("[-] FAIL: could not create %s: %s\n", prepared_flag, strerror(errno));
        return -1;
    }
    if (dprintf(fd, "Hello untether") < 0) {
        printf_error("[-] FAIL: could not write %s: %s\n", prepared_flag, strerror(errno));
        close(fd);
        return -1;
    }
    close(fd);

    return 0;
}


int create_apfs_partition(char* path, char* volumeNameIn) {
    // put code in here
    uint64_t credBackup = 0;
    int ret = 0;
    int loopcount = 0;
    char device[256] = {0};
    char* ptr = NULL;
    start:

    if (loopcount > 6) {
        printf_error("[-] FAIL: Something went wrong, deadloop detected\n");
        printf_error("[-] EXITING\n");
        return 1;
    } 
    loopcount++;
    ptr = walkPartitions(volumeNameIn);
    if (ptr) {
        snprintf(device, sizeof(device), "%s", ptr);
    }
    // char->ptr->char wtf

    if (device[0] != '\0') { // did find correct partition
        printf("Mounting %s over %s\n", device, path);

        debug("Going to mount partition %s -> %s path\n", device, path);
        debug("MOUNT!\n");
        ret = mount_apfs(path, MNT_FORCE, device);
        if (ret != KERN_SUCCESS) {
            printf_error("[-] FAIL: mounting %s over %s failed with %i\n", device, path, ret);
            return 1;
        }
        printf("[+] mount_apfs returned %i\n", ret);
        // need to check, if partition has dopamine flags.
        bool is_prepared = check_partition(path);

        if (!is_prepared) {
            printf("Partition invalid, killing it\n");

            debug("Giving kernel privileges\n");
            jbclient_root_steal_ucred(0, &credBackup);
            ret = unmount(path, MNT_FORCE);
            printf("[+] unmount ret %i\n", ret);
            if (ret != 0) {
                jbclient_root_steal_ucred(credBackup, NULL);
                printf_error("[-] FAIL: could not unmount invalid volume from %s\n", path);
                return 1;
            }

            ret = _APFSVolumeDelete(device);
            jbclient_root_steal_ucred(credBackup, NULL);
            debug("Dropping kernel privileges\n");
            printf("[+] volume %s deleted, recreating\n", device);
            goto start;
        }

    } else {
        char* rootDiskDevice = "disk0s1";
        debug("No partition found with name %s -> calling _APFSVolumeCreate\n", volumeNameIn);
        if (@available(iOS 16.0, *)) {
            rootDiskDevice = "disk1";
        }
        debug("rootDiskDevice: %s\n", rootDiskDevice);
        NSDictionary *createDict = @{@"com.apple.apfs.volume.name": [[NSString alloc] initWithUTF8String:volumeNameIn]};

		CFMutableDictionaryRef createDictMut = CFDictionaryCreateMutableCopy(NULL, 0, (__bridge CFDictionaryRef)createDict);

        _APFSVolumeCreate(rootDiskDevice, createDictMut);
        CFRelease(createDictMut);

        ret = prepare_dopamine_partition(path, volumeNameIn);
        if (ret != 0) {
            printf_error("[-] FAIL: preparing %s volume failed, removing it\n", volumeNameIn);
            char tempMount[256] = "/var/mnt/";
            strncat(tempMount, volumeNameIn, sizeof(tempMount) - strlen(tempMount) - 1);
            jbclient_root_steal_ucred(0, &credBackup);
            unmount(tempMount, MNT_FORCE);
            char* createdDevice = walkPartitions(volumeNameIn);
            if (createdDevice && createdDevice[0] != '\0') {
                _APFSVolumeDelete(createdDevice);
            }
            jbclient_root_steal_ucred(credBackup, NULL);
            return 1;
        }
        // 0. At this point we have a new empty APFS device in /dev. The strategy is:
        // 1. Mount it over /var/mnt/<volumeNameIn>
        // 2. Copy all from real <path> to /var/mnt/<volumeNameIn>
        // 3. unmount /var/mnt/<volumeNameIn>
        // 4. mount over real <path>

        // Do it right now
        printf("Partition prepared for %s, unmounting tempdir\n", volumeNameIn);
        char tempMount[256] = "/var/mnt/";
        strcat(tempMount, volumeNameIn);

        debug("Giving kernel privileges\n");
        jbclient_root_steal_ucred(0, &credBackup);
        ret = unmount(tempMount, MNT_FORCE);
        printf("[+] unmount ret %i\n", ret);
        jbclient_root_steal_ucred(credBackup, NULL);
        debug("Dropping kernel privileges\n");
        if (ret != 0) {
            printf_error("[-] FAIL: could not unmount %s\n", tempMount);
            return 1;
        }
        printf("[+] Remounting to real directory.\n");
        goto start;
    }
    return 0;
}

static bool is_mounted_at(const char* path) {
    struct statfs sb;
    if (!path || statfs(path, &sb) != 0) return false;
    return strcmp(sb.f_mntonname, path) == 0;
}

static bool has_rootful_marker(const char* path) {
    char marker[512] = {0};
    if (snprintf(marker, sizeof(marker), "%s/.Dopamine_Rootful", path) >= sizeof(marker)) return false;
    return access(marker, F_OK) == 0;
}

int delete_apfs_volume(char* mountPath, char* volumeNameIn) {
    if (!volumeNameIn || volumeNameIn[0] == '\0') {
        printf_error("[-] FAIL: missing volume name\n");
        return 1;
    }

    uint64_t credBackup = 0;
    char tempMount[256] = "/var/mnt/";
    strncat(tempMount, volumeNameIn, sizeof(tempMount) - strlen(tempMount) - 1);

    char* ptr = walkPartitions(volumeNameIn);
    if (!ptr || ptr[0] == '\0') {
        printf("[-] Volume %s not found, nothing to delete\n", volumeNameIn);
        return 0;
    }
    char device[256] = {0};
    snprintf(device, sizeof(device), "%s", ptr);

    // Only delete volumes that carry the Dopamine rootful marker
    bool owned = false;
    if (mountPath && is_mounted_at(mountPath)) {
        owned = has_rootful_marker(mountPath);
    }
    else if (ensure_directory_exists(tempMount) == 0) {
        if (mount_apfs(tempMount, 0, device) == KERN_SUCCESS) {
            owned = has_rootful_marker(tempMount);
            jbclient_root_steal_ucred(0, &credBackup);
            unmount(tempMount, MNT_FORCE);
            jbclient_root_steal_ucred(credBackup, NULL);
        }
    }

    if (!owned) {
        printf_error("[-] Refusing to delete %s: it does not have the .Dopamine_Rootful marker\n", volumeNameIn);
        return 1;
    }

    // Unmount the overlay from the real path before deleting the volume
    if (mountPath && mountPath[0] != '\0') {
        jbclient_root_steal_ucred(0, &credBackup);
        unmount(mountPath, MNT_FORCE);
        jbclient_root_steal_ucred(credBackup, NULL);
    }

    jbclient_root_steal_ucred(0, &credBackup);
    uint64_t delRet = _APFSVolumeDelete(device);
    jbclient_root_steal_ucred(credBackup, NULL);
    printf("[+] volume %s deleted (ret %llu)\n", volumeNameIn, delRet);
    return 0;
}

int main(int argc, char *argv[]) {
    int ret = 0;
    if (getuid() != 0) {
        printf("FAIL: run as root");
        return -1;
    }

    int calls = initialize_calls();
    debug("Calls initialized ret %i\n", calls);
    
    if (argc < 2) {
        printf_success("Usage:\n");
        printf("  %s create <path> <volName>\n", argv[0]);
        printf("  %s delete <path> <volName>\n", argv[0]);
        return 1;
    }
    
    if (strcmp(argv[1], "create") == 0) {
        if (argc < 3) {
            printf_error("[-] Missing path argument.\n");
            return 1;
        }
        if (argc < 4) {
            printf_error("[-] Missing volume name.\n");
            return 1;
        }
        const char *path = argv[2];
        const char *volumeNameIn = argv[3];
        ret = create_apfs_partition(path, volumeNameIn);
        if (ret == 0) {
            printf_success("[+] APFS partition is now on %s\n", path);
        }
        else {
            printf_error("[-] Failed to mount APFS partition over %s\n", path);
        }
    }
    else if (strcmp(argv[1], "delete") == 0) {
        if (argc < 4) {
            printf_error("[-] Missing path or volume name.\n");
            return 1;
        }
        ret = delete_apfs_volume(argv[2], argv[3]);
        if (ret == 0) {
            printf_success("[+] Volume %s removed\n", argv[3]);
        }
        else {
            printf_error("[-] Failed to remove volume %s\n", argv[3]);
        }
    }
    else {
        printf_error("[-] Unknown command.\n");
    }

    return ret;
}