#import <LegacyComponents/LegacyComponents.h>
#import <LegacyComponents/TGMediaPickerGalleryVideoItemView.h>
#import <LegacyComponents/TGMediaEditingContext.h>

#import "LegacyComponentsInternal.h"
#import <LegacyComponents/TGFont.h>
#import <LegacyComponents/TGImageUtils.h>
#import <LegacyComponents/TGStringUtils.h>

#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>

#import <LegacyComponents/TGPhotoEditorUtils.h>
#import <LegacyComponents/TGObserverProxy.h>
#import <LegacyComponents/TGTimerTarget.h>
#import <LegacyComponents/TGMediaAssetImageSignals.h>
#import <LegacyComponents/TGMediaAsset.h>

#import <LegacyComponents/TGPhotoEditorInterfaceAssets.h>
#import <LegacyComponents/TGPhotoEditorAnimation.h>

#import <LegacyComponents/TGMediaPickerGalleryItem.h>
#import <LegacyComponents/TGMediaPickerGalleryVideoItem.h>

#import <LegacyComponents/TGCameraCapturedVideo.h>

#import <LegacyComponents/TGVideoEditAdjustments.h>
#import <LegacyComponents/TGPaintingData.h>

#import <LegacyComponents/TGImageView.h>
#import <LegacyComponents/TGModernButton.h>
#import <LegacyComponents/TGMessageImageViewOverlayView.h>
#import "TGMediaPickerGalleryVideoScrubber.h"
#import "TGMediaPickerScrubberHeaderView.h"

#import "TGPhotoEditorPreviewView.h"
#import "TGPhotoDrawingController.h"

#import <LegacyComponents/TGModernGalleryVideoView.h>
#import "TGModernGalleryVideoContentView.h"

#import <LegacyComponents/TGMenuView.h>

#import "PGPhotoEditor.h"
#import "TGPaintFaceDetector.h"

// JG round geometry. Rectangles are upright asset pixels, before user rotation and mirroring.
static CGRect JGRoundSquare(CGRect crop, CGSize size) {
    CGRect full = (CGRect){CGPointZero, size};
    if (CGRectIsEmpty(crop))
        crop = full;
    CGFloat side = MIN(MAX(16.0, MIN(crop.size.width, crop.size.height)), MIN(size.width, size.height));
    CGFloat x = MIN(size.width - side, MAX(0, CGRectGetMidX(crop) - side * 0.5));
    CGFloat y = MIN(size.height - side, MAX(0, CGRectGetMidY(crop) - side * 0.5));
    return CGRectMake(x, y, side, side);
}

// Pin the asset point under the pinch centroid. Input is in the unrotated
// player view's coordinates, so UIKit has already undone rotation and mirror.
static CGRect JGRoundMove(CGRect crop, CGSize size, CGFloat minimumSide, CGFloat factor, CGPoint focus, CGPoint delta) {
    if (!isfinite(factor) || factor <= 0 || !isfinite(focus.x) || !isfinite(focus.y) || !isfinite(delta.x) || !isfinite(delta.y))
        return crop;
    CGFloat old = crop.size.width;
    CGFloat side = MIN(MIN(size.width, size.height), MAX(minimumSide, old / factor));
    CGFloat x = crop.origin.x + focus.x * (old - side) - delta.x * old;
    CGFloat y = crop.origin.y + focus.y * (old - side) - delta.y * old;
    return CGRectMake(MIN(size.width - side, MAX(0, x)), MIN(size.height - side, MAX(0, y)), side, side);
}

typedef struct {
    CGRect bounds;
    CGFloat radius;
    CGPoint position;
    CGFloat scale;
} JGRoundLayout;

static JGRoundLayout JGRoundFrame(CGRect reference, CGSize fitted, CGSize viewport, bool sideways, CGRect crop) {
    CGFloat diameter = MIN(viewport.width, viewport.height);
    CGFloat ratio = diameter / crop.size.width;
    CGFloat width = sideways ? fitted.height : fitted.width;
    CGFloat height = sideways ? fitted.width : fitted.height;
    CGFloat nativeScale = fitted.width / (sideways ? reference.size.height : reference.size.width);
    // The container's local origin coincides with the top left of reference.
    CGPoint position = CGPointMake(width * 0.5 + (width * 0.5 / nativeScale + reference.origin.x - CGRectGetMidX(crop)) * ratio,
                                   height * 0.5 + (height * 0.5 / nativeScale + reference.origin.y - CGRectGetMidY(crop)) * ratio);
    return (JGRoundLayout){CGRectMake((fitted.width - diameter) * 0.5, (fitted.height - diameter) * 0.5, diameter, diameter),
                            diameter * 0.5, position, ratio / nativeScale};
}

static void JGRoundTimeRange(NSTimeInterval duration, NSTimeInterval position, NSTimeInterval *start, NSTimeInterval *end) {
    if (*end <= *start || *end > duration)
        *end = duration;
    if (*end - *start > 60.0) {
        if (position >= *start + 60.0 && position <= *end)
            *start = MIN(*end - 60.0, position - 30.0);
        *end = *start + 60.0;
    }
}
// End JG round geometry.

static void JGRoundAnimate(CALayer *layer, NSString *path, id from) {
    CABasicAnimation *animation = [CABasicAnimation animationWithKeyPath:path];
    animation.fromValue = from;
    animation.toValue = [layer valueForKeyPath:path];
    animation.duration = 0.3;
    animation.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [layer addAnimation:animation forKey:[@"jg.round." stringByAppendingString:path]];
}

@interface TGMediaPickerGalleryVideoItemView() <TGMediaPickerGalleryVideoScrubberDataSource, TGMediaPickerGalleryVideoScrubberDelegate, UIGestureRecognizerDelegate>
{
    UIPanGestureRecognizer *_jgPan;
    UIPinchGestureRecognizer *_jgPinch;
    UITapGestureRecognizer *_jgReset;
    CGRect _jgReference;
    CGRect _jgCrop;
    CGSize _jgFitted;
    bool _jgSideways;
    bool _jgTracking;
    bool _jgRound;
    bool _jgCommitting;
    TGMediaPickerGalleryFetchResultItem *_fetchItem;
    
    UIView *_containerView;
    TGModernGalleryVideoContentView *_videoContentView;
    UIView *_playerWrapperView;
    UIView *_playerView;
    UIView *_playerContainerView;
    UIView *_curtainView;
    
    MPVolumeView *_volumeOverlayFixView;
    
    TGMenuContainerView *_tooltipContainerView;
    
    UITapGestureRecognizer *_tapGestureRecognizer;
    
    TGModernButton *_actionButton;
    TGMessageImageViewOverlayView *_progressView;
    bool _progressVisible;
    void (^_currentAvailabilityObserver)(bool);
    
    UIView *_headerView;
    UIView *_scrubberPanelView;
    TGMediaPickerGalleryVideoScrubber *_scrubberView;
    
    TGMediaPickerGalleryVideoScrubber *_coverScrubberView;
    
    bool _wasPlayingBeforeScrubbing;
    bool _appeared;
    bool _scrubbingPanelPresented;
    bool _scrubbingPanelLocked;
    bool _shouldResetScrubber;
    NSArray *_cachedThumbnails;
    UIImage *_immediateThumbnail;
    
    UILabel *_fileInfoLabel;
    
    TGPhotoEditorPreviewView *_videoView;
    PGPhotoEditor *_photoEditor;
    
    UIImageView *_paintingImageView;
    UIView *_contentView;
    UIView *_contentWrapperView;
    UIView<TGPhotoDrawingEntitiesView> *_entitiesView;
    
    NSTimer *_positionTimer;
    TGObserverProxy *_didPlayToEndObserver;
    
    CGSize _videoDimensions;
    NSTimeInterval _videoDuration;
    
    UIImage *_lastRenderedScreenImage;
    
    SVariable *_videoDurationVar;
    SMetaDisposable *_videoDurationDisposable;
    SMetaDisposable *_playerItemDisposable;
    SMetaDisposable *_thumbnailsDisposable;
    SMetaDisposable *_adjustmentsDisposable;
    SMetaDisposable *_attributesDisposable;
    SMetaDisposable *_downloadDisposable;
    SMetaDisposable *_facesDisposable;
    SMetaDisposable *_currentAudioSession;
    
    SVariable *_editableItemVariable;
    
    UIEdgeInsets _safeAreaInset;
    
    bool _requestingThumbnails;
    bool _downloadRequired;
    bool _downloading;
    bool _downloaded;
    
    bool _sendAsGif;
    bool _autoplayed;
    
    CMTime _chaseTime;
    bool _chasingTime;
    
    bool _isCoverEditing;
}

@property (nonatomic, strong) TGMediaPickerGalleryVideoItem *item;

@end

@implementation TGMediaPickerGalleryVideoItemView

@dynamic item;

- (instancetype)initWithFrame:(CGRect)frame
{
    self = [super initWithFrame:frame];
    if (self != nil)
    {
        _chaseTime = kCMTimeInvalid;
        
        _currentAudioSession = [[SMetaDisposable alloc] init];
        _playerItemDisposable = [[SMetaDisposable alloc] init];
        _facesDisposable = [[SMetaDisposable alloc] init];
        
        _thumbnailsDisposable = [[SMetaDisposable alloc] init];
        
        _videoDurationVar = [[SVariable alloc] init];
        _videoDurationDisposable = [[SMetaDisposable alloc] init];
        
        _adjustmentsDisposable = [[SMetaDisposable alloc] init];
                
        _editableItemVariable = [[SVariable alloc] init];
        
        _containerView = [[UIView alloc] initWithFrame:self.bounds];
        _containerView.clipsToBounds = true;
        [self addSubview:_containerView];
        
        _videoContentView = [[TGModernGalleryVideoContentView alloc] init];
        [_containerView addSubview:_videoContentView];
        
        _playerWrapperView = [[UIView alloc] init];
        [_videoContentView addSubview:_playerWrapperView];
        
        _playerView = [[UIView alloc] init];
        _playerView.clipsToBounds = true;
        [_playerWrapperView addSubview:_playerView];
        
        _playerContainerView = [[UIView alloc] init];
        [_playerView addSubview:_playerContainerView];
        
        _imageView = [[TGModernGalleryImageItemImageView alloc] init];
        [_playerContainerView addSubview:_imageView];
        
        _paintingImageView = [[UIImageView alloc] init];
        [_playerContainerView addSubview:_paintingImageView];
        
        _contentView = [[UIView alloc] init];
        [_playerContainerView addSubview:_contentView];
        
        _contentWrapperView = [[UIView alloc] init];
        [_contentView addSubview:_contentWrapperView];
                
        _curtainView = [[UIView alloc] init];
        _curtainView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _curtainView.backgroundColor = [UIColor blackColor];
        _curtainView.hidden = true;
        [_videoContentView addSubview:_curtainView];
        
        _actionButton = [[TGModernButton alloc] initWithFrame:CGRectMake(0, 0, 60, 60)];
        _actionButton.modernHighlight = true;
        
        CGFloat circleDiameter = 60.0f;
        static UIImage *highlightImage = nil;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^
        {
            UIGraphicsBeginImageContextWithOptions(CGSizeMake(circleDiameter, circleDiameter), false, 0.0f);
            CGContextRef context = UIGraphicsGetCurrentContext();
            CGContextSetFillColorWithColor(context, UIColorRGBA(0x000000, 0.4f).CGColor);
            CGContextFillEllipseInRect(context, CGRectMake(0.0f, 0.0f, circleDiameter, circleDiameter));
            highlightImage = UIGraphicsGetImageFromCurrentImageContext();
            UIGraphicsEndImageContext();
        });
        
        _actionButton.highlightImage = highlightImage;
        
        _progressView = [[TGMessageImageViewOverlayView alloc] initWithFrame:CGRectMake(0, 0, 60, 60)];
        [_progressView setRadius:60.0];
        _progressView.userInteractionEnabled = false;
        [_progressView setPlay];
        [_actionButton addSubview:_progressView];
        
        [_actionButton addTarget:self action:@selector(playPressed) forControlEvents:UIControlEventTouchUpInside];
        
        _videoContentView.button = _actionButton;
        [_videoContentView addSubview:_actionButton];
        
        TGMediaPickerScrubberHeaderView *headerView = [[TGMediaPickerScrubberHeaderView alloc] initWithFrame:CGRectMake(0, 0, frame.size.width, 44)];
        _headerView = headerView;
        _headerView.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        
        _scrubberPanelView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, _headerView.frame.size.width, 64)];
        _scrubberPanelView.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        headerView.panelView = _scrubberPanelView;
        [_headerView addSubview:_scrubberPanelView];
        
        UIView *scrubberBackgroundView = [[UIView alloc] initWithFrame:CGRectMake(0.0f, 0.0f, _headerView.frame.size.width, 64.0f)];
        scrubberBackgroundView.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        //scrubberBackgroundView.backgroundColor = [TGPhotoEditorInterfaceAssets toolbarTransparentBackgroundColor];
        [_scrubberPanelView addSubview:scrubberBackgroundView];
        
        _scrubberView = [[TGMediaPickerGalleryVideoScrubber alloc] initWithFrame:CGRectMake(0.0f, _headerView.frame.size.height - 44.0f, _headerView.frame.size.width, 68.0f) cover:false];
        _scrubberView.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        _scrubberView.dataSource = self;
        _scrubberView.delegate = self;
        headerView.scrubberView = _scrubberView;
        [_scrubberPanelView addSubview:_scrubberView];
        
        _coverScrubberView = [[TGMediaPickerGalleryVideoScrubber alloc] initWithFrame:CGRectMake(0.0f, _headerView.frame.size.height - 44.0f, _headerView.frame.size.width, 68.0f) cover:true];
        _coverScrubberView.alpha = 0.0;
        _coverScrubberView.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        _coverScrubberView.dataSource = self;
        _coverScrubberView.delegate = self;
        headerView.coverScrubberView = _coverScrubberView;
        [_scrubberPanelView addSubview:_coverScrubberView];
        
        _fileInfoLabel = [[UILabel alloc] initWithFrame:CGRectMake(0, 10.0f, _scrubberPanelView.frame.size.width, 21)];
        _fileInfoLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        _fileInfoLabel.backgroundColor = [UIColor clearColor];
        _fileInfoLabel.font = TGSystemFontOfSize(13.0f);
        _fileInfoLabel.textAlignment = NSTextAlignmentCenter;
        _fileInfoLabel.textColor = [UIColor whiteColor];
        
        _tapGestureRecognizer = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(singleTap)];
        [_videoContentView addGestureRecognizer:_tapGestureRecognizer];
    }
    return self;
}

- (void)dealloc
{
    [_videoDurationDisposable dispose];
    [_playerItemDisposable dispose];
    [_adjustmentsDisposable dispose];
    [_thumbnailsDisposable dispose];
    [_attributesDisposable dispose];
    [_downloadDisposable dispose];
    [_facesDisposable dispose];
    [self stopPlayer];
    
    [self releaseVolumeOverlay];
}

- (void)setSafeAreaInset:(UIEdgeInsets)safeAreaInset
{
    _safeAreaInset = safeAreaInset;
    [(TGMediaPickerScrubberHeaderView *)_headerView setSafeAreaInset:safeAreaInset];
}

- (void)inhibitVolumeOverlay
{
    if (_volumeOverlayFixView != nil)
        return;
    
    UIWindow *keyWindow = self.window;
    UIView *rootView = keyWindow.rootViewController.view;
    
    if (iosMajorVersion() < 13) {
        _volumeOverlayFixView = [[MPVolumeView alloc] initWithFrame:CGRectMake(10000, 10000, 20, 20)];
        [rootView addSubview:_volumeOverlayFixView];
    }
}

- (void)releaseVolumeOverlay
{
    if (_volumeOverlayFixView == nil)
        return;
    
    [_volumeOverlayFixView removeFromSuperview];
    _volumeOverlayFixView = nil;
}

- (void)prepareForRecycle
{
    [self jgResetRoundView];
    [super prepareForRecycle];
    _playerWrapperView.layer.mask = nil;
    
    [_videoDurationVar set:[SSignal single:nil]];
    [_videoDurationDisposable setDisposable:nil];
    
    [self _playerCleanup];
    self.isPlaying = false;
    
    _appeared = false;
    [self setScrubbingPanelApperanceLocked:false];
    
    [_positionTimer invalidate];
    _positionTimer = nil;
    
    _lastRenderedScreenImage = nil;
    
    _downloaded = false;    
    _downloading = false;
    _downloadRequired = false;
    [_downloadDisposable setDisposable:nil];
    
    [self releaseVolumeOverlay];
}

+ (NSString *)_stringForDimensions:(CGSize)dimensions
{
    CGFloat longSide = MIN(dimensions.width, dimensions.height);
    if (longSide == 1080)
        return @"1080p";
    else if (longSide == 720)
        return @"720p";
    else if (longSide == 480)
        return @"480p";
    else if (longSide == 360)
        return @"360p";
    else if (longSide == 240)
        return @"240p";
    else if (longSide == 144)
        return @"144p";
    
    return [NSString stringWithFormat:@"%dx%d", (int)dimensions.width, (int)dimensions.height];
}

- (void)_setDownloadRequired
{
    _downloadRequired = true;
    [_progressView setDownload];
    
    _downloaded = false;
    if (_currentAvailabilityObserver != nil)
        _currentAvailabilityObserver(false);
}

- (void)_download
{
    if (_downloading)
        return;
    
    _downloading = true;
    
    if (_downloadDisposable == nil)
        _downloadDisposable = [[SMetaDisposable alloc] init];
    
    [self setProgressVisible:true value:0.027 animated:true];
    
    __weak TGMediaPickerGalleryVideoItemView *weakSelf = self;
    [_downloadDisposable setDisposable:[[[TGMediaAssetImageSignals avAssetForVideoAsset:(TGMediaAsset *)self.item.asset allowNetworkAccess:true] deliverOn:[SQueue mainQueue]] startStrictWithNext:^(id next)
    {
        __strong TGMediaPickerGalleryVideoItemView *strongSelf = weakSelf;
        if (strongSelf == nil)
            return;
        
        if ([next isKindOfClass:[NSNumber class]])
        {
            CGFloat value = [next doubleValue];
            [strongSelf setProgressVisible:value < 1.0f - FLT_EPSILON value:value animated:true];
        }
    } completed:^
    {
        __strong TGMediaPickerGalleryVideoItemView *strongSelf = weakSelf;
        if (strongSelf == nil)
            return;
        
        [strongSelf setItem:strongSelf.item];
        [strongSelf->_progressView setPlay];
        strongSelf->_progressView.alpha = 1.0;
        
        strongSelf->_downloading = false;
        strongSelf->_downloaded = true;
        if (strongSelf->_currentAvailabilityObserver != nil)
            strongSelf->_currentAvailabilityObserver(true);
    } file:__FILE_NAME__ line:__LINE__]];
}

- (id<TGModernGalleryItem>)item {
    if (_fetchItem != nil) {
        return _fetchItem;
    } else {
        return _item;
    }
}

- (void)setItem:(TGMediaPickerGalleryVideoItem *)item synchronously:(bool)synchronously
{
    TGMediaPickerGalleryFetchResultItem *fetchItem;
    if ([item isKindOfClass:[TGMediaPickerGalleryFetchResultItem class]]) {
        fetchItem = (TGMediaPickerGalleryFetchResultItem *)item;
        item = (TGMediaPickerGalleryVideoItem *)[fetchItem backingItem];
    }
    
    bool itemChanged = ![item isEqual:self.item];
    bool itemIdChanged = item.uniqueId != self.item.uniqueId;
    
    if (itemChanged)
        [self jgResetRoundView];
    _fetchItem = fetchItem;
    
    [super setItem:item synchronously:synchronously];
    
    if (itemIdChanged) {
        _immediateThumbnail = item.immediateThumbnailImage;
    }
    
    if (itemChanged) {
        _playerWrapperView.layer.mask = nil;
        [self _playerCleanup];
    }
    
    _scrubberView.allowsTrimming = false;
    _coverScrubberView.allowsTrimming = false;
    _videoDimensions = item.dimensions;
    
    if (_entitiesView == nil) {
        CGSize maxSize = CGSizeMake(1920.0, 1920.0);
        _entitiesView = [item.stickersContext drawingEntitiesViewWithSize:TGFitSize(item.dimensions, maxSize)];
        _entitiesView.hidden = true;
        _entitiesView.userInteractionEnabled = false;
        [_contentWrapperView addSubview:_entitiesView];
    }
        
    __weak TGMediaPickerGalleryVideoItemView *weakSelf = self;
    [_videoDurationVar set:[[[item.durationSignal deliverOn:[SQueue mainQueue]] catch:^SSignal *(__unused id error)
    {
        __strong TGMediaPickerGalleryVideoItemView *strongSelf = weakSelf;
        if (strongSelf != nil && [error isKindOfClass:[NSNumber class]])
            [strongSelf _setDownloadRequired];
        
        return nil;
    }] onNext:^(__unused id next)
    {
        __strong TGMediaPickerGalleryVideoItemView *strongSelf = weakSelf;
        if (strongSelf != nil)
        {
            strongSelf->_downloaded = true;
            if (strongSelf->_currentAvailabilityObserver != nil)
                strongSelf->_currentAvailabilityObserver(true);
        }
    }]];
    
    SSignal *imageSignal = nil;
    if (item.asset != nil)
    {
        SSignal *assetSignal = [SSignal single:nil];
        if ([item.asset isKindOfClass:[TGMediaAsset class]])
        {
            assetSignal = [TGMediaAssetImageSignals imageForAsset:(TGMediaAsset *)item.asset imageType:(item.immediateThumbnailImage != nil) ? TGMediaAssetImageTypeScreen : TGMediaAssetImageTypeFastScreen size:CGSizeMake(1280, 1280)];
        }
        else
        {
            assetSignal = [item.asset screenImageSignal:0.0];
        }
        
        imageSignal = assetSignal;
        if (item.editingContext != nil)
        {
            imageSignal = [[item.editingContext imageSignalForItem:item.editableMediaItem] mapToSignal:^SSignal *(id result)
            {
                if (result != nil)
                    return [SSignal single:result];
                else
                    return assetSignal;
            }];
        }
    }
    
    if (item.immediateThumbnailImage != nil)
    {
        SSignal *immediateSignal = [SSignal single:item.immediateThumbnailImage];
        imageSignal = imageSignal != nil ? [immediateSignal then:imageSignal] : immediateSignal;
        item.immediateThumbnailImage = nil;
    }
    
    [self.imageView setSignal:imageSignal];
    
    [_editableItemVariable set:[SSignal single:[self editableMediaItem]]];
    
    if (item.editingContext != nil)
    {
        SSignal *adjustmentsSignal = [[self editableItemSignal] mapToSignal:^SSignal *(id<TGMediaEditableItem> editableItem) {
            return [item.editingContext adjustmentsSignalForItem:editableItem];
        }];
        [_adjustmentsDisposable setDisposable:[[adjustmentsSignal deliverOn:[SQueue mainQueue]] startStrictWithNext:^(id<TGMediaEditAdjustments> adjustments)
        {
            __strong TGMediaPickerGalleryVideoItemView *strongSelf = weakSelf;
            if (strongSelf == nil)
                return;
            
            if (strongSelf->_jgCommitting)
                return;
            strongSelf->_scrubberView.maximumLength = [adjustments isKindOfClass:[TGVideoEditAdjustments class]] && ((TGVideoEditAdjustments *)adjustments).preset == TGMediaVideoConversionPresetVideoMessage ? 60.0 : 0;
            [strongSelf _layoutPlayerView];
            strongSelf->_paintingImageView.image = adjustments.paintingData.image;
            
            id<TGMediaEditAdjustments> baseAdjustments = [strongSelf.item.editingContext adjustmentsForItem:strongSelf.item.editableMediaItem];
            strongSelf->_sendAsGif = baseAdjustments.sendAsGif;
            [strongSelf _mutePlayer:baseAdjustments.sendAsGif];
            
            if (baseAdjustments.sendAsGif)
                [strongSelf setPlayButtonHidden:true animated:false];
            
            [strongSelf->_entitiesView setupWithEntitiesData:adjustments.paintingData.entitiesData];
            [strongSelf->_entitiesView updateVisibility:strongSelf.isPlaying];
            [strongSelf->_photoEditor importAdjustments:adjustments];
            
            if (!strongSelf.isPlaying) {
                [strongSelf->_photoEditor reprocess];
            }
        } file:__FILE_NAME__ line:__LINE__]];
    }
    else
    {
        _sendAsGif = false;
        [self _layoutPlayerView];
    }
    
    if (!item.asFile)
        return;
    
    if (_attributesDisposable == nil)
        _attributesDisposable = [[SMetaDisposable alloc] init];
    
    TGMediaAsset *asset = item.asset;
    if ([asset isKindOfClass:[TGCameraCapturedVideo class]]) {
        asset = [(TGCameraCapturedVideo *)asset originalAsset];
    }
    
    _fileInfoLabel.text = nil;
    [_attributesDisposable setDisposable:[[[TGMediaAssetImageSignals fileAttributesForAsset:asset] deliverOn:[SQueue mainQueue]] startStrictWithNext:^(TGMediaAssetImageFileAttributes *next)
    {
        __strong TGMediaPickerGalleryVideoItemView *strongSelf = weakSelf;
        if (strongSelf == nil)
            return;
        
        NSMutableArray *components = [[NSMutableArray alloc] init];
        if (next.fileName.length > 0)
            [components addObject:next.fileName.pathExtension.uppercaseString];
        if (next.fileSize > 0)
            [components addObject:[TGStringUtils stringForFileSize:next.fileSize precision:2]];
        [components addObject:[TGMediaPickerGalleryVideoItemView _stringForDimensions:next.dimensions]];
        
        strongSelf->_fileInfoLabel.text = [components componentsJoinedByString:@" • "];
    } file:__FILE_NAME__ line:__LINE__]];
}

- (void)setIsCurrent:(bool)isCurrent
{
    if (_sendAsGif)
    {
        if (isCurrent)
        {
            if (!_autoplayed  && !self.isPlaying)
            {
                _autoplayed = true;
                [self play];
            }
        }
        else
        {
            _autoplayed = false;
        }
    }
    
    if (!isCurrent)
        [self releaseVolumeOverlay];
    
    if (!isCurrent || _scrubbingPanelPresented || _requestingThumbnails)
        return;
    
    __weak TGMediaPickerGalleryVideoItemView *weakSelf = self;
    void (^block)(void) = ^
    {
        [_videoDurationDisposable setDisposable:[[_videoDurationVar.signal deliverOn:[SQueue mainQueue]] startStrictWithNext:^(NSNumber *next)
        {
            __strong TGMediaPickerGalleryVideoItemView *strongSelf = weakSelf;
            if (strongSelf == nil || next == nil)
                return;
            
            TGMediaPickerGalleryVideoItem *item = strongSelf.item;
            NSTimeInterval videoDuration = next.doubleValue;
            strongSelf->_videoDuration = videoDuration;
            
            strongSelf->_scrubberView.allowsTrimming = (!item.asFile && ((item.asset != nil && ![strongSelf itemIsHighFramerateVideo])) && videoDuration >= TGVideoEditMinimumTrimmableDuration);
            
            TGVideoEditAdjustments *adjustments = (TGVideoEditAdjustments *)[item.editingContext adjustmentsForItem:item.editableMediaItem];
            if (adjustments != nil && fabs(adjustments.trimEndValue - adjustments.trimStartValue) > DBL_EPSILON)
            {
                strongSelf->_scrubberView.trimStartValue = adjustments.trimStartValue;
                strongSelf->_scrubberView.trimEndValue = adjustments.trimEndValue;
                strongSelf->_scrubberView.value = adjustments.trimStartValue;
                
                strongSelf->_coverScrubberView.trimStartValue = adjustments.trimStartValue;
                strongSelf->_coverScrubberView.trimEndValue = adjustments.trimEndValue;
                strongSelf->_coverScrubberView.value = adjustments.trimStartValue;
                [strongSelf->_coverScrubberView _layoutTrimCurtainViews];
                
                [strongSelf->_scrubberView setTrimApplied:(adjustments.trimStartValue > 0 || adjustments.trimEndValue < videoDuration)];
                strongSelf->_shouldResetScrubber = false;
            }
            else
            {
                strongSelf->_scrubberView.trimStartValue = 0;
                strongSelf->_scrubberView.trimEndValue = videoDuration;
                
                strongSelf->_coverScrubberView.trimStartValue = 0;
                strongSelf->_coverScrubberView.trimEndValue = videoDuration;
                
                [strongSelf->_scrubberView setTrimApplied:false];
                strongSelf->_shouldResetScrubber = true;
            }
            
            [strongSelf->_scrubberView reloadData];
            [strongSelf->_coverScrubberView reloadData];
             
            if (!strongSelf->_appeared)
            {
                [strongSelf->_scrubberView resetToStart];
                [strongSelf->_coverScrubberView resetToStart];
                strongSelf->_appeared = true;
            }
        } file:__FILE_NAME__ line:__LINE__]];
    };
    
    if (_scrubberView.frame.size.width < FLT_EPSILON)
        TGDispatchAfter(0.05, dispatch_get_main_queue(), block);
    else
        block();
}

- (void)presentScrubbingPanelAfterReload:(bool)afterReload
{
    if (![self usePhotoBehavior])
    {
        if (afterReload) {
            _cachedThumbnails = nil;
            [_scrubberView reloadData];
            [_coverScrubberView reloadData];
        }
        else {
            [self setScrubbingPanelHidden:false animated:true];
        }
    }
}

- (void)setScrubbingPanelApperanceLocked:(bool)locked
{
    _scrubbingPanelLocked = locked;
}

- (void)setScrubbingPanelHidden:(bool)hidden animated:(bool)animated
{
    if (_scrubbingPanelLocked)
        return;
    
    if (hidden)
    {
        if (!_scrubbingPanelPresented) {
            [_scrubberView ignoreThumbnails];
            [_coverScrubberView ignoreThumbnails];
        }
        
        _scrubbingPanelPresented = false;
        
        void (^changeBlock)(void) = ^
        {
            _scrubberPanelView.alpha = 0.0f;
        };
        void (^completionBlock)(BOOL) = ^(BOOL finished)
        {
        };
        
        if (animated)
        {
            [UIView animateWithDuration:0.2f delay:0.0f options:UIViewAnimationOptionCurveLinear animations:changeBlock completion:completionBlock];
        }
        else
        {
            changeBlock();
            completionBlock(true);
        }
    }
    else
    {
        if (_scrubbingPanelPresented)
            return;
        
        _scrubbingPanelPresented = true;

        [_scrubberPanelView layoutSubviews];
        [_scrubberView layoutSubviews];
        [_coverScrubberView layoutSubviews];
        
        void (^changeBlock)(void) = ^
        {
            _scrubberPanelView.alpha = 1.0f;
        };
        
        if (animated)
            [UIView animateWithDuration:0.2f delay:0.0f options:UIViewAnimationOptionCurveLinear animations:changeBlock completion:nil];
        else
            changeBlock();
    }
}

- (void)prepareForEditing
{
    [self jgCommitRoundCrop];
    [self jgStopRoundAnimations];
    [self setScrubbingPanelHidden:true animated:true];
    [self setScrubbingPanelApperanceLocked:true];
    [self setPlayButtonHidden:true animated:true];
    [self stop];
}

- (bool)usePhotoBehavior
{
    TGVideoEditAdjustments *adjustments = (TGVideoEditAdjustments *)[self.item.editingContext adjustmentsForItem:self.item.editableMediaItem];
    if (![self itemIsLivePhoto] || adjustments.sendAsGif)
        return false;
    
    return true;
}

- (bool)itemIsLivePhoto
{
    if ([self.item.asset isKindOfClass:[TGMediaAsset class]])
        return ((TGMediaAsset *)self.item.asset).subtypes & TGMediaAssetSubtypePhotoLive;
    
    return false;
}

- (bool)itemIsHighFramerateVideo
{
    if ([self.item.asset isKindOfClass:[TGMediaAsset class]])
        return ((TGMediaAsset *)self.item.asset).subtypes & TGMediaAssetSubtypeVideoHighFrameRate;
    
    return false;
}

- (void)returnFromEditing
{
    if (![self usePhotoBehavior])
        [self setPlayButtonHidden:false animated:true];
}

- (void)prepareForCoverEditing
{
    [self jgCommitRoundCrop];
    [self jgStopRoundAnimations];
    _isCoverEditing = true;
    [self setPlayButtonHidden:true animated:true];
    [self stop];
    
    NSNumber *savedPosition = [self.item.editingContext coverPositionForItem:self.item.editableMediaItem];
    if (savedPosition != nil) {
        [self _seekToPosition:savedPosition.doubleValue manual:false];
        [_scrubberView setValue:savedPosition.doubleValue resetPosition:true];
        [_coverScrubberView setValue:savedPosition.doubleValue resetPosition:true];
    }
}

- (void)returnFromCoverEditing
{
    _isCoverEditing = false;
    if (![self usePhotoBehavior])
        [self setPlayButtonHidden:false animated:true];
}

- (void)setFrame:(CGRect)frame
{
    bool frameChanged = !CGRectEqualToRect(frame, self.frame);
    
    if (frameChanged && _jgRound) {
        [self jgCommitRoundCrop];
        [self jgStopRoundAnimations];
    }
    [super setFrame:frame];
    
    if (_appeared && frameChanged)
    {
        [_scrubberView resetThumbnails];
        [_coverScrubberView resetThumbnails];
        
        [_scrubberPanelView setNeedsLayout];
        [_scrubberPanelView layoutIfNeeded];
        
        dispatch_async(dispatch_get_main_queue(), ^
        {
            [_scrubberView reloadThumbnails];
            [_coverScrubberView reloadThumbnails];
            [_scrubberPanelView layoutSubviews];
        });
    }
    
    if (_containerView == nil)
        return;
    
    if (self.bounds.size.width > self.bounds.size.height)
        _containerView.frame = self.bounds;
    else
        _containerView.frame = CGRectMake(0, 0, self.bounds.size.width, self.bounds.size.height);
    
    [self _layoutPlayerView];
    
    _videoContentView.frame = (CGRect){CGPointZero, _containerView.frame.size};
    
    if (_tooltipContainerView != nil && frame.size.width > frame.size.height)
    {
        [_tooltipContainerView removeFromSuperview];
        _tooltipContainerView = nil;
    }
        
}

- (void)_layoutPlayerView
{
    [_playerView pop_removeAllAnimations];
    
    TGVideoEditAdjustments *adjustments = (TGVideoEditAdjustments *)[self.item.editingContext adjustmentsForItem:self.item.editableMediaItem];
    CGSize videoFrameSize = _videoDimensions;
    CGRect cropRect = CGRectMake(0, 0, videoFrameSize.width, videoFrameSize.height);
    UIImageOrientation orientation = UIImageOrientationUp;
    bool mirrored = false;
    if (adjustments != nil)
    {
        videoFrameSize = adjustments.cropRect.size;
        cropRect = adjustments.cropRect;
        orientation = adjustments.cropOrientation;
        mirrored = adjustments.cropMirrored;
    }
    
    bool round = adjustments.preset == TGMediaVideoConversionPresetVideoMessage;
    if (round) {
        if (!_jgTracking)
            _jgCrop = JGRoundSquare(cropRect, _videoDimensions);
        cropRect = [self.item.editingContext jgOriginalCropForItem:self.item.editableMediaItem];
        if (CGRectIsEmpty(cropRect))
            cropRect = (CGRect){CGPointZero, _videoDimensions};
        videoFrameSize = cropRect.size;
    }
    [self _layoutPlayerViewWithCropRect:cropRect videoFrameSize:videoFrameSize orientation:orientation mirrored:mirrored roundVideo:round];
}

- (void)_layoutPlayerViewWithCropRect:(CGRect)cropRect videoFrameSize:(CGSize)videoFrameSize orientation:(UIImageOrientation)orientation mirrored:(bool)mirrored roundVideo:(bool)roundVideo
{
    // Keep the native gallery layout as the reference for the whole stack.
    // Only the outer clip and one uniform content transform change during a gesture.
    if (_jgRound != roundVideo)
        [self jgSetRoundEnabled:roundVideo];
    if (_jgPan != nil) {
        _playerContainerView.transform = CGAffineTransformIdentity;
        _playerWrapperView.bounds = (CGRect){CGPointZero, _playerWrapperView.bounds.size};
        _playerWrapperView.layer.cornerRadius = 0;
        _playerWrapperView.clipsToBounds = true;
        _playerView.clipsToBounds = false;
    }
    CGAffineTransform transform = CGAffineTransformMakeRotation(TGRotationForOrientation(orientation));
    if (mirrored)
        transform = CGAffineTransformScale(transform, -1.0f, 1.0f);
    _playerView.transform = transform;
    
    if (orientation == UIImageOrientationLeft || orientation == UIImageOrientationRight)
        videoFrameSize = CGSizeMake(videoFrameSize.height, videoFrameSize.width);
    
    if (CGSizeEqualToSize(videoFrameSize, CGSizeZero))
        return;
    
    CGSize fittedVideoSize = TGScaleToSize(videoFrameSize, self.frame.size);
    _playerWrapperView.frame = CGRectMake((_containerView.frame.size.width - fittedVideoSize.width) / 2, (_containerView.frame.size.height - fittedVideoSize.height) / 2, fittedVideoSize.width, fittedVideoSize.height);
    _playerView.frame = _playerWrapperView.bounds;
    _playerContainerView.frame = _playerView.bounds;
    CGFloat ratio = fittedVideoSize.width / videoFrameSize.width;
    _imageView.frame = CGRectMake(-cropRect.origin.x * ratio, -cropRect.origin.y * ratio, _videoDimensions.width * ratio, _videoDimensions.height * ratio);
    _paintingImageView.frame = _imageView.frame;
    _videoView.frame = _imageView.frame;
    
    CGSize originalSize = self.item.asset.originalSize;
    
    CGSize rotatedCropSize = cropRect.size;
    if (orientation == UIImageOrientationLeft || orientation == UIImageOrientationRight)
        rotatedCropSize = CGSizeMake(rotatedCropSize.height, rotatedCropSize.width);
    
    CGAffineTransform rotationTransform = CGAffineTransformMakeRotation(TGRotationForOrientation(orientation));
    _contentView.transform = rotationTransform;
    _contentView.frame = _imageView.frame;
    
    CGSize fittedContentSize = [TGPhotoDrawingController fittedContentSize:cropRect orientation:orientation originalSize:originalSize];
    _contentWrapperView.frame = CGRectMake(0.0f, 0.0f, fittedContentSize.width, fittedContentSize.height);
    
    CGFloat contentScale = ratio;
    _contentWrapperView.transform = CGAffineTransformMakeScale(contentScale, contentScale);
    _contentWrapperView.frame = CGRectMake(0.0f, 0.0f, _contentView.bounds.size.width, _contentView.bounds.size.height);
    
    CGRect rect = [TGPhotoDrawingController fittedCropRect:cropRect originalSize:originalSize keepOriginalSize:true];
    _entitiesView.bounds = CGRectMake(0, 0, rect.size.width, rect.size.height);
    _entitiesView.center = CGPointMake(_contentWrapperView.bounds.size.width / 2.0, _contentWrapperView.bounds.size.height / 2.0);
    CGFloat entitiesScale = _contentWrapperView.bounds.size.width / rect.size.width;
    _entitiesView.transform = CGAffineTransformMakeScale(entitiesScale, entitiesScale);
    
    CGSize fittedOriginalSize = TGScaleToSize(originalSize, [TGPhotoDrawingController maximumPaintingSize]);
    CGSize rotatedSize = TGRotatedContentSize(fittedOriginalSize, 0.0);
    __unused CGPoint centerPoint = CGPointMake(rotatedSize.width / 2.0f, rotatedSize.height / 2.0f);

    if (roundVideo && MIN(fittedVideoSize.width, fittedVideoSize.height) > 0) {
        _jgReference = cropRect;
        _jgFitted = fittedVideoSize;
        _jgSideways = orientation == UIImageOrientationLeft || orientation == UIImageOrientationRight;
        [self jgApplyRoundCrop];
    }
}

- (UIView<TGPhotoDrawingEntitiesView> *)entitiesView {
    return _entitiesView;
}

- (void)singleTap
{
    if (![self usePhotoBehavior])
        [self togglePlayback];
}

- (void)setIsVisible:(bool)isVisible
{
    [super setIsVisible:isVisible];
    if (!isVisible) {
        [self jgCommitRoundCrop];
        [self jgStopRoundAnimations];
    }
    
    if (!isVisible && _player != nil) {
        [self stopPlayer];
        [self setPlayButtonHidden:false animated:false];
    }
}

- (UIView *)headerView
{
    return _headerView;
}

- (UIView *)footerView
{
    if (((TGMediaPickerGalleryItem *)self.item).asFile)
        return _fileInfoLabel;
    
    return nil;
}

- (UIView *)transitionView
{
    return _containerView;
}

- (CGRect)transitionViewContentRect
{
    return [_imageView convertRect:_imageView.bounds toView:[self transitionView]];
}

- (UIView *)transitionContentView {
    if (_videoView != nil) {
        return _videoView;
    } else {
        return _imageView;
    }
}

- (NSTimeInterval)currentPosition {
    return _coverScrubberView.value;
}

- (UIImage *)screenImage
{
    if (_videoView != nil)
    {
        if (_lastRenderedScreenImage != nil)
            return _lastRenderedScreenImage;
        
        UIImage *image = nil;
        
        UIGraphicsBeginImageContextWithOptions(_videoView.bounds.size, true, [UIScreen mainScreen].scale);
        AVAssetImageGenerator *generator = [[AVAssetImageGenerator alloc] initWithAsset:_player.currentItem.asset];
        generator.appliesPreferredTrackTransform = true;
        generator.maximumSize = TGFitSize(_videoDimensions, CGSizeMake(1280.0f, 1280.0f));
        generator.requestedTimeToleranceAfter = kCMTimeZero;
        generator.requestedTimeToleranceBefore = kCMTimeZero;
        CGImageRef imageRef = [generator copyCGImageAtTime:_player.currentTime actualTime:nil error:NULL];
        image = [UIImage imageWithCGImage:imageRef];
        CGImageRelease(imageRef);

        return image;
    }
    else
    {
        return _imageView.image;
    }
}

- (UIImage *)transitionImage
{
    UIGraphicsBeginImageContextWithOptions(_playerWrapperView.bounds.size, true, 0.0f);

    _lastRenderedScreenImage = nil;
    
    if (_videoView == nil || CMTimeCompare(_player.currentTime, kCMTimeZero) == 0)
    {
        [_playerWrapperView.layer renderInContext:UIGraphicsGetCurrentContext()];
    }
    else
    {
        AVAssetImageGenerator *generator = [[AVAssetImageGenerator alloc] initWithAsset:_player.currentItem.asset];
        generator.appliesPreferredTrackTransform = true;
        generator.maximumSize = TGFitSize(_videoDimensions, CGSizeMake(1280.0f, 1280.0f));
        generator.requestedTimeToleranceAfter = kCMTimeZero;
        generator.requestedTimeToleranceBefore = kCMTimeZero;
        CGImageRef imageRef = [generator copyCGImageAtTime:_player.currentTime actualTime:nil error:NULL];
        
        TGVideoEditAdjustments *adjustments = (TGVideoEditAdjustments *)[self.item.editingContext adjustmentsForItem:self.item.editableMediaItem];
        
        UIImage *renderedImage = [UIImage imageWithCGImage:imageRef];
        CGImageRelease(imageRef);
        
        if (adjustments.toolsApplied) {
            renderedImage = [PGPhotoEditor resultImageForImage:renderedImage adjustments:adjustments];
        }
        _lastRenderedScreenImage = renderedImage;
         
        CGSize originalSize = _videoDimensions;
        CGRect cropRect = CGRectMake(0, 0, _videoDimensions.width, _videoDimensions.height);
        UIImageOrientation cropOrientation = UIImageOrientationUp;
        __unused bool cropMirrored = false;
        if (adjustments != nil)
        {
            cropRect = adjustments.cropRect;
            cropOrientation = adjustments.cropOrientation;
            cropMirrored = adjustments.cropMirrored;
        }
        
        CGContextConcatCTM(UIGraphicsGetCurrentContext(), TGVideoCropTransformForOrientation(cropOrientation, _playerWrapperView.bounds.size, false));

        CGFloat ratio = TGOrientationIsSideward(cropOrientation, NULL) ? _playerWrapperView.bounds.size.width / cropRect.size.height : _playerWrapperView.bounds.size.width / cropRect.size.width;

        CGRect drawRect = CGRectMake(-cropRect.origin.x * ratio, -cropRect.origin.y * ratio, originalSize.width * ratio, originalSize.height * ratio);
        [_lastRenderedScreenImage drawInRect:drawRect];
                
        if (_paintingImageView.image != nil)
            [_paintingImageView.image drawInRect:drawRect];
    }

    UIImage *image = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return image;
}

- (CGRect)editorTransitionViewRect
{
    return [_playerWrapperView convertRect:_playerWrapperView.bounds toView:self];
}

- (void)setHiddenAsBeingEdited:(bool)hidden
{
    _curtainView.hidden = !hidden;
}

#pragma mark - 

- (void)setProgressVisible:(bool)progressVisible value:(CGFloat)value animated:(bool)animated
{
    _progressVisible = progressVisible;
    
    if (progressVisible)
    {
        _progressView.alpha = 1.0f;
    }
    else if (_progressView.superview != nil)
    {
        if (animated)
        {
            [UIView animateWithDuration:0.3 delay:0.0 options:UIViewAnimationOptionBeginFromCurrentState animations:^
            {
                 _progressView.alpha = 0.0f;
            } completion:^(BOOL finished) {
            }];
        }
        else {
            _progressView.alpha = 0.0f;
        }
    }
    
    [_progressView setProgress:value cancelEnabled:false animated:animated];
}

- (SSignal *)contentAvailabilityStateSignal
{
    __weak TGMediaPickerGalleryVideoItemView *weakSelf = self;
    return [[SSignal alloc] initWithGenerator:^id<SDisposable>(SSubscriber *subscriber)
    {
        __strong TGMediaPickerGalleryVideoItemView *strongSelf = weakSelf;
        if (strongSelf != nil)
        {
            TGVideoEditAdjustments *adjustments = (TGVideoEditAdjustments *)[strongSelf.item.editingContext adjustmentsForItem:strongSelf.item.editableMediaItem];
            
            bool available = strongSelf->_downloaded || ([strongSelf itemIsLivePhoto] && !adjustments.sendAsGif);
            [subscriber putNext:@(available)];
            strongSelf->_currentAvailabilityObserver = ^(bool available)
            {
                [subscriber putNext:@(available)];
            };
        }
        
        return nil;
    }];
}

#pragma mark - Player

- (void)setPlayButtonHidden:(bool)hidden animated:(bool)animated
{
    if (animated)
    {
        _actionButton.hidden = false;
        [UIView animateWithDuration:0.15f animations:^
        {
            _actionButton.alpha = hidden ? 0.0f : 1.0f;
        } completion:^(BOOL finished)
        {
            if (finished)
                _actionButton.hidden = hidden;
        }];
    }
    else
    {
        _actionButton.alpha = hidden ? 0.0f : 1.0f;
        _actionButton.hidden = hidden;
    }
}

- (void)setIsPlaying:(bool)isPlaying
{
    _isPlaying = isPlaying;
    
    if (isPlaying)
        [self setPlayButtonHidden:true animated:true];
}

- (void)_playerCleanup
{
    [self stopPlayer];
    
    _videoDimensions = CGSizeZero;
    
    [_imageView reset];
    [self setPlayButtonHidden:false animated:false];
}

- (void)stopPlayer
{
    if (_player != nil)
    {
        _didPlayToEndObserver = nil;
        
        [_player removeObserver:self forKeyPath:@"rate" context:nil];
        
        [_player pause];
        _player = nil;
    }
    
    if (_videoView != nil)
    {
        SMetaDisposable *currentAudioSession = _currentAudioSession;
        if (currentAudioSession)
        {
//            _videoView.deallocBlock = ^
//            {
                [[SQueue concurrentDefaultQueue] dispatch:^
                {
                    [currentAudioSession setDisposable:nil];
                }];
//            };
        }
//        [_videoView cleanupPlayer];
        _photoEditor.previewOutput = nil;
        
        [_videoView removeFromSuperview];
        _videoView = nil;
        
        [_photoEditor cleanup];
        _photoEditor = nil;
    }

    self.isPlaying = false;
    [_scrubberView setIsPlaying:false];
    [_scrubberView resetToStart];
    [_coverScrubberView resetToStart];
    
    [_positionTimer invalidate];
    _positionTimer = nil;
}

- (void)preparePlayerAndPlay:(bool)play
{
    __weak TGMediaPickerGalleryVideoItemView *weakSelf = self;
    [[SQueue concurrentDefaultQueue] dispatch:^
    {
        [_currentAudioSession setDisposable:[[LegacyComponentsGlobals provider] requestAudioSession:TGAudioSessionTypePlayVideo activated:nil interrupted:^
        {
            TGDispatchOnMainThread(^
            {
                __strong TGMediaPickerGalleryVideoItemView *strongSelf = weakSelf;
                if (strongSelf != nil)
                    [strongSelf pausePressed];
            });
        }]];
    }];
    
    [self inhibitVolumeOverlay];
    
    SSignal *itemSignal = nil;
    if ([self.item.asset isKindOfClass:[TGMediaAsset class]]) {
        itemSignal = [TGMediaAssetImageSignals playerItemForVideoAsset:(TGMediaAsset *)self.item.asset];
    }
    else if ([self.item respondsToSelector:@selector(avAsset)] && self.item.avAsset != nil) {
        itemSignal = [self.item.avAsset mapToSignal:^SSignal *(AVAsset *avAsset) {
            if ([avAsset isKindOfClass:[AVAsset class]]) {
                return [SSignal single:[AVPlayerItem playerItemWithAsset:avAsset]];
            } else {
                return [SSignal never];
            }
        }];
    }
    
    [_playerItemDisposable setDisposable:[[itemSignal deliverOn:[SQueue mainQueue]] startStrictWithNext:^(AVPlayerItem *playerItem)
    {
        __strong TGMediaPickerGalleryVideoItemView *strongSelf = weakSelf;
        if (strongSelf == nil || ![playerItem isKindOfClass:[AVPlayerItem class]])
            return;
        
        strongSelf->_player = [AVPlayer playerWithPlayerItem:playerItem];
        strongSelf->_player.actionAtItemEnd = AVPlayerActionAtItemEndNone;
        [strongSelf->_player addObserver:strongSelf forKeyPath:@"rate" options:NSKeyValueObservingOptionNew context:nil];
        
        if (!strongSelf->_downloaded)
        {
            strongSelf->_downloaded = true;
            
            [strongSelf->_videoDurationVar set:[SSignal single:@(CMTimeGetSeconds(playerItem.asset.duration))]];
            
            if (strongSelf->_currentAvailabilityObserver != nil)
                strongSelf->_currentAvailabilityObserver(true);
        }
        
        strongSelf->_didPlayToEndObserver = [[TGObserverProxy alloc] initWithTarget:strongSelf targetSelector:@selector(playerItemDidPlayToEndTime:) name:AVPlayerItemDidPlayToEndTimeNotification object:playerItem];
                
        TGVideoEditAdjustments *adjustments = (TGVideoEditAdjustments *)[strongSelf.item.editingContext adjustmentsForItem:strongSelf.item.editableMediaItem];
        
        strongSelf->_videoView = [[TGPhotoEditorPreviewView alloc] initWithFrame:strongSelf->_imageView.frame];
        strongSelf->_videoView.customTouchDownHandling = true;
        strongSelf->_videoView.userInteractionEnabled = false;
        [strongSelf->_playerContainerView insertSubview:strongSelf->_videoView belowSubview:strongSelf->_paintingImageView];
        
        strongSelf->_entitiesView.hidden = false;
        
        [strongSelf->_videoView setNeedsTransitionIn];
        [strongSelf->_videoView performTransitionInIfNeeded];
        
        strongSelf->_photoEditor = [[PGPhotoEditor alloc] initWithOriginalSize:strongSelf->_videoDimensions adjustments:adjustments forVideo:true enableStickers:true];
        strongSelf->_photoEditor.previewOutput = strongSelf->_videoView;
        [strongSelf->_photoEditor setPlayerItem:playerItem forCropRect:CGRectZero cropRotation:0.0 cropOrientation:UIImageOrientationUp cropMirrored:false];
        [strongSelf->_photoEditor processAnimated:false completion:nil];
        
        [strongSelf _seekToPosition:adjustments.trimStartValue manual:false];
        if (adjustments.trimEndValue > DBL_EPSILON)
            [strongSelf updatePlayerRange:adjustments.trimEndValue];
        
        if (play)
        {
            strongSelf.isPlaying = true;
            [strongSelf->_player play];
        }
        
        [strongSelf->_entitiesView updateVisibility:strongSelf.isPlaying];
        
        strongSelf->_positionTimer = [TGTimerTarget scheduledMainThreadTimerWithTarget:self action:@selector(positionTimerEvent) interval:0.25 repeat:true];
        [strongSelf positionTimerEvent];
        
        [strongSelf _mutePlayer:strongSelf->_sendAsGif];
    } file:__FILE_NAME__ line:__LINE__]];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)__unused change context:(void *)__unused context
{
    if (object == _player && [keyPath isEqualToString:@"rate"])
    {
        if (_player.rate > FLT_EPSILON) {
            [_scrubberView setIsPlaying:true];
            [_entitiesView updateVisibility:true];
        }
        else {
            [_scrubberView setIsPlaying:false];
            [_entitiesView updateVisibility:false];
        }
    }
}

- (void)playPressed
{
    if (!self.gesturesEnabled)
        return;
    
    if (_downloadRequired)
        [self _download];
    else
        [self play];
}

- (void)play
{
    if (_player == nil)
    {
        [self preparePlayerAndPlay:true];
    }
    else
    {
        self.isPlaying = true;
        
        NSTimeInterval remaining = fabs(_scrubberView.trimEndValue - CMTimeGetSeconds(_player.currentTime));
        if (remaining < 0.5)
        {
            [self _seekToPosition:_scrubberView.trimStartValue manual:false];
            [_scrubberView setValue:_scrubberView.trimStartValue resetPosition:true];
            [_coverScrubberView setValue:_scrubberView.trimStartValue resetPosition:true];
        }
        
        [_player play];
        
        _positionTimer = [TGTimerTarget scheduledMainThreadTimerWithTarget:self action:@selector(positionTimerEvent) interval:0.25 repeat:true];
        [self positionTimerEvent];
    }
    
    [_entitiesView updateVisibility:true];
}

- (void)playIfAvailable
{
    if (!_downloadRequired)
        [self play];
}

- (void)pausePressed
{
    [self setPlayButtonHidden:false animated:true];
    [self stop];
}

- (void)stop
{
    self.isPlaying = false;
    [_player pause];
    
    [_positionTimer invalidate];
    _positionTimer = nil;
    
    [_entitiesView updateVisibility:false];
}

- (void)togglePlayback
{
    if (self.isPlaying)
        [self pausePressed];
    else
        [self playPressed];
}

- (void)playerItemDidPlayToEndTime:(NSNotification *)__unused notification
{
    bool isGif = _sendAsGif;
    if (!_sendAsGif && [self.item.asset isKindOfClass:[TGCameraCapturedVideo class]]) {
        isGif = ((TGCameraCapturedVideo *)self.item.asset).originalAsset.type == TGMediaAssetGifType;
    }
    
    if (!isGif)
    {
        self.isPlaying = false;
        [_player pause];
    
        if (![self usePhotoBehavior])
            [self setPlayButtonHidden:false animated:true];
        
        [_positionTimer invalidate];
        _positionTimer = nil;
        
        [_scrubberView resetToStart];
        [_coverScrubberView resetToStart];
    }
    else
    {
        [_scrubberView setValue:_scrubberView.trimStartValue resetPosition:true];
        [_coverScrubberView setValue:_scrubberView.trimStartValue resetPosition:true];
    }
    
    [self _seekToPosition:_scrubberView.trimStartValue manual:false];
}

- (void)positionTimerEvent
{
    [_scrubberView setValue:CMTimeGetSeconds(_player.currentItem.currentTime)];
    [_coverScrubberView setValue:CMTimeGetSeconds(_player.currentItem.currentTime)];
}

- (void)_seekToPosition:(NSTimeInterval)position manual:(bool)__unused manual
{
    if (self.player == nil) {
        return;
    }
    CMTime targetTime = CMTimeMakeWithSeconds(position, NSEC_PER_SEC);
    
    if (CMTIME_COMPARE_INLINE(targetTime, !=, _chaseTime))
    {
        _chaseTime = targetTime;
        
        if (!_chasingTime) {
            [self chaseTime];
        }
    }
}

- (void)chaseTime {
    _chasingTime = true;
    CMTime currentChasingTime = _chaseTime;
    
    [self.player.currentItem seekToTime:currentChasingTime toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(BOOL finished) {
        if (CMTIME_COMPARE_INLINE(currentChasingTime, ==, _chaseTime)) {
            _chasingTime = false;
            _chaseTime = kCMTimeInvalid;
        } else {
            [self chaseTime];
        }
    }];
}

#pragma mark - Video Scrubber Data Source & Delegate

#pragma mark Scrubbing

- (NSTimeInterval)videoScrubberDuration:(TGMediaPickerGalleryVideoScrubber *)__unused videoScrubber
{
    return _videoDuration;
}

- (CGFloat)videoScrubberThumbnailAspectRatio:(TGMediaPickerGalleryVideoScrubber *)__unused videoScrubber
{
    if (CGSizeEqualToSize(_videoDimensions, CGSizeZero))
        return 1.0f;
    
    return _videoDimensions.width / _videoDimensions.height;
}

- (void)videoScrubberDidBeginScrubbing:(TGMediaPickerGalleryVideoScrubber *)__unused videoScrubber
{
    if (_player == nil)
        [self preparePlayerAndPlay:false];
    else
        _wasPlayingBeforeScrubbing = self.isPlaying;
    
    [self pausePressed];
    
    [self setPlayButtonHidden:true animated:false];
}

- (void)videoScrubberDidEndScrubbing:(TGMediaPickerGalleryVideoScrubber *)__unused videoScrubber
{
    if (_wasPlayingBeforeScrubbing) {
        [self play];
    } else {
        if (!_isCoverEditing)
            [self setPlayButtonHidden:false animated:true];
    }
    
    if (videoScrubber == _coverScrubberView) {
        [_coverScrubberView setValue:_scrubberView.value resetPosition:true];
    }
}

- (void)videoScrubber:(TGMediaPickerGalleryVideoScrubber *)__unused videoScrubber valueDidChange:(NSTimeInterval)position
{
    [self _seekToPosition:position manual:true];
    if (videoScrubber == _scrubberView) {
        [_coverScrubberView setValue:position resetPosition:true];
    } else {
        [_scrubberView setValue:position resetPosition:true];
    }
}

#pragma mark Trimming

- (bool)hasTrimming
{
    return _scrubberView.hasTrimming;
}

- (CMTimeRange)trimRange
{
    return CMTimeRangeMake(CMTimeMakeWithSeconds(_scrubberView.trimStartValue , NSEC_PER_SEC), CMTimeMakeWithSeconds((_scrubberView.trimEndValue - _scrubberView.trimStartValue), NSEC_PER_SEC));
}

- (void)videoScrubberDidBeginEditing:(TGMediaPickerGalleryVideoScrubber *)__unused videoScrubber
{
    [self jgCommitRoundCrop];
    if (_player == nil)
        [self preparePlayerAndPlay:false];
    
    [self pausePressed];
    
    [self setPlayButtonHidden:true animated:false];
}

- (void)videoScrubberDidEndEditing:(TGMediaPickerGalleryVideoScrubber *)__unused videoScrubber
{
    _shouldResetScrubber = false;
    [self updatePlayerRange:videoScrubber.trimEndValue];
    [self updateEditAdjusments];
    
    _coverScrubberView.trimStartValue = videoScrubber.trimStartValue;
    _coverScrubberView.trimEndValue = videoScrubber.trimEndValue;
    [_coverScrubberView _layoutTrimCurtainViews];
    
    [self setPlayButtonHidden:false animated:true];
}

- (void)videoScrubber:(TGMediaPickerGalleryVideoScrubber *)__unused videoScrubber editingStartValueDidChange:(NSTimeInterval)startValue
{
    [self _seekToPosition:startValue manual:true];
}

- (void)videoScrubber:(TGMediaPickerGalleryVideoScrubber *)__unused videoScrubber editingEndValueDidChange:(NSTimeInterval)endValue
{
    [self _seekToPosition:endValue manual:true];
}

- (void)updatePlayerRange:(NSTimeInterval)trimEndValue
{
    _player.currentItem.forwardPlaybackEndTime = CMTimeMakeWithSeconds(trimEndValue, NSEC_PER_SEC);
}

#pragma mark - Edit Adjustments

- (SSignal *)editableItemSignal {
    return [_editableItemVariable signal];
}

- (id<TGMediaEditableItem>)editableMediaItem {
    TGVideoEditAdjustments *adjustments = (TGVideoEditAdjustments *)[self.item.editingContext adjustmentsForItem:self.item.editableMediaItem];
    if ([self itemIsLivePhoto]) {
        if (adjustments.sendAsGif) {
            return [[TGCameraCapturedVideo alloc] initWithAsset:(TGMediaAsset *)self.item.editableMediaItem livePhoto:true];
        } else {
            return self.item.editableMediaItem;
        }
    } else {
        return self.item.editableMediaItem;
    }
}

- (void)jgStopRoundAnimations
{
    [_playerWrapperView.layer removeAnimationForKey:@"jg.round.bounds"];
    [_playerWrapperView.layer removeAnimationForKey:@"jg.round.cornerRadius"];
    [_playerContainerView.layer removeAnimationForKey:@"jg.round.position"];
    [_playerContainerView.layer removeAnimationForKey:@"jg.round.transform"];
}

- (void)jgResetRoundView
{
    _jgTracking = false;
    _jgRound = false;
    _jgPan.enabled = _jgPinch.enabled = _jgReset.enabled = false;
    [self jgStopRoundAnimations];
    _playerContainerView.transform = CGAffineTransformIdentity;
    _playerWrapperView.bounds = (CGRect){CGPointZero, _playerWrapperView.bounds.size};
    _playerWrapperView.layer.cornerRadius = 0;
    _playerWrapperView.clipsToBounds = false;
    _playerView.clipsToBounds = true;
}

- (void)jgSetRoundEnabled:(bool)enabled
{
    if (enabled && _jgPan == nil) {
        _jgPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(jgMoveRound:)];
        _jgPinch = [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(jgMoveRound:)];
        _jgReset = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(jgResetCrop:)];
        _jgReset.numberOfTapsRequired = 2;
        _jgPan.delegate = _jgPinch.delegate = _jgReset.delegate = self;
        [_videoContentView addGestureRecognizer:_jgPan];
        [_videoContentView addGestureRecognizer:_jgPinch];
        [_videoContentView addGestureRecognizer:_jgReset];
        [_tapGestureRecognizer requireGestureRecognizerToFail:_jgReset];
    }
    _jgRound = enabled;
    if (!enabled)
        _jgTracking = false;
    _jgPan.enabled = _jgPinch.enabled = _jgReset.enabled = enabled;
}

- (bool)jgInsideCircle:(CGPoint)point
{
    if (!_jgRound || _isCoverEditing || [_playerWrapperView.layer animationForKey:@"jg.round.bounds"] != nil)
        return false;
    CGRect bounds = _playerWrapperView.bounds;
    return hypot(point.x - CGRectGetMidX(bounds), point.y - CGRectGetMidY(bounds)) <= bounds.size.width * 0.5;
}

- (bool)allowsScrollingAtPoint:(CGPoint)point
{
    if (_jgTracking || [self jgInsideCircle:[_playerWrapperView convertPoint:point fromView:self]])
        return false;
    return [super allowsScrollingAtPoint:point];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture shouldReceiveTouch:(UITouch *)touch
{
    if (gesture == _jgReset && [touch.view isDescendantOfView:_actionButton])
        return false;
    return _jgTracking || [self jgInsideCircle:[touch locationInView:_playerWrapperView]];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other
{
    return (gesture == _jgPan && other == _jgPinch) || (gesture == _jgPinch && other == _jgPan);
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture shouldBeRequiredToFailByGestureRecognizer:(UIGestureRecognizer *)other
{
    // The gallery's vertical dismissal and horizontal paging both use ancestor pans.
    return (gesture == _jgPan || gesture == _jgPinch) && [other isKindOfClass:[UIPanGestureRecognizer class]]
        && other.view != _videoContentView && [_videoContentView isDescendantOfView:other.view];
}

- (void)jgApplyRoundCrop
{
    JGRoundLayout layout = JGRoundFrame(_jgReference, _jgFitted, _containerView.bounds.size, _jgSideways, _jgCrop);
    _playerWrapperView.bounds = layout.bounds;
    _playerWrapperView.layer.cornerRadius = layout.radius;
    _playerContainerView.center = layout.position;
    _playerContainerView.transform = CGAffineTransformMakeScale(layout.scale, layout.scale);
}

- (void)jgMoveRound:(UIGestureRecognizer *)gesture
{
    if (!_jgRound)
        return;
    if (gesture.state == UIGestureRecognizerStateBegan) {
        _jgTracking = true;
        [self jgStopRoundAnimations];
    }
    if (!_jgTracking)
        return;
    if (gesture.state == UIGestureRecognizerStateCancelled || gesture.state == UIGestureRecognizerStateFailed) {
        _jgTracking = false;
        [self _layoutPlayerView];
        return;
    }
    CGFloat diameter = _playerWrapperView.bounds.size.width;
    if (diameter <= 0)
        return;
    CGFloat factor = 1.0;
    CGPoint delta = CGPointZero;
    CGPoint focus = CGPointMake(0.5, 0.5);
    // Pan owns translation even during a pinch. Its translation is continuous
    // when another finger lands or lifts. Pinch owns scale only.
    if (gesture == _jgPan) {
        CGPoint movement = [_jgPan translationInView:_playerView];
        [_jgPan setTranslation:CGPointZero inView:_playerView];
        delta = CGPointMake(movement.x / diameter, movement.y / diameter);
    } else if (gesture.numberOfTouches >= 2) {
        CGPoint point = [gesture locationInView:_playerView];
        focus.x += (point.x - CGRectGetMidX(_playerView.bounds)) / diameter;
        focus.y += (point.y - CGRectGetMidY(_playerView.bounds)) / diameter;
        factor = _jgPinch.scale;
        _jgPinch.scale = 1.0;
    }
    CGFloat minimumSide = MIN(_jgReference.size.width, _jgReference.size.height) / 3.0;
    _jgCrop = JGRoundMove(_jgCrop, _videoDimensions, MIN(_jgCrop.size.width, MAX(16.0, minimumSide)), factor, focus, delta);
    [self jgApplyRoundCrop];
    if (gesture.state == UIGestureRecognizerStateEnded) {
        UIGestureRecognizer *other = gesture == _jgPan ? (UIGestureRecognizer *)_jgPinch : _jgPan;
        if (other.state != UIGestureRecognizerStateBegan && other.state != UIGestureRecognizerStateChanged)
            [self jgCommitRoundCrop];
    }
}

- (void)jgCommitRoundCrop
{
    if (!_jgTracking)
        return;
    _jgTracking = false;
    TGMediaEditingContext *context = self.item.editingContext;
    TGVideoEditAdjustments *value = (TGVideoEditAdjustments *)[context adjustmentsForItem:self.item.editableMediaItem];
    if (value.preset != TGMediaVideoConversionPresetVideoMessage || CGRectEqualToRect(_jgCrop, value.cropRect))
        return;
    TGVideoEditAdjustments *next = [TGVideoEditAdjustments editAdjustmentsWithOriginalSize:value.originalSize cropRect:_jgCrop cropOrientation:value.cropOrientation cropRotation:value.cropRotation cropLockedAspectRatio:1.0 cropMirrored:value.cropMirrored trimStartValue:value.trimStartValue trimEndValue:value.trimEndValue toolValues:value.toolValues paintingData:value.paintingData sendAsGif:false preset:value.preset];
    if (next != nil) {
        _jgCommitting = true;
        [context setAdjustments:next forItem:self.item.editableMediaItem];
        _jgCommitting = false;
    }
}

- (void)jgResetCrop:(UITapGestureRecognizer *)gesture
{
    if (gesture.state != UIGestureRecognizerStateEnded || !_jgRound || _jgTracking)
        return;
    [self jgAnimateChange:^{
        self->_jgCrop = JGRoundSquare(self->_jgReference, self->_videoDimensions);
        self->_jgTracking = true;
        [self jgApplyRoundCrop];
        [self jgCommitRoundCrop];
    }];
}

- (void)jgAnimateChange:(void (^)(void))change
{
    // Snapshot the presentation tree before mutating the editing context.
    // The model always contains the final composition, even on immediate Send.
    CALayer *window = _playerWrapperView.layer;
    CALayer *content = _playerContainerView.layer;
    CALayer *shownWindow = window.presentationLayer ?: window;
    CALayer *shownContent = content.presentationLayer ?: content;
    CGRect bounds = shownWindow.bounds;
    CGFloat radius = shownWindow.cornerRadius;
    CGPoint position = shownContent.position;
    CATransform3D transform = shownContent.transform;
    [self jgStopRoundAnimations];
    [UIView performWithoutAnimation:change];
    if (self.window == nil || UIAccessibilityIsReduceMotionEnabled() || CGRectIsEmpty(bounds))
        return;
    JGRoundAnimate(window, @"bounds", [NSValue valueWithCGRect:bounds]);
    JGRoundAnimate(window, @"cornerRadius", @(radius));
    JGRoundAnimate(content, @"position", [NSValue valueWithCGPoint:position]);
    JGRoundAnimate(content, @"transform", [NSValue valueWithCATransform3D:transform]);
}

static TGVideoEditAdjustments *JGRoundAdjustments(TGMediaEditingContext *context, id<TGMediaEditableItem> item, CGSize size, NSTimeInterval duration, NSTimeInterval position, NSTimeInterval start, NSTimeInterval end)
{
    if (![NSThread isMainThread] || !context.jgRoundVideoAllowed || context.jgCanSendRoundVideo == nil || !context.jgCanSendRoundVideo() ||
        !isfinite(duration) || duration <= 0 ||
        !isfinite(size.width) || !isfinite(size.height) || MIN(size.width, size.height) < 16)
        return nil;
    TGVideoEditAdjustments *current = (TGVideoEditAdjustments *)[context adjustmentsForItem:item];
    if (current != nil && (![current isKindOfClass:[TGVideoEditAdjustments class]] || current.sendAsGif))
        return nil;
    CGRect crop = [context jgSavedRoundCropForItem:item];
    if (CGRectIsEmpty(crop))
        crop = current.cropRect;
    crop = JGRoundSquare(crop, size);
    if (end == 0) {
        start = current.trimStartValue;
        end = current.trimEndValue;
    }
    if (!isfinite(start) || !isfinite(end) || start < 0 || start >= duration)
        return nil;
    JGRoundTimeRange(duration, position, &start, &end);
    return [TGVideoEditAdjustments editAdjustmentsWithOriginalSize:size cropRect:crop cropOrientation:current.cropOrientation cropRotation:current.cropRotation cropLockedAspectRatio:1.0 cropMirrored:current.cropMirrored trimStartValue:start trimEndValue:end toolValues:current.toolValues paintingData:current.paintingData sendAsGif:false preset:TGMediaVideoConversionPresetVideoMessage];
}

+ (bool)jgPrepareRoundDraft:(TGMediaEditingContext *)draft
                    source:(TGMediaEditingContext *)source
                      item:(id<TGMediaEditableItem>)item
                      size:(CGSize)size
                  duration:(NSTimeInterval)duration
                  position:(NSTimeInterval)position
                 trimStart:(NSTimeInterval)trimStart
                   trimEnd:(NSTimeInterval)trimEnd
{
    if (!item.isVideo || draft == nil || draft == source || source.inhibitEditing)
        return false;
    TGVideoEditAdjustments *round = JGRoundAdjustments(source, item, size, duration, position, trimStart, trimEnd);
    if (round == nil)
        return false;
    draft.jgRoundVideoAllowed = true;
    draft.jgRoundVideoDraft = true;
    [draft jgSetRoundAdjustments:round forItem:item];
    return [draft adjustmentsForItem:item] == round;
}

- (void)jgToggleRound
{
    TGMediaEditingContext *context = self.item.editingContext;
    if (!context.jgRoundVideoAllowed || context.jgRoundVideoDraft || [self itemIsLivePhoto] || _videoDuration <= 0 || MIN(_videoDimensions.width, _videoDimensions.height) < 16)
        return;
    [self jgCommitRoundCrop];
    id<TGMediaEditableItem> item = self.item.editableMediaItem;
    TGVideoEditAdjustments *current = (TGVideoEditAdjustments *)[context adjustmentsForItem:item];
    if (current.sendAsGif)
        return;
    NSTimeInterval position = _scrubberView.value;
    if (_player.currentItem != nil) {
        NSTimeInterval actual = CMTimeGetSeconds(_chasingTime ? _chaseTime : _player.currentItem.currentTime);
        if (isfinite(actual))
            position = actual;
    }

    TGVideoEditAdjustments *next = nil;
    if (current.preset != TGMediaVideoConversionPresetVideoMessage) {
        next = JGRoundAdjustments(context, item, _videoDimensions, _videoDuration, position, 0, 0);
        if (next == nil)
            return;
    }
    [self jgAnimateChange:^{
        [context jgSetRoundAdjustments:next forItem:item];
        [self _layoutPlayerView];
    }];

    TGVideoEditAdjustments *active = (TGVideoEditAdjustments *)[context adjustmentsForItem:item];
    NSTimeInterval start = active.trimStartValue;
    NSTimeInterval end = active.trimEndValue > start ? active.trimEndValue : _videoDuration;
    _scrubberView.maximumLength = active.preset == TGMediaVideoConversionPresetVideoMessage ? 60.0 : 0;
    _scrubberView.trimStartValue = _coverScrubberView.trimStartValue = start;
    _scrubberView.trimEndValue = _coverScrubberView.trimEndValue = end;
    [_scrubberView setTrimApplied:(start > 0 || end < _videoDuration)];
    [_scrubberView _layoutTrimCurtainViews];
    [_coverScrubberView _layoutTrimCurtainViews];
    [self updatePlayerRange:end];
    NSTimeInterval clamped = MIN(end, MAX(start, position));
    _scrubberView.value = _coverScrubberView.value = clamped;
    if (fabs(position - clamped) > DBL_EPSILON)
        [self _seekToPosition:clamped manual:false];
}

- (void)toggleSendAsGif:(bool)showTooltip
{
    TGVideoEditAdjustments *adjustments = (TGVideoEditAdjustments *)[self.item.editingContext adjustmentsForItem:self.item.editableMediaItem];
    CGSize videoFrameSize = _videoDimensions;
    CGRect cropRect = CGRectMake(0, 0, videoFrameSize.width, videoFrameSize.height);
    NSTimeInterval trimStartValue = 0.0;
    NSTimeInterval trimEndValue = _videoDuration;
    if (adjustments != nil)
    {
        videoFrameSize = adjustments.cropRect.size;
        cropRect = adjustments.cropRect;
        
        if (fabs(adjustments.trimEndValue - adjustments.trimStartValue) > DBL_EPSILON)
        {
            trimStartValue = adjustments.trimStartValue;
            trimEndValue = adjustments.trimEndValue;
        }
    }
    
    bool sendAsGif = !adjustments.sendAsGif;
    TGVideoEditAdjustments *updatedAdjustments = [TGVideoEditAdjustments editAdjustmentsWithOriginalSize:_videoDimensions cropRect:cropRect cropOrientation:adjustments.cropOrientation cropRotation:adjustments.cropRotation cropLockedAspectRatio:adjustments.cropLockedAspectRatio cropMirrored:adjustments.cropMirrored trimStartValue:trimStartValue trimEndValue:trimEndValue toolValues:adjustments.toolValues paintingData:adjustments.paintingData sendAsGif:sendAsGif preset:adjustments.preset];
    [self.item.editingContext setAdjustments:updatedAdjustments forItem:self.item.editableMediaItem];
    
    [_editableItemVariable set:[SSignal single:[self editableMediaItem]]];
    
    if (sendAsGif)
    {
        if (showTooltip) {
            if (UIInterfaceOrientationIsPortrait([[LegacyComponentsGlobals provider] applicationStatusBarOrientation]))
            {
                UIView *parentView = [self.delegate itemViewDidRequestInterfaceView:self];
                
                _tooltipContainerView = [[TGMenuContainerView alloc] initWithFrame:CGRectMake(0.0f, 0.0f, parentView.frame.size.width, parentView.frame.size.height)];
                [parentView addSubview:_tooltipContainerView];
                
                NSMutableArray *actions = [[NSMutableArray alloc] init];
                NSString *text = TGLocalized(@"MediaPicker.VideoMuteDescription");
                [actions addObject:@{@"title":text}];
                _tooltipContainerView.menuView.forceArrowOnTop = false;
                _tooltipContainerView.menuView.multiline = true;
                [_tooltipContainerView.menuView setButtonsAndActions:actions watcherHandle:nil];
                _tooltipContainerView.menuView.buttonHighlightDisabled = true;
                [_tooltipContainerView.menuView sizeToFit];
                
                CGRect iconViewFrame = CGRectMake(12, self.frame.size.height - 192.0 - _safeAreaInset.bottom, 40, 40);
                [_tooltipContainerView showMenuFromRect:iconViewFrame animated:false];
            }
        }
        
        if (!self.isPlaying)
            [self play];
    }
    
    [self _mutePlayer:sendAsGif];
}

- (void)_mutePlayer:(bool)mute
{
    if (iosMajorVersion() >= 7)
        _player.muted = mute;
}

- (void)updateEditAdjusments
{
    TGVideoEditAdjustments *adjustments = (TGVideoEditAdjustments *)[self.item.editingContext adjustmentsForItem:self.item.editableMediaItem];
    
    if (adjustments == nil || fabs(_scrubberView.trimStartValue - adjustments.trimStartValue) > DBL_EPSILON || fabs(_scrubberView.trimEndValue - adjustments.trimEndValue) > DBL_EPSILON)
    {
        if (fabs(_scrubberView.trimStartValue - adjustments.trimStartValue) > DBL_EPSILON)
        {
            UIImage *paintingImage = _paintingImageView.image;
            
            [[SQueue concurrentDefaultQueue] dispatch:^
            {
                AVAssetImageGenerator *generator = [[AVAssetImageGenerator alloc] initWithAsset:_player.currentItem.asset];
                generator.appliesPreferredTrackTransform = true;
                generator.maximumSize = TGFitSize(_videoDimensions, CGSizeMake(1280.0f, 1280.0f));
                generator.requestedTimeToleranceAfter = kCMTimeZero;
                generator.requestedTimeToleranceBefore = kCMTimeZero;
                CGImageRef imageRef = [generator copyCGImageAtTime:_player.currentTime actualTime:nil error:NULL];
                UIImage *image = [UIImage imageWithCGImage:imageRef];
                CGImageRelease(imageRef);
                
                CGSize thumbnailSize = TGPhotoThumbnailSizeForCurrentScreen();
                thumbnailSize.width = CGCeil(thumbnailSize.width);
                thumbnailSize.height = CGCeil(thumbnailSize.height);
                
                CGSize fillSize = TGScaleToFillSize(_videoDimensions, thumbnailSize);
                
                UIImage *thumbnailImage = nil;
                
                UIGraphicsBeginImageContextWithOptions(fillSize, true, 0.0f);
                CGContextRef context = UIGraphicsGetCurrentContext();
                CGContextSetInterpolationQuality(context, kCGInterpolationMedium);
                
                [image drawInRect:CGRectMake(0, 0, fillSize.width, fillSize.height)];
                
                if (paintingImage != nil)
                    [paintingImage drawInRect:CGRectMake(0, 0, fillSize.width, fillSize.height)];
                
                thumbnailImage = UIGraphicsGetImageFromCurrentImageContext();
                UIGraphicsEndImageContext();
                
                [self.item.editingContext setImage:image thumbnailImage:thumbnailImage forItem:self.item.editableMediaItem synchronous:true];
            }];
        }
        else if (_scrubberView.trimStartValue < DBL_EPSILON)
        {
            [self.item.editingContext setImage:nil thumbnailImage:nil forItem:self.item.editableMediaItem synchronous:true];
        }
        
        CGRect cropRect = (adjustments != nil) ? adjustments.cropRect : CGRectMake(0, 0, _videoDimensions.width, _videoDimensions.height);
        UIImageOrientation cropOrientation = (adjustments != nil) ? adjustments.cropOrientation : UIImageOrientationUp;
        CGFloat cropLockedAspectRatio = (adjustments != nil) ? adjustments.cropLockedAspectRatio : 0.0f;
        
        TGVideoEditAdjustments *updatedAdjustments = [TGVideoEditAdjustments editAdjustmentsWithOriginalSize:_videoDimensions cropRect:cropRect cropOrientation:cropOrientation cropRotation:adjustments.cropRotation cropLockedAspectRatio:cropLockedAspectRatio cropMirrored:adjustments.cropMirrored trimStartValue:_scrubberView.trimStartValue trimEndValue:_scrubberView.trimEndValue toolValues:adjustments.toolValues paintingData:adjustments.paintingData sendAsGif:adjustments.sendAsGif preset:adjustments.preset];
        
        [self.item.editingContext setAdjustments:updatedAdjustments forItem:self.item.editableMediaItem];
        if (updatedAdjustments.preset == TGMediaVideoConversionPresetVideoMessage)
            [self.item.editingContext jgKeepRoundTrimForItem:self.item.editableMediaItem];
    }
}

#pragma mark Thumbnails

- (NSArray *)videoScrubber:(TGMediaPickerGalleryVideoScrubber *)videoScrubber evenlySpacedTimestamps:(NSInteger)count startingAt:(NSTimeInterval)startTimestamp endingAt:(NSTimeInterval)endTimestamp
{
    if (endTimestamp < startTimestamp)
        return nil;
    
    if (count == 0)
        return nil;

    NSTimeInterval duration = [self videoScrubberDuration:videoScrubber];
    if (endTimestamp > duration)
        endTimestamp = duration;
    
    NSTimeInterval interval = (endTimestamp - startTimestamp) / count;
    
    NSMutableArray *timestamps = [[NSMutableArray alloc] init];
    for (NSInteger i = 0; i < count; i++)
        [timestamps addObject:@(startTimestamp + i * interval)];
    
    return timestamps;
}

- (SSignal *)_placeholderThumbnails:(NSArray *)timestamps {
    NSMutableArray *thumbnails = [[NSMutableArray alloc] init];
    
    UIImage *image = _immediateThumbnail;
    if (image == nil)
        return [SSignal complete];
    
    UIImage *blurredImage = TGBlurredRectangularImage(image, true, image.size, image.size, NULL, nil);
    for (__unused NSNumber *value in timestamps) {
        if (thumbnails.count == 0)
            [thumbnails addObject:image];
        else
            [thumbnails addObject:blurredImage];
    }
    return [SSignal single:thumbnails];
}

- (void)videoScrubber:(TGMediaPickerGalleryVideoScrubber *)videoScrubber requestThumbnailImagesForTimestamps:(NSArray *)timestamps size:(CGSize)size isSummaryThumbnails:(bool)isSummaryThumbnails
{
    if (isSummaryThumbnails && videoScrubber == _coverScrubberView) {
        return;
    }
    
    if (timestamps.count == 0)
        return;

    TGMediaEditingContext *editingContext = self.item.editingContext;
    id<TGMediaEditableItem> editableItem = self.editableMediaItem;
    
    __strong TGMediaPickerGalleryVideoItemView *weakSelf = self;
    SSignal *thumbnailsSignal = nil;
    if (isSummaryThumbnails && _cachedThumbnails != nil) {
        thumbnailsSignal = [SSignal single:_cachedThumbnails];
    } else if ([self.item.asset isKindOfClass:[TGMediaAsset class]] && ![self itemIsLivePhoto]) {
        thumbnailsSignal = [[TGMediaAssetImageSignals videoThumbnailsForAsset:(TGMediaAsset *)self.item.asset size:size timestamps:timestamps] onNext:^(NSArray *images) {
            __strong TGMediaPickerGalleryVideoItemView *strongSelf = weakSelf;
            if (strongSelf == nil)
                return;
            
            if (isSummaryThumbnails && strongSelf->_cachedThumbnails == nil)
                strongSelf->_cachedThumbnails = images;
        }];
        if (isSummaryThumbnails) {
            thumbnailsSignal = [[self _placeholderThumbnails:timestamps] then:thumbnailsSignal];
        }
    } else if ([self.item.asset isKindOfClass:[TGCameraCapturedVideo class]]) {
        thumbnailsSignal = [[((TGCameraCapturedVideo *)self.item.asset).avAsset takeLast] mapToSignal:^SSignal *(AVAsset *avAsset) {
            SSignal *thumbnailsSignal = [[TGMediaAssetImageSignals videoThumbnailsForAVAsset:avAsset size:size timestamps:timestamps] onNext:^(NSArray *images) {
                __strong TGMediaPickerGalleryVideoItemView *strongSelf = weakSelf;
                if (strongSelf == nil)
                    return;
                
                if (isSummaryThumbnails && strongSelf->_cachedThumbnails == nil)
                    strongSelf->_cachedThumbnails = images;
            }];
            if (isSummaryThumbnails) {
                thumbnailsSignal = [[self _placeholderThumbnails:timestamps] then:thumbnailsSignal];
            }
            return thumbnailsSignal;
        }];
    }
    
    _requestingThumbnails = true;
    
    [_thumbnailsDisposable setDisposable:[[[thumbnailsSignal map:^NSArray *(NSArray *images) {
        id<TGMediaEditAdjustments> adjustments = [editingContext adjustmentsForItem:editableItem];
        if (adjustments.toolsApplied) {
            NSMutableArray *editedImages = [[NSMutableArray alloc] init];
            PGPhotoEditor *editor = [[PGPhotoEditor alloc] initWithOriginalSize:adjustments.originalSize adjustments:adjustments forVideo:false enableStickers:true];
            editor.standalone = true;
            for (UIImage *image in images) {
                [editor setImage:image forCropRect:adjustments.cropRect cropRotation:0.0 cropOrientation:adjustments.cropOrientation cropMirrored:adjustments.cropMirrored fullSize:false];
                UIImage *resultImage = editor.currentResultImage;
                if (resultImage != nil) {
                    [editedImages addObject:resultImage];
                } else {
                    [editedImages addObject:image];
                }
            }
            return editedImages;
        } else {
            return images;
        }
    }] deliverOn:[SQueue mainQueue]] startStrictWithNext:^(NSArray *images)
    {
        __strong TGMediaPickerGalleryVideoItemView *strongSelf = weakSelf;
        if (strongSelf == nil)
            return;
        
        [images enumerateObjectsUsingBlock:^(UIImage *image, NSUInteger index, __unused BOOL *stop)
        {
            if (index < timestamps.count) {
                [strongSelf->_scrubberView setThumbnailImage:image forTimestamp:[timestamps[index] doubleValue] index:index isSummaryThubmnail:isSummaryThumbnails last:index == (images.count - 1)];
                [strongSelf->_coverScrubberView setThumbnailImage:image forTimestamp:[timestamps[index] doubleValue] index:index isSummaryThubmnail:isSummaryThumbnails last:index == (images.count - 1)];
            }
        }];
    } completed:^
    {
        __strong TGMediaPickerGalleryVideoItemView *strongSelf = weakSelf;
        if (strongSelf != nil)
            strongSelf->_requestingThumbnails = false;
    } file:__FILE_NAME__ line:__LINE__]];
}

- (void)videoScrubberDidFinishRequestingThumbnails:(TGMediaPickerGalleryVideoScrubber *)__unused videoScrubber
{
    _requestingThumbnails = false;
    
    [self setScrubbingPanelHidden:false animated:true];
}

- (void)videoScrubberDidCancelRequestingThumbnails:(TGMediaPickerGalleryVideoScrubber *)__unused videoScrubber
{
    _requestingThumbnails = false;
}

- (CGSize)videoScrubberOriginalSize:(TGMediaPickerGalleryVideoScrubber *)__unused videoScrubber cropRect:(CGRect *)cropRect cropOrientation:(UIImageOrientation *)cropOrientation cropMirrored:(bool *)cropMirrored
{
    TGVideoEditAdjustments *adjustments = (TGVideoEditAdjustments *)[self.item.editingContext adjustmentsForItem:self.item.editableMediaItem];
    if (cropRect != NULL)
        *cropRect = (adjustments != nil) ? adjustments.cropRect : CGRectMake(0, 0, _videoDimensions.width, _videoDimensions.height);
    
    if (cropOrientation != NULL)
        *cropOrientation = (adjustments != nil) ? adjustments.cropOrientation : UIImageOrientationUp;
    
    if (cropMirrored != NULL)
        *cropMirrored = adjustments.cropMirrored;
    
    return _videoDimensions;
}

@end
