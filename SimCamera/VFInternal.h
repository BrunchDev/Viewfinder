//
//  VFInternal.h
//  ViewfinderSimCamera
//
//  The virtual camera loaded into iOS Simulator apps. It adds a Back Camera and
//  a Front Camera to AVFoundation and runs any AVCaptureSession that uses one,
//  with frames from the Viewfinder Mac app.
//

#import <AVFoundation/AVFoundation.h>
#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

#define VFLog(fmt, ...) NSLog(@"[Viewfinder] " fmt, ##__VA_ARGS__)

// MARK: - Fake AVFoundation objects

/// Gives every AVFoundation method `cls` inherits and does not implement itself
/// a harmless stand-in that returns zero, so AVFoundation's own code never runs
/// on an object it did not create.
void VFInstallStubs(Class cls);
/// An instance of a fake class, created without AVFoundation's initializers.
id VFCreateInstance(Class cls);

@class VFCaptureDevice;

@interface VFFormat : AVCaptureDeviceFormat
+ (instancetype)formatWithWidth:(int32_t)width height:(int32_t)height maxFrameRate:(double)maxFrameRate;
@property (nonatomic, readonly) CMVideoDimensions vfDimensions;
@end

@interface VFCaptureDevice : AVCaptureDevice
+ (VFCaptureDevice *)backCamera;
+ (VFCaptureDevice *)frontCamera;
+ (NSArray<VFCaptureDevice *> *)allDevices;
/// Exposure change in EV that the picture should show.
@property (atomic, readonly) float vfExposureEV;
/// The zoom applied to the picture.
@property (atomic, readonly) CGFloat vfZoom;
@end

@interface VFDeviceInput : AVCaptureDeviceInput
+ (instancetype)inputWithVFDevice:(VFCaptureDevice *)device;
@end

@interface VFConnection : AVCaptureConnection
+ (instancetype)connectionForOutput:(nullable AVCaptureOutput *)output previewLayer:(nullable AVCaptureVideoPreviewLayer *)layer rotation:(CGFloat)rotation;
/// Clockwise degrees applied to the sensor picture (0 is landscape right).
@property (atomic) CGFloat vfRotation;
@property (atomic) BOOL vfMirrored;
@property (atomic) BOOL vfAutoMirror;
@property (atomic, weak, nullable) AVCaptureOutput *vfOutput;
@property (atomic, weak, nullable) AVCaptureVideoPreviewLayer *vfPreviewLayer;
@end

@interface VFResolvedPhotoSettings : AVCaptureResolvedPhotoSettings
+ (instancetype)settingsWithUniqueID:(int64_t)uniqueID dimensions:(CMVideoDimensions)dimensions;
@end

@interface VFPhoto : AVCapturePhoto
+ (instancetype)photoWithData:(NSData *)data image:(CGImageRef)image pixelBuffer:(nullable CVPixelBufferRef)pixelBuffer metadata:(NSDictionary *)metadata resolvedSettings:(AVCaptureResolvedPhotoSettings *)settings timestamp:(CMTime)timestamp;
@end

@interface VFMachineReadableCode : AVMetadataMachineReadableCodeObject
+ (instancetype)codeWithType:(AVMetadataObjectType)type string:(nullable NSString *)string bounds:(CGRect)bounds corners:(NSArray<NSDictionary *> *)corners time:(CMTime)time;
@end

// MARK: - Session state

@interface VFSessionState : NSObject
@property (nonatomic, weak, nullable) AVCaptureSession *session;
@property (nonatomic, strong) NSMutableArray<VFDeviceInput *> *inputs;
@property (nonatomic, strong) NSHashTable<AVCaptureVideoPreviewLayer *> *previewLayers;
@property (nonatomic) BOOL running;
@property (nonatomic, copy, nullable) AVCaptureSessionPreset preset;
@property (nonatomic, readonly, nullable) VFCaptureDevice *videoDevice;
@end

/// Guards every piece of state the hooks and the engine share.
void VFLock(void);
void VFUnlock(void);

VFSessionState *VFStateForSession(AVCaptureSession *session);
VFSessionState *_Nullable VFExistingStateForSession(AVCaptureSession *_Nullable session);
/// The session an output was added to, if it has a virtual camera.
AVCaptureSession *_Nullable VFSessionForOutput(AVCaptureOutput *output);
void VFSetSessionForOutput(AVCaptureOutput *output, AVCaptureSession *_Nullable session);
BOOL VFSessionHasVirtualCamera(AVCaptureSession *_Nullable session);
/// The connection an output or preview layer reports while its session has a virtual camera.
VFConnection *VFConnectionForOutput(AVCaptureOutput *output);
VFConnection *VFConnectionForPreviewLayer(AVCaptureVideoPreviewLayer *layer);

// MARK: - Output settings kept beside AVFoundation's

@interface VFOutputSettings : NSObject
@property (nonatomic, copy, nullable) NSDictionary<NSString *, id> *videoSettings;
@property (nonatomic) CMVideoDimensions maxPhotoDimensions;
@property (nonatomic, copy, nullable) NSArray<AVMetadataObjectType> *metadataObjectTypes;
@property (nonatomic) CGRect rectOfInterest;
@property (nonatomic, strong) NSMutableDictionary *movieOutputSettings;
@end
VFOutputSettings *VFSettingsForOutput(id output);

// MARK: - Engine

@interface VFEngine : NSObject
+ (instancetype)shared;
- (void)sessionDidStart:(AVCaptureSession *)session;
- (void)sessionDidStop:(AVCaptureSession *)session;
- (void)capturePhotoWithOutput:(AVCapturePhotoOutput *)output settings:(AVCapturePhotoSettings *)settings delegate:(id<AVCapturePhotoCaptureDelegate>)delegate;
- (void)startRecordingWithOutput:(AVCaptureMovieFileOutput *)output url:(NSURL *)url delegate:(id<AVCaptureFileOutputRecordingDelegate>)delegate;
- (void)stopRecordingWithOutput:(AVCaptureMovieFileOutput *)output;
- (BOOL)isRecordingWithOutput:(AVCaptureMovieFileOutput *)output;
- (CMTime)recordedDurationWithOutput:(AVCaptureMovieFileOutput *)output;
- (int64_t)recordedFileSizeWithOutput:(AVCaptureMovieFileOutput *)output;
- (nullable NSURL *)outputFileURLWithOutput:(AVCaptureMovieFileOutput *)output;
@end

// MARK: - Feed

/// Upright BGRA frames: from the Mac app, or a "no feed" card while it is not running.
@interface VFFeedClient : NSObject
+ (instancetype)shared;
- (void)startWithHandler:(void (^)(CVPixelBufferRef frame))handler;
- (void)stop;
/// The newest frame, retained (+1); the caller releases it.
- (nullable CVPixelBufferRef)copyLatestFrame CF_RETURNS_RETAINED;
@end

// MARK: - Rendering

typedef struct {
    /// Size of the sensor-oriented picture (landscape for a phone's camera).
    CMVideoDimensions sensorSize;
    /// Clockwise degrees applied to the sensor picture.
    CGFloat rotation;
    BOOL mirrored;
    CGFloat zoom;
    float exposureEV;
    /// The front camera sees its scene unmirrored, like the back one.
    BOOL frontCamera;
} VFRenderSpec;

/// The picture a camera sees: `frame` cropped to the sensor's aspect, zoomed,
/// exposed and turned the way `spec` says.
CIImage *VFRenderImage(CVPixelBufferRef frame, VFRenderSpec spec);
CIContext *VFSharedCIContext(void);
/// A pixel buffer of `size` and `format` with `image` drawn into it.
CVPixelBufferRef _Nullable VFCreatePixelBuffer(CIImage *image, OSType format) CF_RETURNS_RETAINED;
CMVideoDimensions VFSensorSizeForPreset(AVCaptureSessionPreset _Nullable preset, VFCaptureDevice *_Nullable device);

NS_ASSUME_NONNULL_END
