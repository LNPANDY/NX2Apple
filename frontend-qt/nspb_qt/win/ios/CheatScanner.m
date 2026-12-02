// Objective-C port of dm/ios/Sources/GameMenuCheats.swift's compact Memory Value
// Scanner overlay for Windows iOS builds (Clang/LLD without Swift).
// Bridges directly to the C/ObjC scanner engine in hle_cheats.c / front_ios.m.
#import "CheatScanner.h"

#import <UIKit/UIKit.h>
#include <ctype.h>
#include <errno.h>
#include <limits.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if __has_include("DmGameMenu.h")
#import "DmGameMenu.h"
#else
typedef struct {
    uint8_t region;
    uint8_t type;
    uint16_t reserved;
    uint64_t offset;
    uint64_t value;
} DmMenuScanHit;

extern bool dm_menu_cheats_can_save(void);
extern const char *dm_menu_cheats_build_id(void);
extern int dm_menu_scan_start(int type, uint64_t target_raw, uint64_t *total_out);
extern int dm_menu_scan_refine(int cmp, uint64_t target_raw, uint64_t *total_out);
extern int dm_menu_scan_count(void);
extern bool dm_menu_scan_get(int index, DmMenuScanHit *out);
extern bool dm_menu_scan_write(uint8_t region, uint64_t offset, int type, uint64_t value_raw);
extern bool dm_menu_scan_append_cheat(const char *name, uint8_t region, uint64_t offset, int type, uint64_t value_raw);
extern void dm_menu_scan_reset(void);
extern void dm_menu_present_view_controller(void *view_controller);
#endif

// MARK: - Pure value codec (mirrors GameMenuCheats.swift ScanValueCodec)

static const char *nspb_scan_type_short_label(int type) {
    switch (type) {
    case NSPB_SCAN_U8: return "u8";
    case NSPB_SCAN_U16: return "u16";
    case NSPB_SCAN_U32: return "u32";
    case NSPB_SCAN_U64: return "u64";
    case NSPB_SCAN_F32: return "f32";
    default: return "u32";
    }
}

bool nspb_scan_encode_value(const char *raw_text, int type, uint64_t *out_bits) {
    if (!raw_text || !out_bits) return false;
    while (*raw_text && isspace((unsigned char)*raw_text)) raw_text++;
    size_t len = strlen(raw_text);
    while (len > 0 && isspace((unsigned char)raw_text[len - 1])) len--;
    if (len == 0 || len >= 128) return false;

    char buf[128];
    memcpy(buf, raw_text, len);
    buf[len] = '\0';

    if (type == NSPB_SCAN_F32) {
        for (size_t i = 0; i < len; i++) {
            if (buf[i] == ',') buf[i] = '.';
        }
        errno = 0;
        char *end = NULL;
        float f = strtof(buf, &end);
        if (end == buf || *end != '\0' || errno == ERANGE || !isfinite(f)) return false;
        uint32_t bits = 0;
        memcpy(&bits, &f, sizeof bits);
        *out_bits = (uint64_t)bits;
        return true;
    }

    if (type < NSPB_SCAN_U8 || type > NSPB_SCAN_U64) return false;

    if (buf[0] == '-' && buf[1] == '0' && (buf[2] == 'x' || buf[2] == 'X')) return false;
    if (buf[0] == '+') return false;

    uint64_t value = 0;
    if (buf[0] == '0' && (buf[1] == 'x' || buf[1] == 'X')) {
        if (buf[2] == '\0') return false;
        for (size_t i = 2; i < len; i++) {
            if (!isxdigit((unsigned char)buf[i])) return false;
        }
        errno = 0;
        char *end = NULL;
        unsigned long long v = strtoull(buf + 2, &end, 16);
        if (end == buf + 2 || *end != '\0' || errno == ERANGE) return false;
        value = (uint64_t)v;
    } else if (buf[0] == '-') {
        if (buf[1] == '\0') return false;
        for (size_t i = 1; i < len; i++) {
            if (!isdigit((unsigned char)buf[i])) return false;
        }
        errno = 0;
        char *end = NULL;
        long long s = strtoll(buf, &end, 10);
        if (end == buf || *end != '\0' || errno == ERANGE) return false;
        switch (type) {
        case NSPB_SCAN_U8:
            if (s < INT8_MIN) return false;
            *out_bits = (uint64_t)(uint8_t)(int8_t)s;
            return true;
        case NSPB_SCAN_U16:
            if (s < INT16_MIN) return false;
            *out_bits = (uint64_t)(uint16_t)(int16_t)s;
            return true;
        case NSPB_SCAN_U32:
            if (s < INT32_MIN) return false;
            *out_bits = (uint64_t)(uint32_t)(int32_t)s;
            return true;
        case NSPB_SCAN_U64:
            *out_bits = (uint64_t)s;
            return true;
        default:
            return false;
        }
    } else {
        for (size_t i = 0; i < len; i++) {
            if (!isdigit((unsigned char)buf[i])) return false;
        }
        errno = 0;
        char *end = NULL;
        unsigned long long v = strtoull(buf, &end, 10);
        if (end == buf || *end != '\0' || errno == ERANGE) return false;
        value = (uint64_t)v;
    }

    switch (type) {
    case NSPB_SCAN_U8:
        if (value > UINT8_MAX) return false;
        *out_bits = value;
        return true;
    case NSPB_SCAN_U16:
        if (value > UINT16_MAX) return false;
        *out_bits = value;
        return true;
    case NSPB_SCAN_U32:
        if (value > UINT32_MAX) return false;
        *out_bits = value;
        return true;
    case NSPB_SCAN_U64:
        *out_bits = value;
        return true;
    default:
        return false;
    }
}

void nspb_scan_decode_value(uint64_t raw_bits, int type, char *out, int cap) {
    if (!out || cap <= 0) return;
    switch (type) {
    case NSPB_SCAN_U8:
        snprintf(out, (size_t)cap, "%u", (unsigned)(uint8_t)raw_bits);
        break;
    case NSPB_SCAN_U16:
        snprintf(out, (size_t)cap, "%u", (unsigned)(uint16_t)raw_bits);
        break;
    case NSPB_SCAN_U32:
        snprintf(out, (size_t)cap, "%u", (unsigned)(uint32_t)raw_bits);
        break;
    case NSPB_SCAN_U64:
        snprintf(out, (size_t)cap, "%llu", (unsigned long long)raw_bits);
        break;
    case NSPB_SCAN_F32: {
        uint32_t bits = (uint32_t)raw_bits;
        float f = 0.0f;
        memcpy(&f, &bits, sizeof f);
        if (!isfinite(f)) {
            snprintf(out, (size_t)cap, "0");
        } else if (roundf(f) == f && fabsf(f) < 1e7f) {
            snprintf(out, (size_t)cap, "%.1f", (double)f);
        } else {
            snprintf(out, (size_t)cap, "%.4g", (double)f);
        }
        break;
    }
    default:
        snprintf(out, (size_t)cap, "%llu", (unsigned long long)raw_bits);
        break;
    }
}

void nspb_scan_format_address(uint8_t region, uint64_t offset, char *out, int cap) {
    if (!out || cap <= 0) return;
    const char *prefix = region == 0 ? "main" : (region == 1 ? "heap" : "mem");
    snprintf(out, (size_t)cap, "%s+0x%llX", prefix, (unsigned long long)offset);
}

// MARK: - Localization helpers (reads DM_CHEATS_MENU_TEXT JSON)

static NSDictionary *nspb_scanner_text_dict(void) {
    const char *raw = getenv("DM_CHEATS_MENU_TEXT");
    if (!raw || !*raw) return nil;
    NSData *data = [NSData dataWithBytes:raw length:strlen(raw)];
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [obj isKindOfClass:NSDictionary.class] ? (NSDictionary *)obj : nil;
}

static NSString *nspb_scanner_str(NSDictionary *dict, NSString *key, NSString *fallback) {
    id val = dict[key];
    if ([val isKindOfClass:NSString.class]) {
        NSString *trimmed = [(NSString *)val stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (trimmed.length) return trimmed;
    }
    return fallback;
}

// Safely substitutes %@, %1$@, %2$@ without passing untrusted strings to printf-style varargs.
static NSString *nspb_scanner_format(NSString *tpl, NSArray<NSString *> *args) {
    if (!tpl.length || !args.count) return tpl ?: @"";
    NSMutableString *out = [tpl mutableCopy];
    for (NSUInteger i = 0; i < args.count; i++) {
        NSString *pos = [NSString stringWithFormat:@"%%%lu$@", (unsigned long)(i + 1)];
        [out replaceOccurrencesOfString:pos withString:args[i] options:0 range:NSMakeRange(0, out.length)];
    }
    for (NSString *arg in args) {
        NSRange r = [out rangeOfString:@"%@"];
        if (r.location == NSNotFound) break;
        [out replaceCharactersInRange:r withString:arg];
    }
    return out;
}

// MARK: - Model & Session

@interface NspbScanHit : NSObject
@property (nonatomic) uint8_t region;
@property (nonatomic) int type;
@property (nonatomic) uint64_t offset;
@property (nonatomic) uint64_t valueRaw;
- (NSString *)addressText;
- (NSString *)valueText;
@end

@implementation NspbScanHit
- (NSString *)addressText {
    char buf[64];
    nspb_scan_format_address(self.region, self.offset, buf, (int)sizeof buf);
    return @(buf);
}
- (NSString *)valueText {
    char buf[64];
    nspb_scan_decode_value(self.valueRaw, self.type, buf, (int)sizeof buf);
    return @(buf);
}
@end

@class NspbCheatScannerVC;

@interface NspbCheatScannerSession : NSObject
@property (nonatomic) uint64_t generation;
@property (nonatomic) BOOL isSearching;
@property (nonatomic) BOOL hasActiveScan;
@property (nonatomic) int selectedType;
@property (nonatomic, copy) NSString *valueInput;
@property (nonatomic) uint64_t totalHits;
@property (nonatomic) NSInteger storedCount;
@property (nonatomic, strong) NSMutableArray<NspbScanHit *> *hits;
@property (nonatomic, copy, nullable) NSString *statusMessage;
@property (nonatomic) BOOL statusIsError;
@property (nonatomic, weak, nullable) NspbCheatScannerVC *activeController;
+ (instancetype)shared;
- (void)openPanel;
- (void)hidePanel;
- (void)setScanType:(int)type;
- (void)startInitialScan:(NSString *)rawText;
- (void)refineScan:(int)cmp rawText:(NSString *)rawText;
- (BOOL)writeHitAtRow:(NSInteger)row rawText:(NSString *)rawText;
- (BOOL)saveHitAtRow:(NSInteger)row name:(NSString *)name rawText:(nullable NSString *)rawText;
- (void)reset;
- (void)teardown;
@end

@interface NspbCheatScannerVC : UIViewController <UITableViewDataSource, UITableViewDelegate, UITextFieldDelegate>
- (instancetype)initWithSession:(NspbCheatScannerSession *)session;
- (void)syncUI;
@end

static const NSInteger kNspbMaxDisplayedHits = 100;

@implementation NspbCheatScannerSession {
    dispatch_queue_t _workQueue;
    id _obsReturn;
    id _obsTerminate;
}

+ (instancetype)shared {
    static NspbCheatScannerSession *s_shared;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ s_shared = [NspbCheatScannerSession new]; });
    return s_shared;
}

- (instancetype)init {
    if ((self = [super init])) {
        _workQueue = dispatch_queue_create("org.nxnative.cheat-scanner",
                                           dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
        _selectedType = NSPB_SCAN_U32;
        _valueInput = @"";
        _hits = [NSMutableArray array];
        __weak NspbCheatScannerSession *weakSelf = self;
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        _obsReturn = [nc addObserverForName:@"DMShellDidReturnToLibrary" object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *n) {
            [weakSelf teardown];
        }];
        _obsTerminate = [nc addObserverForName:UIApplicationWillTerminateNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *n) {
            [weakSelf teardown];
        }];
    }
    return self;
}

- (void)dealloc {
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    if (_obsReturn) [nc removeObserver:_obsReturn];
    if (_obsTerminate) [nc removeObserver:_obsTerminate];
}

- (void)notifyChange {
    [self.activeController syncUI];
}

- (void)openPanel {
    NspbCheatScannerVC *vc = self.activeController;
    if (!vc) {
        vc = [[NspbCheatScannerVC alloc] initWithSession:self];
        self.activeController = vc;
    }
    if (!vc.presentingViewController) {
        dm_menu_present_view_controller((__bridge void *)vc);
    }
    [vc syncUI];
}

- (void)hidePanel {
    NspbCheatScannerVC *vc = self.activeController;
    if (vc && vc.presentingViewController) {
        [vc dismissViewControllerAnimated:YES completion:nil];
    }
}

- (void)setScanType:(int)type {
    if (self.hasActiveScan || self.isSearching) return;
    if (type < NSPB_SCAN_U8 || type > NSPB_SCAN_F32) return;
    self.selectedType = type;
    self.statusMessage = nil;
    self.statusIsError = NO;
    [self notifyChange];
}

static NSMutableArray<NspbScanHit *> *nspb_fetch_hits(int fallbackType) {
    int count = dm_menu_scan_count();
    if (count < 0) count = 0;
    if (count > (int)kNspbMaxDisplayedHits) count = (int)kNspbMaxDisplayedHits;
    NSMutableArray<NspbScanHit *> *items = [NSMutableArray arrayWithCapacity:(NSUInteger)count];
    DmMenuScanHit raw;
    for (int i = 0; i < count; i++) {
        memset(&raw, 0, sizeof raw);
        if (dm_menu_scan_get(i, &raw)) {
            NspbScanHit *h = [NspbScanHit new];
            h.region = raw.region;
            h.type = (raw.type >= NSPB_SCAN_U8 && raw.type <= NSPB_SCAN_F32) ? (int)raw.type : fallbackType;
            h.offset = raw.offset;
            h.valueRaw = raw.value;
            [items addObject:h];
        }
    }
    return items;
}

- (void)startInitialScan:(NSString *)rawText {
    self.valueInput = rawText ?: @"";
    if (self.isSearching) return;
    NSDictionary *dict = nspb_scanner_text_dict();
    uint64_t target = 0;
    if (!nspb_scan_encode_value(self.valueInput.UTF8String, self.selectedType, &target)) {
        self.statusMessage = nspb_scanner_str(dict, @"invalidValueError", @"Enter a valid value for the selected type.");
        self.statusIsError = YES;
        [self notifyChange];
        return;
    }
    self.generation += 1;
    uint64_t opGen = self.generation;
    int scanType = self.selectedType;
    self.isSearching = YES;
    self.statusMessage = nspb_scanner_str(dict, @"scanningStatus", @"Scanning memory…");
    self.statusIsError = NO;
    [self notifyChange];

    NSString *noMatchesText = nspb_scanner_str(dict, @"noMatches", @"No matching addresses found. Try resetting the scan.");
    __weak NspbCheatScannerSession *weakSelf = self;
    dispatch_async(_workQueue, ^{
        uint64_t total = 0;
        int stored = dm_menu_scan_start(scanType, target, &total);
        if (stored < 0) stored = 0;
        NSMutableArray<NspbScanHit *> *fetched = stored > 0 ? nspb_fetch_hits(scanType) : [NSMutableArray array];
        dispatch_async(dispatch_get_main_queue(), ^{
            NspbCheatScannerSession *me = weakSelf;
            if (!me || me.generation != opGen) return;
            me.isSearching = NO;
            me.hasActiveScan = YES;
            me.storedCount = stored;
            me.totalHits = total;
            me.hits = fetched;
            me.statusMessage = (total == 0) ? noMatchesText : nil;
            me.statusIsError = NO;
            [me notifyChange];
        });
    });
}

- (void)refineScan:(int)cmp rawText:(NSString *)rawText {
    self.valueInput = rawText ?: @"";
    if (!self.hasActiveScan || self.isSearching) return;
    NSDictionary *dict = nspb_scanner_text_dict();
    BOOL needsTarget = (cmp == NSPB_SCAN_CMP_EQ || cmp == NSPB_SCAN_CMP_NE || cmp == NSPB_SCAN_CMP_GT || cmp == NSPB_SCAN_CMP_LT);
    uint64_t target = 0;
    if (needsTarget && !nspb_scan_encode_value(self.valueInput.UTF8String, self.selectedType, &target)) {
        self.statusMessage = nspb_scanner_str(dict, @"invalidValueError", @"Enter a valid value for the selected type.");
        self.statusIsError = YES;
        [self notifyChange];
        return;
    }
    self.generation += 1;
    uint64_t opGen = self.generation;
    int scanType = self.selectedType;
    self.isSearching = YES;
    self.statusMessage = nspb_scanner_str(dict, @"scanningStatus", @"Scanning memory…");
    self.statusIsError = NO;
    [self notifyChange];

    NSString *noMatchesText = nspb_scanner_str(dict, @"noMatches", @"No matching addresses found. Try resetting the scan.");
    __weak NspbCheatScannerSession *weakSelf = self;
    dispatch_async(_workQueue, ^{
        uint64_t total = 0;
        int stored = dm_menu_scan_refine(cmp, target, &total);
        if (stored < 0) stored = 0;
        NSMutableArray<NspbScanHit *> *fetched = stored > 0 ? nspb_fetch_hits(scanType) : [NSMutableArray array];
        dispatch_async(dispatch_get_main_queue(), ^{
            NspbCheatScannerSession *me = weakSelf;
            if (!me || me.generation != opGen) return;
            me.isSearching = NO;
            me.storedCount = stored;
            me.totalHits = total;
            me.hits = fetched;
            me.statusMessage = (total == 0) ? noMatchesText : nil;
            me.statusIsError = NO;
            [me notifyChange];
        });
    });
}

- (BOOL)writeHitAtRow:(NSInteger)row rawText:(NSString *)rawText {
    if (row < 0 || (NSUInteger)row >= self.hits.count) return NO;
    NspbScanHit *hit = self.hits[(NSUInteger)row];
    NSDictionary *dict = nspb_scanner_text_dict();
    uint64_t rawValue = 0;
    if (!nspb_scan_encode_value((rawText ?: @"").UTF8String, hit.type, &rawValue)) {
        self.statusMessage = nspb_scanner_str(dict, @"invalidValueError", @"Enter a valid value for the selected type.");
        self.statusIsError = YES;
        [self notifyChange];
        return NO;
    }
    BOOL ok = dm_menu_scan_write(hit.region, hit.offset, hit.type, rawValue) ? YES : NO;
    if (ok) {
        hit.valueRaw = rawValue;
        NSString *tpl = nspb_scanner_str(dict, @"writeSuccess", @"Updated %@ to %@");
        self.statusMessage = nspb_scanner_format(tpl, @[hit.addressText, hit.valueText]);
        self.statusIsError = NO;
    } else {
        NSString *tpl = nspb_scanner_str(dict, @"writeFailed", @"Could not write to %@");
        self.statusMessage = nspb_scanner_format(tpl, @[hit.addressText]);
        self.statusIsError = YES;
    }
    [self notifyChange];
    return ok;
}

- (BOOL)saveHitAtRow:(NSInteger)row name:(NSString *)name rawText:(nullable NSString *)rawText {
    if (row < 0 || (NSUInteger)row >= self.hits.count) return NO;
    NSDictionary *dict = nspb_scanner_text_dict();
    if (!dm_menu_cheats_can_save()) {
        self.statusMessage = nspb_scanner_str(dict, @"saveUnavailable", @"Saving cheats is unavailable without a build ID.");
        self.statusIsError = YES;
        [self notifyChange];
        return NO;
    }
    NspbScanHit *hit = self.hits[(NSUInteger)row];
    NSString *cleanName = [(name ?: @"") stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!cleanName.length) {
        self.statusMessage = nspb_scanner_str(dict, @"saveFailed", @"Could not save cheat");
        self.statusIsError = YES;
        [self notifyChange];
        return NO;
    }
    uint64_t valueRaw = hit.valueRaw;
    if (rawText != nil) {
        if (!nspb_scan_encode_value(rawText.UTF8String, hit.type, &valueRaw)) {
            self.statusMessage = nspb_scanner_str(dict, @"invalidValueError", @"Enter a valid value for the selected type.");
            self.statusIsError = YES;
            [self notifyChange];
            return NO;
        }
    }
    BOOL ok = dm_menu_scan_append_cheat(cleanName.UTF8String, hit.region, hit.offset, hit.type, valueRaw) ? YES : NO;
    if (ok) {
        NSString *tpl = nspb_scanner_str(dict, @"saveSuccess", @"Saved \"%@\" and refreshed cheats");
        self.statusMessage = nspb_scanner_format(tpl, @[cleanName]);
        self.statusIsError = NO;
    } else {
        self.statusMessage = nspb_scanner_str(dict, @"saveFailed", @"Could not save cheat");
        self.statusIsError = YES;
    }
    [self notifyChange];
    return ok;
}

- (void)reset {
    self.generation += 1;
    self.isSearching = NO;
    self.hasActiveScan = NO;
    self.totalHits = 0;
    self.storedCount = 0;
    [self.hits removeAllObjects];
    self.statusMessage = nil;
    self.statusIsError = NO;
    dm_menu_scan_reset();
    [self notifyChange];
}

- (void)teardown {
    self.generation += 1;
    self.isSearching = NO;
    self.hasActiveScan = NO;
    self.selectedType = NSPB_SCAN_U32;
    self.valueInput = @"";
    self.totalHits = 0;
    self.storedCount = 0;
    [self.hits removeAllObjects];
    self.statusMessage = nil;
    self.statusIsError = NO;
    dm_menu_scan_reset();
    NspbCheatScannerVC *vc = self.activeController;
    self.activeController = nil;
    if (vc && vc.presentingViewController) {
        [vc dismissViewControllerAnimated:NO completion:nil];
    }
}
@end

// MARK: - Compact UIKit Scanner Overlay (mirrors CheatScannerViewController)

@implementation NspbCheatScannerVC {
    NspbCheatScannerSession *_session;
    UIView *_backdropView;
    UIVisualEffectView *_cardView;
    UILabel *_titleLabel;
    UILabel *_badgeLabel;
    UIButton *_resetButton;
    UIButton *_hideButton;
    UISegmentedControl *_typeSegment;
    UITextField *_valueField;
    UIButton *_primaryScanButton;
    UIActivityIndicatorView *_spinner;
    UIStackView *_refineRow;
    NSMutableArray<UIButton *> *_refineButtons;
    UILabel *_statusLabel;
    UITableView *_tableView;
    UILabel *_emptyLabel;
    UILabel *_footerLabel;
}

- (instancetype)initWithSession:(NspbCheatScannerSession *)session {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _session = session;
        self.modalPresentationStyle = UIModalPresentationOverFullScreen;
        self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    }
    return self;
}

- (void)configureCompactPill:(UIButton *)btn title:(NSString *)title filled:(BOOL)filled {
    UIButtonConfiguration *cfg = filled
        ? [UIButtonConfiguration filledButtonConfiguration]
        : [UIButtonConfiguration tintedButtonConfiguration];
    cfg.title = title;
    cfg.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(6, 12, 6, 12);
    if (filled) {
        cfg.baseBackgroundColor = [UIColor colorWithRed:0.96 green:0.93 blue:0.86 alpha:1.0];
        cfg.baseForegroundColor = [UIColor colorWithWhite:0.08 alpha:1.0];
    } else {
        cfg.baseBackgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
        cfg.baseForegroundColor = UIColor.whiteColor;
    }
    cfg.titleTextAttributesTransformer = ^NSDictionary<NSAttributedStringKey, id> *(NSDictionary<NSAttributedStringKey, id> *incoming) {
        NSMutableDictionary *out = [incoming mutableCopy];
        out[NSFontAttributeName] = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        return out;
    };
    btn.configuration = cfg;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    NSDictionary *dict = nspb_scanner_text_dict();
    UIColor *cream = [UIColor colorWithRed:0.96 green:0.93 blue:0.86 alpha:1.0];

    self.view.backgroundColor = UIColor.clearColor;
    _backdropView = [UIView new];
    _backdropView.backgroundColor = [UIColor colorWithWhite:0 alpha:0.48];
    _backdropView.translatesAutoresizingMaskIntoConstraints = NO;
    [_backdropView addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onHide)]];
    [self.view addSubview:_backdropView];

    _cardView = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark]];
    _cardView.translatesAutoresizingMaskIntoConstraints = NO;
    _cardView.layer.cornerRadius = 18;
    _cardView.layer.masksToBounds = YES;
    _cardView.layer.borderWidth = 1;
    _cardView.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.14].CGColor;
    [self.view addSubview:_cardView];

    UIView *content = _cardView.contentView;

    _titleLabel = [UILabel new];
    _titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightBold];
    _titleLabel.textColor = UIColor.whiteColor;
    [_titleLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    _badgeLabel = [UILabel new];
    _badgeLabel.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightSemibold];
    _badgeLabel.textColor = [UIColor colorWithRed:0.96 green:0.93 blue:0.86 alpha:0.92];
    _badgeLabel.backgroundColor = [UIColor colorWithWhite:1 alpha:0.1];
    _badgeLabel.layer.cornerRadius = 8;
    _badgeLabel.layer.masksToBounds = YES;
    _badgeLabel.textAlignment = NSTextAlignmentCenter;

    _resetButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self configureCompactPill:_resetButton title:nspb_scanner_str(dict, @"resetButton", @"Reset") filled:NO];
    [_resetButton addTarget:self action:@selector(onReset) forControlEvents:UIControlEventTouchUpInside];
    _resetButton.accessibilityIdentifier = @"scanner.reset";

    _hideButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self configureCompactPill:_hideButton title:nspb_scanner_str(dict, @"hideButton", @"Hide") filled:NO];
    [_hideButton addTarget:self action:@selector(onHide) forControlEvents:UIControlEventTouchUpInside];
    _hideButton.accessibilityIdentifier = @"scanner.hide";

    UIView *spacer = [UIView new];
    UIStackView *headerRow = [[UIStackView alloc] initWithArrangedSubviews:@[_titleLabel, _badgeLabel, spacer, _resetButton, _hideButton]];
    headerRow.axis = UILayoutConstraintAxisHorizontal;
    headerRow.alignment = UIStackViewAlignmentCenter;
    headerRow.spacing = 8;

    _typeSegment = [[UISegmentedControl alloc] initWithItems:@[@"u8", @"u16", @"u32", @"u64", @"f32"]];
    _typeSegment.selectedSegmentTintColor = cream;
    [_typeSegment setTitleTextAttributes:@{
        NSForegroundColorAttributeName: [UIColor colorWithWhite:0.86 alpha:1],
        NSFontAttributeName: [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightSemibold],
    } forState:UIControlStateNormal];
    [_typeSegment setTitleTextAttributes:@{
        NSForegroundColorAttributeName: [UIColor colorWithWhite:0.08 alpha:1],
        NSFontAttributeName: [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightBold],
    } forState:UIControlStateSelected];
    [_typeSegment addTarget:self action:@selector(onTypeChanged) forControlEvents:UIControlEventValueChanged];
    _typeSegment.accessibilityIdentifier = @"scanner.type";

    _valueField = [UITextField new];
    _valueField.backgroundColor = [UIColor colorWithWhite:1 alpha:0.1];
    _valueField.textColor = UIColor.whiteColor;
    _valueField.tintColor = cream;
    _valueField.font = [UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightMedium];
    _valueField.layer.cornerRadius = 10;
    _valueField.layer.borderWidth = 1;
    _valueField.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.14].CGColor;
    _valueField.autocorrectionType = UITextAutocorrectionTypeNo;
    _valueField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _valueField.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
    _valueField.returnKeyType = UIReturnKeySearch;
    _valueField.clearButtonMode = UITextFieldViewModeWhileEditing;
    _valueField.leftView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 10, 1)];
    _valueField.leftViewMode = UITextFieldViewModeAlways;
    _valueField.delegate = self;
    _valueField.attributedPlaceholder = [[NSAttributedString alloc]
        initWithString:nspb_scanner_str(dict, @"valuePlaceholder", @"Enter value")
            attributes:@{NSForegroundColorAttributeName: [UIColor colorWithWhite:1 alpha:0.4]}];
    [_valueField addTarget:self action:@selector(onValueChanged) forControlEvents:UIControlEventEditingChanged];
    _valueField.accessibilityIdentifier = @"scanner.input";

    _primaryScanButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self configureCompactPill:_primaryScanButton title:nspb_scanner_str(dict, @"firstScanButton", @"First Scan") filled:YES];
    [_primaryScanButton addTarget:self action:@selector(onPrimaryScan) forControlEvents:UIControlEventTouchUpInside];
    [_primaryScanButton setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    _primaryScanButton.accessibilityIdentifier = @"scanner.primary";

    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _spinner.color = cream;
    _spinner.hidesWhenStopped = YES;

    UIStackView *inputRow = [[UIStackView alloc] initWithArrangedSubviews:@[_valueField, _primaryScanButton, _spinner]];
    inputRow.axis = UILayoutConstraintAxisHorizontal;
    inputRow.alignment = UIStackViewAlignmentCenter;
    inputRow.spacing = 8;

    _refineRow = [UIStackView new];
    _refineRow.axis = UILayoutConstraintAxisHorizontal;
    _refineRow.distribution = UIStackViewDistributionFillEqually;
    _refineRow.spacing = 6;
    _refineButtons = [NSMutableArray arrayWithCapacity:4];

    const int modes[4] = {
        NSPB_SCAN_CMP_INCREASED,
        NSPB_SCAN_CMP_DECREASED,
        NSPB_SCAN_CMP_CHANGED,
        NSPB_SCAN_CMP_UNCHANGED,
    };
    NSArray<NSString *> *keys = @[@"increasedButton", @"decreasedButton", @"changedButton", @"unchangedButton"];
    NSArray<NSString *> *fallbacks = @[@"Increased", @"Decreased", @"Changed", @"Unchanged"];
    for (int i = 0; i < 4; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        [self configureCompactPill:b title:nspb_scanner_str(dict, keys[(NSUInteger)i], fallbacks[(NSUInteger)i]) filled:NO];
        b.tag = modes[i];
        [b addTarget:self action:@selector(onRefineMode:) forControlEvents:UIControlEventTouchUpInside];
        [_refineRow addArrangedSubview:b];
        [_refineButtons addObject:b];
    }

    _statusLabel = [UILabel new];
    _statusLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    _statusLabel.numberOfLines = 2;
    _statusLabel.textColor = [UIColor colorWithWhite:1 alpha:0.78];

    _tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    _tableView.backgroundColor = UIColor.clearColor;
    _tableView.separatorColor = [UIColor colorWithWhite:1 alpha:0.08];
    _tableView.separatorInset = UIEdgeInsetsMake(0, 10, 0, 10);
    _tableView.dataSource = self;
    _tableView.delegate = self;
    _tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    _tableView.rowHeight = 46;
    [_tableView registerClass:UITableViewCell.class forCellReuseIdentifier:@"HitCell"];
    _tableView.translatesAutoresizingMaskIntoConstraints = NO;

    _emptyLabel = [UILabel new];
    _emptyLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
    _emptyLabel.textColor = [UIColor colorWithWhite:1 alpha:0.58];
    _emptyLabel.textAlignment = NSTextAlignmentCenter;
    _emptyLabel.numberOfLines = 0;
    _emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_tableView addSubview:_emptyLabel];

    _footerLabel = [UILabel new];
    _footerLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
    _footerLabel.textColor = [UIColor colorWithWhite:1 alpha:0.55];
    _footerLabel.textAlignment = NSTextAlignmentCenter;
    _footerLabel.numberOfLines = 2;

    UIStackView *topStack = [[UIStackView alloc] initWithArrangedSubviews:@[headerRow, _typeSegment, inputRow, _refineRow, _statusLabel]];
    topStack.axis = UILayoutConstraintAxisVertical;
    topStack.spacing = 8;
    topStack.translatesAutoresizingMaskIntoConstraints = NO;

    [content addSubview:topStack];
    [content addSubview:_tableView];

    NSLayoutConstraint *prefH = [_cardView.heightAnchor constraintEqualToConstant:460];
    prefH.priority = UILayoutPriorityDefaultHigh;
    NSLayoutConstraint *prefW = [_cardView.widthAnchor constraintEqualToConstant:520];
    prefW.priority = UILayoutPriorityDefaultHigh;
    NSLayoutConstraint *centerY = [_cardView.centerYAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.centerYAnchor];
    centerY.priority = UILayoutPriorityDefaultLow;

    [NSLayoutConstraint activateConstraints:@[
        [_backdropView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [_backdropView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [_backdropView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [_backdropView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],

        [_cardView.centerXAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.centerXAnchor],
        [_cardView.topAnchor constraintGreaterThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:10],
        [_cardView.bottomAnchor constraintLessThanOrEqualToAnchor:self.view.keyboardLayoutGuide.topAnchor constant:-10],
        [_cardView.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:14],
        [_cardView.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-14],
        prefW,
        prefH,
        centerY,

        [_valueField.heightAnchor constraintEqualToConstant:36],
        [_primaryScanButton.heightAnchor constraintEqualToConstant:36],
        [_typeSegment.heightAnchor constraintEqualToConstant:30],

        [topStack.topAnchor constraintEqualToAnchor:content.topAnchor constant:14],
        [topStack.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:14],
        [topStack.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-14],

        [_tableView.topAnchor constraintEqualToAnchor:topStack.bottomAnchor constant:8],
        [_tableView.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:8],
        [_tableView.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-8],
        [_tableView.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-10],

        [_emptyLabel.centerXAnchor constraintEqualToAnchor:_tableView.frameLayoutGuide.centerXAnchor],
        [_emptyLabel.centerYAnchor constraintEqualToAnchor:_tableView.frameLayoutGuide.centerYAnchor],
        [_emptyLabel.widthAnchor constraintLessThanOrEqualToAnchor:_tableView.frameLayoutGuide.widthAnchor constant:-24],
    ]];

    [self syncUI];
}

- (void)syncUI {
    if (!self.isViewLoaded) return;
    NSDictionary *dict = nspb_scanner_text_dict();
    _titleLabel.text = nspb_scanner_str(dict, @"scannerTitle", @"Memory Scanner");

    NSString *typeLabel = @(nspb_scan_type_short_label(_session.selectedType));
    if (_session.hasActiveScan) {
        NSString *hitsSummary = nspb_scanner_format(
            nspb_scanner_str(dict, @"hitsSummary", @"%@ hits"),
            @[[NSString stringWithFormat:@"%llu", (unsigned long long)_session.totalHits]]
        );
        _badgeLabel.text = [NSString stringWithFormat:@"  %@ · %@  ", typeLabel, hitsSummary];
    } else {
        _badgeLabel.text = [NSString stringWithFormat:@"  %@  ", typeLabel];
    }
    _badgeLabel.hidden = NO;

    NSInteger segIdx = _session.selectedType - NSPB_SCAN_U8;
    if (segIdx >= 0 && segIdx < 5) _typeSegment.selectedSegmentIndex = segIdx;
    _typeSegment.enabled = !_session.hasActiveScan && !_session.isSearching;

    if (![_valueField.text isEqualToString:_session.valueInput]) {
        _valueField.text = _session.valueInput;
    }
    _valueField.enabled = !_session.isSearching;
    _primaryScanButton.enabled = !_session.isSearching;

    UIButtonConfiguration *pCfg = _primaryScanButton.configuration;
    if (pCfg) {
        pCfg.title = _session.hasActiveScan
            ? nspb_scanner_str(dict, @"equalsButton", @"Equals")
            : nspb_scanner_str(dict, @"firstScanButton", @"First Scan");
        _primaryScanButton.configuration = pCfg;
    }

    _refineRow.hidden = !_session.hasActiveScan;
    for (UIButton *b in _refineButtons) {
        b.enabled = _session.hasActiveScan && !_session.isSearching;
    }
    _resetButton.hidden = !_session.hasActiveScan;
    _resetButton.enabled = !_session.isSearching;

    if (_session.isSearching) [_spinner startAnimating];
    else [_spinner stopAnimating];

    if (_session.statusMessage.length) {
        _statusLabel.text = _session.statusMessage;
        _statusLabel.textColor = _session.statusIsError
            ? [UIColor colorWithRed:1.0 green:0.45 blue:0.42 alpha:1.0]
            : [UIColor colorWithRed:0.62 green:0.92 blue:0.68 alpha:1.0];
        _statusLabel.hidden = NO;
    } else {
        _statusLabel.text = nil;
        _statusLabel.hidden = YES;
    }

    if (_session.hits.count == 0) {
        _emptyLabel.hidden = NO;
        _emptyLabel.text = _session.hasActiveScan
            ? nspb_scanner_str(dict, @"noMatches", @"No matching addresses found. Try resetting the scan.")
            : nspb_scanner_str(dict, @"emptyPrompt", @"Choose a data type and enter a starting value to scan game memory.");
    } else {
        _emptyLabel.hidden = YES;
    }

    if (_session.totalHits > (uint64_t)_session.hits.count && _session.hits.count > 0) {
        NSString *tpl = nspb_scanner_str(dict, @"hitsCappedNotice", @"Showing first %@ of %@ hits. Narrow down to refine.");
        _footerLabel.text = nspb_scanner_format(tpl, @[
            [NSString stringWithFormat:@"%lu", (unsigned long)_session.hits.count],
            [NSString stringWithFormat:@"%llu", (unsigned long long)_session.totalHits],
        ]);
        _footerLabel.frame = CGRectMake(0, 0, _tableView.bounds.size.width, 34);
        _tableView.tableFooterView = _footerLabel;
    } else {
        _tableView.tableFooterView = nil;
    }

    [_tableView reloadData];
}

// MARK: Actions

- (void)onHide {
    [self.view endEditing:YES];
    [_session hidePanel];
}

- (void)onReset {
    [self.view endEditing:YES];
    [_session reset];
}

- (void)onTypeChanged {
    NSInteger idx = _typeSegment.selectedSegmentIndex;
    if (idx >= 0 && idx < 5) [_session setScanType:(int)(NSPB_SCAN_U8 + idx)];
}

- (void)onValueChanged {
    _session.valueInput = _valueField.text ?: @"";
}

- (void)onPrimaryScan {
    [self.view endEditing:YES];
    NSString *input = _valueField.text ?: @"";
    if (_session.hasActiveScan) {
        [_session refineScan:NSPB_SCAN_CMP_EQ rawText:input];
    } else {
        [_session startInitialScan:input];
    }
}

- (void)onRefineMode:(UIButton *)sender {
    [self.view endEditing:YES];
    [_session refineScan:(int)sender.tag rawText:_valueField.text ?: @""];
}

- (BOOL)textFieldShouldReturn:(UITextField *)textField {
    (void)textField;
    [self onPrimaryScan];
    return YES;
}

// MARK: UITableViewDataSource

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView; (void)section;
    return (NSInteger)_session.hits.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"HitCell" forIndexPath:indexPath];
    cell.backgroundColor = UIColor.clearColor;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    NspbScanHit *hit = _session.hits[(NSUInteger)indexPath.row];
    NSDictionary *dict = nspb_scanner_text_dict();

    UIListContentConfiguration *cfg = [UIListContentConfiguration subtitleCellConfiguration];
    cfg.text = hit.addressText;
    cfg.textProperties.font = [UIFont monospacedSystemFontOfSize:13 weight:UIFontWeightSemibold];
    cfg.textProperties.color = UIColor.whiteColor;
    cfg.secondaryText = hit.valueText;
    cfg.secondaryTextProperties.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    cfg.secondaryTextProperties.color = [UIColor colorWithRed:0.96 green:0.93 blue:0.86 alpha:0.85];
    cell.contentConfiguration = cfg;

    UIButton *modBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self configureCompactPill:modBtn title:nspb_scanner_str(dict, @"modifyAction", @"Modify") filled:NO];
    modBtn.tag = indexPath.row;
    [modBtn addTarget:self action:@selector(onModifyHit:) forControlEvents:UIControlEventTouchUpInside];

    UIButton *saveBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [self configureCompactPill:saveBtn title:nspb_scanner_str(dict, @"saveAction", @"Save") filled:YES];
    saveBtn.tag = indexPath.row;
    saveBtn.enabled = dm_menu_cheats_can_save() ? YES : NO;
    [saveBtn addTarget:self action:@selector(onSaveHit:) forControlEvents:UIControlEventTouchUpInside];

    UIStackView *acc = [[UIStackView alloc] initWithArrangedSubviews:@[modBtn, saveBtn]];
    acc.axis = UILayoutConstraintAxisHorizontal;
    acc.spacing = 6;
    CGSize sz = [acc systemLayoutSizeFittingSize:UILayoutFittingCompressedSize];
    acc.frame = CGRectMake(0, 0, sz.width, sz.height);
    cell.accessoryView = acc;
    return cell;
}

- (void)onModifyHit:(UIButton *)sender {
    NSInteger row = sender.tag;
    if (row < 0 || (NSUInteger)row >= _session.hits.count) return;
    NspbScanHit *hit = _session.hits[(NSUInteger)row];
    NSDictionary *dict = nspb_scanner_text_dict();
    NSString *title = nspb_scanner_str(dict, @"modifyTitle", @"Modify Value");
    NSString *msg = nspb_scanner_format(nspb_scanner_str(dict, @"modifyMessage", @"Address: %@"), @[hit.addressText]);
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:title message:msg preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = hit.valueText;
        tf.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [ac addAction:[UIAlertAction actionWithTitle:nspb_scanner_str(dict, @"cancelAction", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    __weak NspbCheatScannerSession *weakSession = _session;
    __weak UIAlertController *weakAlert = ac;
    [ac addAction:[UIAlertAction actionWithTitle:nspb_scanner_str(dict, @"confirmAction", @"Apply") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        NSString *val = weakAlert.textFields.firstObject.text;
        if (val != nil) [weakSession writeHitAtRow:row rawText:val];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)onSaveHit:(UIButton *)sender {
    NSInteger row = sender.tag;
    if (row < 0 || (NSUInteger)row >= _session.hits.count) return;
    NspbScanHit *hit = _session.hits[(NSUInteger)row];
    NSDictionary *dict = nspb_scanner_text_dict();
    const char *rawBid = dm_menu_cheats_build_id();
    NSString *bid = (rawBid && *rawBid) ? @(rawBid) : @"";
    NSString *msg = bid.length
        ? nspb_scanner_format(nspb_scanner_str(dict, @"saveMessage", @"Adds this address to %@.txt and reloads cheats."), @[bid])
        : hit.addressText;
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:nspb_scanner_str(dict, @"saveTitle", @"Save as Cheat")
                                                                message:msg
                                                         preferredStyle:UIAlertControllerStyleAlert];
    NSString *namePlaceholder = nspb_scanner_str(dict, @"cheatNamePlaceholder", @"Cheat name");
    NSString *defaultName = nspb_scanner_format(nspb_scanner_str(dict, @"defaultCheatName", @"Scan %@"), @[hit.addressText]);
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = namePlaceholder;
        tf.text = defaultName;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = hit.valueText;
        tf.keyboardType = UIKeyboardTypeNumbersAndPunctuation;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [ac addAction:[UIAlertAction actionWithTitle:nspb_scanner_str(dict, @"cancelAction", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    __weak NspbCheatScannerSession *weakSession = _session;
    __weak UIAlertController *weakAlert = ac;
    [ac addAction:[UIAlertAction actionWithTitle:nspb_scanner_str(dict, @"saveConfirmAction", @"Save") style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *a) {
        NSArray<UITextField *> *fields = weakAlert.textFields;
        NSString *name = fields.count > 0 ? (fields[0].text ?: @"") : @"";
        NSString *val = fields.count > 1 ? fields[1].text : nil;
        [weakSession saveHitAtRow:row name:name rawText:val];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
@end

// MARK: - C Entrypoints

void nspb_cheat_scanner_open(void) {
    void (^openBlock)(void) = ^{
        [[NspbCheatScannerSession shared] openPanel];
    };
    if ([NSThread isMainThread]) openBlock();
    else dispatch_async(dispatch_get_main_queue(), openBlock);
}

void nspb_cheat_scanner_teardown(void) {
    void (^teardownBlock)(void) = ^{
        [[NspbCheatScannerSession shared] teardown];
    };
    if ([NSThread isMainThread]) teardownBlock();
    else dispatch_async(dispatch_get_main_queue(), teardownBlock);
}
