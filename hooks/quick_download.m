#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import "../TikTokHeaders.h"

static const NSInteger kDouXQuickButtonTag = 909801;
static const void* kDouXQuickModelKey = &kDouXQuickModelKey;

#pragma mark - Safe Runtime Helpers

static id DouXSafeObj(id obj, SEL sel) {
    if (!obj || !sel || ![obj respondsToSelector:sel]) return nil;
    @try {
        return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
    } @catch (NSException* e) {
        return nil;
    }
}

static NSURL* DouXFirstURLFromURLModel(id urlModel) {
    if (!urlModel) return nil;
    if ([urlModel isKindOfClass:[NSURL class]]) return (NSURL*)urlModel;
    if ([urlModel isKindOfClass:[NSString class]]) {
        NSString* s = (NSString*)urlModel;
        return s.length ? [NSURL URLWithString:s] : nil;
    }
    NSArray* list = DouXSafeObj(urlModel, @selector(originURLList));
    if (![list isKindOfClass:[NSArray class]] || list.count == 0) {
        list = DouXSafeObj(urlModel, @selector(URLList));
    }
    if ([list isKindOfClass:[NSArray class]]) {
        for (id entry in list) {
            if ([entry isKindOfClass:[NSString class]] && [(NSString*)entry length] > 0) {
                NSURL* u = [NSURL URLWithString:(NSString*)entry];
                if (u) return u;
            } else if ([entry isKindOfClass:[NSURL class]]) {
                return (NSURL*)entry;
            }
        }
    }
    id best = DouXSafeObj(urlModel, @selector(bestURLtoDownload));
    if ([best isKindOfClass:[NSURL class]]) return (NSURL*)best;
    return nil;
}

// Extracts the TRUE highest quality (1080p / max bitrate, no watermark) URL from AWEAwemeModel
static NSURL* DouXBestQualityVideoURL(id awemeModel) {
    if (!awemeModel) return nil;
    id video = DouXSafeObj(awemeModel, @selector(video));
    if (!video) return nil;

    // 1. Inspect bitrateModels / bitRate array for 1080p / highest bitrate variant
    NSArray* bitrates = DouXSafeObj(video, @selector(bitrateModels));
    if (![bitrates isKindOfClass:[NSArray class]] || bitrates.count == 0) {
        bitrates = DouXSafeObj(video, @selector(bitRate));
    }

    NSURL* bestURL = nil;
    long long bestScore = -1;

    if ([bitrates isKindOfClass:[NSArray class]]) {
        for (id bs in bitrates) {
            id addr = DouXSafeObj(bs, @selector(playAddr))
                ?: DouXSafeObj(bs, @selector(playURL));
            NSURL* candidate = DouXFirstURLFromURLModel(addr);
            if (!candidate) continue;

            NSNumber* brNum = DouXSafeObj(bs, @selector(bitRate));
            long long br = [brNum isKindOfClass:[NSNumber class]] ? brNum.longLongValue : 0;

            NSString* gear = DouXSafeObj(bs, @selector(gearName));
            long long resBonus = 0;
            if ([gear isKindOfClass:[NSString class]]) {
                if ([gear containsString:@"1080"]) resBonus = 100000000LL;
                else if ([gear containsString:@"720"]) resBonus = 50000000LL;
                else if ([gear containsString:@"540"] || [gear containsString:@"576"]) resBonus = 10000000LL;
            }

            long long score = resBonus + br;
            if (score > bestScore) {
                bestScore = score;
                bestURL = candidate;
            }
        }
    }

    if (bestURL) return bestURL;

    // 2. Fallback to h264URL / playURL (no watermark)
    NSURL* h264 = DouXFirstURLFromURLModel(DouXSafeObj(video, @selector(h264URL)));
    if (h264) return h264;

    return DouXFirstURLFromURLModel(DouXSafeObj(video, @selector(playURL)));
}

static NSURL* DouXThumbnailURL(id awemeModel) {
    if (!awemeModel) return nil;
    id video = DouXSafeObj(awemeModel, @selector(video));
    if (!video) return nil;

    id cover = DouXSafeObj(video, @selector(originCover))
        ?: DouXSafeObj(video, @selector(coverURL))
        ?: DouXSafeObj(video, @selector(cover));
    return DouXFirstURLFromURLModel(cover);
}

#pragma mark - Download Item & Row Cell

typedef NS_ENUM(NSInteger, DouXDLState) {
    DouXDLStateDownloading = 0,
    DouXDLStatePaused = 1,
    DouXDLStateSaving = 2,
    DouXDLStateCompleted = 3,
    DouXDLStateFailed = 4,
};

@interface DouXDLItem : NSObject
@property (nonatomic, copy) NSString* identifier;
@property (nonatomic, strong) NSURL* videoURL;
@property (nonatomic, strong) NSURL* thumbnailURL;
@property (nonatomic, strong) UIImage* thumbnailImage;
@property (nonatomic, assign) int64_t bytesWritten;
@property (nonatomic, assign) int64_t totalBytesExpected;
@property (nonatomic, assign) DouXDLState state;
@property (nonatomic, assign) BOOL autoPausedBySystem;
@property (nonatomic, strong) NSData* resumeData;
@property (nonatomic, strong) NSURLSessionDownloadTask* task;
@end

@implementation DouXDLItem
@end

@interface DouXDLRowCell : UITableViewCell
@property (nonatomic, strong) UIImageView* thumbView;
@property (nonatomic, strong) UILabel* statusLabel;
@property (nonatomic, strong) UILabel* sizeLabel;
@property (nonatomic, strong) UIProgressView* progressView;
@property (nonatomic, strong) UIButton* actionButton;
@property (nonatomic, copy) void (^onActionTap)(void);
@end

@implementation DouXDLRowCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString*)reuseIdentifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.contentView.backgroundColor = [UIColor clearColor];
        self.selectionStyle = UITableViewCellSelectionStyleNone;

        _thumbView = [[UIImageView alloc] init];
        _thumbView.translatesAutoresizingMaskIntoConstraints = NO;
        _thumbView.contentMode = UIViewContentModeScaleAspectFill;
        _thumbView.clipsToBounds = YES;
        _thumbView.layer.cornerRadius = 8.0;
        _thumbView.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.12];
        [self.contentView addSubview:_thumbView];

        _statusLabel = [[UILabel alloc] init];
        _statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _statusLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
        _statusLabel.textColor = [UIColor whiteColor];
        [self.contentView addSubview:_statusLabel];

        _sizeLabel = [[UILabel alloc] init];
        _sizeLabel.translatesAutoresizingMaskIntoConstraints = NO;
        _sizeLabel.font = [UIFont monospacedDigitSystemFontOfSize:11.0 weight:UIFontWeightRegular];
        _sizeLabel.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.78];
        [self.contentView addSubview:_sizeLabel];

        _progressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        _progressView.translatesAutoresizingMaskIntoConstraints = NO;
        _progressView.trackTintColor = [[UIColor whiteColor] colorWithAlphaComponent:0.18];
        _progressView.progressTintColor = [UIColor systemOrangeColor];
        [self.contentView addSubview:_progressView];

        _actionButton = [UIButton buttonWithType:UIButtonTypeSystem];
        _actionButton.translatesAutoresizingMaskIntoConstraints = NO;
        _actionButton.tintColor = [UIColor whiteColor];
        _actionButton.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.14];
        _actionButton.layer.cornerRadius = 15.0;
        [_actionButton addTarget:self action:@selector(handleAction) forControlEvents:UIControlEventTouchUpInside];
        [self.contentView addSubview:_actionButton];

        [NSLayoutConstraint activateConstraints:@[
            [_thumbView.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:12.0],
            [_thumbView.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_thumbView.widthAnchor constraintEqualToConstant:44.0],
            [_thumbView.heightAnchor constraintEqualToConstant:44.0],

            [_actionButton.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-12.0],
            [_actionButton.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_actionButton.widthAnchor constraintEqualToConstant:30.0],
            [_actionButton.heightAnchor constraintEqualToConstant:30.0],

            [_statusLabel.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:9.0],
            [_statusLabel.leadingAnchor constraintEqualToAnchor:_thumbView.trailingAnchor constant:10.0],
            [_statusLabel.trailingAnchor constraintEqualToAnchor:_actionButton.leadingAnchor constant:-8.0],

            [_sizeLabel.topAnchor constraintEqualToAnchor:_statusLabel.bottomAnchor constant:2.0],
            [_sizeLabel.leadingAnchor constraintEqualToAnchor:_statusLabel.leadingAnchor],
            [_sizeLabel.trailingAnchor constraintEqualToAnchor:_statusLabel.trailingAnchor],

            [_progressView.topAnchor constraintEqualToAnchor:_sizeLabel.bottomAnchor constant:5.0],
            [_progressView.leadingAnchor constraintEqualToAnchor:_statusLabel.leadingAnchor],
            [_progressView.trailingAnchor constraintEqualToAnchor:_statusLabel.trailingAnchor],
            [_progressView.heightAnchor constraintEqualToConstant:3.0],
        ]];
    }
    return self;
}

- (void)handleAction {
    if (self.onActionTap) self.onActionTap();
}

@end

#pragma mark - Dynamic Island Download Manager (Background + Auto-Resume + Thumbnails)

@interface DouXQuickDownloadManager : NSObject <NSURLSessionDownloadDelegate, UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) NSURLSession* downloadSession;
@property (nonatomic, strong) NSMutableArray<DouXDLItem*>* items;
@property (nonatomic, strong) NSByteCountFormatter* byteFormatter;

@property (nonatomic, strong) UIView* containerView;
@property (nonatomic, strong) UIView* pillView;
@property (nonatomic, strong) UIImageView* pillThumbView;
@property (nonatomic, strong) UILabel* pillTitleLabel;
@property (nonatomic, strong) UILabel* pillDetailLabel;
@property (nonatomic, strong) UIProgressView* pillProgressView;
@property (nonatomic, strong) UIButton* expandButton;
@property (nonatomic, strong) UIView* drawerView;
@property (nonatomic, strong) UITableView* tableView;
@property (nonatomic, strong) NSLayoutConstraint* drawerHeightConstraint;

@property (nonatomic, assign) BOOL isExpanded;
@property (nonatomic, assign) BOOL wasDownloading;
@property (nonatomic, assign) CFTimeInterval lastSampleTime;
@property (nonatomic, assign) double lastSampleBytes;
@property (nonatomic, assign) double smoothedBytesPerSec;
@property (nonatomic, assign) CFTimeInterval lastUIUpdateTime;
@property (nonatomic, strong) NSTimer* autoHideTimer;
@property (nonatomic, assign) UIBackgroundTaskIdentifier bgTaskId;

+ (instancetype)sharedManager;
- (void)enqueueVideoURL:(NSURL*)videoURL thumbnailURL:(NSURL*)thumbnailURL;
@end

@implementation DouXQuickDownloadManager

+ (instancetype)sharedManager {
    static DouXQuickDownloadManager* inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[DouXQuickDownloadManager alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _items = [NSMutableArray array];
        _bgTaskId = UIBackgroundTaskInvalid;

        NSURLSessionConfiguration* config =
            [NSURLSessionConfiguration backgroundSessionConfigurationWithIdentifier:@"com.doux.quickdownloads.bg"];
        if (!config) {
            config = [NSURLSessionConfiguration defaultSessionConfiguration];
        }
        config.discretionary = NO;
        config.sessionSendsLaunchEvents = YES;
        config.HTTPMaximumConnectionsPerHost = 4;
        config.timeoutIntervalForRequest = 30.0;
        config.timeoutIntervalForResource = 3600.0;
        _downloadSession = [NSURLSession sessionWithConfiguration:config
                                                         delegate:self
                                                    delegateQueue:[NSOperationQueue mainQueue]];

        _byteFormatter = [[NSByteCountFormatter alloc] init];
        _byteFormatter.allowedUnits = NSByteCountFormatterUseKB | NSByteCountFormatterUseMB | NSByteCountFormatterUseGB;
        _byteFormatter.countStyle = NSByteCountFormatterCountStyleFile;
        _byteFormatter.includesUnit = YES;
        _byteFormatter.adaptive = YES;

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleAppDidBecomeActive)
                                                     name:UIApplicationDidBecomeActiveNotification
                                                   object:nil];
    }
    return self;
}

- (void)ensureBackgroundTaskRunning {
    if (self.bgTaskId != UIBackgroundTaskInvalid) return;
    __weak typeof(self) weakSelf = self;
    self.bgTaskId = [[UIApplication sharedApplication] beginBackgroundTaskWithName:@"DouXQuickDownloads"
                                                                 expirationHandler:^{
        [weakSelf endBackgroundTaskIfNeededForce:YES];
    }];
}

- (void)endBackgroundTaskIfNeededForce:(BOOL)force {
    if (self.bgTaskId == UIBackgroundTaskInvalid) return;
    if (!force) {
        for (DouXDLItem* item in self.items) {
            if (item.state == DouXDLStateDownloading || item.state == DouXDLStateSaving) return;
        }
    }
    UIBackgroundTaskIdentifier tid = self.bgTaskId;
    self.bgTaskId = UIBackgroundTaskInvalid;
    [[UIApplication sharedApplication] endBackgroundTask:tid];
}

- (void)handleAppDidBecomeActive {
    dispatch_async(dispatch_get_main_queue(), ^{
        for (DouXDLItem* item in self.items) {
            if (item.state == DouXDLStatePaused && item.autoPausedBySystem) {
                [self togglePauseForItem:item];
            }
        }
        [self refreshUIForced:YES];
    });
}

- (void)enqueueVideoURL:(NSURL*)videoURL thumbnailURL:(NSURL*)thumbnailURL {
    if (!videoURL) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        for (DouXDLItem* existing in self.items) {
            if ([existing.videoURL.absoluteString isEqualToString:videoURL.absoluteString] &&
                (existing.state == DouXDLStateDownloading || existing.state == DouXDLStateSaving)) {
                [self refreshUIForced:YES];
                return;
            }
        }

        DouXDLItem* item = [[DouXDLItem alloc] init];
        item.identifier = NSUUID.UUID.UUIDString;
        item.videoURL = videoURL;
        item.thumbnailURL = thumbnailURL;
        item.state = DouXDLStateDownloading;

        [self.items insertObject:item atIndex:0];
        if (self.items.count > 25) [self.items removeLastObject];

        if (thumbnailURL) [self fetchThumbnailForItem:item];

        NSURLSessionDownloadTask* task = [self.downloadSession downloadTaskWithURL:videoURL];
        task.taskDescription = item.identifier;
        item.task = task;
        item.autoPausedBySystem = NO;
        [self ensureBackgroundTaskRunning];
        [task resume];

        [self.autoHideTimer invalidate];
        self.autoHideTimer = nil;
        [self refreshUIForced:YES];
    });
}

- (void)fetchThumbnailForItem:(DouXDLItem*)item {
    NSURL* url = item.thumbnailURL;
    if (!url) return;
    [[[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
        if (!data || error) return;
        UIImage* img = [UIImage imageWithData:data];
        if (!img) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            item.thumbnailImage = img;
            [self refreshUIForced:YES];
        });
    }] resume];
}

- (void)togglePauseForItem:(DouXDLItem*)item {
    if (item.state == DouXDLStateDownloading && item.task) {
        item.state = DouXDLStatePaused;
        item.autoPausedBySystem = NO;
        NSURLSessionDownloadTask* task = item.task;
        item.task = nil;
        [task cancelByProducingResumeData:^(NSData* resumeData) {
            dispatch_async(dispatch_get_main_queue(), ^{
                item.resumeData = resumeData;
                [self refreshUIForced:YES];
            });
        }];
        [self refreshUIForced:YES];
    } else if (item.state == DouXDLStatePaused || item.state == DouXDLStateFailed) {
        item.state = DouXDLStateDownloading;
        item.autoPausedBySystem = NO;
        NSURLSessionDownloadTask* newTask = nil;
        if (item.resumeData.length > 0) {
            newTask = [self.downloadSession downloadTaskWithResumeData:item.resumeData];
            item.resumeData = nil;
        } else {
            item.bytesWritten = 0;
            newTask = [self.downloadSession downloadTaskWithURL:item.videoURL];
        }
        newTask.taskDescription = item.identifier;
        item.task = newTask;
        [self ensureBackgroundTaskRunning];
        [newTask resume];
        [self refreshUIForced:YES];
    }
}

- (void)toggleDrawerExpanded {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.isExpanded = !self.isExpanded;
        [self.autoHideTimer invalidate];
        self.autoHideTimer = nil;
        [self updateDrawerLayoutAnimated:YES];
        [self.tableView reloadData];
    });
}

- (DouXDLItem*)itemForTask:(NSURLSessionTask*)task {
    for (DouXDLItem* item in self.items) {
        if (item.task == task ||
            (task.taskDescription.length > 0 && [item.identifier isEqualToString:task.taskDescription])) {
            return item;
        }
    }
    return nil;
}

- (void)URLSession:(NSURLSession*)session
                 downloadTask:(NSURLSessionDownloadTask*)downloadTask
                 didWriteData:(int64_t)bytesWritten
            totalBytesWritten:(int64_t)totalBytesWritten
    totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    DouXDLItem* item = [self itemForTask:downloadTask];
    if (!item) return;
    item.bytesWritten = totalBytesWritten;
    if (totalBytesExpectedToWrite > 0) item.totalBytesExpected = totalBytesExpectedToWrite;
    [self refreshUIForced:NO];
}

- (void)URLSession:(NSURLSession*)session
                 downloadTask:(NSURLSessionDownloadTask*)downloadTask
    didFinishDownloadingToURL:(NSURL*)location {
    DouXDLItem* item = [self itemForTask:downloadTask];
    if (!item) return;
    item.task = nil;
    item.state = DouXDLStateSaving;
    if (item.totalBytesExpected > 0) item.bytesWritten = item.totalBytesExpected;

    NSURL* tempMP4 = [[NSURL fileURLWithPath:NSTemporaryDirectory()]
        URLByAppendingPathComponent:[NSString stringWithFormat:@"doux_%@.mp4", item.identifier]];
    [[NSFileManager defaultManager] removeItemAtURL:tempMP4 error:nil];
    if (![[NSFileManager defaultManager] moveItemAtURL:location toURL:tempMP4 error:nil]) {
        item.state = DouXDLStateFailed;
        [self endBackgroundTaskIfNeededForce:NO];
        [self refreshUIForced:YES];
        return;
    }

    [self refreshUIForced:YES];
    [self saveVideoToPhotos:tempMP4 forItem:item];
}

- (void)URLSession:(NSURLSession*)session
                    task:(NSURLSessionTask*)task
    didCompleteWithError:(NSError*)error {
    if (!error) return;
    DouXDLItem* item = [self itemForTask:task];
    if (!item || item.state == DouXDLStatePaused) return;

    NSData* resumeData = error.userInfo[NSURLSessionDownloadTaskResumeData];
    if (resumeData.length > 0) {
        item.resumeData = resumeData;
        item.state = DouXDLStatePaused;
        item.autoPausedBySystem = YES;
    } else {
        item.state = DouXDLStateFailed;
    }
    item.task = nil;
    [self endBackgroundTaskIfNeededForce:NO];
    [self refreshUIForced:YES];
}

- (PHAssetCollection*)fetchOrCreateAlbumNamed:(NSString*)title {
    PHFetchOptions* opts = [[PHFetchOptions alloc] init];
    opts.predicate = [NSPredicate predicateWithFormat:@"title = %@", title];
    PHAssetCollection* existing = [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeAlbum
                                                                           subtype:PHAssetCollectionSubtypeAny
                                                                           options:opts].firstObject;
    if (existing) return existing;

    __block NSString* createdId = nil;
    [[PHPhotoLibrary sharedPhotoLibrary] performChangesAndWait:^{
        PHAssetCollectionChangeRequest* req =
            [PHAssetCollectionChangeRequest creationRequestForAssetCollectionWithTitle:title];
        createdId = req.placeholderForCreatedAssetCollection.localIdentifier;
    } error:nil];
    if (!createdId) return nil;
    return [PHAssetCollection fetchAssetCollectionsWithLocalIdentifiers:@[createdId] options:nil].firstObject;
}

- (void)saveVideoToPhotos:(NSURL*)fileURL forItem:(DouXDLItem*)item {
    void (^doSave)(BOOL) = ^(BOOL canManageAlbum) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            PHAssetCollection* album = canManageAlbum ? [self fetchOrCreateAlbumNamed:@"TikTok Downloads"] : nil;
            [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
                PHAssetCreationRequest* req = [PHAssetCreationRequest creationRequestForAsset];
                [req addResourceWithType:PHAssetResourceTypeVideo fileURL:fileURL options:nil];
                if (album && req.placeholderForCreatedAsset) {
                    PHAssetCollectionChangeRequest* albumReq =
                        [PHAssetCollectionChangeRequest changeRequestForAssetCollection:album];
                    [albumReq addAssets:@[req.placeholderForCreatedAsset]];
                }
            } completionHandler:^(BOOL success, NSError* error) {
                [[NSFileManager defaultManager] removeItemAtURL:fileURL error:nil];
                dispatch_async(dispatch_get_main_queue(), ^{
                    item.state = success ? DouXDLStateCompleted : DouXDLStateFailed;
                    [self endBackgroundTaskIfNeededForce:NO];
                    [self refreshUIForced:YES];
                });
            }];
        });
    };

    PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite];
    if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
        doSave(status == PHAuthorizationStatusAuthorized);
    } else if (status == PHAuthorizationStatusNotDetermined) {
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelReadWrite handler:^(PHAuthorizationStatus newStatus) {
            if (newStatus == PHAuthorizationStatusAuthorized || newStatus == PHAuthorizationStatusLimited) {
                doSave(newStatus == PHAuthorizationStatusAuthorized);
            } else {
                [[NSFileManager defaultManager] removeItemAtURL:fileURL error:nil];
                dispatch_async(dispatch_get_main_queue(), ^{
                    item.state = DouXDLStateFailed;
                    [self endBackgroundTaskIfNeededForce:NO];
                    [self refreshUIForced:YES];
                });
            }
        }];
    } else {
        [[NSFileManager defaultManager] removeItemAtURL:fileURL error:nil];
        item.state = DouXDLStateFailed;
        [self endBackgroundTaskIfNeededForce:NO];
        [self refreshUIForced:YES];
    }
}

- (UIWindow*)activeKeyWindow {
    for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState != UISceneActivationStateForegroundActive ||
            ![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow* w in ((UIWindowScene*)scene).windows) {
            if (w.isKeyWindow) return w;
        }
    }
    return UIApplication.sharedApplication.windows.firstObject;
}

- (void)ensureUIInstalled {
    UIWindow* window = [self activeKeyWindow];
    if (!window) return;

    if (self.containerView) {
        if (self.containerView.superview != window) {
            [self.containerView removeFromSuperview];
            [window addSubview:self.containerView];
            [self pinContainerToWindow:window];
        }
        [window bringSubviewToFront:self.containerView];
        return;
    }

    UIView* container = [[UIView alloc] init];
    container.translatesAutoresizingMaskIntoConstraints = NO;
    container.backgroundColor = [UIColor clearColor];
    self.containerView = container;

    UIView* pill = [[UIView alloc] init];
    pill.translatesAutoresizingMaskIntoConstraints = NO;
    pill.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.93];
    pill.layer.cornerRadius = 22.0;
    pill.layer.cornerCurve = kCACornerCurveContinuous;
    pill.layer.borderWidth = 0.5;
    pill.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.15].CGColor;
    pill.clipsToBounds = YES;
    self.pillView = pill;

    UIImageView* thumb = [[UIImageView alloc] init];
    thumb.translatesAutoresizingMaskIntoConstraints = NO;
    thumb.contentMode = UIViewContentModeScaleAspectFill;
    thumb.clipsToBounds = YES;
    thumb.layer.cornerRadius = 14.0;
    thumb.tintColor = [UIColor systemOrangeColor];
    thumb.backgroundColor = [[UIColor whiteColor] colorWithAlphaComponent:0.12];
    [pill addSubview:thumb];
    self.pillThumbView = thumb;

    UILabel* title = [[UILabel alloc] init];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightSemibold];
    title.textColor = [UIColor whiteColor];
    [pill addSubview:title];
    self.pillTitleLabel = title;

    UILabel* detail = [[UILabel alloc] init];
    detail.translatesAutoresizingMaskIntoConstraints = NO;
    detail.font = [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightMedium];
    detail.textColor = [[UIColor whiteColor] colorWithAlphaComponent:0.82];
    [pill addSubview:detail];
    self.pillDetailLabel = detail;

    UIProgressView* progress = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    progress.translatesAutoresizingMaskIntoConstraints = NO;
    progress.trackTintColor = [[UIColor whiteColor] colorWithAlphaComponent:0.16];
    progress.progressTintColor = [UIColor systemOrangeColor];
    [pill addSubview:progress];
    self.pillProgressView = progress;

    [pill addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggleDrawerExpanded)]];

    UIButton* expandBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    expandBtn.translatesAutoresizingMaskIntoConstraints = NO;
    expandBtn.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.93];
    expandBtn.tintColor = [UIColor whiteColor];
    expandBtn.layer.cornerRadius = 22.0;
    expandBtn.layer.borderWidth = 0.5;
    expandBtn.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.15].CGColor;
    [expandBtn setImage:[UIImage systemImageNamed:@"chevron.down"] forState:UIControlStateNormal];
    [expandBtn addTarget:self action:@selector(toggleDrawerExpanded) forControlEvents:UIControlEventTouchUpInside];
    self.expandButton = expandBtn;

    UIView* drawer = [[UIView alloc] init];
    drawer.translatesAutoresizingMaskIntoConstraints = NO;
    drawer.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.94];
    drawer.layer.cornerRadius = 20.0;
    drawer.layer.cornerCurve = kCACornerCurveContinuous;
    drawer.layer.borderWidth = 0.5;
    drawer.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.15].CGColor;
    drawer.clipsToBounds = YES;
    drawer.hidden = YES;
    self.drawerView = drawer;

    UITableView* table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    table.translatesAutoresizingMaskIntoConstraints = NO;
    table.backgroundColor = [UIColor clearColor];
    table.separatorColor = [[UIColor whiteColor] colorWithAlphaComponent:0.10];
    table.rowHeight = 62.0;
    table.dataSource = self;
    table.delegate = self;
    [table registerClass:[DouXDLRowCell class] forCellReuseIdentifier:@"DouXRow"];
    [drawer addSubview:table];
    self.tableView = table;

    [container addSubview:pill];
    [container addSubview:expandBtn];
    [container addSubview:drawer];
    [window addSubview:container];

    self.drawerHeightConstraint = [drawer.heightAnchor constraintEqualToConstant:0.0];

    [NSLayoutConstraint activateConstraints:@[
        [pill.topAnchor constraintEqualToAnchor:container.topAnchor],
        [pill.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [pill.heightAnchor constraintEqualToConstant:44.0],

        [expandBtn.topAnchor constraintEqualToAnchor:container.topAnchor],
        [expandBtn.leadingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:8.0],
        [expandBtn.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [expandBtn.widthAnchor constraintEqualToConstant:44.0],
        [expandBtn.heightAnchor constraintEqualToConstant:44.0],

        [thumb.leadingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:8.0],
        [thumb.centerYAnchor constraintEqualToAnchor:pill.centerYAnchor],
        [thumb.widthAnchor constraintEqualToConstant:28.0],
        [thumb.heightAnchor constraintEqualToConstant:28.0],

        [title.topAnchor constraintEqualToAnchor:pill.topAnchor constant:6.0],
        [title.leadingAnchor constraintEqualToAnchor:thumb.trailingAnchor constant:8.0],
        [title.trailingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:-12.0],

        [detail.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:1.0],
        [detail.leadingAnchor constraintEqualToAnchor:title.leadingAnchor],
        [detail.trailingAnchor constraintEqualToAnchor:title.trailingAnchor],

        [progress.leadingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:12.0],
        [progress.trailingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:-12.0],
        [progress.bottomAnchor constraintEqualToAnchor:pill.bottomAnchor constant:-3.0],
        [progress.heightAnchor constraintEqualToConstant:2.5],

        [drawer.topAnchor constraintEqualToAnchor:pill.bottomAnchor constant:8.0],
        [drawer.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
        [drawer.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [drawer.bottomAnchor constraintEqualToAnchor:container.bottomAnchor],
        self.drawerHeightConstraint,

        [table.topAnchor constraintEqualToAnchor:drawer.topAnchor],
        [table.bottomAnchor constraintEqualToAnchor:drawer.bottomAnchor],
        [table.leadingAnchor constraintEqualToAnchor:drawer.leadingAnchor],
        [table.trailingAnchor constraintEqualToAnchor:drawer.trailingAnchor],
    ]];

    [self pinContainerToWindow:window];
    container.alpha = 0.0;
}

- (void)pinContainerToWindow:(UIWindow*)window {
    CGFloat topOffset = MAX(window.safeAreaInsets.top - 4.0, 12.0);
    [NSLayoutConstraint activateConstraints:@[
        [self.containerView.topAnchor constraintEqualToAnchor:window.topAnchor constant:topOffset],
        [self.containerView.centerXAnchor constraintEqualToAnchor:window.centerXAnchor],
        [self.containerView.widthAnchor constraintEqualToConstant:MIN(window.bounds.size.width - 28.0, 326.0)],
    ]];
}

- (void)updateDrawerLayoutAnimated:(BOOL)animated {
    CGFloat targetHeight = self.isExpanded ? MIN(self.items.count * 62.0, 310.0) : 0.0;
    self.drawerHeightConstraint.constant = targetHeight;
    if (self.isExpanded) self.drawerView.hidden = NO;
    [self.expandButton setImage:[UIImage systemImageNamed:(self.isExpanded ? @"chevron.up" : @"chevron.down")]
                       forState:UIControlStateNormal];

    void (^changes)(void) = ^{ [self.containerView.superview layoutIfNeeded]; };
    void (^done)(BOOL) = ^(BOOL finished) {
        if (!self.isExpanded) self.drawerView.hidden = YES;
    };
    if (animated) {
        [UIView animateWithDuration:0.28 animations:changes completion:done];
    } else {
        changes();
        done(YES);
    }
}

- (NSString*)formatDuration:(double)seconds {
    NSInteger s = MAX(1, (NSInteger)llround(seconds));
    if (s < 60) return [NSString stringWithFormat:@"~%lds", (long)s];
    NSInteger m = s / 60;
    NSInteger remS = s % 60;
    if (m < 60) return [NSString stringWithFormat:@"~%ldm %lds", (long)m, (long)remS];
    return [NSString stringWithFormat:@"~%ldh %ldm", (long)(m / 60), (long)(m % 60)];
}

- (void)refreshUIForced:(BOOL)forced {
    CFTimeInterval now = CACurrentMediaTime();
    if (!forced && (now - self.lastUIUpdateTime) < 0.25) return;
    self.lastUIUpdateTime = now;

    [self ensureUIInstalled];
    if (!self.containerView) return;

    NSInteger activeCount = 0, pausedCount = 0;
    double sumWritten = 0.0, sumTotal = 0.0;
    UIImage* firstThumb = nil;

    for (DouXDLItem* item in self.items) {
        if (!firstThumb && item.thumbnailImage) firstThumb = item.thumbnailImage;
        if (item.state == DouXDLStateDownloading || item.state == DouXDLStateSaving) {
            activeCount++;
            sumWritten += (double)item.bytesWritten;
            sumTotal += (double)MAX(item.totalBytesExpected, item.bytesWritten);
        } else if (item.state == DouXDLStatePaused) {
            pausedCount++;
        }
    }

    self.pillThumbView.image = firstThumb ?: [UIImage systemImageNamed:(activeCount > 0 ? @"arrow.down.circle.fill" : @"checkmark.circle.fill")];

    if (activeCount > 0) {
        self.wasDownloading = YES;
        [self.autoHideTimer invalidate];
        self.autoHideTimer = nil;

        if (self.lastSampleTime > 0.0) {
            double dt = now - self.lastSampleTime;
            double db = sumWritten - self.lastSampleBytes;
            if (dt >= 0.35 && db > 0.0) {
                double inst = db / dt;
                self.smoothedBytesPerSec = self.smoothedBytesPerSec <= 0.0 ? inst : (self.smoothedBytesPerSec * 0.75 + inst * 0.25);
                self.lastSampleTime = now;
                self.lastSampleBytes = sumWritten;
            } else if (sumWritten < self.lastSampleBytes) {
                self.lastSampleTime = now;
                self.lastSampleBytes = sumWritten;
                self.smoothedBytesPerSec = 0.0;
            }
        } else {
            self.lastSampleTime = now;
            self.lastSampleBytes = sumWritten;
        }

        double ratio = sumTotal > 0.0 ? MIN(1.0, MAX(0.0, sumWritten / sumTotal)) : 0.0;
        NSInteger pct = (NSInteger)llround(ratio * 100.0);
        NSString* wStr = [self.byteFormatter stringFromByteCount:(long long)sumWritten];
        NSString* tStr = sumTotal > 0.0 ? [self.byteFormatter stringFromByteCount:(long long)sumTotal] : @"…";
        NSString* etaStr = (self.smoothedBytesPerSec > 1024.0 && sumTotal > sumWritten)
            ? [NSString stringWithFormat:@" • %@", [self formatDuration:(sumTotal - sumWritten) / self.smoothedBytesPerSec]]
            : @"";

        self.pillTitleLabel.text = activeCount == 1
            ? [NSString stringWithFormat:@"TikTok HD (%ld%%)", (long)pct]
            : [NSString stringWithFormat:@"%ld vidéos HD (%ld%%)", (long)activeCount, (long)pct];
        self.pillDetailLabel.text = [NSString stringWithFormat:@"%@ / %@%@", wStr, tStr, etaStr];
        self.pillProgressView.hidden = NO;
        self.pillProgressView.progressTintColor = [UIColor systemOrangeColor];
        self.pillProgressView.progress = (float)ratio;
        self.pillThumbView.tintColor = [UIColor systemOrangeColor];
        [self showContainerVisible:YES];
    } else if (pausedCount > 0) {
        self.pillTitleLabel.text = [NSString stringWithFormat:@"%ld en pause", (long)pausedCount];
        self.pillDetailLabel.text = @"Appuie sur ⌄ pour reprendre";
        self.pillProgressView.hidden = YES;
        self.pillThumbView.tintColor = [UIColor systemYellowColor];
        [self showContainerVisible:YES];
    } else if (self.wasDownloading) {
        self.wasDownloading = NO;
        self.lastSampleTime = 0.0;
        self.lastSampleBytes = 0.0;
        self.smoothedBytesPerSec = 0.0;

        self.pillTitleLabel.text = @"Terminé ✓";
        self.pillDetailLabel.text = @"Enregistré dans « TikTok Downloads »";
        self.pillProgressView.hidden = NO;
        self.pillProgressView.progressTintColor = [UIColor systemGreenColor];
        self.pillProgressView.progress = 1.0f;
        self.pillThumbView.tintColor = [UIColor systemGreenColor];
        [self showContainerVisible:YES];

        if (!self.isExpanded) {
            [self.autoHideTimer invalidate];
            self.autoHideTimer = [NSTimer scheduledTimerWithTimeInterval:3.5 repeats:NO block:^(NSTimer* t) {
                if (!self.isExpanded) [self showContainerVisible:NO];
            }];
        }
    }

    if (self.isExpanded) {
        [self updateDrawerLayoutAnimated:NO];
        [self.tableView reloadData];
    }
}

- (void)showContainerVisible:(BOOL)visible {
    if (!self.containerView) return;
    CGFloat target = visible ? 1.0 : 0.0;
    if (fabs(self.containerView.alpha - target) < 0.01) return;
    [UIView animateWithDuration:0.25 animations:^{ self.containerView.alpha = target; }];
}

- (NSInteger)tableView:(UITableView*)tableView numberOfRowsInSection:(NSInteger)section {
    return self.items.count;
}

- (UITableViewCell*)tableView:(UITableView*)tableView cellForRowAtIndexPath:(NSIndexPath*)indexPath {
    DouXDLRowCell* cell = [tableView dequeueReusableCellWithIdentifier:@"DouXRow" forIndexPath:indexPath];
    DouXDLItem* item = self.items[indexPath.row];

    cell.thumbView.image = item.thumbnailImage ?: [UIImage systemImageNamed:@"film"];
    NSString* wStr = [self.byteFormatter stringFromByteCount:item.bytesWritten];
    NSString* tStr = item.totalBytesExpected > 0 ? [self.byteFormatter stringFromByteCount:item.totalBytesExpected] : @"…";
    float ratio = item.totalBytesExpected > 0 ? MIN(1.0f, MAX(0.0f, (float)item.bytesWritten / (float)item.totalBytesExpected)) : 0.0f;

    switch (item.state) {
        case DouXDLStateDownloading:
            cell.statusLabel.text = [NSString stringWithFormat:@"Téléchargement (%d%%)", (int)llround(ratio * 100.0f)];
            cell.sizeLabel.text = [NSString stringWithFormat:@"%@ / %@", wStr, tStr];
            cell.progressView.progressTintColor = [UIColor systemOrangeColor];
            cell.progressView.progress = ratio;
            cell.actionButton.hidden = NO;
            [cell.actionButton setImage:[UIImage systemImageNamed:@"pause.fill"] forState:UIControlStateNormal];
            break;
        case DouXDLStatePaused:
            cell.statusLabel.text = @"En pause";
            cell.sizeLabel.text = [NSString stringWithFormat:@"%@ / %@", wStr, tStr];
            cell.progressView.progressTintColor = [UIColor systemYellowColor];
            cell.progressView.progress = ratio;
            cell.actionButton.hidden = NO;
            [cell.actionButton setImage:[UIImage systemImageNamed:@"play.fill"] forState:UIControlStateNormal];
            break;
        case DouXDLStateSaving:
            cell.statusLabel.text = @"Enregistrement galerie…";
            cell.sizeLabel.text = tStr;
            cell.progressView.progressTintColor = [UIColor systemBlueColor];
            cell.progressView.progress = 1.0f;
            cell.actionButton.hidden = YES;
            break;
        case DouXDLStateCompleted:
            cell.statusLabel.text = @"Enregistré ✓";
            cell.sizeLabel.text = tStr;
            cell.progressView.progressTintColor = [UIColor systemGreenColor];
            cell.progressView.progress = 1.0f;
            cell.actionButton.hidden = YES;
            break;
        case DouXDLStateFailed:
            cell.statusLabel.text = @"Échec — réessayer";
            cell.sizeLabel.text = wStr;
            cell.progressView.progressTintColor = [UIColor systemRedColor];
            cell.progressView.progress = ratio;
            cell.actionButton.hidden = NO;
            [cell.actionButton setImage:[UIImage systemImageNamed:@"arrow.clockwise"] forState:UIControlStateNormal];
            break;
    }

    __weak typeof(self) weakSelf = self;
    cell.onActionTap = ^{ [weakSelf togglePauseForItem:item]; };
    return cell;
}

@end

#pragma mark - Per-Cell Video Download Button (Middle-Right, Zero Wrong Video)

static void DouXInstallQuickButtonOnCell(UIView* cell, id model) {
    if (!cell) return;
    if (model) {
        objc_setAssociatedObject(cell, kDouXQuickModelKey, model, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }

    // Hide default DouX top-right download button (tag 998) to avoid duplicate buttons
    UIView* oldBtn = [cell viewWithTag:998];
    if (oldBtn) oldBtn.hidden = YES;

    UIButton* btn = (UIButton*)[cell viewWithTag:kDouXQuickButtonTag];
    if (!btn) {
        btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.tag = kDouXQuickButtonTag;
        btn.translatesAutoresizingMaskIntoConstraints = NO;
        btn.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.65];
        btn.tintColor = [UIColor whiteColor];
        btn.layer.cornerRadius = 22.0;
        btn.layer.borderWidth = 0.5;
        btn.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.28].CGColor;
        UIImageSymbolConfiguration* cfg =
            [UIImageSymbolConfiguration configurationWithPointSize:19.0 weight:UIImageSymbolWeightSemibold];
        [btn setImage:[UIImage systemImageNamed:@"arrow.down.to.line" withConfiguration:cfg]
             forState:UIControlStateNormal];
        [btn addTarget:cell action:@selector(doux_quickDownloadTapped:) forControlEvents:UIControlEventTouchUpInside];
        [cell addSubview:btn];
        [NSLayoutConstraint activateConstraints:@[
            [btn.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor constant:-70.0],
            [btn.trailingAnchor constraintEqualToAnchor:cell.safeAreaLayoutGuide.trailingAnchor constant:-12.0],
            [btn.widthAnchor constraintEqualToConstant:44.0],
            [btn.heightAnchor constraintEqualToConstant:44.0],
        ]];
    }
    btn.hidden = NO;
    [cell bringSubviewToFront:btn];
}

static void DouXHandleQuickDownloadTap(UIView* cell, UIButton* sender) {
    [UIView animateWithDuration:0.12 animations:^{
        sender.transform = CGAffineTransformMakeScale(0.86, 0.86);
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:0.16 animations:^{
            sender.transform = CGAffineTransformIdentity;
        }];
    }];

    id model = objc_getAssociatedObject(cell, kDouXQuickModelKey);
    if (!model) {
        id vc = DouXSafeObj(cell, @selector(viewController));
        model = DouXSafeObj(vc, @selector(model));
    }
    if (!model) return;

    NSURL* videoURL = DouXBestQualityVideoURL(model);
    if (!videoURL) return;
    NSURL* thumbURL = DouXThumbnailURL(model);
    [[DouXQuickDownloadManager sharedManager] enqueueVideoURL:videoURL thumbnailURL:thumbURL];
}

%hook AWEFeedViewTemplateCell

- (void)configWithModel:(id)model {
    %orig;
    DouXInstallQuickButtonOnCell((UIView*)self, model);
}

- (void)configureWithModel:(id)model {
    %orig;
    DouXInstallQuickButtonOnCell((UIView*)self, model);
}

%new
- (void)doux_quickDownloadTapped:(UIButton*)sender {
    DouXHandleQuickDownloadTap((UIView*)self, sender);
}

%end

%hook AWEAwemeDetailTableViewCell

- (void)configWithModel:(id)model {
    %orig;
    DouXInstallQuickButtonOnCell((UIView*)self, model);
}

- (void)configureWithModel:(id)model {
    %orig;
    DouXInstallQuickButtonOnCell((UIView*)self, model);
}

%new
- (void)doux_quickDownloadTapped:(UIButton*)sender {
    DouXHandleQuickDownloadTap((UIView*)self, sender);
}

%end
