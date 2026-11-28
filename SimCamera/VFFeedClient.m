//
//  VFFeedClient.m
//  ViewfinderSimCamera
//
//  Reads frames from the Mac app's shared memory segment. While the app is not
//  running it produces a "no feed" card instead, so the camera always shows
//  something and says what to do.
//

#import "VFInternal.h"
#import "vf_feed.h"
#import <CoreText/CoreText.h>
#import <UIKit/UIKit.h>

static const uint64_t kMillisecond = 1000000ull;

@implementation VFFeedClient {
    dispatch_queue_t _queue;
    dispatch_source_t _timer;
    vf_feed *_feed;
    uint64_t _lastSeq;
    uint64_t _lastOpenAttempt;
    uint64_t _lastPing;
    uint64_t _lastFallback;
    uint64_t _deadSince;
    uint64_t _fallbackFrame;
    CVPixelBufferRef _latest;
    void (^_handler)(CVPixelBufferRef);
    NSString *_clientName;
    const char *_simulatorUDID;
    BOOL _removed;
}

+ (instancetype)shared {
    static VFFeedClient *client;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ client = [VFFeedClient new]; });
    return client;
}

- (instancetype)init {
    if ((self = [super init])) {
        _queue = dispatch_queue_create("com.viewfinder.feed", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        NSString *bundle = NSBundle.mainBundle.bundleIdentifier ?: NSProcessInfo.processInfo.processName;
        _clientName = bundle;
        // Set by the simulator for every process it runs.
        _simulatorUDID = getenv("SIMULATOR_UDID");
    }
    return self;
}

- (void)startWithHandler:(void (^)(CVPixelBufferRef))handler {
    dispatch_async(_queue, ^{
        self->_handler = handler;
        if (self->_timer) return;
        self->_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self->_queue);
        dispatch_source_set_timer(self->_timer, DISPATCH_TIME_NOW, 4 * kMillisecond, 1 * kMillisecond);
        __weak VFFeedClient *weakSelf = self;
        dispatch_source_set_event_handler(self->_timer, ^{ [weakSelf tick]; });
        dispatch_resume(self->_timer);
    });
}

- (void)stop {
    dispatch_async(_queue, ^{
        if (self->_timer) dispatch_source_cancel(self->_timer);
        self->_timer = nil;
        self->_handler = nil;
    });
}

- (CVPixelBufferRef)copyLatestFrame {
    @synchronized (self) { return _latest ? CVPixelBufferRetain(_latest) : NULL; }
}

// MARK: Polling

- (void)tick {
    uint64_t now = vf_now_ns();
    if (!_feed && now - _lastOpenAttempt > 500 * kMillisecond) {
        _lastOpenAttempt = now;
        _feed = vf_feed_open(false);
        if (_feed) VFLog(@"Connected to the Viewfinder feed.");
    }

    if (_feed) {
        if (now - _lastPing > 250 * kMillisecond) {
            _lastPing = now;
            vf_feed_client_ping(_feed, getpid(), _clientName.UTF8String);
        }
        if (vf_feed_publisher_alive(_feed, 1500 * kMillisecond)) {
            _deadSince = 0;
            BOOL removed = vf_feed_is_removed(_feed, _simulatorUDID);
            if (removed != _removed) {
                _removed = removed;
                if (removed) VFLog(@"Viewfinder was turned off for this simulator; showing the removed card.");
                else VFLog(@"Viewfinder was turned back on for this simulator.");
            }
            if (!removed) {
                [self readFrame];
                return;
            }
            // Removed: fall through to the card below.
        } else {
            _removed = NO; // with no publisher, "no feed" is the truer card
            if (_deadSince == 0) _deadSince = now;
            if (now - _deadSince > 3000 * kMillisecond) {
                // The Mac app may come back with a new segment: reopen then.
                vf_feed_close(_feed);
                _feed = NULL;
                _deadSince = 0;
            }
        }
    }

    if (now - _lastFallback >= 66 * kMillisecond) {
        _lastFallback = now;
        CVPixelBufferRef card = _removed && _feed ? [self createRemovedCard] : [self createNoFeedCard];
        if (card) {
            [self deliver:card];
            CVPixelBufferRelease(card);
        }
    }
}

- (void)readFrame {
    vf_frame_info info;
    if (!vf_feed_peek(_feed, &info) || info.seq == _lastSeq) return;

    CVPixelBufferRef buffer = [self createBufferWidth:info.width height:info.height];
    if (!buffer) return;
    CVPixelBufferLockBaseAddress(buffer, 0);
    BOOL copied = vf_feed_copy(_feed, &info, CVPixelBufferGetBaseAddress(buffer), CVPixelBufferGetBytesPerRow(buffer));
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    if (copied) {
        _lastSeq = info.seq;
        [self deliver:buffer];
    }
    CVPixelBufferRelease(buffer);
}

- (void)deliver:(CVPixelBufferRef)frame {
    @synchronized (self) {
        if (_latest) CVPixelBufferRelease(_latest);
        _latest = CVPixelBufferRetain(frame);
    }
    if (_handler) _handler(frame);
}

- (CVPixelBufferRef)createBufferWidth:(size_t)width height:(size_t)height CF_RETURNS_RETAINED {
    static CVPixelBufferPoolRef pool;
    static size_t poolWidth, poolHeight;
    if (!pool || poolWidth != width || poolHeight != height) {
        if (pool) CVPixelBufferPoolRelease(pool);
        NSDictionary *attributes = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (id)kCVPixelBufferWidthKey: @(width),
            (id)kCVPixelBufferHeightKey: @(height),
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (id)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES,
        };
        CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attributes, &pool);
        poolWidth = width;
        poolHeight = height;
    }
    CVPixelBufferRef buffer = NULL;
    if (pool) CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer);
    return buffer;
}

// MARK: No feed card

static void drawText(CGContextRef context, NSString *text, CGFloat size, CGFloat weight, CGFloat alpha, CGFloat centerX, CGFloat baselineY) {
    UIFont *font = [UIFont systemFontOfSize:size weight:weight];
    NSAttributedString *string = [[NSAttributedString alloc] initWithString:text attributes:@{
        (id)kCTFontAttributeName: (__bridge id)(__bridge CTFontRef)font,
        (id)kCTForegroundColorAttributeName: (__bridge id)[UIColor colorWithWhite:1 alpha:alpha].CGColor,
    }];
    CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)string);
    CGFloat width = CTLineGetTypographicBounds(line, NULL, NULL, NULL);
    CGContextSetTextMatrix(context, CGAffineTransformIdentity);
    CGContextSetTextPosition(context, centerX - width / 2, baselineY);
    CTLineDraw(line, context);
    CFRelease(line);
}

- (CVPixelBufferRef)createNoFeedCard CF_RETURNS_RETAINED {
    return [self createCardWithTitle:@"No feed from your Mac" hint:@"Open the Viewfinder app, or run" command:@"viewfinder pattern"];
}

- (CVPixelBufferRef)createRemovedCard CF_RETURNS_RETAINED {
    return [self createCardWithTitle:@"Camera removed" hint:@"Relaunch this app, or tick this" command:@"simulator in Viewfinder again"];
}

- (CVPixelBufferRef)createCardWithTitle:(NSString *)title hint:(NSString *)hint command:(NSString *)command CF_RETURNS_RETAINED {
    const size_t width = 1080, height = 1440;
    CVPixelBufferRef buffer = [self createBufferWidth:width height:height];
    if (!buffer) return NULL;
    _fallbackFrame++;

    CVPixelBufferLockBaseAddress(buffer, 0);
    CGColorSpaceRef sRGB = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(buffer), width, height, 8, CVPixelBufferGetBytesPerRow(buffer), sRGB, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(sRGB);

    // Dark ground with slowly drifting diagonal bands, so a frozen picture is
    // easy to tell from a live one.
    CGContextSetRGBFillColor(context, 0.08, 0.09, 0.11, 1);
    CGContextFillRect(context, CGRectMake(0, 0, width, height));
    CGFloat offset = fmod(_fallbackFrame * 4.0, 160.0);
    CGContextSetRGBFillColor(context, 1, 1, 1, 0.035);
    for (CGFloat x = -(CGFloat)height - 160 + offset; x < width + 160; x += 160) {
        CGContextBeginPath(context);
        CGContextMoveToPoint(context, x, 0);
        CGContextAddLineToPoint(context, x + 80, 0);
        CGContextAddLineToPoint(context, x + 80 + height, height);
        CGContextAddLineToPoint(context, x + height, height);
        CGContextClosePath(context);
        CGContextFillPath(context);
    }

    // Upright markers: the top bar is wider than the bottom one.
    CGContextSetRGBFillColor(context, 1, 0.78, 0.2, 0.9);
    CGContextFillRect(context, CGRectMake(width / 2 - 120, height - 60, 240, 14));
    CGContextFillRect(context, CGRectMake(width / 2 - 40, 46, 80, 14));

    CGFloat midX = width / 2.0;
    drawText(context, @"Viewfinder", 96, UIFontWeightBold, 1, midX, height / 2 + 90);
    drawText(context, title, 46, UIFontWeightMedium, 0.85, midX, height / 2 + 10);
    drawText(context, hint, 34, UIFontWeightRegular, 0.6, midX, height / 2 - 80);
    drawText(context, command, 34, UIFontWeightSemibold, 0.8, midX, height / 2 - 130);

    CGContextRelease(context);
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    return buffer;
}

@end
