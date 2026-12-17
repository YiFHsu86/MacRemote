#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// 私有 API CGVirtualDisplay 的薄封装（运行时查类，系统不支持时返回 nil，不会崩溃）。
/// 对象释放即移除虚拟显示器。
@interface MRVirtualDisplay : NSObject
@property (nonatomic, readonly) CGDirectDisplayID displayID;
@property (nonatomic, readonly) unsigned int width;
@property (nonatomic, readonly) unsigned int height;

+ (BOOL)isSupported;
/// width/height 为逻辑点；hiDPI 时像素为 2 倍。
- (nullable instancetype)initWithName:(NSString *)name width:(unsigned int)width height:(unsigned int)height
                                hiDPI:(BOOL)hiDPI refreshRate:(double)refreshRate;
@end

NS_ASSUME_NONNULL_END
