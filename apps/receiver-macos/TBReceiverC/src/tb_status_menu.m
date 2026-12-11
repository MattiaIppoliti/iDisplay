#import <AppKit/AppKit.h>

#include "tb_status_menu.h"

static NSString *const ShareCameraPreference = @"ShareCamera";
/* The controller (ReceiverRole.swift) uses the same names. */
static NSString *const ReceiverStateNotification = @"com.mattiaippoliti.idisplay.receiverState";
static NSString *const ReceiverStateRequestNotification = @"com.mattiaippoliti.idisplay.receiverStateRequest";
static NSString *const ShowReceiverNotification = @"com.mattiaippoliti.idisplay.showReceiver";
static int reportedConnected;

@interface TBStatusMenu : NSObject
@property(nonatomic, strong) NSStatusItem *item;
@property(nonatomic) enum tb_status_action pendingAction;
@property(nonatomic) BOOL sharesKeyboard;
@property(nonatomic, strong) NSMenuItem *keyboardItem;
@property(nonatomic, strong) NSMenuItem *cameraItem;
@property(nonatomic) BOOL cameraAvailable;
@end

@implementation TBStatusMenu

- (void)toggleCameraSharing:(NSMenuItem *)sender {
    BOOL enabled = sender.state != NSControlStateValueOn;
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:ShareCameraPreference];
    sender.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)toggleKeyboardSharing:(NSMenuItem *)sender {
    self.sharesKeyboard = !self.sharesKeyboard;
    sender.state = self.sharesKeyboard ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)selectAction:(NSMenuItem *)sender {
    self.pendingAction = (enum tb_status_action)sender.tag;
}

- (void)openIDisplay:(id)sender {
    (void)sender;
    /* The controller owns the main window; it listens for this name. */
    [[NSDistributedNotificationCenter defaultCenter]
        postNotificationName:@"com.mattiaippoliti.idisplay.showMainWindow"
                      object:nil
                    userInfo:nil
          deliverImmediately:YES];
}

- (void)showAbout:(id)sender {
    (void)sender;
    if (@available(macOS 14.0, *)) [NSApp activate];
    else [NSApp activateIgnoringOtherApps:YES];
    NSAttributedString *credits = [[NSAttributedString alloc] initWithString:
        @"Uses FFmpeg and SDL2. See the iDisplay release for the corresponding sources and licenses."];
    [NSApp orderFrontStandardAboutPanelWithOptions:@{NSAboutPanelOptionCredits: credits}];
}

- (void)addItemWithTitle:(NSString *)title action:(enum tb_status_action)action {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title
                                                 action:@selector(selectAction:)
                                          keyEquivalent:@""];
    item.target = self;
    item.tag = action;
    [self.item.menu addItem:item];
}

@end

static TBStatusMenu *statusMenu;

int tb_status_menu_is_embedded(void) {
    const char *embedded = getenv("IDISPLAY_EMBEDDED");
    return embedded && strcmp(embedded, "1") == 0;
}

void tb_status_menu_start(void) {
    /* SDL's Cocoa driver creates NSApp. Under any other video driver (the
     * session test runs "dummy") nobody has, and on macOS 15 a status item
     * made without one dies in CGSConnectionByID. */
    [NSApplication sharedApplication];
    NSString *iconFile = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleIconFile"];
    NSURL *appIconURL = iconFile ? [[NSBundle mainBundle] URLForResource:iconFile withExtension:nil] : nil;
    NSImage *appIcon = appIconURL ? [[NSImage alloc] initWithContentsOfURL:appIconURL] : nil;
    if (appIcon) NSApp.applicationIconImage = appIcon;
    statusMenu = [TBStatusMenu new];
    statusMenu.item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSURL *url = [[NSBundle mainBundle] URLForResource:@"iDisplay-menu" withExtension:@"png"];
    NSImage *icon = url ? [[NSImage alloc] initWithContentsOfURL:url] : nil;
    if (!icon) icon = [[NSImage imageNamed:NSImageNameComputer] copy];
    icon.size = NSMakeSize(18, 18);
    icon.accessibilityDescription = @"iDisplay Receiver";
    icon.template = YES;
    statusMenu.item.button.image = icon;
    statusMenu.item.button.toolTip = @"iDisplay Receiver";
    statusMenu.item.menu = [NSMenu new];
    const BOOL embedded = tb_status_menu_is_embedded();
    if (embedded) {
        NSDistributedNotificationCenter *center = [NSDistributedNotificationCenter defaultCenter];
        [center addObserverForName:ShowReceiverNotification object:nil queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *note) {
            (void)note;
            statusMenu.pendingAction = TB_STATUS_SHOW;
        }];
        [center addObserverForName:ReceiverStateRequestNotification object:nil queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *note) {
            (void)note;
            tb_status_menu_report_connected(reportedConnected);
        }];
        tb_status_menu_report_connected(0);
        NSMenuItem *open = [[NSMenuItem alloc] initWithTitle:@"Open iDisplay…"
                                                     action:@selector(openIDisplay:)
                                              keyEquivalent:@""];
        open.target = statusMenu;
        [statusMenu.item.menu addItem:open];
        [statusMenu.item.menu addItem:[NSMenuItem separatorItem]];
    }
    [statusMenu addItemWithTitle:@"Show Receiver" action:TB_STATUS_SHOW];
    [statusMenu addItemWithTitle:@"Hide Receiver" action:TB_STATUS_HIDE];
    NSMenuItem *keyboard = [[NSMenuItem alloc] initWithTitle:@"Share External Keyboard"
                                                     action:@selector(toggleKeyboardSharing:)
                                              keyEquivalent:@""];
    keyboard.target = statusMenu;
    statusMenu.keyboardItem = keyboard;
    [statusMenu.item.menu addItem:keyboard];
    NSMenuItem *camera = [[NSMenuItem alloc] initWithTitle:@"Share Camera"
                                                  action:@selector(toggleCameraSharing:)
                                           keyEquivalent:@""];
    camera.target = statusMenu;
    [NSUserDefaults.standardUserDefaults registerDefaults:@{ShareCameraPreference: @YES}];
    camera.state = [NSUserDefaults.standardUserDefaults boolForKey:ShareCameraPreference]
        ? NSControlStateValueOn : NSControlStateValueOff;
    statusMenu.cameraItem = camera;
    statusMenu.item.menu.autoenablesItems = NO;
    [statusMenu.item.menu addItem:camera];
    tb_status_menu_set_camera_available(0);
    [statusMenu.item.menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *about = [[NSMenuItem alloc] initWithTitle:@"About iDisplay Receiver"
                                                  action:@selector(showAbout:)
                                           keyEquivalent:@""];
    about.target = statusMenu;
    [statusMenu.item.menu addItem:about];
    /* Inside iDisplay.app a clean exit tells the controller that the user
     * turned the display role off. */
    [statusMenu addItemWithTitle:embedded ? @"Stop Using This Mac as a Display" : @"Quit iDisplay Receiver"
                          action:TB_STATUS_QUIT];
}

void tb_status_menu_stop(void) {
    if (statusMenu.item) [[NSStatusBar systemStatusBar] removeStatusItem:statusMenu.item];
    statusMenu = nil;
}

enum tb_status_action tb_status_menu_action(void) {
    enum tb_status_action action = statusMenu.pendingAction;
    statusMenu.pendingAction = TB_STATUS_NONE;
    return action;
}

int tb_status_menu_shares_keyboard(void) {
    return statusMenu.sharesKeyboard;
}

int tb_status_menu_shares_camera(void) {
    return statusMenu.cameraAvailable && statusMenu.cameraItem.state == NSControlStateValueOn;
}

void tb_status_menu_set_camera_available(int available) {
    statusMenu.cameraAvailable = available != 0;
    statusMenu.cameraItem.toolTip = available
        ? @"Allow the connected Mac to use this camera when a video app requests it."
        : @"Camera sharing requires a direct Thunderbolt connection.";
}

void tb_status_menu_report_connected(int connected) {
    reportedConnected = connected != 0;
    if (!tb_status_menu_is_embedded()) return;
    [[NSDistributedNotificationCenter defaultCenter]
        postNotificationName:ReceiverStateNotification
                      object:nil
                    userInfo:@{@"connected": @(reportedConnected)}
          deliverImmediately:YES];
}

void tb_status_menu_set_shares_keyboard(int enabled) {
    statusMenu.sharesKeyboard = enabled != 0;
    statusMenu.keyboardItem.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
}

void tb_status_menu_set_action(enum tb_status_action action) {
    statusMenu.pendingAction = action;
}

void tb_status_menu_set_visible(int visible) {
    [NSApp setActivationPolicy:visible ? NSApplicationActivationPolicyRegular : NSApplicationActivationPolicyAccessory];
}

void tb_status_menu_activate(void) {
    tb_status_menu_set_visible(1);
    if (@available(macOS 14.0, *)) [NSApp activate];
    else [NSApp activateIgnoringOtherApps:YES];
}
