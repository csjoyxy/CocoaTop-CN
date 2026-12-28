#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class LaunchDaemonItem;

typedef NS_ENUM(NSInteger, LaunchDaemonRiskLevel) {
	LaunchDaemonRiskLevelNone = 0,
	LaunchDaemonRiskLevelMedium = 1,
	LaunchDaemonRiskLevelHigh = 2
};

typedef NS_ENUM(NSInteger, LaunchDaemonRiskCategory) {
	LaunchDaemonRiskCategoryNone = 0,
	LaunchDaemonRiskCategoryJailbreakCore = 1,
	LaunchDaemonRiskCategoryInjection = 2,
	LaunchDaemonRiskCategoryRemoteAccess = 3,
	LaunchDaemonRiskCategorySystemTool = 4
};

@interface LaunchDaemonRiskAssessment : NSObject

@property (nonatomic, assign, readonly) LaunchDaemonRiskLevel level;
@property (nonatomic, assign, readonly) LaunchDaemonRiskCategory category;
@property (nonatomic, assign, readonly) BOOL requiresConfirmationBeforeDisable;
@property (nonatomic, copy, readonly) NSString *badgeTitle;
@property (nonatomic, copy, readonly) NSString *categoryTitle;
@property (nonatomic, copy, readonly, nullable) NSString *matchedRule;
@property (nonatomic, copy, readonly) NSString *warningTitle;
@property (nonatomic, copy, readonly) NSString *warningMessage;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

- (instancetype)initWithLevel:(LaunchDaemonRiskLevel)level
                     category:(LaunchDaemonRiskCategory)category
                  matchedRule:(nullable NSString *)matchedRule
                 warningTitle:(NSString *)warningTitle
               warningMessage:(NSString *)warningMessage NS_DESIGNATED_INITIALIZER;

@end

@interface LaunchDaemonRiskAdvisor : NSObject

+ (LaunchDaemonRiskAssessment *)assessDaemonWithLabel:(NSString *)label
                                      executablePaths:(nullable NSArray<NSString *> *)executablePaths
                                           jbRootPath:(nullable NSString *)jbRootPath;

+ (LaunchDaemonRiskAssessment *)assessItem:(LaunchDaemonItem *)item
                                jbRootPath:(nullable NSString *)jbRootPath;

@end

NS_ASSUME_NONNULL_END
