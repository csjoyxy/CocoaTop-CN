#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSErrorDomain const JBRootLocatorErrorDomain;

typedef NS_ENUM(NSInteger, JBRootLocatorErrorCode) {
	JBRootLocatorErrorNotFound = 1
};

@interface JBRootLocation : NSObject

@property (nonatomic, copy, readonly) NSString *jbRootPath;
@property (nonatomic, copy, readonly) NSString *launchDaemonsDirectory;
@property (nonatomic, copy, readonly) NSString *launchctlPath;
@property (nonatomic, assign, readonly) BOOL launchctlExecutable;
@property (nonatomic, assign, readonly) BOOL launchDaemonsDirectoryExists;
@property (nonatomic, assign, readonly) BOOL matchedActiveProcess;
@property (nonatomic, copy, readonly) NSString *selectionReason;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

- (instancetype)initWithJBRootPath:(NSString *)jbRootPath
               launchctlExecutable:(BOOL)launchctlExecutable
      launchDaemonsDirectoryExists:(BOOL)launchDaemonsDirectoryExists
              matchedActiveProcess:(BOOL)matchedActiveProcess
                   selectionReason:(NSString *)selectionReason NS_DESIGNATED_INITIALIZER;

@end

@interface JBRootLocator : NSObject

+ (nullable JBRootLocation *)locateActiveJBRootWithError:(NSError * _Nullable * _Nullable)outError;
+ (NSString *)normalizeSystemPath:(NSString *)path;
+ (nullable NSString *)extractJBRootFromPath:(NSString *)path;
+ (NSArray<NSString *> *)candidateExecutablePathsForCommandPath:(nullable NSString *)commandPath
                                                     jbRootPath:(nullable NSString *)jbRootPath;

@end

NS_ASSUME_NONNULL_END
