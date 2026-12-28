#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

@class LaunchDaemonItem;
@class LaunchDaemonServiceStateSnapshot;
@class PSProc;

@interface LaunchDaemonProcessMetrics : NSObject

@property (nonatomic, copy, readonly) NSString *label;
@property (nonatomic, assign, readonly) pid_t pid;
@property (nonatomic, assign, readonly) BOOL matchedByFallbackPath;
@property (nonatomic, assign, readonly) BOOL hasCPUDelta;
@property (nonatomic, assign, readonly) unsigned int pcpuTenths;
@property (nonatomic, assign, readonly) double cpuPercent;
@property (nonatomic, assign, readonly) BOOL hasWakeupsDelta;
@property (nonatomic, assign, readonly) double interruptWakeupsHz;
@property (nonatomic, assign, readonly) uint64_t totalInterruptWakeups;
@property (nonatomic, assign, readonly) BOOL hasMemory;
@property (nonatomic, assign, readonly) uint64_t physicalMemoryBytes;
@property (nonatomic, assign, readonly) BOOL usedResidentSizeFallback;
@property (nonatomic, assign, readonly) uint64_t procStartAbstime;
@property (nonatomic, copy, readonly, nullable) NSString *resolvedExecutablePath;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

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
       resolvedExecutablePath:(nullable NSString *)resolvedExecutablePath NS_DESIGNATED_INITIALIZER;

- (NSString *)formattedCPUString;
- (NSString *)formattedWakeupsString;
- (NSString *)formattedMemoryString;
- (NSString *)formattedCompactSummary;

@end

@interface LaunchDaemonMetricsSampleResult : NSObject

@property (nonatomic, assign, readonly) BOOL succeeded;
@property (nonatomic, assign, readonly) BOOL usedNativeFallback;
@property (nonatomic, assign, readonly) BOOL skippedBecauseBusy;
@property (nonatomic, assign, readonly) uint64_t sampleTime;
@property (nonatomic, copy, readonly) NSDictionary<NSString *, LaunchDaemonProcessMetrics *> *metricsByLabel;
@property (nonatomic, copy, readonly, nullable) NSString *errorMessage;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

- (instancetype)initWithSucceeded:(BOOL)succeeded
               usedNativeFallback:(BOOL)usedNativeFallback
               skippedBecauseBusy:(BOOL)skippedBecauseBusy
                       sampleTime:(uint64_t)sampleTime
                   metricsByLabel:(NSDictionary<NSString *, LaunchDaemonProcessMetrics *> *)metricsByLabel
                     errorMessage:(nullable NSString *)errorMessage NS_DESIGNATED_INITIALIZER;

@end

@interface LaunchDaemonMetricsCollector : NSObject

- (void)collectMetricsForItems:(NSArray<LaunchDaemonItem *> *)items
                 stateSnapshot:(nullable LaunchDaemonServiceStateSnapshot *)stateSnapshot
                    jbRootPath:(nullable NSString *)jbRootPath
                    completion:(void (^)(LaunchDaemonMetricsSampleResult *result))completion;

- (void)resetBaselines;
- (void)cancelPendingAndReset;

- (nullable PSProc *)buildProcForPID:(pid_t)pid iconSize:(CGFloat)iconSize;

@end

NS_ASSUME_NONNULL_END
