//
//  VFStubs.m
//  ViewfinderSimCamera
//
//  The fake objects are instances of AVFoundation subclasses created without
//  AVFoundation's initializers, so AVFoundation's private state inside them is
//  empty. Any AVFoundation method that reached that state could crash. Each
//  fake class therefore gets, for every AVFoundation method it does not
//  implement itself, either NSObject's version (for NSObject's own methods,
//  such as -description or KVO's storage) or a stand-in that returns zero of
//  the method's return type.
//

#import "VFInternal.h"
#import <objc/runtime.h>

// MARK: Stand-ins, one per return type

typedef struct { double a, b; } VFD2;
typedef struct { double a, b, c, d; } VFD4;
typedef struct { double a, b, c, d, e, f; } VFD6;
typedef struct { float a, b; } VFF2;
typedef struct { float a, b, c; } VFF3;
typedef struct { int32_t a, b; } VFI2;
typedef struct { uint64_t a, b; } VFQ2;
typedef struct { int64_t value; int32_t timescale; uint32_t flags; int64_t epoch; } VFTime;
typedef struct { VFTime a, b; } VFTimeRange;

static void stub_void(id self, SEL _cmd) {}
static void *stub_pointer(id self, SEL _cmd) { return NULL; }
static long long stub_integer(id self, SEL _cmd) { return 0; }
static float stub_float(id self, SEL _cmd) { return 0; }
static double stub_double(id self, SEL _cmd) { return 0; }
static VFD2 stub_d2(id self, SEL _cmd) { return (VFD2){0}; }
static VFD4 stub_d4(id self, SEL _cmd) { return (VFD4){0}; }
static VFD6 stub_d6(id self, SEL _cmd) { return (VFD6){0}; }
static VFF2 stub_f2(id self, SEL _cmd) { return (VFF2){0}; }
static VFF3 stub_f3(id self, SEL _cmd) { return (VFF3){0}; }
static VFI2 stub_i2(id self, SEL _cmd) { return (VFI2){0}; }
static VFQ2 stub_q2(id self, SEL _cmd) { return (VFQ2){0}; }
static VFTime stub_time(id self, SEL _cmd) { return (VFTime){0}; }
static VFTimeRange stub_time_range(id self, SEL _cmd) { return (VFTimeRange){0}; }

/// The leaf types of a struct encoding, without names: "{CGRect={CGPoint=dd}{CGSize=dd}}" → "dddd".
static NSString *_Nullable flattenStruct(const char *type) {
    NSMutableString *out = [NSMutableString string];
    const char *p = type;
    while (*p) {
        char c = *p;
        if (c == '{') {
            // Skip the struct's name.
            const char *eq = strchr(p, '=');
            if (!eq) return nil;
            p = eq + 1;
            continue;
        }
        if (c == '}') { p++; continue; }
        if (c == '[' || c == '(' || c == '^' || c == '@' || c == 'b') return nil;
        if (c >= '0' && c <= '9') break; // offsets that follow the type
        [out appendFormat:@"%c", c];
        p++;
    }
    return out;
}

static IMP _Nullable stubForReturnType(const char *type) {
    // Skip type qualifiers (const, in, out, oneway …).
    while (*type && strchr("rnNoORV", *type)) type++;
    switch (*type) {
        case 'v': return (IMP)stub_void;
        case '@': case '#': case ':': case '*': case '^': return (IMP)stub_pointer;
        case 'c': case 'C': case 's': case 'S': case 'i': case 'I':
        case 'l': case 'L': case 'q': case 'Q': case 'B': return (IMP)stub_integer;
        case 'f': return (IMP)stub_float;
        case 'd': return (IMP)stub_double;
        case '{': {
            NSString *leaves = flattenStruct(type);
            if (!leaves) return NULL;
            NSDictionary<NSString *, NSValue *> *stubs = @{
                @"dd": [NSValue valueWithPointer:(void *)stub_d2],
                @"dddd": [NSValue valueWithPointer:(void *)stub_d4],
                @"dddddd": [NSValue valueWithPointer:(void *)stub_d6],
                @"ff": [NSValue valueWithPointer:(void *)stub_f2],
                @"fff": [NSValue valueWithPointer:(void *)stub_f3],
                @"ii": [NSValue valueWithPointer:(void *)stub_i2],
                @"QQ": [NSValue valueWithPointer:(void *)stub_q2],
                @"qq": [NSValue valueWithPointer:(void *)stub_q2],
                @"qiIq": [NSValue valueWithPointer:(void *)stub_time],
                @"qiIqqiIq": [NSValue valueWithPointer:(void *)stub_time_range],
            };
            return (IMP)stubs[leaves].pointerValue;
        }
        default: return NULL;
    }
}

static BOOL classImplements(Class cls, SEL sel) {
    unsigned count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    BOOL found = NO;
    for (unsigned i = 0; i < count && !found; i++) found = method_getName(methods[i]) == sel;
    free(methods);
    return found;
}

void VFInstallStubs(Class cls) {
    Class nsobject = [NSObject class];
    for (Class c = class_getSuperclass(cls); c && c != nsobject; c = class_getSuperclass(c)) {
        if (strncmp(class_getName(c), "AV", 2) != 0) continue;

        unsigned count = 0;
        Method *methods = class_copyMethodList(c, &count);
        for (unsigned i = 0; i < count; i++) {
            SEL sel = method_getName(methods[i]);
            const char *name = sel_getName(sel);
            const char *types = method_getTypeEncoding(methods[i]);
            if (strncmp(name, "init", 4) == 0 || strcmp(name, ".cxx_destruct") == 0) continue;
            if (classImplements(cls, sel)) continue;

            Method nsobjectMethod = class_getInstanceMethod(nsobject, sel);
            IMP imp = nsobjectMethod ? method_getImplementation(nsobjectMethod) : stubForReturnType(types);
            if (imp) class_addMethod(cls, sel, imp, types);
        }
        free(methods);
    }
}

id VFCreateInstance(Class cls) {
    // Declared OBJC_RETURNS_RETAINED, so ARC balances it.
    return class_createInstance(cls, 0);
}
