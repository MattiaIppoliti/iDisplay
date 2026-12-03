#import <AppKit/AppKit.h>

#include "tb_status_menu.h"

@interface TBStatusMenu : NSObject
@property(nonatomic, strong) NSStatusItem *item;
@property(nonatomic) enum tb_status_action pendingAction;
@property(nonatomic) BOOL sharesKeyboard;
@end

@implementation TBStatusMenu

- (void)toggleKeyboardSharing:(NSMenuItem *)sender {
    self.sharesKeyboard = !self.sharesKeyboard;
    sender.state = self.sharesKeyboard ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)selectAction:(NSMenuItem *)sender {
    self.pendingAction = (enum tb_status_action)sender.tag;
    if (self.pendingAction == TB_STATUS_SHOW) {
        if (@available(macOS 14.0, *)) [NSApp activate];
        else [NSApp activateIgnoringOtherApps:YES];
    }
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

void tb_status_menu_start(void) {
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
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
    [statusMenu addItemWithTitle:@"Show Receiver" action:TB_STATUS_SHOW];
    [statusMenu addItemWithTitle:@"Hide Receiver" action:TB_STATUS_HIDE];
    NSMenuItem *keyboard = [[NSMenuItem alloc] initWithTitle:@"Share External Keyboard"
                                                     action:@selector(toggleKeyboardSharing:)
                                              keyEquivalent:@""];
    keyboard.target = statusMenu;
    [statusMenu.item.menu addItem:keyboard];
    [statusMenu.item.menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *about = [[NSMenuItem alloc] initWithTitle:@"About iDisplay Receiver"
                                                  action:@selector(showAbout:)
                                           keyEquivalent:@""];
    about.target = statusMenu;
    [statusMenu.item.menu addItem:about];
    [statusMenu addItemWithTitle:@"Quit iDisplay Receiver" action:TB_STATUS_QUIT];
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
