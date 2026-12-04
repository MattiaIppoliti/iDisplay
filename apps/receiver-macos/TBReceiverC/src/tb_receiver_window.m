#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>

#include "tb_receiver_window.h"
#include "tb_status_menu.h"
#include "tb_i18n.h"

#ifndef TB_RECEIVER_VERSION
#define TB_RECEIVER_VERSION "dev"
#endif

static const CGFloat sidebarWidth = 240;

typedef NS_ENUM(NSInteger, TBReceiverPage) {
    TBReceiverPageHome, TBReceiverPageConnection, TBReceiverPageInput, TBReceiverPageDiagnostics
};

static NSColor *color(unsigned int hex) {
    return [NSColor colorWithSRGBRed:((hex >> 16) & 255) / 255.0
                              green:((hex >> 8) & 255) / 255.0
                               blue:(hex & 255) / 255.0 alpha:1];
}

static NSString *localized(const char *key) {
    return [NSString stringWithUTF8String:tb_i18n_get(key)] ?: @"";
}

static NSString *string(const char *value) {
    return value && *value ? [NSString stringWithUTF8String:value] ?: @"—" : @"—";
}

/* One tb_receiver_status, copied so the window can keep it between calls. */
@interface TBReceiverStatusText : NSObject
@property(nonatomic, readonly) NSString *address, *status, *sender, *panel, *mode, *language, *permissions;
@property(nonatomic, readonly) BOOL connecting;
- (instancetype)initWithStatus:(const struct tb_receiver_status *)status;
/* YES when drawing `other` would put the same window on screen. */
- (BOOL)shows:(TBReceiverStatusText *)other;
@end

@implementation TBReceiverStatusText

- (instancetype)initWithStatus:(const struct tb_receiver_status *)status {
    if ((self = [super init])) {
        _address = string(status->address);
        _status = string(status->status);
        _sender = string(status->sender);
        _panel = string(status->panel);
        _mode = string(status->mode);
        _language = string(status->language);
        _permissions = string(status->permissions);
        _connecting = status->connecting != 0;
    }
    return self;
}

- (BOOL)shows:(TBReceiverStatusText *)other {
    return self.connecting == other.connecting
        && [self.address isEqualToString:other.address]
        && [self.status isEqualToString:other.status]
        && [self.sender isEqualToString:other.sender]
        && [self.panel isEqualToString:other.panel]
        && [self.mode isEqualToString:other.mode]
        && [self.language isEqualToString:other.language]
        && [self.permissions isEqualToString:other.permissions];
}

@end

static NSTextField *label(NSString *text, CGFloat size, NSFontWeight weight, CGFloat opacity) {
    NSTextField *field = [NSTextField labelWithString:text];
    field.font = [NSFont systemFontOfSize:size weight:weight];
    field.textColor = [NSColor.whiteColor colorWithAlphaComponent:opacity];
    field.lineBreakMode = NSLineBreakByTruncatingTail;
    return field;
}

static void fillGradient(NSBezierPath *path, unsigned int top, unsigned int bottom) {
    NSGradient *gradient = [[NSGradient alloc] initWithStartingColor:color(bottom) endingColor:color(top)];
    [gradient drawInBezierPath:path angle:90];
}

@interface TBReceiverMonitor : NSView
@end

@implementation TBReceiverMonitor

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect screen = NSMakeRect(0, 68, 330, 222);
    NSBezierPath *stand = [NSBezierPath bezierPath];
    [stand moveToPoint:NSMakePoint(137, 77)];
    [stand lineToPoint:NSMakePoint(193, 77)];
    [stand lineToPoint:NSMakePoint(207, 13)];
    [stand lineToPoint:NSMakePoint(123, 13)];
    [stand closePath];
    fillGradient(stand, 0xD6B0D6, 0xF5E9F5);
    fillGradient([NSBezierPath bezierPathWithRoundedRect:NSMakeRect(81, 8, 168, 11)
                                                xRadius:5 yRadius:5], 0xFFFFFF, 0xB99DB9);

    [NSGraphicsContext saveGraphicsState];
    NSShadow *shadow = [NSShadow new];
    shadow.shadowColor = [color(0xE42CA9) colorWithAlphaComponent:0.65];
    shadow.shadowBlurRadius = 28;
    shadow.shadowOffset = NSMakeSize(0, -4);
    [shadow set];
    NSBezierPath *casePath = [NSBezierPath bezierPathWithRoundedRect:screen xRadius:29 yRadius:29];
    fillGradient(casePath, 0xF7A8E4, 0xBB168F);
    [NSGraphicsContext restoreGraphicsState];
    [[NSColor.whiteColor colorWithAlphaComponent:0.40] setStroke];
    casePath.lineWidth = 1.5;
    [casePath stroke];
    fillGradient([NSBezierPath bezierPathWithRoundedRect:NSMakeRect(13, 108, 304, 169)
                                                xRadius:15 yRadius:15], 0x8A697F, 0x492340);
    [[NSColor.whiteColor colorWithAlphaComponent:0.6] setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(161, 84, 8, 8)] fill];
}

@end

@interface TBReceiverSidebarButton : NSButton
@end

@implementation TBReceiverSidebarButton

- (NSView *)hitTest:(NSPoint)point {
    return [super hitTest:point] ? self : nil;
}

@end

@interface TBReceiverDashboardWindow : NSWindow
@end

@implementation TBReceiverDashboardWindow

- (BOOL)performKeyEquivalent:(NSEvent *)event {
    NSEventModifierFlags modifiers = event.modifierFlags &
        (NSEventModifierFlagCommand | NSEventModifierFlagOption | NSEventModifierFlagControl);
    if (!modifiers && [event.charactersIgnoringModifiers.lowercaseString isEqualToString:@"l"]) {
        tb_status_menu_set_action(TB_STATUS_CYCLE_LANGUAGE);
        return YES;
    }
    return [super performKeyEquivalent:event];
}

@end

@interface TBReceiverWindow : NSWindowController <NSWindowDelegate>
@property(nonatomic) TBReceiverPage page;
@property(nonatomic, strong) TBReceiverStatusText *text;
@end

@implementation TBReceiverWindow

- (instancetype)init {
    NSRect frame = NSMakeRect(0, 0, 970, 660);
    NSWindow *window = [[TBReceiverDashboardWindow alloc] initWithContentRect:frame
                                                  styleMask:NSWindowStyleMaskTitled |
                                                            NSWindowStyleMaskClosable |
                                                            NSWindowStyleMaskMiniaturizable |
                                                            NSWindowStyleMaskResizable |
                                                            NSWindowStyleMaskFullSizeContentView
                                                    backing:NSBackingStoreBuffered defer:NO];
    self = [super initWithWindow:window];
    if (self) {
        window.title = @"iDisplay Receiver";
        window.titleVisibility = NSWindowTitleHidden;
        window.titlebarAppearsTransparent = YES;
        window.movableByWindowBackground = YES;
        window.releasedWhenClosed = NO;
        window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        window.contentMinSize = NSMakeSize(820, 600);
        window.delegate = self;
        window.backgroundColor = color(0x120848);
        [window center];
        self.text = [[TBReceiverStatusText alloc] initWithStatus:&(struct tb_receiver_status){0}];
        [self redraw];
    }
    return self;
}

- (BOOL)windowShouldClose:(NSWindow *)sender {
    [sender orderOut:nil];
    tb_status_menu_set_action(TB_STATUS_HIDE);
    return NO;
}

- (void)windowDidResize:(NSNotification *)notification {
    (void)notification;
    [self redraw];
}

- (void)selectPage:(NSButton *)sender {
    self.page = (TBReceiverPage)sender.tag;
    [self redraw];
}

- (void)shareKeyboard:(NSButton *)sender {
    tb_status_menu_set_shares_keyboard(sender.state == NSControlStateValueOn);
}

- (void)cycleLanguage:(id)sender {
    (void)sender;
    tb_status_menu_set_action(TB_STATUS_CYCLE_LANGUAGE);
}

- (IBAction)cancelOperation:(id)sender {
    (void)sender;
    tb_status_menu_set_action(TB_STATUS_QUIT);
}

- (void)centeredLabel:(NSString *)title size:(CGFloat)size weight:(NSFontWeight)weight
               opacity:(CGFloat)opacity y:(CGFloat)y inView:(NSView *)view {
    NSTextField *field = label(title, size, weight, opacity);
    field.alignment = NSTextAlignmentCenter;
    field.frame = NSMakeRect(sidebarWidth + 26, y, NSWidth(view.bounds) - sidebarWidth - 52, size * 1.3);
    if (NSWidth(field.frame) < field.intrinsicContentSize.width) {
        CGFloat fitted = size * NSWidth(field.frame) / field.intrinsicContentSize.width;
        field.font = [NSFont systemFontOfSize:MAX(size * 0.73, fitted) weight:weight];
    }
    field.cell.truncatesLastVisibleLine = YES;
    [view addSubview:field];
}

- (void)addRows:(NSArray<NSString *> *)titles values:(NSArray<NSString *> *)values
         height:(CGFloat)height inView:(NSView *)view {
    CGFloat width = MIN(530, NSWidth(view.bounds) - sidebarWidth - 64);
    CGFloat x = sidebarWidth + (NSWidth(view.bounds) - sidebarWidth - width) / 2;
    CGFloat rowHeight = 49;
    NSView *card = [[NSView alloc] initWithFrame:
        NSMakeRect(x, height / 2 - 112, width, rowHeight * titles.count)];
    card.wantsLayer = YES;
    card.layer.cornerRadius = 18;
    card.layer.backgroundColor = [NSColor.whiteColor colorWithAlphaComponent:0.08].CGColor;
    card.layer.borderColor = [NSColor.whiteColor colorWithAlphaComponent:0.14].CGColor;
    card.layer.borderWidth = 1;
    [view addSubview:card];
    for (NSUInteger index = 0; index < titles.count; ++index) {
        CGFloat y = NSHeight(card.bounds) - rowHeight * (index + 1);
        NSTextField *title = label(titles[index], 13, NSFontWeightMedium, 0.72);
        title.frame = NSMakeRect(18, y + 15, width * 0.38, 19);
        [card addSubview:title];
        NSTextField *value = label(values[index], 14, NSFontWeightSemibold, 1);
        value.alignment = NSTextAlignmentRight;
        value.frame = NSMakeRect(width * 0.42, y + 15, width * 0.58 - 18, 19);
        [card addSubview:value];
        if (index != 0) {
            NSView *divider = [[NSView alloc] initWithFrame:NSMakeRect(18, y + rowHeight, width - 36, 1)];
            divider.wantsLayer = YES;
            divider.layer.backgroundColor = [NSColor.whiteColor colorWithAlphaComponent:0.12].CGColor;
            [card addSubview:divider];
        }
    }
}

- (void)redraw {
    NSRect frame = self.window.contentView.bounds;
    if (NSIsEmptyRect(frame)) frame = NSMakeRect(0, 0, 970, 660);
    CGFloat width = NSWidth(frame);
    CGFloat height = NSHeight(frame);
    CGFloat cx = sidebarWidth + (width - sidebarWidth) / 2;
    const unsigned int top[] = {0x120848, 0x06203F, 0x0E0A3E, 0x2A0723};
    const unsigned int bottom[] = {0x7A1DB4, 0x0E7C7A, 0x4B2FD1, 0xB21F52};
    const unsigned int glow[] = {0xD9179E, 0x1FD6A8, 0x8A6BFF, 0xFF4F86};
    NSArray<NSString *> *titles = @[@"iDisplay", localized("receiver.dashboard.connection"),
                                     localized("receiver.dashboard.input"), localized("receiver.dashboard.diagnostics")];
    NSArray<NSString *> *symbols = @[@"display", @"cable.connector", @"keyboard", @"stethoscope"];
    NSView *view = [[NSView alloc] initWithFrame:frame];
    view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    view.wantsLayer = YES;

    CAGradientLayer *background = [CAGradientLayer layer];
    background.frame = view.bounds;
    background.colors = @[(id)color(bottom[self.page]).CGColor, (id)color(top[self.page]).CGColor];
    background.startPoint = CGPointMake(0, 0);
    background.endPoint = CGPointMake(1, 1);
    [view.layer addSublayer:background];
    CAGradientLayer *highlight = [CAGradientLayer layer];
    highlight.type = kCAGradientLayerRadial;
    highlight.frame = CGRectMake(cx - 320, height * 0.20, 640, 460);
    highlight.startPoint = CGPointMake(0.5, 0.5);
    highlight.endPoint = CGPointMake(1, 1);
    highlight.colors = @[(id)[color(glow[self.page]) colorWithAlphaComponent:0.5].CGColor,
                          (id)[color(glow[self.page]) colorWithAlphaComponent:0].CGColor];
    [view.layer addSublayer:highlight];

    NSView *divider = [[NSView alloc] initWithFrame:NSMakeRect(sidebarWidth, 60, 1, height - 120)];
    divider.wantsLayer = YES;
    divider.layer.backgroundColor = [NSColor.whiteColor colorWithAlphaComponent:0.13].CGColor;
    [view addSubview:divider];

    for (NSInteger index = 0; index < (NSInteger)titles.count; ++index) {
        NSButton *button = [[TBReceiverSidebarButton alloc]
            initWithFrame:NSMakeRect(18, height - 126 - 50 * index, sidebarWidth - 36, 42)];
        button.title = @"";
        button.target = self;
        button.action = @selector(selectPage:);
        button.tag = index;
        button.bordered = NO;
        NSString *title = titles[index];
        NSImage *icon = nil;
        if (@available(macOS 11.0, *)) {
            icon = [[NSImage imageWithSystemSymbolName:symbols[index] accessibilityDescription:nil]
                imageWithSymbolConfiguration:
                    [NSImageSymbolConfiguration configurationWithPointSize:17 weight:NSFontWeightSemibold]];
        }
        if (!icon) {
            NSArray<NSString *> *fallbacks = @[NSImageNameComputer, NSImageNameNetwork,
                                                NSImageNamePreferencesGeneral, NSImageNameInfo];
            icon = [NSImage imageNamed:fallbacks[index]];
        }
        NSImageView *image = [[NSImageView alloc] initWithFrame:NSMakeRect(14, 7, 28, 28)];
        image.image = icon;
        image.imageScaling = NSImageScaleProportionallyDown;
        image.contentTintColor = [NSColor.whiteColor colorWithAlphaComponent:0.92];
        image.accessibilityElement = NO;
        [button addSubview:image];
        NSTextField *name = label(title, 15, NSFontWeightMedium, self.page == index ? 1 : 0.88);
        name.frame = NSMakeRect(56, (42 - name.intrinsicContentSize.height) / 2,
                                NSWidth(button.bounds) - 70, name.intrinsicContentSize.height);
        name.accessibilityElement = NO;
        [button addSubview:name];
        button.wantsLayer = YES;
        button.layer.cornerRadius = 14;
        if (self.page == index) {
            button.layer.backgroundColor = [NSColor.whiteColor colorWithAlphaComponent:0.12].CGColor;
            button.layer.borderColor = [NSColor.whiteColor colorWithAlphaComponent:0.14].CGColor;
            button.layer.borderWidth = 1;
        }
        button.accessibilityLabel = title;
        [view addSubview:button];
    }

    BOOL connecting = self.text.connecting;
    NSString *status = connecting ? localized("receiver.splash.connecting") : self.text.status;
    NSTextField *statusLabel = label(status, 12.5, NSFontWeightMedium, 0.78);
    CGFloat statusWidth = MIN(sidebarWidth - 80, statusLabel.intrinsicContentSize.width + 12);
    statusLabel.toolTip = status;
    NSView *pill = [[NSView alloc] initWithFrame:NSMakeRect(18, 24, statusWidth + 44, 34)];
    pill.wantsLayer = YES;
    pill.layer.cornerRadius = 17;
    pill.layer.backgroundColor = [NSColor.whiteColor colorWithAlphaComponent:0.07].CGColor;
    pill.layer.borderColor = [NSColor.whiteColor colorWithAlphaComponent:0.08].CGColor;
    pill.layer.borderWidth = 1;
    NSView *dot = [[NSView alloc] initWithFrame:NSMakeRect(14, 13, 8, 8)];
    dot.wantsLayer = YES;
    dot.layer.cornerRadius = 4;
    dot.layer.backgroundColor = connecting ? color(0xFFC24A).CGColor :
        [NSColor.whiteColor colorWithAlphaComponent:0.45].CGColor;
    [pill addSubview:dot];
    statusLabel.frame = NSMakeRect(30, (34 - statusLabel.intrinsicContentSize.height) / 2,
                                   statusWidth, statusLabel.intrinsicContentSize.height);
    [pill addSubview:statusLabel];
    [view addSubview:pill];

    if (self.page == TBReceiverPageHome) {
        CGFloat monitorBase = height - MAX(82, height * 0.13) - 290;
        TBReceiverMonitor *monitor = [[TBReceiverMonitor alloc]
            initWithFrame:NSMakeRect(cx - 165, monitorBase, 330, 290)];
        [view addSubview:monitor];
        [self centeredLabel:connecting ? localized("receiver.splash.connecting") :
                                              localized("receiver.dashboard.waiting")
                       size:43 weight:NSFontWeightMedium opacity:1 y:monitorBase - 75 inView:view];
        [self centeredLabel:localized(connecting ? "receiver.splash.waiting_first_frame"
                                                      : "receiver.dashboard.start_on_sender")
                       size:16 weight:NSFontWeightMedium opacity:0.74 y:monitorBase - 100 inView:view];
    } else {
        [self centeredLabel:titles[self.page] size:42 weight:NSFontWeightMedium
                    opacity:1 y:height / 2 + 134 inView:view];
        if (self.page == TBReceiverPageConnection) {
            [self addRows:@[localized("receiver.ui.status"), localized("receiver.ui.sender"),
                            localized("receiver.dashboard.address"), localized("receiver.ui.display")]
                   values:@[status, self.text.sender, self.text.address, self.text.panel]
                   height:height inView:view];
        } else if (self.page == TBReceiverPageInput) {
            NSButton *keyboard = [NSButton checkboxWithTitle:localized("receiver.dashboard.keyboard")
                                                       target:self action:@selector(shareKeyboard:)];
            keyboard.state = tb_status_menu_shares_keyboard() ? NSControlStateValueOn : NSControlStateValueOff;
            keyboard.frame = NSMakeRect(cx - 174, height / 2, 348, 28);
            [view addSubview:keyboard];
            [self centeredLabel:localized("receiver.dashboard.keyboard_help")
                           size:14 weight:NSFontWeightMedium opacity:0.74 y:height / 2 - 37 inView:view];
        } else {
            [self addRows:@[localized("receiver.ui.stream_profile"), localized("receiver.ui.permissions"),
                            localized("receiver.ui.language"), localized("receiver.dashboard.version")]
                   values:@[self.text.mode, self.text.permissions, self.text.language, @TB_RECEIVER_VERSION]
                   height:height inView:view];
            NSButton *language = [NSButton buttonWithTitle:localized("receiver.dashboard.change_language")
                                                     target:self action:@selector(cycleLanguage:)];
            language.keyEquivalent = @"l";
            language.keyEquivalentModifierMask = 0;
            language.frame = NSMakeRect(cx - 120, height / 2 - 162, 240, 32);
            [view addSubview:language];
        }
    }
    self.window.contentView = view;
}

@end

static TBReceiverWindow *receiver;

void tb_receiver_window_show(void) {
    @autoreleasepool {
        if (!receiver) receiver = [TBReceiverWindow new];
        [receiver showWindow:nil];
    }
}

void tb_receiver_window_hide(void) {
    [receiver.window orderOut:nil];
}

void tb_receiver_window_stop(void) {
    [receiver close];
    receiver = nil;
}

void tb_receiver_window_update(const struct tb_receiver_status *status) {
    @autoreleasepool {
        if (!receiver) receiver = [TBReceiverWindow new];
        TBReceiverStatusText *text = [[TBReceiverStatusText alloc] initWithStatus:status];
        if ([receiver.text shows:text]) return;
        receiver.text = text;
        [receiver redraw];
    }
}
