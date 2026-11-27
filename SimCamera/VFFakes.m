//
//  VFFakes.m
//  ViewfinderSimCamera
//
//  Stand-ins for the AVFoundation objects a real camera produces: the device
//  and its formats, the device input, connections, and captured photos.
//

#import "VFInternal.h"
#import <objc/runtime.h>

// MARK: - Frame rate range

@interface VFFrameRateRange : AVFrameRateRange
@end
@implementation VFFrameRateRange {
    double _min, _max;
}
+ (void)initialize { if (self == [VFFrameRateRange class]) VFInstallStubs(self); }
+ (instancetype)rangeWithMin:(double)min max:(double)max {
    VFFrameRateRange *range = VFCreateInstance(self);
    range->_min = min;
    range->_max = max;
    return range;
}
- (Float64)minFrameRate { return _min; }
- (Float64)maxFrameRate { return _max; }
- (CMTime)minFrameDuration { return CMTimeMake(1, (int32_t)_max); }
- (CMTime)maxFrameDuration { return CMTimeMake(1, (int32_t)MAX(_min, 1)); }
- (NSString *)description { return [NSString stringWithFormat:@"<VFFrameRateRange %.0f-%.0f>", _min, _max]; }
@end

// MARK: - Format

@implementation VFFormat {
    CMVideoDimensions _dimensions;
    CMFormatDescriptionRef _description;
    NSArray<AVFrameRateRange *> *_frameRates;
}
+ (void)initialize { if (self == [VFFormat class]) VFInstallStubs(self); }
+ (instancetype)formatWithWidth:(int32_t)width height:(int32_t)height maxFrameRate:(double)maxFrameRate {
    VFFormat *format = VFCreateInstance(self);
    format->_dimensions = (CMVideoDimensions){width, height};
    CMVideoFormatDescriptionCreate(kCFAllocatorDefault, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, width, height, NULL, &format->_description);
    format->_frameRates = @[[VFFrameRateRange rangeWithMin:1 max:maxFrameRate]];
    return format;
}
- (CMVideoDimensions)vfDimensions { return _dimensions; }
- (AVMediaType)mediaType { return AVMediaTypeVideo; }
- (CMFormatDescriptionRef)formatDescription { return _description; }
- (NSArray<AVFrameRateRange *> *)videoSupportedFrameRateRanges { return _frameRates; }
- (float)videoFieldOfView { return 69.4f; }
- (BOOL)isVideoBinned { return NO; }
- (BOOL)isVideoStabilizationModeSupported:(AVCaptureVideoStabilizationMode)mode { return mode == AVCaptureVideoStabilizationModeOff; }
- (BOOL)isVideoStabilizationSupported { return NO; }
- (CGFloat)videoMaxZoomFactor { return 16; }
- (CGFloat)videoZoomFactorUpscaleThreshold { return 2; }
- (CMTime)minExposureDuration { return CMTimeMake(1, 10000); }
- (CMTime)maxExposureDuration { return CMTimeMake(1, 3); }
- (float)minISO { return 25; }
- (float)maxISO { return 3200; }
- (BOOL)isVideoHDRSupported { return NO; }
- (CMVideoDimensions)highResolutionStillImageDimensions { return _dimensions; }
- (NSArray<NSValue *> *)supportedMaxPhotoDimensions { return @[[NSValue valueWithCMVideoDimensions:_dimensions]]; }
- (NSArray<NSNumber *> *)supportedColorSpaces { return @[@(AVCaptureColorSpace_sRGB)]; }
- (AVCaptureAutoFocusSystem)autoFocusSystem { return AVCaptureAutoFocusSystemPhaseDetection; }
- (BOOL)isMultiCamSupported { return NO; }
- (BOOL)isHighestPhotoQualitySupported { return YES; }
- (BOOL)isHighPhotoQualitySupported { return YES; }
- (NSArray *)supportedDepthDataFormats { return @[]; }
- (NSArray *)secondaryNativeResolutionZoomFactors { return @[]; }
- (NSArray *)supportedVideoZoomFactorsForDepthDataDelivery { return @[]; }
- (NSArray *)unsupportedCaptureOutputClasses { return @[]; }
- (BOOL)isCenterStageSupported { return NO; }
- (BOOL)isPortraitEffectSupported { return NO; }
- (BOOL)isGlobalToneMappingSupported { return NO; }
- (NSString *)description {
    return [NSString stringWithFormat:@"<VFFormat '420f' %dx%d, { 1-%.0f fps }>", _dimensions.width, _dimensions.height, _frameRates.firstObject.maxFrameRate];
}
@end

// MARK: - Device

@implementation VFCaptureDevice {
    AVCaptureDevicePosition _position;
    NSArray<VFFormat *> *_formats;
    VFFormat *_activeFormat;
    CMTime _minFrameDuration, _maxFrameDuration;
    CGFloat _zoom;
    AVCaptureFocusMode _focusMode;
    CGPoint _focusPoint;
    float _lensPosition;
    AVCaptureExposureMode _exposureMode;
    CGPoint _exposurePoint;
    CMTime _exposureDuration;
    float _iso;
    float _bias;
    AVCaptureWhiteBalanceMode _whiteBalanceMode;
    BOOL _subjectAreaMonitoring;
    AVCaptureColorSpace _colorSpace;
    dispatch_source_t _rampTimer;
}

+ (void)initialize { if (self == [VFCaptureDevice class]) VFInstallStubs(self); }

+ (instancetype)deviceAt:(AVCaptureDevicePosition)position {
    VFCaptureDevice *device = VFCreateInstance(self);
    device->_position = position;
    device->_formats = @[
        [VFFormat formatWithWidth:1280 height:720 maxFrameRate:60],
        [VFFormat formatWithWidth:1920 height:1080 maxFrameRate:60],
        [VFFormat formatWithWidth:1920 height:1440 maxFrameRate:30],
        [VFFormat formatWithWidth:3840 height:2160 maxFrameRate:30],
        [VFFormat formatWithWidth:4032 height:3024 maxFrameRate:30],
    ];
    device->_activeFormat = device->_formats.lastObject;
    device->_minFrameDuration = CMTimeMake(1, 30);
    device->_maxFrameDuration = CMTimeMake(1, 30);
    device->_zoom = 1;
    device->_focusMode = AVCaptureFocusModeContinuousAutoFocus;
    device->_focusPoint = CGPointMake(0.5, 0.5);
    device->_lensPosition = 0.5f;
    device->_exposureMode = AVCaptureExposureModeContinuousAutoExposure;
    device->_exposurePoint = CGPointMake(0.5, 0.5);
    device->_exposureDuration = CMTimeMake(1, 60);
    device->_iso = 100;
    device->_whiteBalanceMode = AVCaptureWhiteBalanceModeContinuousAutoWhiteBalance;
    device->_colorSpace = AVCaptureColorSpace_sRGB;
    return device;
}

+ (VFCaptureDevice *)backCamera {
    static VFCaptureDevice *device;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ device = [self deviceAt:AVCaptureDevicePositionBack]; });
    return device;
}
+ (VFCaptureDevice *)frontCamera {
    static VFCaptureDevice *device;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ device = [self deviceAt:AVCaptureDevicePositionFront]; });
    return device;
}
+ (NSArray<VFCaptureDevice *> *)allDevices { return @[self.backCamera, self.frontCamera]; }

- (NSString *)description { return [NSString stringWithFormat:@"<VFCaptureDevice: %p [%@][%@]>", self, self.localizedName, self.uniqueID]; }

// MARK: Identity
- (NSString *)uniqueID { return _position == AVCaptureDevicePositionFront ? @"com.viewfinder.camera.front" : @"com.viewfinder.camera.back"; }
- (NSString *)modelID { return @"Viewfinder Virtual Camera"; }
- (NSString *)localizedName { return _position == AVCaptureDevicePositionFront ? @"Front Camera" : @"Back Camera"; }
- (NSString *)manufacturer { return @"Viewfinder"; }
- (AVCaptureDeviceType)deviceType { return AVCaptureDeviceTypeBuiltInWideAngleCamera; }
- (AVCaptureDevicePosition)position { return _position; }
- (BOOL)hasMediaType:(AVMediaType)mediaType { return [mediaType isEqualToString:AVMediaTypeVideo]; }
- (BOOL)supportsAVCaptureSessionPreset:(AVCaptureSessionPreset)preset { return YES; }
- (BOOL)isConnected { return YES; }
- (BOOL)isSuspended { return NO; }
- (BOOL)isInUseByAnotherApplication { return NO; }
- (BOOL)isVirtualDevice { return NO; }
- (NSArray *)constituentDevices { return @[]; }
- (NSArray *)virtualDeviceSwitchOverVideoZoomFactors { return @[]; }
- (nullable AVCaptureDevice *)activePrimaryConstituentDevice { return nil; }
- (NSArray *)supportedFallbackPrimaryConstituentDevices { return @[]; }
- (nullable AVCaptureDevice *)companionDeskViewCamera { return nil; }
- (BOOL)isContinuityCamera { return NO; }
- (BOOL)lockForConfiguration:(NSError **)error { return YES; }
- (void)unlockForConfiguration {}

// MARK: Formats
- (NSArray<AVCaptureDeviceFormat *> *)formats { return _formats; }
- (AVCaptureDeviceFormat *)activeFormat { @synchronized (self) { return _activeFormat; } }
- (void)setActiveFormat:(AVCaptureDeviceFormat *)format {
    if (![format isKindOfClass:[VFFormat class]]) return;
    @synchronized (self) { _activeFormat = (VFFormat *)format; }
}
- (CMTime)activeVideoMinFrameDuration { return _minFrameDuration; }
- (void)setActiveVideoMinFrameDuration:(CMTime)duration { _minFrameDuration = duration; }
- (CMTime)activeVideoMaxFrameDuration { return _maxFrameDuration; }
- (void)setActiveVideoMaxFrameDuration:(CMTime)duration { _maxFrameDuration = duration; }
- (AVCaptureColorSpace)activeColorSpace { return _colorSpace; }
- (void)setActiveColorSpace:(AVCaptureColorSpace)colorSpace { _colorSpace = colorSpace; }
- (nullable AVCaptureDeviceFormat *)activeDepthDataFormat { return nil; }
- (NSArray *)activeFormatPreviewFormats { return @[]; }

// MARK: Zoom
- (CGFloat)videoZoomFactor { @synchronized (self) { return _zoom; } }
- (void)setVideoZoomFactor:(CGFloat)factor {
    [self cancelRamp];
    [self applyZoom:factor];
}
- (void)applyZoom:(CGFloat)factor {
    factor = MAX(self.minAvailableVideoZoomFactor, MIN(factor, self.maxAvailableVideoZoomFactor));
    @synchronized (self) { _zoom = factor; }
}
- (CGFloat)vfZoom { return self.videoZoomFactor; }
- (CGFloat)minAvailableVideoZoomFactor { return 1; }
- (CGFloat)maxAvailableVideoZoomFactor { return 10; }
- (CGFloat)displayVideoZoomFactorMultiplier { return 1; }
- (CGFloat)dualCameraSwitchOverVideoZoomFactor { return 1; }
- (BOOL)isRampingVideoZoom { @synchronized (self) { return _rampTimer != nil; } }
- (void)rampToVideoZoomFactor:(CGFloat)factor withRate:(float)rate {
    [self cancelRamp];
    CGFloat target = MAX(1, MIN(factor, self.maxAvailableVideoZoomFactor));
    double doublingsPerSecond = MAX(rate, 0.1);
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    __weak VFCaptureDevice *weakSelf = self;
    __block CFTimeInterval last = CACurrentMediaTime();
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 60, NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        VFCaptureDevice *device = weakSelf;
        if (!device) return;
        CFTimeInterval now = CACurrentMediaTime();
        double step = pow(2, doublingsPerSecond * (now - last));
        last = now;
        CGFloat current = device.videoZoomFactor;
        CGFloat next = target > current ? MIN(current * step, target) : MAX(current / step, target);
        [device willChangeValueForKey:@"videoZoomFactor"];
        [device applyZoom:next];
        [device didChangeValueForKey:@"videoZoomFactor"];
        if (next == target) [device cancelRamp];
    });
    @synchronized (self) { _rampTimer = timer; }
    dispatch_resume(timer);
}
- (void)cancelVideoZoomRamp { [self cancelRamp]; }
- (void)cancelRamp {
    dispatch_source_t timer;
    @synchronized (self) { timer = _rampTimer; _rampTimer = nil; }
    if (timer) dispatch_source_cancel(timer);
}

// MARK: Focus
- (BOOL)isFocusModeSupported:(AVCaptureFocusMode)mode { return YES; }
- (AVCaptureFocusMode)focusMode { return _focusMode; }
- (void)setFocusMode:(AVCaptureFocusMode)mode { _focusMode = mode; }
- (BOOL)isFocusPointOfInterestSupported { return YES; }
- (CGPoint)focusPointOfInterest { return _focusPoint; }
- (void)setFocusPointOfInterest:(CGPoint)point { _focusPoint = point; }
- (BOOL)isAdjustingFocus { return NO; }
- (float)lensPosition { return _lensPosition; }
- (BOOL)isLockingFocusWithCustomLensPositionSupported { return YES; }
- (void)setFocusModeLockedWithLensPosition:(float)lensPosition completionHandler:(void (^)(CMTime))handler {
    _focusMode = AVCaptureFocusModeLocked;
    if (lensPosition >= 0 && lensPosition <= 1) _lensPosition = lensPosition;
    [self completeSoon:handler];
}
- (BOOL)isSmoothAutoFocusSupported { return NO; }
- (BOOL)isSmoothAutoFocusEnabled { return NO; }
- (BOOL)isAutoFocusRangeRestrictionSupported { return NO; }
- (NSInteger)minimumFocusDistance { return 100; }
- (BOOL)isFaceDrivenAutoFocusEnabled { return NO; }
- (BOOL)automaticallyAdjustsFaceDrivenAutoFocusEnabled { return NO; }
- (BOOL)isSubjectAreaChangeMonitoringEnabled { return _subjectAreaMonitoring; }
- (void)setSubjectAreaChangeMonitoringEnabled:(BOOL)enabled { _subjectAreaMonitoring = enabled; }

// MARK: Exposure
- (BOOL)isExposureModeSupported:(AVCaptureExposureMode)mode { return YES; }
- (AVCaptureExposureMode)exposureMode { return _exposureMode; }
- (void)setExposureMode:(AVCaptureExposureMode)mode { _exposureMode = mode; }
- (BOOL)isExposurePointOfInterestSupported { return YES; }
- (CGPoint)exposurePointOfInterest { return _exposurePoint; }
- (void)setExposurePointOfInterest:(CGPoint)point { _exposurePoint = point; }
- (BOOL)isAdjustingExposure { return NO; }
- (float)lensAperture { return 1.78f; }
- (CMTime)exposureDuration { return _exposureDuration; }
- (float)ISO { return _iso; }
- (CMTime)activeMaxExposureDuration { return CMTimeMake(1, 3); }
- (void)setActiveMaxExposureDuration:(CMTime)duration {}
- (void)setExposureModeCustomWithDuration:(CMTime)duration ISO:(float)ISO completionHandler:(void (^)(CMTime))handler {
    _exposureMode = AVCaptureExposureModeCustom;
    if (CMTIME_IS_VALID(duration) && CMTimeCompare(duration, AVCaptureExposureDurationCurrent) != 0) _exposureDuration = duration;
    if (ISO != AVCaptureISOCurrent) _iso = ISO;
    [self completeSoon:handler];
}
- (float)exposureTargetBias { return _bias; }
- (float)minExposureTargetBias { return -8; }
- (float)maxExposureTargetBias { return 8; }
- (float)exposureTargetOffset { return 0; }
- (void)setExposureTargetBias:(float)bias completionHandler:(void (^)(CMTime))handler {
    if (bias != AVCaptureExposureTargetBiasCurrent) _bias = MAX(-8, MIN(bias, 8));
    [self completeSoon:handler];
}
- (float)vfExposureEV {
    float ev = _bias;
    if (_exposureMode == AVCaptureExposureModeCustom) {
        double seconds = CMTimeGetSeconds(_exposureDuration);
        if (seconds > 0 && _iso > 0) ev += (float)log2((seconds * 60.0) * (_iso / 100.0));
    }
    return ev;
}
- (BOOL)isLowLightBoostSupported { return NO; }
- (BOOL)isLowLightBoostEnabled { return NO; }
- (BOOL)isVideoHDREnabled { return NO; }
- (BOOL)automaticallyAdjustsVideoHDREnabled { return YES; }
- (BOOL)isGlobalToneMappingEnabled { return NO; }
- (BOOL)isGeometricDistortionCorrectionSupported { return NO; }
- (BOOL)isCenterStageActive { return NO; }
- (BOOL)isPortraitEffectActive { return NO; }
- (BOOL)isStudioLightActive { return NO; }

// MARK: White balance
- (BOOL)isWhiteBalanceModeSupported:(AVCaptureWhiteBalanceMode)mode { return YES; }
- (AVCaptureWhiteBalanceMode)whiteBalanceMode { return _whiteBalanceMode; }
- (void)setWhiteBalanceMode:(AVCaptureWhiteBalanceMode)mode { _whiteBalanceMode = mode; }
- (BOOL)isAdjustingWhiteBalance { return NO; }
- (AVCaptureWhiteBalanceGains)deviceWhiteBalanceGains { return (AVCaptureWhiteBalanceGains){1, 1, 1}; }
- (AVCaptureWhiteBalanceGains)grayWorldDeviceWhiteBalanceGains { return (AVCaptureWhiteBalanceGains){1, 1, 1}; }
- (float)maxWhiteBalanceGain { return 4; }
- (BOOL)isLockingWhiteBalanceWithCustomDeviceGainsSupported { return YES; }
- (void)setWhiteBalanceModeLockedWithDeviceWhiteBalanceGains:(AVCaptureWhiteBalanceGains)gains completionHandler:(void (^)(CMTime))handler {
    _whiteBalanceMode = AVCaptureWhiteBalanceModeLocked;
    [self completeSoon:handler];
}
- (AVCaptureWhiteBalanceTemperatureAndTintValues)temperatureAndTintValuesForDeviceWhiteBalanceGains:(AVCaptureWhiteBalanceGains)gains {
    return (AVCaptureWhiteBalanceTemperatureAndTintValues){5500, 0};
}
- (AVCaptureWhiteBalanceGains)deviceWhiteBalanceGainsForTemperatureAndTintValues:(AVCaptureWhiteBalanceTemperatureAndTintValues)values {
    return (AVCaptureWhiteBalanceGains){1, 1, 1};
}
- (AVCaptureWhiteBalanceChromaticityValues)chromaticityValuesForDeviceWhiteBalanceGains:(AVCaptureWhiteBalanceGains)gains {
    return (AVCaptureWhiteBalanceChromaticityValues){0.3127f, 0.3290f};
}

// MARK: Flash and torch
- (BOOL)hasFlash { return NO; }
- (BOOL)isFlashAvailable { return NO; }
- (BOOL)hasTorch { return NO; }
- (BOOL)isTorchAvailable { return NO; }
- (BOOL)isTorchActive { return NO; }
- (float)torchLevel { return 0; }
- (AVCaptureTorchMode)torchMode { return AVCaptureTorchModeOff; }
- (void)setTorchMode:(AVCaptureTorchMode)mode {}
- (BOOL)isTorchModeSupported:(AVCaptureTorchMode)mode { return mode == AVCaptureTorchModeOff; }
- (AVCaptureFlashMode)flashMode { return AVCaptureFlashModeOff; }
- (void)setFlashMode:(AVCaptureFlashMode)mode {}
- (BOOL)isFlashModeSupported:(AVCaptureFlashMode)mode { return mode == AVCaptureFlashModeOff; }

// MARK: Helpers
- (void)completeSoon:(void (^)(CMTime))handler {
    if (!handler) return;
    CMTime now = CMClockGetTime(CMClockGetHostTimeClock());
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ handler(now); });
}
@end

// MARK: - Device input

@implementation VFDeviceInput {
    VFCaptureDevice *_device;
}
+ (void)initialize { if (self == [VFDeviceInput class]) VFInstallStubs(self); }
+ (instancetype)inputWithVFDevice:(VFCaptureDevice *)device {
    VFDeviceInput *input = VFCreateInstance(self);
    input->_device = device;
    return input;
}
- (AVCaptureDevice *)device { return _device; }
- (NSArray<AVCaptureInputPort *> *)ports { return @[]; }
- (NSString *)description { return [NSString stringWithFormat:@"<VFDeviceInput: %p [%@]>", self, _device.localizedName]; }
- (BOOL)isEqual:(id)object { return self == object; }
- (NSUInteger)hash { return (NSUInteger)self; }
@end

// MARK: - Connection

static CGFloat rotationForOrientation(AVCaptureVideoOrientation orientation) {
    switch (orientation) {
        case AVCaptureVideoOrientationPortrait: return 90;
        case AVCaptureVideoOrientationPortraitUpsideDown: return 270;
        case AVCaptureVideoOrientationLandscapeLeft: return 180;
        default: return 0;
    }
}
static AVCaptureVideoOrientation orientationForRotation(CGFloat rotation) {
    long angle = lround(rotation) % 360;
    if (angle < 0) angle += 360;
    switch (angle) {
        case 90: return AVCaptureVideoOrientationPortrait;
        case 180: return AVCaptureVideoOrientationLandscapeLeft;
        case 270: return AVCaptureVideoOrientationPortraitUpsideDown;
        default: return AVCaptureVideoOrientationLandscapeRight;
    }
}

@implementation VFConnection {
    CGFloat _rotation;
    BOOL _mirrored;
    BOOL _autoMirror;
    BOOL _enabled;
    AVCaptureVideoStabilizationMode _stabilization;
}
@synthesize vfOutput = _vfOutput, vfPreviewLayer = _vfPreviewLayer;
+ (void)initialize { if (self == [VFConnection class]) VFInstallStubs(self); }
+ (instancetype)connectionForOutput:(AVCaptureOutput *)output previewLayer:(AVCaptureVideoPreviewLayer *)layer rotation:(CGFloat)rotation {
    VFConnection *connection = VFCreateInstance(self);
    connection->_vfOutput = output;
    connection->_vfPreviewLayer = layer;
    connection->_rotation = rotation;
    connection->_autoMirror = YES;
    connection->_enabled = YES;
    return connection;
}
- (NSString *)description { return [NSString stringWithFormat:@"<VFConnection: %p rotation=%.0f mirrored=%d>", self, _rotation, self.isVideoMirrored]; }

- (CGFloat)vfRotation { @synchronized (self) { return _rotation; } }
- (void)setVfRotation:(CGFloat)rotation { @synchronized (self) { _rotation = rotation; } }
- (BOOL)vfMirrored { return self.isVideoMirrored; }
- (void)setVfMirrored:(BOOL)mirrored { @synchronized (self) { _mirrored = mirrored; } }
- (BOOL)vfAutoMirror { @synchronized (self) { return _autoMirror; } }
- (void)setVfAutoMirror:(BOOL)autoMirror { @synchronized (self) { _autoMirror = autoMirror; } }

- (NSArray<AVCaptureInputPort *> *)inputPorts { return @[]; }
- (nullable AVCaptureOutput *)output { return self.vfOutput; }
- (nullable AVCaptureVideoPreviewLayer *)videoPreviewLayer { return self.vfPreviewLayer; }
- (BOOL)isEnabled { @synchronized (self) { return _enabled; } }
- (void)setEnabled:(BOOL)enabled { @synchronized (self) { _enabled = enabled; } }
- (BOOL)isActive { return YES; }
- (NSArray *)audioChannels { return @[]; }

- (BOOL)isVideoOrientationSupported { return YES; }
- (AVCaptureVideoOrientation)videoOrientation { return orientationForRotation(self.vfRotation); }
- (void)setVideoOrientation:(AVCaptureVideoOrientation)orientation { self.vfRotation = rotationForOrientation(orientation); }
- (BOOL)isVideoRotationAngleSupported:(CGFloat)angle { return fmod(angle, 90) == 0; }
- (CGFloat)videoRotationAngle { return self.vfRotation; }
- (void)setVideoRotationAngle:(CGFloat)angle { self.vfRotation = angle; }

- (BOOL)isVideoMirroringSupported { return YES; }
- (BOOL)automaticallyAdjustsVideoMirroring { return self.vfAutoMirror; }
- (void)setAutomaticallyAdjustsVideoMirroring:(BOOL)value { self.vfAutoMirror = value; }
- (BOOL)isVideoMirrored {
    if (!self.vfAutoMirror) { @synchronized (self) { return _mirrored; } }
    // Like a real front camera: the preview and recorded movies are mirrored,
    // data output frames and photos are not.
    AVCaptureSession *session = self.vfPreviewLayer.session ?: (self.vfOutput ? VFSessionForOutput(self.vfOutput) : nil);
    BOOL front = VFExistingStateForSession(session).videoDevice.position == AVCaptureDevicePositionFront;
    return front && (self.vfPreviewLayer != nil || [self.vfOutput isKindOfClass:[AVCaptureMovieFileOutput class]]);
}
- (void)setVideoMirrored:(BOOL)mirrored { self.vfMirrored = mirrored; }

- (BOOL)isVideoStabilizationSupported { return NO; }
- (AVCaptureVideoStabilizationMode)preferredVideoStabilizationMode { return _stabilization; }
- (void)setPreferredVideoStabilizationMode:(AVCaptureVideoStabilizationMode)mode { _stabilization = mode; }
- (AVCaptureVideoStabilizationMode)activeVideoStabilizationMode { return AVCaptureVideoStabilizationModeOff; }
- (BOOL)isVideoStabilizationEnabled { return NO; }
- (BOOL)isVideoMinFrameDurationSupported { return NO; }
- (BOOL)isVideoMaxFrameDurationSupported { return NO; }
- (CGFloat)videoMaxScaleAndCropFactor { return 1; }
- (CGFloat)videoScaleAndCropFactor { return 1; }
- (BOOL)isCameraIntrinsicMatrixDeliverySupported { return NO; }
- (BOOL)isCameraIntrinsicMatrixDeliveryEnabled { return NO; }
- (BOOL)isVideoFieldModeSupported { return NO; }
@end

// MARK: - Photos

@implementation VFResolvedPhotoSettings {
    int64_t _uniqueID;
    CMVideoDimensions _dimensions;
}
+ (void)initialize { if (self == [VFResolvedPhotoSettings class]) VFInstallStubs(self); }
+ (instancetype)settingsWithUniqueID:(int64_t)uniqueID dimensions:(CMVideoDimensions)dimensions {
    VFResolvedPhotoSettings *settings = VFCreateInstance(self);
    settings->_uniqueID = uniqueID;
    settings->_dimensions = dimensions;
    return settings;
}
- (int64_t)uniqueID { return _uniqueID; }
- (CMVideoDimensions)photoDimensions { return _dimensions; }
- (CMVideoDimensions)previewDimensions { return (CMVideoDimensions){0, 0}; }
- (CMVideoDimensions)embeddedThumbnailDimensions { return (CMVideoDimensions){0, 0}; }
- (BOOL)isFlashEnabled { return NO; }
- (BOOL)isRedEyeReductionEnabled { return NO; }
- (BOOL)isStillImageStabilizationEnabled { return NO; }
- (BOOL)isDualCameraFusionEnabled { return NO; }
- (BOOL)isVirtualDeviceFusionEnabled { return NO; }
- (NSUInteger)expectedPhotoCount { return 1; }
- (CMTimeRange)photoProcessingTimeRange { return CMTimeRangeMake(kCMTimeZero, CMTimeMake(1, 10)); }
- (NSString *)description { return [NSString stringWithFormat:@"<VFResolvedPhotoSettings uniqueID=%lld %dx%d>", _uniqueID, _dimensions.width, _dimensions.height]; }
@end

@implementation VFPhoto {
    NSData *_data;
    CGImageRef _image;
    CVPixelBufferRef _pixelBuffer;
    NSDictionary *_metadata;
    AVCaptureResolvedPhotoSettings *_settings;
    CMTime _timestamp;
}
+ (void)initialize { if (self == [VFPhoto class]) VFInstallStubs(self); }
+ (instancetype)photoWithData:(NSData *)data image:(CGImageRef)image pixelBuffer:(CVPixelBufferRef)pixelBuffer metadata:(NSDictionary *)metadata resolvedSettings:(AVCaptureResolvedPhotoSettings *)settings timestamp:(CMTime)timestamp {
    VFPhoto *photo = VFCreateInstance(self);
    photo->_data = data;
    photo->_image = CGImageRetain(image);
    photo->_pixelBuffer = pixelBuffer ? CVPixelBufferRetain(pixelBuffer) : NULL;
    photo->_metadata = metadata;
    photo->_settings = settings;
    photo->_timestamp = timestamp;
    return photo;
}
- (void)dealloc {
    CGImageRelease(_image);
    if (_pixelBuffer) CVPixelBufferRelease(_pixelBuffer);
}
- (NSString *)description { return [NSString stringWithFormat:@"<VFPhoto: %p %zux%zu>", self, CGImageGetWidth(_image), CGImageGetHeight(_image)]; }
- (nullable NSData *)fileDataRepresentation { return _data; }
- (nullable NSData *)fileDataRepresentationWithCustomizer:(id)customizer { return _data; }
- (nullable NSData *)fileDataRepresentationWithReplacementMetadata:(id)metadata replacementEmbeddedThumbnailPhotoFormat:(id)format replacementEmbeddedThumbnailPixelBuffer:(CVPixelBufferRef)buffer replacementDepthData:(id)depth { return _data; }
- (nullable CGImageRef)CGImageRepresentation { return _image; }
- (nullable CGImageRef)previewCGImageRepresentation { return NULL; }
- (nullable CVPixelBufferRef)pixelBuffer { return _pixelBuffer; }
- (nullable CVPixelBufferRef)previewPixelBuffer { return NULL; }
- (NSDictionary<NSString *, id> *)metadata { return _metadata; }
- (AVCaptureResolvedPhotoSettings *)resolvedSettings { return _settings; }
- (CMTime)timestamp { return _timestamp; }
- (NSInteger)photoCount { return 1; }
- (NSInteger)sequenceCount { return 1; }
- (BOOL)isRawPhoto { return NO; }
- (nullable AVCaptureDeviceType)sourceDeviceType { return AVCaptureDeviceTypeBuiltInWideAngleCamera; }
@end

// MARK: - Machine readable codes

@implementation VFMachineReadableCode {
    AVMetadataObjectType _type;
    NSString *_string;
    CGRect _bounds;
    NSArray<NSDictionary *> *_corners;
    CMTime _time;
}
+ (void)initialize { if (self == [VFMachineReadableCode class]) VFInstallStubs(self); }
+ (instancetype)codeWithType:(AVMetadataObjectType)type string:(NSString *)string bounds:(CGRect)bounds corners:(NSArray<NSDictionary *> *)corners time:(CMTime)time {
    VFMachineReadableCode *code = VFCreateInstance(self);
    code->_type = type;
    code->_string = [string copy];
    code->_bounds = bounds;
    code->_corners = corners;
    code->_time = time;
    return code;
}
- (AVMetadataObjectType)type { return _type; }
- (nullable NSString *)stringValue { return _string; }
- (CGRect)bounds { return _bounds; }
- (NSArray<NSDictionary *> *)corners { return _corners; }
- (CMTime)time { return _time; }
- (CMTime)duration { return kCMTimeInvalid; }
- (nullable id)descriptor { return nil; }
- (NSString *)description { return [NSString stringWithFormat:@"<VFMachineReadableCode %@ \"%@\">", _type, _string]; }
@end
