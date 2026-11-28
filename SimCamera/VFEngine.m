//
//  VFEngine.m
//  ViewfinderSimCamera
//
//  Runs the sessions that use a virtual camera: each new frame goes to their
//  preview layers, video data outputs, metadata outputs and recordings, turned
//  the way each connection asks. Photos come from the newest frame.
//

#import "VFInternal.h"
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <Vision/Vision.h>
#import <objc/runtime.h>

// MARK: - Shared state

static NSRecursiveLock *stateLock(void) {
    static NSRecursiveLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSRecursiveLock new]; });
    return lock;
}
void VFLock(void) { [stateLock() lock]; }
void VFUnlock(void) { [stateLock() unlock]; }

@implementation VFSessionState
- (instancetype)init {
    if ((self = [super init])) {
        _inputs = [NSMutableArray array];
        _previewLayers = [NSHashTable weakObjectsHashTable];
    }
    return self;
}
- (VFCaptureDevice *)videoDevice {
    VFLock();
    VFCaptureDevice *device = (VFCaptureDevice *)_inputs.firstObject.device;
    VFUnlock();
    return device;
}
@end

@interface VFWeakBox : NSObject
@property (nonatomic, weak) id object;
@end
@implementation VFWeakBox
@end

@implementation VFOutputSettings
- (instancetype)init {
    if ((self = [super init])) {
        _movieOutputSettings = [NSMutableDictionary dictionary];
        _rectOfInterest = CGRectMake(0, 0, 1, 1);
    }
    return self;
}
@end

static const void *kStateKey = &kStateKey;
static const void *kOutputSessionKey = &kOutputSessionKey;
static const void *kConnectionKey = &kConnectionKey;
static const void *kSettingsKey = &kSettingsKey;
static const void *kContentLayerKey = &kContentLayerKey;

VFSessionState *VFStateForSession(AVCaptureSession *session) {
    VFLock();
    VFSessionState *state = objc_getAssociatedObject(session, kStateKey);
    if (!state) {
        state = [VFSessionState new];
        state.session = session;
        objc_setAssociatedObject(session, kStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    VFUnlock();
    return state;
}

VFSessionState *VFExistingStateForSession(AVCaptureSession *session) {
    if (!session) return nil;
    VFLock();
    VFSessionState *state = objc_getAssociatedObject(session, kStateKey);
    VFUnlock();
    return state;
}

BOOL VFSessionHasVirtualCamera(AVCaptureSession *session) {
    VFSessionState *state = VFExistingStateForSession(session);
    if (!state) return NO;
    VFLock();
    BOOL has = state.inputs.count > 0;
    VFUnlock();
    return has;
}

AVCaptureSession *VFSessionForOutput(AVCaptureOutput *output) {
    VFLock();
    VFWeakBox *box = objc_getAssociatedObject(output, kOutputSessionKey);
    AVCaptureSession *session = box.object;
    VFUnlock();
    return session;
}

void VFSetSessionForOutput(AVCaptureOutput *output, AVCaptureSession *session) {
    VFLock();
    VFWeakBox *box = [VFWeakBox new];
    box.object = session;
    objc_setAssociatedObject(output, kOutputSessionKey, session ? box : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    VFUnlock();
}

VFConnection *VFConnectionForOutput(AVCaptureOutput *output) {
    VFLock();
    VFConnection *connection = objc_getAssociatedObject(output, kConnectionKey);
    if (!connection) {
        // Data outputs deliver the sensor's landscape picture; photos and
        // movies come out upright for a phone held in portrait.
        CGFloat rotation = [output isKindOfClass:[AVCaptureVideoDataOutput class]] || [output isKindOfClass:[AVCaptureMetadataOutput class]] ? 0 : 90;
        connection = [VFConnection connectionForOutput:output previewLayer:nil rotation:rotation];
        objc_setAssociatedObject(output, kConnectionKey, connection, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    VFUnlock();
    return connection;
}

VFConnection *VFConnectionForPreviewLayer(AVCaptureVideoPreviewLayer *layer) {
    VFLock();
    VFConnection *connection = objc_getAssociatedObject(layer, kConnectionKey);
    if (!connection) {
        connection = [VFConnection connectionForOutput:nil previewLayer:layer rotation:90];
        objc_setAssociatedObject(layer, kConnectionKey, connection, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    VFUnlock();
    return connection;
}

VFOutputSettings *VFSettingsForOutput(id output) {
    VFLock();
    VFOutputSettings *settings = objc_getAssociatedObject(output, kSettingsKey);
    if (!settings) {
        settings = [VFOutputSettings new];
        objc_setAssociatedObject(output, kSettingsKey, settings, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    VFUnlock();
    return settings;
}

// MARK: - Recording

@interface VFRecording : NSObject
@property (nonatomic, strong) AVAssetWriter *writer;
@property (nonatomic, strong) AVAssetWriterInput *input;
@property (nonatomic, strong) AVAssetWriterInputPixelBufferAdaptor *adaptor;
@property (nonatomic, strong) NSURL *url;
@property (nonatomic, weak) id<AVCaptureFileOutputRecordingDelegate> delegate;
@property (nonatomic, strong) VFConnection *connection;
@property (nonatomic) VFRenderSpec spec;
@property (nonatomic) CMTime start;
@property (nonatomic) CMTime last;
@property (nonatomic) BOOL started;
@property (nonatomic) BOOL stopping;
@end
@implementation VFRecording
@end

// MARK: - Engine

@implementation VFEngine {
    dispatch_queue_t _queue;
    dispatch_queue_t _photoQueue;
    NSHashTable<AVCaptureSession *> *_runningSessions;
    NSMapTable<AVCaptureMovieFileOutput *, VFRecording *> *_recordings;
    NSMapTable<AVCaptureOutput *, NSNumber *> *_inFlight;
    NSMapTable<AVCaptureMetadataOutput *, NSNumber *> *_lastScan;
    BOOL _busy;
    BOOL _feedRunning;
}

+ (instancetype)shared {
    static VFEngine *engine;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ engine = [VFEngine new]; });
    return engine;
}

- (instancetype)init {
    if ((self = [super init])) {
        _queue = dispatch_queue_create("com.viewfinder.engine", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        _photoQueue = dispatch_queue_create("com.viewfinder.photo", DISPATCH_QUEUE_SERIAL);
        _runningSessions = [NSHashTable weakObjectsHashTable];
        _recordings = [NSMapTable weakToStrongObjectsMapTable];
        _inFlight = [NSMapTable weakToStrongObjectsMapTable];
        _lastScan = [NSMapTable weakToStrongObjectsMapTable];
    }
    return self;
}

// MARK: Sessions

- (void)sessionDidStart:(AVCaptureSession *)session {
    VFLock();
    [_runningSessions addObject:session];
    BOOL startFeed = !_feedRunning;
    _feedRunning = YES;
    VFUnlock();
    if (startFeed) {
        __weak VFEngine *weakSelf = self;
        [VFFeedClient.shared startWithHandler:^(CVPixelBufferRef frame) { [weakSelf frameArrived:frame]; }];
    }
    VFLog(@"Session started with %@.", VFExistingStateForSession(session).videoDevice.localizedName);
}

- (void)sessionDidStop:(AVCaptureSession *)session {
    VFLock();
    [_runningSessions removeObject:session];
    VFUnlock();
    // Keep the feed warm briefly: apps often stop and restart while switching cameras.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), _queue, ^{
        VFLock();
        BOOL idle = self->_runningSessions.allObjects.count == 0 && self->_recordings.count == 0;
        if (idle && self->_feedRunning) {
            self->_feedRunning = NO;
            [VFFeedClient.shared stop];
        }
        VFUnlock();
    });
}

// MARK: Frames

- (void)frameArrived:(CVPixelBufferRef)frame {
    VFLock();
    BOOL busy = _busy;
    if (!busy) _busy = YES;
    VFUnlock();
    // Late frames are dropped rather than queued, as a real camera does.
    if (busy) return;

    CVPixelBufferRetain(frame);
    dispatch_async(_queue, ^{
        @autoreleasepool {
            [self processFrame:frame];
        }
        CVPixelBufferRelease(frame);
        VFLock();
        self->_busy = NO;
        VFUnlock();
    });
}

- (VFRenderSpec)baseSpecForSession:(AVCaptureSession *)session state:(VFSessionState *)state {
    VFCaptureDevice *device = state.videoDevice;
    VFRenderSpec spec = {0};
    spec.sensorSize = VFSensorSizeForPreset(state.preset ?: session.sessionPreset, device);
    spec.zoom = device.vfZoom;
    spec.exposureEV = device.vfExposureEV;
    spec.frontCamera = device.position == AVCaptureDevicePositionFront;
    return spec;
}

- (void)processFrame:(CVPixelBufferRef)frame {
    static BOOL debug;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ debug = getenv("VIEWFINDER_DEBUG") != NULL; });
    static int count;
    static double total, start;
    double began = CACurrentMediaTime();
    if (start == 0) start = began;
    [self processFrameNow:frame];
    if (debug) {
        total += CACurrentMediaTime() - began;
        if (++count % 30 == 0) {
            VFLog(@"%.1f frames/s, %.1f ms per frame", 30 / (CACurrentMediaTime() - start), total / 30 * 1000);
            total = 0;
            start = CACurrentMediaTime();
        }
    }
}

- (void)processFrameNow:(CVPixelBufferRef)frame {
    VFLock();
    NSArray<AVCaptureSession *> *sessions = _runningSessions.allObjects;
    VFUnlock();

    CMTime now = CMClockGetTime(CMClockGetHostTimeClock());
    for (AVCaptureSession *session in sessions) {
        VFSessionState *state = VFExistingStateForSession(session);
        if (!state.running || !state.videoDevice) continue;
        VFRenderSpec base = [self baseSpecForSession:session state:state];

        VFLock();
        NSArray<AVCaptureVideoPreviewLayer *> *layers = state.previewLayers.allObjects;
        VFUnlock();
        for (AVCaptureVideoPreviewLayer *layer in layers) [self showFrame:frame onLayer:layer spec:base];

        for (AVCaptureOutput *output in session.outputs) {
            VFConnection *connection = VFConnectionForOutput(output);
            if (!connection.isEnabled) continue;
            if ([output isKindOfClass:[AVCaptureVideoDataOutput class]]) {
                [self deliverFrame:frame toOutput:(AVCaptureVideoDataOutput *)output connection:connection spec:base time:now];
            } else if ([output isKindOfClass:[AVCaptureMovieFileOutput class]]) {
                [self appendFrame:frame toRecordingOf:(AVCaptureMovieFileOutput *)output time:now];
            } else if ([output isKindOfClass:[AVCaptureMetadataOutput class]]) {
                [self scanFrame:frame forOutput:(AVCaptureMetadataOutput *)output connection:connection time:now];
            }
        }
    }
}

// MARK: Preview layers

static NSString *gravityFor(AVLayerVideoGravity gravity) {
    if ([gravity isEqualToString:AVLayerVideoGravityResizeAspectFill]) return kCAGravityResizeAspectFill;
    if ([gravity isEqualToString:AVLayerVideoGravityResize]) return kCAGravityResize;
    return kCAGravityResizeAspect;
}

- (void)showFrame:(CVPixelBufferRef)frame onLayer:(AVCaptureVideoPreviewLayer *)layer spec:(VFRenderSpec)spec {
    VFConnection *connection = VFConnectionForPreviewLayer(layer);
    if (!connection.isEnabled) return;
    spec.rotation = connection.vfRotation;
    spec.mirrored = connection.isVideoMirrored;
    // The preview needs no more than screen resolution.
    CMVideoDimensions size = spec.sensorSize;
    double scale = MIN(1.0, 1440.0 / MAX(size.width, size.height));
    spec.sensorSize = (CMVideoDimensions){(int32_t)(size.width * scale), (int32_t)(size.height * scale)};

    // A CGImage, not a CVPixelBuffer: the simulator's renderer draws nothing for
    // pixel-buffer layer contents (they work on a device, but the layer stays empty here).
    CIImage *image = VFRenderImage(frame, spec);
    CGColorSpaceRef sRGB = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGImageRef picture = [VFSharedCIContext() createCGImage:image fromRect:image.extent format:kCIFormatBGRA8 colorSpace:sRGB];
    CGColorSpaceRelease(sRGB);
    if (!picture) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        CALayer *content = objc_getAssociatedObject(layer, kContentLayerKey);
        if (!content) {
            content = [CALayer layer];
            content.name = @"ViewfinderPreview";
            [layer addSublayer:content];
            objc_setAssociatedObject(layer, kContentLayerKey, content, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        content.frame = layer.bounds;
        content.contentsGravity = gravityFor(layer.videoGravity);
        content.contents = (__bridge id)picture;
        [CATransaction commit];
        CGImageRelease(picture);
    });
}

// MARK: Video data outputs

static OSType pixelFormatFor(NSDictionary *videoSettings) {
    NSNumber *requested = videoSettings[(id)kCVPixelBufferPixelFormatTypeKey];
    if (!requested) return kCVPixelFormatType_420YpCbCr8BiPlanarFullRange; // the device default
    OSType format = requested.unsignedIntValue;
    switch (format) {
        case kCVPixelFormatType_32BGRA:
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
            return format;
        default:
            return kCVPixelFormatType_32BGRA;
    }
}

static CMSampleBufferRef createSampleBuffer(CVPixelBufferRef buffer, CMTime time) CF_RETURNS_RETAINED {
    CMVideoFormatDescriptionRef description = NULL;
    if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, buffer, &description) != noErr) return NULL;
    CMSampleTimingInfo timing = {CMTimeMake(1, 30), time, kCMTimeInvalid};
    CMSampleBufferRef sample = NULL;
    CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, buffer, description, &timing, &sample);
    CFRelease(description);
    return sample;
}

- (BOOL)claimDelivery:(AVCaptureOutput *)output {
    VFLock();
    BOOL inFlight = [_inFlight objectForKey:output].boolValue;
    if (!inFlight) [_inFlight setObject:@YES forKey:output];
    VFUnlock();
    return !inFlight;
}

- (void)finishDelivery:(AVCaptureOutput *)output {
    VFLock();
    [_inFlight removeObjectForKey:output];
    VFUnlock();
}

- (void)deliverFrame:(CVPixelBufferRef)frame toOutput:(AVCaptureVideoDataOutput *)output connection:(VFConnection *)connection spec:(VFRenderSpec)spec time:(CMTime)time {
    id<AVCaptureVideoDataOutputSampleBufferDelegate> delegate = output.sampleBufferDelegate;
    dispatch_queue_t queue = output.sampleBufferCallbackQueue;
    if (!delegate || !queue || ![delegate respondsToSelector:@selector(captureOutput:didOutputSampleBuffer:fromConnection:)]) return;
    if (output.alwaysDiscardsLateVideoFrames && ![self claimDelivery:output]) return;

    NSDictionary *videoSettings = VFSettingsForOutput(output).videoSettings;
    spec.rotation = connection.vfRotation;
    spec.mirrored = connection.isVideoMirrored;
    CIImage *image = VFRenderImage(frame, spec);

    NSNumber *width = videoSettings[(id)kCVPixelBufferWidthKey], *height = videoSettings[(id)kCVPixelBufferHeightKey];
    if (width.doubleValue > 0 && height.doubleValue > 0) {
        image = [image imageByApplyingTransform:CGAffineTransformMakeScale(width.doubleValue / image.extent.size.width, height.doubleValue / image.extent.size.height)];
    }

    CVPixelBufferRef buffer = VFCreatePixelBuffer(image, pixelFormatFor(videoSettings));
    CMSampleBufferRef sample = buffer ? createSampleBuffer(buffer, time) : NULL;
    if (buffer) CVPixelBufferRelease(buffer);
    if (!sample) { [self finishDelivery:output]; return; }

    BOOL discards = output.alwaysDiscardsLateVideoFrames;
    dispatch_async(queue, ^{
        [delegate captureOutput:output didOutputSampleBuffer:sample fromConnection:connection];
        CFRelease(sample);
        if (discards) [self finishDelivery:output];
    });
}

// MARK: Metadata outputs (barcodes)

static AVMetadataObjectType metadataTypeFor(VNBarcodeSymbology symbology) {
    NSDictionary<VNBarcodeSymbology, AVMetadataObjectType> *types = @{
        VNBarcodeSymbologyQR: AVMetadataObjectTypeQRCode,
        VNBarcodeSymbologyAztec: AVMetadataObjectTypeAztecCode,
        VNBarcodeSymbologyPDF417: AVMetadataObjectTypePDF417Code,
        VNBarcodeSymbologyDataMatrix: AVMetadataObjectTypeDataMatrixCode,
        VNBarcodeSymbologyEAN13: AVMetadataObjectTypeEAN13Code,
        VNBarcodeSymbologyEAN8: AVMetadataObjectTypeEAN8Code,
        VNBarcodeSymbologyUPCE: AVMetadataObjectTypeUPCECode,
        VNBarcodeSymbologyCode128: AVMetadataObjectTypeCode128Code,
        VNBarcodeSymbologyCode39: AVMetadataObjectTypeCode39Code,
        VNBarcodeSymbologyCode93: AVMetadataObjectTypeCode93Code,
        VNBarcodeSymbologyITF14: AVMetadataObjectTypeITF14Code,
        VNBarcodeSymbologyI2of5: AVMetadataObjectTypeInterleaved2of5Code,
    };
    return types[symbology];
}

/// A point in the upright picture (Vision: normalized, origin bottom left) in
/// the sensor's normalized coordinates (origin top left), as metadata uses.
static CGPoint sensorPointFromVision(CGPoint p) { return CGPointMake(1 - p.y, 1 - p.x); }

- (void)scanFrame:(CVPixelBufferRef)frame forOutput:(AVCaptureMetadataOutput *)output connection:(VFConnection *)connection time:(CMTime)time {
    NSArray<AVMetadataObjectType> *wanted = VFSettingsForOutput(output).metadataObjectTypes;
    id<AVCaptureMetadataOutputObjectsDelegate> delegate = output.metadataObjectsDelegate;
    dispatch_queue_t queue = output.metadataObjectsCallbackQueue;
    if (wanted.count == 0 || !delegate || !queue) return;

    // About ten scans a second is plenty, and keeps Vision off the frame path.
    double now = CMTimeGetSeconds(time);
    VFLock();
    double last = [_lastScan objectForKey:output].doubleValue;
    BOOL due = now - last >= 0.1;
    if (due) [_lastScan setObject:@(now) forKey:output];
    VFUnlock();
    if (!due) return;

    VNDetectBarcodesRequest *request = [VNDetectBarcodesRequest new];
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCVPixelBuffer:frame options:@{}];
    if (![handler performRequests:@[request] error:nil]) return;

    NSMutableArray *objects = [NSMutableArray array];
    for (VNBarcodeObservation *observation in request.results) {
        AVMetadataObjectType type = metadataTypeFor(observation.symbology);
        if (!type || ![wanted containsObject:type]) continue;
        NSArray<NSValue *> *visionCorners = @[
            [NSValue valueWithCGPoint:observation.topLeft], [NSValue valueWithCGPoint:observation.topRight],
            [NSValue valueWithCGPoint:observation.bottomRight], [NSValue valueWithCGPoint:observation.bottomLeft],
        ];
        NSMutableArray *corners = [NSMutableArray array];
        CGFloat minX = 1, minY = 1, maxX = 0, maxY = 0;
        for (NSValue *value in visionCorners) {
            CGPoint p = sensorPointFromVision(value.CGPointValue);
            minX = MIN(minX, p.x); maxX = MAX(maxX, p.x); minY = MIN(minY, p.y); maxY = MAX(maxY, p.y);
            [corners addObject:(__bridge_transfer NSDictionary *)CGPointCreateDictionaryRepresentation(p)];
        }
        CGRect bounds = CGRectMake(minX, minY, maxX - minX, maxY - minY);
        [objects addObject:[VFMachineReadableCode codeWithType:type string:observation.payloadStringValue bounds:bounds corners:corners time:time]];
    }
    if (objects.count == 0) return;
    dispatch_async(queue, ^{
        if ([delegate respondsToSelector:@selector(captureOutput:didOutputMetadataObjects:fromConnection:)]) {
            [delegate captureOutput:output didOutputMetadataObjects:objects fromConnection:connection];
        }
    });
}

// MARK: Photos

static CGImagePropertyOrientation exifOrientationFor(CGFloat rotation) {
    long angle = lround(rotation) % 360;
    if (angle < 0) angle += 360;
    switch (angle) {
        case 90: return kCGImagePropertyOrientationRight;
        case 180: return kCGImagePropertyOrientationDown;
        case 270: return kCGImagePropertyOrientationLeft;
        default: return kCGImagePropertyOrientationUp;
    }
}

/// The picture as the sensor holds it, with any mirroring already applied in
/// the direction the viewer will see. Shown with `exifOrientationFor(rotation)`, it is upright.
static CIImage *sensorImage(CVPixelBufferRef frame, VFRenderSpec spec, CGFloat rotation, BOOL mirrored) {
    spec.rotation = rotation;
    spec.mirrored = mirrored;
    CIImage *viewed = VFRenderImage(frame, spec);
    CGImagePropertyOrientation undo;
    switch (exifOrientationFor(rotation)) {
        case kCGImagePropertyOrientationRight: undo = kCGImagePropertyOrientationLeft; break;
        case kCGImagePropertyOrientationLeft: undo = kCGImagePropertyOrientationRight; break;
        case kCGImagePropertyOrientationDown: undo = kCGImagePropertyOrientationDown; break;
        default: undo = kCGImagePropertyOrientationUp; break;
    }
    CIImage *image = [viewed imageByApplyingCGOrientation:undo];
    return [image imageByApplyingTransform:CGAffineTransformMakeTranslation(-image.extent.origin.x, -image.extent.origin.y)];
}

static CMVideoDimensions photoSizeFor(AVCapturePhotoSettings *settings, AVCapturePhotoOutput *output, VFRenderSpec spec) {
    CMVideoDimensions requested = settings.maxPhotoDimensions;
    if (requested.width == 0) requested = VFSettingsForOutput(output).maxPhotoDimensions;
    CMVideoDimensions sensor = spec.sensorSize;
    if (requested.width == 0) return sensor;
    // Keep the sensor's aspect ratio at the requested size.
    double aspect = (double)sensor.width / MAX(sensor.height, 1);
    int32_t width = MAX(requested.width, requested.height);
    return (CMVideoDimensions){width, (int32_t)lround(width / aspect)};
}

- (void)capturePhotoWithOutput:(AVCapturePhotoOutput *)output settings:(AVCapturePhotoSettings *)settings delegate:(id<AVCapturePhotoCaptureDelegate>)delegate {
    AVCaptureSession *session = VFSessionForOutput(output);
    VFSessionState *state = VFExistingStateForSession(session);
    VFConnection *connection = VFConnectionForOutput(output);

    dispatch_async(_photoQueue, ^{
        CVPixelBufferRef frame = NULL;
        for (int attempt = 0; attempt < 100 && !frame; attempt++) {
            frame = [VFFeedClient.shared copyLatestFrame];
            if (!frame) usleep(10000);
        }

        VFRenderSpec spec = [self baseSpecForSession:session state:state];
        CMVideoDimensions size = photoSizeFor(settings, output, spec);
        spec.sensorSize = size;
        CGFloat rotation = connection.vfRotation;
        CGImagePropertyOrientation orientation = exifOrientationFor(rotation);

        NSError *error = nil;
        NSData *data = nil;
        CGImageRef cgImage = NULL;
        CVPixelBufferRef pixelBuffer = NULL;
        NSMutableDictionary *metadata = [NSMutableDictionary dictionary];

        if (frame) {
            CIImage *image = sensorImage(frame, spec, rotation, connection.isVideoMirrored);
            CGColorSpaceRef sRGB = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            cgImage = [VFSharedCIContext() createCGImage:image fromRect:image.extent format:kCIFormatRGBA8 colorSpace:sRGB];
            CGColorSpaceRelease(sRGB);

            NSNumber *requestedFormat = settings.format[(id)kCVPixelBufferPixelFormatTypeKey];
            if (requestedFormat) pixelBuffer = VFCreatePixelBuffer(image, requestedFormat.unsignedIntValue);

            NSString *timestamp = ({
                NSDateFormatter *formatter = [NSDateFormatter new];
                formatter.dateFormat = @"yyyy:MM:dd HH:mm:ss";
                [formatter stringFromDate:[NSDate date]];
            });
            metadata[(id)kCGImagePropertyOrientation] = @(orientation);
            metadata[(id)kCGImagePropertyTIFFDictionary] = @{
                (id)kCGImagePropertyTIFFMake: @"Viewfinder",
                (id)kCGImagePropertyTIFFModel: @"Virtual Camera",
                (id)kCGImagePropertyTIFFOrientation: @(orientation),
                (id)kCGImagePropertyTIFFDateTime: timestamp,
            };
            metadata[(id)kCGImagePropertyExifDictionary] = @{
                (id)kCGImagePropertyExifPixelXDimension: @(CGImageGetWidth(cgImage)),
                (id)kCGImagePropertyExifPixelYDimension: @(CGImageGetHeight(cgImage)),
                (id)kCGImagePropertyExifDateTimeOriginal: timestamp,
                (id)kCGImagePropertyExifLensMake: @"Viewfinder",
                (id)kCGImagePropertyExifLensModel: state.videoDevice.localizedName ?: @"Back Camera",
            };

            BOOL heic = [settings.format[AVVideoCodecKey] isEqual:AVVideoCodecTypeHEVC] || [settings.processedFileType isEqual:AVFileTypeHEIC];
            data = [self encode:cgImage metadata:metadata heic:heic];
            CVPixelBufferRelease(frame);
        } else {
            error = [NSError errorWithDomain:AVFoundationErrorDomain code:AVErrorNoDataCaptured userInfo:@{NSLocalizedDescriptionKey: @"Viewfinder had no frame to capture."}];
        }

        CMVideoDimensions resolvedSize = cgImage ? (CMVideoDimensions){(int32_t)CGImageGetWidth(cgImage), (int32_t)CGImageGetHeight(cgImage)} : size;
        VFResolvedPhotoSettings *resolved = [VFResolvedPhotoSettings settingsWithUniqueID:settings.uniqueID dimensions:resolvedSize];
        VFPhoto *photo = cgImage ? [VFPhoto photoWithData:data image:cgImage pixelBuffer:pixelBuffer metadata:metadata resolvedSettings:resolved timestamp:CMClockGetTime(CMClockGetHostTimeClock())] : nil;
        CGImageRelease(cgImage);
        if (pixelBuffer) CVPixelBufferRelease(pixelBuffer);

        dispatch_async(dispatch_get_main_queue(), ^{
            if ([delegate respondsToSelector:@selector(captureOutput:willBeginCaptureForResolvedSettings:)]) [delegate captureOutput:output willBeginCaptureForResolvedSettings:resolved];
            if ([delegate respondsToSelector:@selector(captureOutput:willCapturePhotoForResolvedSettings:)]) [delegate captureOutput:output willCapturePhotoForResolvedSettings:resolved];
            if ([delegate respondsToSelector:@selector(captureOutput:didCapturePhotoForResolvedSettings:)]) [delegate captureOutput:output didCapturePhotoForResolvedSettings:resolved];
            if ([delegate respondsToSelector:@selector(captureOutput:didFinishProcessingPhoto:error:)]) [delegate captureOutput:output didFinishProcessingPhoto:(AVCapturePhoto *)photo error:error];
            if ([delegate respondsToSelector:@selector(captureOutput:didFinishCaptureForResolvedSettings:error:)]) [delegate captureOutput:output didFinishCaptureForResolvedSettings:resolved error:error];
        });
    });
}

- (NSData *)encode:(CGImageRef)image metadata:(NSDictionary *)metadata heic:(BOOL)heic {
    for (UTType *type in heic ? @[UTTypeHEIC, UTTypeJPEG] : @[UTTypeJPEG]) {
        NSMutableData *data = [NSMutableData data];
        CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, (__bridge CFStringRef)type.identifier, 1, NULL);
        if (!destination) continue;
        NSMutableDictionary *properties = [metadata mutableCopy];
        properties[(id)kCGImageDestinationLossyCompressionQuality] = @0.9;
        CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)properties);
        BOOL ok = CGImageDestinationFinalize(destination);
        CFRelease(destination);
        if (ok) return data;
    }
    return [NSData data];
}

// MARK: Movies

- (void)startRecordingWithOutput:(AVCaptureMovieFileOutput *)output url:(NSURL *)url delegate:(id<AVCaptureFileOutputRecordingDelegate>)delegate {
    AVCaptureSession *session = VFSessionForOutput(output);
    VFSessionState *state = VFExistingStateForSession(session);
    VFConnection *connection = VFConnectionForOutput(output);

    dispatch_async(_queue, ^{
        VFRenderSpec spec = [self baseSpecForSession:session state:state];
        CGFloat rotation = connection.vfRotation;
        [[NSFileManager defaultManager] removeItemAtURL:url error:nil];

        NSString *extension = url.pathExtension.lowercaseString;
        AVFileType fileType = [extension isEqualToString:@"mp4"] ? AVFileTypeMPEG4 : [extension isEqualToString:@"m4v"] ? AVFileTypeAppleM4V : AVFileTypeQuickTimeMovie;
        NSError *error = nil;
        AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:url fileType:fileType error:&error];
        if (!writer) {
            VFLog(@"Could not start recording: %@", error);
            [self finishRecordingAt:url output:output connection:connection delegate:delegate error:error];
            return;
        }
        AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:@{
            AVVideoCodecKey: AVVideoCodecTypeH264,
            AVVideoWidthKey: @(spec.sensorSize.width),
            AVVideoHeightKey: @(spec.sensorSize.height),
        }];
        input.expectsMediaDataInRealTime = YES;
        input.transform = CGAffineTransformMakeRotation(rotation * M_PI / 180.0);
        [writer addInput:input];

        VFRecording *recording = [VFRecording new];
        recording.writer = writer;
        recording.input = input;
        recording.adaptor = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input sourcePixelBufferAttributes:nil];
        recording.url = url;
        recording.delegate = delegate;
        recording.connection = connection;
        recording.spec = spec;
        recording.start = kCMTimeInvalid;
        recording.last = kCMTimeZero;
        if (![writer startWriting]) {
            [self finishRecordingAt:url output:output connection:connection delegate:delegate error:writer.error];
            return;
        }

        VFLock();
        [self->_recordings setObject:recording forKey:output];
        VFUnlock();
        VFLog(@"Recording to %@", url.lastPathComponent);

        dispatch_async(dispatch_get_main_queue(), ^{
            if ([delegate respondsToSelector:@selector(captureOutput:didStartRecordingToOutputFileAtURL:fromConnections:)]) {
                [delegate captureOutput:output didStartRecordingToOutputFileAtURL:url fromConnections:@[connection]];
            }
        });
    });
}

- (VFRecording *)recordingFor:(AVCaptureMovieFileOutput *)output {
    VFLock();
    VFRecording *recording = [_recordings objectForKey:output];
    VFUnlock();
    return recording;
}

- (void)appendFrame:(CVPixelBufferRef)frame toRecordingOf:(AVCaptureMovieFileOutput *)output time:(CMTime)time {
    VFRecording *recording = [self recordingFor:output];
    if (!recording || recording.stopping) return;
    [self append:frame to:recording time:time];
}

- (void)append:(CVPixelBufferRef)frame to:(VFRecording *)recording time:(CMTime)time {
    if (!recording.input.isReadyForMoreMediaData) return;
    if (!recording.started) {
        [recording.writer startSessionAtSourceTime:time];
        recording.start = time;
        recording.started = YES;
    }
    if (CMTimeCompare(time, recording.last) <= 0 && recording.started && CMTimeCompare(recording.last, kCMTimeZero) > 0) return;

    VFRenderSpec spec = recording.spec;
    VFCaptureDevice *device = VFExistingStateForSession(VFSessionForOutput(recording.connection.vfOutput)).videoDevice;
    spec.zoom = device ? device.vfZoom : spec.zoom;
    spec.exposureEV = device ? device.vfExposureEV : spec.exposureEV;
    CIImage *image = sensorImage(frame, spec, recording.connection.vfRotation, recording.connection.isVideoMirrored);
    CVPixelBufferRef buffer = VFCreatePixelBuffer(image, kCVPixelFormatType_32BGRA);
    if (!buffer) return;
    if ([recording.adaptor appendPixelBuffer:buffer withPresentationTime:time]) recording.last = time;
    CVPixelBufferRelease(buffer);
}

- (void)stopRecordingWithOutput:(AVCaptureMovieFileOutput *)output {
    dispatch_async(_queue, ^{
        VFRecording *recording = [self recordingFor:output];
        if (!recording || recording.stopping) return;
        if (!recording.started) {
            // A movie needs at least one frame.
            CVPixelBufferRef frame = [VFFeedClient.shared copyLatestFrame];
            if (frame) {
                [self append:frame to:recording time:CMClockGetTime(CMClockGetHostTimeClock())];
                CVPixelBufferRelease(frame);
            }
        }
        recording.stopping = YES;
        [recording.input markAsFinished];
        if (recording.started) [recording.writer endSessionAtSourceTime:recording.last];
        [recording.writer finishWritingWithCompletionHandler:^{
            NSError *error = recording.writer.status == AVAssetWriterStatusCompleted ? nil : recording.writer.error;
            VFLock();
            [self->_recordings removeObjectForKey:output];
            VFUnlock();
            VFLog(@"Recording finished: %@ %@", recording.url.lastPathComponent, error ?: @"");
            [self finishRecordingAt:recording.url output:output connection:recording.connection delegate:recording.delegate error:error];
        }];
    });
}

- (void)finishRecordingAt:(NSURL *)url output:(AVCaptureMovieFileOutput *)output connection:(VFConnection *)connection delegate:(id<AVCaptureFileOutputRecordingDelegate>)delegate error:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        [delegate captureOutput:output didFinishRecordingToOutputFileAtURL:url fromConnections:@[connection] error:error];
    });
}

- (BOOL)isRecordingWithOutput:(AVCaptureMovieFileOutput *)output {
    VFRecording *recording = [self recordingFor:output];
    return recording && !recording.stopping;
}

- (CMTime)recordedDurationWithOutput:(AVCaptureMovieFileOutput *)output {
    VFRecording *recording = [self recordingFor:output];
    if (!recording.started) return kCMTimeZero;
    return CMTimeSubtract(recording.last, recording.start);
}

- (int64_t)recordedFileSizeWithOutput:(AVCaptureMovieFileOutput *)output {
    VFRecording *recording = [self recordingFor:output];
    if (!recording) return 0;
    NSNumber *size = [[NSFileManager defaultManager] attributesOfItemAtPath:recording.url.path error:nil][NSFileSize];
    return size.longLongValue;
}

- (NSURL *)outputFileURLWithOutput:(AVCaptureMovieFileOutput *)output {
    return [self recordingFor:output].url;
}

@end
