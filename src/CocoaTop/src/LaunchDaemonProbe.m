#import "LaunchDaemonProbe.h"
#import "TextViewController.h"
#import "sys/libproc.h"

#include <errno.h>
#include <fcntl.h>
#include <mach/mach_time.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdlib.h>
#include <string.h>
#include <sys/param.h>
#include <sys/wait.h>
#include <unistd.h>

#ifndef POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE
#define POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE 1
#endif

extern int posix_spawnattr_set_persona_np(const posix_spawnattr_t * __restrict, uid_t, uint32_t);
extern int posix_spawnattr_set_persona_uid_np(const posix_spawnattr_t * __restrict, uid_t);
extern int posix_spawnattr_set_persona_gid_np(const posix_spawnattr_t * __restrict, uid_t);
extern int proc_listallpids(void *buffer, int buffersize);

static NSString *const kCTBundleAppsDir = @"/private/var/containers/Bundle/Application";
static NSString *const kCTJBRootPrefix = @".jbroot-";
static const uint64_t kCTProbeTimeoutMs = 10000ULL;
static const NSUInteger kCTMaxCaptureBytes = 1024U * 1024U;

@interface CTProbeExecResult : NSObject
@property (nonatomic, assign) int personaErr;
@property (nonatomic, assign) int personaUidErr;
@property (nonatomic, assign) int personaGidErr;
@property (nonatomic, assign) int spawnErr;
@property (nonatomic, assign) pid_t childPID;
@property (nonatomic, assign) BOOL timedOut;
@property (nonatomic, assign) BOOL reaped;
@property (nonatomic, assign) BOOL exitedNormally;
@property (nonatomic, assign) int exitCode;
@property (nonatomic, assign) int termSignal;
@property (nonatomic, assign) uint64_t elapsedMs;
@property (nonatomic, assign) NSUInteger stdoutBytes;
@property (nonatomic, assign) NSUInteger stderrBytes;
@property (nonatomic, assign) BOOL stdoutTruncated;
@property (nonatomic, assign) BOOL stderrTruncated;
@property (nonatomic, copy) NSString *stdoutString;
@property (nonatomic, copy) NSString *stderrString;
@end

@implementation CTProbeExecResult
@end

@interface CTProbePlistRecord : NSObject
@property (nonatomic, copy) NSString *filePath;
@property (nonatomic, copy) NSString *fileName;
@property (nonatomic, assign) BOOL readOK;
@property (nonatomic, copy, nullable) NSString *errorText;
@property (nonatomic, copy, nullable) NSString *label;
@property (nonatomic, copy, nullable) NSString *program;
@property (nonatomic, copy, nullable) NSArray<NSString *> *programArguments;
@property (nonatomic, copy, nullable) NSString *userName;
@property (nonatomic, copy, nullable) NSString *keepAliveSummary;
@property (nonatomic, assign) BOOL hasRunAtLoad;
@property (nonatomic, assign) BOOL runAtLoad;
@end

@implementation CTProbePlistRecord
@end

static uint64_t ct_now_ms(void) {
	static mach_timebase_info_data_t tb = {0, 0};
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		mach_timebase_info(&tb);
		if (tb.denom == 0) {
			tb.numer = 1;
			tb.denom = 1;
		}
	});
	uint64_t t = mach_absolute_time();
	uint64_t q = t / tb.denom;
	uint64_t r = t % tb.denom;
	uint64_t ns = q * tb.numer + (r * tb.numer) / tb.denom;
	return ns / 1000000ULL;
}

static void ct_set_cloexec(int fd) {
	int flags = fcntl(fd, F_GETFD);
	if (flags >= 0) {
		fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
	}
}

static void ct_set_nonblock(int fd) {
	int flags = fcntl(fd, F_GETFL);
	if (flags >= 0) {
		fcntl(fd, F_SETFL, flags | O_NONBLOCK);
	}
}

static BOOL ct_drain_fd(int fd, NSMutableData *dst, NSUInteger maxBytes, BOOL *truncated) {
	uint8_t buf[4096];
	for (;;) {
		ssize_t n = read(fd, buf, sizeof(buf));
		if (n > 0) {
			NSUInteger count = (NSUInteger)n;
			if (dst.length < maxBytes) {
				NSUInteger room = maxBytes - dst.length;
				NSUInteger toAppend = MIN(count, room);
				[dst appendBytes:buf length:toAppend];
				if (count > room && truncated) {
					*truncated = YES;
				}
			} else if (truncated) {
				*truncated = YES;
			}
			continue;
		}
		if (n == 0) {
			return NO;
		}
		if (errno == EINTR) {
			continue;
		}
		if (errno == EAGAIN || errno == EWOULDBLOCK) {
			return YES;
		}
		return NO;
	}
}

static NSString *ct_decode_output(NSData *data) {
	if (data.length == 0) {
		return @"";
	}
	NSString *str = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
	if (!str) {
		str = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
	}
	return str ?: @"";
}

static CTProbeExecResult *ct_run_root_command(NSString *execPath,
                                              NSArray<NSString *> *args,
                                              NSString * _Nullable jbRootPath,
                                              uint64_t timeoutMs) {
	CTProbeExecResult *result = [CTProbeExecResult new];
	result.stdoutString = @"";
	result.stderrString = @"";

	int stdoutPipe[2] = {-1, -1};
	int stderrPipe[2] = {-1, -1};
	if (pipe(stdoutPipe) != 0) {
		result.spawnErr = errno;
		return result;
	}
	if (pipe(stderrPipe) != 0) {
		result.spawnErr = errno;
		close(stdoutPipe[0]);
		close(stdoutPipe[1]);
		return result;
	}

	ct_set_cloexec(stdoutPipe[0]);
	ct_set_cloexec(stdoutPipe[1]);
	ct_set_cloexec(stderrPipe[0]);
	ct_set_cloexec(stderrPipe[1]);

	posix_spawn_file_actions_t actions;
	posix_spawn_file_actions_init(&actions);
	posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
	posix_spawn_file_actions_adddup2(&actions, stdoutPipe[1], STDOUT_FILENO);
	posix_spawn_file_actions_adddup2(&actions, stderrPipe[1], STDERR_FILENO);
	posix_spawn_file_actions_addclose(&actions, stdoutPipe[0]);
	posix_spawn_file_actions_addclose(&actions, stdoutPipe[1]);
	posix_spawn_file_actions_addclose(&actions, stderrPipe[0]);
	posix_spawn_file_actions_addclose(&actions, stderrPipe[1]);

	posix_spawnattr_t attr;
	posix_spawnattr_init(&attr);
	result.personaErr = posix_spawnattr_set_persona_np(&attr, 99, POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE);
	result.personaUidErr = posix_spawnattr_set_persona_uid_np(&attr, 0);
	result.personaGidErr = posix_spawnattr_set_persona_gid_np(&attr, 0);

	NSUInteger argc = 1 + args.count;
	char **argv = calloc(argc + 1, sizeof(char *));
	NSString *pathEnv = jbRootPath.length > 0
		? [NSString stringWithFormat:@"PATH=%@/usr/bin:%@/bin:/usr/bin:/bin:/usr/sbin:/sbin", jbRootPath, jbRootPath]
		: @"PATH=/usr/bin:/bin:/usr/sbin:/sbin";
	char *pathEnvDup = strdup(pathEnv.UTF8String);
	BOOL allocOK = (argv != NULL && pathEnvDup != NULL);
	if (allocOK) {
		argv[0] = strdup(execPath.fileSystemRepresentation);
		if (!argv[0]) {
			allocOK = NO;
		}
		for (NSUInteger i = 0; allocOK && i < args.count; i++) {
			argv[i + 1] = strdup(args[i].UTF8String);
			if (!argv[i + 1]) {
				allocOK = NO;
			}
		}
	}

	if (!allocOK) {
		posix_spawn_file_actions_destroy(&actions);
		posix_spawnattr_destroy(&attr);
		if (argv) {
			for (NSUInteger i = 0; i < argc; i++) {
				free(argv[i]);
			}
			free(argv);
		}
		free(pathEnvDup);
		close(stdoutPipe[0]);
		close(stdoutPipe[1]);
		close(stderrPipe[0]);
		close(stderrPipe[1]);
		result.spawnErr = ENOMEM;
		return result;
	}

	char *envp[] = {
		pathEnvDup,
		(char *)"HOME=/var/root",
		(char *)"USER=root",
		NULL
	};

	uint64_t startMs = ct_now_ms();
	uint64_t deadlineMs = startMs + timeoutMs;

	pid_t pid = 0;
	int spawnErr = posix_spawn(&pid, argv[0], &actions, &attr, argv, envp);

	posix_spawn_file_actions_destroy(&actions);
	posix_spawnattr_destroy(&attr);
	for (NSUInteger i = 0; i < argc; i++) {
		free(argv[i]);
	}
	free(argv);
	free(pathEnvDup);

	close(stdoutPipe[1]);
	close(stderrPipe[1]);

	result.spawnErr = spawnErr;
	result.childPID = pid;

	if (spawnErr != 0) {
		close(stdoutPipe[0]);
		close(stderrPipe[0]);
		result.elapsedMs = ct_now_ms() - startMs;
		return result;
	}

	ct_set_nonblock(stdoutPipe[0]);
	ct_set_nonblock(stderrPipe[0]);

	NSMutableData *outData = [NSMutableData data];
	NSMutableData *errData = [NSMutableData data];
	BOOL outOpen = YES;
	BOOL errOpen = YES;
	BOOL outTruncated = NO;
	BOOL errTruncated = NO;
	BOOL killedForTimeout = NO;

	while (outOpen || errOpen) {
		uint64_t nowMs = ct_now_ms();
		if (nowMs >= deadlineMs) {
			result.timedOut = YES;
			if (!killedForTimeout && pid > 0) {
				kill(pid, SIGKILL);
				killedForTimeout = YES;
			}
			break;
		}

		struct pollfd fds[2];
		nfds_t nfds = 0;
		int outIdx = -1;
		int errIdx = -1;
		if (outOpen) {
			outIdx = (int)nfds;
			fds[nfds].fd = stdoutPipe[0];
			fds[nfds].events = POLLIN;
			fds[nfds].revents = 0;
			nfds++;
		}
		if (errOpen) {
			errIdx = (int)nfds;
			fds[nfds].fd = stderrPipe[0];
			fds[nfds].events = POLLIN;
			fds[nfds].revents = 0;
			nfds++;
		}

		uint64_t remMs = deadlineMs - nowMs;
		int pollMs = remMs > 200ULL ? 200 : (int)remMs;
		int pr = poll(fds, nfds, pollMs);
		if (pr < 0) {
			if (errno == EINTR) {
				continue;
			}
			break;
		}
		if (pr == 0) {
			continue;
		}

		if (outIdx >= 0 && (fds[outIdx].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL))) {
			if (!ct_drain_fd(stdoutPipe[0], outData, kCTMaxCaptureBytes, &outTruncated)) {
				outOpen = NO;
			}
		}
		if (errIdx >= 0 && (fds[errIdx].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL))) {
			if (!ct_drain_fd(stderrPipe[0], errData, kCTMaxCaptureBytes, &errTruncated)) {
				errOpen = NO;
			}
		}
	}

	close(stdoutPipe[0]);
	close(stderrPipe[0]);

	int status = 0;
	BOOL reaped = NO;
	uint64_t reapDeadlineMs = killedForTimeout ? (ct_now_ms() + 2000ULL) : deadlineMs;
	for (;;) {
		pid_t wr = waitpid(pid, &status, WNOHANG);
		if (wr == pid) {
			reaped = YES;
			break;
		}
		if (wr < 0) {
			if (errno == EINTR) {
				continue;
			}
			break;
		}

		uint64_t nowMs = ct_now_ms();
		if (!killedForTimeout && nowMs >= deadlineMs) {
			result.timedOut = YES;
			if (pid > 0) {
				kill(pid, SIGKILL);
			}
			killedForTimeout = YES;
			reapDeadlineMs = nowMs + 2000ULL;
		} else if (killedForTimeout && nowMs >= reapDeadlineMs) {
			break;
		}
		usleep(10000);
	}

	result.reaped = reaped;
	result.elapsedMs = ct_now_ms() - startMs;
	result.stdoutBytes = outData.length;
	result.stderrBytes = errData.length;
	result.stdoutTruncated = outTruncated;
	result.stderrTruncated = errTruncated;
	result.stdoutString = ct_decode_output(outData);
	result.stderrString = ct_decode_output(errData);

	if (reaped) {
		if (WIFEXITED(status)) {
			result.exitedNormally = YES;
			result.exitCode = WEXITSTATUS(status);
		} else if (WIFSIGNALED(status)) {
			result.exitedNormally = NO;
			result.termSignal = WTERMSIG(status);
			result.exitCode = 128 + result.termSignal;
		}
	}

	return result;
}

static NSString * _Nullable ct_extract_jbroot_from_path(NSString *path) {
	NSString *prefix = [kCTBundleAppsDir stringByAppendingString:@"/"];
	if (![path hasPrefix:prefix]) {
		return nil;
	}
	NSString *rest = [path substringFromIndex:prefix.length];
	if (![rest hasPrefix:kCTJBRootPrefix]) {
		return nil;
	}
	NSRange slash = [rest rangeOfString:@"/"];
	NSString *dirName = slash.location == NSNotFound ? rest : [rest substringToIndex:slash.location];
	if (dirName.length <= kCTJBRootPrefix.length) {
		return nil;
	}
	return [kCTBundleAppsDir stringByAppendingPathComponent:dirName];
}

static NSSet<NSString *> *ct_active_jbroots_from_processes(int *outPidCount) {
	NSMutableSet<NSString *> *found = [NSMutableSet set];
	if (outPidCount) {
		*outPidCount = 0;
	}

	int estimated = proc_listallpids(NULL, 0);
	if (estimated <= 0) {
		return found;
	}

	int capacity = estimated + 64;
	size_t bufBytes = (size_t)capacity * sizeof(pid_t);
	pid_t *pids = calloc((size_t)capacity, sizeof(pid_t));
	if (!pids) {
		return found;
	}

	int count = proc_listallpids(pids, (int)bufBytes);
	if (count > capacity) {
		count = capacity;
	}
	if (outPidCount && count > 0) {
		*outPidCount = count;
	}

	char pathBuf[MAXPATHLEN * 4];
	for (int i = 0; i < count; i++) {
		pid_t pid = pids[i];
		if (pid <= 0) {
			continue;
		}
		int len = proc_pidpath(pid, pathBuf, (uint32_t)sizeof(pathBuf));
		if (len <= 0) {
			continue;
		}
		NSString *execPath = [[NSString alloc] initWithBytes:pathBuf
		                                              length:(NSUInteger)len
		                                            encoding:NSUTF8StringEncoding];
		NSString *jbRoot = execPath ? ct_extract_jbroot_from_path(execPath) : nil;
		if (jbRoot) {
			[found addObject:jbRoot];
		}
	}
	free(pids);
	return found;
}

static CTProbePlistRecord *ct_parse_plist_file(NSString *filePath) {
	CTProbePlistRecord *rec = [CTProbePlistRecord new];
	rec.filePath = filePath;
	rec.fileName = filePath.lastPathComponent;

	NSError *readErr = nil;
	NSData *data = [NSData dataWithContentsOfFile:filePath options:0 error:&readErr];
	if (!data) {
		rec.readOK = NO;
		rec.errorText = [NSString stringWithFormat:@"读取失败 (%@:%ld) %@",
			readErr.domain, (long)readErr.code, readErr.localizedDescription ?: @""];
		return rec;
	}

	NSError *plistErr = nil;
	id obj = [NSPropertyListSerialization propertyListWithData:data
	                                                   options:NSPropertyListImmutable
	                                                    format:NULL
	                                                     error:&plistErr];
	if (![obj isKindOfClass:[NSDictionary class]]) {
		rec.readOK = NO;
		rec.errorText = plistErr
			? [NSString stringWithFormat:@"解析失败 (%@:%ld) %@",
				plistErr.domain, (long)plistErr.code, plistErr.localizedDescription ?: @""]
			: @"解析失败：根对象不是字典";
		return rec;
	}

	NSDictionary *dict = (NSDictionary *)obj;
	rec.readOK = YES;

	id labelVal = dict[@"Label"];
	if ([labelVal isKindOfClass:[NSString class]]) {
		rec.label = (NSString *)labelVal;
	}
	id programVal = dict[@"Program"];
	if ([programVal isKindOfClass:[NSString class]]) {
		rec.program = (NSString *)programVal;
	}
	id argsVal = dict[@"ProgramArguments"];
	if ([argsVal isKindOfClass:[NSArray class]]) {
		NSMutableArray<NSString *> *strArgs = [NSMutableArray array];
		for (id item in (NSArray *)argsVal) {
			if ([item isKindOfClass:[NSString class]]) {
				[strArgs addObject:(NSString *)item];
			} else {
				[strArgs addObject:[item description]];
			}
		}
		rec.programArguments = strArgs;
	}
	id userVal = dict[@"UserName"];
	if ([userVal isKindOfClass:[NSString class]]) {
		rec.userName = (NSString *)userVal;
	}
	id keepAliveVal = dict[@"KeepAlive"];
	if ([keepAliveVal isKindOfClass:[NSNumber class]]) {
		rec.keepAliveSummary = [(NSNumber *)keepAliveVal boolValue] ? @"YES" : @"NO";
	} else if ([keepAliveVal isKindOfClass:[NSDictionary class]]) {
		rec.keepAliveSummary = [NSString stringWithFormat:@"Dict(%lu项)",
			(unsigned long)[(NSDictionary *)keepAliveVal count]];
	} else {
		rec.keepAliveSummary = @"未设置";
	}
	id runAtLoadVal = dict[@"RunAtLoad"];
	if ([runAtLoadVal isKindOfClass:[NSNumber class]]) {
		rec.hasRunAtLoad = YES;
		rec.runAtLoad = [(NSNumber *)runAtLoadVal boolValue];
	}
	return rec;
}

static BOOL ct_record_matches_target(CTProbePlistRecord *rec, NSString *targetLabel, NSString *keyword) {
	if (rec.label.length > 0 && [rec.label isEqualToString:targetLabel]) {
		return YES;
	}
	if ([rec.fileName.lowercaseString containsString:targetLabel.lowercaseString]) {
		return YES;
	}
	if (keyword.length > 0 && [rec.fileName.lowercaseString containsString:keyword.lowercaseString]) {
		return YES;
	}
	return NO;
}

static NSString *ct_format_target_record(CTProbePlistRecord *rec) {
	NSString *cmd = rec.programArguments.count > 0
		? [rec.programArguments componentsJoinedByString:@" "]
		: (rec.program ?: @"(无)");
	NSString *runAtLoadStr = rec.hasRunAtLoad ? (rec.runAtLoad ? @"YES" : @"NO") : @"未设置";
	return [NSString stringWithFormat:@"  路径: %@\n  Label: %@\n  UserName: %@ | KeepAlive: %@ | RunAtLoad: %@\n  命令: %@",
		rec.filePath,
		rec.label ?: @"(无)",
		rec.userName ?: @"(默认/root)",
		rec.keepAliveSummary ?: @"未设置",
		runAtLoadStr,
		cmd];
}

@implementation LaunchDaemonProbe

+ (dispatch_queue_t)probeQueue {
	static dispatch_queue_t queue = nil;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		queue = dispatch_queue_create("com.cocoatop.launchdaemon.probe", DISPATCH_QUEUE_SERIAL);
	});
	return queue;
}

+ (NSString *)executeProbeReport {
	NSMutableString *out = [NSMutableString string];
	NSFileManager *fm = [NSFileManager defaultManager];

	[out appendFormat:@"=== 进程身份 ===\nuid=%u euid=%u gid=%u egid=%u\n\n",
		getuid(), geteuid(), getgid(), getegid()];

	// Probe 2: Scan .jbroot-* and LaunchDaemons/*.plist as mobile
	[out appendString:@"=== [探针 2] mobile 扫描 .jbroot-* 与 plist 读取 ===\n"];
	NSError *appsDirErr = nil;
	NSArray<NSString *> *appEntries = [fm contentsOfDirectoryAtPath:kCTBundleAppsDir error:&appsDirErr];
	NSMutableArray<NSString *> *jbRootCandidates = [NSMutableArray array];

	if (appEntries) {
		[out appendFormat:@"列举 %@: 成功（共 %lu 项）\n",
			kCTBundleAppsDir, (unsigned long)appEntries.count];
		for (NSString *entry in appEntries) {
			if ([entry hasPrefix:kCTJBRootPrefix]) {
				NSString *full = [kCTBundleAppsDir stringByAppendingPathComponent:entry];
				BOOL isDir = NO;
				if ([fm fileExistsAtPath:full isDirectory:&isDir] && isDir) {
					[jbRootCandidates addObject:full];
				}
			}
		}
		[jbRootCandidates sortUsingSelector:@selector(compare:)];
	} else {
		[out appendFormat:@"列举 %@: 失败 (%@:%ld) %@\n",
			kCTBundleAppsDir,
			appsDirErr.domain,
			(long)appsDirErr.code,
			appsDirErr.localizedDescription ?: @""];
	}

	int pidCount = 0;
	NSSet<NSString *> *activeProcessJBRoots = ct_active_jbroots_from_processes(&pidCount);
	[out appendFormat:@"proc_listallpids 扫描进程数: %d，命中 .jbroot-*: %@\n",
		pidCount,
		activeProcessJBRoots.count > 0
			? [[activeProcessJBRoots allObjects] componentsJoinedByString:@", "]
			: @"(无)"];

	[out appendFormat:@"mobile 目录发现 .jbroot-* 数量: %lu\n", (unsigned long)jbRootCandidates.count];
	for (NSString *cand in jbRootCandidates) {
		NSString *lc = [cand stringByAppendingPathComponent:@"usr/bin/launchctl"];
		NSString *ld = [cand stringByAppendingPathComponent:@"Library/LaunchDaemons"];
		BOOL ldDir = NO;
		BOOL hasLD = [fm fileExistsAtPath:ld isDirectory:&ldDir] && ldDir;
		BOOL hasLC = [fm fileExistsAtPath:lc];
		BOOL execLC = [fm isExecutableFileAtPath:lc];
		[out appendFormat:@"  - %@ [launchctl:%@/%@ LaunchDaemons:%@]\n",
			cand.lastPathComponent,
			hasLC ? @"有" : @"无",
			execLC ? @"可执行" : @"不可执行",
			hasLD ? @"有" : @"无"];
	}

	NSString *selectedJBRoot = nil;
	NSString *selectionSource = @"未定位";
	for (NSString *cand in jbRootCandidates) {
		if ([activeProcessJBRoots containsObject:cand]) {
			selectedJBRoot = cand;
			selectionSource = @"mobile目录 + 活跃进程匹配";
			break;
		}
	}
	if (!selectedJBRoot) {
		for (NSString *cand in jbRootCandidates) {
			NSString *lc = [cand stringByAppendingPathComponent:@"usr/bin/launchctl"];
			NSString *ld = [cand stringByAppendingPathComponent:@"Library/LaunchDaemons"];
			BOOL ldDir = NO;
			if ([fm fileExistsAtPath:lc] && [fm fileExistsAtPath:ld isDirectory:&ldDir] && ldDir) {
				selectedJBRoot = cand;
				selectionSource = @"mobile目录扫描";
				break;
			}
		}
	}
	if (!selectedJBRoot && jbRootCandidates.count > 0) {
		selectedJBRoot = jbRootCandidates.firstObject;
		selectionSource = @"mobile目录首个候选";
	}
	if (!selectedJBRoot && activeProcessJBRoots.count > 0) {
		selectedJBRoot = [[activeProcessJBRoots allObjects] sortedArrayUsingSelector:@selector(compare:)].firstObject;
		selectionSource = @"活跃进程路径兜底";
	}

	[out appendFormat:@"选用 jbroot (%@): %@\n", selectionSource, selectedJBRoot ?: @"(未找到)"];

	NSMutableArray<CTProbePlistRecord *> *primaryRecords = [NSMutableArray array];
	NSString *daemonsDir = selectedJBRoot
		? [selectedJBRoot stringByAppendingPathComponent:@"Library/LaunchDaemons"]
		: nil;
	if (daemonsDir) {
		NSError *ldErr = nil;
		NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:daemonsDir error:&ldErr];
		if (!entries) {
			[out appendFormat:@"列举 %@: 失败 (%@:%ld) %@\n",
				daemonsDir,
				ldErr.domain,
				(long)ldErr.code,
				ldErr.localizedDescription ?: @""];
		} else {
			NSMutableArray<NSString *> *plistNames = [NSMutableArray array];
			for (NSString *name in entries) {
				if ([name.lowercaseString hasSuffix:@".plist"]) {
					[plistNames addObject:name];
				}
			}
			[plistNames sortUsingSelector:@selector(compare:)];

			NSUInteger okCount = 0;
			NSUInteger failCount = 0;
			for (NSString *name in plistNames) {
				NSString *full = [daemonsDir stringByAppendingPathComponent:name];
				CTProbePlistRecord *rec = ct_parse_plist_file(full);
				[primaryRecords addObject:rec];
				if (rec.readOK) {
					okCount++;
				} else {
					failCount++;
				}
			}
			[out appendFormat:@"列举 %@: 成功（.plist 共 %lu 个；读取解析成功 %lu，失败 %lu）\n",
				daemonsDir,
				(unsigned long)plistNames.count,
				(unsigned long)okCount,
				(unsigned long)failCount];
			for (CTProbePlistRecord *rec in primaryRecords) {
				if (rec.readOK) {
					[out appendFormat:@"  • %@ => %@\n", rec.fileName, rec.label ?: @"(无Label)"];
				} else {
					[out appendFormat:@"  ✗ %@ => %@\n", rec.fileName, rec.errorText ?: @"未知错误"];
				}
			}
		}
	}

	// Probe 3: Verify dev.encore.widget-memory and re.frida.server plist locations
	[out appendString:@"\n=== [探针 3] 目标 plist 位置核实 ===\n"];
	NSArray<NSArray<NSString *> *> *targets = @[
		@[@"dev.encore.widget-memory", @"widget-memory"],
		@[@"re.frida.server", @"frida"]
	];

	NSMutableArray<NSString *> *altDirs = [NSMutableArray array];
	if (selectedJBRoot) {
		[altDirs addObject:[selectedJBRoot stringByAppendingPathComponent:@"Library/LaunchAgents"]];
		[altDirs addObject:[selectedJBRoot stringByAppendingPathComponent:@"System/Library/LaunchDaemons"]];
		[altDirs addObject:[selectedJBRoot stringByAppendingPathComponent:@"System/Library/LaunchAgents"]];
		[altDirs addObject:[selectedJBRoot stringByAppendingPathComponent:@"basebin/LaunchDaemons"]];
		[altDirs addObject:[selectedJBRoot stringByAppendingPathComponent:@"var/jb/Library/LaunchDaemons"]];
	}
	for (NSString *cand in jbRootCandidates) {
		if (selectedJBRoot && [cand isEqualToString:selectedJBRoot]) {
			continue;
		}
		[altDirs addObject:[cand stringByAppendingPathComponent:@"Library/LaunchDaemons"]];
		[altDirs addObject:[cand stringByAppendingPathComponent:@"Library/LaunchAgents"]];
	}
	[altDirs addObject:@"/Library/LaunchDaemons"];
	[altDirs addObject:@"/Library/LaunchAgents"];
	[altDirs addObject:@"/private/var/jb/Library/LaunchDaemons"];
	[altDirs addObject:@"/private/var/jb/Library/LaunchAgents"];
	[altDirs addObject:@"/var/mobile/Library/LaunchAgents"];

	for (NSArray<NSString *> *target in targets) {
		NSString *targetLabel = target[0];
		NSString *keyword = target[1];
		NSMutableArray<CTProbePlistRecord *> *inPrimary = [NSMutableArray array];
		for (CTProbePlistRecord *rec in primaryRecords) {
			if (ct_record_matches_target(rec, targetLabel, keyword)) {
				[inPrimary addObject:rec];
			}
		}

		if (inPrimary.count > 0) {
			[out appendFormat:@"[%@] 位于 <jbroot>/Library/LaunchDaemons: 是\n", targetLabel];
			for (CTProbePlistRecord *rec in inPrimary) {
				[out appendFormat:@"%@\n", ct_format_target_record(rec)];
			}
		} else {
			[out appendFormat:@"[%@] 位于 <jbroot>/Library/LaunchDaemons: 否（排查其他目录…）\n", targetLabel];
			NSMutableArray<CTProbePlistRecord *> *inAlt = [NSMutableArray array];
			for (NSString *dir in altDirs) {
				NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:dir error:nil];
				for (NSString *name in items) {
					if (![name.lowercaseString hasSuffix:@".plist"]) {
						continue;
					}
					NSString *full = [dir stringByAppendingPathComponent:name];
					CTProbePlistRecord *rec = ct_parse_plist_file(full);
					if (ct_record_matches_target(rec, targetLabel, keyword)) {
						[inAlt addObject:rec];
					}
				}
			}
			if (inAlt.count > 0) {
				for (CTProbePlistRecord *rec in inAlt) {
					[out appendFormat:@"  实际命中:\n%@\n", ct_format_target_record(rec)];
				}
			} else {
				[out appendString:@"  未在常见目录发现匹配 plist。\n"];
			}
		}
	}

	// Probe 1: App-side persona spawn (uid=0) executing <jbroot>/usr/bin/launchctl print-disabled system
	[out appendString:@"\n=== [探针 1] persona spawn (uid=0) launchctl print-disabled system ===\n"];
	if (!selectedJBRoot) {
		[out appendString:@"跳过：未定位到有效 .jbroot-*，无法确定 launchctl 路径。\n"];
	} else {
		NSString *launchctlPath = [selectedJBRoot stringByAppendingPathComponent:@"usr/bin/launchctl"];
		[out appendFormat:@"二进制: %@\n", launchctlPath];
		CTProbeExecResult *r1 = ct_run_root_command(launchctlPath,
		                                            @[@"print-disabled", @"system"],
		                                            selectedJBRoot,
		                                            kCTProbeTimeoutMs);
		[out appendFormat:@"persona=(%d,%d,%d) spawnErr=%d pid=%d timedOut=%@ reaped=%@ elapsed=%llums\n",
			r1.personaErr, r1.personaUidErr, r1.personaGidErr,
			r1.spawnErr, r1.childPID,
			r1.timedOut ? @"YES" : @"NO",
			r1.reaped ? @"YES" : @"NO",
			r1.elapsedMs];
		if (r1.spawnErr != 0) {
			[out appendFormat:@"posix_spawn 错误: %d (%s)\n", r1.spawnErr, strerror(r1.spawnErr)];
		} else if (r1.exitedNormally) {
			[out appendFormat:@"退出码: %d\n", r1.exitCode];
		} else if (r1.reaped) {
			[out appendFormat:@"被信号终止: signal=%d (code=%d)\n", r1.termSignal, r1.exitCode];
		} else {
			[out appendString:@"子进程未在限定时间内回收。\n"];
		}
		[out appendFormat:@"--- stdout (%lu 字节%@) ---\n%@\n",
			(unsigned long)r1.stdoutBytes,
			r1.stdoutTruncated ? @", 已截断" : @"",
			r1.stdoutString.length > 0 ? r1.stdoutString : @"(空)"];
		[out appendFormat:@"--- stderr (%lu 字节%@) ---\n%@\n",
			(unsigned long)r1.stderrBytes,
			r1.stderrTruncated ? @", 已截断" : @"",
			r1.stderrString.length > 0 ? r1.stderrString : @"(空)"];

		// Supplementary read-only check of `launchctl list` under uid=0
		[out appendString:@"\n=== [附] persona spawn (uid=0) launchctl list 摘要 ===\n"];
		CTProbeExecResult *r2 = ct_run_root_command(launchctlPath,
		                                            @[@"list"],
		                                            selectedJBRoot,
		                                            kCTProbeTimeoutMs);
		NSArray<NSString *> *lines = r2.stdoutString.length > 0
			? [r2.stdoutString componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]
			: @[];
		NSUInteger nonEmptyLines = 0;
		NSMutableArray<NSString *> *interesting = [NSMutableArray array];
		for (NSString *line in lines) {
			if (line.length == 0) {
				continue;
			}
			nonEmptyLines++;
			NSString *lower = line.lowercaseString;
			if ([lower containsString:@"widget-memory"] ||
			    [lower containsString:@"frida"] ||
			    [lower containsString:@"sshd"] ||
			    [lower containsString:@"jailbreak"]) {
				[interesting addObject:line];
			}
		}
		[out appendFormat:@"spawnErr=%d exitCode=%d timedOut=%@ elapsed=%llums 行数=%lu\n",
			r2.spawnErr, r2.exitCode, r2.timedOut ? @"YES" : @"NO",
			r2.elapsedMs, (unsigned long)nonEmptyLines];
		if (r2.stderrString.length > 0) {
			[out appendFormat:@"stderr: %@\n", r2.stderrString];
		}
		if (interesting.count > 0) {
			[out appendString:@"关键行:\n"];
			for (NSString *line in interesting) {
				[out appendFormat:@"  %@\n", line];
			}
		}
	}

	return out;
}

+ (void)runAndPresentFromViewController:(UIViewController *)viewController {
	if (!viewController) {
		return;
	}
	UIViewController *presenter = viewController.navigationController ?: viewController;
	if (presenter.presentedViewController) {
		return;
	}

	UIAlertController *loading = [UIAlertController alertControllerWithTitle:@"守护进程探针"
	                                                                 message:@"正在检测 .jbroot-*、plist 权限与 launchctl…"
	                                                          preferredStyle:UIAlertControllerStyleAlert];
	[presenter presentViewController:loading animated:YES completion:^{
		dispatch_async([self probeQueue], ^{
			NSString *report = [self executeProbeReport];
			dispatch_async(dispatch_get_main_queue(), ^{
				[loading dismissViewControllerAnimated:NO completion:^{
					UIAlertController *resultAlert = [UIAlertController alertControllerWithTitle:@"守护进程探针结果"
					                                                                     message:report
					                                                              preferredStyle:UIAlertControllerStyleAlert];
					[resultAlert addAction:[UIAlertAction actionWithTitle:@"复制全部输出"
					                                                style:UIAlertActionStyleDefault
					                                              handler:^(__unused UIAlertAction *action) {
						[UIPasteboard generalPasteboard].string = report;
					}]];
					[resultAlert addAction:[UIAlertAction actionWithTitle:@"全屏查看"
					                                                style:UIAlertActionStyleDefault
					                                              handler:^(__unused UIAlertAction *action) {
						[TextViewController showText:report withTitle:@"探针完整输出" inViewController:presenter];
					}]];
					[resultAlert addAction:[UIAlertAction actionWithTitle:@"关闭"
					                                                style:UIAlertActionStyleCancel
					                                              handler:nil]];
					[presenter presentViewController:resultAlert animated:YES completion:nil];
				}];
			});
		});
	}];
}

@end
