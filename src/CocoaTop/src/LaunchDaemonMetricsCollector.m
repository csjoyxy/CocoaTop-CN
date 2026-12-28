#import "LaunchDaemonMetricsCollector.h"
#import "JBRootLocator.h"
#import "LaunchDaemonItem.h"
#import "LaunchDaemonManager.h"
#import "Proc.h"
#import "RootHelperManager.h"
#import "sys/libproc.h"

#include <limits.h>
#include <mach/mach_time.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/param.h>

extern int proc_listallpids(void *buffer, int buffersize);

static const uint32_t kLDMMaxSnapshotRecords = 65536U;

static double ldm_mach_ticks_to_seconds(uint64_t ticks) {
	static mach_timebase_info_data_t tb = {0, 0};
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		mach_timebase_info(&tb);
		if (tb.denom == 0) {
			tb.numer = 1;
			tb.denom = 1;
		}
	});
	uint64_t q = ticks / tb.denom;
	uint64_t r = ticks % tb.denom;
	double ns = (double)q * (double)tb.numer + ((double)r * (double)tb.numer) / (double)tb.denom;
	return ns / 1000000000.0;
}

static unsigned int ldm_compute_pcpu_tenths(uint64_t timeDelta, uint64_t sampleDelta) {
	if (sampleDelta == 0) {
		return 0U;
	}
	double scaledCPU = (double)timeDelta * 1000.0 / (double)sampleDelta;
	if (!isfinite(scaledCPU) || scaledCPU <= 0.0) {
		return 0U;
	}
	return (scaledCPU < (double)UINT_MAX) ? (unsigned int)(scaledCPU + 0.5) : UINT_MAX;
}

static NSString * _Nullable ldm_normalized_pid_path(pid_t pid) {
	if (pid <= 0) {
		return nil;
	}
	char pathBuf[MAXPATHLEN * 4];
	int pathLen = proc_pidpath((int)pid, pathBuf, (uint32_t)sizeof(pathBuf));
	if (pathLen <= 0 || (size_t)pathLen >= sizeof(pathBuf)) {
		return nil;
	}
	NSString *execPath = [[NSString alloc] initWithBytes:pathBuf
	                                              length:(NSUInteger)pathLen
	                                            encoding:NSUTF8StringEncoding];
	if (!execPath) {
		execPath = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:pathBuf
		                                                                       length:(NSUInteger)pathLen];
	}
	if (execPath.length == 0) {
		return nil;
	}
	NSString *normalized = [JBRootLocator normalizeSystemPath:execPath];
	return (normalized.length > 0) ? normalized : nil;
}

static NSSet<NSString *> *ldm_generic_interpreter_names(void) {
	static NSSet<NSString *> *names = nil;
	static dispatch_once_t onceToken;
	dispatch_once(&onceToken, ^{
		names = [NSSet setWithArray:@[
			@"sh",
			@"bash",
			@"zsh",
			@"dash",
			@"csh",
			@"tcsh",
			@"env",
			@"python",
			@"python3",
			@"perl",
			@"ruby",
			@"osascript"
		]];
	});
	return names;
}

static BOOL ldm_is_generic_interpreter_path(NSString * _Nullable path) {
	if (path.length == 0) {
		return YES;
	}
	NSString *baseName = path.lastPathComponent.lowercaseString;
	if (baseName.length == 0) {
		return YES;
	}
	return [ldm_generic_interpreter_names() containsObject:baseName];
}

static NSArray<NSString *> *ldm_filtered_candidate_paths(LaunchDaemonItem *item,
                                                         NSString * _Nullable jbRootPath) {
	NSArray<NSString *> *rawCandidates = item.candidateExecutablePaths;
	if (rawCandidates.count == 0 && item.executablePath.length > 0) {
		rawCandidates = [JBRootLocator candidateExecutablePathsForCommandPath:item.executablePath
		                                                           jbRootPath:jbRootPath];
	}
	if (rawCandidates.count == 0) {
		return @[];
	}

	NSMutableArray<NSString *> *filtered = [NSMutableArray arrayWithCapacity:rawCandidates.count];
	NSMutableSet<NSString *> *seen = [NSMutableSet setWithCapacity:rawCandidates.count];
	for (NSString *rawPath in rawCandidates) {
		if (rawPath.length == 0) {
			continue;
		}
		NSString *normalized = [JBRootLocator normalizeSystemPath:rawPath];
		if (normalized.length == 0 || [seen containsObject:normalized]) {
			continue;
		}
		if (ldm_is_generic_interpreter_path(normalized)) {
			continue;
		}
		[seen addObject:normalized];
		[filtered addObject:normalized];
	}
	return [filtered copy];
}

static NSArray<NSNumber *> * _Nullable ldm_list_all_live_pids(void) {
	int estimated = proc_listallpids(NULL, 0);
	if (estimated <= 0) {
		return nil;
	}

	int maxCap = INT_MAX / (int)sizeof(pid_t);
	if (estimated > maxCap - 128) {
		return nil;
	}
	int cap = estimated + 128;
	if (cap <= 0 || cap > maxCap) {
		return nil;
	}

	int bufBytes = cap * (int)sizeof(pid_t);
	pid_t *pids = (pid_t *)calloc((size_t)cap, sizeof(pid_t));
	if (!pids) {
		return nil;
	}

	int actualCount = proc_listallpids(pids, bufBytes);
	NSMutableArray<NSNumber *> *result = nil;
	if (actualCount > 0) {
		int limit = (actualCount < cap) ? actualCount : cap;
		result = [NSMutableArray arrayWithCapacity:(NSUInteger)limit];
		NSMutableSet<NSNumber *> *seen = [NSMutableSet setWithCapacity:(NSUInteger)limit];
		for (int i = 0; i < limit; i++) {
			pid_t pid = pids[i];
			if (pid <= 0) {
				continue;
			}
			NSNumber *num = @(pid);
			if (![seen containsObject:num]) {
				[seen addObject:num];
				[result addObject:num];
			}
		}
		[result sortUsingSelector:@selector(compare:)];
	}
	free(pids);
	return result ? [result copy] : nil;
}

@interface LDMProcessBaseline : NSObject

@property (nonatomic, assign) pid_t pid;
@property (nonatomic, assign) uint64_t procStartAbstime;
@property (nonatomic, assign) BOOL hasKinfoStartTime;
@property (nonatomic, assign) int64_t startTimeSec;
@property (nonatomic, assign) int64_t startTimeUsec;
@property (nonatomic, assign) BOOL hasCPUTicks;
@property (nonatomic, assign) BOOL usedTaskInfo;
@property (nonatomic, assign) uint64_t totalCPUTicks;
@property (nonatomic, assign) uint64_t sampleTime;
@property (nonatomic, assign) BOOL hasRusage;
@property (nonatomic, assign) uint64_t interruptWakeups;

@end

@implementation LDMProcessBaseline
@end

@implementation LaunchDaemonProcessMetrics

- (instancetype)initWithLabel:(NSString *)label
                          pid:(pid_t)pid
        matchedByFallbackPath:(BOOL)matchedByFallbackPath
                  hasCPUDelta:(BOOL)hasCPUDelta
                   pcpuTenths:(unsigned int)pcpuTenths
              hasWakeupsDelta:(BOOL)hasWakeupsDelta
           interruptWakeupsHz:(double)interruptWakeupsHz
        totalInterruptWakeups:(uint64_t)totalInterruptWakeups
                    hasMemory:(BOOL)hasMemory
          physicalMemoryBytes:(uint64_t)physicalMemoryBytes
     usedResidentSizeFallback:(BOOL)usedResidentSizeFallback
             procStartAbstime:(uint64_t)procStartAbstime
       resolvedExecutablePath:(nullable NSString *)resolvedExecutablePath {
	self = [super init];
	if (self) {
		_label = [label copy];
		_pid = pid;
		_matchedByFallbackPath = matchedByFallbackPath;
		_hasCPUDelta = hasCPUDelta;
		_pcpuTenths = pcpuTenths;
		_cpuPercent = (double)pcpuTenths / 10.0;
		_hasWakeupsDelta = hasWakeupsDelta;
		_interruptWakeupsHz = (isfinite(interruptWakeupsHz) && interruptWakeupsHz > 0.0) ? interruptWakeupsHz : 0.0;
		_totalInterruptWakeups = totalInterruptWakeups;
		_hasMemory = hasMemory;
		_physicalMemoryBytes = physicalMemoryBytes;
		_usedResidentSizeFallback = usedResidentSizeFallback;
		_procStartAbstime = procStartAbstime;
		_resolvedExecutablePath = [resolvedExecutablePath copy];
	}
	return self;
}

- (NSString *)formattedCPUString {
	return [NSString stringWithFormat:@"%.1f%%", self.cpuPercent];
}

- (NSString *)formattedWakeupsString {
	double hz = (isfinite(self.interruptWakeupsHz) && self.interruptWakeupsHz > 0.0) ? self.interruptWakeupsHz : 0.0;
	return [NSString stringWithFormat:@"%.1f Hz", hz];
}

- (NSString *)formattedMemoryString {
	if (!self.hasMemory) {
		return @"--";
	}
	long long clampedBytes = (self.physicalMemoryBytes <= (uint64_t)LLONG_MAX)
		? (long long)self.physicalMemoryBytes
		: LLONG_MAX;
	return [NSByteCountFormatter stringFromByteCount:clampedBytes
	                                      countStyle:NSByteCountFormatterCountStyleMemory];
}

- (NSString *)formattedCompactSummary {
	return [NSString stringWithFormat:@"CPU %@ · 唤醒 %@ · 内存 %@",
	        [self formattedCPUString],
	        [self formattedWakeupsString],
	        [self formattedMemoryString]];
}

@end

@implementation LaunchDaemonMetricsSampleResult

- (instancetype)initWithSucceeded:(BOOL)succeeded
               usedNativeFallback:(BOOL)usedNativeFallback
               skippedBecauseBusy:(BOOL)skippedBecauseBusy
                       sampleTime:(uint64_t)sampleTime
                   metricsByLabel:(NSDictionary<NSString *, LaunchDaemonProcessMetrics *> *)metricsByLabel
                     errorMessage:(nullable NSString *)errorMessage {
	self = [super init];
	if (self) {
		_succeeded = succeeded;
		_usedNativeFallback = usedNativeFallback;
		_skippedBecauseBusy = skippedBecauseBusy;
		_sampleTime = sampleTime;
		_metricsByLabel = [metricsByLabel copy];
		_errorMessage = [errorMessage copy];
	}
	return self;
}

@end

@interface LaunchDaemonMetricsCollector () {
	_Atomic(uint64_t) _atomicGeneration;
}

@property (nonatomic, strong) dispatch_queue_t workQueue;
@property (nonatomic, assign) BOOL samplingInFlight;
@property (nonatomic, assign) uint64_t inFlightGeneration;
@property (nonatomic, strong) NSMutableDictionary<NSString *, LDMProcessBaseline *> *baselinesByLabel;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSData *> *cachedHelperRecordsByPID;
@property (nonatomic, assign) uint64_t cachedHelperSampleTime;

@end

@implementation LaunchDaemonMetricsCollector

- (instancetype)init {
	self = [super init];
	if (self) {
		atomic_init(&_atomicGeneration, 0ULL);
		_workQueue = dispatch_queue_create("com.cocoatop.launchdaemon.metrics", DISPATCH_QUEUE_SERIAL);
		_samplingInFlight = NO;
		_inFlightGeneration = 0ULL;
		_baselinesByLabel = [NSMutableDictionary dictionary];
		_cachedHelperRecordsByPID = [NSMutableDictionary dictionary];
		_cachedHelperSampleTime = 0ULL;
	}
	return self;
}

- (void)dealloc {
	atomic_fetch_add_explicit(&_atomicGeneration, 1ULL, memory_order_acq_rel);
}

- (void)resetBaselines {
	__weak typeof(self) weakSelf = self;
	dispatch_async(self.workQueue, ^{
		LaunchDaemonMetricsCollector *strongSelf = weakSelf;
		if (!strongSelf) {
			return;
		}
		[strongSelf.baselinesByLabel removeAllObjects];
		[strongSelf.cachedHelperRecordsByPID removeAllObjects];
		strongSelf.cachedHelperSampleTime = 0ULL;
	});
}

- (void)cancelPendingAndReset {
	atomic_fetch_add_explicit(&_atomicGeneration, 1ULL, memory_order_acq_rel);
	__weak typeof(self) weakSelf = self;
	dispatch_async(self.workQueue, ^{
		LaunchDaemonMetricsCollector *strongSelf = weakSelf;
		if (!strongSelf) {
			return;
		}
		[strongSelf.baselinesByLabel removeAllObjects];
		[strongSelf.cachedHelperRecordsByPID removeAllObjects];
		strongSelf.cachedHelperSampleTime = 0ULL;
	});
}

- (nullable PSProc *)buildProcForPID:(pid_t)pid iconSize:(CGFloat)iconSize {
	if (pid <= 0) {
		return nil;
	}
	__block BOOL found = NO;
	__block struct CocoaTopProcessRecord recordCopy;
	__block uint64_t sampleTimeCopy = 0ULL;
	memset(&recordCopy, 0, sizeof(recordCopy));

	dispatch_sync(self.workQueue, ^{
		NSData *recordData = self.cachedHelperRecordsByPID[@(pid)];
		if (recordData != nil &&
		    recordData.bytes != NULL &&
		    recordData.length == sizeof(struct CocoaTopProcessRecord)) {
			memcpy(&recordCopy, recordData.bytes, sizeof(struct CocoaTopProcessRecord));
			sampleTimeCopy = self.cachedHelperSampleTime;
			found = YES;
		}
	});

	if (!found) {
		return nil;
	}

	PSProc *proc = [PSProc psProcWithKinfo:&recordCopy.kinfo iconSize:iconSize];
	if (!proc || proc.pid != pid) {
		return nil;
	}
	[proc updateWithProcessMetrics:&recordCopy.metrics sampleTime:sampleTimeCopy];
	return (proc.pid == pid) ? proc : nil;
}

- (LaunchDaemonProcessMetrics *)buildMetricsOnQueueForLabel:(NSString *)label
                                                        pid:(pid_t)pid
                                      matchedByFallbackPath:(BOOL)matchedByFallbackPath
                                               resolvedPath:(nullable NSString *)resolvedPath
                                                   hasKinfo:(BOOL)hasKinfo
                                                      kinfo:(const struct kinfo_proc * _Nullable)kinfo
                                                hasTaskInfo:(BOOL)hasTaskInfo
                                                   taskinfo:(const struct proc_taskinfo * _Nullable)taskinfo
                                                  hasRusage:(BOOL)hasRusage
                                                     rusage:(const struct rusage_info_v2 * _Nullable)rusage
                                                 sampleTime:(uint64_t)sampleTime
                                              nextBaselines:(NSMutableDictionary<NSString *, LDMProcessBaseline *> *)nextBaselines {
	uint64_t procStartAbstime = (hasRusage && rusage != NULL) ? rusage->ri_proc_start_abstime : 0ULL;
	BOOL hasKinfoStartTime = (hasKinfo && kinfo != NULL);
	int64_t startTimeSec = hasKinfoStartTime ? (int64_t)kinfo->kp_proc.p_starttime.tv_sec : 0;
	int64_t startTimeUsec = hasKinfoStartTime ? (int64_t)kinfo->kp_proc.p_starttime.tv_usec : 0;

	BOOL hasCPUTicks = NO;
	BOOL usedTaskInfo = NO;
	uint64_t totalCPUTicks = 0ULL;
	if (hasTaskInfo && taskinfo != NULL) {
		hasCPUTicks = YES;
		usedTaskInfo = YES;
		totalCPUTicks = taskinfo->pti_total_user + taskinfo->pti_total_system;
	} else if (hasRusage && rusage != NULL) {
		hasCPUTicks = YES;
		usedTaskInfo = NO;
		totalCPUTicks = rusage->ri_user_time + rusage->ri_system_time;
	}

	uint64_t totalInterruptWakeups = (hasRusage && rusage != NULL) ? rusage->ri_interrupt_wkups : 0ULL;

	BOOL hasMemory = NO;
	uint64_t physicalMemoryBytes = 0ULL;
	BOOL usedResidentSizeFallback = NO;
	if (hasRusage && rusage != NULL && rusage->ri_phys_footprint > 0ULL) {
		hasMemory = YES;
		physicalMemoryBytes = rusage->ri_phys_footprint;
		usedResidentSizeFallback = NO;
	} else if (hasRusage && rusage != NULL && rusage->ri_resident_size > 0ULL) {
		hasMemory = YES;
		physicalMemoryBytes = rusage->ri_resident_size;
		usedResidentSizeFallback = YES;
	} else if (hasTaskInfo && taskinfo != NULL && taskinfo->pti_resident_size > 0ULL) {
		hasMemory = YES;
		physicalMemoryBytes = taskinfo->pti_resident_size;
		usedResidentSizeFallback = YES;
	}

	LDMProcessBaseline *prev = self.baselinesByLabel[label];
	BOOL sameInstance = NO;
	if (prev != nil && prev.pid == pid && sampleTime > prev.sampleTime) {
		if (procStartAbstime > 0ULL && prev.procStartAbstime > 0ULL) {
			sameInstance = (procStartAbstime == prev.procStartAbstime);
		} else if (hasKinfoStartTime && prev.hasKinfoStartTime) {
			sameInstance = (startTimeSec == prev.startTimeSec && startTimeUsec == prev.startTimeUsec);
		}
	}

	BOOL hasCPUDelta = NO;
	unsigned int pcpuTenths = 0U;
	if (sameInstance &&
	    hasCPUTicks &&
	    prev.hasCPUTicks &&
	    usedTaskInfo == prev.usedTaskInfo &&
	    totalCPUTicks >= prev.totalCPUTicks) {
		uint64_t timeDelta = totalCPUTicks - prev.totalCPUTicks;
		uint64_t sampleDelta = sampleTime - prev.sampleTime;
		pcpuTenths = ldm_compute_pcpu_tenths(timeDelta, sampleDelta);
		hasCPUDelta = YES;
	}

	BOOL hasWakeupsDelta = NO;
	double interruptWakeupsHz = 0.0;
	if (sameInstance &&
	    hasRusage &&
	    prev.hasRusage &&
	    totalInterruptWakeups >= prev.interruptWakeups) {
		uint64_t sampleDelta = sampleTime - prev.sampleTime;
		double dtSec = ldm_mach_ticks_to_seconds(sampleDelta);
		if (isfinite(dtSec) && dtSec > 0.0) {
			uint64_t wkupDelta = totalInterruptWakeups - prev.interruptWakeups;
			double hz = (double)wkupDelta / dtSec;
			if (isfinite(hz) && hz >= 0.0) {
				interruptWakeupsHz = hz;
				hasWakeupsDelta = YES;
			}
		}
	}

	LDMProcessBaseline *next = [LDMProcessBaseline new];
	next.pid = pid;
	next.procStartAbstime = procStartAbstime;
	next.hasKinfoStartTime = hasKinfoStartTime;
	next.startTimeSec = startTimeSec;
	next.startTimeUsec = startTimeUsec;
	next.hasCPUTicks = hasCPUTicks;
	next.usedTaskInfo = usedTaskInfo;
	next.totalCPUTicks = totalCPUTicks;
	next.sampleTime = sampleTime;
	next.hasRusage = hasRusage;
	next.interruptWakeups = totalInterruptWakeups;
	nextBaselines[label] = next;

	return [[LaunchDaemonProcessMetrics alloc] initWithLabel:label
	                                                     pid:pid
	                                   matchedByFallbackPath:matchedByFallbackPath
	                                             hasCPUDelta:hasCPUDelta
	                                              pcpuTenths:pcpuTenths
	                                         hasWakeupsDelta:hasWakeupsDelta
	                                      interruptWakeupsHz:interruptWakeupsHz
	                                   totalInterruptWakeups:totalInterruptWakeups
	                                               hasMemory:hasMemory
	                                     physicalMemoryBytes:physicalMemoryBytes
	                                usedResidentSizeFallback:usedResidentSizeFallback
	                                        procStartAbstime:procStartAbstime
	                                  resolvedExecutablePath:resolvedPath];
}

- (LaunchDaemonMetricsSampleResult *)processHelperSnapshotOnQueueWithRecordsData:(NSData *)recordsData
                                                                     recordCount:(uint32_t)recordCount
                                                                      sampleTime:(uint64_t)sampleTime
                                                                           items:(NSArray<LaunchDaemonItem *> *)items
                                                                   stateSnapshot:(nullable LaunchDaemonServiceStateSnapshot *)stateSnapshot
                                                                      jbRootPath:(nullable NSString *)jbRootPath {
	const struct CocoaTopProcessRecord *records = (const struct CocoaTopProcessRecord *)recordsData.bytes;
	size_t expectedBytes = (size_t)recordCount * sizeof(struct CocoaTopProcessRecord);
	if (records == NULL || recordsData.length < expectedBytes) {
		return [self processNativeFallbackOnQueueWithItems:items
		                                     stateSnapshot:stateSnapshot
		                                        jbRootPath:jbRootPath];
	}
	uint64_t effectiveSampleTime = (sampleTime > 0ULL) ? sampleTime : mach_absolute_time();

	[self.cachedHelperRecordsByPID removeAllObjects];
	self.cachedHelperSampleTime = effectiveSampleTime;

	NSMutableDictionary<NSNumber *, NSNumber *> *recordIndexByPID = [NSMutableDictionary dictionaryWithCapacity:(NSUInteger)recordCount];
	for (uint32_t i = 0; i < recordCount; i++) {
		pid_t pid = records[i].kinfo.kp_proc.p_pid;
		if (pid <= 0) {
			continue;
		}
		NSNumber *pidNum = @(pid);
		if (recordIndexByPID[pidNum] == nil) {
			recordIndexByPID[pidNum] = @(i);
			NSData *copyData = [NSData dataWithBytes:&records[i] length:sizeof(struct CocoaTopProcessRecord)];
			if (copyData != nil) {
				self.cachedHelperRecordsByPID[pidNum] = copyData;
			}
		}
	}

	NSMutableArray<LaunchDaemonItem *> *uniqueItems = [NSMutableArray arrayWithCapacity:items.count];
	NSMutableSet<NSString *> *seenLabels = [NSMutableSet setWithCapacity:items.count];
	NSMutableDictionary<NSString *, NSNumber *> *authoritativePIDByLabel = [NSMutableDictionary dictionary];
	NSMutableSet<NSNumber *> *claimedPIDs = [NSMutableSet set];
	NSMutableArray<LaunchDaemonItem *> *fallbackItems = [NSMutableArray array];
	NSMutableDictionary<NSString *, NSArray<NSString *> *> *candidatesByLabel = [NSMutableDictionary dictionary];

	for (LaunchDaemonItem *item in items) {
		NSString *label = item.label;
		if (label.length == 0 || [seenLabels containsObject:label]) {
			continue;
		}
		[seenLabels addObject:label];
		[uniqueItems addObject:item];

		LaunchDaemonJobInfo *job = stateSnapshot.jobsByLabel[label];
		if (job != nil && job.hasPID && job.pid > 0) {
			NSNumber *pidNum = @(job.pid);
			authoritativePIDByLabel[label] = pidNum;
			[claimedPIDs addObject:pidNum];
		} else {
			NSArray<NSString *> *filtered = ldm_filtered_candidate_paths(item, jbRootPath);
			if (filtered.count > 0) {
				[fallbackItems addObject:item];
				candidatesByLabel[label] = filtered;
			}
		}
	}

	NSMutableDictionary<NSString *, LaunchDaemonProcessMetrics *> *metricsByLabel = [NSMutableDictionary dictionary];
	NSMutableDictionary<NSString *, LDMProcessBaseline *> *nextBaselines = [NSMutableDictionary dictionary];

	// Stage 1: Authoritative Label -> PID match from launchctl list.
	for (LaunchDaemonItem *item in uniqueItems) {
		NSString *label = item.label;
		NSNumber *pidNum = authoritativePIDByLabel[label];
		if (pidNum == nil) {
			continue;
		}
		pid_t pid = (pid_t)pidNum.intValue;
		NSNumber *idxNum = recordIndexByPID[pidNum];
		NSString *resolvedPath = ldm_normalized_pid_path(pid);
		if (idxNum != nil) {
			uint32_t idx = idxNum.unsignedIntValue;
			if (idx < recordCount) {
				const struct CocoaTopProcessRecord *rec = &records[idx];
				LaunchDaemonProcessMetrics *metrics =
					[self buildMetricsOnQueueForLabel:label
					                              pid:pid
					            matchedByFallbackPath:NO
					                     resolvedPath:resolvedPath
					                         hasKinfo:YES
					                            kinfo:&rec->kinfo
					                      hasTaskInfo:(rec->metrics.taskinfo_valid != 0)
					                         taskinfo:&rec->metrics.taskinfo
					                        hasRusage:(rec->metrics.rusage_valid != 0)
					                           rusage:&rec->metrics.rusage
					                       sampleTime:effectiveSampleTime
					                    nextBaselines:nextBaselines];
				metricsByLabel[label] = metrics;
				continue;
			}
		}

		struct rusage_info_v2 rusage;
		memset(&rusage, 0, sizeof(rusage));
		if (proc_pid_rusage((int)pid, RUSAGE_INFO_V2, &rusage) == 0) {
			LaunchDaemonProcessMetrics *metrics =
				[self buildMetricsOnQueueForLabel:label
				                              pid:pid
				            matchedByFallbackPath:NO
				                     resolvedPath:resolvedPath
				                         hasKinfo:NO
				                            kinfo:NULL
				                      hasTaskInfo:NO
				                         taskinfo:NULL
				                        hasRusage:YES
				                           rusage:&rusage
				                       sampleTime:effectiveSampleTime
				                    nextBaselines:nextBaselines];
			metricsByLabel[label] = metrics;
		}
	}

	// Stage 2: Normalized executable path fallback match for items without authoritative PID.
	if (fallbackItems.count > 0) {
		NSMutableDictionary<NSString *, NSMutableArray<NSNumber *> *> *unclaimedPIDsByPath = [NSMutableDictionary dictionary];
		for (uint32_t i = 0; i < recordCount; i++) {
			pid_t pid = records[i].kinfo.kp_proc.p_pid;
			if (pid <= 0) {
				continue;
			}
			NSNumber *pidNum = @(pid);
			if ([claimedPIDs containsObject:pidNum]) {
				continue;
			}
			NSString *normPath = ldm_normalized_pid_path(pid);
			if (normPath.length == 0) {
				continue;
			}
			NSMutableArray<NSNumber *> *list = unclaimedPIDsByPath[normPath];
			if (!list) {
				list = [NSMutableArray array];
				unclaimedPIDsByPath[normPath] = list;
			}
			[list addObject:pidNum];
		}

		for (NSMutableArray<NSNumber *> *list in unclaimedPIDsByPath.allValues) {
			if (list.count > 1) {
				[list sortUsingSelector:@selector(compare:)];
			}
		}

		for (LaunchDaemonItem *item in fallbackItems) {
			NSString *label = item.label;
			NSArray<NSString *> *candidates = candidatesByLabel[label];
			NSNumber *matchedPIDNum = nil;
			NSString *matchedPath = nil;

			for (NSString *candidatePath in candidates) {
				NSArray<NSNumber *> *matchingPIDs = unclaimedPIDsByPath[candidatePath];
				for (NSNumber *pidNum in matchingPIDs) {
					if (![claimedPIDs containsObject:pidNum]) {
						matchedPIDNum = pidNum;
						matchedPath = candidatePath;
						break;
					}
				}
				if (matchedPIDNum != nil) {
					break;
				}
			}

			if (matchedPIDNum == nil) {
				continue;
			}
			[claimedPIDs addObject:matchedPIDNum];
			pid_t pid = (pid_t)matchedPIDNum.intValue;
			NSNumber *idxNum = recordIndexByPID[matchedPIDNum];
			if (idxNum != nil) {
				uint32_t idx = idxNum.unsignedIntValue;
				if (idx < recordCount) {
					const struct CocoaTopProcessRecord *rec = &records[idx];
					LaunchDaemonProcessMetrics *metrics =
						[self buildMetricsOnQueueForLabel:label
						                              pid:pid
						            matchedByFallbackPath:YES
						                     resolvedPath:matchedPath
						                         hasKinfo:YES
						                            kinfo:&rec->kinfo
						                      hasTaskInfo:(rec->metrics.taskinfo_valid != 0)
						                         taskinfo:&rec->metrics.taskinfo
						                        hasRusage:(rec->metrics.rusage_valid != 0)
						                           rusage:&rec->metrics.rusage
						                       sampleTime:effectiveSampleTime
						                    nextBaselines:nextBaselines];
					metricsByLabel[label] = metrics;
				}
			}
		}
	}

	self.baselinesByLabel = nextBaselines;

	return [[LaunchDaemonMetricsSampleResult alloc] initWithSucceeded:YES
	                                               usedNativeFallback:NO
	                                               skippedBecauseBusy:NO
	                                                       sampleTime:effectiveSampleTime
	                                                   metricsByLabel:metricsByLabel
	                                                     errorMessage:nil];
}

- (LaunchDaemonMetricsSampleResult *)processNativeFallbackOnQueueWithItems:(NSArray<LaunchDaemonItem *> *)items
                                                             stateSnapshot:(nullable LaunchDaemonServiceStateSnapshot *)stateSnapshot
                                                                jbRootPath:(nullable NSString *)jbRootPath {
	[self.cachedHelperRecordsByPID removeAllObjects];
	self.cachedHelperSampleTime = 0ULL;

	uint64_t sampleTime = mach_absolute_time();
	NSArray<NSNumber *> *sortedLivePIDs = ldm_list_all_live_pids();
	NSSet<NSNumber *> *livePIDSet = (sortedLivePIDs != nil) ? [NSSet setWithArray:sortedLivePIDs] : [NSSet set];

	NSMutableArray<LaunchDaemonItem *> *uniqueItems = [NSMutableArray arrayWithCapacity:items.count];
	NSMutableSet<NSString *> *seenLabels = [NSMutableSet setWithCapacity:items.count];
	NSMutableDictionary<NSString *, NSNumber *> *authoritativePIDByLabel = [NSMutableDictionary dictionary];
	NSMutableSet<NSNumber *> *claimedPIDs = [NSMutableSet set];
	NSMutableArray<LaunchDaemonItem *> *fallbackItems = [NSMutableArray array];
	NSMutableDictionary<NSString *, NSArray<NSString *> *> *candidatesByLabel = [NSMutableDictionary dictionary];

	for (LaunchDaemonItem *item in items) {
		NSString *label = item.label;
		if (label.length == 0 || [seenLabels containsObject:label]) {
			continue;
		}
		[seenLabels addObject:label];
		[uniqueItems addObject:item];

		LaunchDaemonJobInfo *job = stateSnapshot.jobsByLabel[label];
		if (job != nil && job.hasPID && job.pid > 0) {
			NSNumber *pidNum = @(job.pid);
			authoritativePIDByLabel[label] = pidNum;
			[claimedPIDs addObject:pidNum];
		} else {
			NSArray<NSString *> *filtered = ldm_filtered_candidate_paths(item, jbRootPath);
			if (filtered.count > 0) {
				[fallbackItems addObject:item];
				candidatesByLabel[label] = filtered;
			}
		}
	}

	NSMutableDictionary<NSString *, LaunchDaemonProcessMetrics *> *metricsByLabel = [NSMutableDictionary dictionary];
	NSMutableDictionary<NSString *, LDMProcessBaseline *> *nextBaselines = [NSMutableDictionary dictionary];

	// Stage 1: Authoritative Label -> PID match.
	for (LaunchDaemonItem *item in uniqueItems) {
		NSString *label = item.label;
		NSNumber *pidNum = authoritativePIDByLabel[label];
		if (pidNum == nil) {
			continue;
		}
		pid_t pid = (pid_t)pidNum.intValue;
		struct rusage_info_v2 rusage;
		memset(&rusage, 0, sizeof(rusage));
		BOOL hasRusage = (proc_pid_rusage((int)pid, RUSAGE_INFO_V2, &rusage) == 0);
		if (!hasRusage && ![livePIDSet containsObject:pidNum]) {
			continue;
		}
		NSString *resolvedPath = ldm_normalized_pid_path(pid);
		LaunchDaemonProcessMetrics *metrics =
			[self buildMetricsOnQueueForLabel:label
			                              pid:pid
			            matchedByFallbackPath:NO
			                     resolvedPath:resolvedPath
			                         hasKinfo:NO
			                            kinfo:NULL
			                      hasTaskInfo:NO
			                         taskinfo:NULL
			                        hasRusage:hasRusage
			                           rusage:hasRusage ? &rusage : NULL
			                       sampleTime:sampleTime
			                    nextBaselines:nextBaselines];
		metricsByLabel[label] = metrics;
	}

	// Stage 2: Normalized executable path fallback match using proc_listallpids + proc_pidpath + proc_pid_rusage.
	if (fallbackItems.count > 0 && sortedLivePIDs.count > 0) {
		NSMutableDictionary<NSString *, NSMutableArray<NSNumber *> *> *unclaimedPIDsByPath = [NSMutableDictionary dictionary];
		for (NSNumber *pidNum in sortedLivePIDs) {
			if ([claimedPIDs containsObject:pidNum]) {
				continue;
			}
			pid_t pid = (pid_t)pidNum.intValue;
			NSString *normPath = ldm_normalized_pid_path(pid);
			if (normPath.length == 0) {
				continue;
			}
			NSMutableArray<NSNumber *> *list = unclaimedPIDsByPath[normPath];
			if (!list) {
				list = [NSMutableArray array];
				unclaimedPIDsByPath[normPath] = list;
			}
			[list addObject:pidNum];
		}

		for (LaunchDaemonItem *item in fallbackItems) {
			NSString *label = item.label;
			NSArray<NSString *> *candidates = candidatesByLabel[label];
			NSNumber *matchedPIDNum = nil;
			NSString *matchedPath = nil;

			for (NSString *candidatePath in candidates) {
				NSArray<NSNumber *> *matchingPIDs = unclaimedPIDsByPath[candidatePath];
				for (NSNumber *pidNum in matchingPIDs) {
					if (![claimedPIDs containsObject:pidNum]) {
						matchedPIDNum = pidNum;
						matchedPath = candidatePath;
						break;
					}
				}
				if (matchedPIDNum != nil) {
					break;
				}
			}

			if (matchedPIDNum == nil) {
				continue;
			}
			[claimedPIDs addObject:matchedPIDNum];
			pid_t pid = (pid_t)matchedPIDNum.intValue;

			struct rusage_info_v2 rusage;
			memset(&rusage, 0, sizeof(rusage));
			BOOL hasRusage = (proc_pid_rusage((int)pid, RUSAGE_INFO_V2, &rusage) == 0);
			LaunchDaemonProcessMetrics *metrics =
				[self buildMetricsOnQueueForLabel:label
				                              pid:pid
				            matchedByFallbackPath:YES
				                     resolvedPath:matchedPath
				                         hasKinfo:NO
				                            kinfo:NULL
				                      hasTaskInfo:NO
				                         taskinfo:NULL
				                        hasRusage:hasRusage
				                           rusage:hasRusage ? &rusage : NULL
				                       sampleTime:sampleTime
				                    nextBaselines:nextBaselines];
			metricsByLabel[label] = metrics;
		}
	}

	self.baselinesByLabel = nextBaselines;

	BOOL enumerationSucceeded = (sortedLivePIDs != nil || metricsByLabel.count > 0);
	NSString *errorMessage = enumerationSucceeded ? nil : @"无法通过 RootHelper 或原生 Darwin 接口获取进程列表";
	return [[LaunchDaemonMetricsSampleResult alloc] initWithSucceeded:enumerationSucceeded
	                                               usedNativeFallback:YES
	                                               skippedBecauseBusy:NO
	                                                       sampleTime:sampleTime
	                                                   metricsByLabel:metricsByLabel
	                                                     errorMessage:errorMessage];
}

- (void)collectMetricsForItems:(NSArray<LaunchDaemonItem *> *)items
                 stateSnapshot:(nullable LaunchDaemonServiceStateSnapshot *)stateSnapshot
                    jbRootPath:(nullable NSString *)jbRootPath
                    completion:(void (^)(LaunchDaemonMetricsSampleResult *result))completion {
	NSArray<LaunchDaemonItem *> *itemsCopy = [items copy] ?: @[];
	NSString *jbRootCopy = [jbRootPath copy];
	void (^completionCopy)(LaunchDaemonMetricsSampleResult *) = [completion copy];
	uint64_t reqGen = atomic_load_explicit(&_atomicGeneration, memory_order_acquire);

	__weak typeof(self) weakSelf = self;
	dispatch_async(self.workQueue, ^{
		LaunchDaemonMetricsCollector *strongSelf = weakSelf;
		if (!strongSelf) {
			return;
		}

		uint64_t currentGenBeforeStart = atomic_load_explicit(&strongSelf->_atomicGeneration, memory_order_acquire);
		if (reqGen != currentGenBeforeStart) {
			return;
		}

		if (strongSelf.samplingInFlight) {
			if (completionCopy) {
				LaunchDaemonMetricsSampleResult *busyResult =
					[[LaunchDaemonMetricsSampleResult alloc] initWithSucceeded:NO
					                                        usedNativeFallback:NO
					                                        skippedBecauseBusy:YES
					                                                sampleTime:0ULL
					                                            metricsByLabel:@{}
					                                              errorMessage:nil];
				dispatch_async(dispatch_get_main_queue(), ^{
					LaunchDaemonMetricsCollector *mainSelf = weakSelf;
					if (!mainSelf) {
						return;
					}
					uint64_t finalGen = atomic_load_explicit(&mainSelf->_atomicGeneration, memory_order_acquire);
					if (reqGen != finalGen) {
						return;
					}
					completionCopy(busyResult);
				});
			}
			return;
		}

		strongSelf.samplingInFlight = YES;
		strongSelf.inFlightGeneration = reqGen;

		[[RootHelperManager sharedManager] requestProcessListWithCompletion:^(NSString * _Nullable stdoutString,
		                                                                      NSString * _Nullable stderrString,
		                                                                      NSInteger exitCode) {
			(void)stderrString;

			NSData *copiedRecordsData = nil;
			uint32_t copiedCount = 0U;
			uint64_t copiedSampleTime = 0ULL;
			BOOL helperSnapshotValid = NO;

			if (exitCode == 0) {
				struct CocoaTopProcessSnapshot *snap = [RootHelperManager sharedManager].snapshot;
				if (snap != NULL) {
					uint32_t rawCount = snap->count;
					BOOL countConsistent = YES;
					if (stdoutString.length > 0) {
						NSInteger reportedCount = [stdoutString integerValue];
						countConsistent = (reportedCount > 0 && (uint64_t)reportedCount == (uint64_t)rawCount);
					}
					if (countConsistent &&
					    rawCount > 0U &&
					    rawCount <= kLDMMaxSnapshotRecords &&
					    (size_t)rawCount <= (SIZE_MAX / sizeof(struct CocoaTopProcessRecord))) {
						size_t totalBytes = (size_t)rawCount * sizeof(struct CocoaTopProcessRecord);
						NSMutableData *buffer = [NSMutableData dataWithLength:totalBytes];
						if (buffer != nil && buffer.mutableBytes != NULL) {
							copiedSampleTime = snap->sample_time;
							memcpy(buffer.mutableBytes, snap->records, totalBytes);
							copiedRecordsData = [buffer copy];
							copiedCount = rawCount;
							helperSnapshotValid = YES;
						}
					}
				}
			}

			LaunchDaemonMetricsCollector *callbackSelf = weakSelf;
			if (!callbackSelf) {
				return;
			}

			dispatch_async(callbackSelf.workQueue, ^{
				if (reqGen == callbackSelf.inFlightGeneration) {
					callbackSelf.samplingInFlight = NO;
				}
				uint64_t currentGen = atomic_load_explicit(&callbackSelf->_atomicGeneration, memory_order_acquire);
				if (reqGen != currentGen) {
					return;
				}

				LaunchDaemonMetricsSampleResult *result = nil;
				if (helperSnapshotValid && copiedRecordsData != nil && copiedCount > 0U) {
					result = [callbackSelf processHelperSnapshotOnQueueWithRecordsData:copiedRecordsData
					                                                       recordCount:copiedCount
					                                                        sampleTime:copiedSampleTime
					                                                             items:itemsCopy
					                                                     stateSnapshot:stateSnapshot
					                                                        jbRootPath:jbRootCopy];
				} else {
					result = [callbackSelf processNativeFallbackOnQueueWithItems:itemsCopy
					                                               stateSnapshot:stateSnapshot
					                                                  jbRootPath:jbRootCopy];
				}

				if (!completionCopy) {
					return;
				}
				dispatch_async(dispatch_get_main_queue(), ^{
					LaunchDaemonMetricsCollector *mainSelf = weakSelf;
					if (!mainSelf) {
						return;
					}
					uint64_t finalGen = atomic_load_explicit(&mainSelf->_atomicGeneration, memory_order_acquire);
					if (reqGen != finalGen) {
						return;
					}
					completionCopy(result);
				});
			});
		}];
	});
}

@end
