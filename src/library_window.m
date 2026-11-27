#import "library_window.h"
#import "library_favorites.h"
#import "library_notes.h"
#import "library_planner.h"
#import "library_sidebar.h"
#import "apple_notes.h"
#import "search_window.h"
#import "ui_util.h"

#include "identity.h"
#include "look.h"

#import <QuartzCore/QuartzCore.h>

/* The toolbar's own items, beside the commands'. */
static NSToolbarItemIdentifier const search_item_ident = @"notes.search-field";

/* The day planner's button: in the toolbar only while the calendar's
 * switch is on (follow_calendar_switch), as is the planner itself. */
static NSToolbarItemIdentifier const planner_item_ident = @"toggle-day-planner";

/*
 * toolbar_idents — the toolbar, left to right: command identifiers
 * (commands.h), spaces and the search field.
 *
 * Output: the item identifiers.
 */
static NSArray<NSToolbarItemIdentifier> *
toolbar_idents(void)
{
    return @[
        @"toggle-sidebar", NSToolbarSpaceItemIdentifier,
        @"new-note", @"delete-note", NSToolbarSpaceItemIdentifier,
        @"toggle-view", @"toggle-done", @"search", @"media", planner_item_ident,
        NSToolbarFlexibleSpaceItemIdentifier, search_item_ident,
    ];
}

/* The settings the sidebar's width and visibility are kept in, as Tasks
 * keeps them (sidebar_width, sidebar_visible). */
static const char *const sidebar_width_key   = "sidebar_width";
static const char *const sidebar_visible_key = "sidebar_visible";

/* The day planner's width and visibility, as Tasks keeps its own; hidden
 * until first shown. */
static const char *const planner_width_key   = "day_planner_width";
static const char *const planner_visible_key = "day_planner_visible";

/* The window's place and size, saved when it closes (as Tasks' win_x/y/w/h). */
static const char *const win_x_key = "win_x";
static const char *const win_y_key = "win_y";
static const char *const win_w_key = "win_w";
static const char *const win_h_key = "win_h";

@interface NotesLibraryWindow : NSWindowController <NSWindowDelegate, NSToolbarDelegate,
                                                    NSUserInterfaceValidations>
@property (nonatomic, strong) NotesLibrary *lib;
@property (nonatomic, strong) NSSplitViewController *split;   /* sidebar | notes | planner */
@property (nonatomic, strong) NSSplitViewItem *sidebar_item;
@property (nonatomic, strong) NSSplitViewItem *planner_item;
@property (nonatomic, strong) NotesPlannerHost *planner_host; /* the planner and its delegate */
@property (nonatomic, strong) NSView *favorites_bar;
@property (nonatomic, strong) NSLayoutConstraint *favorites_height;   /* 0 while hidden */
@property (nonatomic, strong) NSProgressIndicator *sync_spinner;  /* left, while the library refreshes
                                                                   or notes go to Apple Notes */
@property (nonatomic, strong) NSTextField *sync_label;        /* "Refreshing Library…", or "Syncing 3
                                                                 of 12 notes to Apple Notes" */
@property (nonatomic, assign) on_timer_id_t refresh_timer;    /* ends "Refreshing Library…"; 0 = not shown */
@property (nonatomic, strong) NSTextField *status_path;       /* centre: the selection */
@property (nonatomic, strong) NSTextField *status_event;      /* right: the last event */
@property (nonatomic, assign) on_timer_id_t status_timer;     /* clears status_event; 0 = none */
@end

/* The open library window's controller, or nil.  THE owner (see OWNERSHIP
 * in library_window.h). */
static NotesLibraryWindow *library_window;

/*
 * status_clear — the status timer's callback: the event message has been up
 * for shared_look_status_hold: fade it out over shared_look_status_fade, then clear
 * it (as Tasks' status bar does).  A newer message meanwhile is shown at
 * full strength by show_status:, which this must not then clear.
 *
 * Inputs:
 *   data — the NotesLibraryWindow, unretained: the controller removes the
 *          timer when its window closes
 */
static void
status_clear(void *data)
{
    NotesLibraryWindow *controller = (__bridge NotesLibraryWindow *)data;
    NSTextField        *label      = controller.status_event;
    NSString           *shown      = label.stringValue;
    controller.status_timer = 0;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = shared_look_status_fade;
        label.animator.alphaValue = 0.0;
    } completionHandler:^{
        if (![label.stringValue isEqualToString:shown]) return;   /* replaced meanwhile */
        label.stringValue = @"";
        label.alphaValue  = 1.0;
    }];
}

@implementation NotesLibraryWindow

/*
 * init_with_library: — build the window: toolbar, panes, status bar.
 *
 * Inputs:
 *   lib — the library
 *
 * Output: the controller.
 */
- (instancetype)
init_with_library:(NotesLibrary *)lib
{
    NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                              NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
    NSWindow *win = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, on_look_library_w, on_look_library_h)
                  styleMask:style
                    backing:NSBackingStoreBuffered
                      defer:NO];
    win.title              = @ON_APP_NAME;
    win.toolbarStyle       = NSWindowToolbarStyleExpanded;
    win.releasedWhenClosed = NO;
    /* Where it was last time (win_x/y/w/h in the config, as Tasks keeps
     * them), kept on a screen; centred on first run. */
    gint w = (gint)on_look_library_w, h = (gint)on_look_library_h;
    on_app_config_get_size(win_w_key, win_h_key, &w, &h);
    [win setContentSize:NSMakeSize(w, h)];
    if (on_app_config_get(win_x_key) != NULL) {
        NSRect frame = win.frame;
        frame.origin = NSMakePoint(on_app_config_get_int(win_x_key, 0), on_app_config_get_int(win_y_key, 0));
        [win setFrame:[win constrainFrameRect:frame toScreen:win.screen] display:NO];
    } else {
        [win center];
    }

    self = [super initWithWindow:win];
    if (!self) return nil;
    _lib         = lib;
    win.delegate = self;
    lib.window   = win;

    NSToolbar *toolbar = [[NSToolbar alloc] initWithIdentifier:@"notes.library"];
    toolbar.delegate    = self;
    toolbar.displayMode = NSToolbarDisplayModeIconOnly;
    toolbar.allowsUserCustomization = NO;    /* as Tasks': the items are the commands' */
    win.toolbar         = toolbar;

    [self build_content];
    [self follow_calendar_switch];
    win.contentMinSize = [self content_min_size];
    shared_ui_use_ui_font(win.contentView);      /* the tables' cells set their own fonts */
    [self update_location];
    __weak NotesLibraryWindow *ws = self;
    on_apple_notes_observe_progress(^{ [ws update_busy]; });
    [self update_busy];                          /* a run may be under way already */
    return self;
}

/*
 * build_content — the Favorites bar across the window, the split view
 * (sidebar | notes | day planner) under it, above the status bar.
 */
- (void)
build_content
{
    SharedSplitController *split = [[SharedSplitController alloc] init];
    split.width_changed = ^(NSInteger index, NSInteger width) {
        on_app_config_set_int(index == 0 ? sidebar_width_key : planner_width_key, (gint)width);
    };
    self.split        = split;
    self.sidebar_item = shared_ui_pane_item(on_library_sidebar_new(self.lib), shared_look_sidebar_min_w);
    self.sidebar_item.canCollapse     = YES;
    self.sidebar_item.collapsed       = !self.lib.app->sidebar_visible;  /* as it was left */
    self.sidebar_item.holdingPriority = NSLayoutPriorityDefaultLow + 1;  /* notes absorb resizes */
    [self.split addSplitViewItem:self.sidebar_item];
    [self.split addSplitViewItem:shared_ui_pane_item(on_library_notes_new(self.lib), on_look_pane_min_w)];
    self.planner_host = [[NotesPlannerHost alloc] init_with_library:self.lib];
    self.planner_item = shared_ui_pane_item(self.planner_host.view, shared_look_day_planner_min_w);
    self.planner_item.canCollapse     = YES;
    self.planner_item.holdingPriority = NSLayoutPriorityDefaultLow + 1;  /* notes absorb resizes */
    [self.split addSplitViewItem:self.planner_item];
    self.split.splitView.dividerStyle = NSSplitViewDividerStyleThin;

    NSBox *rule  = [[NSBox alloc] initWithFrame:NSZeroRect];
    rule.boxType = NSBoxSeparator;
    NSView *content   = self.window.contentView;
    NSView *panes     = self.split.view;
    NSView *favorites = on_library_favorites_new(self.lib);
    BOOL    shown     = self.lib.app->favorites_bar_visible;
    self.favorites_bar    = favorites;
    self.favorites_height = [favorites.heightAnchor
        constraintEqualToConstant:shown ? shared_look_favorites_bar_h + 1 : 0];
    favorites.hidden      = !shown;
    for (NSView *view in @[favorites, panes, rule]) {
        view.translatesAutoresizingMaskIntoConstraints = NO;
        [content addSubview:view];
    }
    /* The status band: from under the rule to the window's bottom edge. */
    NSLayoutGuide *band = [[NSLayoutGuide alloc] init];
    [content addLayoutGuide:band];
    self.sync_spinner = [[NSProgressIndicator alloc] initWithFrame:NSZeroRect];
    self.sync_spinner.style       = NSProgressIndicatorStyleSpinning;
    self.sync_spinner.controlSize = NSControlSizeMini;
    self.sync_spinner.hidden      = YES;
    self.sync_spinner.usesThreadedAnimation = YES;   /* spins while a refresh holds the main thread */
    self.sync_spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:self.sync_spinner];
    self.sync_label   = shared_ui_status_label(content, band.centerYAnchor, NSTextAlignmentLeft);
    self.sync_label.hidden = YES;
    self.status_path  = shared_ui_status_label(content, band.centerYAnchor, NSTextAlignmentCenter);
    self.status_event = shared_ui_status_label(content, band.centerYAnchor, NSTextAlignmentRight);
    CGFloat inset = shared_look_status_inset;
    [NSLayoutConstraint activateConstraints:@[
        [favorites.topAnchor constraintEqualToAnchor:content.topAnchor],
        [favorites.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [favorites.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        self.favorites_height,
        [panes.topAnchor constraintEqualToAnchor:favorites.bottomAnchor],
        [panes.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [panes.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [panes.bottomAnchor constraintEqualToAnchor:rule.topAnchor],
        [rule.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [rule.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [rule.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-shared_look_status_h],
        [band.topAnchor constraintEqualToAnchor:rule.bottomAnchor],
        [band.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
        /* The spinner and what is under way at the left, while the library
         * refreshes or notes go to Apple Notes (hidden otherwise). */
        [self.sync_spinner.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:inset],
        [self.sync_spinner.centerYAnchor constraintEqualToAnchor:band.centerYAnchor],
        [self.sync_label.leadingAnchor constraintEqualToAnchor:self.sync_spinner.trailingAnchor
                                                      constant:inset / 2],
        /* The location is centred in the bar, as in Files and Tasks; it
         * gives way (truncating) before it would run into the event, and
         * the sync's count before it would run into the location. */
        [self.status_path.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
        [self.status_path.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.sync_label.trailingAnchor
                                                                   constant:inset],
        [self.status_event.trailingAnchor constraintEqualToAnchor:content.trailingAnchor
                                                         constant:-inset],
        [self.status_event.leadingAnchor
            constraintGreaterThanOrEqualToAnchor:self.status_path.trailingAnchor constant:inset],
    ]];
    /* Each side pane at the width it was last dragged to, at least the
     * narrowest drag; the initial width until the first drag.  Set once
     * the split view has its frame (a position set before layout is
     * clamped to a zero width); then the planner is collapsed if it was
     * left hidden, so that showing it brings that width back. */
    [content layoutSubtreeIfNeeded];
    NSSplitView *split_view = self.split.splitView;
    gint saved = on_app_config_get_int(sidebar_width_key, 0);
    [split_view setPosition:saved > 0 ? MAX(saved, shared_look_sidebar_min_w) : shared_look_sidebar_w
           ofDividerAtIndex:0];
    [split_view setPosition:NSWidth(split_view.bounds) - [self planner_extent] - split_view.dividerThickness
           ofDividerAtIndex:1];
    self.planner_item.collapsed = !on_app_config_get_int(planner_visible_key, 0);
    if (!self.planner_item.collapsed) {
        [self.planner_host.view reload];
        [self.planner_host.view scroll_to_now];
    }
}

/*
 * planner_extent — the shown day planner's width: the one it was last
 * dragged to, at least shared_look_day_planner_min_w;
 * shared_look_day_planner_w until the first drag.
 *
 * Output: the width, in points.
 */
- (CGFloat)
planner_extent
{
    gint saved = on_app_config_get_int(planner_width_key, 0);
    return saved > 0 ? MAX((CGFloat)saved, shared_look_day_planner_min_w) : shared_look_day_planner_w;
}

/*
 * content_min_size — the window's least content size: the sidebar and
 * the notes pane, and the day planner's narrowest width while it is set
 * to show (the setting, not the split item, which is mid-slide while it
 * is toggled).
 *
 * Output: the size, for the window's contentMinSize.
 */
- (NSSize)
content_min_size
{
    CGFloat width = on_look_library_min_w;
    if (on_app_config_get_int(planner_visible_key, 0))
        width += self.split.splitView.dividerThickness + shared_look_day_planner_min_w;
    return NSMakeSize(width, on_look_library_min_h);
}

/*
 * reload_planner — the day planner's day may have changed (another app
 * committed, the database was switched): read it again, while it shows.
 */
- (void)
reload_planner
{
    if (!self.planner_item.collapsed) [self.planner_host.view reload];
}

/*
 * follow_calendar_switch — the day planner is there while "Show Calendar
 * events in the day planner" is on and gone while it is off (the setting
 * is shared with Tasks, so either app may have changed it): its toolbar
 * button goes back to its place in toolbar_idents or comes out, and a
 * planner still open when the switch goes off slides away (remembered
 * hidden, as a click would).  The View menu's command is disabled
 * meanwhile (validate_toggle_day_planner).
 */
- (void)
follow_calendar_switch
{
    NSToolbar *toolbar = self.window.toolbar;
    NSInteger  at      = -1;
    for (NSUInteger i = 0; i < toolbar.items.count; i++) {
        if ([toolbar.items[i].itemIdentifier isEqualToString:planner_item_ident]) at = (NSInteger)i;
    }
    BOOL wanted = shared_calendar_enabled(on_calendar_settings(self.lib));
    if (wanted && at < 0) {
        [toolbar insertItemWithItemIdentifier:planner_item_ident
                                      atIndex:(NSInteger)[toolbar_idents() indexOfObject:planner_item_ident]];
    } else if (!wanted && at >= 0) {
        [toolbar removeItemAtIndex:at];
    }
    if (!wanted && !self.planner_item.collapsed) [self toggle_day_planner];
}

/*
 * update_location — show where the selection is: in the status bar's left
 * side, and in the window title, "Notes — <tag or view>" as in Tasks (a
 * tag with its emoji, as the sidebar shows it).
 */
- (void)
update_location
{
    NotesLibrary *lib  = self.lib;
    NSString     *name = lib.sel_name;
    if (lib.sel_kind == on_sb_tag) {
        OnTag *tag = on_db_tag_get(lib.app->db, lib.sel_id);
        if (tag) {
            name = shared_ui_tag_label(@(tag->emoji), @(tag->name));
            on_db_tag_free(tag);
        }
    }
    self.window.title = name.length ? [@ON_APP_NAME stringByAppendingFormat:@" \xe2\x80\x94 %@", name]
                                    : @ON_APP_NAME;
    self.status_path.stringValue = on_library_location_text(lib);
}

/*
 * update_busy — the status bar's left side: a spinner and what is under
 * way — "Refreshing Library…" while a refresh is shown
 * (on_library_window_refreshing), else, while notes are being pushed to
 * Apple Notes (apple_notes.h on_apple_notes_progress), "Syncing 3 of 12
 * notes to Apple Notes"; nothing otherwise.
 */
- (void)
update_busy
{
    int current = 0, total = 0;
    on_apple_notes_progress(&current, &total);
    BOOL busy = self.refresh_timer != 0 || total > 0;
    if (self.refresh_timer != 0) {
        self.sync_label.stringValue = @"Refreshing Library\u2026";
    } else if (total > 0) {
        self.sync_label.stringValue = [NSString stringWithFormat:@"Syncing %d of %d note%s to Apple Notes",
                                       current, total, total == 1 ? "" : "s"];
    }
    if (busy) [self.sync_spinner startAnimation:nil];
    else      [self.sync_spinner stopAnimation:nil];
    self.sync_spinner.hidden = !busy;
    self.sync_label.hidden   = !busy;
}

/*
 * refresh_ended — the refresh timer's callback: "Refreshing Library…" has
 * been up long enough, and the refresh it announced is over (the timer
 * cannot fire while the refresh holds the main thread): the bar goes back.
 *
 * Inputs:
 *   data — the NotesLibraryWindow, unretained: the controller removes the
 *          timer when its window closes
 */
static void
refresh_ended(void *data)
{
    NotesLibraryWindow *controller = (__bridge NotesLibraryWindow *)data;
    controller.refresh_timer = 0;
    [controller update_busy];
}

/*
 * show_refreshing — put "Refreshing Library…" and the spinner up and on
 * screen now, before the refresh blocks the main thread; (re)arm the timer
 * that takes them down.
 */
- (void)
show_refreshing
{
    on_timer_remove(self.refresh_timer);
    self.refresh_timer = on_timer_add(on_look_refresh_hold, false, refresh_ended,
                                      (__bridge void *)self, NULL);
    [self update_busy];
    if (!self.window.visible) return;
    [self.window displayIfNeeded];   /* drawn now, not when the run loop next waits */
    [CATransaction flush];           /* and handed to the window server */
}

/*
 * show_status: — the status bar's right side: an event message at full
 * strength (a fade under way is cut short), held for shared_look_status_hold
 * and then faded out (status_clear).
 *
 * Inputs:
 *   message — the message
 */
- (void)
show_status:(NSString *)message
{
    self.status_event.stringValue = message;
    self.status_event.alphaValue  = 1.0;
    on_timer_remove(self.status_timer);
    self.status_timer = on_timer_add(shared_look_status_hold, false, status_clear,
                                     (__bridge void *)self, NULL);
}

/*
 * toggle_sidebar — slide the sidebar away, or back, and remember which
 * (the sidebar_visible setting).
 */
- (void)
toggle_sidebar
{
    BOOL show = self.sidebar_item.collapsed;
    on_app_config_set(sidebar_visible_key, show ? "1" : "0");
    on_app_prefs_load(self.lib.app);
    self.sidebar_item.animator.collapsed = !show;
}

/*
 * toggle_day_planner — slide the day planner in or out and remember which
 * (the day_planner_visible setting): its split item collapses, the same
 * slide as the sidebar's.  The window's least width follows, and a window
 * too narrow for the planner widens, keeping its left edge.
 */
- (void)
toggle_day_planner
{
    BOOL show = self.planner_item.collapsed;
    on_app_config_set(planner_visible_key, show ? "1" : "0");
    NSSize least = [self content_min_size];
    self.window.contentMinSize = least;
    NSRect content = [self.window contentRectForFrameRect:self.window.frame];
    if (NSWidth(content) < least.width) {
        content.size.width = least.width;
        [self.window setFrame:[self.window frameRectForContentRect:content] display:YES animate:YES];
    }
    if (show) {
        [self.planner_host.view reload];
        [self.planner_host.view scroll_to_now];
    }
    self.planner_item.animator.collapsed = !show;
}

/*
 * toggle_favorites_bar — slide the Favorites bar away, or back, and
 * remember which (the favorites_bar_visible setting).  Hidden at the end
 * of the slide, so a bar of no height takes no clicks.
 */
- (void)
toggle_favorites_bar
{
    OnApp *app  = self.lib.app;
    BOOL   show = !app->favorites_bar_visible;
    on_app_config_set("favorites_bar_visible", show ? "1" : "0");
    on_app_prefs_load(app);
    NSView *bar = self.favorites_bar;
    if (show) bar.hidden = NO;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.allowsImplicitAnimation = YES;
        self.favorites_height.animator.constant = show ? shared_look_favorites_bar_h + 1 : 0;
        [self.window.contentView layoutSubtreeIfNeeded];
    } completionHandler:^{
        bar.hidden = self.favorites_height.constant == 0;
    }];
}

/*
 * search_entered: — Return in the toolbar's search field: open the search
 * window on that query.
 *
 * Inputs:
 *   sender — the search field
 */
- (void)
search_entered:(NSSearchField *)sender
{
    if (sender.stringValue.length > 0) on_search_window_open(self.lib, NO, sender.stringValue);
}

/*
 * run_command: — a window-scope command (commands.h) reached this window
 * through the responder chain.
 *
 * Inputs:
 *   sender — the menu or toolbar item
 */
- (void)
run_command:(id)sender
{
    on_library_run_command(self.lib, sender);
}

/*
 * validateUserInterfaceItem: — enable a command's item only while the
 * library has a handler for it that says it can run.
 *
 * Inputs:
 *   item — the menu or toolbar item
 *
 * Output: YES to enable it.
 */
- (BOOL)
validateUserInterfaceItem:(id<NSValidatedUserInterfaceItem>)item
{
    if (item.action == @selector(run_command:)) return on_library_validate_command(self.lib, item);
    return YES;
}

/*
 * toolbarAllowedItemIdentifiers: — every item the toolbar may hold.  The
 * toolbar is fixed, so this is the same list as the default one.
 *
 * Inputs:
 *   toolbar — the library toolbar (unused)
 *
 * Output: the item identifiers, left to right.
 */
- (NSArray<NSToolbarItemIdentifier> *)
toolbarAllowedItemIdentifiers:(NSToolbar *)toolbar
{
    return toolbar_idents();
}

/*
 * toolbarDefaultItemIdentifiers: — the items the toolbar shows.
 *
 * Inputs:
 *   toolbar — the library toolbar (unused)
 *
 * Output: the item identifiers, left to right.
 */
- (NSArray<NSToolbarItemIdentifier> *)
toolbarDefaultItemIdentifiers:(NSToolbar *)toolbar
{
    return toolbar_idents();
}

/*
 * toolbar:itemForItemIdentifier:willBeInsertedIntoToolbar: — a command's
 * item from the command table, or the search field.
 *
 * Inputs:
 *   toolbar — the library toolbar (unused)
 *   ident   — which item
 *   flag    — whether it is being inserted now (unused)
 *
 * Output: the item.
 */
- (NSToolbarItem *)
toolbar:(NSToolbar *)toolbar
itemForItemIdentifier:(NSToolbarItemIdentifier)ident
willBeInsertedIntoToolbar:(BOOL)flag
{
    if (![ident isEqualToString:search_item_ident]) return shared_command_toolbar_item(ident);

    /* The system's search item, not a field in a plain item: a view item
     * makes the toolbar 3 pt taller than Tasks' (measured, macOS 26). */
    NSSearchToolbarItem *item = [[NSSearchToolbarItem alloc] initWithItemIdentifier:ident];
    NSSearchField       *field = item.searchField;
    field.placeholderString      = @"Search all notes";
    field.focusRingType          = NSFocusRingTypeNone;   /* INTERFACES.md: toolbar fields only */
    field.target                 = self;
    field.action                 = @selector(search_entered:);
    field.sendsWholeSearchString = YES;      /* act on Return, not per key */
    item.label                        = @"Search";
    item.preferredWidthForSearchField = shared_look_toolbar_search_w;
    [field.widthAnchor constraintLessThanOrEqualToConstant:shared_look_toolbar_search_w].active = YES;
    return item;
}

/*
 * windowWillClose: — the library window is going: stop its timer and let go
 * of the controller.  The app keeps running while editors are open.
 *
 * Inputs:
 *   note — NSWindowWillCloseNotification (unused)
 */
- (void)
windowWillClose:(NSNotification *)note
{
    /* The place and size for the next launch; a full-screen window's are
     * the screen's, not its own. */
    if (!(self.window.styleMask & NSWindowStyleMaskFullScreen)) {
        NSRect frame = self.window.frame;
        NSSize size  = self.window.contentView.frame.size;
        on_app_config_set_int(win_x_key, (gint)frame.origin.x);
        on_app_config_set_int(win_y_key, (gint)frame.origin.y);
        on_app_config_set_size(win_w_key, win_h_key, (gint)size.width, (gint)size.height);
    }
    on_timer_remove(self.status_timer);
    self.status_timer = 0;
    on_timer_remove(self.refresh_timer);
    self.refresh_timer = 0;
    on_apple_notes_observe_progress(nil);
    [self.planner_host shut_down];
    on_library_notes_closed();
    library_window    = nil;         /* may release self: last */
}

@end

/*
 * hook_notes_changed — OnApp.notify_notes_changed: something structural
 * changed (or another database was opened); rebuild both panes, and read
 * the planner's day again.
 *
 * Inputs:
 *   app — the application context (unused)
 */
static void
hook_notes_changed(OnApp *app)
{
    on_library_refresh_all(on_library());
    [library_window reload_planner];
    on_apple_notes_notes_changed();
}

/*
 * hook_outside_commit — OnApp.notify_outside_commit: another writer
 * committed; Tasks' sync may have pulled events, or Tasks moved a session.
 *
 * Inputs:
 *   app — the application context (unused)
 */
static void
hook_outside_commit(OnApp *app)
{
    [library_window follow_calendar_switch];
    [library_window reload_planner];
    on_apple_notes_notes_changed();
}

/*
 * hook_note_saved — OnApp.notify_note_saved: one note's content was saved.
 *
 * Inputs:
 *   app     — the application context (unused)
 *   note_id — the note
 */
static void
hook_note_saved(OnApp *app, gint64 note_id)
{
    if (library_window) on_library_notes_note_saved(on_library(), note_id);
    on_apple_notes_note_saved(note_id);
}

/*
 * hook_status — OnApp.notify_status: an event message for the status bar.
 * Also logged, so a development run shows the core's events on its
 * terminal even with the library window closed.
 *
 * Inputs:
 *   app     — the application context (unused)
 *   message — the message
 */
static void
hook_status(OnApp *app, const gchar *message)
{
    NSLog(@"[status] %@", @(message));
    [library_window show_status:@(message)];
}

/*
 * run_toggle_sidebar — "toggle-sidebar".
 *
 * Inputs:
 *   target — the NotesLibrary (unused: there is one window)
 *   sender — the item (unused)
 */
static void
run_toggle_sidebar(id target, id sender)
{
    [library_window toggle_sidebar];
}

/*
 * validate_toggle_sidebar — the item names what a click will do, and is
 * disabled while the library window is closed.
 *
 * Inputs:
 *   target — the NotesLibrary (unused)
 *   item   — the item
 *   state  — the command's look, adjusted here
 *
 * Output: YES while the window is open.
 */
static BOOL
validate_toggle_sidebar(id target, id item, SharedCommandState *state)
{
    BOOL collapsed = library_window.sidebar_item.collapsed;
    shared_command_state_set(state, collapsed ? @"Show Sidebar" : @"Hide Sidebar", nil, NO);
    return library_window != nil;
}

/*
 * run_toggle_favorites — "toggle-favorites".
 *
 * Inputs:
 *   target — the NotesLibrary (unused: there is one window)
 *   sender — the item (unused)
 */
static void
run_toggle_favorites(id target, id sender)
{
    [library_window toggle_favorites_bar];
}

/*
 * validate_toggle_favorites — the item names what a click will do, and is
 * disabled while the library window is closed.
 *
 * Inputs:
 *   target — the NotesLibrary
 *   item   — the item
 *   state  — the command's look, adjusted here
 *
 * Output: YES while the window is open.
 */
static BOOL
validate_toggle_favorites(id target, id item, SharedCommandState *state)
{
    BOOL shown = ((NotesLibrary *)target).app->favorites_bar_visible;
    shared_command_state_set(state, shown ? @"Hide Favorites Bar" : @"Show Favorites Bar", nil, NO);
    return library_window != nil;
}

/*
 * run_toggle_day_planner — "toggle-day-planner".
 *
 * Inputs:
 *   target — the NotesLibrary (unused: there is one window)
 *   sender — the item (unused)
 */
static void
run_toggle_day_planner(id target, id sender)
{
    [library_window toggle_day_planner];
}

/*
 * validate_toggle_day_planner — the item names what a click will do, and
 * is disabled while the library window is closed or the calendar's switch
 * is off (follow_calendar_switch: no planner without the calendar).
 *
 * Inputs:
 *   target — the NotesLibrary
 *   item   — the item
 *   state  — the command's look, adjusted here
 *
 * Output: YES while the window is open and the switch is on.
 */
static BOOL
validate_toggle_day_planner(id target, id item, SharedCommandState *state)
{
    BOOL collapsed = library_window == nil || library_window.planner_item.collapsed;
    shared_command_state_set(state, collapsed ? @"Show Day Planner" : @"Hide Day Planner", nil, NO);
    return library_window != nil && shared_calendar_enabled(on_calendar_settings(target));
}

/* This module's commands.  Handlers receive the NotesLibrary. */
static const shared_command_handler_t handlers[] = {
    { @"toggle-sidebar",     run_toggle_sidebar,     validate_toggle_sidebar     },
    { @"toggle-favorites",   run_toggle_favorites,   validate_toggle_favorites   },
    { @"toggle-day-planner", run_toggle_day_planner, validate_toggle_day_planner },
};

/*
 * on_library_window_install — see library_window.h.
 */
void
on_library_window_install(NotesLibrary *lib)
{
    on_library_add_commands(handlers, sizeof handlers / sizeof handlers[0]);
    lib.app->notify_notes_changed  = hook_notes_changed;
    lib.app->notify_note_saved     = hook_note_saved;
    lib.app->notify_status         = hook_status;
    lib.app->notify_outside_commit = hook_outside_commit;
}

/*
 * on_library_window_show — see library_window.h.
 */
void
on_library_window_show(NotesLibrary *lib)
{
    if (!library_window) library_window = [[NotesLibraryWindow alloc] init_with_library:lib];
    [library_window showWindow:nil];
}

/*
 * on_library_window_planner_changed — see library_window.h.
 */
void
on_library_window_planner_changed(NotesLibrary *lib)
{
    [library_window follow_calendar_switch];
    [library_window reload_planner];
}

/*
 * on_library_window_refreshing — see library_window.h.
 */
void
on_library_window_refreshing(NotesLibrary *lib)
{
    (void)lib;
    [library_window show_refreshing];
}

/*
 * on_library_window_location_changed — see library_window.h.
 */
void
on_library_window_location_changed(NotesLibrary *lib)
{
    [library_window update_location];
    on_library_favorites_update_selection(lib);
}
