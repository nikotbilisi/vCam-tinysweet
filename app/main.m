#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <notify.h>
#import <sys/stat.h>
#import <time.h>

#include "vcam_abi.h"

static uint64_t vcam_app_monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0;
    return ((uint64_t)ts.tv_sec * 1000ULL) + ((uint64_t)ts.tv_nsec / 1000000ULL);
}

/* Dynamic jbroot resolution without libroothide: walk 2 parents up from Applications/VCam.app */
static NSString *vcam_app_run_dir(void) {
    NSString *bundlePath = NSBundle.mainBundle.bundlePath ?: @"";
    NSString *jbRoot = [[bundlePath stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
    if (jbRoot.length > 1) {
        NSString *candidate = [jbRoot stringByAppendingPathComponent:@"var/run/vcamd"];
        NSString *daemonBin = [jbRoot stringByAppendingPathComponent:@"usr/libexec/vcamd"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:daemonBin] ||
            [[NSFileManager defaultManager] fileExistsAtPath:candidate]) {
            return candidate;
        }
    }
    return @"/var/jb/var/run/vcamd";
}

static NSString *vcam_hook_state_label(uint8_t state) {
    switch (state) {
        case VCAM_HOOK_SEARCHING:     return @"searching";
        case VCAM_HOOK_INSTALLED:     return @"installed";
        case VCAM_HOOK_CLASS_MISSING: return @"class-missing";
        case VCAM_HOOK_SEL_MISSING:   return @"sel-missing";
        case VCAM_HOOK_FAILED:        return @"failed";
        default:                      return @"unknown";
    }
}

static NSString *vcam_media_state_label(uint8_t state) {
    switch (state) {
        case VCAM_MEDIA_DISABLED:     return @"disabled";
        case VCAM_MEDIA_NO_FILE:      return @"no-file";
        case VCAM_MEDIA_LOADING:      return @"loading";
        case VCAM_MEDIA_ACTIVE_IMAGE: return @"photo-active";
        case VCAM_MEDIA_ACTIVE_VIDEO: return @"video-active";
        case VCAM_MEDIA_DECODE_ERR:   return @"decode-error";
        default:                      return @"idle";
    }
}

@interface VCamMainViewController : UIViewController <UIDocumentPickerDelegate, PHPickerViewControllerDelegate>
@property (nonatomic, assign) int ctrlTok;
@property (nonatomic, assign) int hbTok;
@property (nonatomic, assign) int capD1Tok;
@property (nonatomic, assign) int capD2Tok;
@property (nonatomic, assign) int msdD1Tok;
@property (nonatomic, assign) int msdD2Tok;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, strong) UILabel *badgeLabel;
@property (nonatomic, strong) UILabel *mediaLabel;
@property (nonatomic, strong) UILabel *diagLabel;
@property (nonatomic, strong) UISwitch *enableSwitch;
@property (nonatomic, strong) UISwitch *pauseSwitch;
@property (nonatomic, strong) UISwitch *mirrorSwitch;
@end

@implementation VCamMainViewController

- (instancetype)init {
    self = [super init];
    if (self) {
        _ctrlTok = NOTIFY_TOKEN_INVALID;
        _hbTok = NOTIFY_TOKEN_INVALID;
        _capD1Tok = NOTIFY_TOKEN_INVALID;
        _capD2Tok = NOTIFY_TOKEN_INVALID;
        _msdD1Tok = NOTIFY_TOKEN_INVALID;
        _msdD2Tok = NOTIFY_TOKEN_INVALID;
        notify_register_check(VCAM_NOTIFY_CONTROL, &_ctrlTok);
        notify_register_check(VCAM_NOTIFY_DAEMON_HB, &_hbTok);
        notify_register_check(VCAM_NOTIFY_DIAG1_CAP, &_capD1Tok);
        notify_register_check(VCAM_NOTIFY_DIAG2_CAP, &_capD2Tok);
        notify_register_check(VCAM_NOTIFY_DIAG1_MSD, &_msdD1Tok);
        notify_register_check(VCAM_NOTIFY_DIAG2_MSD, &_msdD2Tok);
    }
    return self;
}

- (void)dealloc {
    [_pollTimer invalidate];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    if (_ctrlTok != NOTIFY_TOKEN_INVALID) notify_cancel(_ctrlTok);
    if (_hbTok != NOTIFY_TOKEN_INVALID) notify_cancel(_hbTok);
    if (_capD1Tok != NOTIFY_TOKEN_INVALID) notify_cancel(_capD1Tok);
    if (_capD2Tok != NOTIFY_TOKEN_INVALID) notify_cancel(_capD2Tok);
    if (_msdD1Tok != NOTIFY_TOKEN_INVALID) notify_cancel(_msdD1Tok);
    if (_msdD2Tok != NOTIFY_TOKEN_INVALID) notify_cancel(_msdD2Tok);
}

- (UIView *)buildSwitchRowWithTitle:(NSString *)title switchOut:(UISwitch **)switchOut {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *lbl = [[UILabel alloc] init];
    lbl.translatesAutoresizingMaskIntoConstraints = NO;
    lbl.text = title;
    lbl.font = [UIFont systemFontOfSize:16.0 weight:UIFontWeightMedium];
    lbl.textColor = UIColor.labelColor;

    UISwitch *sw = [[UISwitch alloc] init];
    sw.translatesAutoresizingMaskIntoConstraints = NO;
    [sw addTarget:self action:@selector(controlSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    if (switchOut) *switchOut = sw;

    [row addSubview:lbl];
    [row addSubview:sw];
    [NSLayoutConstraint activateConstraints:@[
        [lbl.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [lbl.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [sw.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [sw.topAnchor constraintEqualToAnchor:row.topAnchor constant:4.0],
        [sw.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-4.0],
        [lbl.trailingAnchor constraintLessThanOrEqualToAnchor:sw.leadingAnchor constant:-12.0],
    ]];
    return row;
}

- (UIButton *)buildModernButtonWithTitle:(NSString *)title filled:(BOOL)filled action:(SEL)action {
    UIButtonConfiguration *cfg = filled
        ? [UIButtonConfiguration filledButtonConfiguration]
        : [UIButtonConfiguration tintedButtonConfiguration];
    cfg.title = title;
    cfg.cornerStyle = UIButtonConfigurationCornerStyleMedium;
    cfg.contentInsets = NSDirectionalEdgeInsetsMake(12.0, 16.0, 12.0, 16.0);
    UIButton *btn = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.title = @"VCam";

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];

    UIStackView *stack = [[UIStackView alloc] init];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 14.0;
    [scroll addSubview:stack];

    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:16.0],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor constant:16.0],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor constant:-16.0],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-24.0],
    ]];

    UILabel *header = [[UILabel alloc] init];
    header.text = @"VCam Control (Out-of-Process)";
    header.font = [UIFont systemFontOfSize:24.0 weight:UIFontWeightBold];
    header.textColor = UIColor.labelColor;
    [stack addArrangedSubview:header];

    self.badgeLabel = [[UILabel alloc] init];
    self.badgeLabel.font = [UIFont monospacedSystemFontOfSize:13.0 weight:UIFontWeightSemibold];
    self.badgeLabel.numberOfLines = 0;
    self.badgeLabel.textColor = UIColor.secondaryLabelColor;
    [stack addArrangedSubview:self.badgeLabel];

    UIView *card = [[UIView alloc] init];
    card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    card.layer.cornerRadius = 14.0;
    UIStackView *cardStack = [[UIStackView alloc] init];
    cardStack.translatesAutoresizingMaskIntoConstraints = NO;
    cardStack.axis = UILayoutConstraintAxisVertical;
    cardStack.spacing = 10.0;
    [card addSubview:cardStack];
    [NSLayoutConstraint activateConstraints:@[
        [cardStack.topAnchor constraintEqualToAnchor:card.topAnchor constant:14.0],
        [cardStack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:14.0],
        [cardStack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-14.0],
        [cardStack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14.0],
    ]];

    UISwitch *enSw = nil, *paSw = nil, *miSw = nil;
    [cardStack addArrangedSubview:[self buildSwitchRowWithTitle:@"Enable Virtual Camera" switchOut:&enSw]];
    [cardStack addArrangedSubview:[self buildSwitchRowWithTitle:@"Pause Playback" switchOut:&paSw]];
    [cardStack addArrangedSubview:[self buildSwitchRowWithTitle:@"Mirror Horizontally" switchOut:&miSw]];
    self.enableSwitch = enSw;
    self.pauseSwitch = paSw;
    self.mirrorSwitch = miSw;
    [stack addArrangedSubview:card];

    self.mediaLabel = [[UILabel alloc] init];
    self.mediaLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightRegular];
    self.mediaLabel.textColor = UIColor.secondaryLabelColor;
    self.mediaLabel.numberOfLines = 0;
    [stack addArrangedSubview:self.mediaLabel];

    [stack addArrangedSubview:[self buildModernButtonWithTitle:@"Select from Photos (Gallery)" filled:YES action:@selector(pickFromPhotosTapped)]];

    UIStackView *btnRow = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self buildModernButtonWithTitle:@"From Files" filled:NO action:@selector(pickFromFilesTapped)],
        [self buildModernButtonWithTitle:@"Clear Media" filled:NO action:@selector(clearMediaTapped)],
    ]];
    btnRow.axis = UILayoutConstraintAxisHorizontal;
    btnRow.distribution = UIStackViewDistributionFillEqually;
    btnRow.spacing = 10.0;
    [stack addArrangedSubview:btnRow];

    [stack addArrangedSubview:[self buildModernButtonWithTitle:@"Copy Diagnostics" filled:NO action:@selector(copyDiagnosticsTapped)]];

    self.diagLabel = [[UILabel alloc] init];
    self.diagLabel.font = [UIFont monospacedSystemFontOfSize:12.0 weight:UIFontWeightRegular];
    self.diagLabel.textColor = UIColor.labelColor;
    self.diagLabel.numberOfLines = 0;
    [stack addArrangedSubview:self.diagLabel];

    [self syncSwitchesFromNotify];
    [self refreshStatus];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(refreshStatus)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];

    __weak typeof(self) weakSelf = self;
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                     repeats:YES
                                                       block:^(NSTimer *timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            [timer invalidate];
            return;
        }
        [strongSelf refreshStatus];
    }];
}

- (void)syncSwitchesFromNotify {
    uint64_t ctrl = 0;
    if (self.ctrlTok != NOTIFY_TOKEN_INVALID) notify_get_state(self.ctrlTok, &ctrl);
    self.enableSwitch.on = (ctrl & VCAM_CTRL_ENABLED) != 0;
    self.pauseSwitch.on  = (ctrl & VCAM_CTRL_PAUSED) != 0;
    self.mirrorSwitch.on = (ctrl & VCAM_CTRL_MIRROR_HORIZ) != 0;
}

- (void)pushControlFlags {
    uint64_t flags = 0;
    if (self.enableSwitch.isOn) flags |= VCAM_CTRL_ENABLED;
    if (self.pauseSwitch.isOn)  flags |= VCAM_CTRL_PAUSED;
    if (self.mirrorSwitch.isOn) flags |= VCAM_CTRL_MIRROR_HORIZ;
    if (self.ctrlTok != NOTIFY_TOKEN_INVALID) {
        notify_set_state(self.ctrlTok, flags);
    }
}

- (void)postReloadDoubleTap {
    notify_post(VCAM_NOTIFY_RELOAD);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 80 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        notify_post(VCAM_NOTIFY_RELOAD);
    });
}

- (void)controlSwitchChanged:(UISwitch *)sender {
    (void)sender;
    [self pushControlFlags];
    [self refreshStatus];
}

- (void)pickFromPhotosTapped {
    PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
    config.selectionLimit = 1;
    config.preferredAssetRepresentationMode = PHPickerConfigurationAssetRepresentationModeCurrent;
    config.filter = [PHPickerFilter anyFilterMatchingSubfilters:@[
        PHPickerFilter.imagesFilter,
        PHPickerFilter.videosFilter
    ]];
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:config];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)pickFromFilesTapped {
    NSArray<UTType *> *types = @[UTTypeImage, UTTypeMovie];
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types asCopy:YES];
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (BOOL)importMediaFromURL:(NSURL *)sourceURL fallbackExt:(NSString *)fallbackExt error:(NSError **)outErr {
    if (!sourceURL) return NO;

    BOOL scoped = [sourceURL startAccessingSecurityScopedResource];
    NSError *err = nil;
    NSString *runDir = vcam_app_run_dir();
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL ok = [fm createDirectoryAtPath:runDir
            withIntermediateDirectories:YES
                             attributes:@{NSFilePosixPermissions: @0755}
                                  error:&err];
    if (ok) {
        chmod(runDir.fileSystemRepresentation, 0755);
        NSString *ext = sourceURL.pathExtension.lowercaseString;
        if (ext.length == 0) ext = fallbackExt.length ? fallbackExt : @"mp4";
        NSString *fileName = [NSString stringWithFormat:@"selected.%@", ext];
        NSString *destPath = [runDir stringByAppendingPathComponent:fileName];

        /* Remove any previous selected.* file so stale media does not accumulate */
        for (NSString *entry in ([fm contentsOfDirectoryAtPath:runDir error:nil] ?: @[])) {
            if ([entry hasPrefix:@"selected."]) {
                [fm removeItemAtPath:[runDir stringByAppendingPathComponent:entry] error:nil];
            }
        }

        ok = [fm copyItemAtURL:sourceURL
                         toURL:[NSURL fileURLWithPath:destPath]
                         error:&err];
        if (ok) {
            chmod(destPath.fileSystemRepresentation, 0644);
            NSString *cfgPath = [runDir stringByAppendingPathComponent:@"active.plist"];
            /* Store only relative filename so selection survives RootHide .jbroot-* re-randomization */
            NSDictionary *cfg = @{@"mediaFile": fileName};
            ok = [cfg writeToFile:cfgPath atomically:YES];
            if (ok) {
                chmod(cfgPath.fileSystemRepresentation, 0644);
            }
        }
    }
    if (scoped) [sourceURL stopAccessingSecurityScopedResource];
    if (outErr) *outErr = err;
    return ok;
}

- (void)finishMediaImportSuccess:(BOOL)ok error:(NSError *)err {
    if (ok) {
        self.enableSwitch.on = YES;
        self.pauseSwitch.on = NO;
        [self pushControlFlags];
        [self postReloadDoubleTap];
    } else {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Import Failed"
                                                                       message:err.localizedDescription ?: @"Could not copy selected file."
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
    }
    [self refreshStatus];
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    [picker dismissViewControllerAnimated:YES completion:nil];
    PHPickerResult *result = results.firstObject;
    if (!result) return;

    NSItemProvider *provider = result.itemProvider;
    NSString *typeId = nil;
    NSString *fallbackExt = @"jpg";
    if ([provider hasItemConformingToTypeIdentifier:UTTypeMovie.identifier]) {
        typeId = UTTypeMovie.identifier;
        fallbackExt = @"mov";
    } else if ([provider hasItemConformingToTypeIdentifier:UTTypeImage.identifier]) {
        typeId = UTTypeImage.identifier;
        fallbackExt = @"jpg";
    } else {
        typeId = provider.registeredTypeIdentifiers.firstObject;
    }
    if (!typeId) return;

    self.mediaLabel.text = @"Importing media from Photos...";
    __weak typeof(self) weakSelf = self;
    [provider loadFileRepresentationForTypeIdentifier:typeId completionHandler:^(NSURL *url, NSError *loadErr) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;

        NSError *importErr = loadErr;
        BOOL ok = NO;
        if (url && !loadErr) {
            /* Must copy synchronously before completionHandler returns and iOS deletes temp url */
            ok = [strongSelf importMediaFromURL:url fallbackExt:fallbackExt error:&importErr];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [strongSelf finishMediaImportSuccess:ok error:importErr];
        });
    }];
}

- (void)clearMediaTapped {
    NSString *runDir = vcam_app_run_dir();
    NSString *cfgPath = [runDir stringByAppendingPathComponent:@"active.plist"];
    [[NSFileManager defaultManager] removeItemAtPath:cfgPath error:nil];
    [self postReloadDoubleTap];
    [self refreshStatus];
}

- (void)copyDiagnosticsTapped {
    UIPasteboard.generalPasteboard.string = self.diagLabel.text ?: @"";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Copied"
                                                                   message:@"Live diagnostics copied to clipboard."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    (void)controller;
    NSURL *sourceURL = urls.firstObject;
    if (!sourceURL) return;

    NSError *err = nil;
    BOOL ok = [self importMediaFromURL:sourceURL fallbackExt:@"mp4" error:&err];
    [self finishMediaImportSuccess:ok error:err];
}

- (void)refreshStatus {
    uint64_t hbMs = 0, cap1Raw = 0, cap2Raw = 0, msd1Raw = 0, msd2Raw = 0;
    if (self.hbTok != NOTIFY_TOKEN_INVALID) notify_get_state(self.hbTok, &hbMs);
    if (self.capD1Tok != NOTIFY_TOKEN_INVALID) notify_get_state(self.capD1Tok, &cap1Raw);
    if (self.capD2Tok != NOTIFY_TOKEN_INVALID) notify_get_state(self.capD2Tok, &cap2Raw);
    if (self.msdD1Tok != NOTIFY_TOKEN_INVALID) notify_get_state(self.msdD1Tok, &msd1Raw);
    if (self.msdD2Tok != NOTIFY_TOKEN_INVALID) notify_get_state(self.msdD2Tok, &msd2Raw);

    uint64_t nowMs = vcam_app_monotonic_ms();
    bool vcamdAlive = vcam_heartbeat_is_fresh(hbMs, nowMs, 5000ULL);
    vcam_diag1_t cap1 = vcam_unpack_diag1(cap1Raw);
    vcam_diag2_t cap2 = vcam_unpack_diag2(cap2Raw);
    vcam_diag1_t msd1 = vcam_unpack_diag1(msd1Raw);
    vcam_diag2_t msd2 = vcam_unpack_diag2(msd2Raw);

    self.badgeLabel.text = vcamdAlive ? @"vcamd: ALIVE (out-of-process)" : @"vcamd: DOWN (check LaunchDaemon)";
    self.badgeLabel.textColor = vcamdAlive ? UIColor.systemGreenColor : UIColor.systemRedColor;

    NSString *cfgPath = [vcam_app_run_dir() stringByAppendingPathComponent:@"active.plist"];
    NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:cfgPath];
    NSString *mediaFile = [cfg[@"mediaFile"] isKindOfClass:[NSString class]] ? cfg[@"mediaFile"] : @"";
    self.mediaLabel.text = mediaFile.length
        ? [NSString stringWithFormat:@"Active media: %@", mediaFile]
        : @"Active media: none selected";

    self.diagLabel.text = [NSString stringWithFormat:
        @"Run dir: %@\n"
        @"cameracaptured: hook=%@(try=%u) en=%@ shm=%@ fresh=%@ err=%u state=%@ %ux%u | ren=%u/%u (err=%u)\n"
        @"mediaserverd:   hook=%@(try=%u) en=%@ shm=%@ fresh=%@ err=%u state=%@ %ux%u | ren=%u/%u (err=%u)",
        vcam_app_run_dir(),
        vcam_hook_state_label(cap1.hook_state), (unsigned)cap1.attempts,
        cap1.enabled ? @"ON" : @"OFF", cap1.shm_mapped ? @"OK" : @"NO",
        cap1.frame_fresh ? @"Y" : @"N", (unsigned)cap1.last_errno,
        vcam_media_state_label(cap1.media_state), (unsigned)cap1.cam_width, (unsigned)cap1.cam_height,
        (unsigned)cap2.rendered_ok, (unsigned)cap2.video_samples, (unsigned)cap2.render_errors,
        vcam_hook_state_label(msd1.hook_state), (unsigned)msd1.attempts,
        msd1.enabled ? @"ON" : @"OFF", msd1.shm_mapped ? @"OK" : @"NO",
        msd1.frame_fresh ? @"Y" : @"N", (unsigned)msd1.last_errno,
        vcam_media_state_label(msd1.media_state), (unsigned)msd1.cam_width, (unsigned)msd1.cam_height,
        (unsigned)msd2.rendered_ok, (unsigned)msd2.video_samples, (unsigned)msd2.render_errors];
}

@end

@interface VCamAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation VCamAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    (void)application;
    (void)launchOptions;
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:[[VCamMainViewController alloc] init]];
    self.window.rootViewController = nav;
    [self.window makeKeyAndVisible];
    return YES;
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([VCamAppDelegate class]));
    }
}
