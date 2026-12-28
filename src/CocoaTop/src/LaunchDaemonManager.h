#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class JBRootLocation;

FOUNDATION_EXPORT const uint64_t kLaunchDaemonDefaultTimeoutMs;

typedef NS_ENUM(NSInteger, LaunchDaemonRunState) {
	LaunchDaemonRunStateUnloaded = 0,
	LaunchDaemonRunStateDisabled = 1,
	LaunchDaemonRunStateLoaded = 2,
	LaunchDaemonRunStateRunning = 3,
	LaunchDaemonRunStateRunningDisabled = 4
};

@interface LaunchDaemonCommandResult : NSObject

@property (nonatomic, copy, readonly) NSString *executablePath;
@property (nonatomic, copy, readonly) NSArray<NSString *> *arguments;
@property (nonatomic, copy, readonly) NSString *commandDisplay;
@property (nonatomic, assign, readonly) int personaErr;
@property (nonatomic, assign, readonly) int personaUidErr;
@property (nonatomic, assign, readonly) int personaGidErr;
@property (nonatomic, assign, readonly) int fileActionsErr;
@property (nonatomic, assign, readonly) int spawnErr;
@property (nonatomic, assign, readonly) pid_t childPID;
@property (nonatomic, assign, readonly) BOOL timedOut;
@property (nonatomic, assign, readonly) BOOL reaped;
@property (nonatomic, assign, readonly) BOOL exitedNormally;
@property (nonatomic, assign, readonly) int exitCode;
@property (nonatomic, assign, readonly) int termSignal;
@property (nonatomic, assign, readonly) uint64_t elapsedMs;
@property (nonatomic, copy, readonly) NSString *stdoutString;
@property (nonatomic, copy, readonly) NSString *stderrString;
@property (nonatomic, assign, readonly) BOOL stdoutTruncated;
@property (nonatomic, assign, readonly) BOOL stderrTruncated;
@property (nonatomic, assign, readonly) BOOL succeeded;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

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
                       stderrTruncated:(BOOL)stderrTruncated NS_DESIGNATED_INITIALIZER;

- (NSString *)formattedDiagnosticSummary;

@end

@interface LaunchDaemonJobInfo : NSObject

@property (nonatomic, copy, readonly) NSString *label;
@property (nonatomic, assign, readonly) BOOL hasPID;
@property (nonatomic, assign, readonly) pid_t pid;
@property (nonatomic, assign, readonly) BOOL hasLastExitStatus;
@property (nonatomic, assign, readonly) int lastExitStatus;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

- (instancetype)initWithLabel:(NSString *)label
                       hasPID:(BOOL)hasPID
                          pid:(pid_t)pid
            hasLastExitStatus:(BOOL)hasLastExitStatus
               lastExitStatus:(int)lastExitStatus NS_DESIGNATED_INITIALIZER;

@end

@interface LaunchDaemonRuntimeStatus : NSObject

@property (nonatomic, copy, readonly) NSString *label;
@property (nonatomic, assign, readonly) LaunchDaemonRunState state;
@property (nonatomic, assign, readonly) BOOL isDisabled;
@property (nonatomic, assign, readonly) BOOL isLoaded;
@property (nonatomic, assign, readonly) BOOL isRunning;
@property (nonatomic, assign, readonly) BOOL hasPID;
@property (nonatomic, assign, readonly) pid_t pid;
@property (nonatomic, assign, readonly) BOOL hasLastExitStatus;
@property (nonatomic, assign, readonly) int lastExitStatus;
@property (nonatomic, copy, readonly) NSString *stateDisplayText;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

- (instancetype)initWithLabel:(NSString *)label
                        state:(LaunchDaemonRunState)state
                   isDisabled:(BOOL)isDisabled
                     isLoaded:(BOOL)isLoaded
                    isRunning:(BOOL)isRunning
                       hasPID:(BOOL)hasPID
                          pid:(pid_t)pid
            hasLastExitStatus:(BOOL)hasLastExitStatus
               lastExitStatus:(int)lastExitStatus NS_DESIGNATED_INITIALIZER;

@end

@interface LaunchDaemonServiceStateSnapshot : NSObject

@property (nonatomic, copy, readonly) NSSet<NSString *> *disabledLabels;
@property (nonatomic, copy, readonly) NSSet<NSString *> *explicitlyEnabledLabels;
@property (nonatomic, copy, readonly) NSDictionary<NSString *, LaunchDaemonJobInfo *> *jobsByLabel;
@property (nonatomic, strong, readonly) LaunchDaemonCommandResult *printDisabledResult;
@property (nonatomic, strong, readonly) LaunchDaemonCommandResult *listResult;
@property (nonatomic, assign, readonly) BOOL succeeded;
@property (nonatomic, copy, readonly, nullable) NSString *errorMessage;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

- (instancetype)initWithDisabledLabels:(NSSet<NSString *> *)disabledLabels
               explicitlyEnabledLabels:(NSSet<NSString *> *)explicitlyEnabledLabels
                           jobsByLabel:(NSDictionary<NSString *, LaunchDaemonJobInfo *> *)jobsByLabel
                   printDisabledResult:(LaunchDaemonCommandResult *)printDisabledResult
                            listResult:(LaunchDaemonCommandResult *)listResult
                          errorMessage:(nullable NSString *)errorMessage NS_DESIGNATED_INITIALIZER;

- (LaunchDaemonRuntimeStatus *)statusForLabel:(NSString *)label;

@end

@interface LaunchDaemonOperationResult : NSObject

@property (nonatomic, copy, readonly) NSString *label;
@property (nonatomic, assign, readonly) BOOL targetEnabled;
@property (nonatomic, assign, readonly) BOOL succeeded;
@property (nonatomic, copy, readonly) NSArray<LaunchDaemonCommandResult *> *stepResults;
@property (nonatomic, strong, readonly, nullable) LaunchDaemonServiceStateSnapshot *refreshedSnapshot;
@property (nonatomic, copy, readonly, nullable) NSString *errorSummary;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

- (instancetype)initWithLabel:(NSString *)label
                targetEnabled:(BOOL)targetEnabled
                    succeeded:(BOOL)succeeded
                  stepResults:(NSArray<LaunchDaemonCommandResult *> *)stepResults
            refreshedSnapshot:(nullable LaunchDaemonServiceStateSnapshot *)refreshedSnapshot
                 errorSummary:(nullable NSString *)errorSummary NS_DESIGNATED_INITIALIZER;

@end

@interface LaunchDaemonManager : NSObject

+ (instancetype)sharedManager;

+ (LaunchDaemonRunState)resolveStateWithJobInfo:(nullable LaunchDaemonJobInfo *)jobInfo
                                     isDisabled:(BOOL)isDisabled;

+ (NSSet<NSString *> *)parseDisabledLabelsFromPrintDisabledOutput:(NSString *)output
                                          explicitlyEnabledLabels:(NSSet<NSString *> * _Nullable * _Nullable)outEnabledLabels;

+ (NSDictionary<NSString *, LaunchDaemonJobInfo *> *)parseJobsFromLaunchctlListOutput:(NSString *)output;

- (void)fetchServiceStateSnapshotWithLocation:(JBRootLocation *)location
                                   completion:(void (^)(LaunchDaemonServiceStateSnapshot *snapshot))completion;

- (void)setDaemonEnabled:(BOOL)enabled
                   label:(NSString *)label
               plistPath:(NSString *)plistPath
                location:(JBRootLocation *)location
              completion:(void (^)(LaunchDaemonOperationResult *result))completion;

@end

NS_ASSUME_NONNULL_END
