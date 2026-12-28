#import "LaunchDaemonsViewController.h"

#import <CoreFoundation/CoreFoundation.h>

#import "Compat.h"
#import "JBRootLocator.h"
#import "LaunchDaemonItem.h"
#import "LaunchDaemonManager.h"
#import "LaunchDaemonMetricsCollector.h"
#import "LaunchDaemonRiskAdvisor.h"
#import "Proc.h"
#import "SockViewController.h"

#include <math.h>

NS_ASSUME_NONNULL_BEGIN

static NSString * const kLaunchDaemonCellReuseID = @"LaunchDaemonTableViewCell";
static NSString * const kLaunchDaemonDetailCellReuseID = @"LaunchDaemonDetailTableViewCell";
static const NSTimeInterval kLaunchDaemonStateRefreshInterval = 5.0;

#pragma mark - iOS 12+ Adaptive Colors & Styles

static UIColor *ld_background_color(void) {
	if (@available(iOS 13.0, *)) {
		return [UIColor systemBackgroundColor];
	}
	return [UIColor whiteColor];
}

static UIColor *ld_secondary_background_color(void) {
	if (@available(iOS 13.0, *)) {
		return [UIColor secondarySystemBackgroundColor];
	}
	return [UIColor colorWithWhite:0.95 alpha:1.0];
}

static UIColor *ld_grouped_background_color(void) {
	if (@available(iOS 13.0, *)) {
		return [UIColor systemGroupedBackgroundColor];
	}
	return [UIColor groupTableViewBackgroundColor];
}

static UIColor *ld_label_color(void) {
	if (@available(iOS 13.0, *)) {
		return [UIColor labelColor];
	}
	return [UIColor blackColor];
}

static UIColor *ld_secondary_label_color(void) {
	if (@available(iOS 13.0, *)) {
		return [UIColor secondaryLabelColor];
	}
	return [UIColor darkGrayColor];
}

static UIColor *ld_separator_color(void) {
	if (@available(iOS 13.0, *)) {
		return [UIColor separatorColor];
	}
	return [UIColor colorWithWhite:0.85 alpha:1.0];
}

static UIColor *ld_green_color(void) {
	if (@available(iOS 13.0, *)) {
		return [UIColor systemGreenColor];
	}
	return [UIColor colorWithRed:0.15 green:0.65 blue:0.27 alpha:1.0];
}

static UIColor *ld_red_color(void) {
	if (@available(iOS 13.0, *)) {
		return [UIColor systemRedColor];
	}
	return [UIColor colorWithRed:0.85 green:0.20 blue:0.20 alpha:1.0];
}

static UIColor *ld_orange_color(void) {
	if (@available(iOS 13.0, *)) {
		return [UIColor systemOrangeColor];
	}
	return [UIColor colorWithRed:0.90 green:0.50 blue:0.08 alpha:1.0];
}

static UIColor *ld_blue_color(void) {
	if (@available(iOS 13.0, *)) {
		return [UIColor systemBlueColor];
	}
	return [UIColor colorWithRed:0.00 green:0.48 blue:1.00 alpha:1.0];
}

static UIActivityIndicatorViewStyle ld_activity_indicator_style(void) {
	if (@available(iOS 13.0, *)) {
		return UIActivityIndicatorViewStyleMedium;
	}
	return UIActivityIndicatorViewStyleGray;
}

#pragma mark - Formatting Helpers

static BOOL ld_string_contains_case_insensitive(NSString * _Nullable text, NSString *query) {
	if (text.length == 0 || query.length == 0) {
		return NO;
	}
	return ([text rangeOfString:query options:NSCaseInsensitiveSearch].location != NSNotFound);
}

static UIColor *ld_color_for_run_state(LaunchDaemonRunState state) {
	UIColor *color = ld_secondary_label_color();
	switch (state) {
		case LaunchDaemonRunStateRunning:
			color = ld_green_color();
			break;
		case LaunchDaemonRunStateRunningDisabled:
			color = ld_orange_color();
			break;
		case LaunchDaemonRunStateLoaded:
			color = ld_blue_color();
			break;
		case LaunchDaemonRunStateDisabled:
		case LaunchDaemonRunStateUnloaded:
			color = ld_secondary_label_color();
			break;
	}
	return color;
}

static NSString *ld_list_status_text(LaunchDaemonRuntimeStatus * _Nullable runtimeStatus,
                                     LaunchDaemonProcessMetrics * _Nullable metrics) {
	LaunchDaemonRunState state = runtimeStatus ? runtimeStatus.state : LaunchDaemonRunStateUnloaded;
	BOOL hasStatusPID = (runtimeStatus != nil && runtimeStatus.hasPID && runtimeStatus.pid > 0);
	BOOL hasFallbackPID = (!hasStatusPID && metrics != nil && metrics.pid > 0);
	NSString *baseText = @"未加载";

	switch (state) {
		case LaunchDaemonRunStateRunning:
			if (hasStatusPID) {
				return [NSString stringWithFormat:@"运行中 · PID %d", (int)runtimeStatus.pid];
			}
			baseText = @"运行中";
			break;
		case LaunchDaemonRunStateRunningDisabled:
			if (hasStatusPID) {
				return [NSString stringWithFormat:@"运行中（已禁用）· PID %d", (int)runtimeStatus.pid];
			}
			baseText = @"运行中（已禁用）";
			break;
		case LaunchDaemonRunStateLoaded:
			baseText = @"已加载";
			break;
		case LaunchDaemonRunStateDisabled:
			baseText = @"已禁用";
			break;
		case LaunchDaemonRunStateUnloaded:
			baseText = @"未加载";
			break;
	}

	if (hasFallbackPID) {
		return [NSString stringWithFormat:@"%@ (PID %d)", baseText, (int)metrics.pid];
	}
	return baseText;
}

static NSString *ld_detail_status_text(LaunchDaemonRuntimeStatus * _Nullable runtimeStatus,
                                       LaunchDaemonProcessMetrics * _Nullable metrics) {
	LaunchDaemonRunState state = runtimeStatus ? runtimeStatus.state : LaunchDaemonRunStateUnloaded;
	BOOL hasStatusPID = (runtimeStatus != nil && runtimeStatus.hasPID && runtimeStatus.pid > 0);
	BOOL hasFallbackPID = (!hasStatusPID && metrics != nil && metrics.pid > 0);
	NSString *text = @"未加载";

	switch (state) {
		case LaunchDaemonRunStateRunning:
			if (hasStatusPID) {
				text = [NSString stringWithFormat:@"运行中（PID %d）", (int)runtimeStatus.pid];
			} else if (hasFallbackPID) {
				text = [NSString stringWithFormat:@"运行中 (PID %d)", (int)metrics.pid];
			} else {
				text = @"运行中";
			}
			break;
		case LaunchDaemonRunStateRunningDisabled:
			if (hasStatusPID) {
				text = [NSString stringWithFormat:@"运行中（已禁用 · PID %d）", (int)runtimeStatus.pid];
			} else if (hasFallbackPID) {
				text = [NSString stringWithFormat:@"运行中（已禁用）(PID %d)", (int)metrics.pid];
			} else {
				text = @"运行中（已禁用）";
			}
			break;
		case LaunchDaemonRunStateLoaded:
			text = hasFallbackPID ? [NSString stringWithFormat:@"已加载 (PID %d)", (int)metrics.pid] : @"已加载";
			break;
		case LaunchDaemonRunStateDisabled:
			text = hasFallbackPID ? [NSString stringWithFormat:@"已禁用 (PID %d)", (int)metrics.pid] : @"已禁用";
			break;
		case LaunchDaemonRunStateUnloaded:
			text = hasFallbackPID ? [NSString stringWithFormat:@"未加载 (PID %d)", (int)metrics.pid] : @"未加载";
			break;
	}

	if (runtimeStatus != nil && runtimeStatus.hasLastExitStatus) {
		text = [NSString stringWithFormat:@"%@ · 上次退出码 %d", text, runtimeStatus.lastExitStatus];
	}
	return text;
}

static NSString *ld_attribute_summary_for_item(LaunchDaemonItem *item) {
	NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithCapacity:3];
	NSString *user = (item.userName.length > 0) ? item.userName : @"默认";
	[parts addObject:[NSString stringWithFormat:@"用户 %@", user]];
	if (item.runAtLoad) {
		[parts addObject:@"开机加载"];
	}
	if (item.keepAliveEnabled) {
		[parts addObject:@"保活"];
	}
	return [parts componentsJoinedByString:@" · "];
}

static NSString *ld_snapshot_diagnostic_detail(LaunchDaemonServiceStateSnapshot *snapshot) {
	NSMutableArray<NSString *> *sections = [NSMutableArray array];
	if (snapshot.errorMessage.length > 0) {
		[sections addObject:snapshot.errorMessage];
	}
	if (!snapshot.printDisabledResult.succeeded) {
		NSString *diag = [snapshot.printDisabledResult formattedDiagnosticSummary];
		if (diag.length > 0) {
			[sections addObject:diag];
		}
	}
	if (!snapshot.listResult.succeeded) {
		NSString *diag = [snapshot.listResult formattedDiagnosticSummary];
		if (diag.length > 0) {
			[sections addObject:diag];
		}
	}
	if (sections.count == 0) {
		return @"launchctl 状态查询失败（无详细输出）";
	}
	return [sections componentsJoinedByString:@"\n\n"];
}

static NSString *ld_operation_diagnostic_detail(LaunchDaemonOperationResult *result) {
	NSMutableArray<NSString *> *sections = [NSMutableArray array];
	if (result.errorSummary.length > 0) {
		[sections addObject:result.errorSummary];
	} else {
		for (LaunchDaemonCommandResult *step in result.stepResults) {
			if (!step.succeeded) {
				NSString *diag = [step formattedDiagnosticSummary];
				if (diag.length > 0) {
					[sections addObject:diag];
				}
			}
		}
	}
	if (result.refreshedSnapshot != nil && !result.refreshedSnapshot.succeeded) {
		NSString *snapDiag = ld_snapshot_diagnostic_detail(result.refreshedSnapshot);
		if (snapDiag.length > 0 &&
		    (result.errorSummary.length == 0 ||
		     [result.errorSummary rangeOfString:snapDiag].location == NSNotFound)) {
			[sections addObject:[NSString stringWithFormat:@"状态刷新失败：\n%@", snapDiag]];
		}
	}
	if (sections.count == 0) {
		return @"launchctl 执行失败（无详细输出）";
	}
	return [sections componentsJoinedByString:@"\n\n"];
}

static NSString *ld_format_plist_value(id _Nullable value, NSUInteger depth) {
	if (value == nil || value == [NSNull null]) {
		return @"(null)";
	}
	if (depth > 6) {
		return [value description] ?: @"";
	}
	if ([value isKindOfClass:[NSString class]]) {
		return (NSString *)value;
	}
	if ([value isKindOfClass:[NSNumber class]]) {
		if (CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) {
			return [(NSNumber *)value boolValue] ? @"true" : @"false";
		}
		return [(NSNumber *)value stringValue];
	}
	if ([value isKindOfClass:[NSDate class]]) {
		static NSDateFormatter *formatter = nil;
		static dispatch_once_t onceToken;
		dispatch_once(&onceToken, ^{
			formatter = [[NSDateFormatter alloc] init];
			formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
			formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss";
		});
		return [formatter stringFromDate:(NSDate *)value] ?: [(NSDate *)value description];
	}
	if ([value isKindOfClass:[NSData class]]) {
		NSData *data = (NSData *)value;
		return [NSString stringWithFormat:@"<Data %lu 字节>", (unsigned long)data.length];
	}
	if ([value isKindOfClass:[NSArray class]]) {
		NSArray *array = (NSArray *)value;
		if (array.count == 0) {
			return @"[]";
		}
		NSMutableArray<NSString *> *formatted = [NSMutableArray arrayWithCapacity:array.count];
		for (id element in array) {
			[formatted addObject:ld_format_plist_value(element, depth + 1)];
		}
		return [NSString stringWithFormat:@"[%@]", [formatted componentsJoinedByString:@", "]];
	}
	if ([value isKindOfClass:[NSDictionary class]]) {
		NSDictionary *dict = (NSDictionary *)value;
		if (dict.count == 0) {
			return @"{}";
		}
		NSArray *sortedKeys = [[dict allKeys] sortedArrayUsingComparator:^NSComparisonResult(id obj1, id obj2) {
			NSString *s1 = [obj1 description] ?: @"";
			NSString *s2 = [obj2 description] ?: @"";
			return [s1 localizedStandardCompare:s2];
		}];
		NSMutableArray<NSString *> *lines = [NSMutableArray arrayWithCapacity:sortedKeys.count];
		for (id key in sortedKeys) {
			NSString *keyString = [key description] ?: @"";
			NSString *valString = ld_format_plist_value(dict[key], depth + 1);
			[lines addObject:[NSString stringWithFormat:@"%@ = %@", keyString, valString]];
		}
		return [lines componentsJoinedByString:@"\n"];
	}
	return [value description] ?: @"";
}

#pragma mark - Pill Badge Label

@interface LaunchDaemonBadgeLabel : UILabel
@end

@implementation LaunchDaemonBadgeLabel

- (instancetype)initWithFrame:(CGRect)frame {
	self = [super initWithFrame:frame];
	if (self) {
		self.font = [UIFont boldSystemFontOfSize:10.5];
		self.textColor = [UIColor whiteColor];
		self.textAlignment = NSTextAlignmentCenter;
		self.layer.cornerRadius = 4.0;
		self.layer.masksToBounds = YES;
		[self setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
		[self setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
	}
	return self;
}

- (void)drawTextInRect:(CGRect)rect {
	UIEdgeInsets insets = UIEdgeInsetsMake(2.0, 6.0, 2.0, 6.0);
	[super drawTextInRect:UIEdgeInsetsInsetRect(rect, insets)];
}

- (CGSize)intrinsicContentSize {
	CGSize size = [super intrinsicContentSize];
	return CGSizeMake(size.width + 12.0, size.height + 4.0);
}

@end

#pragma mark - List Cell

typedef void (^LaunchDaemonCellToggleBlock)(NSString *label, BOOL targetEnabled, UISwitch *senderSwitch);

@interface LaunchDaemonTableViewCell : UITableViewCell

@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) LaunchDaemonBadgeLabel *riskBadgeLabel;
@property (nonatomic, strong) LaunchDaemonBadgeLabel *parseErrorBadgeLabel;
@property (nonatomic, strong) UILabel *statusMetaLabel;
@property (nonatomic, strong) UILabel *detailLineLabel;
@property (nonatomic, strong) UISwitch *toggleSwitch;
@property (nonatomic, strong) UIActivityIndicatorView *busySpinner;
@property (nonatomic, copy, nullable) NSString *boundLabel;
@property (nonatomic, copy, nullable) LaunchDaemonCellToggleBlock toggleHandler;

- (void)configureWithItem:(LaunchDaemonItem *)item
                     risk:(LaunchDaemonRiskAssessment *)risk
            runtimeStatus:(nullable LaunchDaemonRuntimeStatus *)runtimeStatus
                  metrics:(nullable LaunchDaemonProcessMetrics *)metrics
                   isBusy:(BOOL)isBusy
            switchEnabled:(BOOL)switchEnabled
            toggleHandler:(LaunchDaemonCellToggleBlock)toggleHandler;

@end

@implementation LaunchDaemonTableViewCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(nullable NSString *)reuseIdentifier {
	self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
	if (self) {
		self.backgroundColor = ld_background_color();
		self.contentView.backgroundColor = ld_background_color();

		_titleLabel = [[UILabel alloc] init];
		_titleLabel.font = [UIFont boldSystemFontOfSize:15.0];
		_titleLabel.textColor = ld_label_color();
		_titleLabel.numberOfLines = 1;
		_titleLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
		[_titleLabel setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
		[_titleLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

		_riskBadgeLabel = [[LaunchDaemonBadgeLabel alloc] init];
		_riskBadgeLabel.hidden = YES;

		_parseErrorBadgeLabel = [[LaunchDaemonBadgeLabel alloc] init];
		_parseErrorBadgeLabel.text = @"配置异常";
		_parseErrorBadgeLabel.backgroundColor = ld_red_color();
		_parseErrorBadgeLabel.hidden = YES;

		UIStackView *topRow = [[UIStackView alloc] initWithArrangedSubviews:@[_titleLabel, _riskBadgeLabel, _parseErrorBadgeLabel]];
		topRow.axis = UILayoutConstraintAxisHorizontal;
		topRow.alignment = UIStackViewAlignmentCenter;
		topRow.spacing = 6.0;

		_statusMetaLabel = [[UILabel alloc] init];
		_statusMetaLabel.numberOfLines = 0;

		_detailLineLabel = [[UILabel alloc] init];
		_detailLineLabel.numberOfLines = 1;
		_detailLineLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;

		UIStackView *verticalStack = [[UIStackView alloc] initWithArrangedSubviews:@[topRow, _statusMetaLabel, _detailLineLabel]];
		verticalStack.translatesAutoresizingMaskIntoConstraints = NO;
		verticalStack.axis = UILayoutConstraintAxisVertical;
		verticalStack.alignment = UIStackViewAlignmentFill;
		verticalStack.spacing = 4.0;

		[self.contentView addSubview:verticalStack];

		NSLayoutConstraint *bottomConstraint = [verticalStack.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-10.0];
		bottomConstraint.priority = UILayoutPriorityDefaultHigh;

		[NSLayoutConstraint activateConstraints:@[
			[verticalStack.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:10.0],
			[verticalStack.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16.0],
			[verticalStack.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-10.0],
			bottomConstraint
		]];

		_toggleSwitch = [[UISwitch alloc] init];
		[_toggleSwitch addTarget:self action:@selector(handleSwitchChanged:) forControlEvents:UIControlEventValueChanged];

		_busySpinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:ld_activity_indicator_style()];
		_busySpinner.hidesWhenStopped = NO;
	}
	return self;
}

- (void)prepareForReuse {
	[super prepareForReuse];
	self.boundLabel = nil;
	self.toggleHandler = nil;
	[self.busySpinner stopAnimating];
	self.riskBadgeLabel.hidden = YES;
	self.parseErrorBadgeLabel.hidden = YES;
}

- (void)handleSwitchChanged:(UISwitch *)sender {
	if (self.boundLabel.length > 0 && self.toggleHandler != nil) {
		self.toggleHandler(self.boundLabel, sender.isOn, sender);
	}
}

- (void)configureWithItem:(LaunchDaemonItem *)item
                     risk:(LaunchDaemonRiskAssessment *)risk
            runtimeStatus:(nullable LaunchDaemonRuntimeStatus *)runtimeStatus
                  metrics:(nullable LaunchDaemonProcessMetrics *)metrics
                   isBusy:(BOOL)isBusy
            switchEnabled:(BOOL)switchEnabled
            toggleHandler:(LaunchDaemonCellToggleBlock)toggleHandler {
	self.boundLabel = item.label;
	self.toggleHandler = toggleHandler;

	self.titleLabel.text = item.label;

	if (risk.level == LaunchDaemonRiskLevelHigh) {
		self.riskBadgeLabel.text = risk.badgeTitle.length > 0 ? risk.badgeTitle : @"高风险";
		self.riskBadgeLabel.backgroundColor = ld_red_color();
		self.riskBadgeLabel.hidden = NO;
	} else if (risk.level == LaunchDaemonRiskLevelMedium) {
		self.riskBadgeLabel.text = risk.badgeTitle.length > 0 ? risk.badgeTitle : @"中风险";
		self.riskBadgeLabel.backgroundColor = ld_orange_color();
		self.riskBadgeLabel.hidden = NO;
	} else {
		self.riskBadgeLabel.hidden = YES;
	}

	self.parseErrorBadgeLabel.hidden = item.parseSucceeded;

	LaunchDaemonRunState state = runtimeStatus ? runtimeStatus.state : LaunchDaemonRunStateUnloaded;
	NSString *statusText = ld_list_status_text(runtimeStatus, metrics);
	NSString *attrSummary = ld_attribute_summary_for_item(item);

	NSMutableAttributedString *secondLine = [[NSMutableAttributedString alloc]
		initWithString:statusText
		    attributes:@{
			    NSFontAttributeName: [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium],
			    NSForegroundColorAttributeName: ld_color_for_run_state(state)
		    }];
	NSAttributedString *metaPart = [[NSAttributedString alloc]
		initWithString:[NSString stringWithFormat:@" · %@", attrSummary]
		    attributes:@{
			    NSFontAttributeName: [UIFont systemFontOfSize:12.5],
			    NSForegroundColorAttributeName: ld_secondary_label_color()
		    }];
	[secondLine appendAttributedString:metaPart];
	self.statusMetaLabel.attributedText = secondLine;

	if (metrics != nil) {
		self.detailLineLabel.font = [UIFont monospacedDigitSystemFontOfSize:12.0 weight:UIFontWeightRegular];
		self.detailLineLabel.textColor = ld_secondary_label_color();
		self.detailLineLabel.lineBreakMode = NSLineBreakByTruncatingTail;
		self.detailLineLabel.text = [metrics formattedCompactSummary];
	} else if (!item.parseSucceeded) {
		self.detailLineLabel.font = [UIFont systemFontOfSize:12.0];
		self.detailLineLabel.textColor = ld_red_color();
		self.detailLineLabel.lineBreakMode = NSLineBreakByTruncatingTail;
		self.detailLineLabel.text = item.parseError.length > 0 ? item.parseError : @"配置文件解析失败";
	} else {
		self.detailLineLabel.font = [UIFont systemFontOfSize:12.0];
		self.detailLineLabel.textColor = ld_secondary_label_color();
		self.detailLineLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
		self.detailLineLabel.text = item.executablePath.length > 0 ? item.executablePath : item.fileName;
	}

	if (isBusy) {
		[self.busySpinner startAnimating];
		self.accessoryView = self.busySpinner;
	} else {
		[self.busySpinner stopAnimating];
		BOOL switchOn = (state == LaunchDaemonRunStateRunning ||
		                 state == LaunchDaemonRunStateLoaded ||
		                 state == LaunchDaemonRunStateRunningDisabled);
		[self.toggleSwitch setOn:switchOn animated:NO];
		self.toggleSwitch.enabled = switchEnabled;
		self.accessoryView = self.toggleSwitch;
	}
}

@end

#pragma mark - Read-Only Detail Page Models & Cell

@interface LaunchDaemonDetailRow : NSObject

@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *value;
@property (nonatomic, strong, nullable) UIColor *valueColor;
@property (nonatomic, copy, nullable) NSString *textToCopy;
@property (nonatomic, assign) BOOL isActionRow;
@property (nonatomic, assign) BOOL useMonospaceDigits;

+ (instancetype)rowWithTitle:(NSString *)title
                       value:(NSString *)value
                  valueColor:(nullable UIColor *)valueColor
                    textToCopy:(nullable NSString *)textToCopy
                 isActionRow:(BOOL)isActionRow
          useMonospaceDigits:(BOOL)useMonospaceDigits;

@end

@implementation LaunchDaemonDetailRow

+ (instancetype)rowWithTitle:(NSString *)title
                       value:(NSString *)value
                  valueColor:(nullable UIColor *)valueColor
                    textToCopy:(nullable NSString *)textToCopy
                 isActionRow:(BOOL)isActionRow
          useMonospaceDigits:(BOOL)useMonospaceDigits {
	LaunchDaemonDetailRow *row = [[LaunchDaemonDetailRow alloc] init];
	row.title = title;
	row.value = value;
	row.valueColor = valueColor;
	row.textToCopy = textToCopy;
	row.isActionRow = isActionRow;
	row.useMonospaceDigits = useMonospaceDigits;
	return row;
}

@end

@interface LaunchDaemonDetailCell : UITableViewCell

@property (nonatomic, strong) UILabel *keyLabel;
@property (nonatomic, strong) UILabel *valueLabel;

- (void)configureWithRow:(LaunchDaemonDetailRow *)row;

@end

@implementation LaunchDaemonDetailCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(nullable NSString *)reuseIdentifier {
	self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
	if (self) {
		self.backgroundColor = ld_background_color();
		self.contentView.backgroundColor = ld_background_color();

		_keyLabel = [[UILabel alloc] init];
		_keyLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
		_keyLabel.textColor = ld_secondary_label_color();
		_keyLabel.numberOfLines = 0;

		_valueLabel = [[UILabel alloc] init];
		_valueLabel.font = [UIFont systemFontOfSize:14.5];
		_valueLabel.textColor = ld_label_color();
		_valueLabel.numberOfLines = 0;

		UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[_keyLabel, _valueLabel]];
		stack.translatesAutoresizingMaskIntoConstraints = NO;
		stack.axis = UILayoutConstraintAxisVertical;
		stack.alignment = UIStackViewAlignmentFill;
		stack.spacing = 3.0;

		[self.contentView addSubview:stack];

		NSLayoutConstraint *bottomConstraint = [stack.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-10.0];
		bottomConstraint.priority = UILayoutPriorityDefaultHigh;

		[NSLayoutConstraint activateConstraints:@[
			[stack.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:10.0],
			[stack.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16.0],
			[stack.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-16.0],
			bottomConstraint
		]];
	}
	return self;
}

- (void)configureWithRow:(LaunchDaemonDetailRow *)row {
	if (row.isActionRow) {
		self.keyLabel.text = row.title;
		self.keyLabel.font = [UIFont systemFontOfSize:15.5 weight:UIFontWeightMedium];
		self.keyLabel.textColor = ld_blue_color();

		self.valueLabel.text = row.value;
		self.valueLabel.font = [UIFont monospacedDigitSystemFontOfSize:12.5 weight:UIFontWeightRegular];
		self.valueLabel.textColor = ld_secondary_label_color();
		self.valueLabel.hidden = (row.value.length == 0);

		self.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
		self.selectionStyle = UITableViewCellSelectionStyleDefault;
		return;
	}

	self.keyLabel.text = row.title;
	self.keyLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
	self.keyLabel.textColor = ld_secondary_label_color();

	self.valueLabel.hidden = NO;
	self.valueLabel.text = row.value;
	self.valueLabel.font = row.useMonospaceDigits
		? [UIFont monospacedDigitSystemFontOfSize:14.5 weight:UIFontWeightRegular]
		: [UIFont systemFontOfSize:14.5];
	self.valueLabel.textColor = row.valueColor ?: ld_label_color();

	self.accessoryType = UITableViewCellAccessoryNone;
	self.selectionStyle = (row.textToCopy.length > 0) ? UITableViewCellSelectionStyleDefault : UITableViewCellSelectionStyleNone;
}

@end

#pragma mark - Read-Only Detail View Controller

@interface LaunchDaemonDetailViewController : UITableViewController

- (instancetype)initWithItem:(LaunchDaemonItem *)item
                        risk:(LaunchDaemonRiskAssessment *)risk
               runtimeStatus:(nullable LaunchDaemonRuntimeStatus *)runtimeStatus
                     metrics:(nullable LaunchDaemonProcessMetrics *)metrics
               stateSnapshot:(nullable LaunchDaemonServiceStateSnapshot *)stateSnapshot
                  jbRootPath:(nullable NSString *)jbRootPath
            metricsCollector:(LaunchDaemonMetricsCollector *)metricsCollector;

@end

@interface LaunchDaemonDetailViewController ()

@property (nonatomic, strong) LaunchDaemonItem *item;
@property (nonatomic, strong) LaunchDaemonRiskAssessment *risk;
@property (nonatomic, strong, nullable) LaunchDaemonRuntimeStatus *runtimeStatus;
@property (nonatomic, strong, nullable) LaunchDaemonProcessMetrics *metrics;
@property (nonatomic, strong, nullable) LaunchDaemonServiceStateSnapshot *stateSnapshot;
@property (nonatomic, copy, nullable) NSString *jbRootPath;
@property (nonatomic, strong) LaunchDaemonMetricsCollector *metricsCollector;
@property (nonatomic, strong, nullable) LaunchDaemonMetricsCollector *fallbackMetricsCollector;
@property (nonatomic, assign) pid_t activePID;
@property (nonatomic, assign) BOOL isPageVisible;
@property (nonatomic, assign) BOOL isInspectingProcess;
@property (nonatomic, strong) NSArray<NSArray<LaunchDaemonDetailRow *> *> *sections;
@property (nonatomic, strong) NSArray<NSString *> *sectionTitles;
@property (nonatomic, weak, nullable) UILabel *activeToastLabel;

@end

@implementation LaunchDaemonDetailViewController

- (instancetype)initWithItem:(LaunchDaemonItem *)item
                        risk:(LaunchDaemonRiskAssessment *)risk
               runtimeStatus:(nullable LaunchDaemonRuntimeStatus *)runtimeStatus
                     metrics:(nullable LaunchDaemonProcessMetrics *)metrics
               stateSnapshot:(nullable LaunchDaemonServiceStateSnapshot *)stateSnapshot
                  jbRootPath:(nullable NSString *)jbRootPath
            metricsCollector:(LaunchDaemonMetricsCollector *)metricsCollector {
	self = [super initWithStyle:UITableViewStyleGrouped];
	if (self) {
		_item = item;
		_risk = risk;
		_runtimeStatus = runtimeStatus;
		_metrics = metrics;
		_stateSnapshot = stateSnapshot;
		_jbRootPath = [jbRootPath copy];
		_metricsCollector = metricsCollector;
		if (runtimeStatus != nil && runtimeStatus.hasPID && runtimeStatus.pid > 0) {
			_activePID = runtimeStatus.pid;
		} else if (metrics != nil && metrics.pid > 0) {
			_activePID = metrics.pid;
		} else {
			_activePID = 0;
		}
		[self buildSections];
	}
	return self;
}

- (void)dealloc {
	[[NSNotificationCenter defaultCenter] removeObserver:self];
	[self.fallbackMetricsCollector cancelPendingAndReset];
}

- (void)viewDidLoad {
	[super viewDidLoad];
	self.title = @"服务详情";
	self.view.backgroundColor = ld_grouped_background_color();
	self.tableView.backgroundColor = ld_grouped_background_color();
	self.tableView.separatorColor = ld_separator_color();
	self.tableView.estimatedRowHeight = 56.0;
	self.tableView.rowHeight = UITableViewAutomaticDimension;
	[self.tableView registerClass:[LaunchDaemonDetailCell class] forCellReuseIdentifier:kLaunchDaemonDetailCellReuseID];
	[[NSNotificationCenter defaultCenter] addObserver:self
	                                         selector:@selector(detailApplicationDidEnterBackground:)
	                                             name:UIApplicationDidEnterBackgroundNotification
	                                           object:nil];
}

- (void)viewWillAppear:(BOOL)animated {
	[super viewWillAppear:animated];
	self.navigationController.navigationBar.barTintColor = nil;
	self.isPageVisible = YES;
}

- (void)viewDidDisappear:(BOOL)animated {
	[super viewDidDisappear:animated];
	self.isPageVisible = NO;
	self.isInspectingProcess = NO;
	[self.fallbackMetricsCollector cancelPendingAndReset];
}

- (void)detailApplicationDidEnterBackground:(NSNotification *)notification {
	(void)notification;
	self.isInspectingProcess = NO;
	[self.fallbackMetricsCollector cancelPendingAndReset];
}

- (void)buildSections {
	// Section 0: 运行状态与实时指标
	NSMutableArray<LaunchDaemonDetailRow *> *statusRows = [NSMutableArray array];
	[statusRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"服务标识 (Label)"
	                                                    value:self.item.label
	                                               valueColor:nil
	                                                 textToCopy:self.item.label
	                                              isActionRow:NO
	                                       useMonospaceDigits:NO]];

	NSString *riskValue = @"普通";
	UIColor *riskColor = ld_secondary_label_color();
	if (self.risk.level == LaunchDaemonRiskLevelHigh) {
		riskValue = (self.risk.categoryTitle.length > 0)
			? [NSString stringWithFormat:@"%@ · %@", self.risk.badgeTitle, self.risk.categoryTitle]
			: self.risk.badgeTitle;
		riskColor = ld_red_color();
	} else if (self.risk.level == LaunchDaemonRiskLevelMedium) {
		riskValue = (self.risk.categoryTitle.length > 0)
			? [NSString stringWithFormat:@"%@ · %@", self.risk.badgeTitle, self.risk.categoryTitle]
			: self.risk.badgeTitle;
		riskColor = ld_orange_color();
	}
	[statusRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"风险级别"
	                                                    value:riskValue
	                                               valueColor:riskColor
	                                                 textToCopy:riskValue
	                                              isActionRow:NO
	                                       useMonospaceDigits:NO]];
	if (self.risk.matchedRule.length > 0) {
		[statusRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"风险匹配规则"
		                                                    value:self.risk.matchedRule
		                                               valueColor:ld_secondary_label_color()
		                                                 textToCopy:self.risk.matchedRule
		                                              isActionRow:NO
		                                       useMonospaceDigits:NO]];
	}

	LaunchDaemonRunState state = self.runtimeStatus ? self.runtimeStatus.state : LaunchDaemonRunStateUnloaded;
	NSString *statusDesc = ld_detail_status_text(self.runtimeStatus, self.metrics);
	[statusRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"当前状态"
	                                                    value:statusDesc
	                                               valueColor:ld_color_for_run_state(state)
	                                                 textToCopy:statusDesc
	                                              isActionRow:NO
	                                       useMonospaceDigits:YES]];

	if (self.metrics != nil) {
		[statusRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"CPU"
		                                                    value:[self.metrics formattedCPUString]
		                                               valueColor:nil
		                                                 textToCopy:[self.metrics formattedCPUString]
		                                              isActionRow:NO
		                                       useMonospaceDigits:YES]];
		[statusRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"中断唤醒"
		                                                    value:[self.metrics formattedWakeupsString]
		                                               valueColor:nil
		                                                 textToCopy:[self.metrics formattedWakeupsString]
		                                              isActionRow:NO
		                                       useMonospaceDigits:YES]];
		[statusRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"物理内存"
		                                                    value:[self.metrics formattedMemoryString]
		                                               valueColor:nil
		                                                 textToCopy:[self.metrics formattedMemoryString]
		                                              isActionRow:NO
		                                       useMonospaceDigits:YES]];
		if (self.metrics.resolvedExecutablePath.length > 0) {
			[statusRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"实际进程路径"
			                                                    value:self.metrics.resolvedExecutablePath
			                                               valueColor:nil
			                                                 textToCopy:self.metrics.resolvedExecutablePath
			                                              isActionRow:NO
			                                       useMonospaceDigits:NO]];
		}
	}

	if (self.activePID > 0) {
		[statusRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"查看进程详情"
		                                                    value:[NSString stringWithFormat:@"PID %d", (int)self.activePID]
		                                               valueColor:nil
		                                                 textToCopy:nil
		                                              isActionRow:YES
		                                       useMonospaceDigits:YES]];
	}

	// Section 1: 配置元数据（只读）
	NSMutableArray<LaunchDaemonDetailRow *> *metaRows = [NSMutableArray array];
	if (!self.item.parseSucceeded) {
		NSString *parseErr = self.item.parseError.length > 0 ? self.item.parseError : @"配置文件解析失败";
		[metaRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"解析错误"
		                                                  value:parseErr
		                                             valueColor:ld_red_color()
		                                               textToCopy:parseErr
		                                            isActionRow:NO
		                                     useMonospaceDigits:NO]];
	}
	[metaRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"配置文件名"
	                                                  value:self.item.fileName
	                                             valueColor:nil
	                                               textToCopy:self.item.fileName
	                                            isActionRow:NO
	                                     useMonospaceDigits:NO]];
	[metaRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"Plist 完整路径"
	                                                  value:self.item.plistPath
	                                             valueColor:nil
	                                               textToCopy:self.item.plistPath
	                                            isActionRow:NO
	                                     useMonospaceDigits:NO]];
	[metaRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"可执行路径"
	                                                  value:(self.item.executablePath.length > 0 ? self.item.executablePath : @"无")
	                                             valueColor:(self.item.executablePath.length > 0 ? nil : ld_secondary_label_color())
	                                               textToCopy:(self.item.executablePath.length > 0 ? self.item.executablePath : nil)
	                                            isActionRow:NO
	                                     useMonospaceDigits:NO]];
	[metaRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"完整命令行"
	                                                  value:(self.item.commandLineDisplay.length > 0 ? self.item.commandLineDisplay : @"无")
	                                             valueColor:(self.item.commandLineDisplay.length > 0 ? nil : ld_secondary_label_color())
	                                               textToCopy:(self.item.commandLineDisplay.length > 0 ? self.item.commandLineDisplay : nil)
	                                            isActionRow:NO
	                                     useMonospaceDigits:NO]];
	[metaRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"运行用户 (UserName)"
	                                                  value:(self.item.userName.length > 0 ? self.item.userName : @"默认 (root)")
	                                             valueColor:nil
	                                               textToCopy:self.item.userName
	                                            isActionRow:NO
	                                     useMonospaceDigits:NO]];
	[metaRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"运行组 (GroupName)"
	                                                  value:(self.item.groupName.length > 0 ? self.item.groupName : @"默认")
	                                             valueColor:nil
	                                               textToCopy:self.item.groupName
	                                            isActionRow:NO
	                                     useMonospaceDigits:NO]];
	NSString *runAtLoadText = self.item.hasRunAtLoad ? (self.item.runAtLoad ? @"是" : @"否") : @"未设置（默认否）";
	[metaRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"开机加载 (RunAtLoad)"
	                                                  value:runAtLoadText
	                                             valueColor:nil
	                                               textToCopy:nil
	                                            isActionRow:NO
	                                     useMonospaceDigits:NO]];
	NSString *keepAliveText = self.item.keepAliveSummary.length > 0 ? self.item.keepAliveSummary : @"否";
	[metaRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"自动保活 (KeepAlive)"
	                                                  value:keepAliveText
	                                             valueColor:nil
	                                               textToCopy:nil
	                                            isActionRow:NO
	                                     useMonospaceDigits:NO]];
	NSString *disabledKeyText = self.item.hasPlistDisabledKey
		? [NSString stringWithFormat:@"%@（以 launchctl 实际禁用表为准）", self.item.plistDisabledValue ? @"true" : @"false"]
		: @"未设置（以 launchctl 实际禁用表为准）";
	[metaRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"配置内 Disabled 键"
	                                                  value:disabledKeyText
	                                             valueColor:ld_secondary_label_color()
	                                               textToCopy:nil
	                                            isActionRow:NO
	                                     useMonospaceDigits:NO]];
	if (self.item.workingDirectory.length > 0) {
		[metaRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"工作目录 (WorkingDirectory)"
		                                                  value:self.item.workingDirectory
		                                             valueColor:nil
		                                               textToCopy:self.item.workingDirectory
		                                            isActionRow:NO
		                                     useMonospaceDigits:NO]];
	}
	if (self.item.standardOutPath.length > 0) {
		[metaRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"标准输出 (StandardOutPath)"
		                                                  value:self.item.standardOutPath
		                                             valueColor:nil
		                                               textToCopy:self.item.standardOutPath
		                                            isActionRow:NO
		                                     useMonospaceDigits:NO]];
	}
	if (self.item.standardErrorPath.length > 0) {
		[metaRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"标准错误 (StandardErrorPath)"
		                                                  value:self.item.standardErrorPath
		                                             valueColor:nil
		                                               textToCopy:self.item.standardErrorPath
		                                            isActionRow:NO
		                                     useMonospaceDigits:NO]];
	}

	// Section 2: 原始 Plist 键值（只读）
	NSMutableArray<LaunchDaemonDetailRow *> *plistRows = [NSMutableArray array];
	NSDictionary<NSString *, id> *rawDict = self.item.rawPlistDictionary;
	if (rawDict.count == 0) {
		[plistRows addObject:[LaunchDaemonDetailRow rowWithTitle:@"无可读键值"
		                                                   value:@"配置文件为空或解析失败"
		                                              valueColor:ld_secondary_label_color()
		                                                textToCopy:nil
		                                             isActionRow:NO
		                                      useMonospaceDigits:NO]];
	} else {
		NSArray<NSString *> *sortedKeys = [[rawDict allKeys] sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
		for (NSString *key in sortedKeys) {
			NSString *formattedVal = ld_format_plist_value(rawDict[key], 0);
			[plistRows addObject:[LaunchDaemonDetailRow rowWithTitle:key
			                                                   value:formattedVal
			                                              valueColor:nil
			                                                textToCopy:formattedVal
			                                             isActionRow:NO
			                                      useMonospaceDigits:NO]];
		}
	}

	self.sectionTitles = @[
		@"运行状态与实时指标",
		@"配置元数据（只读，点击可复制）",
		@"原始 Plist 键值（只读，点击可复制）"
	];
	self.sections = @[statusRows, metaRows, plistRows];
}

- (void)showCopiedToastForTitle:(NSString *)title {
	[self.activeToastLabel removeFromSuperview];

	UIView *hostView = self.navigationController.view ?: self.view;
	if (hostView == nil) {
		return;
	}
	UILabel *toast = [[UILabel alloc] init];
	toast.translatesAutoresizingMaskIntoConstraints = NO;
	toast.text = [NSString stringWithFormat:@"  已复制：%@  ", title];
	toast.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightMedium];
	toast.textColor = [UIColor whiteColor];
	toast.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.88];
	toast.textAlignment = NSTextAlignmentCenter;
	toast.layer.cornerRadius = 8.0;
	toast.layer.masksToBounds = YES;
	toast.alpha = 0.0;
	toast.userInteractionEnabled = NO;

	[hostView addSubview:toast];
	[NSLayoutConstraint activateConstraints:@[
		[toast.centerXAnchor constraintEqualToAnchor:hostView.centerXAnchor],
		[toast.bottomAnchor constraintEqualToAnchor:hostView.safeAreaLayoutGuide.bottomAnchor constant:-28.0],
		[toast.heightAnchor constraintGreaterThanOrEqualToConstant:34.0],
		[toast.widthAnchor constraintLessThanOrEqualToAnchor:hostView.widthAnchor constant:-40.0]
	]];
	self.activeToastLabel = toast;

	[UIView animateWithDuration:0.18 animations:^{
		toast.alpha = 1.0;
	} completion:^(BOOL finished) {
		(void)finished;
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
			[UIView animateWithDuration:0.25 animations:^{
				toast.alpha = 0.0;
			} completion:^(BOOL done) {
				(void)done;
				[toast removeFromSuperview];
			}];
		});
	}];
}

- (void)presentProcessUnavailableAlert {
	UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"无法查看进程详情"
	                                                               message:@"进程已退出或暂无法读取进程详情，请返回刷新后重试。"
	                                                        preferredStyle:UIAlertControllerStyleAlert];
	[alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:nil]];
	UIViewController *presenter = self.navigationController ?: self;
	[presenter presentViewController:alert animated:YES completion:nil];
}

- (void)inspectActiveProcess {
	if (self.activePID <= 0 || self.isInspectingProcess) {
		return;
	}
	PSProc *proc = [self.metricsCollector buildProcForPID:self.activePID iconSize:44.0];
	if (proc != nil) {
		SockViewController *sockVC = [[SockViewController alloc] initWithProc:proc];
		[self.navigationController pushViewController:sockVC animated:YES];
		return;
	}

	// 列表页离开时按规范已清空缓存快照，使用独立采集器执行一次性按需采样后再构造 PSProc
	if (self.fallbackMetricsCollector == nil) {
		self.fallbackMetricsCollector = [[LaunchDaemonMetricsCollector alloc] init];
	}
	self.isInspectingProcess = YES;
	__weak typeof(self) weakSelf = self;
	[self.fallbackMetricsCollector collectMetricsForItems:@[self.item]
	                                        stateSnapshot:self.stateSnapshot
	                                           jbRootPath:self.jbRootPath
	                                           completion:^(LaunchDaemonMetricsSampleResult *result) {
		(void)result;
		LaunchDaemonDetailViewController *strongSelf = weakSelf;
		if (!strongSelf) {
			return;
		}
		strongSelf.isInspectingProcess = NO;
		if (!strongSelf.isPageVisible) {
			return;
		}
		PSProc *freshProc = [strongSelf.fallbackMetricsCollector buildProcForPID:strongSelf.activePID iconSize:44.0];
		if (freshProc != nil) {
			SockViewController *sockVC = [[SockViewController alloc] initWithProc:freshProc];
			[strongSelf.navigationController pushViewController:sockVC animated:YES];
		} else {
			[strongSelf presentProcessUnavailableAlert];
		}
	}];
}

#pragma mark - UITableViewDataSource & Delegate

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
	(void)tableView;
	return (NSInteger)self.sections.count;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
	(void)tableView;
	if (section < 0 || (NSUInteger)section >= self.sections.count) {
		return 0;
	}
	return (NSInteger)self.sections[(NSUInteger)section].count;
}

- (nullable NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
	(void)tableView;
	if (section < 0 || (NSUInteger)section >= self.sectionTitles.count) {
		return nil;
	}
	return self.sectionTitles[(NSUInteger)section];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
	LaunchDaemonDetailCell *cell = [tableView dequeueReusableCellWithIdentifier:kLaunchDaemonDetailCellReuseID forIndexPath:indexPath];
	LaunchDaemonDetailRow *row = self.sections[(NSUInteger)indexPath.section][(NSUInteger)indexPath.row];
	[cell configureWithRow:row];
	return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
	[tableView deselectRowAtIndexPath:indexPath animated:YES];
	if (indexPath.section < 0 || (NSUInteger)indexPath.section >= self.sections.count) {
		return;
	}
	NSArray<LaunchDaemonDetailRow *> *rows = self.sections[(NSUInteger)indexPath.section];
	if (indexPath.row < 0 || (NSUInteger)indexPath.row >= rows.count) {
		return;
	}
	LaunchDaemonDetailRow *row = rows[(NSUInteger)indexPath.row];
	if (row.isActionRow) {
		[self inspectActiveProcess];
		return;
	}
	if (row.textToCopy.length > 0) {
		[UIPasteboard generalPasteboard].string = row.textToCopy;
		[self showCopiedToastForTitle:row.title];
	}
}

@end

#pragma mark - LaunchDaemonsViewController

@interface LaunchDaemonsViewController () <UISearchBarDelegate>

@property (nonatomic, strong) LaunchDaemonMetricsCollector *metricsCollector;
@property (nonatomic, strong) dispatch_queue_t scanQueue;

@property (nonatomic, strong, nullable) JBRootLocation *jbRootLocation;
@property (nonatomic, copy) NSArray<LaunchDaemonItem *> *allItems;
@property (nonatomic, copy) NSDictionary<NSString *, LaunchDaemonRiskAssessment *> *risksByPlistPath;
@property (nonatomic, strong, nullable) LaunchDaemonServiceStateSnapshot *stateSnapshot;
@property (nonatomic, copy) NSDictionary<NSString *, LaunchDaemonProcessMetrics *> *metricsByLabel;
@property (nonatomic, copy) NSArray<LaunchDaemonItem *> *filteredItems;
@property (nonatomic, strong) NSMutableSet<NSString *> *busyLabels;

@property (nonatomic, copy) NSString *searchText;
@property (nonatomic, assign) NSInteger selectedFilterIndex;
@property (nonatomic, copy, nullable) NSString *scanErrorMessage;
@property (nonatomic, copy, nullable) NSString *bannerErrorMessage;
@property (nonatomic, copy, nullable) NSString *bannerRawErrorDetail;

@property (nonatomic, assign) BOOL isPageVisible;
@property (nonatomic, assign) BOOL isAppInBackground;
@property (nonatomic, assign) BOOL isFullRefreshInFlight;
@property (nonatomic, assign) BOOL isStateRefreshInFlight;
@property (nonatomic, assign) BOOL hasCompletedInitialLoad;
@property (nonatomic, assign) NSUInteger refreshGeneration;
@property (nonatomic, strong, nullable) NSTimer *refreshTimer;
@property (nonatomic, assign) NSTimeInterval configuredRefreshInterval;
@property (nonatomic, assign) NSTimeInterval lastStateSnapshotTimestamp;

@property (nonatomic, strong) UIView *headerContainerView;
@property (nonatomic, strong) UISearchBar *searchBar;
@property (nonatomic, strong) UISegmentedControl *filterControl;
@property (nonatomic, strong) UILabel *summaryLabel;
@property (nonatomic, strong) UIView *errorBannerView;
@property (nonatomic, strong) UILabel *errorBannerLabel;
@property (nonatomic, strong) UILabel *emptyStateLabel;

@end

@implementation LaunchDaemonsViewController

- (instancetype)initWithStyle:(UITableViewStyle)style {
	self = [super initWithStyle:style];
	if (self) {
		_metricsCollector = [[LaunchDaemonMetricsCollector alloc] init];
		_scanQueue = dispatch_queue_create("com.cocoatop.launchdaemons.scan", DISPATCH_QUEUE_SERIAL);
		_allItems = @[];
		_risksByPlistPath = @{};
		_metricsByLabel = @{};
		_filteredItems = @[];
		_busyLabels = [NSMutableSet set];
		_searchText = @"";
		_selectedFilterIndex = 0;
	}
	return self;
}

- (void)dealloc {
	[[NSNotificationCenter defaultCenter] removeObserver:self];
	[self stopRefreshTimer];
	[self.metricsCollector cancelPendingAndReset];
}

- (void)viewDidLoad {
	[super viewDidLoad];

	self.title = @"守护进程";
	self.view.backgroundColor = ld_background_color();
	self.tableView.backgroundColor = ld_background_color();
	self.tableView.separatorColor = ld_separator_color();
	self.tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
	self.tableView.estimatedRowHeight = 96.0;
	self.tableView.rowHeight = UITableViewAutomaticDimension;
	self.tableView.tableFooterView = [[UIView alloc] initWithFrame:CGRectZero];

	[self.tableView registerClass:[LaunchDaemonTableViewCell class] forCellReuseIdentifier:kLaunchDaemonCellReuseID];

	self.navigationItem.rightBarButtonItem =
		[[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
		                                              target:self
		                                              action:@selector(manualRefreshTapped:)];

	UIRefreshControl *refreshControl = [[UIRefreshControl alloc] init];
	[refreshControl addTarget:self action:@selector(pullToRefreshTriggered:) forControlEvents:UIControlEventValueChanged];
	self.refreshControl = refreshControl;

	[self setupHeaderView];
	[self setupEmptyStateLabel];

	NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
	[nc addObserver:self
	       selector:@selector(applicationDidEnterBackground:)
	           name:UIApplicationDidEnterBackgroundNotification
	         object:nil];
	[nc addObserver:self
	       selector:@selector(applicationWillEnterForeground:)
	           name:UIApplicationWillEnterForegroundNotification
	         object:nil];
}

- (void)viewWillAppear:(BOOL)animated {
	[super viewWillAppear:animated];
	self.navigationController.navigationBar.barTintColor = nil;
	self.isPageVisible = YES;
	self.isAppInBackground = ([UIApplication sharedApplication].applicationState == UIApplicationStateBackground);

	[self reloadConfiguredRefreshInterval];
	[self updateSummaryAndErrorViews];
	[self performFullRefreshShowErrorAlert:NO];
	[self startRefreshTimerIfNeeded];
}

- (void)viewDidDisappear:(BOOL)animated {
	[super viewDidDisappear:animated];
	self.isPageVisible = NO;
	[self stopRefreshTimer];
	[self.metricsCollector cancelPendingAndReset];
	self.refreshGeneration += 1;
	self.isFullRefreshInFlight = NO;
	self.isStateRefreshInFlight = NO;
	if (self.refreshControl.isRefreshing) {
		[self.refreshControl endRefreshing];
	}
}

- (void)viewDidLayoutSubviews {
	[super viewDidLayoutSubviews];
	[self updateTableHeaderLayoutIfNeeded];
}

- (void)traitCollectionDidChange:(nullable UITraitCollection *)previousTraitCollection {
	[super traitCollectionDidChange:previousTraitCollection];
	self.errorBannerView.layer.borderColor = [ld_red_color() colorWithAlphaComponent:0.45].CGColor;
}

#pragma mark - Header & Empty State Setup

- (void)setupHeaderView {
	CGFloat initialWidth = CGRectGetWidth(self.tableView.bounds);
	if (initialWidth <= 0.0) {
		initialWidth = 320.0;
	}

	UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0.0, 0.0, initialWidth, 120.0)];
	container.backgroundColor = ld_background_color();

	UISearchBar *searchBar = [[UISearchBar alloc] init];
	searchBar.placeholder = @"搜索守护进程（Label / 路径 / 用户）";
	searchBar.searchBarStyle = UISearchBarStyleMinimal;
	searchBar.autocapitalizationType = UITextAutocapitalizationTypeNone;
	searchBar.autocorrectionType = UITextAutocorrectionTypeNo;
	searchBar.spellCheckingType = UITextSpellCheckingTypeNo;
	searchBar.returnKeyType = UIReturnKeySearch;
	searchBar.delegate = self;
	self.searchBar = searchBar;

	UISegmentedControl *segmented = [[UISegmentedControl alloc] initWithItems:@[@"全部", @"运行中", @"已禁用"]];
	segmented.selectedSegmentIndex = 0;
	[segmented addTarget:self action:@selector(filterSegmentChanged:) forControlEvents:UIControlEventValueChanged];
	self.filterControl = segmented;

	UILabel *summaryLabel = [[UILabel alloc] init];
	summaryLabel.numberOfLines = 0;
	summaryLabel.font = [UIFont systemFontOfSize:12.5];
	summaryLabel.textColor = ld_secondary_label_color();
	summaryLabel.text = @"正在加载守护进程...";
	self.summaryLabel = summaryLabel;

	UIView *errorBanner = [[UIView alloc] init];
	errorBanner.backgroundColor = ld_secondary_background_color();
	errorBanner.layer.cornerRadius = 8.0;
	errorBanner.layer.borderWidth = 1.0;
	errorBanner.layer.borderColor = [ld_red_color() colorWithAlphaComponent:0.45].CGColor;
	errorBanner.hidden = YES;

	UILabel *errorLabel = [[UILabel alloc] init];
	errorLabel.translatesAutoresizingMaskIntoConstraints = NO;
	errorLabel.numberOfLines = 0;
	errorLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
	errorLabel.textColor = ld_red_color();
	[errorBanner addSubview:errorLabel];

	[NSLayoutConstraint activateConstraints:@[
		[errorLabel.topAnchor constraintEqualToAnchor:errorBanner.topAnchor constant:8.0],
		[errorLabel.bottomAnchor constraintEqualToAnchor:errorBanner.bottomAnchor constant:-8.0],
		[errorLabel.leadingAnchor constraintEqualToAnchor:errorBanner.leadingAnchor constant:10.0],
		[errorLabel.trailingAnchor constraintEqualToAnchor:errorBanner.trailingAnchor constant:-10.0]
	]];

	UITapGestureRecognizer *errorTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(errorBannerTapped:)];
	[errorBanner addGestureRecognizer:errorTap];
	errorBanner.userInteractionEnabled = YES;

	self.errorBannerView = errorBanner;
	self.errorBannerLabel = errorLabel;

	UIView *controlsWrapper = [[UIView alloc] init];
	UIStackView *innerStack = [[UIStackView alloc] initWithArrangedSubviews:@[segmented, summaryLabel, errorBanner]];
	innerStack.translatesAutoresizingMaskIntoConstraints = NO;
	innerStack.axis = UILayoutConstraintAxisVertical;
	innerStack.alignment = UIStackViewAlignmentFill;
	innerStack.spacing = 8.0;
	[controlsWrapper addSubview:innerStack];
	[NSLayoutConstraint activateConstraints:@[
		[innerStack.topAnchor constraintEqualToAnchor:controlsWrapper.topAnchor],
		[innerStack.bottomAnchor constraintEqualToAnchor:controlsWrapper.bottomAnchor constant:-10.0],
		[innerStack.leadingAnchor constraintEqualToAnchor:controlsWrapper.leadingAnchor constant:16.0],
		[innerStack.trailingAnchor constraintEqualToAnchor:controlsWrapper.trailingAnchor constant:-16.0]
	]];

	UIView *bottomSeparator = [[UIView alloc] init];
	bottomSeparator.backgroundColor = ld_separator_color();
	[bottomSeparator.heightAnchor constraintEqualToConstant:(1.0 / [UIScreen mainScreen].scale)].active = YES;

	UIStackView *outerStack = [[UIStackView alloc] initWithArrangedSubviews:@[searchBar, controlsWrapper, bottomSeparator]];
	outerStack.translatesAutoresizingMaskIntoConstraints = NO;
	outerStack.axis = UILayoutConstraintAxisVertical;
	outerStack.alignment = UIStackViewAlignmentFill;
	outerStack.spacing = 4.0;
	[container addSubview:outerStack];

	[NSLayoutConstraint activateConstraints:@[
		[outerStack.topAnchor constraintEqualToAnchor:container.topAnchor constant:4.0],
		[outerStack.bottomAnchor constraintEqualToAnchor:container.bottomAnchor],
		[outerStack.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
		[outerStack.trailingAnchor constraintEqualToAnchor:container.trailingAnchor]
	]];

	self.headerContainerView = container;
	self.tableView.tableHeaderView = container;
	[self updateTableHeaderLayoutIfNeeded];
}

- (void)setupEmptyStateLabel {
	UILabel *label = [[UILabel alloc] init];
	label.numberOfLines = 0;
	label.textAlignment = NSTextAlignmentCenter;
	label.font = [UIFont systemFontOfSize:14.0];
	label.textColor = ld_secondary_label_color();
	self.emptyStateLabel = label;
}

- (void)updateTableHeaderLayoutIfNeeded {
	UIView *header = self.headerContainerView;
	if (header == nil) {
		return;
	}
	CGFloat width = CGRectGetWidth(self.tableView.bounds);
	if (width <= 0.0) {
		return;
	}

	CGFloat contentWidth = MAX(120.0, width - 32.0);
	self.summaryLabel.preferredMaxLayoutWidth = contentWidth;
	self.errorBannerLabel.preferredMaxLayoutWidth = MAX(100.0, contentWidth - 20.0);

	CGRect currentFrame = header.frame;
	if (fabs(currentFrame.size.width - width) > 0.5) {
		currentFrame.size.width = width;
		header.frame = currentFrame;
	}
	[header setNeedsLayout];
	[header layoutIfNeeded];

	CGSize fittingSize = [header systemLayoutSizeFittingSize:CGSizeMake(width, UILayoutFittingCompressedSize.height)
	                           withHorizontalFittingPriority:UILayoutPriorityRequired
	                                 verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
	CGFloat targetHeight = ceil(fittingSize.height);
	if (targetHeight <= 0.0) {
		return;
	}

	if (fabs(header.frame.size.height - targetHeight) > 0.5 ||
	    fabs(header.frame.size.width - width) > 0.5) {
		header.frame = CGRectMake(0.0, 0.0, width, targetHeight);
		self.tableView.tableHeaderView = header;
	}
}

#pragma mark - Refresh Interval & Timer Lifecycle

- (void)reloadConfiguredRefreshInterval {
	float rawInterval = [CocoaTopUserDefaults() floatForKey:@"UpdateInterval"];
	if (rawInterval <= 0.0f) {
		self.configuredRefreshInterval = 0.0;
	} else if (rawInterval < 0.5f) {
		self.configuredRefreshInterval = 0.5;
	} else {
		self.configuredRefreshInterval = (NSTimeInterval)rawInterval;
	}
}

- (void)startRefreshTimerIfNeeded {
	[self stopRefreshTimer];
	if (!self.isPageVisible || self.isAppInBackground || self.configuredRefreshInterval <= 0.0) {
		return;
	}
	__weak typeof(self) weakSelf = self;
	self.refreshTimer = [NSTimer scheduledTimerWithTimeInterval:self.configuredRefreshInterval
	                                                    repeats:YES
	                                                      block:^(NSTimer * _Nonnull timer) {
		(void)timer;
		LaunchDaemonsViewController *strongSelf = weakSelf;
		if (!strongSelf) {
			return;
		}
		[strongSelf handleRefreshTimerTick];
	}];
}

- (void)stopRefreshTimer {
	if (self.refreshTimer != nil) {
		[self.refreshTimer invalidate];
		self.refreshTimer = nil;
	}
}

- (void)applicationDidEnterBackground:(NSNotification *)notification {
	(void)notification;
	self.isAppInBackground = YES;
	[self stopRefreshTimer];
	[self.metricsCollector cancelPendingAndReset];
	self.refreshGeneration += 1;
	self.isFullRefreshInFlight = NO;
	self.isStateRefreshInFlight = NO;
}

- (void)applicationWillEnterForeground:(NSNotification *)notification {
	(void)notification;
	self.isAppInBackground = NO;
	if (!self.isPageVisible) {
		return;
	}
	[self reloadConfiguredRefreshInterval];
	[self updateSummaryAndErrorViews];
	[self performFullRefreshShowErrorAlert:NO];
	[self startRefreshTimerIfNeeded];
}

- (void)handleRefreshTimerTick {
	if (!self.isPageVisible || self.isAppInBackground) {
		[self stopRefreshTimer];
		return;
	}
	if (self.busyLabels.count > 0 || self.isFullRefreshInFlight) {
		return;
	}
	if (self.jbRootLocation == nil || self.allItems.count == 0) {
		return;
	}

	NSTimeInterval now = [NSProcessInfo processInfo].systemUptime;
	BOOL shouldRefreshState = (self.jbRootLocation.launchctlExecutable &&
	                           !self.isStateRefreshInFlight &&
	                           (self.lastStateSnapshotTimestamp <= 0.0 ||
	                            (now - self.lastStateSnapshotTimestamp) >= kLaunchDaemonStateRefreshInterval));
	if (shouldRefreshState) {
		[self refreshServiceStateAndMetrics];
	} else {
		[self collectMetricsOnly];
	}
}

#pragma mark - User Actions

- (void)manualRefreshTapped:(UIBarButtonItem *)sender {
	(void)sender;
	[self performFullRefreshShowErrorAlert:YES];
}

- (void)pullToRefreshTriggered:(UIRefreshControl *)sender {
	(void)sender;
	[self performFullRefreshShowErrorAlert:YES];
}

- (void)filterSegmentChanged:(UISegmentedControl *)sender {
	self.selectedFilterIndex = sender.selectedSegmentIndex;
	[self applyFiltersAndReload];
}

- (void)errorBannerTapped:(UITapGestureRecognizer *)gesture {
	(void)gesture;
	NSString *rawDetail = self.bannerRawErrorDetail.length > 0 ? self.bannerRawErrorDetail : self.bannerErrorMessage;
	if (rawDetail.length == 0) {
		return;
	}
	[self presentErrorAlertWithTitle:@"守护进程错误详情" message:rawDetail offerRetry:YES];
}

#pragma mark - UISearchBarDelegate

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
	(void)searchBar;
	self.searchText = searchText ?: @"";
	[self applyFiltersAndReload];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
	[searchBar resignFirstResponder];
}

#pragma mark - Data Refresh Pipeline

- (void)performFullRefreshShowErrorAlert:(BOOL)showErrorAlert {
	self.isFullRefreshInFlight = YES;
	self.refreshGeneration += 1;
	NSUInteger generation = self.refreshGeneration;

	__weak typeof(self) weakSelf = self;
	dispatch_async(self.scanQueue, ^{
		NSError *locatorError = nil;
		JBRootLocation *location = [JBRootLocator locateActiveJBRootWithError:&locatorError];
		if (location == nil) {
			NSString *errMsg = locatorError.localizedDescription.length > 0
				? locatorError.localizedDescription
				: @"未能定位当前活跃的越狱根目录（jbroot）";
			dispatch_async(dispatch_get_main_queue(), ^{
				LaunchDaemonsViewController *strongSelf = weakSelf;
				if (!strongSelf || strongSelf.refreshGeneration != generation) {
					return;
				}
				strongSelf.isFullRefreshInFlight = NO;
				strongSelf.hasCompletedInitialLoad = YES;
				strongSelf.jbRootLocation = nil;
				strongSelf.allItems = @[];
				strongSelf.risksByPlistPath = @{};
				strongSelf.stateSnapshot = nil;
				strongSelf.metricsByLabel = @{};
				strongSelf.scanErrorMessage = errMsg;
				strongSelf.bannerErrorMessage = [NSString stringWithFormat:@"隐根定位失败：%@（点击查看/重试）", errMsg];
				strongSelf.bannerRawErrorDetail = errMsg;
				[strongSelf.refreshControl endRefreshing];
				[strongSelf applyFiltersAndReload];
				if (showErrorAlert) {
					[strongSelf presentErrorAlertWithTitle:@"隐根定位失败" message:errMsg offerRetry:YES];
				}
			});
			return;
		}

		NSError *scanError = nil;
		NSArray<LaunchDaemonItem *> *scannedItems = [LaunchDaemonItem scanLaunchDaemonsInLocation:location error:&scanError];
		NSMutableDictionary<NSString *, LaunchDaemonRiskAssessment *> *risks = [NSMutableDictionary dictionaryWithCapacity:scannedItems.count];
		for (LaunchDaemonItem *item in scannedItems) {
			LaunchDaemonRiskAssessment *risk = [LaunchDaemonRiskAdvisor assessItem:item jbRootPath:location.jbRootPath];
			risks[item.plistPath] = risk;
		}
		NSString *scanErrMsg = scanError.localizedDescription;

		dispatch_async(dispatch_get_main_queue(), ^{
			LaunchDaemonsViewController *strongSelf = weakSelf;
			if (!strongSelf || strongSelf.refreshGeneration != generation) {
				return;
			}
			strongSelf.jbRootLocation = location;
			strongSelf.allItems = scannedItems;
			strongSelf.risksByPlistPath = risks;
			strongSelf.hasCompletedInitialLoad = YES;
			strongSelf.scanErrorMessage = scanErrMsg;

			if (scanErrMsg.length > 0) {
				strongSelf.bannerErrorMessage = [NSString stringWithFormat:@"目录扫描异常：%@（点击查看/重试）", scanErrMsg];
				strongSelf.bannerRawErrorDetail = scanErrMsg;
			}

			[strongSelf applyFiltersAndReload];

			if (!location.launchctlExecutable) {
				NSString *launchctlErr = [NSString stringWithFormat:@"未找到可执行的 launchctl（%@），无法读取服务运行状态或执行开关操作。", location.launchctlPath];
				strongSelf.isFullRefreshInFlight = NO;
				strongSelf.stateSnapshot = nil;
				strongSelf.bannerErrorMessage = @"launchctl 不可执行，仅展示配置列表（点击查看详情）";
				strongSelf.bannerRawErrorDetail = launchctlErr;
				[strongSelf.refreshControl endRefreshing];
				[strongSelf applyFiltersAndReload];
				[strongSelf collectMetricsOnly];
				if (showErrorAlert) {
					[strongSelf presentErrorAlertWithTitle:@"launchctl 不可用" message:launchctlErr offerRetry:YES];
				}
				return;
			}

			[[LaunchDaemonManager sharedManager] fetchServiceStateSnapshotWithLocation:location
			                                                                completion:^(LaunchDaemonServiceStateSnapshot *snapshot) {
				LaunchDaemonsViewController *snapSelf = weakSelf;
				if (!snapSelf || snapSelf.refreshGeneration != generation) {
					return;
				}
				snapSelf.isFullRefreshInFlight = NO;
				snapSelf.stateSnapshot = snapshot;
				snapSelf.lastStateSnapshotTimestamp = [NSProcessInfo processInfo].systemUptime;
				[snapSelf.refreshControl endRefreshing];

				if (!snapshot.succeeded) {
					NSString *diag = ld_snapshot_diagnostic_detail(snapshot);
					snapSelf.bannerErrorMessage = @"launchctl 状态查询失败（点击查看原始报错并复制）";
					snapSelf.bannerRawErrorDetail = diag;
					[snapSelf applyFiltersAndReload];
					if (showErrorAlert) {
						[snapSelf presentErrorAlertWithTitle:@"launchctl 状态查询失败" message:diag offerRetry:YES];
					}
				} else {
					if (snapSelf.scanErrorMessage.length > 0) {
						snapSelf.bannerErrorMessage = [NSString stringWithFormat:@"目录扫描异常：%@（点击查看/重试）", snapSelf.scanErrorMessage];
						snapSelf.bannerRawErrorDetail = snapSelf.scanErrorMessage;
					} else {
						snapSelf.bannerErrorMessage = nil;
						snapSelf.bannerRawErrorDetail = nil;
					}
					[snapSelf applyFiltersAndReload];
				}
				[snapSelf collectMetricsOnly];
			}];
		});
	});
}

- (void)refreshServiceStateAndMetrics {
	JBRootLocation *location = self.jbRootLocation;
	if (location == nil || !location.launchctlExecutable || self.isStateRefreshInFlight) {
		return;
	}
	self.isStateRefreshInFlight = YES;
	NSUInteger generation = self.refreshGeneration;

	__weak typeof(self) weakSelf = self;
	[[LaunchDaemonManager sharedManager] fetchServiceStateSnapshotWithLocation:location
	                                                                completion:^(LaunchDaemonServiceStateSnapshot *snapshot) {
		LaunchDaemonsViewController *strongSelf = weakSelf;
		if (!strongSelf || strongSelf.refreshGeneration != generation) {
			return;
		}
		strongSelf.isStateRefreshInFlight = NO;
		strongSelf.stateSnapshot = snapshot;
		strongSelf.lastStateSnapshotTimestamp = [NSProcessInfo processInfo].systemUptime;
		if (!snapshot.succeeded) {
			strongSelf.bannerErrorMessage = @"launchctl 状态查询失败（点击查看原始报错并复制）";
			strongSelf.bannerRawErrorDetail = ld_snapshot_diagnostic_detail(snapshot);
		} else if (strongSelf.scanErrorMessage.length == 0) {
			strongSelf.bannerErrorMessage = nil;
			strongSelf.bannerRawErrorDetail = nil;
		}
		[strongSelf applyFiltersAndReload];
		[strongSelf collectMetricsOnly];
	}];
}

- (void)collectMetricsOnly {
	if (!self.isPageVisible || self.isAppInBackground) {
		return;
	}
	if (self.allItems.count == 0) {
		return;
	}
	NSUInteger generation = self.refreshGeneration;
	__weak typeof(self) weakSelf = self;
	[self.metricsCollector collectMetricsForItems:self.allItems
	                                stateSnapshot:self.stateSnapshot
	                                   jbRootPath:self.jbRootLocation.jbRootPath
	                                   completion:^(LaunchDaemonMetricsSampleResult *result) {
		LaunchDaemonsViewController *strongSelf = weakSelf;
		if (!strongSelf || strongSelf.refreshGeneration != generation || !strongSelf.isPageVisible) {
			return;
		}
		if (result.skippedBecauseBusy) {
			return;
		}
		if (result.succeeded || result.metricsByLabel.count > 0) {
			strongSelf.metricsByLabel = result.metricsByLabel;
			[strongSelf.tableView reloadData];
		}
	}];
}

#pragma mark - Filtering & Summary UI

- (nullable LaunchDaemonRuntimeStatus *)runtimeStatusForItem:(LaunchDaemonItem *)item {
	if (self.stateSnapshot == nil) {
		return nil;
	}
	return [self.stateSnapshot statusForLabel:item.label];
}

- (void)applyFiltersAndReload {
	NSString *query = [self.searchText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
	NSMutableArray<LaunchDaemonItem *> *matched = [NSMutableArray arrayWithCapacity:self.allItems.count];

	for (LaunchDaemonItem *item in self.allItems) {
		LaunchDaemonRuntimeStatus *status = [self runtimeStatusForItem:item];
		LaunchDaemonRunState state = status ? status.state : LaunchDaemonRunStateUnloaded;

		if (self.selectedFilterIndex == 1) {
			if (state != LaunchDaemonRunStateRunning && state != LaunchDaemonRunStateRunningDisabled) {
				continue;
			}
		} else if (self.selectedFilterIndex == 2) {
			if (state != LaunchDaemonRunStateDisabled && state != LaunchDaemonRunStateRunningDisabled) {
				continue;
			}
		}

		if (query.length > 0) {
			BOOL hit = ld_string_contains_case_insensitive(item.label, query) ||
			           ld_string_contains_case_insensitive(item.fileName, query) ||
			           ld_string_contains_case_insensitive(item.executablePath, query) ||
			           ld_string_contains_case_insensitive(item.commandLineDisplay, query) ||
			           ld_string_contains_case_insensitive(item.userName, query);
			if (!hit) {
				continue;
			}
		}
		[matched addObject:item];
	}

	self.filteredItems = matched;
	[self updateSummaryAndErrorViews];
	[self updateEmptyStateView];
	[self.tableView reloadData];
}

- (void)updateSummaryAndErrorViews {
	NSUInteger totalCount = self.allItems.count;
	NSUInteger runningCount = 0;
	NSUInteger disabledCount = 0;
	for (LaunchDaemonItem *item in self.allItems) {
		LaunchDaemonRuntimeStatus *status = [self runtimeStatusForItem:item];
		LaunchDaemonRunState state = status ? status.state : LaunchDaemonRunStateUnloaded;
		if (state == LaunchDaemonRunStateRunning || state == LaunchDaemonRunStateRunningDisabled) {
			runningCount += 1;
		}
		if (state == LaunchDaemonRunStateDisabled || state == LaunchDaemonRunStateRunningDisabled) {
			disabledCount += 1;
		}
	}

	NSString *refreshText = (self.configuredRefreshInterval > 0.0)
		? [NSString stringWithFormat:@"自动刷新 %.1fs", self.configuredRefreshInterval]
		: @"手动刷新";

	NSString *query = [self.searchText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
	BOOL isFiltering = (self.selectedFilterIndex != 0 || query.length > 0);
	if (isFiltering) {
		self.summaryLabel.text = [NSString stringWithFormat:@"显示 %lu / 共 %lu 项 · 运行中 %lu · 已禁用 %lu · %@",
		                          (unsigned long)self.filteredItems.count,
		                          (unsigned long)totalCount,
		                          (unsigned long)runningCount,
		                          (unsigned long)disabledCount,
		                          refreshText];
	} else {
		self.summaryLabel.text = [NSString stringWithFormat:@"共 %lu 项 · 运行中 %lu · 已禁用 %lu · %@",
		                          (unsigned long)totalCount,
		                          (unsigned long)runningCount,
		                          (unsigned long)disabledCount,
		                          refreshText];
	}

	if (self.bannerErrorMessage.length > 0) {
		self.errorBannerLabel.text = self.bannerErrorMessage;
		self.errorBannerView.hidden = NO;
	} else {
		self.errorBannerLabel.text = nil;
		self.errorBannerView.hidden = YES;
	}

	[self updateTableHeaderLayoutIfNeeded];
}

- (void)updateEmptyStateView {
	if (self.filteredItems.count > 0) {
		self.tableView.backgroundView = nil;
		return;
	}
	if (!self.hasCompletedInitialLoad) {
		self.emptyStateLabel.text = @"正在扫描守护进程...";
	} else if (self.bannerErrorMessage.length > 0 && self.allItems.count == 0) {
		self.emptyStateLabel.text = @"无法加载守护进程\n请点击上方红色错误栏查看详情或下拉重试";
	} else if (self.allItems.count == 0) {
		self.emptyStateLabel.text = @"未在当前越狱环境中发现守护进程配置";
	} else {
		self.emptyStateLabel.text = @"无匹配的守护进程";
	}
	self.tableView.backgroundView = self.emptyStateLabel;
}

#pragma mark - Daemon Switch & Risk Confirmation

- (nullable LaunchDaemonItem *)itemForLabel:(NSString *)label {
	for (LaunchDaemonItem *item in self.allItems) {
		if ([item.label isEqualToString:label]) {
			return item;
		}
	}
	return nil;
}

- (void)handleToggleForLabel:(NSString *)label targetEnabled:(BOOL)targetEnabled senderSwitch:(UISwitch *)senderSwitch {
	LaunchDaemonItem *item = [self itemForLabel:label];
	if (item == nil ||
	    [self.busyLabels containsObject:label] ||
	    !item.parseSucceeded ||
	    self.jbRootLocation == nil ||
	    !self.jbRootLocation.launchctlExecutable) {
		[senderSwitch setOn:!targetEnabled animated:YES];
		return;
	}

	LaunchDaemonRiskAssessment *risk = self.risksByPlistPath[item.plistPath];
	if (risk == nil) {
		risk = [LaunchDaemonRiskAdvisor assessItem:item jbRootPath:self.jbRootLocation.jbRootPath];
	}

	if (!targetEnabled && risk.requiresConfirmationBeforeDisable) {
		// 先复位开关，防止取消后 UI 状态错位
		[senderSwitch setOn:YES animated:YES];

		NSString *alertTitle = risk.warningTitle.length > 0 ? risk.warningTitle : @"风险操作确认";
		NSString *categoryTitle = risk.categoryTitle.length > 0 ? risk.categoryTitle : @"风险服务";
		NSString *alertMessage = [NSString stringWithFormat:@"服务：%@\n风险类别：%@\n\n%@",
		                          item.label,
		                          categoryTitle,
		                          risk.warningMessage];

		UIAlertController *alert = [UIAlertController alertControllerWithTitle:alertTitle
		                                                               message:alertMessage
		                                                        preferredStyle:UIAlertControllerStyleAlert];
		[alert addAction:[UIAlertAction actionWithTitle:@"取消"
		                                          style:UIAlertActionStyleCancel
		                                        handler:nil]];

		BOOL isHighRisk = (risk.level == LaunchDaemonRiskLevelHigh);
		NSString *confirmTitle = isHighRisk ? @"仍要关闭" : @"确认关闭";
		UIAlertActionStyle confirmStyle = isHighRisk ? UIAlertActionStyleDestructive : UIAlertActionStyleDefault;

		__weak typeof(self) weakSelf = self;
		[alert addAction:[UIAlertAction actionWithTitle:confirmTitle
		                                          style:confirmStyle
		                                        handler:^(UIAlertAction * _Nonnull action) {
			(void)action;
			LaunchDaemonsViewController *strongSelf = weakSelf;
			if (!strongSelf) {
				return;
			}
			[strongSelf executeToggleForItem:item targetEnabled:NO];
		}]];

		UIViewController *presenter = self.navigationController ?: self;
		[presenter presentViewController:alert animated:YES completion:nil];
		return;
	}

	[self executeToggleForItem:item targetEnabled:targetEnabled];
}

- (void)executeToggleForItem:(LaunchDaemonItem *)item targetEnabled:(BOOL)targetEnabled {
	JBRootLocation *location = self.jbRootLocation;
	if (location == nil || !location.launchctlExecutable) {
		return;
	}
	if ([self.busyLabels containsObject:item.label]) {
		return;
	}

	[self.busyLabels addObject:item.label];
	[self.tableView reloadData];

	__weak typeof(self) weakSelf = self;
	[[LaunchDaemonManager sharedManager] setDaemonEnabled:targetEnabled
	                                                label:item.label
	                                            plistPath:item.plistPath
	                                             location:location
	                                           completion:^(LaunchDaemonOperationResult *result) {
		LaunchDaemonsViewController *strongSelf = weakSelf;
		if (!strongSelf) {
			return;
		}
		[strongSelf.busyLabels removeObject:item.label];

		if (result.refreshedSnapshot != nil) {
			strongSelf.stateSnapshot = result.refreshedSnapshot;
			strongSelf.lastStateSnapshotTimestamp = [NSProcessInfo processInfo].systemUptime;
			if (!result.refreshedSnapshot.succeeded) {
				strongSelf.bannerErrorMessage = @"launchctl 状态查询失败（点击查看原始报错并复制）";
				strongSelf.bannerRawErrorDetail = ld_snapshot_diagnostic_detail(result.refreshedSnapshot);
			} else if (strongSelf.scanErrorMessage.length == 0) {
				strongSelf.bannerErrorMessage = nil;
				strongSelf.bannerRawErrorDetail = nil;
			}
		}

		[strongSelf applyFiltersAndReload];
		[strongSelf collectMetricsOnly];

		BOOL failed = (!result.succeeded ||
		               (result.refreshedSnapshot != nil && !result.refreshedSnapshot.succeeded));
		if (failed) {
			NSString *title = targetEnabled ? @"开启守护进程失败" : @"关闭守护进程失败";
			NSString *detail = ld_operation_diagnostic_detail(result);
			[strongSelf presentErrorAlertWithTitle:title message:detail offerRetry:NO];
		}
	}];
}

- (void)presentErrorAlertWithTitle:(NSString *)title message:(NSString *)message offerRetry:(BOOL)offerRetry {
	NSString *safeMessage = message.length > 0 ? message : @"发生未知错误";
	UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
	                                                               message:safeMessage
	                                                        preferredStyle:UIAlertControllerStyleAlert];
	[alert addAction:[UIAlertAction actionWithTitle:@"复制错误信息"
	                                          style:UIAlertActionStyleDefault
	                                        handler:^(UIAlertAction * _Nonnull action) {
		(void)action;
		[UIPasteboard generalPasteboard].string = safeMessage;
	}]];
	if (offerRetry) {
		__weak typeof(self) weakSelf = self;
		[alert addAction:[UIAlertAction actionWithTitle:@"重试刷新"
		                                          style:UIAlertActionStyleDefault
		                                        handler:^(UIAlertAction * _Nonnull action) {
			(void)action;
			LaunchDaemonsViewController *strongSelf = weakSelf;
			if (!strongSelf) {
				return;
			}
			[strongSelf performFullRefreshShowErrorAlert:YES];
		}]];
	}
	[alert addAction:[UIAlertAction actionWithTitle:@"确定"
	                                          style:UIAlertActionStyleCancel
	                                        handler:nil]];

	UIViewController *presenter = self.navigationController ?: self;
	if (presenter.presentedViewController != nil) {
		return;
	}
	[presenter presentViewController:alert animated:YES completion:nil];
}

#pragma mark - UITableViewDataSource & Delegate

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
	(void)tableView;
	return 1;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
	(void)tableView;
	(void)section;
	return (NSInteger)self.filteredItems.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
	LaunchDaemonTableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kLaunchDaemonCellReuseID forIndexPath:indexPath];
	LaunchDaemonItem *item = self.filteredItems[(NSUInteger)indexPath.row];
	LaunchDaemonRiskAssessment *risk = self.risksByPlistPath[item.plistPath];
	if (risk == nil) {
		risk = [LaunchDaemonRiskAdvisor assessItem:item jbRootPath:self.jbRootLocation.jbRootPath];
	}
	LaunchDaemonRuntimeStatus *runtimeStatus = [self runtimeStatusForItem:item];
	LaunchDaemonProcessMetrics *metrics = self.metricsByLabel[item.label];
	BOOL isBusy = [self.busyLabels containsObject:item.label];
	BOOL switchEnabled = (item.parseSucceeded &&
	                      self.jbRootLocation != nil &&
	                      self.jbRootLocation.launchctlExecutable);

	__weak typeof(self) weakSelf = self;
	[cell configureWithItem:item
	                   risk:risk
	          runtimeStatus:runtimeStatus
	                metrics:metrics
	                 isBusy:isBusy
	          switchEnabled:switchEnabled
	          toggleHandler:^(NSString *label, BOOL targetEnabled, UISwitch *senderSwitch) {
		LaunchDaemonsViewController *strongSelf = weakSelf;
		if (!strongSelf) {
			return;
		}
		[strongSelf handleToggleForLabel:label targetEnabled:targetEnabled senderSwitch:senderSwitch];
	}];
	return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
	[tableView deselectRowAtIndexPath:indexPath animated:YES];
	[self.searchBar resignFirstResponder];

	if (indexPath.row < 0 || (NSUInteger)indexPath.row >= self.filteredItems.count) {
		return;
	}
	LaunchDaemonItem *item = self.filteredItems[(NSUInteger)indexPath.row];
	LaunchDaemonRiskAssessment *risk = self.risksByPlistPath[item.plistPath];
	if (risk == nil) {
		risk = [LaunchDaemonRiskAdvisor assessItem:item jbRootPath:self.jbRootLocation.jbRootPath];
	}
	LaunchDaemonRuntimeStatus *runtimeStatus = [self runtimeStatusForItem:item];
	LaunchDaemonProcessMetrics *metrics = self.metricsByLabel[item.label];

	LaunchDaemonDetailViewController *detailVC =
		[[LaunchDaemonDetailViewController alloc] initWithItem:item
		                                                  risk:risk
		                                         runtimeStatus:runtimeStatus
		                                               metrics:metrics
		                                         stateSnapshot:self.stateSnapshot
		                                            jbRootPath:self.jbRootLocation.jbRootPath
		                                      metricsCollector:self.metricsCollector];
	[self.navigationController pushViewController:detailVC animated:YES];
}

@end

NS_ASSUME_NONNULL_END
