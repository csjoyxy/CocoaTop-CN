#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class JBRootLocation;

FOUNDATION_EXPORT NSErrorDomain const LaunchDaemonItemErrorDomain;

typedef NS_ENUM(NSInteger, LaunchDaemonItemErrorCode) {
	LaunchDaemonItemErrorDirectoryNotFound = 1,
	LaunchDaemonItemErrorDirectoryEnumerationFailed = 2
};

@interface LaunchDaemonItem : NSObject

@property (nonatomic, copy, readonly) NSString *plistPath;
@property (nonatomic, copy, readonly) NSString *fileName;
@property (nonatomic, assign, readonly) BOOL parseSucceeded;
@property (nonatomic, copy, readonly, nullable) NSString *parseError;

@property (nonatomic, copy, readonly) NSString *label;
@property (nonatomic, assign, readonly) BOOL hasExplicitLabel;
@property (nonatomic, copy, readonly, nullable) NSString *program;
@property (nonatomic, copy, readonly) NSArray<NSString *> *programArguments;
@property (nonatomic, copy, readonly, nullable) NSString *executablePath;
@property (nonatomic, copy, readonly) NSArray<NSString *> *candidateExecutablePaths;
@property (nonatomic, copy, readonly) NSString *commandLineDisplay;
@property (nonatomic, copy, readonly, nullable) NSString *userName;
@property (nonatomic, copy, readonly, nullable) NSString *groupName;
@property (nonatomic, assign, readonly) BOOL hasRunAtLoad;
@property (nonatomic, assign, readonly) BOOL runAtLoad;
@property (nonatomic, assign, readonly) BOOL hasKeepAlive;
@property (nonatomic, assign, readonly) BOOL keepAliveEnabled;
@property (nonatomic, assign, readonly) BOOL keepAliveIsDictionary;
@property (nonatomic, copy, readonly) NSString *keepAliveSummary;
@property (nonatomic, assign, readonly) BOOL hasPlistDisabledKey;
@property (nonatomic, assign, readonly) BOOL plistDisabledValue;
@property (nonatomic, copy, readonly, nullable) NSString *workingDirectory;
@property (nonatomic, copy, readonly, nullable) NSString *standardOutPath;
@property (nonatomic, copy, readonly, nullable) NSString *standardErrorPath;
@property (nonatomic, copy, readonly) NSDictionary<NSString *, id> *rawPlistDictionary;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

+ (instancetype)itemFromPlistPath:(NSString *)plistPath
                       jbRootPath:(nullable NSString *)jbRootPath;

+ (NSArray<LaunchDaemonItem *> *)scanLaunchDaemonsInLocation:(JBRootLocation *)location
                                                       error:(NSError * _Nullable * _Nullable)outError;

@end

NS_ASSUME_NONNULL_END
