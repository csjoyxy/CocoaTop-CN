#import "LaunchDaemonItem.h"
#import "JBRootLocator.h"

#import <CoreFoundation/CoreFoundation.h>

NSErrorDomain const LaunchDaemonItemErrorDomain = @"com.cocoatop.launchdaemon.item";

static NSString * _Nullable ld_nonempty_string(NSDictionary *dict, NSString *key) {
	id val = dict[key];
	if (![val isKindOfClass:[NSString class]]) {
		return nil;
	}
	NSString *str = (NSString *)val;
	NSString *trimmed = [str stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
	return trimmed.length > 0 ? str : nil;
}

static NSString *ld_format_keepalive_value(id val) {
	if ([val isKindOfClass:[NSNumber class]]) {
		NSNumber *num = (NSNumber *)val;
		if (CFGetTypeID((__bridge CFTypeRef)num) == CFBooleanGetTypeID()) {
			return num.boolValue ? @"YES" : @"NO";
		}
		return num.stringValue;
	}
	if ([val isKindOfClass:[NSString class]]) {
		return (NSString *)val;
	}
	if ([val isKindOfClass:[NSDictionary class]]) {
		return [NSString stringWithFormat:@"%lu项", (unsigned long)[(NSDictionary *)val count]];
	}
	if ([val isKindOfClass:[NSArray class]]) {
		return [NSString stringWithFormat:@"%lu项", (unsigned long)[(NSArray *)val count]];
	}
	return [val description] ?: @"";
}

static NSString *ld_build_keepalive_dict_summary(NSDictionary *dict) {
	if (dict.count == 0) {
		return @"否";
	}

	NSMutableArray<NSString *> *keys = [NSMutableArray arrayWithCapacity:dict.count];
	for (id rawKey in dict) {
		NSString *keyStr = [rawKey isKindOfClass:[NSString class]] ? (NSString *)rawKey : [rawKey description];
		if (keyStr.length > 0) {
			[keys addObject:keyStr];
		}
	}
	[keys sortUsingSelector:@selector(compare:)];

	if (keys.count == 0) {
		return @"否";
	}
	if (keys.count == 1) {
		NSString *onlyKey = keys[0];
		id onlyVal = dict[onlyKey];
		if (onlyVal) {
			return [NSString stringWithFormat:@"按条件（%@=%@）", onlyKey, ld_format_keepalive_value(onlyVal)];
		}
		return [NSString stringWithFormat:@"按条件（%@）", onlyKey];
	}
	if (keys.count <= 3) {
		return [NSString stringWithFormat:@"按条件（%@）", [keys componentsJoinedByString:@"、"]];
	}
	NSArray<NSString *> *head = [keys subarrayWithRange:NSMakeRange(0, 3)];
	return [NSString stringWithFormat:@"按条件（%@ 等 %lu 项）",
	        [head componentsJoinedByString:@"、"],
	        (unsigned long)keys.count];
}

static NSString *ld_build_command_line_display(NSString * _Nullable program,
                                               NSArray<NSString *> *programArguments) {
	if (program && program.length > 0 && programArguments.count > 0) {
		NSString *firstArg = programArguments[0];
		if ([firstArg isEqualToString:program]) {
			return [programArguments componentsJoinedByString:@" "];
		}
		NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithCapacity:programArguments.count + 1];
		[parts addObject:program];
		NSUInteger startIndex = [firstArg isEqualToString:program.lastPathComponent] ? 1 : 0;
		for (NSUInteger i = startIndex; i < programArguments.count; i++) {
			[parts addObject:programArguments[i]];
		}
		return [parts componentsJoinedByString:@" "];
	}
	if (program && program.length > 0) {
		return program;
	}
	if (programArguments.count > 0) {
		return [programArguments componentsJoinedByString:@" "];
	}
	return @"";
}

static NSDictionary<NSString *, id> *ld_sanitize_raw_dictionary(NSDictionary *dict) {
	NSMutableDictionary<NSString *, id> *clean = [NSMutableDictionary dictionaryWithCapacity:dict.count];
	for (id key in dict) {
		if ([key isKindOfClass:[NSString class]]) {
			clean[(NSString *)key] = dict[key];
		}
	}
	return [clean copy];
}

@interface LaunchDaemonItem ()

@property (nonatomic, copy, readwrite) NSString *plistPath;
@property (nonatomic, copy, readwrite) NSString *fileName;
@property (nonatomic, assign, readwrite) BOOL parseSucceeded;
@property (nonatomic, copy, readwrite, nullable) NSString *parseError;

@property (nonatomic, copy, readwrite) NSString *label;
@property (nonatomic, assign, readwrite) BOOL hasExplicitLabel;
@property (nonatomic, copy, readwrite, nullable) NSString *program;
@property (nonatomic, copy, readwrite) NSArray<NSString *> *programArguments;
@property (nonatomic, copy, readwrite, nullable) NSString *executablePath;
@property (nonatomic, copy, readwrite) NSArray<NSString *> *candidateExecutablePaths;
@property (nonatomic, copy, readwrite) NSString *commandLineDisplay;
@property (nonatomic, copy, readwrite, nullable) NSString *userName;
@property (nonatomic, copy, readwrite, nullable) NSString *groupName;
@property (nonatomic, assign, readwrite) BOOL hasRunAtLoad;
@property (nonatomic, assign, readwrite) BOOL runAtLoad;
@property (nonatomic, assign, readwrite) BOOL hasKeepAlive;
@property (nonatomic, assign, readwrite) BOOL keepAliveEnabled;
@property (nonatomic, assign, readwrite) BOOL keepAliveIsDictionary;
@property (nonatomic, copy, readwrite) NSString *keepAliveSummary;
@property (nonatomic, assign, readwrite) BOOL hasPlistDisabledKey;
@property (nonatomic, assign, readwrite) BOOL plistDisabledValue;
@property (nonatomic, copy, readwrite, nullable) NSString *workingDirectory;
@property (nonatomic, copy, readwrite, nullable) NSString *standardOutPath;
@property (nonatomic, copy, readwrite, nullable) NSString *standardErrorPath;
@property (nonatomic, copy, readwrite) NSDictionary<NSString *, id> *rawPlistDictionary;

@end

@implementation LaunchDaemonItem

- (instancetype)initInternalWithPlistPath:(NSString *)plistPath {
	self = [super init];
	if (self) {
		NSString *normPath = [JBRootLocator normalizeSystemPath:plistPath];
		NSString *fileName = normPath.lastPathComponent ?: @"";
		NSString *fallbackLabel = fileName.stringByDeletingPathExtension;
		if (fallbackLabel.length == 0) {
			fallbackLabel = fileName;
		}
		_plistPath = [normPath copy];
		_fileName = [fileName copy];
		_parseSucceeded = NO;
		_parseError = nil;
		_label = [fallbackLabel copy];
		_hasExplicitLabel = NO;
		_program = nil;
		_programArguments = @[];
		_executablePath = nil;
		_candidateExecutablePaths = @[];
		_commandLineDisplay = @"";
		_userName = nil;
		_groupName = nil;
		_hasRunAtLoad = NO;
		_runAtLoad = NO;
		_hasKeepAlive = NO;
		_keepAliveEnabled = NO;
		_keepAliveIsDictionary = NO;
		_keepAliveSummary = @"否";
		_hasPlistDisabledKey = NO;
		_plistDisabledValue = NO;
		_workingDirectory = nil;
		_standardOutPath = nil;
		_standardErrorPath = nil;
		_rawPlistDictionary = @{};
	}
	return self;
}

+ (instancetype)itemFromPlistPath:(NSString *)plistPath
                       jbRootPath:(nullable NSString *)jbRootPath {
	LaunchDaemonItem *item = [[self alloc] initInternalWithPlistPath:plistPath];

	if (item.plistPath.length == 0) {
		item.parseSucceeded = NO;
		item.parseError = @"读取配置失败：配置文件路径为空";
		return item;
	}

	NSError *readErr = nil;
	NSData *data = [NSData dataWithContentsOfFile:item.plistPath
	                                      options:NSDataReadingUncached
	                                        error:&readErr];
	if (!data) {
		item.parseSucceeded = NO;
		item.parseError = [NSString stringWithFormat:@"读取配置失败：%@",
		                   readErr.localizedDescription ?: @"未知错误"];
		return item;
	}

	NSError *plistErr = nil;
	id plistObj = [NSPropertyListSerialization propertyListWithData:data
	                                                        options:NSPropertyListImmutable
	                                                         format:NULL
	                                                          error:&plistErr];
	if (![plistObj isKindOfClass:[NSDictionary class]]) {
		item.parseSucceeded = NO;
		item.parseError = plistErr
			? [NSString stringWithFormat:@"解析配置失败：%@", plistErr.localizedDescription ?: @"格式无效"]
			: @"解析配置失败：顶层对象不是字典";
		return item;
	}

	NSDictionary *dict = (NSDictionary *)plistObj;
	item.parseSucceeded = YES;
	item.parseError = nil;
	item.rawPlistDictionary = ld_sanitize_raw_dictionary(dict);

	NSString *explicitLabel = ld_nonempty_string(dict, @"Label");
	if (explicitLabel) {
		item.label = explicitLabel;
		item.hasExplicitLabel = YES;
	}

	item.program = ld_nonempty_string(dict, @"Program");

	id rawArgs = dict[@"ProgramArguments"];
	if ([rawArgs isKindOfClass:[NSArray class]]) {
		NSMutableArray<NSString *> *parsedArgs = [NSMutableArray array];
		for (id arg in (NSArray *)rawArgs) {
			if ([arg isKindOfClass:[NSString class]]) {
				[parsedArgs addObject:(NSString *)arg];
			} else if ([arg isKindOfClass:[NSNumber class]]) {
				[parsedArgs addObject:[(NSNumber *)arg stringValue]];
			}
		}
		item.programArguments = [parsedArgs copy];
	}

	NSString *execPath = item.program;
	if (execPath.length == 0 && item.programArguments.count > 0) {
		NSString *firstArg = item.programArguments[0];
		if (firstArg.length > 0) {
			execPath = firstArg;
		}
	}
	item.executablePath = execPath;
	item.candidateExecutablePaths = [JBRootLocator candidateExecutablePathsForCommandPath:execPath
	                                                                            jbRootPath:jbRootPath];
	item.commandLineDisplay = ld_build_command_line_display(item.program, item.programArguments);

	item.userName = ld_nonempty_string(dict, @"UserName");
	item.groupName = ld_nonempty_string(dict, @"GroupName");

	id runAtLoadVal = dict[@"RunAtLoad"];
	if ([runAtLoadVal isKindOfClass:[NSNumber class]]) {
		item.hasRunAtLoad = YES;
		item.runAtLoad = [(NSNumber *)runAtLoadVal boolValue];
	}

	id keepAliveVal = dict[@"KeepAlive"];
	if ([keepAliveVal isKindOfClass:[NSNumber class]]) {
		BOOL enabled = [(NSNumber *)keepAliveVal boolValue];
		item.hasKeepAlive = YES;
		item.keepAliveEnabled = enabled;
		item.keepAliveIsDictionary = NO;
		item.keepAliveSummary = enabled ? @"是" : @"否";
	} else if ([keepAliveVal isKindOfClass:[NSDictionary class]]) {
		NSDictionary *kaDict = (NSDictionary *)keepAliveVal;
		item.hasKeepAlive = YES;
		item.keepAliveIsDictionary = YES;
		item.keepAliveEnabled = (kaDict.count > 0);
		item.keepAliveSummary = ld_build_keepalive_dict_summary(kaDict);
	}

	id disabledVal = dict[@"Disabled"];
	if ([disabledVal isKindOfClass:[NSNumber class]]) {
		item.hasPlistDisabledKey = YES;
		item.plistDisabledValue = [(NSNumber *)disabledVal boolValue];
	}

	item.workingDirectory = ld_nonempty_string(dict, @"WorkingDirectory");
	item.standardOutPath = ld_nonempty_string(dict, @"StandardOutPath");
	item.standardErrorPath = ld_nonempty_string(dict, @"StandardErrorPath");

	return item;
}

+ (NSArray<LaunchDaemonItem *> *)scanLaunchDaemonsInLocation:(JBRootLocation *)location
                                                       error:(NSError * _Nullable * _Nullable)outError {
	NSString *daemonsDir = location.launchDaemonsDirectory;
	NSFileManager *fm = [NSFileManager defaultManager];

	BOOL isDir = NO;
	if (daemonsDir.length == 0 || ![fm fileExistsAtPath:daemonsDir isDirectory:&isDir] || !isDir) {
		if (outError) {
			NSString *message = [NSString stringWithFormat:@"守护进程目录不存在：%@", daemonsDir ?: @"(空)"];
			*outError = [NSError errorWithDomain:LaunchDaemonItemErrorDomain
			                                code:LaunchDaemonItemErrorDirectoryNotFound
			                            userInfo:@{ NSLocalizedDescriptionKey: message }];
		}
		return @[];
	}

	NSError *enumErr = nil;
	NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:daemonsDir error:&enumErr];
	if (!entries) {
		if (outError) {
			NSString *message = [NSString stringWithFormat:@"列举守护进程目录失败（%@）：%@",
			                     daemonsDir,
			                     enumErr.localizedDescription ?: @"未知错误"];
			NSMutableDictionary *userInfo = [NSMutableDictionary dictionaryWithObject:message
			                                                                   forKey:NSLocalizedDescriptionKey];
			if (enumErr) {
				userInfo[NSUnderlyingErrorKey] = enumErr;
			}
			*outError = [NSError errorWithDomain:LaunchDaemonItemErrorDomain
			                                code:LaunchDaemonItemErrorDirectoryEnumerationFailed
			                            userInfo:userInfo];
		}
		return @[];
	}

	NSMutableArray<LaunchDaemonItem *> *items = [NSMutableArray array];
	for (NSString *entry in entries) {
		if (entry.length == 0 || [entry hasPrefix:@"."]) {
			continue;
		}
		if (![entry.pathExtension.lowercaseString isEqualToString:@"plist"]) {
			continue;
		}
		NSString *fullPath = [daemonsDir stringByAppendingPathComponent:entry];
		BOOL entryIsDir = NO;
		if (![fm fileExistsAtPath:fullPath isDirectory:&entryIsDir] || entryIsDir) {
			continue;
		}
		LaunchDaemonItem *item = [self itemFromPlistPath:fullPath jbRootPath:location.jbRootPath];
		[items addObject:item];
	}

	[items sortUsingComparator:^NSComparisonResult(LaunchDaemonItem *a, LaunchDaemonItem *b) {
		NSComparisonResult labelCmp = [a.label localizedCaseInsensitiveCompare:b.label];
		if (labelCmp != NSOrderedSame) {
			return labelCmp;
		}
		NSComparisonResult fileCaseCmp = [a.fileName localizedCaseInsensitiveCompare:b.fileName];
		if (fileCaseCmp != NSOrderedSame) {
			return fileCaseCmp;
		}
		return [a.fileName compare:b.fileName];
	}];

	return [items copy];
}

@end
