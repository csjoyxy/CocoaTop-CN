#import "LaunchDaemonManager.h"
#import "JBRootLocator.h"

#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach/mach_time.h>
#include <poll.h>
#include <signal.h>
#include <spawn.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

#ifndef POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE
#define POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE 1
#endif

extern int posix_spawnattr_set_persona_np(const posix_spawnattr_t * __restrict, uid_t, uint32_t);
extern int posix_spawnattr_set_persona_uid_np(const posix_spawnattr_t * __restrict, uid_t);
extern int posix_spawnattr_set_persona_gid_np(const posix_spawnattr_t * __restrict, uid_t);

const uint64_t kLaunchDaemonDefaultTimeoutMs = 10000ULL;

static const NSUInteger kLDMMaxCaptureBytes = 1024U * 1024U;
static const uint64_t kLDMReapGraceAfterKillMs = 2000ULL;
static const int kLDMPollSliceMs = 200;

static uint64_t ldm_now_ms(void) {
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

static uint64_t ldm_add_ms_saturated(uint64_t baseMs, uint64_t deltaMs) {
	if (UINT64_MAX - baseMs < deltaMs) {
		return UINT64_MAX;
	}
	return baseMs + deltaMs;
}

static void ldm_set_cloexec(int fd) {
	int flags = fcntl(fd, F_GETFD);
	if (flags >= 0) {
		(void)fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
	}
}

static void ldm_set_nonblock(int fd) {
	int flags = fcntl(fd, F_GETFL);
	if (flags >= 0) {
		(void)fcntl(fd, F_SETFL, flags | O_NONBLOCK);
	}
}

static void ldm_close_fd_if_open(int *fdPtr) {
	if (fdPtr && *fdPtr >= 0) {
		close(*fdPtr);
		*fdPtr = -1;
	}
}

static NSString *ldm_strerror(int errnum) {
	char buf[128];
	buf[0] = '\0';
	int rc = strerror_r(errnum, buf, sizeof(buf));
	if (rc != 0 || buf[0] == '\0') {
		return @"未知错误";
	}
	NSString *text = [NSString stringWithUTF8String:buf];
	return text ?: @"未知错误";
}

static NSString *ldm_build_command_display(NSString *execPath, NSArray<NSString *> *args) {
	NSString *name = execPath.lastPathComponent;
	if (name.length == 0) {
		name = (execPath.length > 0) ? execPath : @"launchctl";
	}
	if (args.count == 0) {
		return name;
	}
	return [NSString stringWithFormat:@"%@ %@", name, [args componentsJoinedByString:@" "]];
}

static NSString *ldm_decode_output(NSData *data) {
	if (data.length == 0) {
		return @"";
	}
	NSString *str = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
	if (!str) {
		str = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
	}
	return str ?: @"";
}

static BOOL ldm_drain_fd(int fd, NSMutableData *dst, NSUInteger maxBytes, BOOL *truncated) {
	uint8_t buf[4096];
	for (;;) {
		ssize_t n = read(fd, buf, sizeof(buf));
		if (n > 0) {
			NSUInteger count = (NSUInteger)n;
			if (dst.length < maxBytes) {
				NSUInteger room = maxBytes - dst.length;
				NSUInteger toAppend = (count < room) ? count : room;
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

static void ldm_free_spawn_strings(char **argv, NSUInteger argc, char *pathEnvDup) {
	if (argv) {
		for (NSUInteger i = 0; i < argc; i++) {
			free(argv[i]);
		}
		free(argv);
	}
	free(pathEnvDup);
}

static LaunchDaemonCommandResult *ldm_make_pre_spawn_failure(NSString *execPath,
                                                             NSArray<NSString *> *args,
                                                             int personaErr,
                                                             int personaUidErr,
                                                             int personaGidErr,
                                                             int fileActionsErr,
                                                             int spawnErr) {
	NSString *display = ldm_build_command_display(execPath, args);
	return [[LaunchDaemonCommandResult alloc] initWithExecutablePath:execPath
	                                                       arguments:args
	                                                  commandDisplay:display
	                                                      personaErr:personaErr
	                                                   personaUidErr:personaUidErr
	                                                   personaGidErr:personaGidErr
	                                                  fileActionsErr:fileActionsErr
	                                                        spawnErr:spawnErr
	                                                        childPID:0
	                                                        timedOut:NO
	                                                          reaped:NO
	                                                  exitedNormally:NO
	                                                        exitCode:0
	                                                      termSignal:0
	                                                       elapsedMs:0
	                                                    stdoutString:@""
	                                                    stderrString:@""
	                                                 stdoutTruncated:NO
	                                                 stderrTruncated:NO];
}

static LaunchDaemonCommandResult *ldm_run_root_command(NSString *execPath,
                                                       NSArray<NSString *> *args,
                                                       NSString * _Nullable jbRootPath,
                                                       uint64_t timeoutMs) {
	NSString *commandDisplay = ldm_build_command_display(execPath, args);
	if (execPath.length == 0) {
		return ldm_make_pre_spawn_failure(execPath, args, 0, 0, 0, 0, EINVAL);
	}
	if (args.count > NSUIntegerMax - 2U) {
		return ldm_make_pre_spawn_failure(execPath, args, 0, 0, 0, 0, E2BIG);
	}

	uint64_t effectiveTimeoutMs = (timeoutMs == 0ULL) ? kLaunchDaemonDefaultTimeoutMs : timeoutMs;

	int stdoutPipe[2] = {-1, -1};
	int stderrPipe[2] = {-1, -1};
	if (pipe(stdoutPipe) != 0) {
		return ldm_make_pre_spawn_failure(execPath, args, 0, 0, 0, 0, errno);
	}
	if (pipe(stderrPipe) != 0) {
		int err = errno;
		ldm_close_fd_if_open(&stdoutPipe[0]);
		ldm_close_fd_if_open(&stdoutPipe[1]);
		return ldm_make_pre_spawn_failure(execPath, args, 0, 0, 0, 0, err);
	}

	ldm_set_cloexec(stdoutPipe[0]);
	ldm_set_cloexec(stdoutPipe[1]);
	ldm_set_cloexec(stderrPipe[0]);
	ldm_set_cloexec(stderrPipe[1]);

	posix_spawn_file_actions_t actions;
	int faErr = posix_spawn_file_actions_init(&actions);
	if (faErr != 0) {
		ldm_close_fd_if_open(&stdoutPipe[0]);
		ldm_close_fd_if_open(&stdoutPipe[1]);
		ldm_close_fd_if_open(&stderrPipe[0]);
		ldm_close_fd_if_open(&stderrPipe[1]);
		return ldm_make_pre_spawn_failure(execPath, args, 0, 0, 0, faErr, 0);
	}

	faErr = posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
	if (faErr == 0) {
		faErr = posix_spawn_file_actions_adddup2(&actions, stdoutPipe[1], STDOUT_FILENO);
	}
	if (faErr == 0) {
		faErr = posix_spawn_file_actions_adddup2(&actions, stderrPipe[1], STDERR_FILENO);
	}
	int closeCandidates[4] = { stdoutPipe[0], stdoutPipe[1], stderrPipe[0], stderrPipe[1] };
	for (size_t i = 0; i < 4 && faErr == 0; i++) {
		int fd = closeCandidates[i];
		if (fd != STDIN_FILENO && fd != STDOUT_FILENO && fd != STDERR_FILENO) {
			faErr = posix_spawn_file_actions_addclose(&actions, fd);
		}
	}
	if (faErr != 0) {
		posix_spawn_file_actions_destroy(&actions);
		ldm_close_fd_if_open(&stdoutPipe[0]);
		ldm_close_fd_if_open(&stdoutPipe[1]);
		ldm_close_fd_if_open(&stderrPipe[0]);
		ldm_close_fd_if_open(&stderrPipe[1]);
		return ldm_make_pre_spawn_failure(execPath, args, 0, 0, 0, faErr, 0);
	}

	posix_spawnattr_t attr;
	int attrInitErr = posix_spawnattr_init(&attr);
	if (attrInitErr != 0) {
		posix_spawn_file_actions_destroy(&actions);
		ldm_close_fd_if_open(&stdoutPipe[0]);
		ldm_close_fd_if_open(&stdoutPipe[1]);
		ldm_close_fd_if_open(&stderrPipe[0]);
		ldm_close_fd_if_open(&stderrPipe[1]);
		return ldm_make_pre_spawn_failure(execPath, args, attrInitErr, 0, 0, 0, 0);
	}

	int flagsErr = posix_spawnattr_setflags(&attr, (short)POSIX_SPAWN_CLOEXEC_DEFAULT);
	if (flagsErr != 0) {
		posix_spawnattr_destroy(&attr);
		posix_spawn_file_actions_destroy(&actions);
		ldm_close_fd_if_open(&stdoutPipe[0]);
		ldm_close_fd_if_open(&stdoutPipe[1]);
		ldm_close_fd_if_open(&stderrPipe[0]);
		ldm_close_fd_if_open(&stderrPipe[1]);
		return ldm_make_pre_spawn_failure(execPath, args, flagsErr, 0, 0, 0, 0);
	}

	int personaErr = posix_spawnattr_set_persona_np(&attr, 99, POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE);
	int personaUidErr = posix_spawnattr_set_persona_uid_np(&attr, 0);
	int personaGidErr = posix_spawnattr_set_persona_gid_np(&attr, 0);
	if (personaErr != 0 || personaUidErr != 0 || personaGidErr != 0) {
		posix_spawnattr_destroy(&attr);
		posix_spawn_file_actions_destroy(&actions);
		ldm_close_fd_if_open(&stdoutPipe[0]);
		ldm_close_fd_if_open(&stdoutPipe[1]);
		ldm_close_fd_if_open(&stderrPipe[0]);
		ldm_close_fd_if_open(&stderrPipe[1]);
		return ldm_make_pre_spawn_failure(execPath, args, personaErr, personaUidErr, personaGidErr, 0, 0);
	}

	NSUInteger argc = 1U + args.count;
	char **argv = calloc(argc + 1U, sizeof(char *));
	NSString *pathEnv = (jbRootPath.length > 0)
		? [NSString stringWithFormat:@"PATH=%@/usr/bin:%@/bin:/usr/bin:/bin:/usr/sbin:/sbin", jbRootPath, jbRootPath]
		: @"PATH=/usr/bin:/bin:/usr/sbin:/sbin";
	const char *pathEnvCStr = pathEnv.UTF8String;
	char *pathEnvDup = pathEnvCStr ? strdup(pathEnvCStr) : NULL;

	BOOL allocOK = (argv != NULL && pathEnvDup != NULL);
	if (allocOK) {
		const char *execCStr = execPath.fileSystemRepresentation;
		if (!execCStr) {
			allocOK = NO;
		} else {
			argv[0] = strdup(execCStr);
			if (!argv[0]) {
				allocOK = NO;
			}
		}
		for (NSUInteger i = 0; allocOK && i < args.count; i++) {
			const char *argCStr = args[i].UTF8String;
			if (!argCStr) {
				allocOK = NO;
				break;
			}
			argv[i + 1U] = strdup(argCStr);
			if (!argv[i + 1U]) {
				allocOK = NO;
				break;
			}
		}
	}

	if (!allocOK) {
		posix_spawnattr_destroy(&attr);
		posix_spawn_file_actions_destroy(&actions);
		ldm_free_spawn_strings(argv, argc, pathEnvDup);
		ldm_close_fd_if_open(&stdoutPipe[0]);
		ldm_close_fd_if_open(&stdoutPipe[1]);
		ldm_close_fd_if_open(&stderrPipe[0]);
		ldm_close_fd_if_open(&stderrPipe[1]);
		return ldm_make_pre_spawn_failure(execPath, args, 0, 0, 0, 0, ENOMEM);
	}

	char *envp[] = {
		pathEnvDup,
		(char *)"HOME=/var/root",
		(char *)"USER=root",
		NULL
	};

	uint64_t startMs = ldm_now_ms();
	uint64_t deadlineMs = ldm_add_ms_saturated(startMs, effectiveTimeoutMs);

	pid_t pid = 0;
	int spawnErr = posix_spawn(&pid, argv[0], &actions, &attr, argv, envp);

	posix_spawnattr_destroy(&attr);
	posix_spawn_file_actions_destroy(&actions);
	ldm_free_spawn_strings(argv, argc, pathEnvDup);

	ldm_close_fd_if_open(&stdoutPipe[1]);
	ldm_close_fd_if_open(&stderrPipe[1]);

	if (spawnErr != 0) {
		ldm_close_fd_if_open(&stdoutPipe[0]);
		ldm_close_fd_if_open(&stderrPipe[0]);
		uint64_t elapsedMs = ldm_now_ms() - startMs;
		return [[LaunchDaemonCommandResult alloc] initWithExecutablePath:execPath
		                                                       arguments:args
		                                                  commandDisplay:commandDisplay
		                                                      personaErr:personaErr
		                                                   personaUidErr:personaUidErr
		                                                   personaGidErr:personaGidErr
		                                                  fileActionsErr:0
		                                                        spawnErr:spawnErr
		                                                        childPID:pid
		                                                        timedOut:NO
		                                                          reaped:NO
		                                                  exitedNormally:NO
		                                                        exitCode:0
		                                                      termSignal:0
		                                                       elapsedMs:elapsedMs
		                                                    stdoutString:@""
		                                                    stderrString:@""
		                                                 stdoutTruncated:NO
		                                                 stderrTruncated:NO];
	}

	ldm_set_nonblock(stdoutPipe[0]);
	ldm_set_nonblock(stderrPipe[0]);

	NSMutableData *outData = [NSMutableData data];
	NSMutableData *errData = [NSMutableData data];
	BOOL outOpen = YES;
	BOOL errOpen = YES;
	BOOL outTruncated = NO;
	BOOL errTruncated = NO;
	BOOL timedOut = NO;
	BOOL killedForTimeout = NO;

	while (outOpen || errOpen) {
		uint64_t nowMs = ldm_now_ms();
		if (nowMs >= deadlineMs) {
			timedOut = YES;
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
		int pollMs = (remMs > (uint64_t)kLDMPollSliceMs) ? kLDMPollSliceMs : (int)remMs;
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
			if (!ldm_drain_fd(stdoutPipe[0], outData, kLDMMaxCaptureBytes, &outTruncated)) {
				outOpen = NO;
			}
		}
		if (errIdx >= 0 && (fds[errIdx].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL))) {
			if (!ldm_drain_fd(stderrPipe[0], errData, kLDMMaxCaptureBytes, &errTruncated)) {
				errOpen = NO;
			}
		}
	}

	ldm_close_fd_if_open(&stdoutPipe[0]);
	ldm_close_fd_if_open(&stderrPipe[0]);

	int status = 0;
	BOOL reaped = NO;
	uint64_t reapDeadlineMs = killedForTimeout
		? ldm_add_ms_saturated(ldm_now_ms(), kLDMReapGraceAfterKillMs)
		: deadlineMs;
	if (pid > 0) {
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

			uint64_t nowMs = ldm_now_ms();
			if (!killedForTimeout && nowMs >= deadlineMs) {
				timedOut = YES;
				kill(pid, SIGKILL);
				killedForTimeout = YES;
				reapDeadlineMs = ldm_add_ms_saturated(nowMs, kLDMReapGraceAfterKillMs);
			} else if (killedForTimeout && nowMs >= reapDeadlineMs) {
				break;
			}
			usleep(10000);
		}
	}

	uint64_t elapsedMs = ldm_now_ms() - startMs;
	BOOL exitedNormally = NO;
	int exitCode = 0;
	int termSignal = 0;
	if (reaped) {
		if (WIFEXITED(status)) {
			exitedNormally = YES;
			exitCode = WEXITSTATUS(status);
		} else if (WIFSIGNALED(status)) {
			exitedNormally = NO;
			termSignal = WTERMSIG(status);
			exitCode = 128 + termSignal;
		} else {
			exitedNormally = NO;
			exitCode = -1;
		}
	}

	return [[LaunchDaemonCommandResult alloc] initWithExecutablePath:execPath
	                                                       arguments:args
	                                                  commandDisplay:commandDisplay
	                                                      personaErr:personaErr
	                                                   personaUidErr:personaUidErr
	                                                   personaGidErr:personaGidErr
	                                                  fileActionsErr:0
	                                                        spawnErr:0
	                                                        childPID:pid
	                                                        timedOut:timedOut
	                                                          reaped:reaped
	                                                  exitedNormally:exitedNormally
	                                                        exitCode:exitCode
	                                                      termSignal:termSignal
	                                                       elapsedMs:elapsedMs
	                                                    stdoutString:ldm_decode_output(outData)
	                                                    stderrString:ldm_decode_output(errData)
	                                                 stdoutTruncated:outTruncated
	                                                 stderrTruncated:errTruncated];
}

static BOOL ldm_parse_strict_long(NSString *token, long *outValue) {
	if (token.length == 0 || !outValue) {
		return NO;
	}
	const char *cStr = token.UTF8String;
	if (!cStr || cStr[0] == '\0' || cStr[0] == '+' || isspace((unsigned char)cStr[0])) {
		return NO;
	}
	errno = 0;
	char *endPtr = NULL;
	long val = strtol(cStr, &endPtr, 10);
	if (endPtr == cStr || endPtr == NULL || *endPtr != '\0' || errno == ERANGE) {
		return NO;
	}
	*outValue = val;
	return YES;
}

@implementation LaunchDaemonCommandResult

- (instancetype)initWithExecutablePath:(NSString *)executablePath
                             arguments:(NSArray<NSString *> *)arguments
                        commandDisplay:(NSString *)commandDisplay
                            personaErr:(int)personaErr
                         personaUidErr:(int)personaUidErr
                         personaGidErr:(int)personaGidErr
                        fileActionsErr:(int)fileActionsErr
                              spawnErr:(int)spawnErr
                              childPID:(pid_t)childPID
                              timedOut:(BOOL)timedOut
                                reaped:(BOOL)reaped
                        exitedNormally:(BOOL)exitedNormally
                              exitCode:(int)exitCode
                            termSignal:(int)termSignal
                             elapsedMs:(uint64_t)elapsedMs
                          stdoutString:(NSString *)stdoutString
                          stderrString:(NSString *)stderrString
                       stdoutTruncated:(BOOL)stdoutTruncated
                       stderrTruncated:(BOOL)stderrTruncated {
	self = [super init];
	if (self) {
		_executablePath = [executablePath copy];
		_arguments = [arguments copy];
		_commandDisplay = [commandDisplay copy];
		_personaErr = personaErr;
		_personaUidErr = personaUidErr;
		_personaGidErr = personaGidErr;
		_fileActionsErr = fileActionsErr;
		_spawnErr = spawnErr;
		_childPID = childPID;
		_timedOut = timedOut;
		_reaped = reaped;
		_exitedNormally = exitedNormally;
		_exitCode = exitCode;
		_termSignal = termSignal;
		_elapsedMs = elapsedMs;
		_stdoutString = [stdoutString copy];
		_stderrString = [stderrString copy];
		_stdoutTruncated = stdoutTruncated;
		_stderrTruncated = stderrTruncated;
	}
	return self;
}

- (BOOL)succeeded {
	return (self.personaErr == 0 &&
	        self.personaUidErr == 0 &&
	        self.personaGidErr == 0 &&
	        self.fileActionsErr == 0 &&
	        self.spawnErr == 0 &&
	        !self.timedOut &&
	        self.exitedNormally &&
	        self.exitCode == 0);
}

- (NSString *)formattedDiagnosticSummary {
	NSMutableArray<NSString *> *parts = [NSMutableArray array];
	[parts addObject:[NSString stringWithFormat:@"命令: %@", self.commandDisplay]];
	if (self.executablePath.length > 0) {
		[parts addObject:[NSString stringWithFormat:@"可执行文件: %@", self.executablePath]];
	}

	NSMutableArray<NSString *> *statusDetails = [NSMutableArray array];
	if (self.fileActionsErr != 0) {
		[statusDetails addObject:[NSString stringWithFormat:@"fileActionsErr=%d (%@)", self.fileActionsErr, ldm_strerror(self.fileActionsErr)]];
	}
	if (self.personaErr != 0) {
		[statusDetails addObject:[NSString stringWithFormat:@"personaErr=%d (%@)", self.personaErr, ldm_strerror(self.personaErr)]];
	}
	if (self.personaUidErr != 0) {
		[statusDetails addObject:[NSString stringWithFormat:@"personaUidErr=%d (%@)", self.personaUidErr, ldm_strerror(self.personaUidErr)]];
	}
	if (self.personaGidErr != 0) {
		[statusDetails addObject:[NSString stringWithFormat:@"personaGidErr=%d (%@)", self.personaGidErr, ldm_strerror(self.personaGidErr)]];
	}
	if (self.spawnErr != 0) {
		[statusDetails addObject:[NSString stringWithFormat:@"spawnErr=%d (%@)", self.spawnErr, ldm_strerror(self.spawnErr)]];
	}
	if (self.timedOut) {
		[statusDetails addObject:@"已超时(SIGKILL)"];
	}
	if (self.childPID > 0) {
		[statusDetails addObject:[NSString stringWithFormat:@"PID=%d", (int)self.childPID]];
	}
	if (self.reaped) {
		if (self.exitedNormally) {
			[statusDetails addObject:[NSString stringWithFormat:@"退出码=%d", self.exitCode]];
		} else if (self.termSignal > 0) {
			[statusDetails addObject:[NSString stringWithFormat:@"信号=%d (等效退出码=%d)", self.termSignal, self.exitCode]];
		} else {
			[statusDetails addObject:[NSString stringWithFormat:@"异常退出(exitCode=%d)", self.exitCode]];
		}
	} else if (self.childPID > 0) {
		[statusDetails addObject:@"未完成回收"];
	}
	[statusDetails addObject:[NSString stringWithFormat:@"耗时=%llums", (unsigned long long)self.elapsedMs]];
	[parts addObject:[NSString stringWithFormat:@"状态: %@", [statusDetails componentsJoinedByString:@", "]]];

	NSString *outTag = self.stdoutTruncated ? @"stdout(已截断)" : @"stdout";
	NSString *outBody = (self.stdoutString.length > 0) ? self.stdoutString : @"(空)";
	[parts addObject:[NSString stringWithFormat:@"%@: %@", outTag, outBody]];

	NSString *errTag = self.stderrTruncated ? @"stderr(已截断)" : @"stderr";
	NSString *errBody = (self.stderrString.length > 0) ? self.stderrString : @"(空)";
	[parts addObject:[NSString stringWithFormat:@"%@: %@", errTag, errBody]];

	return [parts componentsJoinedByString:@"\n"];
}

@end

@implementation LaunchDaemonJobInfo

- (instancetype)initWithLabel:(NSString *)label
                       hasPID:(BOOL)hasPID
                          pid:(pid_t)pid
            hasLastExitStatus:(BOOL)hasLastExitStatus
               lastExitStatus:(int)lastExitStatus {
	self = [super init];
	if (self) {
		_label = [label copy];
		_hasPID = hasPID;
		_pid = hasPID ? pid : 0;
		_hasLastExitStatus = hasLastExitStatus;
		_lastExitStatus = hasLastExitStatus ? lastExitStatus : 0;
	}
	return self;
}

@end

@implementation LaunchDaemonRuntimeStatus

- (instancetype)initWithLabel:(NSString *)label
                        state:(LaunchDaemonRunState)state
                   isDisabled:(BOOL)isDisabled
                     isLoaded:(BOOL)isLoaded
                    isRunning:(BOOL)isRunning
                       hasPID:(BOOL)hasPID
                          pid:(pid_t)pid
            hasLastExitStatus:(BOOL)hasLastExitStatus
               lastExitStatus:(int)lastExitStatus {
	self = [super init];
	if (self) {
		_label = [label copy];
		_state = state;
		_isDisabled = isDisabled;
		_isLoaded = isLoaded;
		_isRunning = isRunning;
		_hasPID = hasPID;
		_pid = hasPID ? pid : 0;
		_hasLastExitStatus = hasLastExitStatus;
		_lastExitStatus = hasLastExitStatus ? lastExitStatus : 0;
	}
	return self;
}

- (NSString *)stateDisplayText {
	switch (self.state) {
		case LaunchDaemonRunStateRunning:
			return @"运行中";
		case LaunchDaemonRunStateRunningDisabled:
			return @"运行中（已禁用）";
		case LaunchDaemonRunStateLoaded:
			return @"已加载";
		case LaunchDaemonRunStateDisabled:
			return @"已禁用";
		case LaunchDaemonRunStateUnloaded:
		default:
			return @"未加载";
	}
}

@end

@implementation LaunchDaemonServiceStateSnapshot

- (instancetype)initWithDisabledLabels:(NSSet<NSString *> *)disabledLabels
               explicitlyEnabledLabels:(NSSet<NSString *> *)explicitlyEnabledLabels
                           jobsByLabel:(NSDictionary<NSString *, LaunchDaemonJobInfo *> *)jobsByLabel
                   printDisabledResult:(LaunchDaemonCommandResult *)printDisabledResult
                            listResult:(LaunchDaemonCommandResult *)listResult
                          errorMessage:(nullable NSString *)errorMessage {
	self = [super init];
	if (self) {
		_disabledLabels = [disabledLabels copy];
		_explicitlyEnabledLabels = [explicitlyEnabledLabels copy];
		_jobsByLabel = [jobsByLabel copy];
		_printDisabledResult = printDisabledResult;
		_listResult = listResult;
		_errorMessage = [errorMessage copy];
	}
	return self;
}

- (BOOL)succeeded {
	return self.printDisabledResult.succeeded && self.listResult.succeeded;
}

- (LaunchDaemonRuntimeStatus *)statusForLabel:(NSString *)label {
	LaunchDaemonJobInfo *jobInfo = (label.length > 0) ? self.jobsByLabel[label] : nil;
	BOOL isDisabled = (label.length > 0) ? [self.disabledLabels containsObject:label] : NO;
	LaunchDaemonRunState state = [LaunchDaemonManager resolveStateWithJobInfo:jobInfo isDisabled:isDisabled];
	BOOL isLoaded = (jobInfo != nil);
	BOOL isRunning = (jobInfo != nil && jobInfo.hasPID && jobInfo.pid > 0);
	BOOL hasPID = (jobInfo != nil) ? jobInfo.hasPID : NO;
	pid_t pid = isRunning ? jobInfo.pid : 0;
	BOOL hasLastExitStatus = (jobInfo != nil) ? jobInfo.hasLastExitStatus : NO;
	int lastExitStatus = hasLastExitStatus ? jobInfo.lastExitStatus : 0;
	return [[LaunchDaemonRuntimeStatus alloc] initWithLabel:label
	                                                  state:state
	                                             isDisabled:isDisabled
	                                               isLoaded:isLoaded
	                                              isRunning:isRunning
	                                                 hasPID:hasPID
	                                                    pid:pid
	                                      hasLastExitStatus:hasLastExitStatus
	                                         lastExitStatus:lastExitStatus];
}

@end

@implementation LaunchDaemonOperationResult

- (instancetype)initWithLabel:(NSString *)label
                targetEnabled:(BOOL)targetEnabled
                    succeeded:(BOOL)succeeded
                  stepResults:(NSArray<LaunchDaemonCommandResult *> *)stepResults
            refreshedSnapshot:(nullable LaunchDaemonServiceStateSnapshot *)refreshedSnapshot
                 errorSummary:(nullable NSString *)errorSummary {
	self = [super init];
	if (self) {
		_label = [label copy];
		_targetEnabled = targetEnabled;
		_succeeded = succeeded;
		_stepResults = [stepResults copy];
		_refreshedSnapshot = refreshedSnapshot;
		_errorSummary = [errorSummary copy];
	}
	return self;
}

@end

@interface LaunchDaemonManager ()
@property (nonatomic, strong, readonly) dispatch_queue_t serialQueue;
@end

@implementation LaunchDaemonManager

+ (instancetype)sharedManager {
	static LaunchDaemonManager *instance = nil;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		instance = [[LaunchDaemonManager alloc] init];
	});
	return instance;
}

- (instancetype)init {
	self = [super init];
	if (self) {
		_serialQueue = dispatch_queue_create("com.cocoatop.launchdaemon.manager", DISPATCH_QUEUE_SERIAL);
	}
	return self;
}

+ (LaunchDaemonRunState)resolveStateWithJobInfo:(nullable LaunchDaemonJobInfo *)jobInfo
                                     isDisabled:(BOOL)isDisabled {
	if (jobInfo != nil && jobInfo.hasPID && jobInfo.pid > 0) {
		return isDisabled ? LaunchDaemonRunStateRunningDisabled : LaunchDaemonRunStateRunning;
	}
	if (isDisabled) {
		return LaunchDaemonRunStateDisabled;
	}
	if (jobInfo != nil) {
		return LaunchDaemonRunStateLoaded;
	}
	return LaunchDaemonRunStateUnloaded;
}

+ (NSSet<NSString *> *)parseDisabledLabelsFromPrintDisabledOutput:(NSString *)output
                                          explicitlyEnabledLabels:(NSSet<NSString *> * _Nullable * _Nullable)outEnabledLabels {
	NSMutableSet<NSString *> *disabled = [NSMutableSet set];
	NSMutableSet<NSString *> *enabled = [NSMutableSet set];
	NSCharacterSet *trimSet = [NSCharacterSet whitespaceAndNewlineCharacterSet];

	[output enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
		(void)stop;
		NSString *trimmed = [line stringByTrimmingCharactersInSet:trimSet];
		if (trimmed.length == 0) {
			return;
		}
		if ([trimmed hasPrefix:@"#"] ||
		    [trimmed hasPrefix:@"//"] ||
		    [trimmed hasPrefix:@";"] ||
		    [trimmed hasPrefix:@"{"] ||
		    [trimmed hasPrefix:@"}"]) {
			return;
		}

		NSRange arrowRange = [trimmed rangeOfString:@"=>"];
		if (arrowRange.location == NSNotFound) {
			return;
		}

		NSString *left = [[trimmed substringToIndex:arrowRange.location] stringByTrimmingCharactersInSet:trimSet];
		if (left.length < 2 || ![left hasPrefix:@"\""] || ![left hasSuffix:@"\""]) {
			return;
		}
		NSString *label = [left substringWithRange:NSMakeRange(1, left.length - 2)];
		if (label.length == 0 || [label containsString:@"\""]) {
			return;
		}

		NSString *right = [[trimmed substringFromIndex:NSMaxRange(arrowRange)] stringByTrimmingCharactersInSet:trimSet];
		if (right.length > 0) {
			unichar last = [right characterAtIndex:right.length - 1];
			if (last == ';' || last == ',') {
				right = [[right substringToIndex:right.length - 1] stringByTrimmingCharactersInSet:trimSet];
			}
		}

		NSString *rightLower = right.lowercaseString;
		if ([rightLower isEqualToString:@"disabled"] || [rightLower isEqualToString:@"true"]) {
			[disabled addObject:label];
			[enabled removeObject:label];
		} else if ([rightLower isEqualToString:@"enabled"] || [rightLower isEqualToString:@"false"]) {
			[enabled addObject:label];
			[disabled removeObject:label];
		}
	}];

	if (outEnabledLabels != NULL) {
		*outEnabledLabels = [enabled copy];
	}
	return [disabled copy];
}

+ (NSDictionary<NSString *, LaunchDaemonJobInfo *> *)parseJobsFromLaunchctlListOutput:(NSString *)output {
	NSMutableDictionary<NSString *, LaunchDaemonJobInfo *> *jobs = [NSMutableDictionary dictionary];
	NSCharacterSet *trimSet = [NSCharacterSet whitespaceAndNewlineCharacterSet];
	NSCharacterSet *wsSet = [NSCharacterSet whitespaceCharacterSet];

	[output enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
		(void)stop;
		NSString *trimmed = [line stringByTrimmingCharactersInSet:trimSet];
		if (trimmed.length == 0) {
			return;
		}

		NSString *pidToken = nil;
		NSString *statusToken = nil;
		NSString *labelToken = nil;

		NSArray<NSString *> *tabColumns = [trimmed componentsSeparatedByString:@"\t"];
		if (tabColumns.count >= 3) {
			pidToken = [tabColumns[0] stringByTrimmingCharactersInSet:wsSet];
			statusToken = [tabColumns[1] stringByTrimmingCharactersInSet:wsSet];
			if (tabColumns.count == 3) {
				labelToken = [tabColumns[2] stringByTrimmingCharactersInSet:wsSet];
			} else {
				NSArray<NSString *> *tail = [tabColumns subarrayWithRange:NSMakeRange(2, tabColumns.count - 2)];
				labelToken = [[tail componentsJoinedByString:@"\t"] stringByTrimmingCharactersInSet:wsSet];
			}
		} else {
			NSRange wsRange = [trimmed rangeOfCharacterFromSet:wsSet];
			if (wsRange.location == NSNotFound) {
				return;
			}
			pidToken = [trimmed substringToIndex:wsRange.location];
			NSString *afterPid = [[trimmed substringFromIndex:wsRange.location] stringByTrimmingCharactersInSet:wsSet];
			wsRange = [afterPid rangeOfCharacterFromSet:wsSet];
			if (wsRange.location == NSNotFound) {
				return;
			}
			statusToken = [afterPid substringToIndex:wsRange.location];
			labelToken = [[afterPid substringFromIndex:wsRange.location] stringByTrimmingCharactersInSet:wsSet];
		}

		if (pidToken.length == 0 || statusToken.length == 0 || labelToken.length == 0) {
			return;
		}
		if ([pidToken caseInsensitiveCompare:@"PID"] == NSOrderedSame &&
		    [statusToken caseInsensitiveCompare:@"Status"] == NSOrderedSame &&
		    [labelToken caseInsensitiveCompare:@"Label"] == NSOrderedSame) {
			return;
		}

		BOOL hasPID = NO;
		pid_t pidValue = 0;
		if (![pidToken isEqualToString:@"-"]) {
			long parsedPID = 0;
			if (!ldm_parse_strict_long(pidToken, &parsedPID) || parsedPID <= 0 || parsedPID > INT_MAX) {
				return;
			}
			hasPID = YES;
			pidValue = (pid_t)parsedPID;
		}

		BOOL hasLastExitStatus = NO;
		int lastExitStatusValue = 0;
		if (![statusToken isEqualToString:@"-"]) {
			long parsedStatus = 0;
			if (!ldm_parse_strict_long(statusToken, &parsedStatus) || parsedStatus < INT_MIN || parsedStatus > INT_MAX) {
				return;
			}
			hasLastExitStatus = YES;
			lastExitStatusValue = (int)parsedStatus;
		}

		LaunchDaemonJobInfo *info = [[LaunchDaemonJobInfo alloc] initWithLabel:labelToken
		                                                                hasPID:hasPID
		                                                                   pid:pidValue
		                                                     hasLastExitStatus:hasLastExitStatus
		                                                        lastExitStatus:lastExitStatusValue];
		jobs[labelToken] = info;
	}];

	return [jobs copy];
}

- (LaunchDaemonServiceStateSnapshot *)fetchServiceStateSnapshotSyncWithLocation:(JBRootLocation *)location {
	NSString *launchctlPath = (location.launchctlPath.length > 0) ? location.launchctlPath : @"";
	NSString *jbRootPath = location.jbRootPath;

	NSArray<NSString *> *printDisabledArgs = @[@"print-disabled", @"system"];
	NSArray<NSString *> *listArgs = @[@"list"];

	if (launchctlPath.length == 0) {
		LaunchDaemonCommandResult *pdErr = ldm_make_pre_spawn_failure(@"", printDisabledArgs, 0, 0, 0, 0, EINVAL);
		LaunchDaemonCommandResult *listErr = ldm_make_pre_spawn_failure(@"", listArgs, 0, 0, 0, 0, EINVAL);
		NSString *errMsg = [NSString stringWithFormat:@"未定位到有效的 launchctl 可执行文件路径\n\n%@\n\n%@",
		                    [pdErr formattedDiagnosticSummary],
		                    [listErr formattedDiagnosticSummary]];
		return [[LaunchDaemonServiceStateSnapshot alloc] initWithDisabledLabels:[NSSet set]
		                                                explicitlyEnabledLabels:[NSSet set]
		                                                            jobsByLabel:@{}
		                                                    printDisabledResult:pdErr
		                                                             listResult:listErr
		                                                           errorMessage:errMsg];
	}

	LaunchDaemonCommandResult *printDisabledResult = ldm_run_root_command(launchctlPath, printDisabledArgs, jbRootPath, kLaunchDaemonDefaultTimeoutMs);
	LaunchDaemonCommandResult *listResult = ldm_run_root_command(launchctlPath, listArgs, jbRootPath, kLaunchDaemonDefaultTimeoutMs);

	NSSet<NSString *> *disabledLabels = [NSSet set];
	NSSet<NSString *> *explicitlyEnabledLabels = [NSSet set];
	if (printDisabledResult.succeeded) {
		NSSet<NSString *> *parsedEnabled = nil;
		disabledLabels = [LaunchDaemonManager parseDisabledLabelsFromPrintDisabledOutput:printDisabledResult.stdoutString
		                                                         explicitlyEnabledLabels:&parsedEnabled];
		explicitlyEnabledLabels = parsedEnabled ?: [NSSet set];
	}

	NSDictionary<NSString *, LaunchDaemonJobInfo *> *jobsByLabel = @{};
	if (listResult.succeeded) {
		jobsByLabel = [LaunchDaemonManager parseJobsFromLaunchctlListOutput:listResult.stdoutString];
	}

	NSMutableArray<NSString *> *errorParts = [NSMutableArray array];
	if (!printDisabledResult.succeeded) {
		[errorParts addObject:[printDisabledResult formattedDiagnosticSummary]];
	}
	if (!listResult.succeeded) {
		[errorParts addObject:[listResult formattedDiagnosticSummary]];
	}
	NSString *errorMessage = (errorParts.count > 0) ? [errorParts componentsJoinedByString:@"\n\n"] : nil;

	return [[LaunchDaemonServiceStateSnapshot alloc] initWithDisabledLabels:disabledLabels
	                                                explicitlyEnabledLabels:explicitlyEnabledLabels
	                                                            jobsByLabel:jobsByLabel
	                                                    printDisabledResult:printDisabledResult
	                                                             listResult:listResult
	                                                           errorMessage:errorMessage];
}

- (void)fetchServiceStateSnapshotWithLocation:(JBRootLocation *)location
                                   completion:(void (^)(LaunchDaemonServiceStateSnapshot *snapshot))completion {
	dispatch_async(self.serialQueue, ^{
		LaunchDaemonServiceStateSnapshot *snapshot = [self fetchServiceStateSnapshotSyncWithLocation:location];
		dispatch_async(dispatch_get_main_queue(), ^{
			completion(snapshot);
		});
	});
}

- (void)setDaemonEnabled:(BOOL)enabled
                   label:(NSString *)label
               plistPath:(NSString *)plistPath
                location:(JBRootLocation *)location
              completion:(void (^)(LaunchDaemonOperationResult *result))completion {
	dispatch_async(self.serialQueue, ^{
		NSString *safeLabel = (label.length > 0) ? label : @"";
		NSString *launchctlPath = (location.launchctlPath.length > 0) ? location.launchctlPath : @"";
		NSString *normalizedPlistPath = (plistPath.length > 0) ? [JBRootLocator normalizeSystemPath:plistPath] : @"";

		NSString *validationError = nil;
		if (safeLabel.length == 0) {
			validationError = @"操作失败：守护进程 Label 不能为空";
		} else if (launchctlPath.length == 0) {
			validationError = @"操作失败：未定位到有效的 launchctl 可执行文件路径";
		} else if (enabled) {
			if (normalizedPlistPath.length == 0) {
				validationError = @"开启失败：plist 文件路径不能为空";
			} else {
				BOOL isDir = NO;
				BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:normalizedPlistPath isDirectory:&isDir];
				if (!exists || isDir) {
					validationError = [NSString stringWithFormat:@"开启失败：plist 文件不存在或为目录：%@", normalizedPlistPath];
				}
			}
		}

		if (validationError != nil) {
			LaunchDaemonOperationResult *invalidResult = [[LaunchDaemonOperationResult alloc] initWithLabel:safeLabel
			                                                                                  targetEnabled:enabled
			                                                                                      succeeded:NO
			                                                                                    stepResults:@[]
			                                                                              refreshedSnapshot:nil
			                                                                                   errorSummary:validationError];
			dispatch_async(dispatch_get_main_queue(), ^{
				completion(invalidResult);
			});
			return;
		}

		NSString *serviceTarget = [NSString stringWithFormat:@"system/%@", safeLabel];
		NSMutableArray<LaunchDaemonCommandResult *> *stepResults = [NSMutableArray arrayWithCapacity:2];

		if (enabled) {
			LaunchDaemonCommandResult *enableResult = ldm_run_root_command(launchctlPath, @[@"enable", serviceTarget], location.jbRootPath, kLaunchDaemonDefaultTimeoutMs);
			[stepResults addObject:enableResult];
			if (enableResult.succeeded) {
				LaunchDaemonCommandResult *bootstrapResult = ldm_run_root_command(launchctlPath, @[@"bootstrap", @"system", normalizedPlistPath], location.jbRootPath, kLaunchDaemonDefaultTimeoutMs);
				[stepResults addObject:bootstrapResult];
			}
		} else {
			LaunchDaemonCommandResult *disableResult = ldm_run_root_command(launchctlPath, @[@"disable", serviceTarget], location.jbRootPath, kLaunchDaemonDefaultTimeoutMs);
			[stepResults addObject:disableResult];
			if (disableResult.succeeded) {
				LaunchDaemonCommandResult *bootoutResult = ldm_run_root_command(launchctlPath, @[@"bootout", serviceTarget], location.jbRootPath, kLaunchDaemonDefaultTimeoutMs);
				[stepResults addObject:bootoutResult];
			}
		}

		BOOL allSucceeded = (stepResults.count > 0);
		NSMutableArray<NSString *> *errorParts = [NSMutableArray array];
		for (LaunchDaemonCommandResult *step in stepResults) {
			if (!step.succeeded) {
				allSucceeded = NO;
				[errorParts addObject:[step formattedDiagnosticSummary]];
			}
		}
		NSString *errorSummary = allSucceeded ? nil : [errorParts componentsJoinedByString:@"\n\n"];

		LaunchDaemonServiceStateSnapshot *refreshedSnapshot = [self fetchServiceStateSnapshotSyncWithLocation:location];
		LaunchDaemonOperationResult *opResult = [[LaunchDaemonOperationResult alloc] initWithLabel:safeLabel
		                                                                             targetEnabled:enabled
		                                                                                 succeeded:allSucceeded
		                                                                               stepResults:stepResults
		                                                                         refreshedSnapshot:refreshedSnapshot
		                                                                              errorSummary:errorSummary];
		dispatch_async(dispatch_get_main_queue(), ^{
			completion(opResult);
		});
	});
}

@end
