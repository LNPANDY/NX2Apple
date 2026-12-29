// Launcher for the Windows build: a UIKit port of dm/ios/Sources/Launcher.swift (SwiftUI), so
// the app builds with clang alone and needs no Swift toolchain.
//
// The contract is unchanged: dm_show_launcher(view_controller, done) shows the settings screen
// over the root view controller, puts every setting into the environment when Play is pressed,
// then calls done(). It returns false (and does not call done) when there is no launcher: no
// dm/launcher.json, DM_LAUNCHER=0, or a file it cannot read — front_ios.m then starts the game
// at once.
//
// The JSON comes from dm/games/settings.py, which is the same file the Swift launcher reads, so
// every field the Swift model decodes must be honoured here:
//
//   env      the environment variable the setting sets (required)
//   kind     "choice" (options [[value, label]]), "range" (min / max / step, shown as a
//            percentage) or "toggle" (on / off - the two values the variable takes; "1" / "0"
//            when absent)
//   label    the row's title (required)
//   note     the section footer explaining the setting (required, may be empty)
//   default  the shipped value (required)
//   section  the heading the row sits under; older bundles have none, then it is "Game"
//   on/off   a toggle's two values
//
// Behaviour that the Swift side has and a naive port would lose:
//   * a variable set by an env file (Documents/env.txt, the bundle's dm/env.txt; main.m lists
//     them in DM_ENV_FILE_KEYS) is shown but kept - the row is disabled and the note says so;
//   * only a value that differs from the game's default is saved, so a setting the player left
//     alone follows the defaults of a later build;
//   * "Reset to tested defaults" forgets every saved choice;
//   * rows are grouped into sections, in the order they first appear.
#import <UIKit/UIKit.h>
#import <os/proc.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern int front_screen_max_fps(void);

#pragma mark - model

@interface NspbSetting : NSObject
@property (copy) NSString *env, *kind, *label, *note, *def, *section, *needs;
@property (copy) NSArray<NSArray<NSString *> *> *options;   // choice: [value, label]
@property (copy) NSString *on, *off;                        // toggle values, resolved
@property double min, max, step;
@property BOOL hasMin, hasMax, hasStep;
@end

@implementation NspbSetting
- (NSString *)sectionTitle { return self.section.length ? self.section : @"Game"; }
- (NSString *)onValue { return self.on.length ? self.on : @"1"; }
- (NSString *)offValue { return self.off.length ? self.off : @"0"; }

// A range compares as numbers (a slider writes "1.00" for 1.0), as Setting.isDefault does.
- (BOOL)isDefault:(NSString *)v {
    if ([self.kind isEqualToString:@"range"]) {
        double a = v.doubleValue, b = self.def.doubleValue;
        return fabs(a - b) < 1e-6;
    }
    return [v isEqualToString:self.def] ? YES : NO;
}

// A saved value is only offered back when the game still lists it.
- (BOOL)accepts:(NSString *)v {
    if ([self.kind isEqualToString:@"choice"]) {
        for (NSArray<NSString *> *o in self.options)
            if ([o[0] isEqualToString:v]) return YES;
        return NO;
    }
    if ([self.kind isEqualToString:@"range"]) {
        if (!self.hasMin || !self.hasMax) return NO;
        double n = v.doubleValue;
        return isfinite(n) && n >= self.min && n <= self.max;
    }
    if ([self.kind isEqualToString:@"toggle"])
        return [v isEqualToString:self.onValue] || [v isEqualToString:self.offValue];
    return YES;
}
@end

static NSString *nspb_str(NSDictionary *d, NSString *k) {
    id v = d[k];
    return [v isKindOfClass:NSString.class] ? v : nil;
}

static NSArray<NspbSetting *> *nspb_load_settings(NSData *data) {
    id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![root isKindOfClass:NSDictionary.class] || ![root[@"settings"] isKindOfClass:NSArray.class])
        return nil;
    NSMutableArray<NspbSetting *> *out = [NSMutableArray array];
    for (NSDictionary *d in root[@"settings"]) {
        if (![d isKindOfClass:NSDictionary.class]) return nil;
        NspbSetting *s = [NspbSetting new];
        s.env = nspb_str(d, @"env");
        s.kind = nspb_str(d, @"kind");
        s.label = nspb_str(d, @"label");
        s.note = nspb_str(d, @"note");
        s.def = nspb_str(d, @"default");
        s.section = nspb_str(d, @"section");
        s.needs = nspb_str(d, @"needs");
        s.on = nspb_str(d, @"on");
        s.off = nspb_str(d, @"off");
        // env, kind, label, note and default are all required by the Swift Decodable
        if (!s.env || !s.kind || !s.label || !s.note || !s.def) return nil;
        if ([d[@"options"] isKindOfClass:NSArray.class]) {
            NSMutableArray<NSArray<NSString *> *> *opts = [NSMutableArray array];
            for (id o in d[@"options"]) {
                if (![o isKindOfClass:NSArray.class] || [o count] < 2 ||
                    ![o[0] isKindOfClass:NSString.class] || ![o[1] isKindOfClass:NSString.class])
                    return nil;
                [opts addObject:@[o[0], o[1]]];
            }
            s.options = opts;
        }
        if ([d[@"min"] isKindOfClass:NSNumber.class]) { s.min = [d[@"min"] doubleValue]; s.hasMin = YES; }
        if ([d[@"max"] isKindOfClass:NSNumber.class]) { s.max = [d[@"max"] doubleValue]; s.hasMax = YES; }
        if ([d[@"step"] isKindOfClass:NSNumber.class]) { s.step = [d[@"step"] doubleValue]; s.hasStep = YES; }
        [out addObject:s];
    }
    return out;
}

@interface NspbModel : NSObject
@property (strong) NSArray<NspbSetting *> *settings;
@property (strong) NSArray<NSString *> *sections;
@property (strong) NSSet<NSString *> *fromFile;   // set by an env file or launch environment: shown, not changed
@property (strong) NSSet<NSString *> *fromLaunch; // subset of fromFile set by DM_ENV_LAUNCH_KEYS
@property (assign) BOOL ignoreSaved;              // DM_SAVED_CHOICES=0: start from defaults without touching UserDefaults
@property (strong) NSMutableDictionary<NSString *, NSString *> *values;
@property (strong) NSUserDefaults *defaults;
- (instancetype)initWith:(NSArray<NspbSetting *> *)settings;
- (BOOL)changed;
- (void)reset;
- (void)apply;
@end

static NSArray<NSArray<NSString *> *> *nspb_offered_options(NspbSetting *s, NSString *current) {
    NSArray<NSArray<NSString *> *> *options = s.options ?: @[];
    if (![s.env isEqualToString:@"DM_FPS_TARGET"] || front_screen_max_fps() >= 120) {
        return options;
    }
    NSMutableArray<NSArray<NSString *> *> *filtered = [NSMutableArray arrayWithCapacity:options.count];
    for (NSArray<NSString *> *o in options) {
        if (o.count < 2) continue;
        NSString *val = o[0];
        if ((![val isEqualToString:@"120"] && ![val isEqualToString:@"40"]) ||
            (current && [val isEqualToString:current])) {
            [filtered addObject:o];
        }
    }
    return filtered;
}

@implementation NspbModel
- (instancetype)initWith:(NSArray<NspbSetting *> *)settings {
    if (!(self = [super init])) return nil;
    _settings = settings;
    _values = [NSMutableDictionary dictionary];
    _defaults = NSUserDefaults.standardUserDefaults;
    NSDictionary<NSString *, NSString *> *env = NSProcessInfo.processInfo.environment;
    NSMutableSet<NSString *> *launchKeys = [NSMutableSet set];
    for (NSString *k in [(env[@"DM_ENV_LAUNCH_KEYS"] ?: @"") componentsSeparatedByString:@" "])
        if (k.length) [launchKeys addObject:k];
    _fromLaunch = launchKeys;
    NSMutableSet<NSString *> *ff = [NSMutableSet setWithSet:launchKeys];
    for (NSString *k in [(env[@"DM_ENV_FILE_KEYS"] ?: @"") componentsSeparatedByString:@" "])
        if (k.length) [ff addObject:k];
    _fromFile = ff;
    _ignoreSaved = [env[@"DM_SAVED_CHOICES"] isEqualToString:@"0"];
    if (_ignoreSaved) {
        fprintf(stderr, "launcher: saved choices ignored (DM_SAVED_CHOICES=0)\n");
    }
    NSMutableArray<NSString *> *sections = [NSMutableArray array];
    for (NspbSetting *s in settings) {
        NSString *v = nil;
        NSString *envv = env[s.env];
        if ([ff containsObject:s.env] && envv) {
            v = envv;
        } else if (!_ignoreSaved) {
            id raw = [_defaults objectForKey:[@"launcher." stringByAppendingString:s.env]];
            NSString *saved = [raw isKindOfClass:NSString.class] ? (NSString *)raw : nil;
            v = (saved && [s accepts:saved]) ? saved : s.def;
        } else {
            v = s.def;
        }
        _values[s.env] = v;
        if (![sections containsObject:s.sectionTitle]) [sections addObject:s.sectionTitle];
    }
    _sections = sections;
    return self;
}

- (NSString *)value:(NspbSetting *)s { return self.values[s.env] ?: s.def; }
- (BOOL)locked:(NspbSetting *)s { return [self.fromFile containsObject:s.env]; }

- (BOOL)visible:(NspbSetting *)s {
    if (!s.needs.length) return YES;
    NSRange eq = [s.needs rangeOfString:@"="];
    if (eq.location == NSNotFound) return YES;
    NSString *key = [s.needs substringToIndex:eq.location];
    NSString *want = [s.needs substringFromIndex:eq.location + 1];
    NSString *cur = self.values[key];
    if (!cur) return YES;
    return [cur isEqualToString:want];
}

- (NSString *)noteFor:(NspbSetting *)s {
    if (![self locked:s]) return s.note;
    NSString *suffix = [self.fromLaunch containsObject:s.env] ? @"Set at launch" : @"Set by an env file";
    return s.note.length ? [NSString stringWithFormat:@"%@ · %@", s.note, suffix] : suffix;
}

- (BOOL)changed {
    for (NspbSetting *s in self.settings) {
        if ([self.fromFile containsObject:s.env]) continue;
        if (![s isDefault:[self value:s]]) return YES;
    }
    return NO;
}

- (void)reset {
    for (NspbSetting *s in self.settings) {
        if (!self.ignoreSaved) {
            [self.defaults removeObjectForKey:[@"launcher." stringByAppendingString:s.env]];
        }
        if (![self.fromFile containsObject:s.env]) self.values[s.env] = s.def;
    }
    fprintf(stderr, "launcher: settings reset to the game's defaults\n");
}

- (void)apply {
    for (NspbSetting *s in self.settings) {
        NSString *v = [self value:s];
        if ([self.fromFile containsObject:s.env]) {
            const char *src = [self.fromLaunch containsObject:s.env] ? "launch environment" : "env file";
            fprintf(stderr, "launcher: %s kept at %s (%s)\n", s.env.UTF8String, v.UTF8String, src);
            continue;
        }
        if (!self.ignoreSaved) {
            NSString *key = [@"launcher." stringByAppendingString:s.env];
            if ([s isDefault:v]) [self.defaults removeObjectForKey:key];
            else [self.defaults setObject:v forKey:key];
        }
        setenv(s.env.UTF8String, v.UTF8String, 1);
        fprintf(stderr, "launcher: %s=%s%s\n", s.env.UTF8String, v.UTF8String,
                [s isDefault:v] ? "" : " (changed)");
    }
}
@end

#pragma mark - views

static UILabel *nspb_body(NSString *text) {
    UILabel *l = [UILabel new];
    l.text = text;
    l.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    l.numberOfLines = 0;
    l.translatesAutoresizingMaskIntoConstraints = NO;
    [l setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    return l;
}

static UILabel *nspb_value(NSString *text) {
    UILabel *l = [UILabel new];
    l.text = text;
    l.textColor = UIColor.secondaryLabelColor;
    l.font = [UIFont monospacedDigitSystemFontOfSize:
              [UIFont preferredFontForTextStyle:UIFontTextStyleBody].pointSize
                                                   weight:UIFontWeightRegular];
    l.translatesAutoresizingMaskIntoConstraints = NO;
    return l;
}

// A settings row: label (+ its note) on the left, the control on the right.
@interface NspbRowCell : UITableViewCell
@end

@implementation NspbRowCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuse {
    return [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
}
@end

@interface NspbSettingsVC : UITableViewController
@property (strong) NspbModel *m;
@property (copy) void (^onReset)(void);
@property (strong) NSTimer *timer;
@property (strong) UILabel *memory;
@end

@implementation NspbSettingsVC

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return (NSInteger)self.m.sections.count + 2; }

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)sec {
    if (sec < (NSInteger)self.m.sections.count) {
        return (NSInteger)[self rowsInSection:sec].count;
    }
    return 1;   // reset row, then the memory row
}

- (NSArray<NspbSetting *> *)rowsInSection:(NSInteger)sec {
    NSString *title = self.m.sections[(NSUInteger)sec];
    NSMutableArray<NspbSetting *> *rows = [NSMutableArray array];
    for (NspbSetting *s in self.m.settings)
        if ([s.sectionTitle isEqualToString:title] && [self.m visible:s]) [rows addObject:s];
    return rows;
}

- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)sec {
    if (sec < (NSInteger)self.m.sections.count) return self.m.sections[(NSUInteger)sec];
    return nil;
}

- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)sec {
    if (sec < (NSInteger)self.m.sections.count) {
        NSArray<NspbSetting *> *rows = [self rowsInSection:sec];
        NSMutableArray<NSString *> *notes = [NSMutableArray array];
        for (NspbSetting *s in rows) {
            NSString *n = [self.m noteFor:s];
            if (n.length) [notes addObject:n];
        }
        return notes.count ? [notes componentsJoinedByString:@"\n"] : nil;
    }
    if (sec == (NSInteger)self.m.sections.count)
        return @"Brings back all settings this game was tested with.";
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                               reuseIdentifier:nil];
    c.selectionStyle = UITableViewCellSelectionStyleNone;
    c.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    UIView *v = c.contentView;
    UILayoutGuide *g = v.layoutMarginsGuide;

    if (ip.section >= (NSInteger)self.m.sections.count) {
        if (ip.section == (NSInteger)self.m.sections.count) {   // Reset to tested defaults
            c.textLabel.text = @"Reset to tested defaults";
            c.textLabel.textColor = UIColor.linkColor;
            c.textLabel.enabled = [self.m changed];
            c.selectionStyle = [self.m changed] ? UITableViewCellSelectionStyleDefault
                                                : UITableViewCellSelectionStyleNone;
            return c;
        }
        UILabel *l = nspb_body(@"Memory available");   // the same live figure as Launcher.swift
        self.memory = nspb_value([NSByteCountFormatter
                                  stringFromByteCount:(long long)os_proc_available_memory()
                                  countStyle:NSByteCountFormatterCountStyleMemory]);
        [v addSubview:l]; [v addSubview:self.memory];
        [NSLayoutConstraint activateConstraints:@[
            [l.leadingAnchor constraintEqualToAnchor:g.leadingAnchor],
            [l.centerYAnchor constraintEqualToAnchor:v.centerYAnchor],
            [self.memory.trailingAnchor constraintEqualToAnchor:g.trailingAnchor],
            [self.memory.centerYAnchor constraintEqualToAnchor:v.centerYAnchor],
            [v.heightAnchor constraintGreaterThanOrEqualToConstant:52]]];
        return c;
    }

    NspbSetting *s = [self rowsInSection:ip.section][(NSUInteger)ip.row];
    BOOL locked = [self.m locked:s];
    UILabel *l = nspb_body(s.label);
    [v addSubview:l];
    NSMutableArray<NSLayoutConstraint *> *cs = [@[
        [l.leadingAnchor constraintEqualToAnchor:g.leadingAnchor],
        [l.centerYAnchor constraintEqualToAnchor:v.centerYAnchor],
        [v.heightAnchor constraintGreaterThanOrEqualToConstant:52]] mutableCopy];

    if ([s.kind isEqualToString:@"choice"]) {
        UIButtonConfiguration *cfg = [UIButtonConfiguration plainButtonConfiguration];
        NSString *cur = [self.m value:s];
        NSString *label = cur;
        for (NSArray<NSString *> *o in nspb_offered_options(s, cur))
            if ([o[0] isEqualToString:cur]) { label = o[1]; break; }
        cfg.title = label;
        cfg.baseForegroundColor = UIColor.secondaryLabelColor;
        cfg.image = [UIImage systemImageNamed:@"chevron.up.chevron.down"
                            withConfiguration:[UIImageSymbolConfiguration
                                                 configurationWithPointSize:12
                                                 weight:UIImageSymbolWeightSemibold]];
        cfg.imagePlacement = NSDirectionalRectEdgeTrailing;
        cfg.imagePadding = 5;
        cfg.contentInsets = NSDirectionalEdgeInsetsMake(6, 6, 6, 0);
        cfg.titleTextAttributesTransformer = ^NSDictionary *(NSDictionary *a) {
            NSMutableDictionary *m = [a mutableCopy];
            m[NSFontAttributeName] = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
            return m;
        };
        UIButton *b = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
        b.showsMenuAsPrimaryAction = YES;
        b.changesSelectionAsPrimaryAction = NO;
        b.enabled = !locked;
        if (!locked) b.menu = [self menuFor:s button:b];
        b.translatesAutoresizingMaskIntoConstraints = NO;
        [v addSubview:b];
        [cs addObjectsFromArray:@[
            [b.trailingAnchor constraintEqualToAnchor:g.trailingAnchor],
            [b.centerYAnchor constraintEqualToAnchor:v.centerYAnchor],
            [b.leadingAnchor constraintGreaterThanOrEqualToAnchor:l.trailingAnchor constant:12]]];
    } else if ([s.kind isEqualToString:@"range"]) {
        UISlider *sl = [UISlider new];
        sl.translatesAutoresizingMaskIntoConstraints = NO;
        sl.minimumValue = s.hasMin ? s.min : 0;
        sl.maximumValue = s.hasMax ? s.max : 1;
        sl.value = [self.m value:s].doubleValue;
        sl.enabled = !locked;
        sl.accessibilityLabel = s.label;
        sl.tag = ip.section * 1000 + ip.row;
        [sl addTarget:self action:@selector(slid:) forControlEvents:UIControlEventValueChanged];
        UILabel *pct = nspb_value([self percentage:s]);
        pct.tag = sl.tag;
        [v addSubview:sl]; [v addSubview:pct];
        [cs addObjectsFromArray:@[
            [sl.leadingAnchor constraintEqualToAnchor:l.trailingAnchor constant:12],
            [sl.centerYAnchor constraintEqualToAnchor:v.centerYAnchor],
            [pct.leadingAnchor constraintEqualToAnchor:sl.trailingAnchor constant:12],
            [pct.widthAnchor constraintEqualToConstant:56],
            [pct.trailingAnchor constraintEqualToAnchor:g.trailingAnchor],
            [pct.centerYAnchor constraintEqualToAnchor:v.centerYAnchor],
            [sl.widthAnchor constraintGreaterThanOrEqualToConstant:120]]];
    } else {
        UISwitch *sw = [UISwitch new];
        sw.on = [[self.m value:s] isEqualToString:[s onValue]];
        sw.enabled = !locked;
        sw.tag = ip.section * 1000 + ip.row;
        sw.translatesAutoresizingMaskIntoConstraints = NO;
        [sw addTarget:self action:@selector(toggled:) forControlEvents:UIControlEventValueChanged];
        [v addSubview:sw];
        [cs addObjectsFromArray:@[
            [sw.trailingAnchor constraintEqualToAnchor:g.trailingAnchor],
            [sw.centerYAnchor constraintEqualToAnchor:v.centerYAnchor]]];
    }
    [NSLayoutConstraint activateConstraints:cs];
    if (locked) l.textColor = UIColor.tertiaryLabelColor;
    return c;
}

- (NspbSetting *)settingAt:(NSInteger)tag {
    NSInteger sec = tag / 1000, row = tag % 1000;
    if (sec < 0 || sec >= (NSInteger)self.m.sections.count) return nil;
    NSArray<NspbSetting *> *rows = [self rowsInSection:sec];
    if (row < 0 || row >= (NSInteger)rows.count) return nil;
    return rows[(NSUInteger)row];
}

- (NSString *)percentage:(NspbSetting *)s {
    return [NSString stringWithFormat:@"%ld %%", (long)lround([self.m value:s].doubleValue * 100)];
}

- (UIMenu *)menuFor:(NspbSetting *)s button:(UIButton *)b {
    NSMutableArray<UIAction *> *items = [NSMutableArray array];
    NSString *cur = [self.m value:s];
    __weak NspbSettingsVC *w = self;
    __weak UIButton *wb = b;
    for (NSArray<NSString *> *o in nspb_offered_options(s, cur)) {
        UIAction *a = [UIAction actionWithTitle:o[1] image:nil identifier:nil
                                        handler:^(UIAction *__unused act) {
            NspbSettingsVC *me = w;
            if (!me) return;
            me.m.values[s.env] = o[0];
            UIButtonConfiguration *cfg = wb.configuration;
            cfg.title = o[1];
            wb.configuration = cfg;
            wb.menu = [me menuFor:s button:wb];
            [me.tableView reloadData];
        }];
        a.state = [o[0] isEqualToString:cur] ? UIMenuElementStateOn : UIMenuElementStateOff;
        [items addObject:a];
    }
    return [UIMenu menuWithTitle:@"" image:nil identifier:nil
                         options:UIMenuOptionsSingleSelection
                        children:items];
}

- (void)slid:(UISlider *)sl {
    NspbSetting *s = [self settingAt:sl.tag];
    if (!s) return;
    double step = s.hasStep ? s.step : 0.05, lo = s.hasMin ? s.min : 0;
    double v = step > 0 ? lo + round((sl.value - lo) / step) * step : sl.value;   // SwiftUI snaps the same way
    self.m.values[s.env] = [NSString stringWithFormat:@"%.2f", v];
    UILabel *pct = [sl.superview viewWithTag:sl.tag];
    pct.text = [self percentage:s];
    sl.accessibilityValue = pct.text;
    sl.value = (float)v;
}

- (void)toggled:(UISwitch *)sw {
    NspbSetting *s = [self settingAt:sw.tag];
    if (!s) return;
    self.m.values[s.env] = sw.on ? [s onValue] : [s offValue];
    [self.tableView reloadData];
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    if (ip.section != (NSInteger)self.m.sections.count) return;
    if (![self.m changed]) return;
    [self.m reset];
    [tv reloadData];
    if (self.onReset) self.onReset();
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.backgroundColor = UIColor.clearColor;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
    __weak NspbSettingsVC *w = self;
    self.timer = [NSTimer scheduledTimerWithTimeInterval:2 repeats:YES block:^(NSTimer *__unused timer) {
        NspbSettingsVC *me = w;
        if (!me) return;
        me.memory.text = [NSByteCountFormatter
                          stringFromByteCount:(long long)os_proc_available_memory()
                          countStyle:NSByteCountFormatterCountStyleMemory];
    }];
}

- (void)dealloc { [self.timer invalidate]; }
@end

// The screen: the game card on the left third, the settings list on the right two thirds -
// the geometry of Launcher.swift's HStack.
@interface NspbLauncherVC : UIViewController
@property (strong) NspbModel *m;
@property (copy) void (^play)(void);
@end

@implementation NspbLauncherVC

static id nspb_info(NSString *k) { return [NSBundle.mainBundle objectForInfoDictionaryKey:k]; }

static UIImage *nspb_app_icon(void) {
    UIImage *i = [UIImage imageNamed:@"AppIcon"];
    if (i) return i;
    NSDictionary *icons = nspb_info(@"CFBundleIcons");
    NSArray *files = [icons isKindOfClass:NSDictionary.class]
        ? icons[@"CFBundlePrimaryIcon"][@"CFBundleIconFiles"] : nil;
    for (NSString *f in [files reverseObjectEnumerator]) {
        UIImage *im = [f isKindOfClass:NSString.class] ? [UIImage imageNamed:f] : nil;
        if (im) return im;
    }
    return [UIImage imageNamed:@"AppIcon60x60"];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    self.view.backgroundColor = UIColor.blackColor;

    // ---- left: icon, name, version, Play
    UIStackView *card = [UIStackView new];
    card.axis = UILayoutConstraintAxisVertical;
    card.alignment = UIStackViewAlignmentCenter;
    card.spacing = 16;
    UIImage *icon = nspb_app_icon();
    if (icon) {
        UIImageView *iv = [[UIImageView alloc] initWithImage:icon];
        iv.layer.cornerRadius = 22;
        iv.layer.cornerCurve = kCACornerCurveContinuous;
        iv.clipsToBounds = YES;
        iv.isAccessibilityElement = NO;
        [iv.widthAnchor constraintEqualToConstant:96].active = YES;
        [iv.heightAnchor constraintEqualToConstant:96].active = YES;
        [card addArrangedSubview:iv];
    }
    UILabel *name = [UILabel new];
    id disp = nspb_info(@"CFBundleDisplayName");
    name.text = [disp isKindOfClass:NSString.class] ? disp : @"Game";
    name.numberOfLines = 0;
    name.textAlignment = NSTextAlignmentCenter;
    UIFontDescriptor *fd = [[UIFont preferredFontForTextStyle:UIFontTextStyleTitle1].fontDescriptor
                            fontDescriptorWithSymbolicTraits:UIFontDescriptorTraitBold];
    name.font = [UIFont fontWithDescriptor:fd size:0];
    [card addArrangedSubview:name];
    UILabel *ver = [UILabel new];
    id verstr = nspb_info(@"CFBundleShortVersionString");
    ver.text = [NSString stringWithFormat:@"Version %@",
                [verstr isKindOfClass:NSString.class] ? verstr : @""];
    ver.font = [UIFont preferredFontForTextStyle:UIFontTextStyleCallout];
    ver.textColor = UIColor.secondaryLabelColor;
    [card addArrangedSubview:ver];

    // iOS 26's .glassProminent, selected the way Launcher.swift does it (the API is newer than
    // the deployment target some builds use), else the filled style.
    UIButtonConfiguration *cfg = nil;
    SEL glass = NSSelectorFromString(@"prominentGlassButtonConfiguration");
    if ([UIButtonConfiguration respondsToSelector:glass]) {
        cfg = ((UIButtonConfiguration *(*)(id, SEL))
               [UIButtonConfiguration methodForSelector:glass])(UIButtonConfiguration.class, glass);
    }
    if (!cfg) cfg = [UIButtonConfiguration filledButtonConfiguration];
    cfg.buttonSize = UIButtonConfigurationSizeLarge;
    cfg.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    UIFontDescriptor *pd = [[UIFont preferredFontForTextStyle:UIFontTextStyleTitle3].fontDescriptor
                            fontDescriptorWithSymbolicTraits:UIFontDescriptorTraitBold];
    cfg.attributedTitle = [[NSAttributedString alloc]
                           initWithString:@"Play"
                               attributes:@{NSFontAttributeName:
                                                [UIFont fontWithDescriptor:pd size:0]}];
    __weak NspbLauncherVC *w = self;
    UIButton *play = [UIButton buttonWithConfiguration:cfg
                                          primaryAction:[UIAction actionWithHandler:^(UIAction *__unused a) {
        NspbLauncherVC *me = w;
        if (me.play) me.play();
    }]];
    [play.widthAnchor constraintEqualToConstant:220].active = YES;
    [card addArrangedSubview:play];
    [card setCustomSpacing:20 afterView:ver];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:card];

    // ---- right: the settings
    NspbSettingsVC *list = [[NspbSettingsVC alloc] initWithStyle:UITableViewStyleInsetGrouped];
    list.m = self.m;
    list.onReset = ^{
        fprintf(stderr, "launcher: reset tapped\n");
    };
    [self addChildViewController:list];
    list.view.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:list.view];
    [list didMoveToParentViewController:self];

    UIView *v = self.view;
    // two side-by-side halves, as Launcher.swift's HStack: the list takes the right two thirds
    // and the card centres inside the left third
    UILayoutGuide *left = [UILayoutGuide new];
    [v addLayoutGuide:left];
    [NSLayoutConstraint activateConstraints:@[
        [list.view.topAnchor constraintEqualToAnchor:v.topAnchor],
        [list.view.bottomAnchor constraintEqualToAnchor:v.bottomAnchor],
        [list.view.trailingAnchor constraintEqualToAnchor:v.safeAreaLayoutGuide.trailingAnchor],
        [list.view.widthAnchor constraintEqualToAnchor:v.safeAreaLayoutGuide.widthAnchor
                                             multiplier:2.0 / 3.0],
        [left.leadingAnchor constraintEqualToAnchor:v.safeAreaLayoutGuide.leadingAnchor],
        [left.trailingAnchor constraintEqualToAnchor:list.view.leadingAnchor],
        [card.centerXAnchor constraintEqualToAnchor:left.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:v.centerYAnchor],
        [card.widthAnchor constraintLessThanOrEqualToAnchor:left.widthAnchor constant:-32]]];
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
@end

#pragma mark - in-game menu (GameMenu.swift port)

extern bool dm_pad_tap(void);
extern bool dm_pad_tap_offered(void);
extern void dm_pad_tap_set(bool on);
extern bool dm_pad_custom_offered(void);
extern bool dm_pad_swap_face(void);
extern void dm_pad_swap_face_set(bool on);
extern bool dm_pad_control_shown(int control);
extern void dm_pad_control_set(int control, bool on);
extern int dm_pad_scale(void);
extern void dm_pad_scale_set(int pct);
extern int dm_pad_opacity(void);
extern void dm_pad_opacity_set(int pct);
extern bool dm_pad_custom_changed(void);
extern void dm_pad_custom_reset(void);
extern bool dm_setting_live(const char *env, const char *value);
extern void front_screenshot_take(void);
extern void front_ios_quit(void);
extern void *dm_quit_menu(void);
extern int dm_cheats_found(void);
extern int dm_cheats_ncheats(void);
extern const char *dm_cheat_name_at(int i);
extern int dm_cheat_kind_at(int i);
extern int dm_cheat_on_at(int i);
extern const char *dm_cheat_why_at(int i);
extern void dm_cheat_toggle(int i);
extern int dm_cheats_master(void);
extern void dm_cheats_master_set(int on);
extern int dm_cheat_baked_kind_at(int i);

#import "CheatScanner.h"
#if __has_include("DmGameMenu.h")
#import "DmGameMenu.h"
#else
typedef struct {
    const char *already_active_title;
    const char *already_active_message;
    const char *invalid_file_title;
    const char *invalid_file_message;
    const char *unreadable_title;
    const char *unreadable_message;
    const char *ok_title;
} DmAmiiboAlertText;

extern bool dm_menu_has_nfp(void);
extern bool dm_menu_amiibo_name(char *out, int cap);
extern bool dm_menu_amiibo_dir(char *out, int cap);
extern void dm_menu_amiibo_remove(void);
extern void dm_menu_amiibo_pick(const DmAmiiboAlertText *text);
extern void dm_menu_amiibo_scan_path(const char *path, const DmAmiiboAlertText *text);
extern bool dm_tv_connected(void);
extern int dm_menu_cheat_flags(int i);
extern const char *dm_menu_cheat_section(int i);
#endif

static NSString *nspb_menu_json_text(const char *env_name, NSString *key, NSString *fallback) {
    const char *raw = getenv(env_name);
    if (!raw || !*raw) return fallback;
    NSData *data = [NSData dataWithBytes:raw length:strlen(raw)];
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![obj isKindOfClass:NSDictionary.class]) return fallback;
    id val = obj[key];
    return ([val isKindOfClass:NSString.class] && [val length]) ? val : fallback;
}

static NSString *nspb_cheats_menu_text(NSString *key, NSString *fallback) {
    return nspb_menu_json_text("DM_CHEATS_MENU_TEXT", key, fallback);
}

static NSString *nspb_amiibo_menu_text(NSString *key, NSString *fallback) {
    return nspb_menu_json_text("DM_AMIIBO_MENU_TEXT", key, fallback);
}

static void nspb_with_amiibo_alert_text(void (^block)(const DmAmiiboAlertText *payload)) {
    NSString *activeTitle = nspb_amiibo_menu_text(@"alreadyActiveTitle", @"Amiibo already on the reader");
    NSString *activeMsg = nspb_amiibo_menu_text(@"alreadyActiveMessage", @"Remove the current amiibo or wait for the game to finish reading it before scanning another.");
    NSString *invalidTitle = nspb_amiibo_menu_text(@"invalidFileTitle", @"Not an amiibo dump");
    NSString *invalidMsg = nspb_amiibo_menu_text(@"invalidFileMessage", @"The file is not a raw amiibo image (a .bin of 520 to 572 bytes).");
    NSString *unreadTitle = nspb_amiibo_menu_text(@"unreadableTitle", @"Could not open file");
    NSString *unreadMsg = nspb_amiibo_menu_text(@"unreadableMessage", @"The selected file could not be read from Files.");
    NSString *okTitle = nspb_amiibo_menu_text(@"ok", @"OK");
    DmAmiiboAlertText payload = {
        .already_active_title = activeTitle.UTF8String,
        .already_active_message = activeMsg.UTF8String,
        .invalid_file_title = invalidTitle.UTF8String,
        .invalid_file_message = invalidMsg.UTF8String,
        .unreadable_title = unreadTitle.UTF8String,
        .unreadable_message = unreadMsg.UTF8String,
        .ok_title = okTitle.UTF8String,
    };
    block(&payload);
}

static void nspb_amiibo_pick(void) {
    nspb_with_amiibo_alert_text(^(const DmAmiiboAlertText *payload) {
        dm_menu_amiibo_pick(payload);
    });
}

static void nspb_amiibo_scan_path(NSString *path) {
    if (path.length == 0) return;
    nspb_with_amiibo_alert_text(^(const DmAmiiboAlertText *payload) {
        dm_menu_amiibo_scan_path(path.fileSystemRepresentation, payload);
    });
}

static NSArray<NSURL *> *nspb_discover_local_amiibo_files(void) {
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    char dirBuf[1024] = {0};
    if (dm_menu_amiibo_dir(dirBuf, (int)sizeof dirBuf) && dirBuf[0]) {
        [dirs addObject:@(dirBuf)];
    }
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (docs.length > 0) {
        NSString *fallback = [docs stringByAppendingPathComponent:@"amiibo"];
        if (![dirs containsObject:fallback]) [dirs addObject:fallback];
    }
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSMutableArray<NSURL *> *found = [NSMutableArray array];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *dir in dirs) {
        NSURL *dirURL = [NSURL fileURLWithPath:dir isDirectory:YES];
        NSArray<NSURL *> *entries = [fm contentsOfDirectoryAtURL:dirURL
                                      includingPropertiesForKeys:@[NSURLIsRegularFileKey]
                                                         options:NSDirectoryEnumerationSkipsHiddenFiles
                                                           error:nil];
        for (NSURL *url in entries) {
            if (![url.pathExtension.lowercaseString isEqualToString:@"bin"]) continue;
            NSNumber *isReg = nil;
            [url getResourceValue:&isReg forKey:NSURLIsRegularFileKey error:nil];
            if (isReg && !isReg.boolValue) continue;
            NSString *key = url.lastPathComponent.lowercaseString;
            if (![seen containsObject:key]) {
                [seen addObject:key];
                [found addObject:url];
            }
        }
    }
    [found sortUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        return [a.lastPathComponent localizedCaseInsensitiveCompare:b.lastPathComponent];
    }];
    return found;
}

static NSString *nspb_amiibo_bucket_label(NSString *name) {
    NSString *trimmed = [name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].uppercaseString;
    if (trimmed.length == 0) return @"#";
    unichar c = [trimmed characterAtIndex:0];
    if (c >= 'A' && c <= 'F') return @"A-F";
    if (c >= 'G' && c <= 'M') return @"G-M";
    if (c >= 'N' && c <= 'S') return @"N-S";
    if (c >= 'T' && c <= 'Z') return @"T-Z";
    return @"#";
}

static NSArray<UIMenuElement *> *nspb_build_amiibo_elements(void) {
    NSString *scanTitle = nspb_amiibo_menu_text(@"scanAction", @"Scan Amiibo…");
    UIAction *scan = [UIAction actionWithTitle:scanTitle image:nil identifier:nil handler:^(__kindof UIAction *__unused act) {
        nspb_amiibo_pick();
    }];
    char name[128] = {0};
    bool have = dm_menu_amiibo_name(name, (int)sizeof name);
    UIAction *removeAct = nil;
    if (have && name[0]) {
        NSString *tpl = nspb_amiibo_menu_text(@"removeAction", @"Remove %@");
        NSString *tag = @(name);
        NSString *title = [tpl containsString:@"%@"]
            ? [tpl stringByReplacingOccurrencesOfString:@"%@" withString:tag]
            : [NSString stringWithFormat:@"%@ %@", tpl, tag];
        removeAct = [UIAction actionWithTitle:title image:nil identifier:nil handler:^(__kindof UIAction *__unused act) {
            dm_menu_amiibo_remove();
        }];
    } else {
        NSString *noneTitle = nspb_amiibo_menu_text(@"noneOnReader", @"No amiibo on the reader");
        removeAct = [UIAction actionWithTitle:noneTitle image:nil identifier:nil handler:^(__kindof UIAction *__unused act) {}];
        removeAct.attributes = UIMenuElementAttributesDisabled;
    }
    NSMutableArray<UIMenuElement *> *result = [NSMutableArray arrayWithObjects:scan, removeAct, nil];
    NSArray<NSURL *> *localFiles = nspb_discover_local_amiibo_files();
    if (localFiles.count == 0) return result;

    NSMutableDictionary<NSString *, NSURL *> *byLower = [NSMutableDictionary dictionaryWithCapacity:localFiles.count];
    for (NSURL *u in localFiles) byLower[u.lastPathComponent.lowercaseString] = u;
    NSArray<NSString *> *recentNames = [NSUserDefaults.standardUserDefaults stringArrayForKey:@"dm.amiibo.recent"] ?: @[];
    NSMutableArray<NSURL *> *recentURLs = [NSMutableArray array];
    NSMutableSet<NSString *> *recentSeen = [NSMutableSet set];
    for (NSString *rn in recentNames) {
        NSString *key = rn.lowercaseString;
        NSURL *u = byLower[key];
        if (u && ![recentSeen containsObject:key]) {
            [recentSeen addObject:key];
            [recentURLs addObject:u];
            if (recentURLs.count >= 5) break;
        }
    }

    UIAction *(^makeAction)(NSURL *) = ^UIAction *(NSURL *u) {
        NSString *label = u.URLByDeletingPathExtension.lastPathComponent;
        NSString *pathCopy = u.path;
        return [UIAction actionWithTitle:label image:nil identifier:nil handler:^(__kindof UIAction *__unused act) {
            nspb_amiibo_scan_path(pathCopy);
        }];
    };

    if (localFiles.count <= 20) {
        NSMutableArray<UIMenuElement *> *acts = [NSMutableArray arrayWithCapacity:localFiles.count];
        for (NSURL *u in recentURLs) [acts addObject:makeAction(u)];
        for (NSURL *u in localFiles) {
            if (![recentSeen containsObject:u.lastPathComponent.lowercaseString]) {
                [acts addObject:makeAction(u)];
            }
        }
        [result addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:acts]];
    } else {
        if (recentURLs.count > 0) {
            NSMutableArray<UIMenuElement *> *recActs = [NSMutableArray arrayWithCapacity:recentURLs.count];
            for (NSURL *u in recentURLs) [recActs addObject:makeAction(u)];
            [result addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:recActs]];
        }
        NSArray<NSString *> *buckets = @[@"A-F", @"G-M", @"N-S", @"T-Z", @"#"];
        NSMutableDictionary<NSString *, NSMutableArray<NSURL *> *> *grouped = [NSMutableDictionary dictionary];
        for (NSURL *u in localFiles) {
            NSString *b = nspb_amiibo_bucket_label(u.URLByDeletingPathExtension.lastPathComponent);
            NSMutableArray<NSURL *> *arr = grouped[b];
            if (!arr) { arr = [NSMutableArray array]; grouped[b] = arr; }
            [arr addObject:u];
        }
        NSMutableArray<UIMenuElement *> *groupMenus = [NSMutableArray array];
        for (NSString *b in buckets) {
            NSArray<NSURL *> *arr = grouped[b];
            if (arr.count == 0) continue;
            NSMutableArray<UIMenuElement *> *acts = [NSMutableArray arrayWithCapacity:arr.count];
            for (NSURL *u in arr) [acts addObject:makeAction(u)];
            NSString *title = [NSString stringWithFormat:@"%@ (%lu)", b, (unsigned long)arr.count];
            [groupMenus addObject:[UIMenu menuWithTitle:title image:nil identifier:nil options:0 children:acts]];
        }
        if (groupMenus.count > 0) {
            [result addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:groupMenus]];
        }
    }
    return result;
}

static UIMenu *nspb_amiibo_submenu(void) {
    if (!dm_menu_has_nfp()) return nil;
    NSString *title = nspb_amiibo_menu_text(@"menuTitle", @"Amiibo");
    UIDeferredMenuElement *def = [UIDeferredMenuElement elementWithUncachedProvider:^(void (^done)(NSArray<UIMenuElement *> *)) {
        done(nspb_build_amiibo_elements());
    }];
    return [UIMenu menuWithTitle:title image:nil identifier:nil options:0 children:@[def]];
}

static NSString *nspb_compact_cheat_reason(const char *rawWhy, int bakedKind, int kind,
                                           NSString *needsBakeSub, NSString *unavailSub) {
    NSString *s = (rawWhy && *rawWhy)
        ? [@(rawWhy) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
        : @"";
    if (s.length >= 2 && [s hasPrefix:@"("] && [s hasSuffix:@")"]) {
        s = [[s substringWithRange:NSMakeRange(1, s.length - 2)]
             stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    }
    if (s.length > 48) {
        s = [[s substringToIndex:47] stringByAppendingString:@"…"];
    }
    if (bakedKind == 3) return s.length ? s : needsBakeSub;
    if (kind == 2) return s.length ? s : unavailSub;
    return s.length ? s : nil;
}

static NSArray<UIMenuElement *> *nspb_build_cheats_elements(void) {
    NSString *scannerTitle = nspb_cheats_menu_text(@"memoryScannerMenu", @"Memory Scanner…");
    UIAction *scanAct = [UIAction actionWithTitle:scannerTitle
                                            image:[UIImage systemImageNamed:@"magnifyingglass"]
                                       identifier:nil
                                          handler:^(__kindof UIAction *__unused act) {
        nspb_cheat_scanner_open();
    }];
    NSMutableArray<UIMenuElement *> *topChildren = [NSMutableArray arrayWithObject:scanAct];

    BOOL loaded = dm_cheats_found() != 0;
    int count = loaded ? dm_cheats_ncheats() : 0;
    BOOL masterOn = NO;
    if (loaded && count > 0) {
        NSString *masterTitle = nspb_cheats_menu_text(@"masterSwitch", @"Enable All Cheats");
        masterOn = dm_cheats_master() != 0;
        UIAction *masterAct = [UIAction actionWithTitle:masterTitle image:nil identifier:nil handler:^(__kindof UIAction *__unused act) {
            dm_cheats_master_set(dm_cheats_master() ? 0 : 1);
        }];
        masterAct.state = masterOn ? UIMenuElementStateOn : UIMenuElementStateOff;
        [topChildren addObject:masterAct];
    }

    NSMutableArray<UIMenuElement *> *children = [NSMutableArray array];
    [children addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:topChildren]];
    if (!loaded || count <= 0) return children;

    NSString *masterSub = nspb_cheats_menu_text(@"masterSubtitle", @"Always on");
    NSString *needsBakeSub = nspb_cheats_menu_text(@"needsBuilderBake", @"Needs builder bake");
    NSString *unavailSub = nspb_cheats_menu_text(@"unavailable", @"Unavailable");

    NSString *currentSection = nil;
    NSMutableArray<UIMenuElement *> *currentItems = [NSMutableArray array];
    void (^flushGroup)(void) = ^{
        if (!currentItems.count) return;
        [children addObject:[UIMenu menuWithTitle:(currentSection ?: @"")
                                            image:nil
                                       identifier:nil
                                          options:UIMenuOptionsDisplayInline
                                         children:[currentItems copy]]];
        [currentItems removeAllObjects];
    };

    for (int i = 0; i < count; i++) {
        int kind = dm_cheat_kind_at(i);
        int flags = dm_menu_cheat_flags(i);
        int baked = dm_cheat_baked_kind_at(i);
        const char *cname = dm_cheat_name_at(i);
        NSString *name = (cname && *cname) ? @(cname) : @"";
        BOOL isLabel = (kind == 3);
        BOOL isSectionMarker = (flags & (2 | 4)) != 0;
        if (isLabel && (isSectionMarker || !name.length)) continue;
        if (!name.length) continue;

        const char *csec = dm_menu_cheat_section(i);
        NSString *sec = (csec && *csec) ? @(csec) : @"";
        if (currentSection == nil || ![currentSection isEqualToString:sec]) {
            flushGroup();
            currentSection = sec;
        }

        BOOL isMaster = (kind == 1);
        BOOL isDisabled = isLabel || isMaster || (kind == 2) || (baked == 3);
        UIMenuElementState state = UIMenuElementStateOff;
        if (isMaster) {
            state = UIMenuElementStateOn;
        } else if (!isLabel && kind != 2 && baked != 3) {
            state = dm_cheat_on_at(i) ? UIMenuElementStateOn : UIMenuElementStateOff;
        }

        int idx = i;
        UIAction *a = [UIAction actionWithTitle:name image:nil identifier:nil handler:^(__kindof UIAction *__unused act) {
            if (!isDisabled) dm_cheat_toggle(idx);
        }];
        a.state = state;
        if (isDisabled) a.attributes = UIMenuElementAttributesDisabled;

        NSString *sub = nil;
        if (isMaster) sub = masterSub;
        else if (!isLabel) sub = nspb_compact_cheat_reason(dm_cheat_why_at(i), baked, kind, needsBakeSub, unavailSub);
        if (sub.length && [a respondsToSelector:@selector(setSubtitle:)]) a.subtitle = sub;

        [currentItems addObject:a];
    }
    flushGroup();
    return children;
}

static UIMenu *nspb_cheats_submenu(void) {
    NSString *title = nspb_cheats_menu_text(@"cheatsTitle", @"Cheats");
    UIDeferredMenuElement *def = [UIDeferredMenuElement elementWithUncachedProvider:^(void (^done)(NSArray<UIMenuElement *> *)) {
        done(nspb_build_cheats_elements());
    }];
    return [UIMenu menuWithTitle:title image:nil identifier:nil options:0 children:@[def]];
}

static NspbModel *g_game_menu_model;

static NSString *nspb_env_menu_text(const char *envName, NSInteger index, NSString *fallback) {
    const char *raw = getenv(envName);
    if (!raw || !*raw) return fallback;
    NSString *decoded = [@(raw) stringByReplacingOccurrencesOfString:@"\\n" withString:@"\n"];
    NSArray<NSString *> *lines = [decoded componentsSeparatedByString:@"\n"];
    if (index < 0 || (NSUInteger)index >= lines.count) return fallback;
    NSString *line = [lines[(NSUInteger)index] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return line.length ? line : fallback;
}

static NSString *nspb_game_menu_text(NSInteger index, NSString *fallback) {
    return nspb_env_menu_text("DM_GAME_MENU_TEXT", index, fallback);
}

static NSString *nspb_touch_menu_text(NSInteger index, NSString *fallback) {
    return nspb_env_menu_text("DM_TOUCH_MENU_TEXT", index, fallback);
}

static UIMenuElement *nspb_game_menu_row(NspbModel *m, NspbSetting *s) {
    NSString *now = [m value:s];
    BOOL fixed = [m locked:s];
    UIMenuElementAttributes attrs = fixed ? UIMenuElementAttributesDisabled : 0;
    void (^pick)(NSString *) = ^(NSString *v) {
        if (fixed || ![s accepts:v]) return;
        m.values[s.env] = v;
        if (!m.ignoreSaved) {
            NSString *key = [@"launcher." stringByAppendingString:s.env];
            if ([s isDefault:v]) [m.defaults removeObjectForKey:key];
            else [m.defaults setObject:v forKey:key];
        }
        setenv(s.env.UTF8String, v.UTF8String, 1);
        fprintf(stderr, "launcher: %s=%s (in-game menu)\n", s.env.UTF8String, v.UTF8String);
        dm_setting_live(s.env.UTF8String, v.UTF8String);
    };
    if ([s.kind isEqualToString:@"toggle"]) {
        NSString *next = [now isEqualToString:s.onValue] ? s.offValue : s.onValue;
        UIAction *a = [UIAction actionWithTitle:s.label image:nil identifier:nil handler:^(__kindof UIAction *__unused act) {
            pick(next);
        }];
        a.attributes = attrs;
        a.state = [now isEqualToString:s.onValue] ? UIMenuElementStateOn : UIMenuElementStateOff;
        if (fixed) a.subtitle = nspb_game_menu_text(3, @"Set in env.txt");
        return a;
    }
    NSArray<NSArray<NSString *> *> *options = nspb_offered_options(s, now);
    NSString *current = now;
    NSMutableArray<UIAction *> *actions = [NSMutableArray arrayWithCapacity:options.count];
    for (NSArray<NSString *> *o in options) {
        if ([o[0] isEqualToString:now]) current = o[1];
        NSString *val = o[0];
        UIAction *a = [UIAction actionWithTitle:o[1] image:nil identifier:nil handler:^(__kindof UIAction *__unused act) {
            pick(val);
        }];
        a.attributes = attrs;
        a.state = [val isEqualToString:now] ? UIMenuElementStateOn : UIMenuElementStateOff;
        [actions addObject:a];
    }
    UIMenu *sub = [UIMenu menuWithTitle:s.label image:nil identifier:nil options:UIMenuOptionsSingleSelection children:actions];
    if (fixed && [sub respondsToSelector:@selector(setSubtitle:)]) {
        NSString *tpl = nspb_game_menu_text(7, @"%@, set in env.txt");
        sub.subtitle = [tpl containsString:@"%@"]
            ? [tpl stringByReplacingOccurrencesOfString:@"%@" withString:current]
            : [NSString stringWithFormat:@"%@, %@", current, tpl];
    }
    return sub;
}

static BOOL nspb_parse_double(NSString *v, double *out) {
    if (!v.length) return NO;
    if ([v rangeOfString:@"x" options:NSCaseInsensitiveSearch].location != NSNotFound) return NO;
    const char *s = v.UTF8String;
    if (!s || !*s) return NO;
    char *end = NULL;
    double n = strtod(s, &end);
    if (end == s || !isfinite(n)) return NO;
    while (*end == ' ' || *end == '\t' || *end == '\n' || *end == '\r') end++;
    if (*end != '\0') return NO;
    if (out) *out = n;
    return YES;
}

static NSString *nspb_range_label(double v) {
    if (!isfinite(v)) return [NSString stringWithFormat:@"%g", v];
    return [NSString stringWithFormat:@"%ld %%", (long)lround(v * 100.0)];
}

static UIMenuElement *nspb_game_menu_range(NspbModel *m, NspbSetting *s) {
    if (!s.hasMin || !s.hasMax) return nil;
    double lo = s.min, hi = s.max, step = s.hasStep ? s.step : 0.05;
    if (!isfinite(lo) || !isfinite(hi) || !isfinite(step) || hi <= lo || step <= 0) return nil;
    NSString *now = [m value:s];
    if ([m locked:s]) {
        double parsed = 0;
        NSString *lbl = nspb_parse_double(now, &parsed) ? nspb_range_label(parsed) : now;
        UIAction *a = [UIAction actionWithTitle:s.label image:nil identifier:nil handler:^(__kindof UIAction *__unused act) {}];
        a.attributes = UIMenuElementAttributesDisabled;
        if ([a respondsToSelector:@selector(setSubtitle:)]) {
            NSString *tpl = nspb_game_menu_text(7, @"%@, set in env.txt");
            a.subtitle = [tpl containsString:@"%@"]
                ? [tpl stringByReplacingOccurrencesOfString:@"%@" withString:lbl]
                : [NSString stringWithFormat:@"%@, %@", lbl, tpl];
        }
        return a;
    }
    double span = (hi - lo) / step;
    if (!isfinite(span)) return nil;
    long steps = lround(span);
    if (fabs(span - (double)steps) > 1e-6 || steps < 1 || steps > 100) return nil;
    double curNum = NAN;
    nspb_parse_double(now, &curNum);
    NSMutableArray<UIAction *> *actions = [NSMutableArray arrayWithCapacity:(NSUInteger)(steps + 1)];
    for (long i = 0; i <= steps; i++) {
        double raw = fmin(hi, lo + (double)i * step);
        double n = fabs(raw) < 1e-9 ? 0.0 : raw;
        NSString *val = [NSString stringWithFormat:@"%.2f", n];
        BOOL selected = isfinite(curNum) && fabs(curNum - n) < 1e-6;
        UIAction *a = [UIAction actionWithTitle:nspb_range_label(n) image:nil identifier:nil handler:^(__kindof UIAction *__unused act) {
            m.values[s.env] = val;
            if (!m.ignoreSaved) {
                NSString *key = [@"launcher." stringByAppendingString:s.env];
                if ([s isDefault:val]) [m.defaults removeObjectForKey:key];
                else [m.defaults setObject:val forKey:key];
            }
            setenv(s.env.UTF8String, val.UTF8String, 1);
            fprintf(stderr, "launcher: %s=%s (in-game menu)\n", s.env.UTF8String, val.UTF8String);
            dm_setting_live(s.env.UTF8String, val.UTF8String);
        }];
        a.state = selected ? UIMenuElementStateOn : UIMenuElementStateOff;
        [actions addObject:a];
    }
    return [UIMenu menuWithTitle:s.label image:nil identifier:nil options:UIMenuOptionsSingleSelection children:actions];
}

static NSSet<NSString *> *nspb_shell_menu_allowlist(void) {
    static NSSet<NSString *> *s_allow;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s_allow = [NSSet setWithArray:@[
            @"DM_OPMODE",
            @"DM_PICTURE_FIT",
            @"DM_VIEWPORT_CUSTOM",
            @"DM_VIEWPORT_SCALE",
            @"DM_VIEWPORT_X",
            @"DM_VIEWPORT_Y",
            @"DM_ROTATION",
            @"DM_SHOW_FPS",
            @"DM_AUDIO_MIX",
            @"DM_AUDIO_MUTE",
            @"DM_METAL_HUD",
        ]];
    });
    return s_allow;
}

static NSDictionary *nspb_current_shell_menu(void) {
    const char *raw = getenv("DM_SHELL_MENU");
    if (!raw || !*raw) return nil;
    NSData *data = [NSData dataWithBytes:raw length:strlen(raw)];
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![obj isKindOfClass:NSDictionary.class]) return nil;
    id items = obj[@"items"];
    if (![items isKindOfClass:NSArray.class]) return nil;
    return (NSDictionary *)obj;
}

static BOOL nspb_shell_range_spec(NSDictionary *item, double *loOut, double *hiOut, double *stepOut) {
    if (![item[@"kind"] isKindOfClass:NSString.class] || ![item[@"kind"] isEqualToString:@"range"]) return NO;
    id loObj = item[@"min"], hiObj = item[@"max"], stObj = item[@"step"];
    if (![loObj isKindOfClass:NSNumber.class] || ![hiObj isKindOfClass:NSNumber.class] || ![stObj isKindOfClass:NSNumber.class]) {
        return NO;
    }
    double lo = [loObj doubleValue], hi = [hiObj doubleValue], st = [stObj doubleValue];
    if (!isfinite(lo) || !isfinite(hi) || !isfinite(st) || hi <= lo || st <= 0) return NO;
    if (loOut) *loOut = lo;
    if (hiOut) *hiOut = hi;
    if (stepOut) *stepOut = st;
    return YES;
}

static BOOL nspb_shell_item_accepts(NSDictionary *item, NSString *value) {
    if (!value) return NO;
    NSString *kind = [item[@"kind"] isKindOfClass:NSString.class] ? item[@"kind"] : @"";
    if ([kind isEqualToString:@"toggle"]) {
        NSString *on = [item[@"onValue"] isKindOfClass:NSString.class] ? item[@"onValue"] : @"1";
        NSString *off = [item[@"offValue"] isKindOfClass:NSString.class] ? item[@"offValue"] : @"0";
        return [value isEqualToString:on] || [value isEqualToString:off];
    }
    if ([kind isEqualToString:@"choice"]) {
        id opts = item[@"options"];
        if (![opts isKindOfClass:NSArray.class]) return NO;
        for (id o in (NSArray *)opts) {
            if ([o isKindOfClass:NSArray.class] && [(NSArray *)o count] >= 2 &&
                [[(NSArray *)o objectAtIndex:0] isKindOfClass:NSString.class] &&
                [[(NSArray *)o objectAtIndex:0] isEqualToString:value]) {
                return YES;
            }
        }
    }
    if ([kind isEqualToString:@"range"]) {
        double lo = 0, hi = 0, st = 0, n = 0;
        if (!nspb_shell_range_spec(item, &lo, &hi, &st)) return NO;
        return nspb_parse_double(value, &n) && n >= lo && n <= hi;
    }
    return NO;
}

static void nspb_shell_menu_pick(NSString *suiteName, NSArray *shellItems, NSString *env, NSString *kind, NSString *effDefault, NSString *v) {
    setenv(env.UTF8String, v.UTF8String, 1);
    dm_setting_live(env.UTF8String, v.UTF8String);
    const char *savedChoiceEnv = getenv("DM_SAVED_CHOICES");
    BOOL ignoreSaved = (savedChoiceEnv && strcmp(savedChoiceEnv, "0") == 0);
    if (!ignoreSaved && suiteName.length) {
        NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:suiteName];
        NSString *key = [@"launcher." stringByAppendingString:env];
        BOOL isDef = [v isEqualToString:effDefault];
        if (!isDef && [kind isEqualToString:@"range"]) {
            double a = 0, b = 0;
            if (nspb_parse_double(v, &a) && nspb_parse_double(effDefault, &b)) {
                isDef = fabs(a - b) < 1e-6;
            }
        }
        if (isDef) [defaults removeObjectForKey:key];
        else [defaults setObject:v forKey:key];
        if ([env isEqualToString:@"DM_PICTURE_FIT"] && [v isEqualToString:@"stretch"]) {
            for (id obj in shellItems) {
                if (![obj isKindOfClass:NSDictionary.class] || ![obj[@"env"] isEqualToString:@"DM_VIEWPORT_CUSTOM"]) continue;
                NSString *off = [obj[@"offValue"] isKindOfClass:NSString.class] ? obj[@"offValue"] : @"0";
                NSString *cDef = [obj[@"effectiveDefault"] isKindOfClass:NSString.class] ? obj[@"effectiveDefault"] : @"0";
                if ([off isEqualToString:cDef]) [defaults removeObjectForKey:@"launcher.DM_VIEWPORT_CUSTOM"];
                else [defaults setObject:off forKey:@"launcher.DM_VIEWPORT_CUSTOM"];
                break;
            }
        } else if ([env isEqualToString:@"DM_VIEWPORT_CUSTOM"] && atoi(v.UTF8String) != 0) {
            for (id obj in shellItems) {
                if (![obj isKindOfClass:NSDictionary.class] || ![obj[@"env"] isEqualToString:@"DM_PICTURE_FIT"]) continue;
                NSString *pDef = [obj[@"effectiveDefault"] isKindOfClass:NSString.class] ? obj[@"effectiveDefault"] : @"fit";
                if ([@"fit" isEqualToString:pDef]) [defaults removeObjectForKey:@"launcher.DM_PICTURE_FIT"];
                else [defaults setObject:@"fit" forKey:@"launcher.DM_PICTURE_FIT"];
                break;
            }
        }
    }
    fprintf(stderr, "launcher: %s=%s (in-game menu)\n", env.UTF8String, v.UTF8String);
}

static UIMenuElement *nspb_shell_menu_range(NSString *suiteName, NSArray *shellItems, NSDictionary *item, NSSet<NSString *> *fixedKeys) {
    NSString *env = item[@"env"];
    NSString *label = item[@"label"];
    NSString *effDefault = [item[@"effectiveDefault"] isKindOfClass:NSString.class] ? item[@"effectiveDefault"] : @"";
    if (![env isKindOfClass:NSString.class] || ![label isKindOfClass:NSString.class]) return nil;
    double lo = 0, hi = 0, step = 0;
    if (!nspb_shell_range_spec(item, &lo, &hi, &step)) return nil;
    const char *rawEnv = getenv(env.UTF8String);
    NSString *envVal = rawEnv ? @(rawEnv) : nil;
    NSString *now = (envVal && nspb_shell_item_accepts(item, envVal)) ? envVal : effDefault;
    if ([fixedKeys containsObject:env]) {
        double parsed = 0;
        NSString *lbl = nspb_parse_double(now, &parsed) ? nspb_range_label(parsed) : now;
        UIAction *a = [UIAction actionWithTitle:label image:nil identifier:nil handler:^(__kindof UIAction *__unused act) {}];
        a.attributes = UIMenuElementAttributesDisabled;
        if ([a respondsToSelector:@selector(setSubtitle:)]) {
            NSString *tpl = nspb_game_menu_text(7, @"%@, set in env.txt");
            a.subtitle = [tpl containsString:@"%@"]
                ? [tpl stringByReplacingOccurrencesOfString:@"%@" withString:lbl]
                : [NSString stringWithFormat:@"%@, %@", lbl, tpl];
        }
        return a;
    }
    double span = (hi - lo) / step;
    if (!isfinite(span)) return nil;
    long steps = lround(span);
    if (fabs(span - (double)steps) > 1e-6 || steps < 1 || steps > 100) return nil;
    double curNum = NAN;
    nspb_parse_double(now, &curNum);
    NSMutableArray<UIAction *> *actions = [NSMutableArray arrayWithCapacity:(NSUInteger)(steps + 1)];
    for (long i = 0; i <= steps; i++) {
        double raw = fmin(hi, lo + (double)i * step);
        double n = fabs(raw) < 1e-9 ? 0.0 : raw;
        NSString *val = [NSString stringWithFormat:@"%.2f", n];
        BOOL selected = isfinite(curNum) && fabs(curNum - n) < 1e-6;
        UIAction *a = [UIAction actionWithTitle:nspb_range_label(n) image:nil identifier:nil handler:^(__kindof UIAction *__unused act) {
            nspb_shell_menu_pick(suiteName, shellItems, env, @"range", effDefault, val);
        }];
        a.state = selected ? UIMenuElementStateOn : UIMenuElementStateOff;
        [actions addObject:a];
    }
    return [UIMenu menuWithTitle:label image:nil identifier:nil options:UIMenuOptionsSingleSelection children:actions];
}

static UIMenuElement *nspb_shell_menu_row(NSString *suiteName, NSArray *shellItems, NSDictionary *item, NSSet<NSString *> *fixedKeys) {
    NSString *env = item[@"env"];
    NSString *kind = item[@"kind"];
    NSString *label = item[@"label"];
    NSString *effDefault = [item[@"effectiveDefault"] isKindOfClass:NSString.class] ? item[@"effectiveDefault"] : @"";
    if (![env isKindOfClass:NSString.class] || ![kind isKindOfClass:NSString.class] || ![label isKindOfClass:NSString.class]) {
        return nil;
    }

    const char *rawEnv = getenv(env.UTF8String);
    NSString *envVal = rawEnv ? @(rawEnv) : nil;
    NSString *initialNow = (envVal && nspb_shell_item_accepts(item, envVal)) ? envVal : effDefault;
    BOOL tvLocked = [env isEqualToString:@"DM_OPMODE"] && dm_tv_connected();
    NSString *now = tvLocked ? @"1" : initialNow;
    BOOL isFixed = [fixedKeys containsObject:env];
    UIMenuElementAttributes attrs = (isFixed || tvLocked) ? UIMenuElementAttributesDisabled : 0;

    void (^pick)(NSString *) = ^(NSString *v) {
        nspb_shell_menu_pick(suiteName, shellItems, env, kind, effDefault, v);
    };

    if ([kind isEqualToString:@"toggle"]) {
        NSString *on = [item[@"onValue"] isKindOfClass:NSString.class] ? item[@"onValue"] : @"1";
        NSString *off = [item[@"offValue"] isKindOfClass:NSString.class] ? item[@"offValue"] : @"0";
        NSString *next = [now isEqualToString:on] ? off : on;
        UIAction *a = [UIAction actionWithTitle:label image:nil identifier:nil handler:^(__kindof UIAction *__unused act) {
            pick(next);
        }];
        a.attributes = attrs;
        a.state = [now isEqualToString:on] ? UIMenuElementStateOn : UIMenuElementStateOff;
        if (isFixed && [a respondsToSelector:@selector(setSubtitle:)]) {
            a.subtitle = nspb_game_menu_text(3, @"Set in env.txt");
        }
        return a;
    }

    id rawOpts = item[@"options"];
    if (![rawOpts isKindOfClass:NSArray.class]) return nil;
    NSString *current = now;
    NSMutableArray<UIAction *> *actions = [NSMutableArray array];
    for (id o in (NSArray *)rawOpts) {
        if (![o isKindOfClass:NSArray.class] || [(NSArray *)o count] < 2) continue;
        id vObj = [(NSArray *)o objectAtIndex:0];
        id tObj = [(NSArray *)o objectAtIndex:1];
        if (![vObj isKindOfClass:NSString.class] || ![tObj isKindOfClass:NSString.class]) continue;
        NSString *val = (NSString *)vObj;
        NSString *title = (NSString *)tObj;
        if ([val isEqualToString:now]) current = title;
        UIAction *a = [UIAction actionWithTitle:title image:nil identifier:nil handler:^(__kindof UIAction *__unused act) {
            pick(val);
        }];
        a.attributes = attrs;
        a.state = [val isEqualToString:now] ? UIMenuElementStateOn : UIMenuElementStateOff;
        [actions addObject:a];
    }
    UIMenu *sub = [UIMenu menuWithTitle:label image:nil identifier:nil options:UIMenuOptionsSingleSelection children:actions];
    if (isFixed && [sub respondsToSelector:@selector(setSubtitle:)]) {
        NSString *tpl = nspb_game_menu_text(7, @"%@, set in env.txt");
        sub.subtitle = [tpl containsString:@"%@"]
            ? [tpl stringByReplacingOccurrencesOfString:@"%@" withString:current]
            : [NSString stringWithFormat:@"%@, %@", current, tpl];
    }
    return sub;
}

static UIMenu *nspb_touch_controls_menu(void) {
    int curScale = dm_pad_scale();
    int scalePcts[3] = {80, 100, 120};
    NSMutableArray<UIAction *> *scales = [NSMutableArray arrayWithCapacity:3];
    for (int i = 0; i < 3; i++) {
        int pct = scalePcts[i];
        UIAction *a = [UIAction actionWithTitle:[NSString stringWithFormat:@"%d%%", pct]
                                          image:nil
                                     identifier:nil
                                        handler:^(__kindof UIAction *__unused act) {
            dm_pad_scale_set(pct);
        }];
        a.state = (curScale == pct) ? UIMenuElementStateOn : UIMenuElementStateOff;
        [scales addObject:a];
    }
    UIMenu *size = [UIMenu menuWithTitle:nspb_touch_menu_text(0, @"Size")
                                   image:nil
                              identifier:nil
                                 options:UIMenuOptionsSingleSelection
                                children:scales];

    int curOpacity = dm_pad_opacity();
    int opacityPcts[4] = {25, 50, 75, 100};
    NSMutableArray<UIAction *> *opacities = [NSMutableArray arrayWithCapacity:4];
    for (int i = 0; i < 4; i++) {
        int pct = opacityPcts[i];
        UIAction *a = [UIAction actionWithTitle:[NSString stringWithFormat:@"%d%%", pct]
                                          image:nil
                                     identifier:nil
                                        handler:^(__kindof UIAction *__unused act) {
            dm_pad_opacity_set(pct);
        }];
        a.state = (curOpacity == pct) ? UIMenuElementStateOn : UIMenuElementStateOff;
        [opacities addObject:a];
    }
    UIMenu *opacity = [UIMenu menuWithTitle:nspb_touch_menu_text(1, @"Opacity")
                                      image:nil
                                 identifier:nil
                                    options:UIMenuOptionsSingleSelection
                                   children:opacities];

    BOOL swapOn = dm_pad_swap_face();
    UIAction *swap = [UIAction actionWithTitle:nspb_touch_menu_text(2, @"Swap A/B and X/Y")
                                         image:nil
                                    identifier:nil
                                       handler:^(__kindof UIAction *__unused act) {
        dm_pad_swap_face_set(!swapOn);
    }];
    swap.state = swapOn ? UIMenuElementStateOn : UIMenuElementStateOff;

    NSArray<NSString *> *toggleTitles = @[
        nspb_touch_menu_text(3, @"Left stick"),
        nspb_touch_menu_text(4, @"D-pad"),
        nspb_touch_menu_text(5, @"Right stick"),
        nspb_touch_menu_text(6, @"L3 / R3"),
    ];
    NSMutableArray<UIMenuElement *> *toggleGroup = [NSMutableArray arrayWithCapacity:5];
    [toggleGroup addObject:swap];
    for (int cid = 0; cid < 4; cid++) {
        BOOL on = dm_pad_control_shown(cid);
        UIAction *a = [UIAction actionWithTitle:toggleTitles[(NSUInteger)cid]
                                          image:nil
                                     identifier:nil
                                        handler:^(__kindof UIAction *__unused act) {
            dm_pad_control_set(cid, !on);
        }];
        a.state = on ? UIMenuElementStateOn : UIMenuElementStateOff;
        [toggleGroup addObject:a];
    }

    NSMutableArray<UIMenuElement *> *groups = [NSMutableArray arrayWithObjects:
        [UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[size, opacity]],
        [UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:toggleGroup],
        nil];
    if (dm_pad_custom_changed()) {
        UIAction *reset = [UIAction actionWithTitle:nspb_touch_menu_text(7, @"Reset")
                                              image:nil
                                         identifier:nil
                                            handler:^(__kindof UIAction *__unused act) {
            dm_pad_custom_reset();
        }];
        reset.attributes = UIMenuElementAttributesDestructive;
        [groups addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[reset]]];
    }
    return [UIMenu menuWithTitle:nspb_game_menu_text(5, @"Touch controls")
                           image:nil
                      identifier:nil
                         options:0
                        children:groups];
}

static NSArray<UIMenuElement *> *nspb_game_menu_items(void) {
    NSMutableArray<UIMenuElement *> *controls = [NSMutableArray array];
    if (dm_pad_tap_offered()) {
        BOOL tapOn = dm_pad_tap();
        UIAction *tap = [UIAction actionWithTitle:nspb_game_menu_text(2, @"Tap")
                                            image:nil
                                       identifier:nil
                                          handler:^(__kindof UIAction *__unused act) {
            dm_pad_tap_set(!tapOn);
        }];
        tap.state = tapOn ? UIMenuElementStateOn : UIMenuElementStateOff;
        [controls addObject:tap];
    }
    if (dm_pad_custom_offered()) {
        [controls addObject:nspb_touch_controls_menu()];
    }
    NSMutableArray<UIMenuElement *> *items = [NSMutableArray array];
    BOOL placed = NO;
    NspbModel *m = g_game_menu_model;
    NSDictionary *shell = m ? nil : nspb_current_shell_menu();
    if (m) {
        for (NSString *section in m.sections) {
            NSMutableArray<UIMenuElement *> *rows = [NSMutableArray array];
            if ([section isEqualToString:@"Controls"]) {
                [rows addObjectsFromArray:controls];
                placed = YES;
            }
            for (NspbSetting *s in m.settings) {
                if (![s.sectionTitle isEqualToString:section] || ![m visible:s]) continue;
                if (!dm_setting_live(s.env.UTF8String, NULL)) continue;
                if ([s.kind isEqualToString:@"choice"] || [s.kind isEqualToString:@"toggle"]) {
                    [rows addObject:nspb_game_menu_row(m, s)];
                } else {
                    UIMenuElement *rangeRow = nspb_game_menu_range(m, s);
                    if (rangeRow) [rows addObject:rangeRow];
                }
            }
            if (rows.count) {
                [items addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:rows]];
            }
        }
    } else if (shell) {
        const char *fixedRaw = getenv("DM_ENV_FILE_KEYS");
        const char *launchRaw = getenv("DM_ENV_LAUNCH_KEYS");
        NSMutableSet<NSString *> *fixedSet = [NSMutableSet set];
        if (fixedRaw && *fixedRaw) {
            for (NSString *tok in [@(fixedRaw) componentsSeparatedByString:@" "]) {
                if (tok.length) [fixedSet addObject:tok];
            }
        }
        if (launchRaw && *launchRaw) {
            for (NSString *tok in [@(launchRaw) componentsSeparatedByString:@" "]) {
                if (tok.length) [fixedSet addObject:tok];
            }
        }
        NSString *suiteName = [shell[@"suiteName"] isKindOfClass:NSString.class] ? shell[@"suiteName"] : @"";
        NSSet<NSString *> *allow = nspb_shell_menu_allowlist();
        NSArray *shellItems = (NSArray *)shell[@"items"];
        NSMutableDictionary<NSString *, NSString *> *resolvedValues = [NSMutableDictionary dictionary];
        for (id itemObj in shellItems) {
            if (![itemObj isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *it = (NSDictionary *)itemObj;
            NSString *env = [it[@"env"] isKindOfClass:NSString.class] ? it[@"env"] : nil;
            NSString *effDef = [it[@"effectiveDefault"] isKindOfClass:NSString.class] ? it[@"effectiveDefault"] : @"";
            if (!env) continue;
            const char *rawEnv = getenv(env.UTF8String);
            NSString *envVal = rawEnv ? @(rawEnv) : nil;
            NSString *initialNow = (envVal && nspb_shell_item_accepts(it, envVal)) ? envVal : effDef;
            resolvedValues[env] = ([env isEqualToString:@"DM_OPMODE"] && dm_tv_connected()) ? @"1" : initialNow;
        }
        NSMutableArray<UIMenuElement *> *rows = [NSMutableArray array];
        for (id itemObj in shellItems) {
            if (![itemObj isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *it = (NSDictionary *)itemObj;
            NSString *env = [it[@"env"] isKindOfClass:NSString.class] ? it[@"env"] : nil;
            NSString *kind = [it[@"kind"] isKindOfClass:NSString.class] ? it[@"kind"] : nil;
            if (!env || !kind || ![allow containsObject:env]) continue;
            NSString *needs = [it[@"needs"] isKindOfClass:NSString.class] ? it[@"needs"] : nil;
            if (needs.length) {
                NSRange eq = [needs rangeOfString:@"="];
                if (eq.location != NSNotFound) {
                    NSString *key = [needs substringToIndex:eq.location];
                    NSString *want = [needs substringFromIndex:eq.location + 1];
                    NSString *cur = resolvedValues[key];
                    if (cur && ![cur isEqualToString:want]) continue;
                }
            }
            if (!dm_setting_live(env.UTF8String, NULL)) continue;
            UIMenuElement *row = nil;
            if ([kind isEqualToString:@"choice"] || [kind isEqualToString:@"toggle"]) {
                row = nspb_shell_menu_row(suiteName, shellItems, it, fixedSet);
            } else {
                row = nspb_shell_menu_range(suiteName, shellItems, it, fixedSet);
            }
            if (row) [rows addObject:row];
        }
        if (controls.count) {
            [items addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:controls]];
        }
        placed = YES;
        if (rows.count) {
            [items addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:rows]];
        }
    }
    if (!placed && controls.count) {
        [items insertObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:controls] atIndex:0];
    }
    UIMenu *amiiboMenu = nspb_amiibo_submenu();
    if (amiiboMenu) {
        UIMenu *amiiboSection = [UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[amiiboMenu]];
        NSUInteger insertAt = items.count > 0 ? 1 : 0;
        [items insertObject:amiiboSection atIndex:insertAt];
    }
    UIMenu *cheatsMenu = nspb_cheats_submenu();
    if (cheatsMenu) {
        [items addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[cheatsMenu]]];
    }
    UIAction *shot = [UIAction actionWithTitle:nspb_game_menu_text(4, @"Take Screenshot")
                                         image:[UIImage systemImageNamed:@"camera"]
                                    identifier:nil
                                       handler:^(__kindof UIAction *__unused act) {
        front_screenshot_take();
    }];
    [items insertObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[shot]] atIndex:0];
    void *quit = dm_quit_menu();
    if (quit) {
        UIMenu *qm = CFBridgingRelease(quit);
        if (qm) [items addObject:qm];
    } else {
        UIAction *quitAct = [UIAction actionWithTitle:nspb_game_menu_text(6, @"Quit Game")
                                                image:[UIImage systemImageNamed:@"rectangle.portrait.and.arrow.right"]
                                           identifier:nil
                                              handler:^(__kindof UIAction *__unused act) {
            front_ios_quit();
        }];
        quitAct.attributes = UIMenuElementAttributesDestructive;
        [items addObject:[UIMenu menuWithTitle:@"" image:nil identifier:nil options:UIMenuOptionsDisplayInline children:@[quitAct]]];
    }
    return items;
}

__attribute__((used, visibility("default")))
void *dm_game_menu(void) {
    NSString *title = (g_game_menu_model || nspb_current_shell_menu())
        ? nspb_game_menu_text(0, @"More settings on the start screen")
        : @"";
    UIDeferredMenuElement *def = [UIDeferredMenuElement elementWithUncachedProvider:^(void (^done)(NSArray<UIMenuElement *> *)) {
        done(nspb_game_menu_items());
    }];
    UIMenu *menu = [UIMenu menuWithTitle:title children:@[def]];
    return (void *)CFBridgingRetain(menu);
}

#pragma mark - Swift bridges and stubs

// PrewarmUpload.swift is not compiled on Windows, so its direct call from front_ios.m needs an
// empty stub. CheatScanner.m implements the full Objective-C port of GameMenuCheats.swift's
// memory value scanner panel and teardown path.
__attribute__((used))
void dm_prewarm_upload_schedule(void) {}

__attribute__((used))
void dm_cheat_scanner_teardown(void) {
    nspb_cheat_scanner_teardown();
}

#ifndef DM_SHELL_FRAMEWORK
#pragma mark - entry point

// A capture IPA (the run-time shader capture done on the device instead of a Mac) sets
// DM_GLSLC_CAPTURE / DM_VK_CAPTURE / DM_GL_CAPTURE in its dm/env.txt to a folder relative to
// Documents, which is the working directory at that point. The Vulkan and GL captures write
// into the folder without creating it, so it is made here, before the game starts.
static void nspb_make_capture_folders(void) {
    static const char *const keys[] = {"DM_GLSLC_CAPTURE", "DM_VK_CAPTURE", "DM_GL_CAPTURE"};
    for (int i = 0; i < 3; i++) {
        const char *k = keys[i], *d = getenv(k);
        if (d && *d) {
            [NSFileManager.defaultManager createDirectoryAtPath:@(d)
                                    withIntermediateDirectories:YES
                                                     attributes:nil
                                                          error:nil];
            fprintf(stderr, "capture: %s → Documents/%s\n", k, d);
        }
    }
}

bool dm_show_launcher(void *view_controller, void (*done)(void)) {
    nspb_make_capture_folders();
    const char *off = getenv("DM_LAUNCHER");
    if (off && !strcmp(off, "0")) {
        fprintf(stderr, "launcher: off (DM_LAUNCHER=0)\n");
        return false;
    }
    NSString *path = [[NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"dm"]
                      stringByAppendingPathComponent:@"launcher.json"];
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return false;
    NSArray<NspbSetting *> *settings = nspb_load_settings(data);
    if (!settings.count) {
        fprintf(stderr, "[RED] launcher: dm/launcher.json cannot be read; starting the game\n");
        return false;
    }
    UIViewController *parent = (__bridge UIViewController *)view_controller;
    NspbModel *model = [[NspbModel alloc] initWith:settings];
    g_game_menu_model = model;
    NspbLauncherVC *vc = [NspbLauncherVC new];
    vc.m = model;
    vc.modalPresentationStyle = UIModalPresentationFullScreen;
    __weak NspbLauncherVC *wvc = vc;
    __block BOOL started = NO;
    vc.play = ^{
        NspbLauncherVC *me = wvc;
        if (started || !me) return;
        started = YES;
        [model apply];
        [me dismissViewControllerAnimated:NO completion:^{ done(); }];
    };
    [parent presentViewController:vc animated:NO completion:nil];
    fprintf(stderr, "launcher: %lu settings shown\n", (unsigned long)settings.count);
    return true;
}
#endif
