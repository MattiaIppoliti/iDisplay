#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

@interface CGVirtualDisplayMode : NSObject
@property(readonly, nonatomic) CGFloat refreshRate;
@property(readonly, nonatomic) NSUInteger width;
@property(readonly, nonatomic) NSUInteger height;
- (instancetype)initWithWidth:(NSUInteger)width
                       height:(NSUInteger)height
                  refreshRate:(CGFloat)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
- (instancetype)init;
/* Untyped on purpose: bridging a typed array to Swift would name the
 * CGVirtualDisplayMode class and bind it at launch. */
@property(retain, nonatomic) NSArray *modes;
@property(nonatomic) unsigned int hiDPI;
@end

@class CGVirtualDisplayDescriptor;

@interface CGVirtualDisplay : NSObject
@property(readonly, nonatomic) CGDirectDisplayID displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

@interface CGVirtualDisplayDescriptor : NSObject
- (instancetype)init;
@property(retain, nonatomic) NSString *name;
@property(nonatomic) unsigned int maxPixelsHigh;
@property(nonatomic) unsigned int maxPixelsWide;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) unsigned int serialNum;
@property(nonatomic) unsigned int productID;
@property(nonatomic) unsigned int vendorID;
@property(copy, nonatomic) void (^terminationHandler)(id, CGVirtualDisplay *);
- (void)setDispatchQueue:(dispatch_queue_t)queue;
@end

/* CGVirtualDisplay is private CoreGraphics API, the only way macOS offers to
 * add a display without hardware. The declarations above give Swift the
 * types; nothing may name the classes directly, or the helper binds them at
 * launch and stops starting at all on a macOS that drops or renames them.
 * These functions look every class and method up at run time and return
 * NULL (or NO) when one is missing, so the helper can say so instead. */

/* YES when all four classes and every method the helper calls exist. */
BOOL IDSVirtualDisplayAPIAvailable(void);
CGVirtualDisplayDescriptor *_Nullable IDSNewVirtualDisplayDescriptor(void);
CGVirtualDisplaySettings *_Nullable IDSNewVirtualDisplaySettings(void);
/* A CGVirtualDisplayMode for CGVirtualDisplaySettings.modes, returned as id
 * so Swift never needs the class to build the array. */
id _Nullable IDSNewVirtualDisplayMode(NSUInteger width, NSUInteger height,
                                      CGFloat refreshRate);
CGVirtualDisplay *_Nullable IDSNewVirtualDisplay(CGVirtualDisplayDescriptor *descriptor);

NS_ASSUME_NONNULL_END
