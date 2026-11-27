//
//  VFRender.m
//  ViewfinderSimCamera
//
//  Frames arrive upright: what the camera sees with the phone held in
//  portrait. A phone's sensor is landscape, so a real camera delivers that
//  picture turned 90° counterclockwise, and apps rotate it back (by the
//  connection's rotation angle or on their own). Rendering here reproduces
//  that, so app code written for a real camera shows the picture upright.
//

#import "VFInternal.h"

CIContext *VFSharedCIContext(void) {
    static CIContext *context;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CGColorSpaceRef sRGB = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        context = [CIContext contextWithOptions:@{
            kCIContextWorkingColorSpace: (__bridge id)sRGB,
            kCIContextCacheIntermediates: @NO,
        }];
        CGColorSpaceRelease(sRGB);
    });
    return context;
}

static CGImagePropertyOrientation orientationForClockwiseRotation(CGFloat degrees) {
    long angle = lround(degrees) % 360;
    if (angle < 0) angle += 360;
    switch (angle) {
        case 90: return kCGImagePropertyOrientationRight;
        case 180: return kCGImagePropertyOrientationDown;
        case 270: return kCGImagePropertyOrientationLeft;
        default: return kCGImagePropertyOrientationUp;
    }
}

static CIImage *atOrigin(CIImage *image) {
    CGRect extent = image.extent;
    return [image imageByApplyingTransform:CGAffineTransformMakeTranslation(-extent.origin.x, -extent.origin.y)];
}

CIImage *VFRenderImage(CVPixelBufferRef frame, VFRenderSpec spec) {
    CIImage *image = [CIImage imageWithCVPixelBuffer:frame];
    CGFloat width = CVPixelBufferGetWidth(frame), height = CVPixelBufferGetHeight(frame);

    // The sensor picture held upright is portrait: its width is the sensor's height.
    CGFloat uprightWidth = MAX(spec.sensorSize.height, 1), uprightHeight = MAX(spec.sensorSize.width, 1);
    CGFloat zoom = MAX(spec.zoom, 1);
    CGFloat scale = MAX(uprightWidth / width, uprightHeight / height) * zoom;
    CGFloat cropWidth = uprightWidth / scale, cropHeight = uprightHeight / scale;
    CGRect crop = CGRectMake((width - cropWidth) / 2, (height - cropHeight) / 2, cropWidth, cropHeight);

    image = [image imageByCroppingToRect:crop];
    image = [image imageByApplyingTransform:CGAffineTransformMakeTranslation(-crop.origin.x, -crop.origin.y)];
    image = [image imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    image = [image imageByCroppingToRect:CGRectMake(0, 0, uprightWidth, uprightHeight)];

    if (fabsf(spec.exposureEV) > 0.01f) {
        image = [image imageByApplyingFilter:@"CIExposureAdjust" withInputParameters:@{kCIInputEVKey: @(spec.exposureEV)}];
        image = [image imageByCroppingToRect:CGRectMake(0, 0, uprightWidth, uprightHeight)];
    }

    // Sensor = upright turned 90° counterclockwise; the connection then turns
    // it `rotation` degrees clockwise.
    image = atOrigin([image imageByApplyingCGOrientation:orientationForClockwiseRotation(spec.rotation - 90)]);
    if (spec.mirrored) image = atOrigin([image imageByApplyingCGOrientation:kCGImagePropertyOrientationUpMirrored]);
    return image;
}

// MARK: Pixel buffers

static CVPixelBufferPoolRef poolFor(size_t width, size_t height, OSType format) {
    static NSMutableDictionary<NSString *, id> *pools;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ pools = [NSMutableDictionary dictionary]; });

    NSString *key = [NSString stringWithFormat:@"%zux%zu-%u", width, height, (unsigned)format];
    @synchronized (pools) {
        id existing = pools[key];
        if (existing) return (__bridge CVPixelBufferPoolRef)existing;
        if (pools.count > 24) [pools removeAllObjects];

        NSDictionary *attributes = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(format),
            (id)kCVPixelBufferWidthKey: @(width),
            (id)kCVPixelBufferHeightKey: @(height),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (id)kCVPixelBufferMetalCompatibilityKey: @YES,
            (id)kCVPixelBufferCGImageCompatibilityKey: @YES,
            (id)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES,
        };
        CVPixelBufferPoolRef pool = NULL;
        CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attributes, &pool);
        if (!pool) return NULL;
        pools[key] = (__bridge_transfer id)pool;
        return pool;
    }
}

CVPixelBufferRef VFCreatePixelBuffer(CIImage *image, OSType format) {
    size_t width = (size_t)llround(image.extent.size.width), height = (size_t)llround(image.extent.size.height);
    if (width == 0 || height == 0) return NULL;
    // Odd sizes are not allowed for 4:2:0 formats.
    if (format != kCVPixelFormatType_32BGRA) { width &= ~(size_t)1; height &= ~(size_t)1; }

    CVPixelBufferPoolRef pool = poolFor(width, height, format);
    CVPixelBufferRef buffer = NULL;
    if (!pool || CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) != kCVReturnSuccess) return NULL;

    CGColorSpaceRef sRGB = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    [VFSharedCIContext() render:image toCVPixelBuffer:buffer bounds:CGRectMake(0, 0, width, height) colorSpace:sRGB];
    CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, sRGB, kCVAttachmentMode_ShouldPropagate);
    if (format != kCVPixelFormatType_32BGRA) {
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    }
    CGColorSpaceRelease(sRGB);
    return buffer;
}

// MARK: Sizes

static CMVideoDimensions capLongSide(CMVideoDimensions size, int32_t longSide) {
    int32_t current = MAX(size.width, size.height);
    if (current <= longSide) return size;
    double scale = (double)longSide / current;
    return (CMVideoDimensions){(int32_t)lround(size.width * scale) & ~1, (int32_t)lround(size.height * scale) & ~1};
}

CMVideoDimensions VFSensorSizeForPreset(AVCaptureSessionPreset preset, VFCaptureDevice *device) {
    NSDictionary<AVCaptureSessionPreset, NSValue *> *sizes = @{
        AVCaptureSessionPresetPhoto: [NSValue valueWithCGSize:CGSizeMake(1920, 1440)],
        AVCaptureSessionPresetHigh: [NSValue valueWithCGSize:CGSizeMake(1920, 1080)],
        AVCaptureSessionPresetMedium: [NSValue valueWithCGSize:CGSizeMake(480, 360)],
        AVCaptureSessionPresetLow: [NSValue valueWithCGSize:CGSizeMake(192, 144)],
        AVCaptureSessionPreset352x288: [NSValue valueWithCGSize:CGSizeMake(352, 288)],
        AVCaptureSessionPreset640x480: [NSValue valueWithCGSize:CGSizeMake(640, 480)],
        AVCaptureSessionPresetiFrame960x540: [NSValue valueWithCGSize:CGSizeMake(960, 540)],
        AVCaptureSessionPresetiFrame1280x720: [NSValue valueWithCGSize:CGSizeMake(1280, 720)],
        AVCaptureSessionPreset1280x720: [NSValue valueWithCGSize:CGSizeMake(1280, 720)],
        AVCaptureSessionPreset1920x1080: [NSValue valueWithCGSize:CGSizeMake(1920, 1080)],
        AVCaptureSessionPreset3840x2160: [NSValue valueWithCGSize:CGSizeMake(3840, 2160)],
    };
    NSValue *size = preset ? sizes[preset] : nil;
    if (size) return (CMVideoDimensions){(int32_t)size.CGSizeValue.width, (int32_t)size.CGSizeValue.height};

    // Input priority: the device's active format, kept to a size the
    // simulator can render at frame rate.
    CMVideoDimensions active = [(VFFormat *)device.activeFormat vfDimensions];
    if (active.width == 0) active = (CMVideoDimensions){1920, 1440};
    return capLongSide(active, 1920);
}
