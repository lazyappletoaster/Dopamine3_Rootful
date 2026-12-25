//
//  Bootstrapper.m
//  Dopamine
//
//  Created by Lars Fröder on 09.01.24.
//

#import "DOBootstrapper.h"
#import "DOBootstrapper+zstd.h"
#import "DOEnvironmentManager.h"
#import "DOUIManager.h"
#import <libjailbreak/info.h>
#import <libjailbreak/util.h>
#import <libjailbreak/jbclient_xpc.h>
#import <sys/mount.h>
#import <dlfcn.h>
#import <sys/stat.h>
#import "NSString+Version.h"

#define LIBKRW_DOPAMINE_BUNDLED_VERSION @"2.0.3"
#define LIBROOT_DOPAMINE_BUNDLED_VERSION @"1.0.1"
#define BASEBIN_LINK_BUNDLED_VERSION @"1.0.0"
#define LAUNCHCTL_BUNDLED_VERSION @"1:1.2.0"

static NSDictionary *gBundledPackages = @{
    @"libkrw0-dopamine" : LIBKRW_DOPAMINE_BUNDLED_VERSION,
    @"libroot-dopamine" : LIBROOT_DOPAMINE_BUNDLED_VERSION,
    @"dopamine-basebin-link" : BASEBIN_LINK_BUNDLED_VERSION,
    @"launchctl" : LAUNCHCTL_BUNDLED_VERSION,
};

struct hfs_mount_args {
    char    *fspec;
    uid_t    hfs_uid;        /* uid that owns hfs files (standard HFS only) */
    gid_t    hfs_gid;        /* gid that owns hfs files (standard HFS only) */
    mode_t    hfs_mask;        /* mask to be applied for hfs perms  (standard HFS only) */
    uint32_t hfs_encoding;        /* encoding for this volume (standard HFS only) */
    struct    timezone hfs_timezone;    /* user time zone info (standard HFS only) */
    int        flags;            /* mounting flags, see below */
    int     journal_tbuffer_size;   /* size in bytes of the journal transaction buffer */
    int        journal_flags;          /* flags to pass to journal_open/create */
    int        journal_disable;        /* don't use journaling (potentially dangerous) */
};

NSString *const bootstrapErrorDomain = @"BootstrapErrorDomain";

// Rootful file paths
//
// In this rootful layout /var/jb is a symlink to / and JBROOT_PATH points into
// /private/preboot/<boot>/dopamine-<random>/procursus, where basebin lives. The bootstrap
// itself lives on the bootstrapfs overlay volumes mounted over /usr, /Library, /private/etc,
// /sbin and /bin, so bootstrap files must be accessed with their real root paths and never
// through JBROOT_PATH.
static NSString *const kRootfulDpkgPath = @"/usr/bin/dpkg";
static NSString *const kRootfulShellPath = @"/bin/sh";
static NSString *const kRootfulPrepBootstrapPath = @"/usr/libexec/prep_bootstrap.sh";
static NSString *const kRootfulInstalledMarkerPath = @"/Library/.installed_dopamine";

// Rootful bootstrap setup
//
// The bootstrap content must never be written to the system volume (/) itself, as that would
// break the Signed System Volume seal. bootstrapfs solves this by creating one APFS volume per
// system directory, copying the stock content of that directory onto the new volume and then
// mounting the volume over the original path. Writes into these paths (including the bootstrap)
// then land on the new volume while the sealed system volume stays untouched.
static NSArray<NSArray<NSString *> *> *rootfulOverlaySpecs(void)
{
    static NSArray<NSArray<NSString *> *> *specs = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // { mount path, APFS volume name }
        specs = @[
            @[ @"/usr", @"Usr" ],
            @[ @"/Library", @"Library" ],
            @[ @"/Applications", @"Applications" ],
            @[ @"/private/etc", @"Etc" ],
            @[ @"/sbin", @"Sbin" ],
            @[ @"/bin", @"Bin" ],
        ];
    });
    return specs;
}

@interface DOBootstrapper ()
- (BOOL)deleteOverlayVolumeAtPath:(NSString *)mountPath volumeName:(NSString *)volumeName;
- (NSError *)copyMissingItemAtPath:(NSString *)srcPath toPath:(NSString *)dstPath;
- (NSError *)copyMissingPrivateVarBootstrapFromPath:(NSString *)varSrcPath;
@end

@implementation DOBootstrapper

- (instancetype)init
{
    self = [super init];
    if (self) {
        _createdOverlays = [NSMutableArray array];
        /*NSURLSessionConfiguration *config = [NSURLSessionConfiguration backgroundSessionConfigurationWithIdentifier:@"com.opa334.bootstrapper.background-session"];
        _urlSession = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:nil];*/
    }
    return self;
}

- (NSError *)extractTar:(NSString *)tarPath toPath:(NSString *)destinationPath
{
    int r = libarchive_unarchive(tarPath.fileSystemRepresentation, destinationPath.fileSystemRepresentation);
    if (r != 0) {
        return [NSError errorWithDomain:bootstrapErrorDomain code:BootstrapErrorCodeFailedExtracting userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"libarchive returned %d", r]}];
    }
    return nil;
}

- (BOOL)deleteSymlinkAtPath:(NSString *)path error:(NSError **)error
{
    NSDictionary<NSFileAttributeKey, id> *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:error];
    if (!attributes) return YES;
    if (attributes[NSFileType] == NSFileTypeSymbolicLink) {
        return [[NSFileManager defaultManager] removeItemAtPath:path error:error];
    }
    return NO;
}

- (BOOL)fileOrSymlinkExistsAtPath:(NSString *)path
{
    if ([[NSFileManager defaultManager] fileExistsAtPath:path]) return YES;
    
    NSDictionary<NSFileAttributeKey, id> *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    if (attributes) {
        if (attributes[NSFileType] == NSFileTypeSymbolicLink) {
            return YES;
        }
    }
    
    return NO;
}

- (NSError *)createSymlinkAtPath:(NSString *)path toPath:(NSString *)destinationPath createIntermediateDirectories:(BOOL)createIntermediate
{
    NSError *error;
    NSString *parentPath = [path stringByDeletingLastPathComponent];
    if (![[NSFileManager defaultManager] fileExistsAtPath:parentPath]) {
        if (!createIntermediate) return [NSError errorWithDomain:bootstrapErrorDomain code:-1 userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"Failed create %@->%@ symlink: Parent dir does not exists", path, destinationPath]}];
        if (![[NSFileManager defaultManager] createDirectoryAtPath:parentPath withIntermediateDirectories:YES attributes:nil error:&error]) return error;
    }
    
    [[NSFileManager defaultManager] createSymbolicLinkAtPath:path withDestinationPath:destinationPath error:&error];
    return error;
}

- (BOOL)isPrivatePrebootMountedWritable
{
    struct statfs ppStfs;
    statfs([[DOEnvironmentManager sharedManager] privatePrebootPath].fileSystemRepresentation, &ppStfs);
    return !(ppStfs.f_flags & MNT_RDONLY);
}

- (int)remountPrivatePrebootWritable:(BOOL)writable
{
    const char *ppPath = [[DOEnvironmentManager sharedManager] privatePrebootPath].fileSystemRepresentation;

    struct statfs ppStfs;
    int r = statfs(ppPath, &ppStfs);
    if (r != 0) return r;
    
    uint32_t flags = MNT_UPDATE;
    if (!writable) {
        flags |= MNT_RDONLY;
    }
    struct hfs_mount_args mntargs =
    {
        .fspec = ppStfs.f_mntfromname,
        .hfs_mask = 0,
    };
    return mount("apfs", ppPath, flags, &mntargs);
}

- (NSError *)ensurePrivatePrebootIsWritable
{
    if (![self isPrivatePrebootMountedWritable]) {
        int r = [self remountPrivatePrebootWritable:YES];
        if (r != 0) {
            return [NSError errorWithDomain:bootstrapErrorDomain code:BootstrapErrorCodeFailedRemount userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"Remounting /private/preboot as writable failed with error: %s", strerror(errno)]}];
        }
    }
    return nil;
}

- (void)fixupPathPermissions
{
    // Ensure the following paths are owned by root:wheel and have permissions of 755:
    // /private
    // /private/preboot
    // /private/preboot/UUID
    // /private/preboot/UUID/dopamine-<UUID>
    // /private/preboot/UUID/dopamine-<UUID>/procursus

    NSString *tmpPath = JBROOT_PATH(@"/");
    while (![tmpPath isEqualToString:@"/"]) {
        struct stat s;
        stat(tmpPath.fileSystemRepresentation, &s);
        if (s.st_uid != 0 || s.st_gid != 0) {
            chown(tmpPath.fileSystemRepresentation, 0, 0);
        }
        if ((s.st_mode & S_IRWXU) != 0755) {
            chmod(tmpPath.fileSystemRepresentation, 0755);
        }
        tmpPath = [tmpPath stringByDeletingLastPathComponent];
    }
}

- (void)patchBasebinDaemonPlist:(NSString *)plistPath
{
    NSMutableDictionary *plistDict = [NSMutableDictionary dictionaryWithContentsOfFile:plistPath];
    if (plistDict) {
        bool madeChanges = NO;
        NSMutableArray *programArguments = ((NSArray *)plistDict[@"ProgramArguments"]).mutableCopy;
        for (NSString *argument in [programArguments reverseObjectEnumerator]) {
            if ([argument containsString:@"@JBROOT@"]) {
                programArguments[[programArguments indexOfObject:argument]] = [argument stringByReplacingOccurrencesOfString:@"@JBROOT@" withString:JBROOT_PATH(@"/")];
                madeChanges = YES;
            }
        }
        if (madeChanges) {
            plistDict[@"ProgramArguments"] = programArguments.copy;
            [plistDict writeToFile:plistPath atomically:NO];
        }
    }
}

- (void)patchBasebinDaemonPlists
{
    NSURL *basebinDaemonsURL = [NSURL fileURLWithPath:JBROOT_PATH(@"/basebin/LaunchDaemons")];
    for (NSURL *basebinDaemonURL in [[NSFileManager defaultManager] contentsOfDirectoryAtURL:basebinDaemonsURL includingPropertiesForKeys:nil options:0 error:nil]) {
        [self patchBasebinDaemonPlist:basebinDaemonURL.path];
    }
}

- (NSString *)bootstrapVersion
{
    uint64_t cfver = (((uint64_t)kCFCoreFoundationVersionNumber / 100) * 100);
    // 2000 is the newest available rootful bootstrap; use it for iOS 17 and newer, including iOS 26
    if (cfver >= 2000) {
        return @"2000";
    }
    return [NSString stringWithFormat:@"%llu", cfver];
}

- (NSURL *)bootstrapURL
{
    return [NSURL URLWithString:[NSString stringWithFormat:@"https://apt.procurs.us/bootstraps/%@/bootstrap-ssh-iphoneos-arm64.tar.zst", [self bootstrapVersion]]];
}

/*- (void)downloadBootstrapWithCompletion:(void (^)(NSString *path, NSError *error))completion
{
    NSURL *bootstrapURL = [self bootstrapURL];
    if (!bootstrapURL) {
        completion(nil, [NSError errorWithDomain:bootstrapErrorDomain code:BootstrapErrorCodeFailedToGetURL userInfo:@{NSLocalizedDescriptionKey : @"Failed to obtain bootstrap URL"}]);
        return;
    }
    
    _downloadCompletionBlock = ^(NSURL * _Nullable location, NSError * _Nullable error) {
        NSError *ourError;
        if (error) {
            ourError = [NSError errorWithDomain:bootstrapErrorDomain code:BootstrapErrorCodeFailedToDownload userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"Failed to download bootstrap: %@", error.localizedDescription]}];
        }
        completion(location.path, ourError);
    };
    
    _bootstrapDownloadTask = [_urlSession downloadTaskWithURL:bootstrapURL];
    [_bootstrapDownloadTask resume];
}*/

- (BOOL)isRootfulOverlayMountedAtPath:(NSString *)path
{
    struct statfs fsb;
    if (statfs(path.fileSystemRepresentation, &fsb) != 0) return NO;
    return strcmp(fsb.f_mntonname, path.fileSystemRepresentation) == 0;
}

- (NSError *)prepareRootfulOverlayMounts
{
    NSString *bootstrapfsPath = JBROOT_PATH(@"/basebin/bootstrapfs");
    if (![[NSFileManager defaultManager] fileExistsAtPath:bootstrapfsPath]) {
        return [NSError errorWithDomain:bootstrapErrorDomain code:BootstrapErrorCodeFailedRootfulBootstrap userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"bootstrapfs is missing at %@", bootstrapfsPath]}];
    }

    for (NSArray *spec in rootfulOverlaySpecs()) {
        NSString *mountPath = (NSString *)spec[0];
        NSString *volumeName = (NSString *)spec[1];

        // Already mounted (e.g. jailbreaking a second time without a full reboot), nothing to do
        if ([self isRootfulOverlayMountedAtPath:mountPath]) continue;

        [[DOUIManager sharedInstance] sendLog:[NSString stringWithFormat:@"Mounting %@ Volume", volumeName] debug:YES];

        // bootstrapfs create <path> <volName>
        int r = exec_cmd(bootstrapfsPath.fileSystemRepresentation, "create", mountPath.fileSystemRepresentation, volumeName.fileSystemRepresentation, NULL);
        if (r != 0 || ![self isRootfulOverlayMountedAtPath:mountPath]) {
            return [NSError errorWithDomain:bootstrapErrorDomain code:BootstrapErrorCodeFailedRootfulBootstrap userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"bootstrapfs failed to mount the %@ volume over %@ (returned %d)", volumeName, mountPath, r]}];
        }

        // Remember what this run created so that a later failure can roll it back
        [_createdOverlays addObject:spec];
    }

    return nil;
}

- (BOOL)deleteOverlayVolumeAtPath:(NSString *)mountPath volumeName:(NSString *)volumeName
{
    NSString *bootstrapfsPath = JBROOT_PATH(@"/basebin/bootstrapfs");
    if (![[NSFileManager defaultManager] fileExistsAtPath:bootstrapfsPath]) return NO;

    [[DOUIManager sharedInstance] sendLog:[NSString stringWithFormat:@"Removing %@ Volume", volumeName] debug:YES];

    // bootstrapfs delete <path> <volName>
    int r = exec_cmd(bootstrapfsPath.fileSystemRepresentation, "delete", mountPath.fileSystemRepresentation, volumeName.fileSystemRepresentation, NULL);
    if (r != 0) {
        [[DOUIManager sharedInstance] sendLog:[NSString stringWithFormat:@"Failed to remove the %@ volume (returned %d)", volumeName, r] debug:NO];
        return NO;
    }
    return YES;
}

- (NSError *)rollbackRootfulBootstrap
{
    NSError *error = [self ensurePrivatePrebootIsWritable];
    if (error) return error;

    // Remove only the overlay volumes that this run created
    for (NSArray *spec in _createdOverlays) {
        [self deleteOverlayVolumeAtPath:(NSString *)spec[0] volumeName:(NSString *)spec[1]];
    }
    [_createdOverlays removeAllObjects];

    // Remove /var/jb and the partial bootstrap root when no installed bootstrap exists
    if (![[NSFileManager defaultManager] fileExistsAtPath:kRootfulInstalledMarkerPath]) {
        [[NSFileManager defaultManager] removeItemAtPath:@"/var/jb" error:nil];
        char *rootPath = gSystemInfo.jailbreakInfo.rootPath;
        if (rootPath) {
            NSString *path = [[NSString stringWithUTF8String:rootPath] stringByDeletingLastPathComponent];
            [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        }
    }

    return nil;
}

- (NSError *)mergeItemAtPath:(NSString *)srcPath intoPath:(NSString *)dstPath
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *error = nil;

    NSDictionary<NSFileAttributeKey, id> *srcAttributes = [fm attributesOfItemAtPath:srcPath error:nil];
    if (!srcAttributes) return nil;
    BOOL srcIsDirectory = [srcAttributes[NSFileType] isEqualToString:NSFileTypeDirectory];

    NSDictionary<NSFileAttributeKey, id> *dstAttributes = [fm attributesOfItemAtPath:dstPath error:nil];
    BOOL dstExists = (dstAttributes != nil);
    BOOL dstIsDirectory = [dstAttributes[NSFileType] isEqualToString:NSFileTypeDirectory];

    if (srcIsDirectory && dstExists && dstIsDirectory) {
        NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:srcPath error:&error];
        if (!items) return error;
        for (NSString *item in items) {
            error = [self mergeItemAtPath:[srcPath stringByAppendingPathComponent:item] intoPath:[dstPath stringByAppendingPathComponent:item]];
            if (error) return error;
        }
        return nil;
    }

    // Files, symlinks and directories that do not exist yet replace what is there
    if (dstExists) {
        if (![fm removeItemAtPath:dstPath error:&error]) return error;
    }
    if (![fm copyItemAtPath:srcPath toPath:dstPath error:&error]) return error;
    return nil;
}

- (NSError *)copyMissingItemAtPath:(NSString *)srcPath toPath:(NSString *)dstPath
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *error = nil;

    // attributesOfItemAtPath does not follow a final symlink, so a symlink is never treated
    // as a directory or file here.
    NSDictionary<NSFileAttributeKey, id> *srcAttributes = [fm attributesOfItemAtPath:srcPath error:nil];
    if (!srcAttributes) return nil;
    NSString *srcType = srcAttributes[NSFileType];

    NSDictionary<NSFileAttributeKey, id> *dstAttributes = [fm attributesOfItemAtPath:dstPath error:nil];
    if ([srcType isEqualToString:NSFileTypeDirectory]) {
        if (!dstAttributes) {
            NSDictionary<NSFileAttributeKey, id> *dirAttributes = @{
                NSFilePosixPermissions : @0755,
                NSFileOwnerAccountID : @0,
                NSFileGroupOwnerAccountID : @0,
            };
            if (![fm createDirectoryAtPath:dstPath withIntermediateDirectories:YES attributes:dirAttributes error:&error]) return error;
        }
        else if (![dstAttributes[NSFileType] isEqualToString:NSFileTypeDirectory]) {
            // Never recurse into a symlink or file that already exists at the destination
            return nil;
        }
        NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:srcPath error:&error];
        if (!items) return error;
        for (NSString *item in items) {
            error = [self copyMissingItemAtPath:[srcPath stringByAppendingPathComponent:item] toPath:[dstPath stringByAppendingPathComponent:item]];
            if (error) return error;
        }
        return nil;
    }

    // Never replace anything that already exists on the data partition
    if (dstAttributes) return nil;

    if ([srcType isEqualToString:NSFileTypeSymbolicLink]) {
        NSString *target = [fm destinationOfSymbolicLinkAtPath:srcPath error:&error];
        if (!target) return error;
        if (![fm createSymbolicLinkAtPath:dstPath withDestinationPath:target error:&error]) return error;
        return nil;
    }

    // Only copy regular files; skip devices, sockets and anything else
    if (![srcType isEqualToString:NSFileTypeRegular]) return nil;

    if (![fm copyItemAtPath:srcPath toPath:dstPath error:&error]) return error;
    return nil;
}

- (NSError *)copyMissingPrivateVarBootstrapFromPath:(NSString *)varSrcPath
{
    // /private/var is the live data partition. Only copy the bootstrap directories that
    // dpkg and apt need. Never copy other entries (mobile, containers, keybags, ...) even
    // if a future bootstrap archive contains them.
    NSArray<NSString *> *allowedItems = @[ @"lib", @"cache", @"log" ];
    for (NSString *item in allowedItems) {
        NSError *error = [self copyMissingItemAtPath:[varSrcPath stringByAppendingPathComponent:item]
                                              toPath:[@"/private/var" stringByAppendingPathComponent:item]];
        if (error) return error;
    }
    return nil;
}

- (NSError *)installRootfulBootstrapAtPath:(NSString *)path
{
    NSString *bootstrapTar = [@"/var/tmp" stringByAppendingPathComponent:@"bootstrap.tar"];
    NSError *error = [self decompressZstd:path toTar:bootstrapTar];
    if (error) return error;

    NSString *stagingPath = [@"/var/tmp" stringByAppendingPathComponent:[NSString stringWithFormat:@"dopamine-bootstrap-%@", [NSUUID UUID].UUIDString]];
    error = [self extractTar:bootstrapTar toPath:stagingPath];
    [[NSFileManager defaultManager] removeItemAtPath:bootstrapTar error:nil];
    if (error) {
        [[NSFileManager defaultManager] removeItemAtPath:stagingPath error:nil];
        return error;
    }

    // Only copy these paths out of the archive, they all resolve into a bootstrapfs overlay
    // volume mounted over the read-only system volume. Everything else is deliberately skipped
    // so that nothing can ever be written to the sealed system volume.
    NSArray<NSString *> *overlayEntries = @[ @"usr", @"Library", @"Applications", @"sbin", @"bin", @"private/etc" ];
    for (NSString *entry in overlayEntries) {
        NSString *srcPath = [stagingPath stringByAppendingPathComponent:entry];
        if (![[NSFileManager defaultManager] attributesOfItemAtPath:srcPath error:nil]) continue;

        NSString *dstPath = [@"/" stringByAppendingPathComponent:entry];
        if (![self isRootfulOverlayMountedAtPath:dstPath]) {
            error = [NSError errorWithDomain:bootstrapErrorDomain code:BootstrapErrorCodeFailedRootfulBootstrap userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"Refusing to install %@: no bootstrapfs volume is mounted over %@", entry, dstPath]}];
            break;
        }

        error = [self mergeItemAtPath:srcPath intoPath:dstPath];
        if (error) break;
    }

    // /private/var is on the data partition. Copy the bootstrap state that is still missing
    // (the /var/lib/dpkg symlink, apt lists and cache, logs) without touching existing files.
    if (!error) {
        NSString *varSrcPath = [stagingPath stringByAppendingPathComponent:@"private/var"];
        if ([[NSFileManager defaultManager] attributesOfItemAtPath:varSrcPath error:nil]) {
            error = [self copyMissingPrivateVarBootstrapFromPath:varSrcPath];
        }
    }

    // The bootstrap script cannot live in / because / is read only, put it on the /usr overlay
    // volume instead of the preboot basebin root that JBROOT_PATH points to.
    if (!error) {
        NSString *prepSrcPath = [stagingPath stringByAppendingPathComponent:@"prep_bootstrap.sh"];
        if ([[NSFileManager defaultManager] attributesOfItemAtPath:prepSrcPath error:nil]) {
            NSString *prepDstPath = kRootfulPrepBootstrapPath;
            [[NSFileManager defaultManager] createDirectoryAtPath:[prepDstPath stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
            [[NSFileManager defaultManager] removeItemAtPath:prepDstPath error:nil];
            if (![[NSFileManager defaultManager] copyItemAtPath:prepSrcPath toPath:prepDstPath error:&error]) {
                error = [NSError errorWithDomain:bootstrapErrorDomain code:BootstrapErrorCodeFailedRootfulBootstrap userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"Failed to install prep_bootstrap.sh: %@", error.localizedDescription]}];
            }
        }
    }

    [[NSFileManager defaultManager] removeItemAtPath:stagingPath error:nil];
    if (error) return error;

    // Keep the installed marker on the /Library overlay volume. It is removed together with
    // the overlay volumes when the jailbreak is removed.
    [[NSFileManager defaultManager] createDirectoryAtPath:[kRootfulInstalledMarkerPath stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
    if (![[NSData data] writeToFile:kRootfulInstalledMarkerPath atomically:YES]) {
        return [NSError errorWithDomain:bootstrapErrorDomain code:BootstrapErrorCodeFailedRootfulBootstrap userInfo:@{NSLocalizedDescriptionKey : @"Failed to write the .installed_dopamine marker"}];
    }
    return nil;
}

- (void)applyRootfulBootstrapDefaults
{
    NSFileManager *fm = [NSFileManager defaultManager];

    // Default APT sources go onto the /private/etc overlay volume
    if ([self isRootfulOverlayMountedAtPath:@"/private/etc"]) {
        NSString *sourcesDirectory = @"/etc/apt/sources.list.d";
        [fm createDirectoryAtPath:sourcesDirectory withIntermediateDirectories:YES attributes:nil error:nil];

        NSString *defaultSources = @"Types: deb\n"
            @"URIs: https://repo.chariz.com/\n"
            @"Suites: ./\n"
            @"Components:\n"
            @"\n"
            @"Types: deb\n"
            @"URIs: https://havoc.app/\n"
            @"Suites: ./\n"
            @"Components:\n"
            @"\n"
            @"Types: deb\n"
            @"URIs: http://apt.thebigboss.org/repofiles/cydia/\n"
            @"Suites: stable\n"
            @"Components: main\n"
            @"\n"
            @"Types: deb\n"
            @"URIs: https://ellekit.space/\n"
            @"Suites: ./\n"
            @"Components:\n";
        [defaultSources writeToFile:[sourcesDirectory stringByAppendingPathComponent:@"default.sources"] atomically:NO encoding:NSUTF8StringEncoding error:nil];
    }

    // /var/mobile is on the data partition, it is not part of the SSV and always writable
    NSString *mobilePreferencesPath = @"/var/mobile/Library/Preferences";
    if (![fm fileExistsAtPath:mobilePreferencesPath]) {
        NSDictionary<NSFileAttributeKey, id> *attributes = @{
            NSFilePosixPermissions : @0755,
            NSFileOwnerAccountID : @501,
            NSFileGroupOwnerAccountID : @501,
        };
        [fm createDirectoryAtPath:mobilePreferencesPath withIntermediateDirectories:YES attributes:attributes error:nil];
    }
}

- (NSError *)prepareRootfulBootstrap
{
    NSError *error = [self prepareRootfulOverlayMounts];
    if (error) return error;

    if (![[NSFileManager defaultManager] fileExistsAtPath:kRootfulInstalledMarkerPath]) {
        [[DOUIManager sharedInstance] sendLog:@"Extracting Bootstrap" debug:NO];

        NSString *bundleBootstrapPath = [NSString stringWithFormat:@"%@/bootstrap_%@.tar.zst", [NSBundle mainBundle].bundlePath, [self bootstrapVersion]];
        if (![[NSFileManager defaultManager] fileExistsAtPath:bundleBootstrapPath]) {
            return [NSError errorWithDomain:bootstrapErrorDomain code:BootstrapErrorCodeFailedRootfulBootstrap userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"No rootful bootstrap for this iOS version: %@ is missing from the app bundle", bundleBootstrapPath.lastPathComponent]}];
        }
        error = [self installRootfulBootstrapAtPath:bundleBootstrapPath];
        if (error) return error;
    }

    [self applyRootfulBootstrapDefaults];
    return nil;
}

- (NSError *)updateVarJbSymlink
{
    // Remove /var/jb as it might be wrong
    NSError *error;
    if (![self deleteSymlinkAtPath:@"/var/jb" error:&error]) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:@"/var/jb"]) {
            if (![[NSFileManager defaultManager] removeItemAtPath:@"/var/jb" error:&error]) {
                return [NSError errorWithDomain:bootstrapErrorDomain code:BootstrapErrorCodeFailedReplacing userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"Removing /var/jb directory failed with error: %@", error]}];
            }
        }
        else {
            return [NSError errorWithDomain:bootstrapErrorDomain code:BootstrapErrorCodeFailedReplacing userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"Removing /var/jb symlink failed with error: %@", error]}];
        }
    }
    return [self createSymlinkAtPath:@"/var/jb" toPath:@"/" createIntermediateDirectories:YES];;

    // return [self createSymlinkAtPath:@"/var/jb" toPath:JBROOT_PATH(@"/") createIntermediateDirectories:YES];;
}

- (void)prepareBootstrapWithCompletion:(void (^)(NSError *))completion
{
    [[DOUIManager sharedInstance] sendLog:@"Updating BaseBin" debug:NO];

    // Ensure /private/preboot is mounted writable (Not writable by default on iOS <=15)
    NSError *error = [self ensurePrivatePrebootIsWritable];
    if (error) {
        completion(error);
        return;
    }
    
    [self fixupPathPermissions];
    
    // Clean up xinaA15 v1 leftovers if desired
    if (![[NSFileManager defaultManager] fileExistsAtPath:@"/var/.keep_symlinks"]) {
        NSArray *xinaLeftoverSymlinks = @[
            @"/var/alternatives",
            @"/var/ap",
            @"/var/apt",
            @"/var/bin",
            @"/var/bzip2",
            @"/var/cache",
            @"/var/dpkg",
            @"/var/etc",
            @"/var/gzip",
            @"/var/lib",
            @"/var/Lib",
            @"/var/libexec",
            @"/var/Library",
            @"/var/LIY",
            @"/var/Liy",
            @"/var/local",
            @"/var/newuser",
            @"/var/profile",
            @"/var/sbin",
            @"/var/suid_profile",
            @"/var/sh",
            @"/var/sy",
            @"/var/share",
            @"/var/ssh",
            @"/var/sudo_logsrvd.conf",
            @"/var/suid_profile",
            @"/var/sy",
            @"/var/usr",
            @"/var/zlogin",
            @"/var/zlogout",
            @"/var/zprofile",
            @"/var/zshenv",
            @"/var/zshrc",
            @"/var/log/dpkg",
            @"/var/log/apt",
        ];
        NSArray *xinaLeftoverFiles = @[
            @"/var/lib",
            @"/var/master.passwd"
        ];
        
        // for (NSString *xinaLeftoverSymlink in xinaLeftoverSymlinks) {
        //     [self deleteSymlinkAtPath:xinaLeftoverSymlink error:nil];
        // }
        
        // for (NSString *xinaLeftoverFile in xinaLeftoverFiles) {
        //     if ([[NSFileManager defaultManager] fileExistsAtPath:xinaLeftoverFile]) {
        //         [[NSFileManager defaultManager] removeItemAtPath:xinaLeftoverFile error:nil];
        //     }
        // }
    }
    
    NSString *basebinPath = JBROOT_PATH(@"/basebin");
    NSString *installedPath = kRootfulInstalledMarkerPath;
    error = [self updateVarJbSymlink];
    if (error) {
        completion(error);
        return;
    }
    
    if ([[NSFileManager defaultManager] fileExistsAtPath:basebinPath]) {
        if (![[NSFileManager defaultManager] removeItemAtPath:basebinPath error:&error]) {
            BOOL recovered = NO;

            NSString *corruptedFilePath = JBROOT_PATH(@"/basebin/gen/dyld.old");
            if ([[NSFileManager defaultManager] fileExistsAtPath:corruptedFilePath]) {
                if (![[NSFileManager defaultManager] removeItemAtPath:corruptedFilePath error:nil]) {
                    // Try to recover from file system corruption
                    // In Dopamine 3.0 - 3.0.6 there was an OOB kwritebuf in jbupdate that could cause a panic
                    // This would sometimes leave /var/jb/basebin/gen/dyld.old behind in a corrupted state
                    // We cannot delete this file unfortunately, but we can move it

                    NSString *activePrebootPath = [[DOEnvironmentManager sharedManager] activePrebootPath];

                    NSString *characterSet = @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
                    NSUInteger stringLen = 6;
                    NSMutableString *randomString = [NSMutableString stringWithCapacity:stringLen];
                    for (NSUInteger i = 0; i < stringLen; i++) {
                        NSUInteger randomIndex = arc4random_uniform((uint32_t)[characterSet length]);
                        unichar randomCharacter = [characterSet characterAtIndex:randomIndex];
                        [randomString appendFormat:@"%C", randomCharacter];
                    }

                    NSString *orphanedName = [NSString stringWithFormat:@"orphaned-%@", randomString];
                    NSString *orphanedPath = [activePrebootPath stringByAppendingPathComponent:orphanedName];
                    [[NSFileManager defaultManager] moveItemAtPath:corruptedFilePath toPath:orphanedPath error:nil];

                    if ([[NSFileManager defaultManager] removeItemAtPath:basebinPath error:&error]) {
                        // If now that the file is moved, we can remove the basebin dir, consider the issue solved
                        recovered = YES;
                        error = nil;
                    }
                }
            }

            if (!recovered) {
                completion([NSError errorWithDomain:bootstrapErrorDomain code:BootstrapErrorCodeFailedExtracting userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"Failed deleting existing basebin file with error: %@", error.localizedDescription]}]);
                return;
            }
        }
    }
    error = [self extractTar:[[NSBundle mainBundle].bundlePath stringByAppendingPathComponent:@"basebin.tar"] toPath:JBROOT_PATH(@"/")];
    if (error) {
        completion(error);
        return;
    }
    [self patchBasebinDaemonPlists];
    
    void (^bootstrapFinishedCompletion)(NSError *) = ^(NSError *error){
        if (error) {
            completion(error);
            return;
        }

        // APT sources on /etc and the /var/mobile preferences directory are created by
        // applyRootfulBootstrapDefaults once the bootstrapfs overlay volumes are mounted.
        JBFixMobilePermissions();

        completion(nil);
    };
    
    
    BOOL needsBootstrap = ![[NSFileManager defaultManager] fileExistsAtPath:installedPath];
    if (needsBootstrap) {
        // First, wipe any existing content that's not basebin
        for (NSURL *subItemURL in [[NSFileManager defaultManager] contentsOfDirectoryAtURL:[NSURL fileURLWithPath:JBROOT_PATH(@"/")] includingPropertiesForKeys:nil options:0 error:nil]) {
            if (![subItemURL.lastPathComponent isEqualToString:@"basebin"]) {
                [[NSFileManager defaultManager] removeItemAtURL:subItemURL error:nil];
            }
        }
        
        /*void (^bootstrapDownloadCompletion)(NSString *, NSError *) = ^(NSString *path, NSError *error) {
            if (error) {
                completion(error);
                return;
            }
            [self extractBootstrap:path withCompletion:bootstrapFinishedCompletion];
        };*/
        
        // The bootstrap itself is installed by prepareRootfulBootstrap once the launchd hook is up,
        // because bootstrapfs needs the jbserver to create and mount the overlay volumes.
        bootstrapFinishedCompletion(nil);

        /*NSString *documentsCandidate = @"/var/mobile/Documents/bootstrap.tar.zstd";
        NSString *bundleCandidate = [[NSBundle mainBundle].bundlePath stringByAppendingPathComponent:@"bootstrap.tar.zstd"];
        // Check if the user provided a bootstrap
        if ([[NSFileManager defaultManager] fileExistsAtPath:documentsCandidate]) {
            bootstrapDownloadCompletion(documentsCandidate, nil);
        }
        else if ([[NSFileManager defaultManager] fileExistsAtPath:bundleCandidate]) {
            bootstrapDownloadCompletion(bundleCandidate, nil);
        }
        else {
            [[DOUIManager sharedInstance] sendLog:@"Downloading Bootstrap" debug:NO];
            [self downloadBootstrapWithCompletion:bootstrapDownloadCompletion];
        }*/
    }
    else {
        bootstrapFinishedCompletion(nil);
    }
}

- (int)installPackage:(NSString *)packagePath
{
    if (![[NSFileManager defaultManager] fileExistsAtPath:packagePath]) return -1;
    if (getuid() == 0) {
        // Rootful jailbreaks keep dpkg on the /usr overlay volume, not in JBROOT_PATH
        if (access(kRootfulDpkgPath.fileSystemRepresentation, X_OK) != 0) return -1;
        return exec_cmd_trusted(kRootfulDpkgPath.fileSystemRepresentation, "-i", packagePath.fileSystemRepresentation, NULL);
    }
    else {
        // idk why but waitpid sometimes fails and this returns -1, so we just ignore the return value
        exec_cmd(JBROOT_PATH("/basebin/jbctl"), "internal", "install_pkg", packagePath.fileSystemRepresentation, NULL);
        return 0;
    }
}

- (int)uninstallPackageWithIdentifier:(NSString *)identifier
{
    if (getuid() != 0) return -1;
    if (access(kRootfulDpkgPath.fileSystemRepresentation, X_OK) != 0) return -1;
    return exec_cmd_trusted(kRootfulDpkgPath.fileSystemRepresentation, "-r", identifier.UTF8String, NULL);
}

- (NSString *)installedVersionForPackageWithIdentifier:(NSString *)identifier
{
    // /var/lib/dpkg is a symlink to /Library/dpkg on the Library overlay volume
    NSString *dpkgStatus = [NSString stringWithContentsOfFile:@"/var/lib/dpkg/status" encoding:NSUTF8StringEncoding error:nil];
    if (!dpkgStatus) {
        dpkgStatus = [NSString stringWithContentsOfFile:@"/Library/dpkg/status" encoding:NSUTF8StringEncoding error:nil];
    }
    NSString *packageStartLine = [NSString stringWithFormat:@"Package: %@", identifier];
    
    NSArray *packageInfos = [dpkgStatus componentsSeparatedByString:@"\n\n"];
    for (NSString *packageInfo in packageInfos) {
        if ([packageInfo hasPrefix:packageStartLine]) {
            __block NSString *version = nil;
            [packageInfo enumerateLinesUsingBlock:^(NSString * _Nonnull line, BOOL * _Nonnull stop) {
                if ([line hasPrefix:@"Version: "]) {
                    version = [line substringFromIndex:9];
                }
            }];
            return version;
        }
    }
    return nil;
}

- (NSError *)installPackageManagers
{
    NSArray *enabledPackageManagers = [[DOUIManager sharedInstance] enabledPackageManagers];
    for (NSDictionary *packageManagerDict in enabledPackageManagers) {
        NSString *path = [[NSBundle mainBundle].bundlePath stringByAppendingPathComponent:packageManagerDict[@"Package"]];
        NSString *name = packageManagerDict[@"Display Name"];
        int r = [self installPackage:path];
        if (r != 0) {
            return [NSError errorWithDomain:bootstrapErrorDomain code:BootstrapErrorCodeFailedFinalising userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"Failed to install %@: %d\n", name, r]}];
        }
    }
    return nil;
}

- (BOOL)shouldInstallPackage:(NSString *)identifier
{
    NSString *bundledVersion = gBundledPackages[identifier];
    if (!bundledVersion) return NO;
    
    NSString *installedVersion = [self installedVersionForPackageWithIdentifier:identifier];
    if (!installedVersion) return YES;
    
    return [installedVersion numericalVersionRepresentation] < [bundledVersion numericalVersionRepresentation];
}

- (NSError *)finalizeBootstrap
{
    // Initial setup on first jailbreak
    NSString *prepPath = kRootfulPrepBootstrapPath;
    if ([[NSFileManager defaultManager] fileExistsAtPath:prepPath]) {
        [[DOUIManager sharedInstance] sendLog:@"Finalizing Bootstrap" debug:NO];
        if (access(kRootfulShellPath.fileSystemRepresentation, X_OK) != 0) {
            return [NSError errorWithDomain:bootstrapErrorDomain code:BootstrapErrorCodeFailedFinalising userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"The shell %@ is missing", kRootfulShellPath]}];
        }
        int r = exec_cmd_trusted(kRootfulShellPath.fileSystemRepresentation, prepPath.fileSystemRepresentation, NULL);
        if (r != 0) {
            return [NSError errorWithDomain:bootstrapErrorDomain code:BootstrapErrorCodeFailedFinalising userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"prep_bootstrap.sh returned %d\n", r]}];
        }

        // Install the package managers before removing the prep script. If this fails, the
        // prep script stays and the next jailbreak retries the setup.
        NSError *error = [self installPackageManagers];
        if (error) return error;

        // The script only deletes /prep_bootstrap.sh, remove our copy on the /usr overlay too
        [[NSFileManager defaultManager] removeItemAtPath:prepPath error:nil];
    }
    
    BOOL shouldInstallLibroot = [self shouldInstallPackage:@"libroot-dopamine"];
    BOOL shouldInstallLibkrw = [self shouldInstallPackage:@"libkrw0-dopamine"];
    BOOL shouldInstallBasebinLink = [self shouldInstallPackage:@"dopamine-basebin-link"];
    BOOL shouldInstallLaunchctl = NO;
    if (__builtin_available(iOS 19.0, *)) {
        shouldInstallLaunchctl = [self shouldInstallPackage:@"launchctl"];
    }
    
    if (shouldInstallLibroot || shouldInstallLibkrw || shouldInstallBasebinLink || shouldInstallLaunchctl) {
        [[DOUIManager sharedInstance] sendLog:@"Updating Bundled Packages" debug:NO];

        if (shouldInstallLaunchctl) {
            NSString *launchctlPath = [[NSBundle mainBundle].bundlePath stringByAppendingPathComponent:@"launchctl_1_1.2.0_iphoneos-arm64.deb"];
            int r = [self installPackage:launchctlPath];
            if (r != 0) return [NSError errorWithDomain:bootstrapErrorDomain code:BootstrapErrorCodeFailedFinalising userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"Failed to install launchctl: %d\n", r]}];
        }

        if (shouldInstallLibroot) {
            NSString *librootPath = [[NSBundle mainBundle].bundlePath stringByAppendingPathComponent:@"libroot.deb"];
            int r = [self installPackage:librootPath];
            if (r != 0) return [NSError errorWithDomain:bootstrapErrorDomain code:BootstrapErrorCodeFailedFinalising userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"Failed to install libroot: %d\n", r]}];
        }
        
        if (shouldInstallLibkrw) {
            NSString *libkrwPath = [[NSBundle mainBundle].bundlePath stringByAppendingPathComponent:@"libkrw-dopamine.deb"];
            int r = [self installPackage:libkrwPath];
            if (r != 0) return [NSError errorWithDomain:bootstrapErrorDomain code:BootstrapErrorCodeFailedFinalising userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"Failed to install the libkrw plugin: %d\n", r]}];
        }
        
        if (shouldInstallBasebinLink) {
            // Clean symlinks from earlier Dopamine versions
            if ([self fileOrSymlinkExistsAtPath:JBROOT_PATH(@"/usr/bin/opainject")]) {
                [[NSFileManager defaultManager] removeItemAtPath:JBROOT_PATH(@"/usr/bin/opainject") error:nil];
            }
            if ([self fileOrSymlinkExistsAtPath:JBROOT_PATH(@"/usr/bin/jbctl")]) {
                [[NSFileManager defaultManager] removeItemAtPath:JBROOT_PATH(@"/usr/bin/jbctl") error:nil];
            }
            if ([self fileOrSymlinkExistsAtPath:JBROOT_PATH(@"/usr/lib/libjailbreak.dylib")]) {
                [[NSFileManager defaultManager] removeItemAtPath:JBROOT_PATH(@"/usr/lib/libjailbreak.dylib") error:nil];
            }
            if ([self fileOrSymlinkExistsAtPath:JBROOT_PATH(@"/usr/bin/libjailbreak.dylib")]) {
                // Yes this exists >.< was a typo
                [[NSFileManager defaultManager] removeItemAtPath:JBROOT_PATH(@"/usr/bin/libjailbreak.dylib") error:nil];
            }
            
            NSString *basebinLinkPath = [[NSBundle mainBundle].bundlePath stringByAppendingPathComponent:@"basebin-link.deb"];
            int r = [self installPackage:basebinLinkPath];
            if (r != 0) return [NSError errorWithDomain:bootstrapErrorDomain code:BootstrapErrorCodeFailedFinalising userInfo:@{NSLocalizedDescriptionKey : [NSString stringWithFormat:@"Failed to install basebin link: %d\n", r]}];
        }
    }

    return nil;
}

- (NSError *)deleteBootstrap
{
    NSError *error = [self ensurePrivatePrebootIsWritable];
    if (error) return error;

    // Remove the rootful overlay volumes created by bootstrapfs for this jailbreak
    for (NSArray *spec in rootfulOverlaySpecs()) {
        [self deleteOverlayVolumeAtPath:(NSString *)spec[0] volumeName:(NSString *)spec[1]];
    }
    [_createdOverlays removeAllObjects];

    // Remove the jailbreak root and the /var/jb symlink
    NSString *path = [[NSString stringWithUTF8String:gSystemInfo.jailbreakInfo.rootPath] stringByDeletingLastPathComponent];
    if ([[NSFileManager defaultManager] fileExistsAtPath:path]) {
        if (![[NSFileManager defaultManager] removeItemAtPath:path error:&error]) {
            return error;
        }
    }
    [[NSFileManager defaultManager] removeItemAtPath:@"/var/jb" error:nil];
    return nil;
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)downloadTask didWriteData:(int64_t)bytesWritten totalBytesWritten:(int64_t)totalBytesWritten totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite
{
    if (downloadTask == _bootstrapDownloadTask) {
        NSString *sizeString = [NSByteCountFormatter stringFromByteCount:totalBytesWritten countStyle:NSByteCountFormatterCountStyleFile];
        NSString *writtenBytesString = [NSByteCountFormatter stringFromByteCount:totalBytesExpectedToWrite countStyle:NSByteCountFormatterCountStyleFile];
        
        [[DOUIManager sharedInstance] sendLog:[NSString stringWithFormat:@"Downloading Bootstrap (%@/%@)", sizeString, writtenBytesString] debug:NO update:YES];
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error
{
    _downloadCompletionBlock(nil, error);
}

- (void)URLSession:(nonnull NSURLSession *)session downloadTask:(nonnull NSURLSessionDownloadTask *)downloadTask didFinishDownloadingToURL:(nonnull NSURL *)location
{
    _downloadCompletionBlock(location, nil);
}

@end
