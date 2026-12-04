#import "CGVirtualDisplayPrivate.h"

#import <objc/runtime.h>

static BOOL instancesRespond(Class cls, NSArray<NSString *> *selectors)
{
    if (cls == Nil) return NO;
    for (NSString *name in selectors) {
        if (![cls instancesRespondToSelector:NSSelectorFromString(name)]) return NO;
    }
    return YES;
}

BOOL IDSVirtualDisplayAPIAvailable(void)
{
    static BOOL available;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        available =
            instancesRespond(NSClassFromString(@"CGVirtualDisplayDescriptor"), @[
                @"setName:", @"setMaxPixelsWide:", @"setMaxPixelsHigh:",
                @"setSizeInMillimeters:", @"setVendorID:", @"setProductID:",
                @"setSerialNum:", @"setTerminationHandler:", @"setDispatchQueue:",
            ])
            && instancesRespond(NSClassFromString(@"CGVirtualDisplaySettings"), @[
                @"setModes:", @"setHiDPI:",
            ])
            && instancesRespond(NSClassFromString(@"CGVirtualDisplayMode"), @[
                @"initWithWidth:height:refreshRate:",
            ])
            && instancesRespond(NSClassFromString(@"CGVirtualDisplay"), @[
                @"initWithDescriptor:", @"applySettings:", @"displayID",
            ]);
    });
    return available;
}

CGVirtualDisplayDescriptor *IDSNewVirtualDisplayDescriptor(void)
{
    if (!IDSVirtualDisplayAPIAvailable()) return nil;
    return [[NSClassFromString(@"CGVirtualDisplayDescriptor") alloc] init];
}

CGVirtualDisplaySettings *IDSNewVirtualDisplaySettings(void)
{
    if (!IDSVirtualDisplayAPIAvailable()) return nil;
    return [[NSClassFromString(@"CGVirtualDisplaySettings") alloc] init];
}

id IDSNewVirtualDisplayMode(NSUInteger width, NSUInteger height,
                            CGFloat refreshRate)
{
    if (!IDSVirtualDisplayAPIAvailable()) return nil;
    return [[NSClassFromString(@"CGVirtualDisplayMode") alloc]
        initWithWidth:width height:height refreshRate:refreshRate];
}

CGVirtualDisplay *IDSNewVirtualDisplay(CGVirtualDisplayDescriptor *descriptor)
{
    if (!IDSVirtualDisplayAPIAvailable()) return nil;
    return [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:descriptor];
}
