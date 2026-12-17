#import "VirtualDisplayShim.h"
#include <TargetConditionals.h>

#if TARGET_OS_OSX

// 以下为 CoreGraphics 私有类的已知接口，仅以协议声明，避免链接期依赖。
@protocol MRCGVirtualDisplayDescriptor <NSObject>
@property (retain, nonatomic) dispatch_queue_t queue;
@property (retain, nonatomic) NSString *name;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int serialNum;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int vendorID;
@property (copy, nonatomic) void (^terminationHandler)(id, id);
@end

@protocol MRCGVirtualDisplayMode <NSObject>
- (instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
@end

@protocol MRCGVirtualDisplaySettings <NSObject>
@property (retain, nonatomic) NSArray *modes;
@property (nonatomic) unsigned int hiDPI;
@end

@protocol MRCGVirtualDisplay <NSObject>
- (instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
@property (readonly, nonatomic) unsigned int displayID;
@end

@implementation MRVirtualDisplay {
    id _display;
}

+ (BOOL)isSupported {
    return NSClassFromString(@"CGVirtualDisplay") && NSClassFromString(@"CGVirtualDisplayDescriptor")
        && NSClassFromString(@"CGVirtualDisplaySettings") && NSClassFromString(@"CGVirtualDisplayMode");
}

- (nullable instancetype)initWithName:(NSString *)name width:(unsigned int)width height:(unsigned int)height
                                hiDPI:(BOOL)hiDPI refreshRate:(double)refreshRate {
    if (!(self = [super init]) || ![MRVirtualDisplay isSupported]) return nil;
    unsigned int scale = hiDPI ? 2 : 1;
    id<MRCGVirtualDisplayDescriptor> desc = [[NSClassFromString(@"CGVirtualDisplayDescriptor") alloc] init];
    desc.queue = dispatch_get_main_queue();
    desc.name = name;
    desc.maxPixelsWide = width * scale;
    desc.maxPixelsHigh = height * scale;
    // 按约 110 dpi（逻辑）估算物理尺寸，让系统选合适的默认缩放。
    desc.sizeInMillimeters = CGSizeMake(width * 25.4 / 110.0, height * 25.4 / 110.0);
    desc.vendorID = 0x4D52;   // "MR"
    desc.productID = 0x0001;
    desc.serialNum = (unsigned int)(width << 16 | height);
    desc.terminationHandler = ^(id a, id b) {};

    id<MRCGVirtualDisplay> display = [(id<MRCGVirtualDisplay>)[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:desc];
    if (!display || display.displayID == 0) return nil;

    id<MRCGVirtualDisplaySettings> settings = [[NSClassFromString(@"CGVirtualDisplaySettings") alloc] init];
    settings.hiDPI = hiDPI ? 1 : 0;
    NSMutableArray *modes = [NSMutableArray array];
    [modes addObject:[(id<MRCGVirtualDisplayMode>)[NSClassFromString(@"CGVirtualDisplayMode") alloc] initWithWidth:width height:height refreshRate:refreshRate]];
    // 只提供这一个模式：若同时给 1x 后备模式，系统可能默认选 1x，画面里的字会小一半。
    settings.modes = modes;
    if (![display applySettings:settings]) return nil;

    _display = display;
    _displayID = display.displayID;
    _width = width;
    _height = height;
    return self;
}

@end

#else

@implementation MRVirtualDisplay
+ (BOOL)isSupported { return NO; }
- (nullable instancetype)initWithName:(NSString *)name width:(unsigned int)width height:(unsigned int)height
                                hiDPI:(BOOL)hiDPI refreshRate:(double)refreshRate { return nil; }
@end

#endif
