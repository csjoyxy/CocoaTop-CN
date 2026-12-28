#import "JBRootLocator.h"
#import "sys/libproc.h"

#include <limits.h>
#include <stdlib.h>
#include <sys/param.h>
#include <unistd.h>

extern int proc_listallpids(void *buffer, int buffersize);

NSErrorDomain const JBRootLocatorErrorDomain = @"com.cocoatop.jbroot.locator";

static NSString *const kJBRootBundleAppsDir = @"/private/var/containers/Bundle/Application";
static NSString *const kJBRootDirPrefix = @".jbroot-";
static NSString *const kJBRootFullPrefix = @"/private/var/containers/Bundle/Application/.jbroot-";

static BOOL jb_is_launchctl_executable(NSString *launchctlPath) {
	if (launchctlPath.length == 0) {
		return NO;
	}
	BOOL isDir = NO;
	if (![[NSFileManager defaultManager] fileExistsAtPath:launchctlPath isDirectory:&isDir] || isDir) {
		return NO;
	}
	return access(launchctlPath.fileSystemRepresentation, X_OK) == 0;
}

static BOOL jb_launch_daemons_dir_exists(NSString *launchDaemonsDir) {
	if (launchDaemonsDir.length == 0) {
		return NO;
	}
	BOOL isDir = NO;
	return [[NSFileManager defaultManager] fileExistsAtPath:launchDaemonsDir isDirectory:&isDir] && isDir;
}

static BOOL jb_path_is_complete_candidate(NSString *jbRootPath) {
	NSString *launchctlPath = [jbRootPath stringByAppendingPathComponent:@"usr/bin/launchctl"];
	NSString *daemonsDir = [jbRootPath stringByAppendingPathComponent:@"Library/LaunchDaemons"];
	return jb_is_launchctl_executable(launchctlPath) && jb_launch_daemons_dir_exists(daemonsDir);
}

static JBRootLocation *jb_build_location(NSString *jbRootPath,
                                         BOOL matchedActiveProcess,
                                         NSString *selectionReason) {
	NSString *normalizedRoot = [JBRootLocator normalizeSystemPath:jbRootPath];
	NSString *launchctlPath = [normalizedRoot stringByAppendingPathComponent:@"usr/bin/launchctl"];
	NSString *daemonsDir = [normalizedRoot stringByAppendingPathComponent:@"Library/LaunchDaemons"];
	BOOL hasExecutableLaunchctl = jb_is_launchctl_executable(launchctlPath);
	BOOL hasDaemonsDir = jb_launch_daemons_dir_exists(daemonsDir);
	return [[JBRootLocation alloc] initWithJBRootPath:normalizedRoot
	                              launchctlExecutable:hasExecutableLaunchctl
	                     launchDaemonsDirectoryExists:hasDaemonsDir
	                             matchedActiveProcess:matchedActiveProcess
	                                  selectionReason:selectionReason];
}

static NSString * _Nullable jb_pick_preferred_from_sorted(NSArray<NSString *> *sortedPaths) {
	if (sortedPaths.count == 0) {
		return nil;
	}
	for (NSString *candidate in sortedPaths) {
		if (jb_path_is_complete_candidate(candidate)) {
			return candidate;
		}
	}
	return sortedPaths.firstObject;
}

static void jb_append_unique_path(NSMutableArray<NSString *> *results,
                                  NSMutableSet<NSString *> *seen,
                                  NSString * _Nullable path) {
	if (path.length == 0 || [seen containsObject:path]) {
		return;
	}
	[seen addObject:path];
	[results addObject:path];
}

static NSSet<NSString *> *jb_active_jbroots_from_processes(void) {
	NSMutableSet<NSString *> *found = [NSMutableSet set];
	int estimated = proc_listallpids(NULL, 0);
	if (estimated <= 0) {
		return found;
	}

	int maxCap = INT_MAX / (int)sizeof(pid_t);
	if (estimated > maxCap - 128) {
		return found;
	}
	int cap = estimated + 128;
	if (cap <= 0 || cap > maxCap) {
		return found;
	}

	int bufBytes = cap * (int)sizeof(pid_t);
	pid_t *pids = calloc((size_t)cap, sizeof(pid_t));
	if (!pids) {
		return found;
	}

	int actualCount = proc_listallpids(pids, bufBytes);
	if (actualCount > 0) {
		char pathBuf[MAXPATHLEN * 4];
		for (int i = 0; i < actualCount && i < cap; i++) {
			pid_t pid = pids[i];
			if (pid <= 0) {
				continue;
			}
			int pathLen = proc_pidpath(pid, pathBuf, (uint32_t)sizeof(pathBuf));
			if (pathLen <= 0 || (size_t)pathLen >= sizeof(pathBuf)) {
				continue;
			}
			NSString *execPath = [[NSString alloc] initWithBytes:pathBuf
			                                              length:(NSUInteger)pathLen
			                                            encoding:NSUTF8StringEncoding];
			if (!execPath) {
				execPath = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:pathBuf
				                                                                       length:(NSUInteger)pathLen];
			}
			if (execPath.length == 0) {
				continue;
			}
			NSString *jbRoot = [JBRootLocator extractJBRootFromPath:execPath];
			if (jbRoot.length > 0) {
				[found addObject:jbRoot];
			}
		}
	}

	free(pids);
	return found;
}

@implementation JBRootLocation

- (instancetype)initWithJBRootPath:(NSString *)jbRootPath
               launchctlExecutable:(BOOL)launchctlExecutable
      launchDaemonsDirectoryExists:(BOOL)launchDaemonsDirectoryExists
              matchedActiveProcess:(BOOL)matchedActiveProcess
                   selectionReason:(NSString *)selectionReason {
	self = [super init];
	if (self) {
		_jbRootPath = [[JBRootLocator normalizeSystemPath:jbRootPath] copy];
		_launchDaemonsDirectory = [[_jbRootPath stringByAppendingPathComponent:@"Library/LaunchDaemons"] copy];
		_launchctlPath = [[_jbRootPath stringByAppendingPathComponent:@"usr/bin/launchctl"] copy];
		_launchctlExecutable = launchctlExecutable;
		_launchDaemonsDirectoryExists = launchDaemonsDirectoryExists;
		_matchedActiveProcess = matchedActiveProcess;
		_selectionReason = [selectionReason copy];
	}
	return self;
}

@end

@implementation JBRootLocator

+ (NSString *)normalizeSystemPath:(NSString *)path {
	if (path.length == 0) {
		return @"";
	}

	NSMutableString *normalized = [NSMutableString stringWithString:path];
	while ([normalized replaceOccurrencesOfString:@"//"
	                                   withString:@"/"
	                                      options:0
	                                        range:NSMakeRange(0, normalized.length)] > 0) {
	}

	if (normalized.length > 1 && [normalized hasSuffix:@"/"]) {
		[normalized deleteCharactersInRange:NSMakeRange(normalized.length - 1, 1)];
	}

	if ([normalized isEqualToString:@"/var"] || [normalized hasPrefix:@"/var/"] ||
	    [normalized isEqualToString:@"/tmp"] || [normalized hasPrefix:@"/tmp/"] ||
	    [normalized isEqualToString:@"/etc"] || [normalized hasPrefix:@"/etc/"]) {
		return [@"/private" stringByAppendingString:normalized];
	}

	return [normalized copy];
}

+ (nullable NSString *)extractJBRootFromPath:(NSString *)path {
	if (path.length == 0) {
		return nil;
	}
	NSString *normalized = [self normalizeSystemPath:path];
	if (![normalized hasPrefix:kJBRootFullPrefix]) {
		return nil;
	}
	NSString *rest = [normalized substringFromIndex:kJBRootFullPrefix.length];
	NSRange slashRange = [rest rangeOfString:@"/"];
	NSString *suffix = (slashRange.location == NSNotFound)
		? rest
		: [rest substringToIndex:slashRange.location];
	if (suffix.length == 0) {
		return nil;
	}
	return [kJBRootFullPrefix stringByAppendingString:suffix];
}

+ (NSArray<NSString *> *)candidateExecutablePathsForCommandPath:(nullable NSString *)commandPath
                                                     jbRootPath:(nullable NSString *)jbRootPath {
	if (commandPath.length == 0) {
		return @[];
	}

	NSString *normCmd = [self normalizeSystemPath:commandPath];
	if (normCmd.length == 0) {
		return @[];
	}
	NSString *normJBRoot = jbRootPath.length > 0 ? [self normalizeSystemPath:jbRootPath] : nil;

	NSMutableArray<NSString *> *results = [NSMutableArray array];
	NSMutableSet<NSString *> *seen = [NSMutableSet set];

	BOOL hasJBRootBoundaryPrefix = NO;
	if (normJBRoot.length > 0) {
		NSString *rootSlash = [normJBRoot isEqualToString:@"/"]
			? @"/"
			: [normJBRoot stringByAppendingString:@"/"];
		hasJBRootBoundaryPrefix = [normCmd isEqualToString:normJBRoot] || [normCmd hasPrefix:rootSlash];
	}

	if ([normCmd hasPrefix:@"/"] &&
	    normJBRoot.length > 0 &&
	    !hasJBRootBoundaryPrefix &&
	    [self extractJBRootFromPath:normCmd] == nil) {
		NSString *joined = [self normalizeSystemPath:[normJBRoot stringByAppendingString:normCmd]];
		jb_append_unique_path(results, seen, joined);
		NSString *resolvedJoined = [self normalizeSystemPath:[joined stringByResolvingSymlinksInPath]];
		jb_append_unique_path(results, seen, resolvedJoined);
	}

	jb_append_unique_path(results, seen, normCmd);
	NSString *resolvedCmd = [self normalizeSystemPath:[normCmd stringByResolvingSymlinksInPath]];
	jb_append_unique_path(results, seen, resolvedCmd);

	return [results copy];
}

+ (nullable JBRootLocation *)locateActiveJBRootWithError:(NSError * _Nullable * _Nullable)outError {
	NSFileManager *fm = [NSFileManager defaultManager];
	NSError *dirErr = nil;
	NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:kJBRootBundleAppsDir error:&dirErr];

	NSMutableSet<NSString *> *dirCandidateSet = [NSMutableSet set];
	if (entries) {
		for (NSString *entry in entries) {
			if (![entry hasPrefix:kJBRootDirPrefix] || entry.length <= kJBRootDirPrefix.length) {
				continue;
			}
			NSString *fullPath = [self normalizeSystemPath:[kJBRootBundleAppsDir stringByAppendingPathComponent:entry]];
			BOOL isDir = NO;
			if ([fm fileExistsAtPath:fullPath isDirectory:&isDir] && isDir) {
				[dirCandidateSet addObject:fullPath];
			}
		}
	}

	NSArray<NSString *> *dirCandidates = [[dirCandidateSet allObjects] sortedArrayUsingSelector:@selector(compare:)];
	NSSet<NSString *> *activeProcessRoots = jb_active_jbroots_from_processes();

	// Priority 1: Directory candidates intersected with active process hits.
	NSMutableArray<NSString *> *activeDirCandidates = [NSMutableArray array];
	for (NSString *candidate in dirCandidates) {
		if ([activeProcessRoots containsObject:candidate]) {
			[activeDirCandidates addObject:candidate];
		}
	}
	NSString *picked = jb_pick_preferred_from_sorted(activeDirCandidates);
	if (picked) {
		return jb_build_location(picked, YES, @"活跃进程路径匹配");
	}

	// Priority 2: Complete directory candidates (executable launchctl + LaunchDaemons directory).
	for (NSString *candidate in dirCandidates) {
		if (jb_path_is_complete_candidate(candidate)) {
			return jb_build_location(candidate, NO, @"目录完整候选匹配");
		}
	}

	// Priority 3: First directory candidate in lexicographical order.
	NSString *firstDirCandidate = dirCandidates.firstObject;
	if (firstDirCandidate) {
		return jb_build_location(firstDirCandidate, NO, @"目录候选匹配");
	}

	// Priority 4: Fallback to active process root paths.
	NSArray<NSString *> *sortedActiveRoots = [[activeProcessRoots allObjects] sortedArrayUsingSelector:@selector(compare:)];
	NSString *fallback = jb_pick_preferred_from_sorted(sortedActiveRoots);
	if (fallback) {
		return jb_build_location(fallback, YES, @"活跃进程路径兜底");
	}

	if (outError) {
		NSString *message = dirErr
			? [NSString stringWithFormat:@"未定位到可用的越狱隐根目录（列举应用目录失败：%@）",
			   dirErr.localizedDescription ?: @"未知错误"]
			: @"未定位到可用的越狱隐根目录（未发现 .jbroot-* 目录且无活跃越狱进程命中）";
		NSMutableDictionary *userInfo = [NSMutableDictionary dictionaryWithObject:message
		                                                                   forKey:NSLocalizedDescriptionKey];
		if (dirErr) {
			userInfo[NSUnderlyingErrorKey] = dirErr;
		}
		*outError = [NSError errorWithDomain:JBRootLocatorErrorDomain
		                                code:JBRootLocatorErrorNotFound
		                            userInfo:userInfo];
	}
	return nil;
}

@end
