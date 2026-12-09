//
//  VirtualDisplay.m
//  参考公开开源实现（DeskPad, MIT / SimpleDisplay 等）对 CGVirtualDisplay 私有接口的用法，
//  封装成 C 接口供 Swift 调用。仅供本机个人使用。
//

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <dispatch/dispatch.h>

#pragma mark - 私有类声明

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(NSUInteger)width height:(NSUInteger)height refreshRate:(CGFloat)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (retain, nonatomic) NSArray *modes;
@property (nonatomic) unsigned int hiDPI;
@end

@interface CGVirtualDisplayDescriptor : NSObject
@property (retain, nonatomic) dispatch_queue_t queue;
@property (retain, nonatomic) NSString *name;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int serialNum;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int vendorID;
- (void)setDispatchQueue:(dispatch_queue_t)queue;
@end

@interface CGVirtualDisplay : NSObject
@property (readonly, nonatomic) CGDirectDisplayID displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

#pragma mark - 对外接口

/// 创建一个虚拟显示器，返回不透明句柄；失败返回 NULL
void *PadLinkVirtualDisplayCreate(const char *name, unsigned int width, unsigned int height, int scale)
{
    @autoreleasepool {
        Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
        Class displayClass = NSClassFromString(@"CGVirtualDisplay");
        Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
        Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
        if (!descriptorClass || !displayClass || !settingsClass || !modeClass) {
            NSLog(@"[PadLink] CGVirtualDisplay 私有类不存在，当前系统不支持");
            return NULL;
        }

        CGVirtualDisplayDescriptor *descriptor = [[descriptorClass alloc] init];
        if ([descriptor respondsToSelector:@selector(setDispatchQueue:)]) {
            [descriptor setDispatchQueue:dispatch_get_main_queue()];
        }
        descriptor.name = [NSString stringWithUTF8String:name ?: "PadLink Virtual Display"];
        descriptor.maxPixelsWide = width * (unsigned)MAX(scale, 1);
        descriptor.maxPixelsHigh = height * (unsigned)MAX(scale, 1);
        // 按 264 ppi 估算物理尺寸，系统据此推算 DPI
        descriptor.sizeInMillimeters = CGSizeMake(width * 0.264, height * 0.264);
        descriptor.serialNum = 0x0001;
        descriptor.productID = 0x7064;
        descriptor.vendorID = 0x1234;

        CGVirtualDisplay *display = [[displayClass alloc] initWithDescriptor:descriptor];
        if (!display) {
            NSLog(@"[PadLink] 虚拟显示器创建失败");
            return NULL;
        }

        CGVirtualDisplaySettings *settings = [[settingsClass alloc] init];
        settings.hiDPI = (scale > 1) ? 1 : 0;
        id mode = [[modeClass alloc] initWithWidth:(NSUInteger)width
                                            height:(NSUInteger)height
                                       refreshRate:60.0];
        if (mode) {
            settings.modes = @[mode];
        }
        if (![display applySettings:settings]) {
            NSLog(@"[PadLink] 虚拟显示器模式应用失败");
            return NULL;
        }

        NSLog(@"[PadLink] 虚拟显示器已创建 displayID=%u", (unsigned)display.displayID);
        return (__bridge_retained void *)display;
    }
}

unsigned int PadLinkVirtualDisplayID(void *handle)
{
    if (!handle) { return 0; }
    CGVirtualDisplay *display = (__bridge CGVirtualDisplay *)handle;
    return (unsigned int)display.displayID;
}

void PadLinkVirtualDisplayDestroy(void *handle)
{
    if (!handle) { return; }
    CFRelease(handle);
    NSLog(@"[PadLink] 虚拟显示器已释放");
}

/// 把 display 设为 master 的镜像（两者都由外部传入，单位是 CGDirectDisplayID）
int PadLinkMirrorDisplay(unsigned int display, unsigned int master)
{
    if (display == 0 || master == 0 || display == master) { return -1; }

    CGDisplayConfigRef config = NULL;
    CGError err = CGBeginDisplayConfiguration(&config);
    if (err != kCGErrorSuccess) { return (int)err; }

    err = CGConfigureDisplayMirrorOfDisplay(config, (CGDirectDisplayID)display, (CGDirectDisplayID)master);
    if (err != kCGErrorSuccess) {
        CGCancelDisplayConfiguration(config);
        return (int)err;
    }
    // 注意：把随航屏设成镜像会被系统当场断会话，且 permanently 还会留下
    // 「Hardware Mirror」脏残留（实测两次）。这里保持临时生效，不留残留。
    err = CGCompleteDisplayConfiguration(config, kCGConfigureForAppOnly);
    return (int)err;
}

/// 取消镜像
int PadLinkUnmirrorDisplay(unsigned int display)
{
    if (display == 0) { return -1; }
    CGDisplayConfigRef config = NULL;
    CGError err = CGBeginDisplayConfiguration(&config);
    if (err != kCGErrorSuccess) { return (int)err; }
    err = CGConfigureDisplayMirrorOfDisplay(config, (CGDirectDisplayID)display, kCGNullDirectDisplay);
    if (err != kCGErrorSuccess) {
        CGCancelDisplayConfiguration(config);
        return (int)err;
    }
    // 必须用 permanently：forAppOnly 只是临时改变，系统会按上次保存的布局还原回去
    return (int)CGCompleteDisplayConfiguration(config, kCGConfigurePermanently);
}

/// 设置显示器的原点（用于把虚拟屏摆到看不见的位置）
int PadLinkSetDisplayOrigin(unsigned int display, int x, int y)
{
    if (display == 0) { return -1; }
    CGDisplayConfigRef config = NULL;
    CGError err = CGBeginDisplayConfiguration(&config);
    if (err != kCGErrorSuccess) { return (int)err; }
    err = CGConfigureDisplayOrigin(config, (CGDirectDisplayID)display, x, y);
    if (err != kCGErrorSuccess) {
        CGCancelDisplayConfiguration(config);
        return (int)err;
    }
    // 必须用 permanently：forAppOnly 只是临时改变，系统会按上次保存的布局还原回去，
    // 幻影屏的离屏负坐标就守不住。
    return (int)CGCompleteDisplayConfiguration(config, kCGConfigurePermanently);
}
