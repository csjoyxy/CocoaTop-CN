#import "LaunchDaemonRiskAdvisor.h"
#import "JBRootLocator.h"
#import "LaunchDaemonItem.h"

static NSString *const kRARecoveryNotice = @"本操作不会修改或删除原 .plist 文件，关闭后可随时重新开启恢复。";

static NSString *ra_badge_title(LaunchDaemonRiskLevel level) {
	if (level == LaunchDaemonRiskLevelHigh) {
		return @"高风险";
	}
	if (level == LaunchDaemonRiskLevelMedium) {
		return @"中风险";
	}
	return @"";
}

static NSString *ra_category_title(LaunchDaemonRiskCategory category) {
	if (category == LaunchDaemonRiskCategoryJailbreakCore) {
		return @"越狱核心";
	}
	if (category == LaunchDaemonRiskCategoryInjection) {
		return @"注入/核心补丁";
	}
	if (category == LaunchDaemonRiskCategoryRemoteAccess) {
		return @"SSH 远程服务";
	}
	if (category == LaunchDaemonRiskCategorySystemTool) {
		return @"关键系统工具";
	}
	return @"普通";
}

static NSString * _Nullable ra_relative_path_inside_jbroot(NSString *normPath,
                                                           NSString * _Nullable normJBRoot) {
	if (normPath.length == 0) {
		return nil;
	}
	if (normJBRoot.length > 0 && ![normJBRoot isEqualToString:@"/"]) {
		NSString *prefix = [normJBRoot stringByAppendingString:@"/"];
		if ([normPath hasPrefix:prefix]) {
			NSString *rel = [normPath substringFromIndex:prefix.length];
			if (rel.length > 0) {
				return rel;
			}
		}
	}
	NSString *embeddedRoot = [JBRootLocator extractJBRootFromPath:normPath];
	if (embeddedRoot.length > 0) {
		NSString *prefix = [embeddedRoot stringByAppendingString:@"/"];
		if ([normPath hasPrefix:prefix]) {
			NSString *rel = [normPath substringFromIndex:prefix.length];
			if (rel.length > 0) {
				return rel;
			}
		}
	}
	return nil;
}

static BOOL ra_array_contains_substring(NSArray<NSString *> *values, NSString *needle) {
	if (needle.length == 0) {
		return NO;
	}
	for (NSString *value in values) {
		if ([value containsString:needle]) {
			return YES;
		}
	}
	return NO;
}

static BOOL ra_matches_general_keyword(NSString *lowerLabel,
                                       NSString *lowerFileName,
                                       NSArray<NSString *> *lowerFullPaths,
                                       NSArray<NSString *> *lowerBasenames,
                                       NSString *keyword) {
	if ([lowerLabel containsString:keyword]) {
		return YES;
	}
	if (lowerFileName.length > 0 && [lowerFileName containsString:keyword]) {
		return YES;
	}
	if (ra_array_contains_substring(lowerBasenames, keyword)) {
		return YES;
	}
	return ra_array_contains_substring(lowerFullPaths, keyword);
}

static LaunchDaemonRiskAssessment *ra_make_jailbreak_core_assessment(NSString *matchedRule) {
	NSString *message = [NSString stringWithFormat:@"该服务属于越狱核心进程，关闭后插件与越狱工具可能整体失效，通常需要重启并重新越狱才能恢复。%@",
	                     kRARecoveryNotice];
	return [[LaunchDaemonRiskAssessment alloc] initWithLevel:LaunchDaemonRiskLevelHigh
	                                                category:LaunchDaemonRiskCategoryJailbreakCore
	                                             matchedRule:matchedRule
	                                            warningTitle:@"高风险操作确认"
	                                          warningMessage:message];
}

static LaunchDaemonRiskAssessment *ra_make_injection_assessment(NSString *matchedRule) {
	NSString *message = [NSString stringWithFormat:@"该服务属于注入框架或核心补丁，关闭后相关插件将停止生效，并可能引发 SpringBoard 异常或安全模式。%@",
	                     kRARecoveryNotice];
	return [[LaunchDaemonRiskAssessment alloc] initWithLevel:LaunchDaemonRiskLevelHigh
	                                                category:LaunchDaemonRiskCategoryInjection
	                                             matchedRule:matchedRule
	                                            warningTitle:@"高风险操作确认"
	                                          warningMessage:message];
}

static LaunchDaemonRiskAssessment *ra_make_remote_access_assessment(NSString *matchedRule) {
	NSString *message = [NSString stringWithFormat:@"该服务属于 SSH 远程服务，关闭后若设备卡死将无法通过电脑 SSH 远程排障。%@",
	                     kRARecoveryNotice];
	return [[LaunchDaemonRiskAssessment alloc] initWithLevel:LaunchDaemonRiskLevelMedium
	                                                category:LaunchDaemonRiskCategoryRemoteAccess
	                                             matchedRule:matchedRule
	                                            warningTitle:@"中风险操作确认"
	                                          warningMessage:message];
}

static LaunchDaemonRiskAssessment *ra_make_system_tool_assessment(NSString *matchedRule) {
	NSString *message = [NSString stringWithFormat:@"该服务属于 SHSH 自动备份守护进程，关闭后将暂停后台 SHSH 备份。%@",
	                     kRARecoveryNotice];
	return [[LaunchDaemonRiskAssessment alloc] initWithLevel:LaunchDaemonRiskLevelMedium
	                                                category:LaunchDaemonRiskCategorySystemTool
	                                             matchedRule:matchedRule
	                                            warningTitle:@"中风险操作确认"
	                                          warningMessage:message];
}

@implementation LaunchDaemonRiskAssessment

- (instancetype)initWithLevel:(LaunchDaemonRiskLevel)level
                     category:(LaunchDaemonRiskCategory)category
                  matchedRule:(nullable NSString *)matchedRule
                 warningTitle:(NSString *)warningTitle
               warningMessage:(NSString *)warningMessage {
	self = [super init];
	if (self) {
		_level = level;
		_category = category;
		_requiresConfirmationBeforeDisable = (level != LaunchDaemonRiskLevelNone);
		_badgeTitle = [ra_badge_title(level) copy];
		_categoryTitle = [ra_category_title(category) copy];
		_matchedRule = [matchedRule copy];
		_warningTitle = [warningTitle copy];
		_warningMessage = [warningMessage copy];
	}
	return self;
}

@end

@implementation LaunchDaemonRiskAdvisor

+ (LaunchDaemonRiskAssessment *)assessDaemonWithLabel:(NSString *)label
                                             fileName:(nullable NSString *)fileName
                                      executablePaths:(nullable NSArray<NSString *> *)executablePaths
                                           jbRootPath:(nullable NSString *)jbRootPath {
	NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
	NSString *lowerLabel = [[label stringByTrimmingCharactersInSet:ws] lowercaseString] ?: @"";
	NSString *lowerFileName = fileName.length > 0
		? ([[fileName stringByTrimmingCharactersInSet:ws] lowercaseString] ?: @"")
		: @"";
	NSString *normJBRoot = jbRootPath.length > 0 ? [JBRootLocator normalizeSystemPath:jbRootPath] : nil;

	NSMutableSet<NSString *> *seenPaths = [NSMutableSet set];
	NSMutableArray<NSString *> *lowerFullPaths = [NSMutableArray array];
	NSMutableArray<NSString *> *lowerBasenames = [NSMutableArray array];
	NSMutableArray<NSString *> *lowerJBRelativePaths = [NSMutableArray array];

	for (NSString *rawPath in executablePaths) {
		if (![rawPath isKindOfClass:[NSString class]] || rawPath.length == 0) {
			continue;
		}
		NSArray<NSString *> *candidates = [JBRootLocator candidateExecutablePathsForCommandPath:rawPath
		                                                                             jbRootPath:normJBRoot];
		for (NSString *candidate in candidates) {
			if (candidate.length == 0 || [seenPaths containsObject:candidate]) {
				continue;
			}
			[seenPaths addObject:candidate];
			[lowerFullPaths addObject:candidate.lowercaseString];

			NSString *base = candidate.lastPathComponent;
			if (base.length > 0) {
				[lowerBasenames addObject:base.lowercaseString];
			}
			NSString *rel = ra_relative_path_inside_jbroot(candidate, normJBRoot);
			if (rel.length > 0) {
				[lowerJBRelativePaths addObject:rel.lowercaseString];
			}
		}
	}

	// Priority 1: High Risk - Jailbreak Core
	if (ra_matches_general_keyword(lowerLabel, lowerFileName, lowerFullPaths, lowerBasenames, @"jailbreakd")) {
		return ra_make_jailbreak_core_assessment(@"jailbreakd");
	}
	NSArray<NSArray<NSString *> *> *coreKeywordRules = @[
		@[@"dopamine", @"*dopamine*"],
		@[@"roothide", @"*roothide*"],
		@[@"jbdaemon", @"*jbdaemon*"],
		@[@"jbinit", @"*jbinit*"]
	];
	for (NSArray<NSString *> *rule in coreKeywordRules) {
		if (ra_matches_general_keyword(lowerLabel, lowerFileName, lowerFullPaths, lowerBasenames, rule[0])) {
			return ra_make_jailbreak_core_assessment(rule[1]);
		}
	}
	if ([lowerLabel containsString:@"bootstrap"] ||
	    (lowerFileName.length > 0 && [lowerFileName containsString:@"bootstrap"]) ||
	    ra_array_contains_substring(lowerJBRelativePaths, @"bootstrap") ||
	    ra_array_contains_substring(lowerBasenames, @"bootstrap")) {
		return ra_make_jailbreak_core_assessment(@"*bootstrap*");
	}

	// Priority 2: High Risk - Injection / Core Patch
	NSArray<NSArray<NSString *> *> *injectionKeywordRules = @[
		@[@"ellekit", @"*ellekit*"],
		@[@"substitute", @"*substitute*"],
		@[@"substrate", @"*substrate*"],
		@[@"tweakloader", @"*tweakloader*"],
		@[@"choicy", @"*choicy*"]
	];
	for (NSArray<NSString *> *rule in injectionKeywordRules) {
		if (ra_matches_general_keyword(lowerLabel, lowerFileName, lowerFullPaths, lowerBasenames, rule[0])) {
			return ra_make_injection_assessment(rule[1]);
		}
	}
	if ([lowerLabel isEqualToString:@"dev.encore.patch"]) {
		return ra_make_injection_assessment(@"dev.encore.patch");
	}
	if ([lowerLabel isEqualToString:@"ai.akemi.asu_inject"]) {
		return ra_make_injection_assessment(@"ai.akemi.asu_inject");
	}

	// Priority 3: Medium Risk - SSH Remote Access
	if ([lowerLabel isEqualToString:@"com.openssh.sshd"]) {
		return ra_make_remote_access_assessment(@"com.openssh.sshd");
	}
	if (ra_matches_general_keyword(lowerLabel, lowerFileName, lowerFullPaths, lowerBasenames, @"sshd")) {
		return ra_make_remote_access_assessment(@"*sshd*");
	}
	if (ra_matches_general_keyword(lowerLabel, lowerFileName, lowerFullPaths, lowerBasenames, @"dropbear")) {
		return ra_make_remote_access_assessment(@"*dropbear*");
	}

	// Priority 4: Medium Risk - Critical System Tool
	if ([lowerLabel isEqualToString:@"us.diatr.shshd"]) {
		return ra_make_system_tool_assessment(@"us.diatr.shshd");
	}

	return [[LaunchDaemonRiskAssessment alloc] initWithLevel:LaunchDaemonRiskLevelNone
	                                                category:LaunchDaemonRiskCategoryNone
	                                             matchedRule:nil
	                                            warningTitle:@""
	                                          warningMessage:@""];
}

+ (LaunchDaemonRiskAssessment *)assessDaemonWithLabel:(NSString *)label
                                      executablePaths:(nullable NSArray<NSString *> *)executablePaths
                                           jbRootPath:(nullable NSString *)jbRootPath {
	return [self assessDaemonWithLabel:label
	                          fileName:nil
	                   executablePaths:executablePaths
	                        jbRootPath:jbRootPath];
}

+ (LaunchDaemonRiskAssessment *)assessItem:(LaunchDaemonItem *)item
                                jbRootPath:(nullable NSString *)jbRootPath {
	NSMutableArray<NSString *> *paths = [NSMutableArray array];
	NSMutableSet<NSString *> *seen = [NSMutableSet set];

	for (NSString *path in item.candidateExecutablePaths) {
		if (path.length > 0 && ![seen containsObject:path]) {
			[seen addObject:path];
			[paths addObject:path];
		}
	}
	if (item.executablePath.length > 0 && ![seen containsObject:item.executablePath]) {
		[seen addObject:item.executablePath];
		[paths addObject:item.executablePath];
	}
	if (item.program.length > 0 && ![seen containsObject:item.program]) {
		[seen addObject:item.program];
		[paths addObject:item.program];
	}
	if (item.programArguments.count > 0) {
		NSString *firstArg = item.programArguments[0];
		if (firstArg.length > 0 && ![seen containsObject:firstArg]) {
			[seen addObject:firstArg];
			[paths addObject:firstArg];
		}
	}

	return [self assessDaemonWithLabel:item.label
	                          fileName:item.fileName
	                   executablePaths:paths
	                        jbRootPath:jbRootPath];
}

@end
