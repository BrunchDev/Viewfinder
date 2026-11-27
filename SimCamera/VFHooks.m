//
//  VFHooks.m
//  ViewfinderSimCamera
//
//  Patches AVFoundation in the simulator so the virtual cameras are found,
//  accepted by sessions and run. Anything that does not involve a virtual
//  camera goes to AVFoundation unchanged.
//

#import "VFInternal.h"
#import <objc/runtime.h>
#import <os/lock.h>
#import "vf_feed.h"

// MARK: - Swizzling helpers

static IMP hookInstance(Class cls, SEL sel, id block) {
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return NULL;
    IMP replacement = imp_implementationWithBlock(block);
    IMP original = method_getImplementation(method);
    // Adds an override when `cls` only inherits the method, so its superclass is untouched.
    if (!class_addMethod(cls, sel, replacement, method_getTypeEncoding(method))) {
        original = method_setImplementation(method, replacement);
    }
    return original;
}

static IMP hookClass(Class cls, SEL sel, id block) {
    return hookInstance(object_getClass(cls), sel, block);
}

#define ORIGINAL(type, imp) ((type)(imp))

static BOOL isVirtual(id device) { return [device isKindOfClass:[VFCaptureDevice class]]; }

static BOOL sessionIsVirtual(AVCaptureSession *session) { return VFSessionHasVirtualCamera(session); }

static BOOL outputIsVirtual(AVCaptureOutput *output) { return sessionIsVirtual(VFSessionForOutput(output)); }

/// Objects AVFoundation allocated that a hook replaced with a fake. Kept so
/// they are never deallocated half-initialized.
static void keepAlive(id object) {
    static NSMutableArray *kept;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ kept = [NSMutableArray array]; });
    @synchronized (kept) { [kept addObject:object]; }
}

// MARK: - Devices

/// Whether the Viewfinder app (or `viewfinder` command) is publishing frames
/// right now. Without a feed the virtual cameras stay hidden, so an app sees
/// the simulator as it normally is: no camera, and falls back accordingly.
/// Set VIEWFINDER_ALWAYS_SHOW=1 to list them anyway (they then show a
/// "No feed" card until a feed starts).
static BOOL feedIsLive(void) {
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    static vf_feed *feed;
    static uint64_t lastCheck;
    static BOOL live, loggedHidden;
    if (getenv("VIEWFINDER_ALWAYS_SHOW")) return YES;

    os_unfair_lock_lock(&lock);
    uint64_t now = vf_now_ns();
    if (lastCheck == 0 || now - lastCheck > 250000000ull) {
        lastCheck = now;
        if (!feed) feed = vf_feed_open(false);
        live = feed && vf_feed_publisher_alive(feed, 2000000000ull);
        if (!live && feed) { vf_feed_close(feed); feed = NULL; }
        if (!live && !loggedHidden) {
            loggedHidden = YES;
            VFLog(@"No Viewfinder feed is running, so the virtual cameras are hidden.");
        }
    }
    BOOL result = live;
    os_unfair_lock_unlock(&lock);
    return result;
}

static VFCaptureDevice *_Nullable deviceMatching(NSArray<AVCaptureDeviceType> *_Nullable types, AVMediaType _Nullable mediaType, AVCaptureDevicePosition position) {
    if (!feedIsLive()) return nil;
    if (mediaType && ![mediaType isEqualToString:AVMediaTypeVideo]) return nil;
    if (types && ![types containsObject:AVCaptureDeviceTypeBuiltInWideAngleCamera]) return nil;
    return position == AVCaptureDevicePositionFront ? VFCaptureDevice.frontCamera : VFCaptureDevice.backCamera;
}

static NSArray<AVCaptureDevice *> *devicesMatching(NSArray<AVCaptureDeviceType> *_Nullable types, AVMediaType _Nullable mediaType, AVCaptureDevicePosition position) {
    if (!feedIsLive()) return @[];
    if (mediaType && ![mediaType isEqualToString:AVMediaTypeVideo]) return @[];
    if (types && ![types containsObject:AVCaptureDeviceTypeBuiltInWideAngleCamera]) return @[];
    NSMutableArray *devices = [NSMutableArray array];
    for (VFCaptureDevice *device in VFCaptureDevice.allDevices) {
        if (position == AVCaptureDevicePositionUnspecified || device.position == position) [devices addObject:device];
    }
    return devices;
}

static void hookDevices(void) {
    Class cls = [AVCaptureDevice class];

    __block IMP defaultForMedia = hookClass(cls, @selector(defaultDeviceWithMediaType:), ^AVCaptureDevice *(id self, AVMediaType mediaType) {
        if ([mediaType isEqualToString:AVMediaTypeVideo] && feedIsLive()) return VFCaptureDevice.backCamera;
        return ORIGINAL(id (*)(id, SEL, id), defaultForMedia)(self, @selector(defaultDeviceWithMediaType:), mediaType);
    });

    __block IMP defaultForType = hookClass(cls, @selector(defaultDeviceWithDeviceType:mediaType:position:), ^AVCaptureDevice *(id self, AVCaptureDeviceType type, AVMediaType mediaType, AVCaptureDevicePosition position) {
        VFCaptureDevice *device = type ? deviceMatching(@[type], mediaType, position) : nil;
        if (device) return device;
        return ORIGINAL(id (*)(id, SEL, id, id, NSInteger), defaultForType)(self, @selector(defaultDeviceWithDeviceType:mediaType:position:), type, mediaType, position);
    });

    __block IMP allDevices = hookClass(cls, @selector(devices), ^NSArray *(id self) {
        NSArray *original = ORIGINAL(id (*)(id, SEL), allDevices)(self, @selector(devices)) ?: @[];
        return [devicesMatching(nil, nil, AVCaptureDevicePositionUnspecified) arrayByAddingObjectsFromArray:original];
    });

    __block IMP devicesForMedia = hookClass(cls, @selector(devicesWithMediaType:), ^NSArray *(id self, AVMediaType mediaType) {
        NSArray *original = ORIGINAL(id (*)(id, SEL, id), devicesForMedia)(self, @selector(devicesWithMediaType:), mediaType) ?: @[];
        return [devicesMatching(nil, mediaType, AVCaptureDevicePositionUnspecified) arrayByAddingObjectsFromArray:original];
    });

    __block IMP withID = hookClass(cls, @selector(deviceWithUniqueID:), ^AVCaptureDevice *(id self, NSString *uniqueID) {
        for (VFCaptureDevice *device in VFCaptureDevice.allDevices) {
            if ([device.uniqueID isEqualToString:uniqueID]) return device;
        }
        return ORIGINAL(id (*)(id, SEL, id), withID)(self, @selector(deviceWithUniqueID:), uniqueID);
    });

    __block IMP status = hookClass(cls, @selector(authorizationStatusForMediaType:), ^AVAuthorizationStatus(id self, AVMediaType mediaType) {
        if ([mediaType isEqualToString:AVMediaTypeVideo] && feedIsLive()) return AVAuthorizationStatusAuthorized;
        return ORIGINAL(AVAuthorizationStatus (*)(id, SEL, id), status)(self, @selector(authorizationStatusForMediaType:), mediaType);
    });

    __block IMP request = hookClass(cls, @selector(requestAccessForMediaType:completionHandler:), ^(id self, AVMediaType mediaType, void (^handler)(BOOL)) {
        if ([mediaType isEqualToString:AVMediaTypeVideo] && feedIsLive()) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ handler(YES); });
            return;
        }
        ORIGINAL(void (*)(id, SEL, id, id), request)(self, @selector(requestAccessForMediaType:completionHandler:), mediaType, handler);
    });

    if (class_getClassMethod(cls, @selector(systemPreferredCamera))) {
        hookClass(cls, @selector(systemPreferredCamera), ^AVCaptureDevice *(id self) { return feedIsLive() ? VFCaptureDevice.backCamera : nil; });
    }
    if (class_getClassMethod(cls, @selector(userPreferredCamera))) {
        hookClass(cls, @selector(userPreferredCamera), ^AVCaptureDevice *(id self) { return feedIsLive() ? VFCaptureDevice.backCamera : nil; });
    }
}

// MARK: - Discovery sessions

static const void *kDiscoveryKey = &kDiscoveryKey;

static void hookDiscovery(void) {
    Class cls = [AVCaptureDeviceDiscoverySession class];

    __block IMP create = hookClass(cls, @selector(discoverySessionWithDeviceTypes:mediaType:position:), ^id(id self, NSArray *types, AVMediaType mediaType, AVCaptureDevicePosition position) {
        id session = ORIGINAL(id (*)(id, SEL, id, id, NSInteger), create)(self, @selector(discoverySessionWithDeviceTypes:mediaType:position:), types, mediaType, position);
        if (session) {
            NSArray *matches = devicesMatching(types, mediaType, position);
            objc_setAssociatedObject(session, kDiscoveryKey, matches, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return session;
    });

    __block IMP devices = hookInstance(cls, @selector(devices), ^NSArray *(id self) {
        NSArray *original = ORIGINAL(id (*)(id, SEL), devices)(self, @selector(devices)) ?: @[];
        NSArray *matches = objc_getAssociatedObject(self, kDiscoveryKey) ?: @[];
        return [matches arrayByAddingObjectsFromArray:original];
    });
}

// MARK: - Device inputs

typedef id (*VFInitWithDevice)(__attribute__((ns_consumed)) id, SEL, id, NSError **) __attribute__((ns_returns_retained));
static VFInitWithDevice originalInitWithDevice;

static id hookedInitWithDevice(__attribute__((ns_consumed)) id self, SEL _cmd, AVCaptureDevice *device, NSError **error) __attribute__((ns_returns_retained)) {
    if (isVirtual(device)) {
        keepAlive(self);
        return [VFDeviceInput inputWithVFDevice:(VFCaptureDevice *)device];
    }
    return originalInitWithDevice(self, _cmd, device, error);
}

static void hookInputs(void) {
    Class cls = [AVCaptureDeviceInput class];
    Method init = class_getInstanceMethod(cls, @selector(initWithDevice:error:));
    originalInitWithDevice = (VFInitWithDevice)method_setImplementation(init, (IMP)hookedInitWithDevice);

    __block IMP make = hookClass(cls, @selector(deviceInputWithDevice:error:), ^id(id self, AVCaptureDevice *device, NSError **error) {
        if (isVirtual(device)) return [VFDeviceInput inputWithVFDevice:(VFCaptureDevice *)device];
        return ORIGINAL(id (*)(id, SEL, id, NSError **), make)(self, @selector(deviceInputWithDevice:error:), device, error);
    });
}

// MARK: - Sessions

static void setRunning(AVCaptureSession *session, VFSessionState *state, BOOL running) {
    [session willChangeValueForKey:@"running"];
    VFLock();
    state.running = running;
    VFUnlock();
    [session didChangeValueForKey:@"running"];
    if (running) {
        [VFEngine.shared sessionDidStart:session];
        [NSNotificationCenter.defaultCenter postNotificationName:AVCaptureSessionDidStartRunningNotification object:session];
    } else {
        [VFEngine.shared sessionDidStop:session];
        [NSNotificationCenter.defaultCenter postNotificationName:AVCaptureSessionDidStopRunningNotification object:session];
    }
}

static void hookSessions(void) {
    Class cls = [AVCaptureSession class];

    __block IMP canAddInput = hookInstance(cls, @selector(canAddInput:), ^BOOL(AVCaptureSession *self, AVCaptureInput *input) {
        if ([input isKindOfClass:[VFDeviceInput class]]) {
            VFSessionState *state = VFStateForSession(self);
            VFLock();
            BOOL can = ![state.inputs containsObject:(VFDeviceInput *)input];
            VFUnlock();
            return can;
        }
        return ORIGINAL(BOOL (*)(id, SEL, id), canAddInput)(self, @selector(canAddInput:), input);
    });

    void (^addVirtualInput)(AVCaptureSession *, VFDeviceInput *) = ^(AVCaptureSession *session, VFDeviceInput *input) {
        VFSessionState *state = VFStateForSession(session);
        [session willChangeValueForKey:@"inputs"];
        VFLock();
        if (![state.inputs containsObject:input]) [state.inputs addObject:input];
        VFUnlock();
        [session didChangeValueForKey:@"inputs"];
        // Outputs added before the input now belong to a virtual camera session.
        for (AVCaptureOutput *output in session.outputs) VFSetSessionForOutput(output, session);
    };

    __block IMP addInput = hookInstance(cls, @selector(addInput:), ^(AVCaptureSession *self, AVCaptureInput *input) {
        if ([input isKindOfClass:[VFDeviceInput class]]) { addVirtualInput(self, (VFDeviceInput *)input); return; }
        ORIGINAL(void (*)(id, SEL, id), addInput)(self, @selector(addInput:), input);
    });

    __block IMP addInputNoConnections = hookInstance(cls, @selector(addInputWithNoConnections:), ^(AVCaptureSession *self, AVCaptureInput *input) {
        if ([input isKindOfClass:[VFDeviceInput class]]) { addVirtualInput(self, (VFDeviceInput *)input); return; }
        ORIGINAL(void (*)(id, SEL, id), addInputNoConnections)(self, @selector(addInputWithNoConnections:), input);
    });

    __block IMP removeInput = hookInstance(cls, @selector(removeInput:), ^(AVCaptureSession *self, AVCaptureInput *input) {
        if ([input isKindOfClass:[VFDeviceInput class]]) {
            VFSessionState *state = VFStateForSession(self);
            [self willChangeValueForKey:@"inputs"];
            VFLock();
            [state.inputs removeObject:(VFDeviceInput *)input];
            VFUnlock();
            [self didChangeValueForKey:@"inputs"];
            return;
        }
        ORIGINAL(void (*)(id, SEL, id), removeInput)(self, @selector(removeInput:), input);
    });

    __block IMP inputs = hookInstance(cls, @selector(inputs), ^NSArray *(AVCaptureSession *self) {
        NSArray *original = ORIGINAL(id (*)(id, SEL), inputs)(self, @selector(inputs)) ?: @[];
        VFSessionState *state = VFExistingStateForSession(self);
        if (!state) return original;
        VFLock();
        NSArray *virtualInputs = [state.inputs copy];
        VFUnlock();
        return [virtualInputs arrayByAddingObjectsFromArray:original];
    });

    __block IMP startRunning = hookInstance(cls, @selector(startRunning), ^(AVCaptureSession *self) {
        if (sessionIsVirtual(self)) {
            VFSessionState *state = VFStateForSession(self);
            if (!state.running) setRunning(self, state, YES);
            return;
        }
        ORIGINAL(void (*)(id, SEL), startRunning)(self, @selector(startRunning));
    });

    __block IMP stopRunning = hookInstance(cls, @selector(stopRunning), ^(AVCaptureSession *self) {
        VFSessionState *state = VFExistingStateForSession(self);
        if (state.running) { setRunning(self, state, NO); return; }
        ORIGINAL(void (*)(id, SEL), stopRunning)(self, @selector(stopRunning));
    });

    __block IMP isRunning = hookInstance(cls, @selector(isRunning), ^BOOL(AVCaptureSession *self) {
        VFSessionState *state = VFExistingStateForSession(self);
        if (state.running) return YES;
        return ORIGINAL(BOOL (*)(id, SEL), isRunning)(self, @selector(isRunning));
    });

    __block IMP isInterrupted = hookInstance(cls, @selector(isInterrupted), ^BOOL(AVCaptureSession *self) {
        if (sessionIsVirtual(self)) return NO;
        return ORIGINAL(BOOL (*)(id, SEL), isInterrupted)(self, @selector(isInterrupted));
    });

    __block IMP canSetPreset = hookInstance(cls, @selector(canSetSessionPreset:), ^BOOL(AVCaptureSession *self, AVCaptureSessionPreset preset) {
        if (sessionIsVirtual(self)) return YES;
        return ORIGINAL(BOOL (*)(id, SEL, id), canSetPreset)(self, @selector(canSetSessionPreset:), preset);
    });

    __block IMP setPreset = hookInstance(cls, @selector(setSessionPreset:), ^(AVCaptureSession *self, AVCaptureSessionPreset preset) {
        VFSessionState *state = VFStateForSession(self);
        VFLock();
        state.preset = preset;
        VFUnlock();
        @try {
            ORIGINAL(void (*)(id, SEL, id), setPreset)(self, @selector(setSessionPreset:), preset);
        } @catch (NSException *exception) {
            // The simulator has no formats to check the preset against.
        }
    });

    __block IMP preset = hookInstance(cls, @selector(sessionPreset), ^AVCaptureSessionPreset(AVCaptureSession *self) {
        VFSessionState *state = VFExistingStateForSession(self);
        if (state.preset) return state.preset;
        return ORIGINAL(id (*)(id, SEL), preset)(self, @selector(sessionPreset));
    });

    __block IMP addOutput = hookInstance(cls, @selector(addOutput:), ^(AVCaptureSession *self, AVCaptureOutput *output) {
        @try {
            ORIGINAL(void (*)(id, SEL, id), addOutput)(self, @selector(addOutput:), output);
        } @catch (NSException *exception) {
            VFLog(@"AVFoundation refused %@: %@", output, exception.reason);
        }
        VFSetSessionForOutput(output, self);
    });

    __block IMP addOutputNoConnections = hookInstance(cls, @selector(addOutputWithNoConnections:), ^(AVCaptureSession *self, AVCaptureOutput *output) {
        ORIGINAL(void (*)(id, SEL, id), addOutputNoConnections)(self, @selector(addOutputWithNoConnections:), output);
        VFSetSessionForOutput(output, self);
    });

    __block IMP removeOutput = hookInstance(cls, @selector(removeOutput:), ^(AVCaptureSession *self, AVCaptureOutput *output) {
        ORIGINAL(void (*)(id, SEL, id), removeOutput)(self, @selector(removeOutput:), output);
        VFSetSessionForOutput(output, nil);
    });

    __block IMP connections = hookInstance(cls, @selector(connections), ^NSArray *(AVCaptureSession *self) {
        if (!sessionIsVirtual(self)) return ORIGINAL(id (*)(id, SEL), connections)(self, @selector(connections));
        NSMutableArray *all = [NSMutableArray array];
        for (AVCaptureOutput *output in self.outputs) [all addObject:VFConnectionForOutput(output)];
        VFSessionState *state = VFExistingStateForSession(self);
        VFLock();
        NSArray *layers = state.previewLayers.allObjects;
        VFUnlock();
        for (AVCaptureVideoPreviewLayer *layer in layers) [all addObject:VFConnectionForPreviewLayer(layer)];
        return all;
    });
}

// MARK: - Outputs

static BOOL isVideoMedia(AVMediaType mediaType, AVCaptureOutput *output) {
    if ([mediaType isEqualToString:AVMediaTypeVideo]) return YES;
    return [output isKindOfClass:[AVCaptureMetadataOutput class]] && [mediaType isEqualToString:AVMediaTypeMetadataObject];
}

static void hookConnections(Class cls) {
    __block IMP connections = hookInstance(cls, @selector(connections), ^NSArray *(AVCaptureOutput *self) {
        if (outputIsVirtual(self)) return @[VFConnectionForOutput(self)];
        return ORIGINAL(id (*)(id, SEL), connections)(self, @selector(connections));
    });
    __block IMP withMedia = hookInstance(cls, @selector(connectionWithMediaType:), ^AVCaptureConnection *(AVCaptureOutput *self, AVMediaType mediaType) {
        if (outputIsVirtual(self)) return isVideoMedia(mediaType, self) ? VFConnectionForOutput(self) : nil;
        return ORIGINAL(id (*)(id, SEL, id), withMedia)(self, @selector(connectionWithMediaType:), mediaType);
    });
}

/// Replaces a getter that returns an empty list in the simulator.
static void fillEmptyList(Class cls, SEL sel, NSArray *list) {
    __block IMP original = hookInstance(cls, sel, ^NSArray *(id self) {
        NSArray *value = ORIGINAL(id (*)(id, SEL), original)(self, sel);
        return value.count ? value : list;
    });
}

/// Calls a setter, ignoring the exception the simulator raises for values no camera supports.
static void tolerateSetter(Class cls, SEL sel) {
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return;
    char argumentType[16] = {0};
    method_getArgumentType(method, 2, argumentType, sizeof(argumentType));
    if (argumentType[0] == 'B' || argumentType[0] == 'c') {
        __block IMP original = hookInstance(cls, sel, ^(id self, BOOL value) {
            @try { ORIGINAL(void (*)(id, SEL, BOOL), original)(self, sel, value); } @catch (NSException *exception) {}
        });
    } else if (argumentType[0] == 'q' || argumentType[0] == 'Q' || argumentType[0] == 'l' || argumentType[0] == 'i') {
        __block IMP original = hookInstance(cls, sel, ^(id self, NSInteger value) {
            @try { ORIGINAL(void (*)(id, SEL, NSInteger), original)(self, sel, value); } @catch (NSException *exception) {}
        });
    }
}

static void hookVideoDataOutput(void) {
    Class cls = [AVCaptureVideoDataOutput class];
    hookConnections(cls);

    __block IMP setSettings = hookInstance(cls, @selector(setVideoSettings:), ^(AVCaptureVideoDataOutput *self, NSDictionary *settings) {
        VFSettingsForOutput(self).videoSettings = settings;
        @try { ORIGINAL(void (*)(id, SEL, id), setSettings)(self, @selector(setVideoSettings:), settings); } @catch (NSException *exception) {}
    });
    __block IMP settings = hookInstance(cls, @selector(videoSettings), ^NSDictionary *(AVCaptureVideoDataOutput *self) {
        NSDictionary *stored = VFSettingsForOutput(self).videoSettings;
        if (stored) return stored;
        NSDictionary *original = ORIGINAL(id (*)(id, SEL), settings)(self, @selector(videoSettings));
        return original.count ? original : @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)};
    });

    NSArray *formats = @[@(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange), @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange), @(kCVPixelFormatType_32BGRA)];
    fillEmptyList(cls, @selector(availableVideoCVPixelFormatTypes), formats);
    fillEmptyList(cls, @selector(availableVideoCodecTypes), @[AVVideoCodecTypeHEVC, AVVideoCodecTypeH264]);

    NSDictionary *(^recommended)(AVCaptureVideoDataOutput *) = ^NSDictionary *(AVCaptureVideoDataOutput *output) {
        AVCaptureSession *session = VFSessionForOutput(output);
        VFSessionState *state = VFExistingStateForSession(session);
        CMVideoDimensions size = VFSensorSizeForPreset(state.preset ?: session.sessionPreset, state.videoDevice);
        CGFloat rotation = VFConnectionForOutput(output).vfRotation;
        BOOL turned = lround(rotation) % 180 != 0;
        return @{
            AVVideoCodecKey: AVVideoCodecTypeH264,
            AVVideoWidthKey: @(turned ? size.height : size.width),
            AVVideoHeightKey: @(turned ? size.width : size.height),
        };
    };
    __block IMP recommendedForType = hookInstance(cls, @selector(recommendedVideoSettingsForAssetWriterWithOutputFileType:), ^NSDictionary *(AVCaptureVideoDataOutput *self, AVFileType type) {
        if (outputIsVirtual(self)) return recommended(self);
        return ORIGINAL(id (*)(id, SEL, id), recommendedForType)(self, @selector(recommendedVideoSettingsForAssetWriterWithOutputFileType:), type);
    });
    __block IMP recommendedForCodec = hookInstance(cls, @selector(recommendedVideoSettingsForVideoCodecType:assetWriterOutputFileType:), ^NSDictionary *(AVCaptureVideoDataOutput *self, AVVideoCodecType codec, AVFileType type) {
        if (outputIsVirtual(self)) return recommended(self);
        return ORIGINAL(id (*)(id, SEL, id, id), recommendedForCodec)(self, @selector(recommendedVideoSettingsForVideoCodecType:assetWriterOutputFileType:), codec, type);
    });
}

static void hookPhotoOutput(void) {
    Class cls = [AVCapturePhotoOutput class];
    hookConnections(cls);

    __block IMP capture = hookInstance(cls, @selector(capturePhotoWithSettings:delegate:), ^(AVCapturePhotoOutput *self, AVCapturePhotoSettings *settings, id<AVCapturePhotoCaptureDelegate> delegate) {
        if (outputIsVirtual(self)) { [VFEngine.shared capturePhotoWithOutput:self settings:settings delegate:delegate]; return; }
        ORIGINAL(void (*)(id, SEL, id, id), capture)(self, @selector(capturePhotoWithSettings:delegate:), settings, delegate);
    });

    fillEmptyList(cls, @selector(availablePhotoCodecTypes), @[AVVideoCodecTypeHEVC, AVVideoCodecTypeJPEG]);
    fillEmptyList(cls, @selector(availablePhotoFileTypes), @[AVFileTypeHEIC, AVFileTypeJPEG]);
    fillEmptyList(cls, @selector(availablePhotoPixelFormatTypes), @[@(kCVPixelFormatType_32BGRA), @(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)]);
    fillEmptyList(cls, @selector(supportedFlashModes), @[@(AVCaptureFlashModeOff)]);

    if (class_getInstanceMethod(cls, @selector(maxPhotoDimensions))) {
        __block IMP getMax = hookInstance(cls, @selector(maxPhotoDimensions), ^CMVideoDimensions(AVCapturePhotoOutput *self) {
            CMVideoDimensions stored = VFSettingsForOutput(self).maxPhotoDimensions;
            if (stored.width > 0) return stored;
            return ORIGINAL(CMVideoDimensions (*)(id, SEL), getMax)(self, @selector(maxPhotoDimensions));
        });
        __block IMP setMax = hookInstance(cls, @selector(setMaxPhotoDimensions:), ^(AVCapturePhotoOutput *self, CMVideoDimensions dimensions) {
            VFSettingsForOutput(self).maxPhotoDimensions = dimensions;
            @try { ORIGINAL(void (*)(id, SEL, CMVideoDimensions), setMax)(self, @selector(setMaxPhotoDimensions:), dimensions); } @catch (NSException *exception) {}
        });
    }

    tolerateSetter(cls, @selector(setHighResolutionCaptureEnabled:));
    tolerateSetter(cls, @selector(setLivePhotoCaptureEnabled:));
    tolerateSetter(cls, @selector(setDepthDataDeliveryEnabled:));
    tolerateSetter(cls, @selector(setPortraitEffectsMatteDeliveryEnabled:));
    tolerateSetter(cls, @selector(setMaxPhotoQualityPrioritization:));
    tolerateSetter(cls, @selector(setZeroShutterLagEnabled:));
    tolerateSetter(cls, @selector(setResponsiveCaptureEnabled:));
    tolerateSetter(cls, @selector(setFastCapturePrioritizationEnabled:));
    tolerateSetter(cls, @selector(setAutoDeferredPhotoDeliveryEnabled:));

    __block IMP prepare = hookInstance(cls, @selector(setPreparedPhotoSettingsArray:completionHandler:), ^(AVCapturePhotoOutput *self, NSArray *array, void (^handler)(BOOL, NSError *)) {
        if (outputIsVirtual(self)) {
            if (handler) dispatch_async(dispatch_get_main_queue(), ^{ handler(YES, nil); });
            return;
        }
        ORIGINAL(void (*)(id, SEL, id, id), prepare)(self, @selector(setPreparedPhotoSettingsArray:completionHandler:), array, handler);
    });
}

static void hookMovieOutput(void) {
    Class cls = [AVCaptureMovieFileOutput class];
    hookConnections(cls);

    __block IMP start = hookInstance(cls, @selector(startRecordingToOutputFileURL:recordingDelegate:), ^(AVCaptureMovieFileOutput *self, NSURL *url, id<AVCaptureFileOutputRecordingDelegate> delegate) {
        if (outputIsVirtual(self)) { [VFEngine.shared startRecordingWithOutput:self url:url delegate:delegate]; return; }
        ORIGINAL(void (*)(id, SEL, id, id), start)(self, @selector(startRecordingToOutputFileURL:recordingDelegate:), url, delegate);
    });
    __block IMP stop = hookInstance(cls, @selector(stopRecording), ^(AVCaptureMovieFileOutput *self) {
        if (outputIsVirtual(self)) { [VFEngine.shared stopRecordingWithOutput:self]; return; }
        ORIGINAL(void (*)(id, SEL), stop)(self, @selector(stopRecording));
    });
    __block IMP recording = hookInstance(cls, @selector(isRecording), ^BOOL(AVCaptureMovieFileOutput *self) {
        if (outputIsVirtual(self)) return [VFEngine.shared isRecordingWithOutput:self];
        return ORIGINAL(BOOL (*)(id, SEL), recording)(self, @selector(isRecording));
    });
    __block IMP duration = hookInstance(cls, @selector(recordedDuration), ^CMTime(AVCaptureMovieFileOutput *self) {
        if (outputIsVirtual(self)) return [VFEngine.shared recordedDurationWithOutput:self];
        return ORIGINAL(CMTime (*)(id, SEL), duration)(self, @selector(recordedDuration));
    });
    __block IMP fileSize = hookInstance(cls, @selector(recordedFileSize), ^int64_t(AVCaptureMovieFileOutput *self) {
        if (outputIsVirtual(self)) return [VFEngine.shared recordedFileSizeWithOutput:self];
        return ORIGINAL(int64_t (*)(id, SEL), fileSize)(self, @selector(recordedFileSize));
    });
    __block IMP fileURL = hookInstance(cls, @selector(outputFileURL), ^NSURL *(AVCaptureMovieFileOutput *self) {
        if (outputIsVirtual(self)) return [VFEngine.shared outputFileURLWithOutput:self];
        return ORIGINAL(id (*)(id, SEL), fileURL)(self, @selector(outputFileURL));
    });
    __block IMP paused = hookInstance(cls, @selector(isRecordingPaused), ^BOOL(AVCaptureMovieFileOutput *self) {
        if (outputIsVirtual(self)) return NO;
        return ORIGINAL(BOOL (*)(id, SEL), paused)(self, @selector(isRecordingPaused));
    });

    fillEmptyList(cls, @selector(availableVideoCodecTypes), @[AVVideoCodecTypeH264]);

    __block IMP setSettings = hookInstance(cls, @selector(setOutputSettings:forConnection:), ^(AVCaptureMovieFileOutput *self, NSDictionary *settings, AVCaptureConnection *connection) {
        if (outputIsVirtual(self) || [connection isKindOfClass:[VFConnection class]]) {
            if (settings) VFSettingsForOutput(self).movieOutputSettings[@"video"] = settings;
            return;
        }
        ORIGINAL(void (*)(id, SEL, id, id), setSettings)(self, @selector(setOutputSettings:forConnection:), settings, connection);
    });
    __block IMP getSettings = hookInstance(cls, @selector(outputSettingsForConnection:), ^NSDictionary *(AVCaptureMovieFileOutput *self, AVCaptureConnection *connection) {
        if (outputIsVirtual(self) || [connection isKindOfClass:[VFConnection class]]) {
            return VFSettingsForOutput(self).movieOutputSettings[@"video"] ?: @{AVVideoCodecKey: AVVideoCodecTypeH264};
        }
        return ORIGINAL(id (*)(id, SEL, id), getSettings)(self, @selector(outputSettingsForConnection:), connection);
    });
    __block IMP keys = hookInstance(cls, @selector(supportedOutputSettingsKeysForConnection:), ^NSArray *(AVCaptureMovieFileOutput *self, AVCaptureConnection *connection) {
        if ([connection isKindOfClass:[VFConnection class]]) return @[AVVideoCodecKey];
        return ORIGINAL(id (*)(id, SEL, id), keys)(self, @selector(supportedOutputSettingsKeysForConnection:), connection);
    });
}

static void hookMetadataOutput(void) {
    Class cls = [AVCaptureMetadataOutput class];
    hookConnections(cls);

    NSArray *types = @[
        AVMetadataObjectTypeQRCode, AVMetadataObjectTypeAztecCode, AVMetadataObjectTypePDF417Code,
        AVMetadataObjectTypeDataMatrixCode, AVMetadataObjectTypeEAN13Code, AVMetadataObjectTypeEAN8Code,
        AVMetadataObjectTypeUPCECode, AVMetadataObjectTypeCode128Code, AVMetadataObjectTypeCode39Code,
        AVMetadataObjectTypeCode93Code, AVMetadataObjectTypeITF14Code, AVMetadataObjectTypeInterleaved2of5Code,
    ];
    __block IMP available = hookInstance(cls, @selector(availableMetadataObjectTypes), ^NSArray *(AVCaptureMetadataOutput *self) {
        if (outputIsVirtual(self)) return types;
        return ORIGINAL(id (*)(id, SEL), available)(self, @selector(availableMetadataObjectTypes));
    });
    __block IMP setTypes = hookInstance(cls, @selector(setMetadataObjectTypes:), ^(AVCaptureMetadataOutput *self, NSArray *wanted) {
        VFSettingsForOutput(self).metadataObjectTypes = wanted;
        @try { ORIGINAL(void (*)(id, SEL, id), setTypes)(self, @selector(setMetadataObjectTypes:), wanted); } @catch (NSException *exception) {}
    });
    __block IMP getTypes = hookInstance(cls, @selector(metadataObjectTypes), ^NSArray *(AVCaptureMetadataOutput *self) {
        NSArray *stored = VFSettingsForOutput(self).metadataObjectTypes;
        if (stored) return stored;
        return ORIGINAL(id (*)(id, SEL), getTypes)(self, @selector(metadataObjectTypes));
    });
    __block IMP setRect = hookInstance(cls, @selector(setRectOfInterest:), ^(AVCaptureMetadataOutput *self, CGRect rect) {
        VFSettingsForOutput(self).rectOfInterest = rect;
        @try { ORIGINAL(void (*)(id, SEL, CGRect), setRect)(self, @selector(setRectOfInterest:), rect); } @catch (NSException *exception) {}
    });
    hookInstance(cls, @selector(rectOfInterest), ^CGRect(AVCaptureMetadataOutput *self) {
        return VFSettingsForOutput(self).rectOfInterest;
    });
}

// MARK: - Preview layers

typedef id (*VFInitWithSession)(__attribute__((ns_consumed)) id, SEL, id) __attribute__((ns_returns_retained));
static VFInitWithSession originalInitWithSession, originalInitWithSessionNoConnection;

static void attachLayer(AVCaptureVideoPreviewLayer *layer, AVCaptureSession *_Nullable oldSession, AVCaptureSession *_Nullable newSession) {
    VFLock();
    if (oldSession) [VFStateForSession(oldSession).previewLayers removeObject:layer];
    if (newSession) [VFStateForSession(newSession).previewLayers addObject:layer];
    VFUnlock();
}

static id hookedInitWithSession(__attribute__((ns_consumed)) id self, SEL _cmd, AVCaptureSession *session) __attribute__((ns_returns_retained)) {
    AVCaptureVideoPreviewLayer *layer = originalInitWithSession(self, _cmd, session);
    if (layer && session) attachLayer(layer, nil, session);
    return layer;
}

static id hookedInitWithSessionNoConnection(__attribute__((ns_consumed)) id self, SEL _cmd, AVCaptureSession *session) __attribute__((ns_returns_retained)) {
    AVCaptureVideoPreviewLayer *layer = originalInitWithSessionNoConnection(self, _cmd, session);
    if (layer && session) attachLayer(layer, nil, session);
    return layer;
}

/// The picture shown in the layer, in layer coordinates.
static CGRect displayedRect(AVCaptureVideoPreviewLayer *layer) {
    AVCaptureSession *session = layer.session;
    VFSessionState *state = VFExistingStateForSession(session);
    CMVideoDimensions sensor = VFSensorSizeForPreset(state.preset ?: session.sessionPreset, state.videoDevice);
    BOOL turned = lround(VFConnectionForPreviewLayer(layer).vfRotation) % 180 != 0;
    CGSize picture = turned ? CGSizeMake(sensor.height, sensor.width) : CGSizeMake(sensor.width, sensor.height);
    CGRect bounds = layer.bounds;
    if ([layer.videoGravity isEqualToString:AVLayerVideoGravityResize] || picture.width == 0) return bounds;
    CGFloat sx = bounds.size.width / picture.width, sy = bounds.size.height / picture.height;
    CGFloat scale = [layer.videoGravity isEqualToString:AVLayerVideoGravityResizeAspectFill] ? MAX(sx, sy) : MIN(sx, sy);
    CGSize size = CGSizeMake(picture.width * scale, picture.height * scale);
    return CGRectMake(CGRectGetMidX(bounds) - size.width / 2, CGRectGetMidY(bounds) - size.height / 2, size.width, size.height);
}

/// Normalized sensor point → normalized point in the picture the layer shows.
static CGPoint pictureFromSensor(CGPoint p, CGFloat rotation, BOOL mirrored) {
    long turns = ((lround(rotation) / 90) % 4 + 4) % 4;
    for (long i = 0; i < turns; i++) p = CGPointMake(1 - p.y, p.x);
    if (mirrored) p.x = 1 - p.x;
    return p;
}

static CGPoint sensorFromPicture(CGPoint p, CGFloat rotation, BOOL mirrored) {
    if (mirrored) p.x = 1 - p.x;
    long turns = ((lround(rotation) / 90) % 4 + 4) % 4;
    for (long i = 0; i < turns; i++) p = CGPointMake(p.y, 1 - p.x);
    return p;
}

static CGPoint layerPointFromSensor(AVCaptureVideoPreviewLayer *layer, CGPoint p) {
    VFConnection *connection = VFConnectionForPreviewLayer(layer);
    CGPoint picture = pictureFromSensor(p, connection.vfRotation, connection.isVideoMirrored);
    CGRect rect = displayedRect(layer);
    return CGPointMake(rect.origin.x + picture.x * rect.size.width, rect.origin.y + picture.y * rect.size.height);
}

static CGPoint sensorPointFromLayer(AVCaptureVideoPreviewLayer *layer, CGPoint p) {
    VFConnection *connection = VFConnectionForPreviewLayer(layer);
    CGRect rect = displayedRect(layer);
    CGPoint picture = CGPointMake((p.x - rect.origin.x) / MAX(rect.size.width, 1), (p.y - rect.origin.y) / MAX(rect.size.height, 1));
    return sensorFromPicture(picture, connection.vfRotation, connection.isVideoMirrored);
}

static void hookPreviewLayers(void) {
    Class cls = [AVCaptureVideoPreviewLayer class];

    Method init = class_getInstanceMethod(cls, @selector(initWithSession:));
    originalInitWithSession = (VFInitWithSession)method_setImplementation(init, (IMP)hookedInitWithSession);
    Method initNoConnection = class_getInstanceMethod(cls, @selector(initWithSessionWithNoConnection:));
    if (initNoConnection) originalInitWithSessionNoConnection = (VFInitWithSession)method_setImplementation(initNoConnection, (IMP)hookedInitWithSessionNoConnection);

    __block IMP setSession = hookInstance(cls, @selector(setSession:), ^(AVCaptureVideoPreviewLayer *self, AVCaptureSession *session) {
        AVCaptureSession *old = self.session;
        ORIGINAL(void (*)(id, SEL, id), setSession)(self, @selector(setSession:), session);
        attachLayer(self, old, session);
    });
    __block IMP setSessionNoConnection = hookInstance(cls, @selector(setSessionWithNoConnection:), ^(AVCaptureVideoPreviewLayer *self, AVCaptureSession *session) {
        AVCaptureSession *old = self.session;
        ORIGINAL(void (*)(id, SEL, id), setSessionNoConnection)(self, @selector(setSessionWithNoConnection:), session);
        attachLayer(self, old, session);
    });

    __block IMP connection = hookInstance(cls, @selector(connection), ^AVCaptureConnection *(AVCaptureVideoPreviewLayer *self) {
        if (sessionIsVirtual(self.session)) return VFConnectionForPreviewLayer(self);
        return ORIGINAL(id (*)(id, SEL), connection)(self, @selector(connection));
    });
    __block IMP previewing = hookInstance(cls, @selector(isPreviewing), ^BOOL(AVCaptureVideoPreviewLayer *self) {
        VFSessionState *state = VFExistingStateForSession(self.session);
        if (state.inputs.count) return state.running;
        return ORIGINAL(BOOL (*)(id, SEL), previewing)(self, @selector(isPreviewing));
    });

    __block IMP toDevice = hookInstance(cls, @selector(captureDevicePointOfInterestForPoint:), ^CGPoint(AVCaptureVideoPreviewLayer *self, CGPoint point) {
        if (sessionIsVirtual(self.session)) return sensorPointFromLayer(self, point);
        return ORIGINAL(CGPoint (*)(id, SEL, CGPoint), toDevice)(self, @selector(captureDevicePointOfInterestForPoint:), point);
    });
    __block IMP toLayer = hookInstance(cls, @selector(pointForCaptureDevicePointOfInterest:), ^CGPoint(AVCaptureVideoPreviewLayer *self, CGPoint point) {
        if (sessionIsVirtual(self.session)) return layerPointFromSensor(self, point);
        return ORIGINAL(CGPoint (*)(id, SEL, CGPoint), toLayer)(self, @selector(pointForCaptureDevicePointOfInterest:), point);
    });
    __block IMP toMetadataRect = hookInstance(cls, @selector(metadataOutputRectOfInterestForRect:), ^CGRect(AVCaptureVideoPreviewLayer *self, CGRect rect) {
        if (!sessionIsVirtual(self.session)) return ORIGINAL(CGRect (*)(id, SEL, CGRect), toMetadataRect)(self, @selector(metadataOutputRectOfInterestForRect:), rect);
        CGPoint a = sensorPointFromLayer(self, rect.origin), b = sensorPointFromLayer(self, CGPointMake(CGRectGetMaxX(rect), CGRectGetMaxY(rect)));
        return CGRectMake(MIN(a.x, b.x), MIN(a.y, b.y), fabs(b.x - a.x), fabs(b.y - a.y));
    });
    __block IMP fromMetadataRect = hookInstance(cls, @selector(rectForMetadataOutputRectOfInterest:), ^CGRect(AVCaptureVideoPreviewLayer *self, CGRect rect) {
        if (!sessionIsVirtual(self.session)) return ORIGINAL(CGRect (*)(id, SEL, CGRect), fromMetadataRect)(self, @selector(rectForMetadataOutputRectOfInterest:), rect);
        CGPoint a = layerPointFromSensor(self, rect.origin), b = layerPointFromSensor(self, CGPointMake(CGRectGetMaxX(rect), CGRectGetMaxY(rect)));
        return CGRectMake(MIN(a.x, b.x), MIN(a.y, b.y), fabs(b.x - a.x), fabs(b.y - a.y));
    });
    __block IMP transform = hookInstance(cls, @selector(transformedMetadataObjectForMetadataObject:), ^AVMetadataObject *(AVCaptureVideoPreviewLayer *self, AVMetadataObject *object) {
        if (![object isKindOfClass:[VFMachineReadableCode class]]) {
            return ORIGINAL(id (*)(id, SEL, id), transform)(self, @selector(transformedMetadataObjectForMetadataObject:), object);
        }
        VFMachineReadableCode *code = (VFMachineReadableCode *)object;
        NSMutableArray *corners = [NSMutableArray array];
        CGFloat minX = CGFLOAT_MAX, minY = CGFLOAT_MAX, maxX = -CGFLOAT_MAX, maxY = -CGFLOAT_MAX;
        for (NSDictionary *corner in code.corners) {
            CGPoint p;
            CGPointMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)corner, &p);
            p = layerPointFromSensor(self, p);
            minX = MIN(minX, p.x); maxX = MAX(maxX, p.x); minY = MIN(minY, p.y); maxY = MAX(maxY, p.y);
            [corners addObject:(__bridge_transfer NSDictionary *)CGPointCreateDictionaryRepresentation(p)];
        }
        return [VFMachineReadableCode codeWithType:code.type string:code.stringValue bounds:CGRectMake(minX, minY, maxX - minX, maxY - minY) corners:corners time:code.time];
    });
}

// MARK: - Entry

static BOOL isUserProcess(void) {
    if (getenv("VIEWFINDER_FORCE")) return YES;
    NSString *executable = NSBundle.mainBundle.executablePath;
    if (!executable) return NO;
    // System apps and daemons live in the simulator runtime; user apps do not.
    NSString *runtimeRoot = NSProcessInfo.processInfo.environment[@"IPHONE_SIMULATOR_ROOT"] ?: NSProcessInfo.processInfo.environment[@"SIMULATOR_ROOT"];
    if (runtimeRoot.length && [executable hasPrefix:runtimeRoot]) return NO;
    if ([executable containsString:@"/Library/Developer/CoreSimulator/Volumes/"]) return NO;
    if ([executable hasPrefix:@"/Library/Developer/CoreSimulator/"] || [executable hasPrefix:@"/Applications/Xcode"]) return NO;
    return YES;
}

__attribute__((constructor)) static void VFStart(void) {
    @autoreleasepool {
        if (getenv("VIEWFINDER_DISABLE") || !isUserProcess()) return;
        hookDevices();
        hookDiscovery();
        hookInputs();
        hookSessions();
        hookConnections([AVCaptureOutput class]);
        hookVideoDataOutput();
        hookPhotoOutput();
        hookMovieOutput();
        hookMetadataOutput();
        hookPreviewLayers();
        VFLog(@"Virtual camera ready in %@.", NSBundle.mainBundle.bundleIdentifier ?: NSProcessInfo.processInfo.processName);
    }
}
