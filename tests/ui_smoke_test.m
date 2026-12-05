/* ===========================================================================
 * ui_smoke_test.m — the AppKit side, driven in-process: windows open, show
 * true data, save on close, and LET GO of what they own
 *
 * Linked against every app object except main.o and run from a small test
 * bundle (so NSBundle finds the app icon).  It builds the library window and
 * editors on the test database and checks, without any outside tool:
 *
 *   OWNERSHIP  a closed editor's window controller, window and note view
 *              are deallocated (weak references go nil) — a retain cycle
 *              or a timer holding its target would keep them alive;
 *   FLUSH      closing an editor saves an unsaved live edit, and deletes a
 *              note left blank; on_app_shutdown does the same for all;
 *   HEAP       forty open/close cycles of an editor on an image-bearing
 *              note do not grow the heap (a leaked document would add
 *              ~400 KB per cycle);
 *   IMAGES     after the library and its images are on screen, no
 *              image-backing memory region is megabytes large — the
 *              signature of an NSImageView given a full-size image with no
 *              frame (see ui_util.h, THE RULE);
 *
 * and writes evidence a person can look at: dev/snapshots/library-light.png,
 * library-dark.png, editor-light.png and editor-dark.png, the windows as
 * drawn under each appearance.
 *
 * It needs no Screen Recording, Accessibility or Developer Tools
 * permission.  The outside tools (`leaks`, `vmmap`, `footprint`) stop for an
 * authorisation prompt on a Mac with developer mode off, so these in-process
 * checks are the ones an unattended run can make.  Run alone: make ui-check.
 * =========================================================================== */

#import <Cocoa/Cocoa.h>

#include "check.h"

#import "activation.h"
#import "editor_window.h"
#import "image_viewer.h"
#import "library_commands.h"
#import "library_favorites.h"
#import "library_notes.h"
#import "library_sidebar.h"
#import "library_state.h"
#import "library_planner.h"
#import "library_window.h"
#import "media_window.h"
#import "note_view.h"
#import "search_window.h"
#import "settings_window.h"
#import "ui_util.h"

#include "action_edit.h"
#include "action_sync.h"
#include "doc_layout.h"
#include "look.h"
#include "app_lifecycle.h"
#include "serialize.h"
#include "image_io.h"

#include <glib/gstdio.h>
#include <time.h>
#include <mach/mach.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <mach/mach_vm.h>
#include <malloc/malloc.h>

/* How many open/close cycles the heap check warms up with, and then
 * measures.  The warm-up is a full batch: AppKit's caches (and the
 * library window's, which every editor cycle touches) fill over the first
 * few dozen cycles — 30 to 70 KB a cycle, more after an appearance switch
 * — and level off after that (measured: the second batch grows 1–2 KB a
 * cycle, the third not at all).  A five-cycle warm-up measured the filling
 * and failed at random. */
#define HEAP_CYCLES 40

/* A leaked editor on the image note costs hundreds of KB a cycle (its
 * picture alone is 384 KB); after the warm-up the steady state is within
 * ±3 KB, so this catches any real leak with room for noise. */
#define HEAP_SLACK_PER_CYCLE (8 * 1024)

/* A decoded-image region this large means a full-size image was rendered
 * for a small view (the bundled app icon is 1 MB decoded at full size; a
 * thumbnail decoded at its display size is a few KB). */
#define IMAGE_REGION_LIMIT (1000 * 1024)

static OnApp app;                    /* the test's application context */

/*
 * pump — let the run loop turn: timers, main-queue posts, drawing and the
 * autorelease pool.
 *
 * Inputs:
 *   seconds — how long
 */
static void
pump(double seconds)
{
    @autoreleasepool {
        check_pump(NULL, seconds);
    }
}

/*
 * heap_in_use — bytes the malloc zones have handed out.
 *
 * Output: the count.
 */
static size_t
heap_in_use(void)
{
    malloc_statistics_t stats = { 0 };
    malloc_zone_statistics(NULL, &stats);
    return stats.size_in_use;
}

/*
 * largest_image_region — the largest virtual-memory region of this process
 * holding DECODED IMAGE pixels (the CGImage, ImageIO and CoreUI tags that
 * `vmmap <pid>` prints as region types).  Layer backing stores are not
 * counted: a window's own layers are legitimately megabytes.
 *
 * Output: its size in bytes; 0 when there is none.
 */
static mach_vm_size_t
largest_image_region(void)
{
    mach_vm_address_t address = 0;
    mach_vm_size_t    largest = 0;
    for (;;) {
        mach_vm_size_t size = 0;
        natural_t      depth = 2048;
        vm_region_submap_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
        if (mach_vm_region_recurse(mach_task_self(), &address, &size, &depth,
                                   (vm_region_recurse_info_t)&info, &count) != KERN_SUCCESS) {
            break;
        }
        BOOL image = info.user_tag == VM_MEMORY_CGIMAGE || info.user_tag == VM_MEMORY_IMAGEIO ||
                     info.user_tag == VM_MEMORY_COREUI_CACHED_IMAGE_DATA;
        if (image && size > largest) largest = size;
        address += size;
    }
    return largest;
}

/*
 * snapshot_dir — where the PNG snapshots go: dev/snapshots, beside the
 * dev/test folder this test's data directory is in.
 *
 * Output: the folder, created if missing.
 */
static NSString *
snapshot_dir(void)
{
    NSString *dev = @(check_data_dir()).stringByDeletingLastPathComponent
                        .stringByDeletingLastPathComponent;
    NSString *dir = [dev stringByAppendingPathComponent:@"snapshots"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:nil];
    return dir;
}

/*
 * save_png — a window as drawn, title bar and toolbar included, to a PNG
 * file.
 *
 * Inputs:
 *   window — the window
 *   path   — where to write
 *
 * Output: YES when the file was written.
 */
static BOOL
save_png(NSWindow *window, NSString *path)
{
    /* Its own pool: the bitmap is megabytes and must be gone before the
     * image-region check looks. */
    @autoreleasepool {
        NSView *view = window.contentView.superview;     /* the frame view */
        [view layoutSubtreeIfNeeded];
        NSBitmapImageRep *rep = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
        /* The window's own background is not part of its content view:
         * paint it first, or light text lands on a transparent page. */
        [view.effectiveAppearance performAsCurrentDrawingAppearance:^{
            NSGraphicsContext *saved = NSGraphicsContext.currentContext;
            NSGraphicsContext.currentContext =
                [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
            [NSColor.windowBackgroundColor setFill];
            NSRectFill(NSMakeRect(0, 0, rep.pixelsWide, rep.pixelsHigh));
            NSGraphicsContext.currentContext = saved;
        }];
        [view cacheDisplayInRect:view.bounds toBitmapImageRep:rep];
        return [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}]
            writeToFile:path atomically:YES];
    }
}

/*
 * save_snapshots — a window as drawn under the light and the dark
 * appearance, to <name>-light.png and <name>-dark.png.
 *
 * Inputs:
 *   window — the window
 *   name   — the files' base name
 *
 * Output: YES when both files were written.
 */
static BOOL
save_snapshots(NSWindow *window, NSString *name)
{
    BOOL ok = YES;
    NSDictionary<NSString *, NSAppearanceName> *looks = @{
        @"light": NSAppearanceNameAqua, @"dark": NSAppearanceNameDarkAqua,
    };
    for (NSString *look in looks) {
        window.appearance = [NSAppearance appearanceNamed:looks[look]];
        pump(0.2);                   /* what redraws on its own: grid cards */
        [window displayIfNeeded];
        NSString *file = [NSString stringWithFormat:@"%@-%@.png", name, look];
        ok = save_png(window, [snapshot_dir() stringByAppendingPathComponent:file]) && ok;
    }
    window.appearance = nil;         /* back to the system's */
    return ok;
}

/*
 * editor_window_titled — an open editor's window, found the way a user
 * would: by its title.
 *
 * Inputs:
 *   title — the note's title
 *
 * Output: the window, or nil.
 */
static NSWindow *
editor_window_titled(NSString *title)
{
    for (NSWindow *window in NSApp.windows) {
        if (window.visible && [window.title isEqualToString:title]) return window;
    }
    return nil;
}

/*
 * find_view — the first view of a class in a view tree, depth first.
 *
 * Inputs:
 *   root    — where to start (itself included)
 *   cls     — the class wanted
 *   exclude — a subclass of cls to skip (e.g. the sidebar's table when
 *             looking for the notes list); Nil = none
 *
 * Output: the view, or nil.
 */
static NSView *
find_view(NSView *root, Class cls, Class exclude)
{
    if ([root isKindOfClass:cls] && !(exclude && [root isKindOfClass:exclude])) return root;
    for (NSView *sub in root.subviews) {
        NSView *found = find_view(sub, cls, exclude);
        if (found) return found;
    }
    return nil;
}

/*
 * sidebar_class — the sidebar's table class (private to library_sidebar.m).
 *
 * Output: the class.
 */
static Class
sidebar_class(void)
{
    return NSClassFromString(@"NotesSidebarTable");
}

/*
 * return_key — a synthetic Return key-down for a window.
 *
 * Inputs:
 *   window — the window the event is for
 *
 * Output: the event.
 */
static NSEvent *
return_key(NSWindow *window)
{
    return [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0
                           timestamp:0 windowNumber:window.windowNumber context:nil
                          characters:@"\r" charactersIgnoringModifiers:@"\r"
                           isARepeat:NO keyCode:36];
}

/*
 * new_note_tagged — a note with the given text and a #tag on a line of its
 * own after it (on_note_new_from_text on the test's database).
 *
 * Inputs:
 *   tag  — the tag (a #tag's word), or NULL for none
 *   text — its content, one block per line
 *
 * Output: the note's id.
 */
static gint64
new_note_tagged(const char *tag, const char *text)
{
    return on_note_new_from_text(app.db, tag, text);
}

/*
 * new_note — a top-level note with the given text.
 *
 * Inputs:
 *   text — its content, one block per line
 *
 * Output: the note's id.
 */
static gint64
new_note(const char *text)
{
    return new_note_tagged(NULL, text);
}

/*
 * add_image — append an image block to a note (the app's own icon, at its
 * full 384 KB, so a leaked document is unmissable).
 *
 * Inputs:
 *   note_id — the note
 */
/*
 * sample_image_url — the large sample PNG under tests/fixtures (the tests
 * run from the repository root), for notes with an image.
 *
 * Output: its file URL.
 */
static NSURL *
sample_image_url(void)
{
    return [NSURL fileURLWithPath:@"tests/fixtures/composition.png"];
}

static void
add_image(gint64 note_id)
{
    NSData *png = [NSData dataWithContentsOfURL:sample_image_url()];
    GBytes     *bytes = g_bytes_new(png.bytes, png.length);
    OnDocument *doc   = on_note_document_load(app.db, note_id);
    on_document_insert_block(doc, on_document_n_blocks(doc), on_block_new_image(bytes, 0));
    on_note_document_save(app.db, note_id, doc, TRUE, NULL);
    on_document_free(doc);
    g_bytes_unref(bytes);
}

/* Forward declaration — defined after test_library which calls it. */

/*
 * test_library — the library window comes up with true data, and goes away
 * completely.
 *
 * Inputs:
 *   lib — the library
 */
static void
test_library(NotesLibrary *lib)
{
    __weak NSWindow *weak_window = nil;
    __weak id weak_controller    = nil;
    @autoreleasepool {
        on_library_window_show(lib);
        pump(0.6);
        NSWindow *window = lib.window;
        check(window != nil && window.visible, "the library window is on screen");
        check(lib.sel_kind == on_sb_all, "the library opens on All Notes");
        check(window.toolbar.items.count >= 11, "its toolbar is built from the command table");
        BOOL glyphs = YES;
        for (NSToolbarItem *ti in window.toolbar.items) {
            if (ti.view == nil && ti.image != nil) glyphs = glyphs && ti.image.template;
        }
        check(glyphs, "toolbar buttons are SF Symbol glyphs, template images tinted by the toolbar");
        NSImage *icon = shared_ui_symbol(@"plus", 0.0);
        check(icon != nil && icon.template && shared_ui_symbol(@"plus", 0.0) == icon,
              "shared_ui_symbol makes a template glyph, once per name and size");
        check(shared_ui_symbol(@"no.such.symbol.notes", 0.0) == nil, "and nil for an unknown name");
        NSImage *app_icon = on_ui_app_icon();
        NSBitmapImageRep *rep = (NSBitmapImageRep *)app_icon.representations.firstObject;
        check(app_icon != nil && app_icon.size.width == on_look_about_icon &&
              rep.pixelsWide <= on_look_about_icon * 3 && on_ui_app_icon() == app_icon,
              "the app icon is decoded once, at its display size, not at the file's full size");
        check(save_snapshots(window, @"library"), "library snapshots written, light and dark");

        NSImageView *image_view = shared_ui_image_view(icon, 24, 24);
        check(NSEqualSizes(image_view.frame.size, NSMakeSize(24, 24)),
              "shared_ui_image_view makes its view at the final size");

        weak_window     = window;
        weak_controller = window.windowController;
        [window close];
    }
    pump(0.3);
    check(lib.window == nil && weak_window == nil && weak_controller == nil,
          "closing the library releases its window and controller");
    on_library_window_show(lib);
    pump(0.3);
    check(lib.window != nil, "and it can be shown again");
}

/*
 * test_editor — open, live edit, close: saved and released.
 */
static BOOL answer_panel(NSString *title);   /* below, with the panel tests */

static void
test_editor(void)
{
    gint64 note_id = new_note("Smoke note\n! An action to tick\nbody text");
    __weak NSWindow *weak_window = nil;
    __weak id weak_controller    = nil;
    __weak NotesNoteView *weak_view = nil;
    @autoreleasepool {
        check(on_editor_window_open(&app, note_id, NotesEditorRevealNone, 0, nil),
              "an editor opens on an existing note");
        check(!on_editor_window_open(&app, 999999, NotesEditorRevealNone, 0, nil),
              "and refuses a note that does not exist");
        pump(0.4);
        NSWindow *window = editor_window_titled(@"Smoke note");
        check(window != nil, "its window carries the note's title");
        weak_window     = window;
        weak_controller = window.windowController;
        NSScrollView *scroll = (NSScrollView *)find_view(window.contentView, NSScrollView.class, Nil);
        weak_view       = scroll.documentView;
        check([weak_view isKindOfClass:NotesNoteView.class], "the note view is its document view");
        check(window.toolbar == nil && window.titlebarAccessoryViewControllers.count == 0,
              "an editor has an ordinary title bar: no toolbar, no titlebar accessory");
        check(save_snapshots(window, @"editor"), "editor snapshots written, light and dark");

        on_editor_window_open(&app, note_id, NotesEditorRevealNone, 0, nil);
        NSInteger count = 0;
        for (NSWindow *w in NSApp.windows) {
            if (w.visible && [w.title isEqualToString:@"Smoke note"]) count++;
        }
        check(count == 1, "opening an open note does not open a second editor");

        /* An edit from outside, through the hooks: in the open document
         * and saved with it at once (one transaction with the task).     */
        GList *items = on_db_action_list_for_note(app.db, note_id);
        gint64 uid   = ((OnActionItem *)items->data)->uid;
        on_db_action_list_free(items);
        check(app.live_document(&app, note_id) == on_note_view_document(weak_view),
              "live_document returns the open editor's document");
        check(app.live_document(&app, note_id + 1000) == NULL, "and NULL for a note not open");
        check(on_action_edit_set_done(&app, uid, TRUE), "an action is completed through the editor");
        gboolean live_done = FALSE, done = FALSE;
        on_document_block_action(on_note_view_document(weak_view), text_line(1), NULL, NULL, &live_done);
        OnDocument *stored = on_note_document_load(app.db, note_id);
        on_document_block_action(stored, text_line(1), NULL, NULL, &done);
        on_document_free(stored);
        check(live_done && done, "the open document shows it and the editor saved it at once");

        /* Typing, then closing before the autosave: the close saves it.   */
        on_note_view_feed_key(weak_view, on_key_down, 0, on_mod_command);
        on_note_view_feed_key(weak_view, on_key_end, 0, 0);
        on_note_view_feed_text(weak_view, " typed");
        on_editor_close_notes(&note_id, 1);
    }
    pump(0.3);
    gchar *closed_body = on_db_note_body_text(app.db, note_id);
    check(closed_body != NULL && strstr(closed_body, "body text typed") != NULL,
          "closing the editor saved the unsaved edit");
    g_free(closed_body);
    check(weak_window == nil && weak_controller == nil && weak_view == nil,
          "a closed editor's controller, window and view are deallocated");

    /* Autosave: an edit is written by the timer, with the editor open. */
    @autoreleasepool {
        on_editor_window_open(&app, note_id, NotesEditorRevealNone, 0, nil);
        GList *items = on_db_action_list_for_note(app.db, note_id);
        gint64 uid   = ((OnActionItem *)items->data)->uid;
        on_db_action_list_free(items);
        on_action_edit_set_due(&app, uid, check_midnight(2031, 5, 6));
    }
    pump(1.8);
    gchar *body = on_db_note_body_text(app.db, note_id);
    check(body != NULL && strstr(body, "due 2031-05-06") != NULL,
          "the autosave timer writes an edit while the editor stays open");
    g_free(body);

    /* A note left blank is deleted on close; shutdown flushes everything. */
    gint64 blank = on_db_note_create(app.db);
    @autoreleasepool {
        on_editor_window_open(&app, blank, NotesEditorRevealNone, 0, nil);
        GList *items = on_db_action_list_for_note(app.db, note_id);
        gint64 uid   = ((OnActionItem *)items->data)->uid;
        on_db_action_list_free(items);
        on_action_edit_set_due(&app, uid, check_midnight(2032, 7, 8));
        app.flush_editors(&app);
    }
    pump(0.3);
    OnNoteMeta *gone = on_db_note_get(app.db, blank);
    check(gone == NULL, "an editor closed on a blank note deletes the note");

    /* Tags alone are no content: such a note goes the same way.            */
    gint64 tag_only = new_note_tagged("OnlyTag", "");
    @autoreleasepool {
        on_editor_window_open(&app, tag_only, NotesEditorRevealNone, 0, nil);
        pump(0.2);
        on_editor_close_notes(&tag_only, 1);
    }
    pump(0.2);
    gone = on_db_note_get(app.db, tag_only);
    OnTag *orphan = on_db_tag_find(app.db, "OnlyTag");
    check(gone == NULL && orphan == NULL,
          "an editor closed on a note holding only a tag deletes it, and the tag nothing carries");
    on_db_tag_free(orphan);

    /* A note that cannot be read is not a blank note: no editor opens on
     * it (an empty one would delete it on close), and it survives.        */
    static const guint8 future[] = { 'B', 'N', 'B', 'F', 99, 0, 0, 0 };
    gint64 unreadable = on_db_note_create(app.db);
    on_db_note_save(app.db, unreadable, "From the future", future, sizeof future, NULL);
    @autoreleasepool {
        check(!on_editor_window_open(&app, unreadable, NotesEditorRevealNone, 0, nil),
              "no editor opens on a note that cannot be read");
        pump(0.2);
        check(answer_panel(@"OK"), "and a tool panel says so");
        app.flush_editors(&app);
    }
    pump(0.2);
    OnNoteMeta *kept = on_db_note_get(app.db, unreadable);
    check(kept != NULL, "the unreadable note is not deleted");
    on_db_note_meta_free(kept);

    /* A save that fails (here: the note deleted behind its editor) never
     * drops the edits: no close path takes the window away silently.      */
    gint64 doomed = new_note("Cannot be saved\nbody");
    @autoreleasepool {
        on_editor_window_open(&app, doomed, NotesEditorRevealNone, 0, nil);
        pump(0.3);
        NSWindow      *window = editor_window_titled(@"Cannot be saved");
        NSScrollView  *scroll = (NSScrollView *)find_view(window.contentView, NSScrollView.class, Nil);
        NotesNoteView *view   = scroll.documentView;
        on_note_view_feed_click(view, 40, 40, 1, 0, NO);
        on_note_view_feed_text(view, "unsaved ");
        on_db_notes_delete(app.db, &doomed, 1);
        check(!app.flush_editors(&app) && editor_window_titled(@"Cannot be saved") != nil,
              "flush_editors keeps open an editor whose save fails, and says so");
        check(!on_editor_close_notes(&doomed, 1) && editor_window_titled(@"Cannot be saved") != nil,
              "so does closing the editors of a note");
        [window performClose:nil];
        pump(0.2);
        check(editor_window_titled(@"Cannot be saved") != nil,
              "the close box does not close it either");
        check(answer_panel(@"Close Without Saving"), "it offers to close without saving");
        pump(0.2);
        check(editor_window_titled(@"Cannot be saved") == nil, "which closes it");
    }
    body = on_db_note_body_text(app.db, note_id);
    check(body != NULL && strstr(body, "due 2032-07-08") != NULL,
          "flush_editors saves every open editor before it returns");
    g_free(body);
}

/*
 * default_button — a window's Return-key button.
 *
 * Inputs:
 *   window — the window
 *
 * Output: the button, or nil.
 */
static NSButton *
default_button(NSWindow *window)
{
    NSMutableArray<NSView *> *todo = [NSMutableArray arrayWithObject:window.contentView];
    while (todo.count > 0) {
        NSView *v = todo.lastObject;
        [todo removeLastObject];
        if ([v isKindOfClass:NSButton.class] && [((NSButton *)v).keyEquivalent isEqualToString:@"\r"])
            return (NSButton *)v;
        [todo addObjectsFromArray:v.subviews];
    }
    return nil;
}

/*
 * command_item — a menu item standing for a command, as the menu bar
 * makes it.
 *
 * Inputs:
 *   ident — the command
 *
 * Output: the item.
 */
static NSMenuItem *
command_item(NSString *ident)
{
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:ident action:@selector(run_command:)
                                           keyEquivalent:@""];
    item.identifier = ident;
    return item;
}

/*
 * key_event — a synthetic key-down for a window, as the keyboard makes it.
 *
 * Inputs:
 *   window   — the window the event is for
 *   key_code — the virtual key code (Carbon kVK_*)
 *   chars    — the characters it types (NSEvent function-key characters
 *              for arrows, Home, End …)
 *   mods     — modifier flags
 *
 * Output: the event.
 */
static NSEvent *
key_event(NSWindow *window, unsigned short key_code, NSString *chars, NSEventModifierFlags mods)
{
    return [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:mods
                           timestamp:0 windowNumber:window.windowNumber context:nil
                          characters:chars charactersIgnoringModifiers:chars
                           isARepeat:NO keyCode:key_code];
}

/*
 * send_command — run a command the way a menu item with no target does:
 * up the responder chain from the window's first responder (the test app
 * has no key window for NSApp's own routing).
 *
 * Inputs:
 *   window — the window the command is for
 *   item   — the item standing for the command
 *
 * Output: YES when something in the chain ran it.
 */
static BOOL
send_command(NSWindow *window, NSMenuItem *item)
{
    return [window.firstResponder tryToPerform:@selector(run_command:) with:item];
}

/*
 * label_with_text — a label in a view tree showing exactly this text.
 *
 * Inputs:
 *   root — where to look
 *   text — the text
 *
 * Output: the label, or nil.
 */
static NSTextField *
label_with_text(NSView *root, NSString *text)
{
    if ([root isKindOfClass:NSTextField.class] && [((NSTextField *)root).stringValue isEqualToString:text])
        return (NSTextField *)root;
    for (NSView *sub in root.subviews) {
        NSTextField *found = label_with_text(sub, text);
        if (found) return found;
    }
    return nil;
}

/*
 * status_text_centred — is a status label 11 pt, with its capitals centred
 * in the status band: from the window's bottom edge up to the separator
 * above the bar?
 *
 * Inputs:
 *   label — the label
 *
 * Output: YES when it is (within half a point).
 */
static BOOL
status_text_centred(NSTextField *label)
{
    NSView *content = label.window.contentView;
    [content layoutSubtreeIfNeeded];
    CGFloat top = 0;                 /* the separator's bottom edge, the band's top */
    for (NSView *v in content.subviews) {
        NSRect line = [v alignmentRectForFrame:v.frame];   /* where layout put the rule */
        if ([v isKindOfClass:NSBox.class] && ((NSBox *)v).boxType == NSBoxSeparator &&
            NSMinY(line) < 40 && NSMinY(line) > top)
            top = NSMinY(line);
    }
    NSRect  frame    = [label convertRect:label.bounds toView:content];
    CGFloat baseline = NSMaxY(frame) - label.firstBaselineOffsetFromTop;
    CGFloat caps_mid = baseline + label.font.capHeight / 2.0;
    return label.font.pointSize == shared_look_status_font && top > 0 && fabs(caps_mid - top / 2.0) <= 0.5;
}

/* The union of the rectangles the note view was asked to draw since
 * drawn_reset (test_shrink_repaint): drawRect: is observed, not replaced. */
static NSRect drawn_union;
static IMP    drawn_original;

static void
drawn_draw_rect(id self, SEL cmd, NSRect dirty)
{
    drawn_union = NSUnionRect(drawn_union, dirty);
    ((void (*)(id, SEL, NSRect))drawn_original)(self, cmd, dirty);
}

/*
 * test_shrink_repaint — a note made shorter from outside (the pull of
 * an outside change, an agent's rewrite) repaints the rows it no longer
 * covers.  AppKit draws the document view over the scroll view's whole
 * clip area, below the view's frame too, and keeps what it drew there
 * until that area is marked for display: a repaint cut to the new
 * bounds left the deleted lines on the screen when the window had been
 * scrolled down and jumped back to the top (seen: a note that still
 * showed its text after its text was deleted).
 */
static void
test_shrink_repaint(void)
{
    NSMutableString *text = [NSMutableString stringWithString:@"Shrinking note\n"];
    for (int i = 0; i < 60; i++) [text appendFormat:@"Body line %d of the note before it shrinks.\n", i];
    gint64 note_id = new_note(text.UTF8String);
    @autoreleasepool {
        on_editor_window_open(&app, note_id, NotesEditorRevealNone, 0, nil);
        pump(0.4);
        NSWindow      *window = editor_window_titled(@"Shrinking note");
        NSScrollView  *scroll = (NSScrollView *)find_view(window.contentView, NSScrollView.class, Nil);
        NotesNoteView *view   = scroll.documentView;
        [window makeFirstResponder:view];
        /* A trackpad Mac's scroller: it takes no width, so its coming and
         * going changes no width and re-wraps nothing — the shrink alone
         * must repaint.  (A legacy scroller leaving widens the view, and
         * that re-wrap repaints everything, hiding the fault.)             */
        scroll.scrollerStyle = NSScrollerStyleOverlay;
        pump(0.2);
        double old_height = view.frame.size.height;
        double clip       = scroll.contentView.bounds.size.height;
        check(old_height > clip, "the note is taller than its window before the shrink");
        on_note_view_end_reveal(view);          /* read to the end, as after a long paste */
        pump(0.3);
        check(NSMinY(view.visibleRect) > 0, "and is scrolled down to its end");

        Method draw = class_getInstanceMethod(NotesNoteView.class, @selector(drawRect:));
        drawn_original = method_getImplementation(draw);
        drawn_union    = NSZeroRect;
        method_setImplementation(draw, (IMP)drawn_draw_rect);

        OnDocument *doc  = on_note_view_begin_external_edit(view);
        guint       last = on_document_n_blocks(doc) - 1;
        OnPos       from = { 3, -1, 0 };
        OnPos       to   = { last, -1, on_document_block(doc, last)->text->text->len };
        on_document_delete_range(doc, from, to, NULL);
        on_note_view_end_external_edit(view);
        pump(0.4);
        method_setImplementation(draw, drawn_original);

        double new_height = view.frame.size.height;
        check(new_height < clip, "the shrunken note is shorter than its window");
        check(NSMinY(drawn_union) <= new_height && NSMaxY(drawn_union) >= MIN(old_height, clip),
              "the rows the note no longer covers were drawn again, down to the window's bottom");
        [window close];
    }
    pump(0.2);
}

/*
 * test_editor_commands — an editor runs its commands through the same
 * path the menu bar uses, gates them while the find field is typed in,
 * shows its #tags and save state, and opens at the bottom-right.
 */
static void
test_editor_commands(void)
{
    gint64 note_id = new_note("Commands note\nfind me here and find me there");
    OnDocument *tagged = on_note_document_load(app.db, note_id);
    on_document_append_tag(tagged, "commands");
    on_document_append_tag(tagged, "found");
    on_note_document_save(app.db, note_id, tagged, TRUE, NULL);
    on_note_document_save_tags(app.db, note_id, tagged);
    on_document_free(tagged);
    @autoreleasepool {
        on_editor_window_open(&app, note_id, NotesEditorRevealNone, 0, nil);
        pump(0.3);
        NSWindow *window = editor_window_titled(@"Commands note");
        NSWindowController<NSUserInterfaceValidations> *ed = (id)window.windowController;
        NotesNoteView *view = (NotesNoteView *)find_view(window.contentView, NotesNoteView.class, Nil);
        check(window != nil && view != nil && window.firstResponder == view,
              "a new editor opens with the note focused");

        NSMenuItem *bold = command_item(@"inline-bold");
        check([ed validateUserInterfaceItem:bold], "Bold is enabled in an editor");
        send_command(window, bold);
        check((on_note_view_inline_flags(view) & ON_FMT_BOLD) != 0,
              "Bold from the menu reaches the note view");

        NSMenuItem *find = command_item(@"find");
        send_command(window, find);
        NSSearchField *field = (NSSearchField *)find_view(window.contentView, NSSearchField.class, Nil);
        check([window.firstResponder isKindOfClass:NSText.class] &&
              ((NSText *)window.firstResponder).delegate == (id)field, "Find puts the focus in the find field");
        check(![ed validateUserInterfaceItem:bold], "editing commands are off while the find field has the focus");

        field.stringValue = @"find";
        [NSApp sendAction:field.action to:field.target from:field];
        NSMenuItem *next = command_item(@"find-next");
        check([ed validateUserInterfaceItem:next], "Find Next is enabled with text in the field");
        OnPos first = on_note_view_caret(view);          /* typing selected the first */
        send_command(window, next);
        OnPos second = on_note_view_caret(view);
        send_command(window, command_item(@"find-previous"));
        OnPos back = on_note_view_caret(view);
        check(first.block == text_line(1) && second.block == text_line(1) && second.offset > first.offset &&
              back.offset == first.offset,
              "typing in the find field selects the first match; Next and Previous step from it");

        check(label_with_text(window.contentView, @"#commands #found") != nil,
              "the status bar shows the note's #tags, in order");
        check(status_text_centred(label_with_text(window.contentView, @"#commands #found")),
              "the editor's status text is 11 pt and centred in its bar");
        NSTextField *dot = label_with_text(window.contentView, @"●");
        check(dot != nil && [dot.toolTip isEqualToString:@"Saved"], "and a green Saved dot");

        /* Real key events, through AppKit's key bindings into the view. */
        [window makeFirstResponder:view];
        unichar right_arrow = NSRightArrowFunctionKey, home = NSHomeFunctionKey;
        [view keyDown:key_event(window, 0x7C, [NSString stringWithCharacters:&right_arrow length:1],
                                NSEventModifierFlagCommand | NSEventModifierFlagFunction)];
        OnPos line_end = on_note_view_caret(view);
        [view keyDown:key_event(window, 0x73, [NSString stringWithCharacters:&home length:1],
                                NSEventModifierFlagFunction)];
        OnPos line_start = on_note_view_caret(view);
        check(line_end.offset > 0 && line_start.offset == 0 && line_start.block == line_end.block,
              "⌘→ and Home, as real key events, go to the line's end and start");
        [view keyDown:key_event(window, 0x7C, [NSString stringWithCharacters:&right_arrow length:1],
                                NSEventModifierFlagCommand | NSEventModifierFlagFunction)];
        gsize before_delete = on_document_block(on_note_view_document(view), line_end.block)->text->text->len;
        [view keyDown:key_event(window, 0x33, @"\x7f", NSEventModifierFlagOption)];
        gsize after_delete = on_document_block(on_note_view_document(view), line_end.block)->text->text->len;
        check(after_delete < before_delete && after_delete > 0,
              "⌥⌫ deletes one word, not the whole line");
        [NSApp sendAction:@selector(undo:) to:view from:nil];


        on_editor_close_notes(&note_id, 1);   /* saves first: then the image is added */
        add_image(note_id);
        on_editor_window_open(&app, note_id, NotesEditorRevealNone, 0, nil);
        pump(0.3);
        window = editor_window_titled(@"Commands note");
        NotesImageViewer *viewer = (NotesImageViewer *)find_view(window.contentView,
                                                                 NotesImageViewer.class, Nil);
        NSScrollView *scroll = (NSScrollView *)viewer.superview;
        on_image_viewer_open(viewer, 0);
        [window layoutIfNeeded];
        [window displayIfNeeded];
        NSImageView *big = (NSImageView *)find_view(viewer, NSImageView.class, Nil);
        check(on_image_viewer_is_open(viewer) && NSEqualSizes(viewer.frame.size, scroll.bounds.size) &&
              big.frame.size.width > 200 && big.frame.size.height > 200 &&
              NSContainsRect(viewer.bounds, big.frame),
              "the editor's image viewer covers the note and shows the picture big, inside it");
        NSTextField *hint    = nil;
        for (NSView *v in viewer.subviews)
            if ([v isKindOfClass:NSTextField.class] && [((NSTextField *)v).stringValue hasSuffix:@"ESC to close"])
                hint = (NSTextField *)v;
        NSTextField *open_it = label_with_text(viewer, @"Open in Image Viewer");
        __block NSColor *hint_rgb = nil, *link_rgb = nil;
        [[NSAppearance appearanceNamed:NSAppearanceNameAqua] performAsCurrentDrawingAppearance:^{
            hint_rgb = [hint.textColor colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
            link_rgb = [[open_it.attributedStringValue attribute:NSForegroundColorAttributeName atIndex:0
                                                   effectiveRange:NULL]
                        colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
        }];
        check(hint != nil && hint_rgb.redComponent > 0.9 && NSMinY(hint.frame) < NSMinY(big.frame) &&
              open_it != nil && link_rgb.blueComponent > 0.9 && link_rgb.redComponent < 0.6 &&
              fabs(NSMaxX(open_it.frame) - NSMaxX(hint.frame) - on_look_viewer_gap - open_it.frame.size.width) < 1,
              "under the picture: a light caption with the key hint, and the action link in blue");
        check(save_snapshots(window, @"editor-viewer"), "editor image viewer snapshots written");
        on_image_viewer_close(viewer);

        NSRect area = window.screen.visibleFrame;
        check(fabs(NSMaxX(window.frame) - (NSMaxX(area) - on_look_editor_edge_right)) < 1.0 &&
              fabs(NSMinY(window.frame) - (NSMinY(area) + on_look_editor_edge_bottom)) < 1.0,
              "a new editor opens at the bottom-right of the screen");

        /* A second editor, with the first still in the corner, cascades
         * up and left by the title bar's height. */
        gint64 cascaded = new_note("Cascade note\nopened beside the first");
        on_editor_window_open(&app, cascaded, NotesEditorRevealNone, 0, nil);
        pump(0.3);
        NSWindow *over = editor_window_titled(@"Cascade note");
        CGFloat   step = NSHeight(window.frame) - NSHeight(window.contentView.frame);
        check(over != nil && step > 0 &&
              fabs(NSMinX(over.frame) - (NSMinX(window.frame) - step)) < 1.0 &&
              fabs(NSMinY(over.frame) - (NSMinY(window.frame) + step)) < 1.0,
              "an editor opened over another cascades a title bar up and left");
        gint64 both[] = {note_id, cascaded};
        on_editor_close_notes(both, 2);
    }
    pump(0.2);
}

/*
 * id_in — is a note id in a GArray of gint64?  The array is
 * freed.
 *
 * Inputs:
 *   ids — the array (owned)
 *   id  — the id
 *
 * Output: YES when present.
 */
static BOOL
id_in(GArray *ids, gint64 id)
{
    BOOL found = NO;
    for (guint i = 0; i < ids->len; i++) found = found || g_array_index(ids, gint64, i) == id;
    g_array_free(ids, TRUE);
    return found;
}

/*
 * tag_shown — is a tag of this name a row of the sidebar now?
 *
 * Inputs:
 *   name — the tag's name (as stored)
 *
 * Output: YES when a note outside the Trash carries it (the sidebar's rule).
 */
static BOOL
tag_shown(const char *name)
{
    BOOL   found = NO;
    GList *tags  = on_db_tag_list(app.db, ON_TAGS_CARRIED);
    for (GList *l = tags; l != NULL; l = l->next) found = found || strcmp(((OnTag *)l->data)->name, name) == 0;
    on_db_tag_list_free(tags);
    return found;
}

/*
 * answer_panel — click a button of the tool panel on screen.
 *
 * Inputs:
 *   title — the button's title
 *
 * Output: YES when such a button was found and clicked.
 */
static BOOL
answer_panel(NSString *title)
{
    for (NSWindow *w in NSApp.windows) {
        if (!w.visible || ![w isKindOfClass:NSPanel.class]) continue;
        for (NSView *v in w.contentView.subviews) {
            if ([v isKindOfClass:NSButton.class] && [((NSButton *)v).title isEqualToString:title]) {
                [(NSButton *)v performClick:nil];
                return YES;
            }
        }
    }
    return NO;
}

/*
 * select_note_row — select the notes list's row with this title.
 *
 * Inputs:
 *   lib   — the library
 *   title — the note's title
 *
 * Output: the row selected, or -1 when no row has that title.
 */
static NSInteger
select_note_row(NotesLibrary *lib, NSString *title)
{
    NSTableView *table = (NSTableView *)find_view(lib.window.contentView, NSTableView.class, sidebar_class());
    NSInteger row = -1;
    for (NSInteger r = 0; r < table.numberOfRows; r++) {
        NSTableCellView *cell = [table viewAtColumn:[table columnWithIdentifier:@"title"] row:r
                                       makeIfNecessary:YES];
        if (label_with_text(cell, title)) row = r;
    }
    if (row >= 0) [table selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row] byExtendingSelection:NO];
    [lib.window makeFirstResponder:table];
    return row;
}

/*
 * test_trash — moving notes to the Trash, restoring and deleting them,
 * always closes the editors open on them first; a trashed note keeps its
 * tags and comes back with them.
 *
 * Inputs:
 *   lib — the library (its window on screen)
 */
static void
test_trash(NotesLibrary *lib)
{
    gint64 inside = new_note_tagged("TrashTag", "Inside the tag\nbody");
    gint64 loose  = new_note("Loose note\nbody");
    on_library_refresh_all(lib);

    /* A note with an open editor, moved to the Trash from the list. */
    on_editor_window_open(&app, loose, NotesEditorRevealNone, 0, nil);
    pump(0.2);
    lib.sel_kind = on_sb_all;
    lib.sel_id   = 0;
    on_library_notes_refresh(lib);
    pump(0.2);
    NSInteger row = select_note_row(lib, @"Loose note");
    NSSearchField *library_search = nil;
    for (NSToolbarItem *ti in lib.window.toolbar.items) {
        if ([ti isKindOfClass:NSSearchToolbarItem.class])
            library_search = ((NSSearchToolbarItem *)ti).searchField;
    }
    [lib.window makeFirstResponder:library_search];
    check(library_search != nil && !on_library_validate_command(lib, command_item(@"delete-note")),
          "⌘⌫ does not trash notes while the library's search field is being typed in");
    select_note_row(lib, @"Loose note");
    on_library_run_command(lib, command_item(@"delete-note"));
    pump(0.2);
    check(row >= 0 && id_in(on_db_trash_note_ids(app.db), loose) &&
          editor_window_titled(@"Loose note") == nil,
          "Move to Trash trashes the note and closes its open editor");

    /* A tagged note with an open editor, trashed from its tag's view: the
     * tag leaves the sidebar with it (only a trashed note carries it), and
     * the selection falls back to All Notes; Restore brings both back.    */
    on_editor_window_open(&app, inside, NotesEditorRevealNone, 0, nil);
    pump(0.2);
    OnTag *trash_tag = on_db_tag_find(app.db, "TrashTag");
    on_library_refresh_all(lib);
    on_library_sidebar_select(lib, on_sb_tag, trash_tag != NULL ? trash_tag->id : 0);
    pump(0.2);
    select_note_row(lib, @"Inside the tag");
    on_library_run_command(lib, command_item(@"delete-note"));
    pump(0.2);
    on_library_refresh_all(lib);
    pump(0.2);
    check(on_db_note_is_trashed(app.db, inside) && editor_window_titled(@"Inside the tag") == nil &&
          !tag_shown("TrashTag") && lib.sel_kind == on_sb_all,
          "trashing a tag's last note closes its editor; the tag leaves the sidebar, All Notes is selected");
    on_library_sidebar_select(lib, on_sb_trash, 0);
    pump(0.2);
    select_note_row(lib, @"Inside the tag");
    on_library_run_command(lib, command_item(@"note-restore"));
    pump(0.2);
    on_library_refresh_all(lib);
    pump(0.2);
    check(!on_db_note_is_trashed(app.db, inside) && tag_shown("TrashTag"),
          "Restore brings the note back with its tag");
    on_db_tag_free(trash_tag);

    /* Empty Trash, with the loose note's editor open again. */
    on_editor_window_open(&app, loose, NotesEditorRevealNone, 0, nil);
    pump(0.2);
    on_library_run_command(lib, command_item(@"empty-trash"));
    pump(0.2);
    check(answer_panel(@"Empty Trash"), "Empty Trash asks first, in a tool panel");
    pump(0.3);
    check(!id_in(on_db_trash_note_ids(app.db), loose) && on_db_note_get(app.db, loose) == NULL &&
          editor_window_titled(@"Loose note") == nil,
          "and then deletes the Trash's notes, closing their editors");

    /* The question is not modal: what was restored while it was up is not
     * deleted when it is answered.                                         */
    gint64 saved = new_note("Restored meanwhile\nbody");
    on_db_notes_trash(app.db, &saved, 1);
    on_library_refresh_all(lib);
    pump(0.2);
    on_library_sidebar_select(lib, on_sb_trash, 0);
    on_library_notes_refresh(lib);
    pump(0.2);
    check(select_note_row(lib, @"Restored meanwhile") >= 0, "a trashed note is listed in the Trash");
    on_library_run_command(lib, command_item(@"delete-note"));
    pump(0.2);
    on_db_note_restore(app.db, saved);
    check(answer_panel(@"Delete"), "Delete in the Trash asks first");
    pump(0.2);
    OnNoteMeta *kept = on_db_note_get(app.db, saved);
    check(kept != NULL && !on_db_note_is_trashed(app.db, saved),
          "a note restored while the question was up is not deleted");
    on_db_note_meta_free(kept);
}

/*
 * test_strike_snapshot — struck text (a body run, a heading run and a
 * completed action item), for the eye: the line goes through the middle
 * of the lowercase letters.
 */
static void
test_strike_snapshot(void)
{
    gint64      note_id = new_note("Strike note\nsome struck words here\nA struck heading\n! finished item");
    OnDocument *doc     = on_note_document_load(app.db, note_id);
    on_document_set_kind(doc, text_line(2), ON_BLOCK_H2);
    on_document_set_flags(doc, (OnPos){ text_line(1), -1, 5 }, strlen("struck words"), ON_FMT_STRIKE, TRUE);
    on_document_set_flags(doc, (OnPos){ text_line(2), -1, 2 }, strlen("struck"), ON_FMT_STRIKE, TRUE);
    on_document_set_flags(doc, (OnPos){ text_line(3), -1, 2 }, strlen("finished item"), ON_FMT_STRIKE, TRUE);
    on_note_document_save(app.db, note_id, doc, TRUE, NULL);
    on_document_free(doc);
    @autoreleasepool {
        on_editor_window_open(&app, note_id, NotesEditorRevealNone, 0, nil);
        pump(0.3);
        check(save_snapshots(editor_window_titled(@"Strike note"), @"editor-strike"),
              "strikethrough snapshots written");
        on_editor_close_all();
    }
    pump(0.2);
}

/* ── The action look ────────────────────────────────────────────────────── */

/*
 * draw_layout — lay a document out at `width` points and draw it the way
 * the note view does: a white page, then on_doc_layout_draw into a FLIPPED
 * context, one pixel to the point.
 *
 * Inputs:
 *   doc   — the document; the caller keeps it
 *   width — the view width, points
 *   out   — receives the layout (the caller frees it: the caret boxes are
 *           read from it after the drawing)
 *
 * Output: the bitmap, its row 0 the top of the content.
 */
static NSBitmapImageRep *
draw_layout(OnDocument *doc, double width, OnDocLayout **out)
{
    OnDocLayout *L = on_doc_layout_new(doc, on_look_font_size);
    on_doc_layout_set_width(L, width);
    OnDocLayoutStyle style = { .title_line = true };
    on_doc_layout_set_style(L, &style);
    double h = on_doc_layout_height(L);
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL
                      pixelsWide:(NSInteger)ceil(width)
                      pixelsHigh:(NSInteger)ceil(h)
                   bitsPerSample:8
                 samplesPerPixel:4
                        hasAlpha:YES
                        isPlanar:NO
                  colorSpaceName:NSDeviceRGBColorSpace
                     bytesPerRow:0
                    bitsPerPixel:0];
    NSGraphicsContext *gc =
        [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    CGContextRef ctx = gc.CGContext;
    CGContextSetRGBFillColor(ctx, 1.0, 1.0, 1.0, 1.0);
    CGContextFillRect(ctx, CGRectMake(0, 0, width, h));
    CGContextTranslateCTM(ctx, 0, h);        /* y down, as a flipped view   */
    CGContextScaleCTM(ctx, 1.0, -1.0);
    OnDocPaint paint = { .clip = { 0, 0, width, h } };
    on_doc_layout_draw(L, ctx, &paint);
    CGContextFlush(ctx);
    *out = L;
    return rep;
}

/*
 * glyph_box — the box the character at bytes [off, next) of a text block
 * fills, taken from the caret boxes on either side of it.
 *
 * Inputs:
 *   L           — the layout
 *   block       — the block
 *   off, next   — the character's byte span
 *
 * Output: that box, in content coordinates.
 */
static on_rect_t
glyph_box(OnDocLayout *L, guint block, gsize off, gsize next)
{
    on_rect_t a, b;
    on_doc_layout_caret_rect(L, (OnPos){ block, -1, off }, &a);
    on_doc_layout_caret_rect(L, (OnPos){ block, -1, next }, &b);
    return (on_rect_t){ a.x, a.y, b.x - a.x, a.h };
}

/*
 * ink_color — the colour of the darkest pixel inside `box`: the core of
 * whatever glyph was drawn there.
 *
 * Inputs:
 *   rep — the bitmap
 *   box — where to look, in content coordinates (= pixels here)
 *
 * Output: that colour in sRGB; white when the box holds no ink.
 */
static NSColor *
ink_color(NSBitmapImageRep *rep, on_rect_t box)
{
    NSColor *darkest = NSColor.whiteColor;
    CGFloat  least   = 3.0;          /* its r + g + b                       */
    NSInteger x0 = MAX((NSInteger)floor(box.x), 0);
    NSInteger x1 = MIN((NSInteger)ceil(box.x + box.w), rep.pixelsWide);
    NSInteger y0 = MAX((NSInteger)floor(box.y), 0);
    NSInteger y1 = MIN((NSInteger)ceil(box.y + box.h), rep.pixelsHigh);
    for (NSInteger y = y0; y < y1; y++) {
        for (NSInteger x = x0; x < x1; x++) {
            NSColor *c = [[rep colorAtX:x y:y]
                          colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
            CGFloat sum = c.redComponent + c.greenComponent + c.blueComponent;
            if (sum < least) { least = sum; darkest = c; }
        }
    }
    return darkest;
}

/* is_ink — darker than the page: a glyph was drawn here at all.            */
static BOOL
is_ink(NSColor *c)
{
    return c.redComponent + c.greenComponent + c.blueComponent < 2.4;
}

/* in_action_color — drawn in the action colour (blue) rather than the text
 * colour (black in the light appearance).                                  */
static BOOL
in_action_color(NSColor *c)
{
    return c.blueComponent - c.redComponent > 0.15;
}

/*
 * test_action_colour — the action look covers the item and nothing else:
 * from the '!' to the LAST character of the line, with the words before a
 * mid-line '!' left in the text colour.  Drawn and sampled rather than
 * eyeballed, because the colour range is arithmetic on byte offsets: a '!'
 * past the line's start once cut the blue short by as many characters as
 * stood before it, which left the last character of a tab-indented item
 * black.
 */
static void
test_action_colour(void)
{
    OnDocument *doc = on_document_from_text(
        "Colour note\n\t! Call the vet\nasked Ann !send the quote");
    OnDocLayout      *L   = NULL;
    NSBitmapImageRep *rep = draw_layout(doc, 400.0, &L);

    /* "\t! Call the vet": the '!' is byte 1, the last 't' byte 14.         */
    NSColor *bang = ink_color(rep, glyph_box(L, 1, 1, 2));
    NSColor *last = ink_color(rep, glyph_box(L, 1, 14, 15));
    /* "asked Ann !send the quote": 'a' is byte 0, the last 'e' byte 24.    */
    NSColor *before = ink_color(rep, glyph_box(L, 2, 0, 1));
    NSColor *tail   = ink_color(rep, glyph_box(L, 2, 24, 25));

    check(is_ink(bang) && in_action_color(bang),
          "the action look starts at the '!' of a tab-indented item");
    check(is_ink(last) && in_action_color(last),
          "and reaches the last character of its line");
    check(is_ink(before) && !in_action_color(before),
          "the words before a mid-line '!' keep the text colour");
    check(is_ink(tail) && in_action_color(tail),
          "and that item is blue to the end of its line");

    on_doc_layout_free(L);
    on_document_free(doc);
}

/* ── Layout speed ───────────────────────────────────────────────────────── */

/*
 * The layout, relayed the document's changes as the note view relays them
 * (note_view.m OBSERVER), so a keystroke here costs what one costs there.
 */
static void
speed_block_changed(OnDocument *doc, guint i, gpointer data)
{
    (void)doc;
    on_doc_layout_block_changed(data, i);
}

static void
speed_blocks_inserted(OnDocument *doc, guint i, guint n, gpointer data)
{
    (void)doc;
    on_doc_layout_blocks_inserted(data, i, n);
}

static void
speed_blocks_removed(OnDocument *doc, guint i, guint n, gpointer data)
{
    (void)doc;
    on_doc_layout_blocks_removed(data, i, n);
}

static const OnDocumentObserver SPEED_OBSERVER = {
    .block_changed   = speed_block_changed,
    .blocks_inserted = speed_blocks_inserted,
    .blocks_removed  = speed_blocks_removed,
};

/*
 * now_ms — a monotonic clock in milliseconds, for timing a stretch of work.
 *
 * Output: milliseconds since an arbitrary origin.
 */
static double
now_ms(void)
{
    return (double)clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1e6;
}

/* The speed note's shape: a tag line and a title, then this many groups of
 * a wrapping paragraph, two bullets and two numbered items, then a code
 * run of this many lines, then a four-by-three table.                     */
#define SPEED_GROUPS     100
#define SPEED_CODE_LINES 200
#define SPEED_WIDTH      600.0
#define SPEED_SCREEN_H   800.0
#define SPEED_KEYS       100

/*
 * speed_document — a long note of every text kind, the shape a note that
 * has been typed into for a year takes: SPEED_GROUPS × (a paragraph that
 * wraps twice at SPEED_WIDTH, two bullets, two numbered items), then a
 * code run of SPEED_CODE_LINES lines.
 *
 * Output: the document (on_document_free it).
 */
static OnDocument *
speed_document(void)
{
    GString *text = g_string_new("#speed\nA long note\n");
    for (int g = 0; g < SPEED_GROUPS; g++) {
        g_string_append_printf(text, "Paragraph %d: the quick brown fox jumps over the lazy dog, "
                               "again and again, until the line has wrapped twice at six hundred "
                               "points of width.\n", g);
        g_string_append(text, "a bullet\nanother bullet\nfirst item\nsecond item\n");
    }
    for (int k = 0; k < SPEED_CODE_LINES; k++)
        g_string_append_printf(text, "    code_line(%d);\n", k);
    OnDocument *doc = on_document_from_text(text->str);
    g_string_free(text, TRUE);
    on_document_set_kind(doc, 0, ON_BLOCK_TAGS);
    for (int g = 0; g < SPEED_GROUPS; g++) {
        guint at = 2 + (guint)g * 5;
        on_document_set_kind(doc, at + 1, ON_BLOCK_BULLET);
        on_document_set_kind(doc, at + 2, ON_BLOCK_BULLET);
        on_document_set_kind(doc, at + 3, ON_BLOCK_NUMBER);
        on_document_set_kind(doc, at + 4, ON_BLOCK_NUMBER);
    }
    for (int k = 0; k < SPEED_CODE_LINES; k++)
        on_document_set_kind(doc, 2 + SPEED_GROUPS * 5 + (guint)k, ON_BLOCK_CODE);
    on_document_clear_undo(doc);
    return doc;
}

/*
 * speed_keystrokes — type SPEED_KEYS characters at the end of a block, the
 * layout brought up to date after each as the note view does after an edit
 * (its height is asked for), and time them.
 *
 * Inputs:
 *   doc   — the document
 *   L     — its layout
 *   block — the block typed into
 *
 * Output: milliseconds per keystroke.
 */
static double
speed_keystrokes(OnDocument *doc, OnDocLayout *L, guint block)
{
    on_doc_layout_height(L);
    double t0 = now_ms();
    for (int k = 0; k < SPEED_KEYS; k++) {
        gsize end = on_document_block(doc, block)->text->text->len;
        on_document_insert_text(doc, (OnPos){ block, -1, end }, "x", 1, 0);
        on_doc_layout_height(L);
    }
    return (now_ms() - t0) / SPEED_KEYS;
}

/*
 * speed_frames — draw one screen of the note, SPEED_SCREEN_H points from
 * y, into a bitmap, ten times over, and time a frame.
 *
 * Inputs:
 *   L — the layout
 *   y — the top of the screen, content coordinates
 *
 * Output: milliseconds per frame.
 */
static double
speed_frames(OnDocLayout *L, double y)
{
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL pixelsWide:(NSInteger)SPEED_WIDTH
                      pixelsHigh:(NSInteger)SPEED_SCREEN_H bitsPerSample:8 samplesPerPixel:4
                        hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace
                     bytesPerRow:0 bitsPerPixel:0];
    CGContextRef ctx = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep].CGContext;
    CGContextTranslateCTM(ctx, 0, SPEED_SCREEN_H);
    CGContextScaleCTM(ctx, 1.0, -1.0);
    CGContextTranslateCTM(ctx, 0, -y);
    OnDocPaint paint = { .clip = { 0, y, SPEED_WIDTH, SPEED_SCREEN_H },
                         .caret_visible = true, .caret = { 2, -1, 0 } };
    on_doc_layout_draw(L, ctx, &paint);          /* the first frame decodes and caches */
    double t0 = now_ms();
    for (int k = 0; k < 10; k++) on_doc_layout_draw(L, ctx, &paint);
    return (now_ms() - t0) / 10.0;
}

/*
 * test_layout_speed — what the editor's hot paths cost on a long note, in
 * numbers rather than by feel: the first layout, a keystroke in a
 * paragraph among lists, a keystroke in a long code run, and a frame of
 * the list-heavy top and of the code run.  The numbers are printed for the
 * record; the checks are ceilings an order of magnitude above what the
 * paths cost, so that only a regression of kind — a keystroke laying the
 * whole note out again, a frame typesetting what it could have kept —
 * fails them, not a busy machine.
 */
static void
test_layout_speed(void)
{
  @autoreleasepool {                   /* the frames' bitmaps go with the test */
    OnDocument  *doc = speed_document();
    OnDocLayout *L   = on_doc_layout_new(doc, on_look_font_size);
    on_document_set_observer(doc, &SPEED_OBSERVER, L);
    on_doc_layout_set_width(L, SPEED_WIDTH);
    OnDocLayoutStyle style = { .title_line = true, .code_numbers = true, .code_copy = true };
    on_doc_layout_set_style(L, &style);
    guint n = on_document_n_blocks(doc);

    double t0   = now_ms();
    double h    = on_doc_layout_height(L);
    double cold = now_ms() - t0;
    double para = speed_keystrokes(doc, L, 2 + (SPEED_GROUPS / 2) * 5);
    double code = speed_keystrokes(doc, L, 2 + SPEED_GROUPS * 5 + SPEED_CODE_LINES / 2);
    on_rect_t code_top;
    on_doc_layout_caret_rect(L, (OnPos){ 2 + SPEED_GROUPS * 5, -1, 0 }, &code_top);
    double top_frame  = speed_frames(L, 0.0);
    double code_frame = speed_frames(L, code_top.y - 10.0);
    printf("     layout speed: %u blocks, %.0f pt tall; first layout %.1f ms; a keystroke "
           "%.3f ms (paragraph) %.3f ms (code); a frame %.2f ms (lists) %.2f ms (code)\n",
           n, h, cold, para, code, top_frame, code_frame);
    check(cold < 500.0, "the first layout of a long note takes well under half a second");
    check(para < 5.0 && code < 5.0, "a keystroke lays out the blocks it touched, not the note");
    check(top_frame < 50.0 && code_frame < 50.0, "a frame draws a screen of lists or code without typesetting it anew");

    /* What a keystroke repaints: its own block, unless the block's height
     * or kind changed, when it is everything from there down.             */
    double y0, y1, b0, b1;
    guint  bullet = 3;               /* the first group's first bullet      */
    on_doc_layout_take_damage(L, &y0, &y1);
    on_document_insert_text(doc, (OnPos){ bullet, -1, 0 }, "x", 1, 0);
    bool damaged = on_doc_layout_take_damage(L, &y0, &y1);
    on_doc_layout_block_band(L, bullet, bullet, &b0, &b1);
    check(damaged && y0 == b0 && y1 == b1, "a keystroke repaints its own line's band, not the screen");
    check(!on_doc_layout_take_damage(L, &y0, &y1), "and nothing more once that is repainted");
    on_document_set_kind(doc, bullet, ON_BLOCK_NUMBER);
    damaged = on_doc_layout_take_damage(L, &y0, &y1);
    check(damaged && y0 <= b0 && isinf(y1), "a new kind repaints from that line down: the numbers below follow it");

    on_document_set_observer(doc, NULL, NULL);
    on_doc_layout_free(L);
    on_document_free(doc);
  }
}

/*
 * test_accessibility — VoiceOver sees a note as a text area holding its
 * text, with the selection where the editor has it.
 */
static void
test_accessibility(void)
{
    gint64 note_id = new_note("Access note\nsome body text");
    @autoreleasepool {
        on_editor_window_open(&app, note_id, NotesEditorRevealNone, 0, nil);
        pump(0.3);
        NotesNoteView *view = (NotesNoteView *)find_view(editor_window_titled(@"Access note").contentView,
                                                         NotesNoteView.class, Nil);
        check(view.isAccessibilityElement && [view.accessibilityRole isEqualToString:NSAccessibilityTextAreaRole] &&
              [view.accessibilityValue isEqual:@"\nAccess note\nsome body text"],
              "the note view is a text area holding the note's text, its tag line first");
        on_note_view_find(view, @"body");
        check([view.accessibilitySelectedText isEqualToString:@"body"] &&
              view.accessibilitySelectedTextRange.location == strlen("\nAccess note\nsome ") &&
              view.accessibilityInsertionPointLineNumber == (NSInteger)text_line(1),
              "and reports the selection and the caret's line");
        on_editor_close_all();
    }
    pump(0.2);
}

/*
 * test_inline_image — an image inside a line of text (older notes have
 * them) is laid out in the line and can be opened by a click.
 */
static void
test_inline_image(void)
{
    gint64      note_id = new_note("Inline image\nbefore ");
    NSData     *png     = [NSData dataWithContentsOfURL:sample_image_url()];
    GBytes     *bytes   = g_bytes_new(png.bytes, png.length);
    OnDocument *doc     = on_note_document_load(app.db, note_id);
    OnText     *line    = on_document_block(doc, text_line(1))->text;
    on_text_append(line, ON_OBJ_CHAR, strlen(ON_OBJ_CHAR), 0);
    on_text_add_image(line, strlen("before "), bytes, 0);
    on_text_append(line, " after", strlen(" after"), 0);
    on_note_document_save(app.db, note_id, doc, TRUE, NULL);
    on_document_free(doc);
    g_bytes_unref(bytes);

    @autoreleasepool {
        on_editor_window_open(&app, note_id, NotesEditorRevealNone, 0, nil);
        pump(0.3);
        NSWindow      *window = editor_window_titled(@"Inline image");
        NotesNoteView *view   = (NotesNoteView *)find_view(window.contentView, NotesNoteView.class, Nil);
        check(view.frame.size.height > on_look_image_thumb_h,
              "an inline image takes its thumbnail's room in the line");
        check(save_snapshots(window, @"inline-image"), "inline image snapshots written");
        const OnInlineObject *shown = &g_array_index(
            on_document_block(on_note_view_document(view), text_line(1))->text->objects, OnInlineObject, 0);
        int src_w = 0;
        on_image_probe_size(png.bytes, png.length, &src_w, NULL);
        check(shown->pixels != NULL && (int)CGImageGetWidth(shown->pixels) < src_w,
              "the editor decodes an image at the size it is drawn, not the file's");
        __block NSInteger opened = -1;
        void (^handler)(NSInteger) = view.image_activated_handler;
        view.image_activated_handler = ^(NSInteger ordinal) { opened = ordinal; };
        for (CGFloat x = 40; x < 400 && opened < 0; x += 20)
            on_note_view_feed_click(view, x, 120, 1, 0, NO);
        view.image_activated_handler = handler;
        int iw = 0, ih = 0;
        check(opened == 0 && on_note_view_image_size(view, 0, &iw, &ih) && on_note_view_image_png(view, 0) != NULL &&
              on_note_view_image_reveal(view, 0) && on_note_view_caret(view).offset == strlen("before "),
              "a click on it opens it, and every image call finds it as image 0");

        /* A pasted TIFF image (what most apps put on the pasteboard) is
         * stored as PNG, the one format a note keeps. */
        view.pasteboard = [NSPasteboard pasteboardWithUniqueName];
        NSImage *picture = [[NSImage alloc] initWithData:png];
        [view.pasteboard clearContents];
        [view.pasteboard setData:picture.TIFFRepresentation forType:NSPasteboardTypeTIFF];
        on_note_view_feed_key(view, on_key_character, 'v', on_mod_command);
        OnDocument *pasted = on_note_view_document(view);
        BOOL png_block = NO;
        for (guint i = 0; i < on_document_n_blocks(pasted); i++) {
            const OnBlock *pb = on_document_block(pasted, i);
            if (pb->kind != ON_BLOCK_IMAGE) continue;
            gsize n;
            const guint8 *d = g_bytes_get_data(pb->png, &n);
            png_block = n > 8 && memcmp(d, "\x89PNG", 4) == 0;
        }
        check(png_block, "a pasted TIFF image is stored as PNG");
        [view.pasteboard releaseGlobally];
        on_editor_close_notes(&note_id, 1);
    }
    pump(0.2);
}

/*
 * count_blocks — how many blocks of a kind a document has.
 *
 * Inputs:
 *   doc  — the document
 *   kind — the kind
 *
 * Output: the count.
 */
static guint
count_blocks(const OnDocument *doc, OnBlockKind kind)
{
    guint n = 0;
    for (guint i = 0; i < on_document_n_blocks(doc); i++)
        if (on_document_block(doc, i)->kind == kind) n++;
    return n;
}

/*
 * file_rows — how many note_file rows a note owns.
 *
 * Inputs:
 *   note_id — the note
 *
 * Output: the count.
 */
static int
file_rows(gint64 note_id)
{
    sqlite3_stmt *st = NULL;
    int n = -1;
    if (sqlite3_prepare_v2(app.db->handle, "SELECT COUNT(*) FROM note_file WHERE note_id = ?",
                           -1, &st, NULL) == SQLITE_OK) {
        sqlite3_bind_int64(st, 1, note_id);
        if (sqlite3_step(st) == SQLITE_ROW) n = sqlite3_column_int(st, 0);
    }
    sqlite3_finalize(st);
    return n;
}

/*
 * count_tiles — how many attached files (inline tiles) a document holds.
 *
 * Inputs:
 *   doc — the document
 *
 * Output: the count.
 */
static guint
count_tiles(const OnDocument *doc)
{
    guint n = 0;
    for (guint i = 0; i < on_document_n_blocks(doc); i++) {
        const OnText *t = on_document_block(doc, i)->text;
        for (guint k = 0; t != NULL && k < t->objects->len; k++)
            if (g_array_index(t->objects, OnInlineObject, k).kind == ON_OBJECT_FILE) n++;
    }
    return n;
}

/*
 * select_file_tile — click down the left of a note until an attached file's
 * tile is selected.
 *
 * Inputs:
 *   view — the note view
 */
static void
select_file_tile(NotesNoteView *view)
{
    OnDocument *doc = on_note_view_document(view);
    for (CGFloat y = 30; y < view.frame.size.height; y += 6) {
        on_note_view_feed_click(view, 24 + on_look_file_tile_w / 2, y, 1, 0, NO);
        OnPos at = on_note_view_caret(view);
        const OnText *t = on_document_block(doc, at.block)->text;
        for (guint k = 0; t != NULL && at.offset >= ON_OBJ_CHAR_LEN && k < t->objects->len; k++)
            if (g_array_index(t->objects, OnInlineObject, k).offset == at.offset - ON_OBJ_CHAR_LEN)
                return;
    }
}

/*
 * test_file_attachment — an attached file is a tile in the note (icon, name
 * under it) whose bytes are a note_file row: a click selects it, Copy puts
 * it on the pasteboard as a note fragment AND as a real file, Paste gives
 * the note a row of its own, and a pasted or dropped file becomes a tile —
 * unless it is a picture, which becomes an image.  Deleting a tile (and
 * closing the editor, which ends the undo history) deletes its row.
 */
static void
test_file_attachment(void)
{
    gint64      note_id = new_note("Attachment note\nbody");
    const char  payload[] = "attached \x00 bytes";
    NSString   *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"notes-attach-test"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES
                                             attributes:nil error:NULL];
    NSString   *pdf = [dir stringByAppendingPathComponent:@"report.pdf"];
    [[NSData dataWithBytes:payload length:sizeof payload] writeToFile:pdf atomically:YES];
    gint64      row = on_db_note_file_add(app.db, note_id, pdf.fileSystemRepresentation, "report.pdf");
    OnDocument *doc  = on_note_document_load(app.db, note_id);
    OnText     *line = on_document_block(doc, text_line(1))->text;
    on_text_insert(line, 0, ON_OBJ_CHAR, ON_OBJ_CHAR_LEN, 0);
    on_text_add_file(line, 0, row, "report.pdf");
    on_note_document_save(app.db, note_id, doc, TRUE, NULL);
    on_document_free(doc);
    check(row > 0 && file_rows(note_id) == 1, "the file is a row of the note");

    @autoreleasepool {
        on_editor_window_open(&app, note_id, NotesEditorRevealNone, 0, nil);
        pump(0.3);
        NSWindow      *window = editor_window_titled(@"Attachment note");
        NotesNoteView *view   = (NotesNoteView *)find_view(window.contentView, NotesNoteView.class, Nil);
        check(view.frame.size.height > on_look_file_icon,
              "an attached file takes its icon's room");
        check(save_snapshots(window, @"file-attachment"), "attachment snapshots written");

        /* The tile starts the body line: select it with a click. */
        OnDocument *shown = on_note_view_document(view);
        select_file_tile(view);
        check(on_note_view_caret(view).block == text_line(1) &&
              on_note_view_caret(view).offset == ON_OBJ_CHAR_LEN &&
              [on_note_view_selected_text(view) isEqual:@"report.pdf"],
              "a click on the tile selects it");

        /* Copy: the note fragment and a real file with the same bytes. */
        view.pasteboard = [NSPasteboard pasteboardWithUniqueName];
        on_note_view_feed_key(view, on_key_character, 'c', on_mod_command);
        NSArray<NSURL *> *urls = [view.pasteboard readObjectsForClasses:@[NSURL.class]
                                  options:@{ NSPasteboardURLReadingFileURLsOnlyKey: @YES }];
        NSData *copied = urls.count == 1 ? [NSData dataWithContentsOfURL:urls[0]] : nil;
        check(urls.count == 1 && [urls[0].lastPathComponent isEqual:@"report.pdf"] &&
              copied.length == sizeof payload && memcmp(copied.bytes, payload, sizeof payload) == 0 &&
              [view.pasteboard dataForType:on_pasteboard_type_fragment] != nil,
              "Copy puts the file on the pasteboard, name and bytes intact, beside the note fragment");

        /* Paste of our own copy: from the fragment, a row of its own (the
         * caret goes into the title first: a paste over the selected tile
         * would replace it). */
        on_note_view_feed_click(view, 300, 36, 1, 0, NO);   /* the title, under the tag line */
        on_note_view_feed_key(view, on_key_character, 'v', on_mod_command);
        check(count_tiles(shown) == 2 && file_rows(note_id) == 2,
              "Paste brings the attachment back, with a row of its own");

        /* Paste of files alone (what the Finder offers): a text file is a
         * tile, a picture is an image block. */
        NSURL *text = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:@"notes-test.txt"]];
        NSURL *text2 = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:@"notes-test-2.txt"]];
        [@"plain" writeToURL:text atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        [@"plain too" writeToURL:text2 atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        [view.pasteboard clearContents];
        [view.pasteboard writeObjects:@[text, text2, sample_image_url().absoluteURL]];
        guint images_before = count_blocks(shown, ON_BLOCK_IMAGE);
        on_note_view_feed_key(view, on_key_character, 'v', on_mod_command);
        check(count_tiles(shown) == 4 && file_rows(note_id) == 4 &&
              count_blocks(shown, ON_BLOCK_IMAGE) == images_before + 1,
              "pasted text files become tiles with rows, a pasted picture an image");
        BOOL side_by_side = NO;          /* two tiles next to each other in one line */
        for (guint i = 0; i < on_document_n_blocks(shown); i++) {
            const OnText *t = on_document_block(shown, i)->text;
            for (guint k = 1; t != NULL && k < t->objects->len; k++)
                if (g_array_index(t->objects, OnInlineObject, k).offset ==
                    g_array_index(t->objects, OnInlineObject, k - 1).offset + ON_OBJ_CHAR_LEN)
                    side_by_side = YES;
        }
        check(side_by_side, "files pasted together sit side by side in the line");

        /* Delete a tile: its row goes when the editor closes (until then an
         * undo could bring the tile back). */
        select_file_tile(view);
        on_note_view_feed_key(view, on_key_backspace, 0, 0);
        check(count_tiles(shown) == 3, "Delete removes the selected tile");
        on_note_view_feed_key(view, on_key_character, 'z', on_mod_command);
        check(count_tiles(shown) == 4, "and undo brings it back");
        select_file_tile(view);
        on_note_view_feed_key(view, on_key_backspace, 0, 0);

        [view.pasteboard releaseGlobally];
        on_editor_close_notes(&note_id, 1);
    }
    pump(0.2);
    OnDocument *saved = on_note_document_load(app.db, note_id);
    check(saved != NULL && count_tiles(saved) == 3, "attachments round-trip through the blob");
    check(saved != NULL &&
          file_rows(note_id) == 3 + (int)count_blocks(saved, ON_BLOCK_IMAGE),
          "closing the editor leaves a row for each tile and each picture that is left, "
          "and none for the deleted tile");
    on_document_free(saved);
    on_db_notes_delete(app.db, &note_id, 1);
    check(file_rows(note_id) == 0, "deleting the note deletes the rest");
    [NSFileManager.defaultManager removeItemAtPath:dir error:NULL];
    pump(0.2);
}

/*
 * test_drop_last_line — a file dropped on the note lands at the drop point;
 * with "Always put dropped files on the last line" on, it lands at the end
 * of the last line wherever it was dropped.
 */
static void
test_drop_last_line(void)
{
    gint64    note_id = new_note("Drop note\nfirst\nlast");
    NSString *dir  = [NSTemporaryDirectory() stringByAppendingPathComponent:@"notes-drop-test"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES
                                             attributes:nil error:NULL];
    NSURL *file = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:@"dropped.txt"]];
    [@"dropped" writeToURL:file atomically:YES encoding:NSUTF8StringEncoding error:NULL];

    @autoreleasepool {
        on_editor_window_open(&app, note_id, NotesEditorRevealNone, 0, nil);
        pump(0.3);
        NSWindow      *window = editor_window_titled(@"Drop note");
        NotesNoteView *view   = (NotesNoteView *)find_view(window.contentView, NotesNoteView.class, Nil);
        OnDocument    *doc    = on_note_view_document(view);
        guint          last   = on_document_n_blocks(doc) - 1;

        check(!app.drop_files_last_line, "dropped files go where they are dropped by default");
        on_note_view_drop_files(view, @[file], NSMakePoint(300, 36));    /* the title line */
        check(on_document_block(doc, text_line(0))->text->objects->len == 1 &&
              on_document_block(doc, last)->text->objects->len == 0,
              "a drop lands on the line it was dropped on");

        app.drop_files_last_line = TRUE;
        on_note_view_drop_files(view, @[file], NSMakePoint(300, 36));
        const OnText *end = on_document_block(doc, last)->text;
        check(on_document_block(doc, text_line(0))->text->objects->len == 1 && end->objects->len == 1 &&
              g_array_index(end->objects, OnInlineObject, 0).offset == end->text->len - ON_OBJ_CHAR_LEN,
              "with the setting on, it lands at the end of the last line");
        app.drop_files_last_line = FALSE;
        on_editor_close_notes(&note_id, 1);
    }
    pump(0.2);
    on_db_notes_delete(app.db, &note_id, 1);
    [NSFileManager.defaultManager removeItemAtPath:dir error:NULL];
}

/*
 * mouse_moved — a synthetic mouse-moved event at a point of a view.
 *
 * Inputs:
 *   view — the view
 *   pt   — the point, in the view's coordinates
 *
 * Output: the event.
 */
static NSEvent *
mouse_moved(NSView *view, NSPoint pt)
{
    return [NSEvent mouseEventWithType:NSEventTypeMouseMoved
                              location:[view convertPoint:pt toView:nil] modifierFlags:0
                             timestamp:0 windowNumber:view.window.windowNumber context:nil
                           eventNumber:0 clickCount:0 pressure:0];
}

/*
 * test_pointer — the pointer is a pointing hand over a task's box and an
 * I-beam over text.
 */
static void
test_pointer(void)
{
    gint64      note_id = new_note("Pointer note\nbuy milk");
    OnDocument *doc     = on_note_document_load(app.db, note_id);
    on_document_set_kind(doc, text_line(1), ON_BLOCK_CHECK);
    on_note_document_save(app.db, note_id, doc, TRUE, NULL);
    on_document_free(doc);
    @autoreleasepool {
        on_editor_window_open(&app, note_id, NotesEditorRevealNone, 0, nil);
        pump(0.3);
        NSWindow      *window = editor_window_titled(@"Pointer note");
        NotesNoteView *view   = (NotesNoteView *)find_view(window.contentView, NotesNoteView.class, Nil);
        [view mouseMoved:mouse_moved(view, NSMakePoint(33, 60))];  /* under the tag line and title */
        NSCursor *over_box = NSCursor.currentCursor;
        [view mouseMoved:mouse_moved(view, NSMakePoint(120, 60))];
        NSCursor *over_text = NSCursor.currentCursor;
        check(over_box == NSCursor.pointingHandCursor && over_text == NSCursor.IBeamCursor,
              "the pointer is a hand over a task's box and an I-beam over text");
        on_editor_close_notes(&note_id, 1);
    }
    pump(0.2);
}

/*
 * test_tag_suggestions — a typed '#' lists every known tag at once, each
 * as its #word (Tasks' "al fresco" is AlFresco); a space straight after
 * the '#' closes the list and leaves a plain '#'.  Typing "#al" lists the
 * tags that start so, under the caret; Down and Return choose one, which
 * becomes a tag and moves to the tag line.  On the tag line a word gets
 * its '#' as it is typed and only tags can be typed; its 🏷️ is drawn, so
 * the caret stops after it and Backspace there takes nothing; Return goes
 * to the title.  A new tag ended with a space in a sentence moves up too, the
 * sentence closing up.
 */
static void
test_tag_suggestions(void)
{
    gint64 tagged = new_note("Tagged note\nbody");
    GList *tags = g_list_append(g_list_append(g_list_append(NULL, g_strdup("alpha")),
                                              g_strdup("alpine")), g_strdup("al fresco"));
    on_db_note_set_text_tags(app.db, tagged, tags);
    g_list_free_full(tags, g_free);
    gint64 note_id = new_note("Tag typing\n");
    @autoreleasepool {
        on_editor_window_open(&app, note_id, NotesEditorRevealNone, 0, nil);
        pump(0.3);
        NSWindow      *window = editor_window_titled(@"Tag typing");
        NotesNoteView *view   = (NotesNoteView *)find_view(window.contentView, NotesNoteView.class, Nil);
        on_note_view_feed_text(view, "#");
        NSWindow *list    = window.childWindows.firstObject;
        BOOL      as_word = NO;      /* "al fresco" offered as AlFresco     */
        for (NSView *v in list.contentView.subviews)
            as_word = as_word || ([v isKindOfClass:NSButton.class] &&
                                  [((NSButton *)v).title isEqualToString:@"#AlFresco"]);
        check(list.visible && as_word,
              "a typed # opens the list at once, a tag of several words as its #word");
        on_note_view_feed_text(view, " ");
        const OnBlock *b = on_document_block(on_note_view_document(view), text_line(1));
        check(!list.visible && strcmp(b->text->text->str, "# ") == 0 &&
              !(on_text_flags_at(b->text, 0) & ON_FMT_TAG),
              "a space straight after the # closes the list and leaves a plain #");
        on_note_view_feed_key(view, on_key_backspace, 0, 0);
        on_note_view_feed_key(view, on_key_backspace, 0, 0);

        on_note_view_feed_text(view, "#al");
        NSUInteger rows = 0;
        for (NSView *v in list.contentView.subviews) rows += [v isKindOfClass:NSButton.class];
        check(list.visible && rows == 3, "typing #al lists the three known tags starting with al");
        on_note_view_feed_key(view, on_key_down, 0, 0);
        on_note_view_feed_key(view, on_key_return, 0, 0);
        OnDocument    *doc  = on_note_view_document(view);
        const OnBlock *tags = on_document_block(doc, 0);
        b = on_document_block(doc, text_line(1));
        check(!list.visible && strcmp(tags->text->text->str, "#alpha") == 0 &&
              (on_text_flags_at(tags->text, 1) & ON_FMT_TAG) && b->text->text->len == 0 &&
              on_note_view_caret(view).block == text_line(1) && on_note_view_caret(view).offset == 0,
              "Down and Return choose #alpha, styled as a tag, and move it to the tag line");

        for (int i = 0; i < 3 && on_note_view_caret(view).block != 0; i++)
            on_note_view_feed_key(view, on_key_up, 0, 0);
        on_note_view_feed_key(view, on_key_end, 0, 0);
        on_note_view_feed_text(view, " be.ta ");
        check(on_note_view_caret(view).block == 0 &&
              strcmp(tags->text->text->str, "#alpha #beta ") == 0 &&
              (on_text_flags_at(tags->text, strlen("#alpha #")) & ON_FMT_TAG),
              "on the tag line a word gets its # and only tags are typed");
        on_note_view_feed_key(view, on_key_home, 0, 0);
        on_note_view_feed_key(view, on_key_backspace, 0, 0);
        on_note_view_feed_key(view, on_key_left, 0, 0);
        check(on_note_view_caret(view).block == 0 && on_note_view_caret(view).offset == 0 &&
              strcmp(tags->text->text->str, "#alpha #beta ") == 0,
              "the tag line's mark is drawn, not text: the caret stops after it, Backspace takes nothing");
        on_note_view_feed_key(view, on_key_return, 0, 0);
        check(on_note_view_caret(view).block == text_line(0) && on_document_n_blocks(doc) == 3,
              "Return on the tag line goes to the title");

        on_note_view_feed_key(view, on_key_down, 0, 0);
        on_note_view_feed_text(view, "met #gamma today");
        b = on_document_block(doc, text_line(1));
        check(strcmp(b->text->text->str, "met today") == 0 &&
              strcmp(tags->text->text->str, "#alpha #beta #gamma") == 0,
              "a new tag ended with a space moves to the tag line, the sentence closing up");
        on_editor_close_notes(&note_id, 1);
    }
    pump(0.2);
}

/*
 * view_with_identifier — a view in a view tree, by its identifier.
 *
 * Inputs:
 *   root       — where to look
 *   identifier — the identifier
 *
 * Output: the view, or nil.
 */
static NSView *
view_with_identifier(NSView *root, NSString *identifier)
{
    if ([root.identifier isEqualToString:identifier]) return root;
    for (NSView *sub in root.subviews) {
        NSView *found = view_with_identifier(sub, identifier);
        if (found) return found;
    }
    return nil;
}

/*
 * button_titled — a button in a view tree, by its title.
 *
 * Inputs:
 *   root  — where to look
 *   title — the title
 *
 * Output: the button, or nil.
 */
static NSButton *
button_titled(NSView *root, NSString *title)
{
    if ([root isKindOfClass:NSButton.class] && [((NSButton *)root).title isEqualToString:title])
        return (NSButton *)root;
    for (NSView *sub in root.subviews) {
        NSButton *found = button_titled(sub, title);
        if (found) return found;
    }
    return nil;
}

/*
 * note_has_tag — does a note carry a tag of this name?
 *
 * Inputs:
 *   note_id — the note
 *   name    — the tag's name (exact spelling)
 *
 * Output: YES when it does.
 */
static BOOL
note_has_tag(gint64 note_id, const char *name)
{
    BOOL   found = NO;
    GList *tags  = on_db_note_tags(app.db, note_id);
    for (GList *l = tags; l != NULL; l = l->next) {
        found = found || strcmp(((const OnTag *)l->data)->name, name) == 0;
    }
    on_db_tag_list_free(tags);
    return found;
}

/*
 * test_editor_tags — the editor has no Tags strip: a note's tags are the
 * #tags on its tag line, which the status bar lists too.  A tag given in
 * the library (a drop on a tag's row) while the note is open goes on the
 * open editor's tag line, as a #word ("Added one" is #AddedOne), and is
 * saved.  New Note in a tag's view gives the note no tag: an empty tag
 * line (the caret on it), an empty title line and an empty body line.
 *
 * Inputs:
 *   lib — the library (its window on screen)
 */
static void
test_editor_tags(NotesLibrary *lib)
{
    gint64 note = new_note_tagged("FieldTag", "Editor tags\nbody");
    @autoreleasepool {
        on_editor_window_open(&app, note, NotesEditorRevealNone, 0, nil);
        pump(0.3);
        NSWindow *window = editor_window_titled(@"Editor tags");
        check(view_with_identifier(window.contentView, @"note-tags") == nil &&
              find_view(window.contentView, NSTokenField.class, Nil) == nil,
              "the editor has no Tags strip");
        check(label_with_text(window.contentView, @"#FieldTag") != nil,
              "the status bar shows the note's #tags");
        check(save_snapshots(window, @"editor-tags"), "editor tags snapshots written, light and dark");

        check(on_library_tag_notes(lib, @[@(note)], @"Added one"), "a drop on a tag tags the open note");
        pump(0.2);
        NotesNoteView *view = (NotesNoteView *)find_view(window.contentView, NotesNoteView.class, Nil);
        OnDocument    *doc  = on_note_view_document(view);
        check(on_document_n_blocks(doc) == 3 &&
              strcmp(on_document_block(doc, 0)->text->text->str, "#FieldTag #AddedOne") == 0 &&
              label_with_text(window.contentView, @"#FieldTag #AddedOne") != nil &&
              note_has_tag(note, "AddedOne"),
              "it goes on the open editor's tag line as a #word, the status bar shows it, "
              "and it is saved");
        on_editor_close_notes(&note, 1);
    }
    pump(0.2);

    OnTag *field_tag = on_db_tag_find(app.db, "FieldTag");
    on_library_refresh_all(lib);
    on_library_sidebar_select(lib, on_sb_tag, field_tag != NULL ? field_tag->id : 0);
    on_db_tag_free(field_tag);
    pump(0.2);
    on_library_run_command(lib, command_item(@"new-note"));
    pump(0.3);
    GList *notes = on_db_note_list_recent(app.db);
    gint64 newest = 0;
    for (GList *l = notes; l != NULL; l = l->next) newest = MAX(newest, ((OnNoteMeta *)l->data)->id);
    on_db_note_list_free(notes);
    GList *new_tags = on_db_note_tags(app.db, newest);
    check(newest > note && new_tags == NULL,
          "New Note in a tag's view makes a note without a tag");
    on_db_tag_list_free(new_tags);
    NotesNoteView *fresh = nil;
    for (NSWindow *window in NSApp.windows) {
        NSScrollView  *scroll = (NSScrollView *)find_view(window.contentView, NSScrollView.class, Nil);
        NotesNoteView *view   = [scroll.documentView isKindOfClass:NotesNoteView.class] ? scroll.documentView : nil;
        if (window.visible && view != nil && on_document_n_blocks(on_note_view_document(view)) == 3) fresh = view;
    }
    OnPos caret = fresh != nil ? on_note_view_caret(fresh) : (OnPos){ 0, -1, 1 };
    check(fresh != nil && on_document_block(on_note_view_document(fresh), 0)->kind == ON_BLOCK_TAGS &&
          caret.block == 0 && caret.offset == 0,
          "the new note's editor has its tag line, the caret on it");
    on_editor_close_all();
    pump(0.2);

    /* In a view, New Note makes a note without a tag: it is listed in All
     * Notes. */
    on_library_sidebar_select(lib, on_sb_all, 0);
    pump(0.2);
    gint before = on_db_note_count_visible(app.db);
    on_library_run_command(lib, command_item(@"new-note"));
    pump(0.3);
    notes  = on_db_note_list_recent(app.db);
    newest = 0;
    for (GList *l = notes; l != NULL; l = l->next) newest = MAX(newest, ((OnNoteMeta *)l->data)->id);
    on_db_note_list_free(notes);
    new_tags = on_db_note_tags(app.db, newest);
    check(on_db_note_count_visible(app.db) == before + 1 && new_tags == NULL,
          "New Note in All Notes makes a note without a tag");
    on_db_tag_list_free(new_tags);
    on_editor_close_all();
    pump(0.2);
}

/*
 * drag_right — drag a Favorites bar button to the right, as a user would:
 * the button tracks the drag from its window's queue, so the drags and
 * the release are posted first and the press handed to it.
 *
 * Inputs:
 *   btn — the button
 *   dx  — how far, in points
 */
static void
drag_right(NSButton *btn, CGFloat dx)
{
    NSWindow *window = btn.window;
    NSPoint   from   = [btn.superview convertPoint:NSMakePoint(NSMidX(btn.frame), NSMidY(btn.frame)) toView:nil];
    NSEvent *(^mouse)(NSEventType, NSPoint) = ^NSEvent *(NSEventType type, NSPoint at) {
        NSEvent *e = [NSEvent mouseEventWithType:type location:at modifierFlags:0
                                       timestamp:NSProcessInfo.processInfo.systemUptime
                                    windowNumber:window.windowNumber context:nil
                                     eventNumber:0 clickCount:1 pressure:1.0];
        [NSApp postEvent:e atStart:NO];
        return e;
    };
    mouse(NSEventTypeLeftMouseDragged, NSMakePoint(from.x + 20.0, from.y));
    mouse(NSEventTypeLeftMouseDragged, NSMakePoint(from.x + dx, from.y));
    mouse(NSEventTypeLeftMouseUp, NSMakePoint(from.x + dx, from.y));
    [btn mouseDown:mouse(NSEventTypeLeftMouseDown, from)];
}

/*
 * test_previous_meeting — the editor's clock (previous_meeting.h): shown
 * only on a note made from a calendar event that has an earlier note with
 * the same title, and a click opens that earlier note.  A note typed by
 * hand, an event note with no predecessor and the first of a series have
 * no clock.
 */
static void
test_previous_meeting(void)
{
    bool    created = false;
    int64_t older   = on_note_for_event(app.db, "ev-weekly", 1000, "Weekly Sync", NULL, 0, &created);
    int64_t fresh   = on_note_for_event(app.db, "ev-weekly", 2000, "Weekly Sync", NULL, 0, &created);
    int64_t lone    = on_note_for_event(app.db, "ev-lone",   1000, "A meeting of its own", NULL, 0, &created);
    gint64  typed   = new_note("Weekly Sync\n");          /* same title, not from the calendar */

    @autoreleasepool {
        on_editor_window_open(&app, fresh, NotesEditorRevealNone, 0, nil);
        pump(0.3);
        NSWindow *window = editor_window_titled(@"Weekly Sync");
        NSWindowController<NSUserInterfaceValidations> *ed = (id)window.windowController;
        NSButton *button = (NSButton *)view_with_identifier(window.contentView, @"previous-meeting");
        check(button != nil && button.image != nil && [ed validateUserInterfaceItem:command_item(@"previous-meeting")],
              "an event note with an earlier namesake has the clock, and the command is enabled");
        NSArray<NSView *> *row = ((NSStackView *)button.superview).arrangedSubviews;
        check([button.superview isKindOfClass:NSStackView.class] && row.count > 2 && row[0] == button &&
              [row[1] isKindOfClass:NSBox.class] && [row[2] isKindOfClass:NSSearchField.class],
              "it sits just left of the find field, set apart from it by a rule");

        send_command(window, command_item(@"previous-meeting"));
        pump(0.3);
        int shown = 0;
        for (NSWindow *w in NSApp.windows) {
            if (w.visible && [w.title isEqualToString:@"Weekly Sync"]) shown++;
        }
        check(shown == 2, "clicking it opens the earlier note in its own editor");
        for (NSWindow *w in [NSApp.windows copy]) {
            if (w.visible && [w.title isEqualToString:@"Weekly Sync"]) [w close];
        }
    }
    pump(0.3);

    @autoreleasepool {
        on_editor_window_open(&app, older, NotesEditorRevealNone, 0, nil);
        pump(0.3);
        NSWindow *window = editor_window_titled(@"Weekly Sync");
        check(view_with_identifier(window.contentView, @"previous-meeting") == nil,
              "the first note of a series has no clock");
        [window close];

        on_editor_window_open(&app, lone, NotesEditorRevealNone, 0, nil);
        pump(0.3);
        window = editor_window_titled(@"A meeting of its own");
        check(view_with_identifier(window.contentView, @"previous-meeting") == nil,
              "an event note with no earlier namesake has no clock");
        [window close];

        on_editor_window_open(&app, typed, NotesEditorRevealNone, 0, nil);
        pump(0.3);
        window = editor_window_titled(@"Weekly Sync");
        check(view_with_identifier(window.contentView, @"previous-meeting") == nil,
              "a note typed by hand has no clock, whatever its title");
        [window close];
    }
    pump(0.3);
}

/*
 * test_edit_tag — Edit Tag asks in the app's own tool panel, never a
 * native alert or sheet: the tag's name is shown, not editable; OK stores
 * the emoji and Notes' favorite flag, and the favorite gets a button in
 * the Favorites bar, which selects the tag.  Then the bar's order, and a
 * VIEW in the bar (All Notes, Pinned Notes) beside the tags.
 *
 * Inputs:
 *   lib — the library (must have a window on screen)
 */
static void
test_edit_tag(NotesLibrary *lib)
{
    new_note_tagged("SmokeTag", "Edit tag note\nbody");
    OnTag *tag = on_db_tag_find(app.db, "SmokeTag");
    gint64 tag_id = tag != NULL ? tag->id : 0;
    on_db_tag_free(tag);
    on_library_refresh_all(lib);
    on_library_sidebar_select(lib, on_sb_tag, tag_id);
    pump(0.2);
    __weak NSWindow *weak_panel = nil;
    @autoreleasepool {
        on_library_run_command(lib, command_item(@"edit-tag"));
        pump(0.3);

        NSWindow *panel = nil;
        for (NSWindow *w in NSApp.windows) {
            if (w.visible && [w.title isEqualToString:@"Edit Tag"]) panel = w;
        }
        check(panel != nil && [panel isKindOfClass:NSPanel.class] && lib.window.attachedSheet == nil,
              "Edit Tag asks in a tool panel, not an alert sheet");
        check(save_snapshots(panel, @"edit-tag"), "edit tag snapshots written, light and dark");

        NSTextField *emoji    = (NSTextField *)view_with_identifier(panel.contentView, @"tag-emoji");
        NSButton    *favorite = (NSButton *)view_with_identifier(panel.contentView, @"tag-favorite");
        NSButton    *ok       = default_button(panel);
        check(emoji != nil && favorite != nil && label_with_text(panel.contentView, @"SmokeTag") &&
              [ok.title isEqualToString:@"OK"],
              "it shows the tag's name and asks for an emoji and Favorite");
        emoji.stringValue = @" 🧪 ";
        [favorite performClick:nil];
        [ok performClick:nil];
        pump(0.3);
        OnTag *after = on_db_tag_get(app.db, tag_id);
        check(!panel.visible && after != NULL && strcmp(after->emoji, "🧪") == 0 && after->favorite,
              "OK stores the trimmed emoji and the favorite flag, and closes the panel");
        on_db_tag_free(after);
        weak_panel = panel;
    }
    pump(0.2);
    check(weak_panel == nil, "a closed tool panel is deallocated");

    /* The Favorites bar: the favorite's button, lit while its tag is the
     * selection; a click on it selects the tag.                            */
    on_library_sidebar_select(lib, on_sb_all, 0);
    pump(0.2);
    NSButton *button = button_titled(lib.window.contentView, @"🧪  SmokeTag");
    check(button != nil && button.state == NSControlStateValueOff,
          "the Favorites bar has a button for the favorite tag, with its emoji");
    [button performClick:nil];
    pump(0.2);
    button = button_titled(lib.window.contentView, @"🧪  SmokeTag");
    check(lib.sel_kind == on_sb_tag && lib.sel_id == tag_id && button.state == NSControlStateValueOn,
          "clicking it selects the tag, and the button is lit");
    check(save_snapshots(lib.window, @"favorites-bar"), "favorites bar snapshots written, light and dark");

    /* Add to Favorites on the selected favorite is disabled and changes
     * nothing; Remove from Favorites (the bar's menu) takes it off, and
     * Add, by the tag the item names, brings it back. */
    check(!on_library_validate_command(lib, command_item(@"add-favorite")) &&
          on_library_validate_command(lib, command_item(@"remove-favorite")),
          "a favorite can be removed, not added again");
    on_library_run_command(lib, command_item(@"add-favorite"));
    pump(0.3);
    check(button_titled(lib.window.contentView, @"🧪  SmokeTag") != nil,
          "Add to Favorites on a favorite leaves it one");
    on_library_run_command(lib, command_item(@"remove-favorite"));
    pump(0.3);
    OnTag *unfav = on_db_tag_get(app.db, tag_id);
    check(unfav != NULL && !unfav->favorite && button_titled(lib.window.contentView, @"🧪  SmokeTag") == nil,
          "Remove from Favorites clears the flag and takes the button away");
    on_db_tag_free(unfav);
    NSMenuItem *add_named = shared_command_menu_item(@"add-favorite", on_library_sb_ref_value(on_sb_tag, tag_id));
    check(on_library_validate_command(lib, add_named), "... and then it can be added, by the tag the item names");
    on_library_run_command(lib, add_named);
    pump(0.3);
    check(button_titled(lib.window.contentView, @"🧪  SmokeTag") != nil, "Add to Favorites brings the button back");

    /* Dragging a favorite along the bar reorders it: the order is kept
     * (the favorites_order setting) across a refresh; without it, by
     * name. */
    gint64 aaa_note = new_note_tagged("SmokeAaa", "Order note\nbody");
    OnTag *aaa = on_db_tag_find(app.db, "SmokeAaa");
    gint64 aaa_id = aaa != NULL ? aaa->id : 0;
    on_db_tag_free(aaa);
    on_db_tag_set_favorite(app.db, aaa_id, TRUE);
    on_library_refresh_all(lib);
    pump(0.2);
    NSButton *first  = button_titled(lib.window.contentView, @"SmokeAaa");
    NSButton *second = button_titled(lib.window.contentView, @"🧪  SmokeTag");
    check(first != nil && second != nil && NSMinX(first.frame) < NSMinX(second.frame),
          "two favorites stand in the bar by name");
    drag_right(first, NSMaxX(second.frame) - NSMinX(first.frame));
    pump(0.4);
    gchar *kept_order = on_app_config_get("favorites_order");
    gchar *want_order = g_strdup_printf("%" G_GINT64_FORMAT ",%" G_GINT64_FORMAT, tag_id, aaa_id);
    check(g_strcmp0(kept_order, want_order) == 0 && NSMinX(first.frame) > NSMinX(second.frame),
          "dragging the first past the second puts it after, and the order is kept");
    g_free(kept_order);
    g_free(want_order);
    on_library_refresh_all(lib);
    pump(0.2);
    first  = button_titled(lib.window.contentView, @"SmokeAaa");
    second = button_titled(lib.window.contentView, @"🧪  SmokeTag");
    check(first != nil && second != nil && NSMinX(first.frame) > NSMinX(second.frame),
          "a refresh shows the dragged order");
    on_app_config_set("favorites_order", NULL);
    on_library_refresh_all(lib);
    pump(0.2);
    first  = button_titled(lib.window.contentView, @"SmokeAaa");
    second = button_titled(lib.window.contentView, @"🧪  SmokeTag");
    check(first != nil && second != nil && NSMinX(first.frame) < NSMinX(second.frame),
          "without a saved order, by name again");
    /* A favorite leaves the bar with its last note (the tag may live on
     * in Tasks), as it leaves the sidebar. */
    on_db_notes_trash(app.db, &aaa_note, 1);
    on_library_refresh_all(lib);
    pump(0.2);
    check(button_titled(lib.window.contentView, @"SmokeAaa") == nil &&
          button_titled(lib.window.contentView, @"🧪  SmokeTag") != nil,
          "a favorite whose only note is trashed leaves the bar");
    on_db_tag_set_favorite(app.db, aaa_id, FALSE);
    on_db_tag_set_favorite(app.db, tag_id, FALSE);
    on_library_refresh_all(lib);
    pump(0.2);
    check(button_titled(lib.window.contentView, @"🧪  SmokeTag") == nil,
          "a tag no longer a favorite leaves the bar");

    /* A VIEW goes in the bar like a tag: Add to Favorites on the row the
     * item names (the sidebar's menu) gives All Notes a button, which
     * selects it; Add again changes nothing, and Remove from Favorites
     * (the bar's own menu) takes it off.  The choice is a setting, not a
     * tag flag. */
    NSMenuItem *add_view = shared_command_menu_item(@"add-favorite",
                                                    on_library_sb_ref_value(on_sb_all, 0));
    check(on_library_validate_command(lib, add_view), "All Notes can be added to the Favorites bar");
    on_library_run_command(lib, add_view);
    pump(0.3);
    on_library_sidebar_select(lib, on_sb_tag, tag_id);
    pump(0.2);
    NSButton *all_button = button_titled(lib.window.contentView, @"🔮  All Notes");
    check(all_button != nil && on_app_config_get_bool("favorite_all_notes", FALSE) &&
          all_button.state == NSControlStateValueOff,
          "All Notes has a button, saved as a setting, unlit while a tag is selected");
    [all_button performClick:nil];
    pump(0.2);
    all_button = button_titled(lib.window.contentView, @"🔮  All Notes");
    check(lib.sel_kind == on_sb_all && all_button.state == NSControlStateValueOn,
          "clicking it selects All Notes, and the button is lit");
    check(!on_library_validate_command(lib, add_view) &&
          on_library_validate_command(lib, shared_command_menu_item(@"remove-favorite",
                                          on_library_sb_ref_value(on_sb_all, 0))),
          "a view in the bar can be removed, not added again");

    /* A favorite view leaves the bar with its row, as a favorite tag
     * leaves it with its last note: Pinned Notes is listed only while a
     * note is pinned. */
    gint64 pin_note = new_note("Pinned for the bar\nbody");
    on_library_favorite_row_set(on_sb_pinned, YES);
    on_db_note_set_pinned(app.db, pin_note, TRUE);
    on_library_refresh_all(lib);
    pump(0.2);
    check(button_titled(lib.window.contentView, @"📌  Pinned Notes") != nil,
          "a favorite view has its button while the sidebar lists the row");
    on_db_note_set_pinned(app.db, pin_note, FALSE);
    on_library_refresh_all(lib);
    pump(0.2);
    check(on_db_note_count_pinned(app.db) == 0 &&
          button_titled(lib.window.contentView, @"📌  Pinned Notes") == nil,
          "and loses it with the row, the setting still on");
    on_library_favorite_row_set(on_sb_pinned, NO);
    on_library_run_command(lib, shared_command_menu_item(@"remove-favorite",
                                   on_library_sb_ref_value(on_sb_all, 0)));
    pump(0.3);
    check(button_titled(lib.window.contentView, @"🔮  All Notes") == nil &&
          !on_app_config_get_bool("favorite_all_notes", FALSE),
          "Remove from Favorites takes a view's button away and clears its setting");

    /* View ▸ Hide Favorites Bar: the bar slides away, the setting is kept,
     * and Show brings it back; the menu item says what a click will do.  */
    NSMenuItem *toggle = command_item(@"toggle-favorites");
    on_library_validate_command(lib, toggle);
    check([toggle.title isEqualToString:@"Hide Favorites Bar"], "the View menu offers Hide Favorites Bar");
    on_library_run_command(lib, toggle);
    pump(0.6);
    NSTableView *sidebar_table = (NSTableView *)find_view(lib.window.contentView, sidebar_class(), Nil);
    NSRect side = [sidebar_table.enclosingScrollView convertRect:sidebar_table.enclosingScrollView.bounds toView:nil];
    gchar *kept = on_app_config_get("favorites_bar_visible");
    check(!app.favorites_bar_visible && g_strcmp0(kept, "0") == 0 &&
          fabs(NSMaxY(side) - NSHeight(lib.window.contentView.bounds)) < 1.5,
          "Hide slides the bar away (the sidebar takes its room) and the choice is saved");
    g_free(kept);
    on_library_validate_command(lib, toggle);
    check([toggle.title isEqualToString:@"Show Favorites Bar"], "and the item then says Show Favorites Bar");
    on_library_run_command(lib, toggle);
    pump(0.6);
    check(app.favorites_bar_visible, "Show brings it back");
}

/*
 * NotesFakeDrag — just enough of an NSDraggingInfo for the sidebar's drop
 * methods: a pasteboard and a location.
 */
@interface NotesFakeDrag : NSObject
@property (nonatomic, strong) NSPasteboard *pasteboard;
@property (nonatomic, assign) NSPoint       location;
@end

@implementation NotesFakeDrag

/*
 * draggingPasteboard — the drag's pasteboard.
 *
 * Output: the pasteboard.
 */
- (NSPasteboard *)
draggingPasteboard
{
    return self.pasteboard;
}

/*
 * draggingLocation — where the pointer is, in window coordinates.
 *
 * Output: the point.
 */
- (NSPoint)
draggingLocation
{
    return self.location;
}

@end

/*
 * sidebar_row — the sidebar row with a name: its text without the emoji in
 * front (up to two spaces); the count is a label of its own.
 *
 * Inputs:
 *   sidebar_table — the sidebar
 *   name    — the row's name (e.g. @"All Notes", @"Crate")
 *
 * Output: the row, or -1.
 */
static NSInteger
sidebar_row(NSTableView *sidebar_table, NSString *name)
{
    for (NSInteger r = 0; r < sidebar_table.numberOfRows; r++) {
        NSString *text = ((NSTableCellView *)[sidebar_table viewAtColumn:0 row:r makeIfNecessary:YES]).textField.stringValue;
        NSRange   gap  = [text rangeOfString:@"  "];
        if (gap.location == NSNotFound) gap = [text rangeOfString:@"\u00a0 "];
        if (gap.location != NSNotFound) text = [text substringFromIndex:NSMaxRange(gap)];
        if ([text isEqualToString:name]) return r;
    }
    return -1;
}

/*
 * drag_of — a drag of notes, on a private pasteboard, over a row.
 *
 * Inputs:
 *   sidebar_table — the sidebar
 *   ids     — the note ids
 *   row     — the row under the pointer
 *
 * Output: the drag (cast to NSDraggingInfo where used).
 */
static NotesFakeDrag *
drag_of(NSTableView *sidebar_table, NSArray<NSNumber *> *ids, NSInteger row)
{
    NotesFakeDrag *drag = [[NotesFakeDrag alloc] init];
    drag.pasteboard = [NSPasteboard pasteboardWithUniqueName];
    [drag.pasteboard clearContents];
    [drag.pasteboard writeObjects:@[on_library_drag_item(ids)]];
    NSRect rect = [sidebar_table rectOfRow:row];
    drag.location = [sidebar_table convertPoint:NSMakePoint(NSMidX(rect), NSMidY(rect)) toView:nil];
    return drag;
}

/*
 * drop — offer a drag to the sidebar as AppKit does: validate, then
 * accept when valid.
 *
 * Inputs:
 *   sidebar_table — the sidebar
 *   drag          — the drag
 *   row           — the proposed row
 *   operation     — NSTableViewDropOn or NSTableViewDropAbove
 *
 * Output: YES when the drop was accepted.
 */
static BOOL
drop(NSTableView *sidebar_table, NotesFakeDrag *drag, NSInteger row, NSTableViewDropOperation operation)
{
    id<NSTableViewDataSource> ds = sidebar_table.dataSource;
    id<NSDraggingInfo> info = (id<NSDraggingInfo>)drag;
    if ([ds tableView:sidebar_table validateDrop:info proposedRow:row proposedDropOperation:operation] == NSDragOperationNone)
        return NO;
    BOOL ok = [ds tableView:sidebar_table acceptDrop:info row:row dropOperation:operation];
    pump(0.2);
    [drag.pasteboard releaseGlobally];
    return ok;
}

/*
 * menu_titles — a menu's item titles, separators left out.
 *
 * Inputs:
 *   menu — the menu, or nil
 *
 * Output: the titles.
 */
static NSArray<NSString *> *
menu_titles(NSMenu *menu)
{
    NSMutableArray<NSString *> *titles = [NSMutableArray array];
    for (NSMenuItem *item in menu.itemArray)
        if (!item.separatorItem) [titles addObject:item.title];
    return titles;
}

/*
 * right_click — the menu a right click on a table row shows (a sidebar or
 * notes row).
 *
 * Inputs:
 *   sidebar_table — the table
 *   row     — the row
 *
 * Output: the menu, or nil.
 */
static NSMenu *
right_click(NSTableView *sidebar_table, NSInteger row)
{
    NSRect   rect  = [sidebar_table rectOfRow:row];
    NSEvent *event = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown
                                        location:[sidebar_table convertPoint:NSMakePoint(NSMidX(rect), NSMidY(rect)) toView:nil]
                                   modifierFlags:0 timestamp:0 windowNumber:sidebar_table.window.windowNumber
                                         context:nil eventNumber:0 clickCount:1 pressure:1];
    return [sidebar_table menuForEvent:event];
}

/* Defined with the notes pane's tests; the sidebar's menus use it too. */
static NSMenu *open_menu(NSMenu *menu);

/*
 * press — the selection step of a left mouse-down on a table row
 * (shared_ui_select_on_mouse_down), without NSTableView's tracking loop,
 * which a synthetic event cannot drive.
 *
 * Inputs:
 *   table — the table or sidebar_table
 *   row   — the row
 *   mods  — the modifier flags held
 */
static void
press(NSTableView *table, NSInteger row, NSEventModifierFlags mods)
{
    NSRect   rect  = [table rectOfRow:row];
    NSEvent *event = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                        location:[table convertPoint:NSMakePoint(NSMidX(rect), NSMidY(rect)) toView:nil]
                                   modifierFlags:mods timestamp:0 windowNumber:table.window.windowNumber
                                         context:nil eventNumber:0 clickCount:1 pressure:1];
    shared_ui_select_on_mouse_down(table, event);
}

/*
 * planner_width — the day planner's width in the library window: 0 while
 * its split item is collapsed (AppKit hides the item's wrapper view, not
 * the panel itself, which keeps its width).
 *
 * Inputs:
 *   planner — the panel
 *
 * Output: the width, in points.
 */
static CGFloat
planner_width(SharedDayPlanner *planner)
{
    return planner.isHiddenOrHasHiddenAncestor ? 0.0 : NSWidth(planner.frame);
}

/*
 * test_day_planner — the library's day planner: hidden until asked for,
 * shown and hidden by ⌘⇧D (remembered); it draws the day's scheduled
 * tasks, and no calendar while the calendar setting is off (the test
 * never turns it on: that would read the macOS Calendar); a double-click
 * on an event — here a made-up one, with attendees — makes its note (title, "Attendees:", attendees as bullets, an
 * empty line, another) and opens it with the caret on the last, and a second
 * one opens the same note.  Snapshots: library-planner-light/dark.
 *
 * Inputs:
 *   lib — the library (its window on screen)
 */
static void
test_day_planner(NotesLibrary *lib)
{
    SharedDayPlanner *planner =
        (SharedDayPlanner *)find_view(lib.window.contentView, SharedDayPlanner.class, Nil);
    check(planner != nil && planner_width(planner) < 1.0 &&
          !on_app_config_get_int("day_planner_visible", 0),
          "the day planner is in the library window, hidden until asked for");

    int64_t lo = (int64_t)[NSCalendar.currentCalendar startOfDayForDate:[NSDate date]]
                     .timeIntervalSince1970;
    char sql[256];
    snprintf(sql, sizeof sql,
             "INSERT INTO tasks (title, scheduled_start, scheduled_duration)"
             " VALUES ('Draft the agenda', %lld, 60);", (long long)(lo + 9 * 3600));
    check(sqlite3_exec(app.db->handle, sql, NULL, NULL, NULL) == SQLITE_OK,
          "planner: a scheduled task for today");

    BOOL button = NO;
    for (NSToolbarItem *ti in lib.window.toolbar.items) {
        if ([ti.itemIdentifier isEqualToString:@"toggle-day-planner"]) button = YES;
    }
    check(!button && !on_library_validate_command(lib, command_item(@"toggle-day-planner")),
          "with the calendar off, the toolbar has no day planner button and View's command is disabled");
    on_library_run_command(lib, command_item(@"toggle-day-planner"));
    pump(0.4);
    check(on_app_config_get_int("day_planner_visible", 0) &&
          planner_width(planner) >= shared_look_day_planner_min_w - 1.0,
          "⌘⇧D slides the planner in, at least its narrowest width, and remembers it");

    id<SharedDayPlannerDelegate> host = [planner valueForKey:@"delegate"];
    SharedDayItem *task = nil;
    NSUInteger     events = 0;
    for (SharedDayItem *item in [host day_planner:planner items_from:lo to:lo + 86400]) {
        if (item.is_event) events++;
        if ([item.title isEqualToString:@"Draft the agenda"]) task = item;
    }
    check(task != nil && !task.is_event && task.duration == 60,
          "planner: today's scheduled task, read-only");
    check(events == 0 && !shared_calendar_on(on_calendar_settings(lib)),
          "planner: with the calendar off, no events, and the calendar is not read");

    SharedDayItem *event = [[SharedDayItem alloc] init];
    event.calendar_id = @"work";
    event.event_id    = @"plan-ev";
    event.occurrence  = lo + 10 * 3600;
    event.title       = @"Planning sync";
    event.start_unix  = lo + 10 * 3600;
    event.duration    = 60;
    event.attendees   = @[@"Ann Lee", @"bo@x.com"];
    check(![host respondsToSelector:@selector(day_planner:moved_task:start:duration:stretched:)] &&
          planner.drop_types.count == 0,
          "planner: Notes plans nothing: no moves, no drops");
    check(save_snapshots(lib.window, @"library-planner"), "planner snapshots written");

    gint count = on_db_note_count_visible(app.db);
    [host day_planner:planner open_event:event];
    pump(0.3);
    gint64 note = on_db_event_note(app.db, "plan-ev", lo + 10 * 3600);
    NSWindow *editor = editor_window_titled(@"Planning sync");
    check(note != 0 && editor != nil && on_db_note_count_visible(app.db) == count + 1,
          "double-clicking an event makes its note and opens it");
    OnDocument *doc = note != 0 ? on_note_document_load(app.db, note) : NULL;
    check(doc != NULL && on_document_n_blocks(doc) == 7 &&
          strcmp(on_document_block(doc, 2)->text->text->str, "Attendees:") == 0 &&
          on_document_block(doc, 3)->kind == ON_BLOCK_BULLET &&
          strcmp(on_document_block(doc, 3)->text->text->str, "Ann Lee") == 0 &&
          on_document_block(doc, 4)->kind == ON_BLOCK_BULLET &&
          strcmp(on_document_block(doc, 4)->text->text->str, "bo@x.com") == 0 &&
          on_document_block(doc, 5)->text->text->len == 0 &&
          on_document_block(doc, 6)->text->text->len == 0,
          "the event's note: an Attendees: line, its attendees as bullets, two empty lines");
    if (doc != NULL) on_document_free(doc);
    NotesNoteView *view = editor != nil
        ? (NotesNoteView *)find_view(editor.contentView, NotesNoteView.class, Nil) : nil;
    check(view != nil && on_note_view_caret(view).block == 6 && on_note_view_caret(view).offset == 0,
          "the new note opens with the caret on the second empty line below the attendees");
    [editor close];
    pump(0.2);
    [host day_planner:planner open_event:event];
    pump(0.3);
    editor = editor_window_titled(@"Planning sync");
    check(editor != nil && on_db_note_count_visible(app.db) == count + 1 &&
          on_db_event_note(app.db, "plan-ev", lo + 10 * 3600) == note,
          "double-clicking it again opens the same note");
    [editor close];
    pump(0.2);

    on_library_run_command(lib, command_item(@"toggle-day-planner"));
    pump(0.4);
    check(!on_app_config_get_int("day_planner_visible", 1) && planner_width(planner) < 1.0,
          "⌘⇧D slides it away again, remembered");

    on_library_run_command(lib, command_item(@"toggle-day-planner"));
    pump(0.4);
    on_library_window_planner_changed(lib);          /* the calendar's switch is (still) off */
    pump(0.4);
    check(!on_app_config_get_int("day_planner_visible", 1) && planner_width(planner) < 1.0,
          "the calendar switch off while the planner is open closes it, remembered hidden");

    on_db_notes_delete(app.db, &note, 1);
    sqlite3_exec(app.db->handle,
                 "DELETE FROM tasks WHERE title = 'Draft the agenda';", NULL, NULL, NULL);
    on_library_refresh_all(lib);
}

/*
 * test_sidebar — the sidebar's rows (the views, the tags with their
 * emoji, all one flat list as in Tasks), menus and drops (onto a tag or
 * the Trash); the status bar follows the selection; the sidebar fits its
 * widest row.
 *
 * Inputs:
 *   lib — the library (its window on screen)
 */
static void
test_sidebar(NotesLibrary *lib)
{
    NSTableView *sidebar_table = (NSTableView *)find_view(lib.window.contentView, sidebar_class(), Nil);
    gint64 crate = new_note_tagged("Crate", "In the crate\nbody");
    gint64 loose = new_note("Loose for drops\nbody");
    OnTag *tag   = on_db_tag_find(app.db, "Crate");
    gint64 crate_tag = tag != NULL ? tag->id : 0;
    on_db_tag_free(tag);
    on_library_refresh_all(lib);
    on_library_sidebar_select(lib, on_sb_all, 0);
    pump(0.2);

    /* Menus, per kind of row: a right click leaves the selection alone and
     * its items carry the row. */
    NSInteger all = sidebar_row(sidebar_table, @"All Notes");
    check([menu_titles(open_menu(right_click(sidebar_table, all)))
              isEqualToArray:@[@"Add to Favorites", @"Search Here…"]],
          "All Notes offers Add to Favorites and Search Here");
    NSInteger crate_row = sidebar_row(sidebar_table, @"Crate");
    NSMenu   *tag_menu  = open_menu(right_click(sidebar_table, crate_row));
    on_sb_ref_t ref;
    check(lib.sel_kind == on_sb_all &&
          [menu_titles(tag_menu) isEqualToArray:@[@"Edit Tag…", @"Add to Favorites", @"Clear Tag from All Notes", @"Search Here…"]] &&
          on_library_sb_ref(tag_menu.itemArray.firstObject, &ref) &&
          ref.kind == on_sb_tag && ref.ident == crate_tag &&
          on_library_validate_command(lib, tag_menu.itemArray.firstObject),
          "a right click on a tag keeps the selection; Edit Tag, Add to Favorites, Clear Tag from All Notes and Search Here name the tag");
    on_library_sidebar_select(lib, on_sb_tag, crate_tag);
    pump(0.1);
    check(label_with_text(lib.window.contentView, @"#Crate") != nil,
          "the status bar shows the selected tag");

    /* Mouse-down selection: a plain press selects, the delegate's veto holds. */
    press(sidebar_table, all, NSEventModifierFlagCommand);
    check(lib.sel_kind == on_sb_tag && lib.sel_id == crate_tag, "a ⌘-press is left to the table");
    press(sidebar_table, all, 0);
    check(lib.sel_kind == on_sb_all, "a plain press selects its row on the mouse-down");
    NSInteger tags = sidebar_row(sidebar_table, @"Tags");
    press(sidebar_table, tags, 0);
    check(tags >= 0 && lib.sel_kind == on_sb_all, "a press on the Tags header leaves it unselected");

    /* A flat list, as in Tasks: a table, the tags rows after the Tags
     * group row, and a tag's text starts where a view's does (16 pt).  */
    tags = sidebar_row(sidebar_table, @"Tags");
    NSInteger first_tag = tags + 1;
    NSTableCellView *view_cell = [sidebar_table viewAtColumn:0 row:all makeIfNecessary:YES];
    NSTableCellView *tag_cell  = [sidebar_table viewAtColumn:0 row:sidebar_row(sidebar_table, @"Crate") makeIfNecessary:YES];
    check([sidebar_table.delegate tableView:sidebar_table isGroupRow:tags] &&
          first_tag < sidebar_table.numberOfRows &&
          fabs(NSMinX([view_cell convertRect:view_cell.bounds toView:sidebar_table]) -
               NSMinX([tag_cell convertRect:tag_cell.bounds toView:sidebar_table])) < 0.5 &&
          NSMinX([view_cell convertRect:view_cell.bounds toView:sidebar_table]) <= 16.5,
          "the sidebar is flat: tags are top-level rows under a Tags group row, flush with the views");

    /* An emoji (from either app) shows before the tag's name.               */
    on_db_tag_set_emoji(app.db, crate_tag, "📦");
    on_library_refresh_all(lib);
    pump(0.1);
    crate_row = sidebar_row(sidebar_table, @"Crate");
    check(crate_row >= 0 &&
          [((NSTableCellView *)[sidebar_table viewAtColumn:0 row:crate_row makeIfNecessary:YES]).textField.stringValue
              hasPrefix:@"📦  Crate"],
          "a tag's emoji shows before its name in the sidebar");

    /* Counts, as Tasks shows them: a small grey number at the row's right,
     * the name left alone.                                                 */
    gboolean counts_were = app.sidebar_counts;
    app.sidebar_counts = TRUE;
    on_library_refresh_all(lib);
    pump(0.1);
    NSTableCellView *crate_cell = [sidebar_table viewAtColumn:0 row:sidebar_row(sidebar_table, @"Crate") makeIfNecessary:YES];
    NSTextField     *crate_count = nil;
    for (NSView *v in crate_cell.subviews)
        if ([v.identifier isEqualToString:@"sidebar.count"]) crate_count = (NSTextField *)v;
    [crate_cell layoutSubtreeIfNeeded];
    check([crate_count.stringValue isEqualToString:@"1"] && crate_count.alignment == NSTextAlignmentRight &&
          [crate_count.textColor isEqual:NSColor.secondaryLabelColor] &&
          NSMaxX(crate_count.frame) > NSMaxX(crate_cell.textField.frame) &&
          ![crate_cell.textField.stringValue containsString:@"("] &&
          crate_cell.textField.font.pointSize == shared_look_ui_font,
          "with counts on, a tag's count is a grey number at the row's right, as in Tasks; the name is 11 pt");

    /* A favorite tag: a small star past the count, hidden (its place kept)
     * on the other rows; VoiceOver reads "favorite".                       */
    NSTextField *crate_star = nil;
    for (NSView *v in crate_cell.subviews)
        if ([v.identifier isEqualToString:@"sidebar.star"]) crate_star = (NSTextField *)v;
    check(crate_star != nil && crate_star.hidden && [crate_star.stringValue isEqualToString:@"\u2b51"] &&
          ![crate_cell.accessibilityValue containsString:@"favorite"],
          "a tag that is not a favorite has its star hidden");
    on_db_tag_set_favorite(app.db, crate_tag, TRUE);
    on_library_refresh_all(lib);
    pump(0.1);
    crate_cell = [sidebar_table viewAtColumn:0 row:sidebar_row(sidebar_table, @"Crate") makeIfNecessary:YES];
    crate_star = nil;
    for (NSView *v in crate_cell.subviews) {
        if ([v.identifier isEqualToString:@"sidebar.count"]) crate_count = (NSTextField *)v;
        if ([v.identifier isEqualToString:@"sidebar.star"])  crate_star  = (NSTextField *)v;
    }
    [crate_cell layoutSubtreeIfNeeded];
    check(crate_star != nil && !crate_star.hidden && crate_star.font.pointSize == NSFont.smallSystemFontSize &&
          NSMinX([crate_star alignmentRectForFrame:crate_star.frame]) >
              NSMaxX([crate_count alignmentRectForFrame:crate_count.frame]) &&
          [crate_cell.accessibilityValue isEqualToString:@"Crate, 1, favorite"],
          "a favorite tag shows a small star at the right of its row, past the count, and VoiceOver reads favorite");
    on_db_tag_set_favorite(app.db, crate_tag, FALSE);
    app.sidebar_counts = counts_were;
    on_library_refresh_all(lib);
    pump(0.1);

    /* Drops: notes onto a tag get it (their other tags kept); onto the Trash
     * they are trashed; nothing else takes a drop.                         */
    crate_row = sidebar_row(sidebar_table, @"Crate");
    check(drop(sidebar_table, drag_of(sidebar_table, @[@(loose)], crate_row), crate_row, NSTableViewDropOn),
          "notes dropped on a tag are accepted");
    GList *loose_tags = on_db_note_tags(app.db, loose);
    gchar *loose_body = on_note_text_cached(app.db, loose);
    check(g_list_length(loose_tags) == 1 && ((OnTag *)loose_tags->data)->in_text &&
          strcmp(((OnTag *)loose_tags->data)->name, "Crate") == 0 &&
          g_str_has_prefix(loose_body, "#Crate\n"),
          "and get it as a #tag on their tag lines");
    g_free(loose_body);
    on_db_tag_list_free(loose_tags);
    all = sidebar_row(sidebar_table, @"All Notes");
    check(!drop(sidebar_table, drag_of(sidebar_table, @[@(loose)], all), all, NSTableViewDropOn),
          "a view row takes no drop");

    gint64 doomed = new_note("Doomed note\nbody");
    on_library_trash_notes(lib, &doomed, 1);
    on_library_refresh_all(lib);
    pump(0.2);
    gint64 dropped = new_note("Dropped on trash\nbody");
    on_library_refresh_all(lib);
    pump(0.2);
    NSInteger trash_row = sidebar_row(sidebar_table, @"Trash");
    check(drop(sidebar_table, drag_of(sidebar_table, @[@(dropped)], trash_row), trash_row,
               NSTableViewDropOn) && id_in(on_db_trash_note_ids(app.db), dropped),
          "notes dropped on the Trash are trashed");
    (void)crate;

    /* Fit to content: a long tag name widens the sidebar. */
    app.sidebar_fit_content = TRUE;
    new_note_tagged("ATagWithAReallyQuiteRemarkablyLongNameIndeed", "Long tag\nbody");
    on_library_refresh_all(lib);
    pump(0.3);
    check(sidebar_table.enclosingScrollView.frame.size.width > shared_look_sidebar_min_w + 40,
          "with fit-to-content on, the sidebar widens to a long tag name");
    app.sidebar_fit_content = FALSE;

    /* The sidebar's width and visibility are remembered (sidebar_width,
     * sidebar_visible), as Tasks remembers them. */
    NSSplitView *split = (NSSplitView *)find_view(lib.window.contentView, NSSplitView.class, Nil);
    [split setPosition:233 ofDividerAtIndex:0];
    pump(0.1);
    check(on_app_config_get_int("sidebar_width", 0) == 233,
          "moving the divider remembers the sidebar's width");
    on_library_run_command(lib, command_item(@"toggle-sidebar"));
    pump(0.4);
    check(!on_app_config_get_bool("sidebar_visible", TRUE) && !app.sidebar_visible,
          "hiding the sidebar is remembered");
    on_library_run_command(lib, command_item(@"toggle-sidebar"));
    pump(0.4);
    check(app.sidebar_visible, "and showing it again");
}

/*
 * pane_table — the notes pane's visible table (the list or Action Items).
 *
 * Inputs:
 *   lib — the library
 *
 * Output: the table, or nil while the grid shows.
 */
static NSTableView *
pane_table(NotesLibrary *lib)
{
    return (NSTableView *)find_view(lib.window.contentView, NSTableView.class, sidebar_class());
}

/*
 * cell_text — the text of a table cell, by column key.
 *
 * Inputs:
 *   table — the table
 *   key   — the column's identifier
 *   row   — the row
 *
 * Output: the text, or nil.
 */
static NSString *
cell_text(NSTableView *table, NSString *key, NSInteger row)
{
    NSTableCellView *cell = [table viewAtColumn:[table columnWithIdentifier:key] row:row makeIfNecessary:YES];
    return cell.textField.stringValue;
}

/*
 * column_texts — one column's text, top to bottom.
 *
 * Inputs:
 *   table — the table
 *   key   — the column's identifier
 *
 * Output: the texts.
 */
static NSArray<NSString *> *
column_texts(NSTableView *table, NSString *key)
{
    NSMutableArray<NSString *> *texts = [NSMutableArray array];
    for (NSInteger r = 0; r < table.numberOfRows; r++) [texts addObject:cell_text(table, key, r) ?: @""];
    return texts;
}

/*
 * row_with_text — the first row whose cell in a column says this.
 *
 * Inputs:
 *   table — the table
 *   key   — the column's identifier
 *   text  — the text
 *
 * Output: the row, or -1.
 */
static NSInteger
row_with_text(NSTableView *table, NSString *key, NSString *text)
{
    NSUInteger i = [column_texts(table, key) indexOfObject:text];
    return i == NSNotFound ? -1 : (NSInteger)i;
}

/*
 * fits_pane — the table's columns fill its scroll view's width exactly, as
 * the fill column (Title, Action) is given what the fitted ones leave.
 *
 * Inputs:
 *   table — the list or Action Items
 *
 * Output: YES when they do, within a point.
 */
static BOOL
fits_pane(NSTableView *table)
{
    CGFloat used = 0.0;
    for (NSTableColumn *c in table.tableColumns)
        if (!c.hidden) used += c.width + table.intercellSpacing.width;
    return fabs(used - table.enclosingScrollView.contentSize.width) <= 1.0;
}

/*
 * shows_whole — a cell's text is not cut short: it fits inside its label.
 *
 * Inputs:
 *   table — the table
 *   key   — the column
 *   row   — the row
 *
 * Output: YES when the whole text shows.
 */
static BOOL
shows_whole(NSTableView *table, NSString *key, NSInteger row)
{
    NSTableCellView *cell = [table viewAtColumn:[table columnWithIdentifier:key] row:row makeIfNecessary:YES];
    [cell layoutSubtreeIfNeeded];
    NSTextField *label = cell.textField;
    return label.attributedStringValue.size.width <= NSWidth([label.cell titleRectForBounds:label.bounds]);
}

/*
 * visible_columns — a table's shown column keys, in display order.
 *
 * Inputs:
 *   table — the table
 *
 * Output: the keys.
 */
static NSArray<NSString *> *
visible_columns(NSTableView *table)
{
    NSMutableArray<NSString *> *keys = [NSMutableArray array];
    for (NSTableColumn *c in table.tableColumns) if (!c.hidden) [keys addObject:c.identifier];
    return keys;
}

/*
 * validated_titles — a menu's item titles after each command item has
 * been validated (as AppKit does when the menu opens), with whether each
 * is enabled: "Title" or "(Title)" when disabled.  An item holding a
 * submenu is always on.
 *
 * Inputs:
 *   lib  — the library
 *   menu — the menu
 *
 * Output: the titles.
 */
static NSArray<NSString *> *
validated_titles(NotesLibrary *lib, NSMenu *menu)
{
    NSMutableArray<NSString *> *titles = [NSMutableArray array];
    for (NSMenuItem *item in menu.itemArray) {
        if (item.separatorItem) continue;
        BOOL on = item.target || item.submenu ? YES : on_library_validate_command(lib, item);
        [titles addObject:on ? item.title : [NSString stringWithFormat:@"(%@)", item.title]];
    }
    return titles;
}

/*
 * open_menu — what a menu shows once its delegate has filled it.
 *
 * Inputs:
 *   menu — the menu
 *
 * Output: the menu.
 */
static NSMenu *
open_menu(NSMenu *menu)
{
    [menu.delegate menuNeedsUpdate:menu];
    return menu;
}

/*
 * double_click — what a double-click on a table cell does: the table's
 * double action, with the clicked row and column.  (Synthetic mouse events
 * never reach a table here: the test's windows cannot become key without
 * activating the app on the owner's screen.)
 *
 * Inputs:
 *   table — the Action Items table
 *   row   — the row
 *   key   — the column's identifier
 */
static void
double_click(NSTableView *table, NSInteger row, NSString *key)
{
    SEL activate = NSSelectorFromString(@"activate_actions:column:");
    if (table.doubleAction == NULL || ![table.target respondsToSelector:activate]) return;
    ((void (*)(id, SEL, NSIndexSet *, NSString *))objc_msgSend)(
        table.target, activate, [NSIndexSet indexSetWithIndex:(NSUInteger)row], key);
}

/*
 * action_due — an action item's due date in the database.
 *
 * Inputs:
 *   text — the item's text
 *
 * Output: the due time, 0 for none, -1 when there is no such item.
 */
static gint64
action_due(const char *text)
{
    gint64 due   = -1;
    GList *items = on_db_action_list(app.db);
    for (GList *l = items; l != NULL; l = l->next) {
        const OnActionItem *it = l->data;
        if (g_strcmp0(it->text, text) == 0) due = it->due;
    }
    on_db_action_list_free(items);
    return due;
}

/*
 * test_notes_pane — the notes list, grid and Action Items, as the GTK app
 * has them: columns, sorting, the one selection, cards, menus, drags, the
 * one-row update on save, and Action Items' done and due dates.
 *
 * Inputs:
 *   lib — the library (its window on screen)
 */
static void
test_notes_pane(NotesLibrary *lib)
{
    gint64 bravo   = new_note_tagged("Pane", "Bravo\nbravo body");
    gint64 alpha   = new_note_tagged("Pane", "alpha\n\n   the preview line\nmore");
    gint64 charlie = new_note_tagged("Pane", "Charlie\ncharlie body");
    OnTag *pane    = on_db_tag_find(app.db, "Pane");
    gint64 pane_id = pane != NULL ? pane->id : 0;
    on_db_tag_free(pane);
    add_image(charlie);
    lib.grid_pref         = NO;
    app.comfortable_list  = FALSE;
    on_library_refresh_all(lib);
    on_library_sidebar_select(lib, on_sb_tag, pane_id);
    pump(0.2);

    /* Columns. */
    NSTableView *table = pane_table(lib);
    NSClipView  *clip  = table.enclosingScrollView.contentView;
    check(NSMinY(clip.bounds) <= NSMinY([table rectOfRow:0]) - clip.contentInsets.top,
          "a navigation starts at the top: the first row is below the column headers");
    check([visible_columns(table) isEqualToArray:@[@"title", @"tags", @"modified"]],
          "the list shows Title, Tags and Modified by default (Created hidden)");
    NSTableColumn *tags_col = [table tableColumnWithIdentifier:@"tags"];
    check(fits_pane(table) && tags_col.width < 140 && shows_whole(table, @"tags", 0) &&
          shows_whole(table, @"modified", 0),
          "Tags and Modified fit their content, whole, and Title takes the rest of the pane");
    check(table.doubleAction != NULL && table.target != nil && table.allowsColumnReordering,
          "the list opens notes on a double-click and its headers reorder");
    NSMenu *header = open_menu(table.headerView.menu);
    check([menu_titles(header) isEqualToArray:@[@"Title", @"Tags", @"Modified", @"Created"]],
          "the header menu lists every column");
    [NSApp sendAction:[header itemWithTitle:@"Created"].action to:[header itemWithTitle:@"Created"].target
                 from:[header itemWithTitle:@"Created"]];
    gchar *layout = on_app_config_get("list_columns");
    check([visible_columns(table) containsObject:@"created"] && layout && strstr(layout, "created:1") != NULL,
          "the header menu shows a column and the layout is saved");
    g_free(layout);
    check([cell_text(table, @"tags", 0) isEqualToString:@"Pane"], "the Tags column shows the note's tags");
    header = open_menu(table.headerView.menu);
    [NSApp sendAction:@selector(toggle_column:) to:[header itemWithTitle:@"Created"].target
                 from:[header itemWithTitle:@"Created"]];
    header = open_menu(table.headerView.menu);
    [NSApp sendAction:@selector(toggle_column:) to:[header itemWithTitle:@"Tags"].target
                 from:[header itemWithTitle:@"Tags"]];
    header = open_menu(table.headerView.menu);
    [NSApp sendAction:@selector(toggle_column:) to:[header itemWithTitle:@"Modified"].target
                 from:[header itemWithTitle:@"Modified"]];
    header = open_menu(table.headerView.menu);
    check(![header itemWithTitle:@"Title"].enabled && [visible_columns(table) isEqualToArray:@[@"title"]],
          "the last visible column cannot be hidden");
    [NSApp sendAction:@selector(toggle_column:) to:[header itemWithTitle:@"Modified"].target
                 from:[header itemWithTitle:@"Modified"]];
    NSRect modified_rect = [table rectOfColumn:[table columnWithIdentifier:@"modified"]];
    check(NSContainsRect(table.enclosingScrollView.documentVisibleRect, modified_rect),
          "a column shown again from the header menu is in view, not pushed off the edge");

    /* Sorting, and the one-row update on save. */
    table.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"title" ascending:YES]];
    check([column_texts(table, @"title") isEqualToArray:@[@"alpha", @"Bravo", @"Charlie"]],
          "a Title header click sorts by title, ignoring case");
    table.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"title" ascending:NO]];
    check([column_texts(table, @"title") isEqualToArray:@[@"Charlie", @"Bravo", @"alpha"]],
          "a second click reverses it");
    table.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"modified" ascending:NO]];
    pump(1.1);
    OnDocument *doc = on_document_from_text("Bravo renamed\nbravo body");
    on_note_document_save(app.db, bravo, doc, TRUE, NULL);
    on_document_free(doc);
    on_library_notes_note_saved(lib, bravo);
    check([cell_text(table, @"title", 0) isEqualToString:@"Bravo renamed"],
          "a saved note's row takes its new title and moves to the top (Modified, newest first)");

    /* Mouse-down selection in the list: a selected row keeps the whole
     * selection (for a drag), another row replaces it, ⇧ is left alone. */
    NSIndexSet *two = [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, 2)];
    [table selectRowIndexes:two byExtendingSelection:NO];
    press(table, 0, 0);
    check([table.selectedRowIndexes isEqualToIndexSet:two], "a press on a selected row keeps the selection");
    press(table, 2, NSEventModifierFlagShift);
    check([table.selectedRowIndexes isEqualToIndexSet:two], "a ⇧-press is left to the table");
    press(table, 2, 0);
    check([table.selectedRowIndexes isEqualToIndexSet:[NSIndexSet indexSetWithIndex:2]],
          "a plain press on another row selects only it, on the mouse-down");

    /* The one selection: kept across refreshes and views, dropped on navigation. */
    NSInteger alpha_row = row_with_text(table, @"title", @"alpha");
    [table selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)alpha_row] byExtendingSelection:NO];
    check(label_with_text(lib.window.contentView, @"1 note selected") != nil,
          "the status bar counts the selected notes");
    on_library_refresh_all(lib);
    pump(0.1);
    NSArray<NSNumber *> *ids = on_library_notes_selected_ids(lib);
    check(ids.count == 1 && ids[0].longLongValue == alpha &&
          [cell_text(table, @"title", table.selectedRow) isEqualToString:@"alpha"],
          "a refresh keeps the selected note selected");
    [lib.window makeFirstResponder:table];
    [table keyDown:return_key(lib.window)];
    pump(0.3);
    check(editor_window_titled(@"alpha") != nil, "Return opens the selected note");
    on_editor_close_all();
    pump(0.2);

    lib.grid_pref = YES;
    on_library_notes_refresh(lib);
    pump(0.6);
    NotesActivatingGrid *grid = (NotesActivatingGrid *)find_view(lib.window.contentView,
                                                                 NSCollectionView.class, Nil);
    check(grid != nil && grid.selectionIndexPaths.count == 1 &&
          on_library_notes_selected_ids(lib).firstObject.longLongValue == alpha,
          "the grid shows the same selection");
    BOOL      all_cards   = grid.numberOfSections > 0 && [grid numberOfItemsInSection:0] == 3;
    NSInteger charlie_card = -1;
    NSMutableSet<NSString *> *card_titles = [NSMutableSet set];
    for (NSInteger i = 0; all_cards && i < 3; i++) {
        NSCollectionViewItem *item  = [grid itemAtIndexPath:[NSIndexPath indexPathForItem:i inSection:0]];
        NSImageView          *thumb = (NSImageView *)find_view(item.view, NSImageView.class, Nil);
        NSTextField          *title = (NSTextField *)find_view(item.view, NSTextField.class, Nil);
        all_cards = thumb.image != nil && thumb.image.size.width == on_look_thumb_size;
        if (title) [card_titles addObject:title.stringValue];
        if ([title.stringValue isEqualToString:@"Charlie"]) charlie_card = i;
    }
    all_cards = all_cards && [card_titles isEqualToSet:[NSSet setWithArray:@[@"Bravo renamed", @"Charlie", @"alpha"]]];
    check(all_cards, "every grid card is rendered, with the note's title under it");

    /* Group grid by: the cards in sections under headers, by the day,
     * week, month or year of the date the list is sorted by; none by
     * default. */
    gchar *group_was = on_app_config_get("grid_group");
    for (const char *const *g = (const char *const[]){ "day", "week", "month", "year", NULL }; *g != NULL; g++) {
        on_app_config_set("grid_group", *g);
        on_app_prefs_load(&app);
        on_library_refresh_all(lib);
        pump(0.3);
        NSView *header = [grid supplementaryViewForElementKind:NSCollectionElementKindSectionHeader
                                                   atIndexPath:[NSIndexPath indexPathForItem:0 inSection:0]];
        NSTextField *label = (NSTextField *)find_view(header, NSTextField.class, Nil);
        NSInteger cards_in_sections = 0;
        for (NSInteger sec = 0; sec < grid.numberOfSections; sec++) cards_in_sections += [grid numberOfItemsInSection:sec];
        gint64 now = (gint64)time(NULL);
        NSString *year  = [NSString stringWithFormat:@"%ld", (long)[NSCalendar.currentCalendar component:NSCalendarUnitYear fromDate:NSDate.date]];
        BOOL headed = strcmp(*g, "day") == 0   ? [label.stringValue isEqualToString:shared_ui_format_date(now, shared_ui_date_day)]
                    : strcmp(*g, "week") == 0  ? [label.stringValue hasPrefix:@"Week of "]
                    : strcmp(*g, "month") == 0 ? [label.stringValue hasSuffix:year] && label.stringValue.length > year.length + 3
                    :                            [label.stringValue isEqualToString:year];
        char msg[200];
        snprintf(msg, sizeof msg, "grid grouped by %s: every card is in a section, the first headed \"%s\"",
                 *g, label.stringValue.UTF8String);
        check(grid.numberOfSections >= 1 && cards_in_sections == 3 && header != nil && headed, msg);
    }
    on_app_config_set("grid_group", group_was);
    on_app_prefs_load(&app);
    g_free(group_was);
    on_library_refresh_all(lib);
    pump(0.3);
    check(grid.numberOfSections == 1 &&
          [grid supplementaryViewForElementKind:NSCollectionElementKindSectionHeader
                                    atIndexPath:[NSIndexPath indexPathForItem:0 inSection:0]] == nil,
          "grid ungrouped: one section, no header");
    /* The test has no app delegate, which validates app-scope items in the
     * app, so the toolbar item is validated the way the delegate does it. */
    NSToolbarItem *view_toggle = nil;
    for (NSToolbarItem *ti in lib.window.toolbar.items) {
        if ([ti.itemIdentifier isEqualToString:@"toggle-view"]) view_toggle = ti;
    }
    on_library_validate_command(lib, view_toggle);
    check(view_toggle.image == shared_ui_symbol(@"list.bullet", 0.0) &&
          [view_toggle.label isEqualToString:@"Show as List"],
          "in the grid, the view toggle's glyph and label offer the list");
    check(save_snapshots(lib.window, @"library-grid"), "grid snapshots written");
    BOOL follows = YES;
    for (NSInteger dark = 0; dark <= 1; dark++) {
        lib.window.appearance = [NSAppearance appearanceNamed:dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
        pump(0.3);
        NSCollectionViewItem *item  = [grid itemAtIndexPath:[NSIndexPath indexPathForItem:0 inSection:0]];
        NSImageView          *thumb = (NSImageView *)find_view(item.view, NSImageView.class, Nil);
        NSBitmapImageRep     *rep   = (NSBitmapImageRep *)thumb.image.representations.firstObject;
        NSColor *corner = [[rep colorAtX:rep.pixelsWide / 2 y:rep.pixelsHigh - 8]
                           colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
        follows = follows && corner != nil && (dark ? corner.redComponent < 0.5 : corner.redComponent > 0.5);
    }
    lib.window.appearance = nil;
    check(follows, "grid cards are re-rendered when the appearance changes");
    NSMenu *card_menu = grid.menu_handler([NSIndexPath indexPathForItem:charlie_card inSection:0]);
    check([validated_titles(lib, card_menu) isEqualToArray:@[@"Open", @"Pin", @"Export as HTML…",
                                                              @"Export as Markdown…", @"Add Tag", @"Move to Trash"]] &&
          on_library_notes_selected_ids(lib).firstObject.longLongValue == charlie,
          "a right click on a card selects it and offers Open, Pin, the exports, Add Tag and Move to Trash");
    on_library_run_command(lib, command_item(@"note-pin"));
    OnNoteMeta *m = on_db_note_get(app.db, charlie);
    NSMenuItem *pin = command_item(@"note-pin");
    on_library_validate_command(lib, pin);
    check(m && m->pinned && [pin.title isEqualToString:@"Unpin"], "Pin pins it, and the item then says Unpin");
    on_db_note_meta_free(m);
    {
        NSTableView *sidebar_table = (NSTableView *)find_view(lib.window.contentView, sidebar_class(), Nil);
        on_library_refresh_all(lib);
        pump(0.1);
        NSInteger all_row = sidebar_row(sidebar_table, @"All Notes"), pinned_row = sidebar_row(sidebar_table, @"Pinned Notes");
        check(all_row == 0 && pinned_row == 1, "the sidebar lists All Notes, then Pinned Notes");
    }
    on_library_run_command(lib, command_item(@"note-pin"));

    lib.grid_pref = NO;
    on_library_notes_refresh(lib);
    pump(0.1);
    table = pane_table(lib);
    check(table.selectedRowIndexes.count == 1 &&
          [cell_text(table, @"title", table.selectedRow) isEqualToString:@"Charlie"],
          "and back in the list the card's selection is the row's");

    /* The list's menu and drag. */
    NSMenu *row_menu = right_click(table, row_with_text(table, @"title", @"alpha"));
    check(row_menu != nil && [validated_titles(lib, open_menu(row_menu)) containsObject:@"Move to Trash"] &&
          on_library_notes_selected_ids(lib).firstObject.longLongValue == alpha,
          "a right click on a row selects it and shows the note menu");
    [table selectRowIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, 2)] byExtendingSelection:NO];
    row_menu = open_menu(right_click(table, 0));
    NSMenuItem *open_item = row_menu.itemArray.firstObject;
    [NSApp sendAction:open_item.action to:open_item.target from:open_item];
    pump(0.3);
    check(on_library_notes_selected_ids(lib).count == 2 &&
          editor_window_titled(cell_text(table, @"title", 0)) != nil &&
          editor_window_titled(cell_text(table, @"title", 1)) != nil,
          "a right click inside a selection keeps it, and Open opens every selected note");
    on_editor_close_all();
    pump(0.2);

    /* Add Tag: the submenu lists the tags the selection lacks (as Tasks'
     * task menu), and its item tags every selected note. */
    new_note_tagged("MenuTag", "Menu tag note\nbody");
    on_library_refresh_all(lib);
    pump(0.1);
    table = pane_table(lib);
    NSMutableIndexSet *pair = [NSMutableIndexSet indexSetWithIndex:(NSUInteger)row_with_text(table, @"title", @"alpha")];
    [pair addIndex:(NSUInteger)row_with_text(table, @"title", @"Charlie")];
    [table selectRowIndexes:pair byExtendingSelection:NO];
    row_menu = open_menu(right_click(table, row_with_text(table, @"title", @"alpha")));
    NSMenu *tag_menu = [row_menu itemWithTitle:@"Add Tag"].submenu;
    NSMutableArray<NSString *> *offered = [NSMutableArray array];
    for (NSMenuItem *item in tag_menu.itemArray) [offered addObject:item.title];
    check(tag_menu != nil && [offered containsObject:@"MenuTag"] && ![offered containsObject:@"Pane"] &&
          on_library_validate_command(lib, [tag_menu itemWithTitle:@"MenuTag"]),
          "Add Tag lists every tag the selected notes do not all carry (not Pane, which both have), enabled");
    on_library_run_command(lib, [tag_menu itemWithTitle:@"MenuTag"]);
    pump(0.1);
    check(note_has_tag(alpha, "MenuTag") && note_has_tag(charlie, "MenuTag") && !note_has_tag(bravo, "MenuTag") &&
          label_with_text(lib.window.contentView, @"Tagged 2 notes \u201cMenuTag\u201d") != nil,
          "choosing a tag gives it to every selected note and says so in the status bar");
    table = pane_table(lib);
    row_menu = open_menu(right_click(table, row_with_text(table, @"title", @"alpha")));
    [offered removeAllObjects];
    for (NSMenuItem *item in [row_menu itemWithTitle:@"Add Tag"].submenu.itemArray) [offered addObject:item.title];
    check(on_library_notes_selected_ids(lib).count == 2, "the selection survives the refresh");
    check(![offered containsObject:@"MenuTag"], "and the tag both notes now carry is no longer offered");
    const gchar *menu_tag = "MenuTag";
    on_note_remove_tags(&app, alpha, &menu_tag, 1);
    on_note_remove_tags(&app, charlie, &menu_tag, 1);
    on_library_refresh_all(lib);
    NSTextField *refreshing = label_with_text(lib.window.contentView, @"Refreshing Library\u2026");
    NSProgressIndicator *spinner = (NSProgressIndicator *)find_view(lib.window.contentView,
                                                                    NSProgressIndicator.class, Nil);
    check(refreshing != nil && !refreshing.hidden && spinner != nil && !spinner.hidden,
          "a library refresh says so in the status bar, with a spinner, before the panes are rebuilt");
    pump(on_look_refresh_hold + 0.3);
    check(refreshing.hidden && spinner.hidden, "and takes them down once the refresh is over");
    table = pane_table(lib);
    [table selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row_with_text(table, @"title", @"alpha")]
       byExtendingSelection:NO];
    NSPasteboard *pb = [NSPasteboard pasteboardWithUniqueName];
    [pb clearContents];
    [pb writeObjects:@[[table.dataSource tableView:table pasteboardWriterForRow:0],
                       [table.dataSource tableView:table pasteboardWriterForRow:1]]];
    NSArray<NSNumber *> *dragged = on_library_drag_read(pb);
    check(dragged.count == 2, "dragging two rows drags both notes");
    [pb releaseGlobally];

    /* Export: the selected note, then every note, into a folder (the
     * folder picker before it is the system's and is not driven here). */
    NSString *out = [@(check_data_dir()) stringByAppendingPathComponent:@"export-md"];
    [NSFileManager.defaultManager removeItemAtPath:out error:nil];
    [NSFileManager.defaultManager createDirectoryAtPath:out withIntermediateDirectories:YES attributes:nil error:nil];
    NSArray<NSNumber *> *chosen = on_library_notes_selected_ids(lib);
    gint written = on_library_export(lib, ON_EXPORT_MARKDOWN, chosen, out);
    NSArray<NSString *> *files = [NSFileManager.defaultManager subpathsOfDirectoryAtPath:out error:nil];
    BOOL alpha_md = NO;
    for (NSString *f in files) alpha_md |= [f.lastPathComponent hasPrefix:@"alpha"] && [f hasSuffix:@".md"];
    check(chosen.count == 1 && written == 1 && alpha_md && answer_panel(@"OK"),
          "Export as Markdown writes the selected note and says so in a tool panel");
    NSString *all = [@(check_data_dir()) stringByAppendingPathComponent:@"export-html"];
    [NSFileManager.defaultManager removeItemAtPath:all error:nil];
    [NSFileManager.defaultManager createDirectoryAtPath:all withIntermediateDirectories:YES attributes:nil error:nil];
    written = on_library_export(lib, ON_EXPORT_HTML, nil, all);
    NSUInteger html = 0;
    for (NSString *f in [NSFileManager.defaultManager subpathsOfDirectoryAtPath:all error:nil])
        html += [f hasSuffix:@".html"];
    check(written > 1 && html >= (NSUInteger)written && answer_panel(@"OK"),
          "Export All as HTML writes every note");

    /* Navigation drops the selection. */
    on_library_sidebar_select(lib, on_sb_all, 0);
    pump(0.1);
    check(on_library_notes_selected_ids(lib).count == 0, "selecting another sidebar row starts with nothing selected");

    /* Comfortable density. */
    on_db_tag_set_emoji(app.db, pane_id, "🧪");
    app.comfortable_list = TRUE;
    on_library_refresh_all(lib);
    on_library_sidebar_select(lib, on_sb_tag, pane_id);
    pump(0.1);
    table = pane_table(lib);
    NSInteger arow = row_with_text(table, @"title", @"alpha");
    NSView *title_cell = [table viewAtColumn:[table columnWithIdentifier:@"title"] row:arow makeIfNecessary:YES];
    NSTextField *tag_label = label_with_text(title_cell, @"🧪  Pane");
    check(table.rowHeight == on_look_row_comfortable_h && tag_label != nil &&
          tag_label.font.pointSize == on_look_tag_line_font &&
          label_with_text(title_cell, @"alpha").font.pointSize == NSFont.systemFontSize &&
          label_with_text(title_cell, @"the preview line") == nil,
          "Comfortable rows show the note's tags with their emojis under the system-font title, 11 pt and dimmed");
    on_db_tag_set_emoji(app.db, pane_id, "");
    app.comfortable_list = FALSE;
    on_library_refresh_all(lib);

    /* Trash: the menu, and Restore. */
    [table selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)arow] byExtendingSelection:NO];
    on_library_run_command(lib, command_item(@"delete-note"));
    on_library_sidebar_select(lib, on_sb_trash, 0);
    pump(0.1);
    table = pane_table(lib);
    NSMenu *trash_menu = right_click(table, row_with_text(table, @"title", @"alpha"));
    check([validated_titles(lib, open_menu(trash_menu)) isEqualToArray:@[@"Open", @"Restore", @"Delete Permanently"]],
          "in the Trash the note menu offers Open, Restore and Delete Permanently");
    on_library_run_command(lib, command_item(@"note-restore"));
    pump(0.1);
    check(!id_in(on_db_trash_note_ids(app.db), alpha) &&
          label_with_text(lib.window.contentView, @"Restored 1 note") != nil,
          "Restore takes the note out of the Trash and says so");

    /* Action Items. */
    new_note_tagged("Pane", "Tasks\n! Zeta task\n! Alpha task");
    on_library_refresh_all(lib);
    on_library_sidebar_select(lib, on_sb_actions, 0);
    pump(0.2);
    table = pane_table(lib);
    check([visible_columns(table) isEqualToArray:@[@"done", @"tags", @"action", @"due"]],
          "Action Items shows Done, Tags, Action and Due Date");
    {
        NSInteger dated = -1;
        for (NSInteger r = 0; r < table.numberOfRows && dated < 0; r++)
            if (cell_text(table, @"due", r).length) dated = r;
        check(fits_pane(table) && dated >= 0 && shows_whole(table, @"due", dated) &&
              shows_whole(table, @"tags", 0),
              "Action Items' Tags and Due Date fit their content, whole, and Action takes the rest");
        /* A long item in a narrow column: one line, cut short with "…". */
        NSTableCellView *cell  = [table viewAtColumn:[table columnWithIdentifier:@"action"] row:0
                                     makeIfNecessary:YES];
        NSTextField     *label = cell.textField;
        NSString        *kept  = label.stringValue;
        label.stringValue = [@"" stringByPaddingToLength:400 withString:@"a long action item " startingAtIndex:0];
        label.attributedStringValue = [[NSAttributedString alloc] initWithString:label.stringValue
            attributes:[label.attributedStringValue attributesAtIndex:0 effectiveRange:NULL]];
        NSParagraphStyle *style = [label.attributedStringValue attribute:NSParagraphStyleAttributeName
                                                                 atIndex:0 effectiveRange:NULL];
        CGFloat one = [label.cell cellSizeForBounds:NSMakeRect(0, 0, 1000, 1000)].height;
        CGFloat cut = [label.cell cellSizeForBounds:NSMakeRect(0, 0, 80, 1000)].height;
        check(style.lineBreakMode == NSLineBreakByTruncatingTail && cut == one,
              "an action item too long for its column stays on one line, cut short with an ellipsis");
        label.stringValue = kept;
        [table reloadData];
    }
    check(on_library_notes_selected_ids(lib).count == 0, "and has no note selection");
    table.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"action" ascending:YES]];
    NSInteger a_row = row_with_text(table, @"action", @"Alpha task");
    NSInteger z_row = row_with_text(table, @"action", @"Zeta task");
    check(a_row >= 0 && z_row > a_row && [cell_text(table, @"tags", a_row) isEqualToString:@"Pane"],
          "Action items sort by their text and show their note's tags");

    NSTableCellView *box_cell = [table viewAtColumn:[table columnWithIdentifier:@"done"] row:a_row makeIfNecessary:YES];
    NSButton *box = (NSButton *)box_cell.subviews.firstObject;
    check([box isKindOfClass:NSButton.class] && box.controlSize == NSControlSizeSmall &&
          fabs(NSMidX(box.frame) - NSMidX(box_cell.bounds)) < 1.0,
          "the done checkbox is small and centred in its cell, as Tasks'");
    [box performClick:nil];
    pump(0.1);
    a_row = row_with_text(table, @"action", @"Alpha task");
    NSTableCellView *done_cell = [table viewAtColumn:[table columnWithIdentifier:@"action"] row:a_row
                                     makeIfNecessary:YES];
    check(app.show_done_actions && a_row >= 0 &&
          [done_cell.textField.attributedStringValue attribute:NSStrikethroughStyleAttributeName atIndex:0
                                                effectiveRange:NULL] != nil,
          "ticking an item strikes its text through while completed items are shown");
    {
        /* The line is the label's most-inked pixel row: it should sit
         * half the x-height above the baseline (the label is flipped). */
        NSTextField      *label = done_cell.textField;
        NSBitmapImageRep *rep   = [label bitmapImageRepForCachingDisplayInRect:label.bounds];
        [label cacheDisplayInRect:label.bounds toBitmapImageRep:rep];
        CGFloat   scale = rep.pixelsHigh / NSHeight(label.bounds);
        NSInteger best = -1, best_n = 0;
        for (NSInteger y = 0; y < rep.pixelsHigh; y++) {
            NSInteger n = 0;
            for (NSInteger x = 0; x < rep.pixelsWide; x++) n += [rep colorAtX:x y:y].alphaComponent > 0.5;
            if (n > best_n) { best_n = n; best = y; }
        }
        NSFont *font = [label.attributedStringValue attribute:NSFontAttributeName atIndex:0
                                               effectiveRange:NULL] ?: label.font;
        CGFloat want = label.firstBaselineOffsetFromTop - font.xHeight / 2.0;
        check(best >= 0 && fabs((best + 0.5) / scale - want) <= 1.0,
              "a completed item's strike runs through the middle of its lowercase letters");
    }
    check(save_snapshots(lib.window, @"library-actions"), "Action Items snapshots written");
    on_library_run_command(lib, command_item(@"toggle-done"));
    pump(0.1);
    table = pane_table(lib);
    NSMenuItem *done_item = command_item(@"toggle-done");
    on_library_validate_command(lib, done_item);
    check(row_with_text(table, @"action", @"Alpha task") < 0 && [done_item.title isEqualToString:@"Show Completed"],
          "Hide Completed hides it, and the item then says Show Completed");
    on_library_run_command(lib, command_item(@"toggle-done"));
    pump(0.1);
    table = pane_table(lib);

    z_row = row_with_text(table, @"action", @"Zeta task");
    double_click(table, z_row, @"due");
    pump(0.2);
    check(answer_panel(@"Set"), "a double-click on a due date asks for it in a tool panel");
    pump(0.1);
    gint64 midnight = (gint64)[NSCalendar.currentCalendar startOfDayForDate:NSDate.date].timeIntervalSince1970;
    z_row = row_with_text(table, @"action", @"Zeta task");
    NSTableCellView *due_cell = [table viewAtColumn:[table columnWithIdentifier:@"due"] row:z_row makeIfNecessary:YES];
    NSAttributedString *due_text = due_cell.textField.attributedStringValue;
    NSColor *tint = due_text.length ? [due_text attribute:NSForegroundColorAttributeName atIndex:0
                                           effectiveRange:NULL] : nil;
    __block NSColor *shown = nil;
    [[NSAppearance appearanceNamed:NSAppearanceNameAqua] performAsCurrentDrawingAppearance:^{
        shown = [tint colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    }];
    check(action_due("Zeta task") == midnight && shown != nil &&
          fabs(shown.redComponent - shared_look_due_today.light.r) < 0.01 &&
          fabs(shown.greenComponent - shared_look_due_today.light.g) < 0.01 &&
          fabs(shown.blueComponent - shared_look_due_today.light.b) < 0.01,
          "Set gives it today's date, shown in the due-today colour");

    double_click(table, z_row, @"action");
    pump(0.3);
    check(editor_window_titled(@"Tasks") != nil, "a double-click elsewhere opens the item's note");
    on_editor_close_all();
    pump(0.2);
    on_library_sidebar_select(lib, on_sb_all, 0);
}

/*
 * test_shell — the library window's toolbar says what each button does,
 * and a command that acts on the library opens it when it is closed.
 *
 * Inputs:
 *   lib — the library (its window on screen)
 */
static void
test_shell(NotesLibrary *lib)
{
    NSToolbarItem *media = nil;
    for (NSToolbarItem *item in lib.window.toolbar.items)
        if ([item.itemIdentifier isEqualToString:@"media"]) media = item;
    NSTextField *path_label = nil;
    for (NSView *v in lib.window.contentView.subviews)
        if ([v isKindOfClass:NSTextField.class] && [((NSTextField *)v).stringValue isEqualToString:@"All Notes"])
            path_label = (NSTextField *)v;
    check(path_label != nil && status_text_centred(path_label),
          "the library's status text is 11 pt and centred in its bar");
    check([media.toolTip isEqualToString:@"Show every image in the listed notes as thumbnails"],
          "toolbar buttons have GTK's tooltips");

    gboolean shown = app.show_done_actions;
    [lib.window close];
    pump(0.3);
    check(!lib.window.visible, "the library window can be closed");
    on_library_run_command(lib, command_item(@"toggle-done"));
    pump(0.3);
    check(lib.window.visible && app.show_done_actions == !shown,
          "a library command from the menu bar opens the closed library window, then runs");
    on_library_run_command(lib, command_item(@"toggle-done"));
}

/*
 * test_secondary_windows — the four WPH windows open, display correctly,
 * and release their resources on close.
 *
 * Inputs:
 *   lib — the library (must have a window on screen)
 */
static void
test_secondary_windows(NotesLibrary *lib)
{
    /* Settings window ─────────────────────────────────────────────────── */
    __weak NSWindow *weak_settings = nil;
    @autoreleasepool {
        /* Open via the registered command — its identifier is "preferences". */
        NSMenuItem *pref_item = [[NSMenuItem alloc] initWithTitle:@"Preferences…"
                                                           action:NULL
                                                    keyEquivalent:@""];
        pref_item.identifier = @"preferences";
        on_library_run_command(lib, pref_item);
        pump(0.3);

        /* Find it among visible windows. */
        NSWindow *settings_win = nil;
        for (NSWindow *w in NSApp.windows) {
            if (w.visible && [w.title isEqualToString:@"Settings"]) {
                settings_win = w;
                break;
            }
        }
        check(settings_win != nil, "the settings window opens on 'preferences' command");
        check(![settings_win isKindOfClass:NSPanel.class] && !(settings_win.styleMask & NSWindowStyleMaskUtilityWindow),
              "Settings is a standard window");
        NSView *root = settings_win.contentView;
        check(label_with_text(root, @"Appearance") && label_with_text(root, @"Editor") &&
              label_with_text(root, @"Apple Calendar") && label_with_text(root, @"Apple Notes") &&
              !label_with_text(root, @"Database") && !label_with_text(root, @"AI Features"),
              "it has the sections Appearance, Editor, Apple Calendar and Apple Notes; no Database (camb.io Database Manager's), no AI Features");
        check(save_snapshots(settings_win, @"settings"), "settings snapshots written");
        NSStackView *column = (NSStackView *)find_view(root, NSStackView.class, Nil);
        check(fabs(NSWidth(root.frame) - column.fittingSize.width - 20) < 1 ||
              NSWidth(root.frame) - column.fittingSize.width > 20,
              "Settings opens 20 pt wider than its content");
        NSScrollView *settings_scroll = (NSScrollView *)root;
        check(settings_scroll.documentView.flipped && NSMinY(settings_scroll.documentVisibleRect) < 1 &&
              label_with_text(root, @"Appearance") != nil &&
              NSIntersectsRect(settings_scroll.documentVisibleRect,
                               [label_with_text(root, @"Appearance") convertRect:label_with_text(root, @"Appearance").bounds
                                                                         toView:settings_scroll.documentView]),
              "Settings opens scrolled to the top");

        NSButton *bold = button_titled(root, @"Bold titles in comfortable list density");
        check(app.bold_list_titles && bold.state == NSControlStateValueOn,
              "a checkbox whose default is on starts ticked");
        NSButton *counts = button_titled(root, @"Show note counts next to views and tags");
        gboolean counts_was = app.sidebar_counts;
        [counts performClick:nil];
        check(app.sidebar_counts == !counts_was && on_app_config_get_bool("sidebar_counts", counts_was) == !counts_was,
              "ticking a checkbox writes its setting and OnApp follows");
        [counts performClick:nil];

        NSPopUpButton *density = (NSPopUpButton *)view_with_identifier(root, @"density");
        gboolean density_was = app.comfortable_list;
        [density selectItemAtIndex:density_was ? 0 : 1];
        [density sendAction:density.action to:density.target];
        check(app.comfortable_list == !density_was, "List density switches Compact and Comfortable");
        [density selectItemAtIndex:density_was ? 1 : 0];
        [density sendAction:density.action to:density.target];

        weak_settings = settings_win;
        [settings_win close];
    }
    pump(0.3);
    check(weak_settings == nil, "closed settings window is deallocated");

    /* Search window ───────────────────────────────────────────────────── */
    __weak NSWindow *weak_search = nil;
    @autoreleasepool {
        on_search_window_open(lib, NO, nil);
        pump(0.3);

        NSWindow *search_win = nil;
        for (NSWindow *w in NSApp.windows) {
            if (w.visible && [w.title isEqualToString:@"Search Notes"]) {
                search_win = w;
                break;
            }
        }
        check(search_win != nil, "the search window opens via on_search_window_open");
        check([search_win isKindOfClass:NSPanel.class] &&
              (search_win.styleMask & NSWindowStyleMaskUtilityWindow) && !((NSPanel *)search_win).floatingPanel,
              "it is a tool window with the small title bar, and does not float over editors");
        pump(0.2);
        check(search_win.windowController != nil, "its controller stays alive while it is open");
        NSView      *root   = search_win.contentView;
        NSTextField *query  = (NSTextField *)view_with_identifier(root, @"search-query");
        NSTextField *status = (NSTextField *)view_with_identifier(root, @"search-status");
        NSTableView *hits   = (NSTableView *)find_view(root, NSTableView.class, Nil);
        NSButton    *exact  = button_titled(root, @"Case sensitive");
        NSButton    *regex  = button_titled(root, @"Regular expression");
        BOOL (^search)(NSString *) = ^BOOL(NSString *text) {
            query.stringValue = text;
            [NSApp sendAction:query.action to:query.target from:query];
            for (int i = 0; i < 40 && [status.stringValue isEqualToString:@"Searching…"]; i++) pump(0.05);
            return ![status.stringValue isEqualToString:@"Searching…"];
        };
        check(exact != nil && regex != nil && button_titled(root, @"All Notes").state == NSControlStateValueOn,
              "it offers Case sensitive and Regular expression, and starts on All Notes");
        query.stringValue = @"Smoke";
        pump(0.5);
        check(hits.numberOfRows == 0, "typing alone does not search");
        check(search(@"smoke NOTE") && hits.numberOfRows > 0 && [status.stringValue hasSuffix:@"es"] == (hits.numberOfRows != 1),
              "Return searches every word, ignoring case, and counts the matches");
        check(save_snapshots(search_win, @"search"), "search snapshots written");
        exact.state = NSControlStateValueOn;
        check(search(@"smoke NOTE") && hits.numberOfRows == 0 && [status.stringValue isEqualToString:@"0 matches"],
              "Case sensitive finds nothing for the wrong case");
        exact.state = NSControlStateValueOff;
        regex.state = NSControlStateValueOn;
        check(search(@"Sm.ke n") && hits.numberOfRows > 0, "a regular expression matches");
        check(search(@"(") && [status.stringValue hasPrefix:@"Bad pattern:"], "a bad pattern is reported");
        regex.state = NSControlStateValueOff;
        check(search(@"") && [status.stringValue isEqualToString:@"Type something to search for."],
              "an empty query asks for one");
        search(@"smoke -nothingmatchesthis");
        NSTableCellView *first = hits.numberOfRows > 0 ? [hits viewAtColumn:0 row:0 makeIfNecessary:YES] : nil;
        NSString        *title = first.textField.stringValue.lastPathComponent;
        [first layoutSubtreeIfNeeded];
        check(first != nil && fabs(NSMidY(first.textField.frame) - NSMidY(first.bounds)) < 1.0,
              "a result's text is centred vertically in its row");
        check(hits.rowHeight == on_look_row_h && hits.intercellSpacing.height ==
              ((NSTableView *)find_view(lib.window.contentView, NSTableView.class, sidebar_class())).intercellSpacing.height,
              "result rows are as tall as the library list's compact rows");
        [hits selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
        [search_win makeFirstResponder:query];
        [search_win makeFirstResponder:hits];
        check(hits.selectedRowIndexes.count == 1, "leaving the query for the results keeps the selected result");
        [hits keyDown:return_key(search_win)];
        pump(0.3);
        check(title.length > 0 && editor_window_titled(title) != nil,
              "Return opens the selected result in an editor");
        on_editor_close_all();
        pump(0.2);
        [search_win setContentSize:NSMakeSize(612, 333)];
        weak_search = search_win;
        [search_win close];
    }
    pump(0.3);
    check(weak_search == nil, "closed search window is deallocated");

    /* Search Here and Find start on the selection when it is a tag. */
    @autoreleasepool {
        OnTag *pane_tag = on_db_tag_find(app.db, "Pane");
        gint64 pane     = pane_tag != NULL ? pane_tag->id : 0;
        on_db_tag_free(pane_tag);
        on_library_sidebar_select(lib, on_sb_tag, pane);
        on_library_run_command(lib, command_item(@"find"));
        pump(0.3);
        NSWindow *scoped_win = nil;
        for (NSWindow *w in NSApp.windows)
            if (w.visible && [w.title isEqualToString:@"Search Notes"]) scoped_win = w;
        check(NSEqualSizes(scoped_win.contentView.frame.size,
                           NSMakeSize(on_look_search_win_w, on_look_search_win_h)) &&
              NSEqualSizes(scoped_win.contentMinSize, NSMakeSize(on_look_search_win_w, on_look_search_win_h)),
              "a search window opens at its minimum size, whatever size the last one was");
        NSView      *root   = scoped_win.contentView;
        NSTextField *query  = (NSTextField *)view_with_identifier(root, @"search-query");
        NSTextField *status = (NSTextField *)view_with_identifier(root, @"search-status");
        query.stringValue = @"body";
        [NSApp sendAction:query.action to:query.target from:query];
        for (int i = 0; i < 40 && [status.stringValue isEqualToString:@"Searching…"]; i++) pump(0.05);
        check(pane != 0 && button_titled(root, @"Selected Tag").state == NSControlStateValueOn &&
              [status.stringValue hasSuffix:@" in “#Pane”"],
              "Find on a selected tag searches that tag's notes, and says so");
        [scoped_win close];
        on_library_sidebar_select(lib, on_sb_all, 0);
    }
    pump(0.3);

    /* With every autorelease pool drained, an open search window still
     * answers: something owns its controller besides the pool. */
    {
        __weak id weak_controller = nil;
        __weak NSWindow *weak_win = nil;
        @autoreleasepool {
            on_search_window_open(lib, NO, nil);
            for (NSWindow *w in NSApp.windows) {
                if (w.visible && [w.title isEqualToString:@"Search Notes"]) weak_win = w;
            }
            weak_controller = weak_win.windowController;
        }
        pump(0.3);
        check(weak_controller != nil, "an open search window's controller outlives the autorelease pool");
        [weak_win close];
        pump(0.2);
    }

    /* A second search window can open concurrently. */
    @autoreleasepool {
        on_search_window_open(lib, YES, @"hello");
        on_search_window_open(lib, NO, nil);
        pump(0.3);
        NSInteger search_count = 0;
        for (NSWindow *w in NSApp.windows) {
            if (w.visible && [w.title isEqualToString:@"Search Notes"]) search_count++;
        }
        check(search_count == 2, "two concurrent search windows are independent");
        for (NSWindow *w in NSApp.windows) {
            if ([w.title isEqualToString:@"Search Notes"]) [w close];
        }
    }
    pump(0.3);

    /* Media window ────────────────────────────────────────────────────── */
    gint64 media_note = new_note("Media note");
    add_image(media_note);
    on_library_sidebar_select(lib, on_sb_all, 0);     /* the media scan covers the selection */
    __weak NSWindow *weak_media = nil;
    @autoreleasepool {
        NSMenuItem *media_item = [[NSMenuItem alloc] initWithTitle:@"Media"
                                                            action:NULL
                                                     keyEquivalent:@""];
        media_item.identifier = @"media";
        on_library_run_command(lib, media_item);
        pump(0.3);

        NSWindow *media_win = nil;
        for (NSWindow *w in NSApp.windows) {
            if (w.visible && [w.title isEqualToString:@"Media in All Notes"]) {
                media_win = w;
                break;
            }
        }
        check(media_win != nil, "the media window opens on 'media' command, titled with what it browses");
        NSTextField *media_status = (NSTextField *)view_with_identifier(media_win.contentView, @"media-status");
        for (int i = 0; i < 60 && [media_status.stringValue hasPrefix:@"Scanning"]; i++) pump(0.05);
        check(media_win.windowController != nil, "its controller stays alive while it is open");

        NSCollectionView *grid = (NSCollectionView *)find_view(media_win.contentView,
                                                               NSCollectionView.class, Nil);
        NotesImageViewer *viewer = (NotesImageViewer *)find_view(media_win.contentView, NotesImageViewer.class, Nil);
        NSInteger n_images = [grid numberOfItemsInSection:0];
        check(n_images > 0 && [media_status.stringValue hasPrefix:
                                 [NSString stringWithFormat:@"%ld image%s in ", (long)n_images, n_images == 1 ? "" : "s"]],
              "the scan fills the grid and counts the images");
        NSInteger media_cell = -1;
        for (NSInteger i = 0; i < n_images; i++) {
            NSCollectionViewItem *item = [grid itemAtIndexPath:[NSIndexPath indexPathForItem:i inSection:0]];
            if (item && label_with_text(item.view, @"Media note")) media_cell = i;
        }
        NSCollectionViewItem *media_item_view = media_cell >= 0
            ? [grid itemAtIndexPath:[NSIndexPath indexPathForItem:media_cell inSection:0]] : nil;
        check(media_item_view != nil && [media_item_view.view.toolTip hasPrefix:@"Media note\nImage 1 of 1"] &&
              media_item_view.imageView.image.size.width <= on_look_media_thumb,
              "each thumbnail is captioned and labelled with its note, and decoded at thumbnail size");
        check([viewer.caption_handler(media_cell) isEqualToString:@"Media note — image 1 of 1"],
              "the viewer's caption names the note and the image");
        check(save_snapshots(media_win, @"media"), "media snapshots written");
        check(grid.selectable && n_images > 0, "its thumbnails can be selected");
        grid.selectionIndexPaths = [NSSet setWithObject:[NSIndexPath indexPathForItem:0 inSection:0]];
        [grid keyDown:return_key(media_win)];
        pump(0.2);
        NSImageView *big = (NSImageView *)find_view(viewer, NSImageView.class, Nil);
        check(on_image_viewer_is_open((NotesImageViewer *)viewer) &&
              big.frame.size.width > on_look_media_thumb && big.image.size.width > on_look_media_thumb,
              "Return on a thumbnail opens the viewer with the picture bigger than its thumbnail");
        check(save_snapshots(media_win, @"media-viewer"), "media image viewer snapshots written");
        NSEvent *(^key)(unsigned short) = ^NSEvent *(unsigned short code) {
            unichar c = code == 123 ? NSLeftArrowFunctionKey : NSRightArrowFunctionKey;
            NSString *chars = [NSString stringWithCharacters:&c length:1];
            return [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0 timestamp:0
                                windowNumber:media_win.windowNumber context:nil characters:chars
                 charactersIgnoringModifiers:chars isARepeat:NO keyCode:code];
        };
        [media_win sendEvent:key(123)];
        check(on_image_viewer_index(viewer) == 0, "Left on the first picture stays there: no wrap-around");
        [media_win sendEvent:key(124)];
        check(on_image_viewer_index(viewer) == 1, "Right steps to the next picture");
        NSEvent *(^press)(NSPoint) = ^NSEvent *(NSPoint p) {
            return [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:[viewer convertPoint:p toView:nil]
                                 modifierFlags:0 timestamp:0 windowNumber:media_win.windowNumber context:nil
                                   eventNumber:0 clickCount:1 pressure:1];
        };
        NSView *nav_row = label_with_text(viewer, @"Next").superview;
        NSRect  nav     = [nav_row convertRect:nav_row.bounds toView:viewer];
        [viewer mouseDown:press(NSMakePoint(NSMaxX(nav) - 2, NSMidY(nav)))];
        check(!nav_row.hidden && on_image_viewer_index(viewer) == 2,
              "a click on the right half of Previous | Next steps forward");
        [viewer mouseDown:press(NSMakePoint(5, 5))];
        check(!on_image_viewer_is_open(viewer), "a click on the backdrop closes the viewer");
        on_image_viewer_open(viewer, 0);
        NSEvent *escape = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
                                      modifierFlags:0 timestamp:0
                                       windowNumber:media_win.windowNumber context:nil
                                         characters:@"\033" charactersIgnoringModifiers:@"\033"
                                          isARepeat:NO keyCode:53];
        [media_win sendEvent:escape];
        check(!on_image_viewer_is_open((NotesImageViewer *)viewer), "and Escape in the window closes it");
        weak_media = media_win;
        [media_win setContentSize:NSMakeSize(640, 480)];
        [media_win close];
    }
    pump(0.3);
    gint media_w = 0, media_h = 0;
    on_app_config_get_size("media_win_w", "media_win_h", &media_w, &media_h);
    check(weak_media == nil && media_w == 640 && media_h == 480,
          "closed media window is deallocated and its size kept");
}

/*
 * editor_cycles — open and close the editor of a note, again and again.
 *
 * Inputs:
 *   note_id — the note
 *   n       — how many times
 *   keep    — nil; or an array that is given each editor's controller,
 *             keeping it alive as a leak would (the check's control)
 */
static void
editor_cycles(gint64 note_id, int n, NSMutableArray *keep)
{
    for (int i = 0; i < n; i++) {
        @autoreleasepool {
            on_editor_window_open(&app, note_id, NotesEditorRevealNone, 0, nil);
            pump(0.05);
            if (keep) [keep addObject:editor_window_titled(@"Heap note").windowController];
            on_editor_close_all();
        }
        pump(0.05);
    }
}

/*
 * test_heap — once the caches are warm, open/close cycles on an
 * image-bearing note must not grow the heap.
 */
static void
test_heap(void)
{
    gint64 note_id = new_note("Heap note\nwith a picture");
    add_image(note_id);
    editor_cycles(note_id, HEAP_CYCLES, nil);      /* warm the caches (see HEAP_CYCLES) */
    size_t before = heap_in_use();
    editor_cycles(note_id, HEAP_CYCLES, nil);
    size_t after  = heap_in_use();
    long   growth = (long)after - (long)before;
    printf("     heap in use: %zu -> %zu bytes over %d cycles (%ld per cycle)\n",
           before, after, HEAP_CYCLES, growth / HEAP_CYCLES);
    check(growth < (long)HEAP_CYCLES * HEAP_SLACK_PER_CYCLE,
          "forty editor open/close cycles do not grow the heap");

    /* The control: the same cycles with every editor kept alive must fail
     * the same check.  A check that cannot fail proves nothing. */
    @autoreleasepool {
        NSMutableArray *leaked = [NSMutableArray array];
        before = heap_in_use();
        editor_cycles(note_id, HEAP_CYCLES, leaked);
        growth = (long)heap_in_use() - (long)before;
        printf("     control (every editor kept): %ld bytes per cycle\n", growth / HEAP_CYCLES);
        check(leaked.count == HEAP_CYCLES && growth >= (long)HEAP_CYCLES * HEAP_SLACK_PER_CYCLE,
              "control: leaking the editors does fail the heap check");
    }
    pump(0.3);
}

/*
 * test_image_rule_control — the control for the image-region check: do the
 * forbidden thing once (an image view with no frame, given the bundled
 * full-size artwork, sized only by constraints) and see that the check
 * notices.  A check that cannot fail proves nothing.
 *
 * Inputs:
 *   window — a window on screen to put the view in
 */
static void
test_image_rule_control(NSWindow *window)
{
    @autoreleasepool {
        NSImage *full = [[NSImage alloc] initWithContentsOfURL:sample_image_url()];
        NSImageView *bad = [[NSImageView alloc] init];
        bad.image = full;
        bad.translatesAutoresizingMaskIntoConstraints = NO;
        [window.contentView addSubview:bad];
        [NSLayoutConstraint activateConstraints:@[
            [bad.widthAnchor constraintEqualToConstant:24],
            [bad.heightAnchor constraintEqualToConstant:24],
            [bad.topAnchor constraintEqualToAnchor:window.contentView.topAnchor],
            [bad.leadingAnchor constraintEqualToAnchor:window.contentView.leadingAnchor],
        ]];
        [window displayIfNeeded];
        pump(0.5);
        mach_vm_size_t largest = largest_image_region();
        printf("     control (zero-frame image view, full-size image): %llu KB region\n",
               largest / 1024);
        check(largest >= IMAGE_REGION_LIMIT,
              "control: the forbidden pattern does produce a megabyte image region");
        [bad removeFromSuperview];
    }
}

/*
 * outside_sql — another app's write: run SQL on its own connection, with
 * the task id of a uid bound as ?1.
 *
 * Inputs:
 *   other — the other connection
 *   uid   — the item
 *   sql   — one statement
 */
static void
outside_sql(OnDatabase *other, gint64 uid, const char *sql)
{
    sqlite3_stmt *st = NULL;
    sqlite3_prepare_v2(other->handle, sql, -1, &st, NULL);
    sqlite3_bind_int64(st, 1, uid);
    sqlite3_step(st);
    sqlite3_finalize(st);
}

/*
 * outside_insert — another writer (an agent) rewrites a note: a prefix put
 * in front of one block, saved through the core on its own connection.
 *
 * Inputs:
 *   other  — the other connection
 *   note   — the note
 *   block  — the block to prefix
 *   prefix — the text
 */
static void
outside_insert(OnDatabase *other, gint64 note, guint block, const char *prefix)
{
    OnDocument *doc = on_note_document_load(other, note);
    OnPos       at  = { block, -1, 0 };
    on_document_insert_text(doc, at, prefix, strlen(prefix), 0);
    on_note_document_save(other, note, doc, TRUE, NULL);
    on_document_free(doc);
}

/*
 * test_outside_changes — the pull and an outside rewrite with the note
 * OPEN: a task renamed in another app is reconciled into the live document
 * (caret, selection and scroll unmoved; undoable; saved at once); a note
 * rewritten by another writer reloads when the editor has no unsaved
 * edits, and with unsaved edits keeps them and offers Reload.
 */
static void
test_outside_changes(void)
{
    OnDatabase *other = on_db_open(app.db->path, NULL);
    gint64 note = new_note("Outside\n! Rename me live due 2026-11-02\nsecond line\nthird line");
    GList *items = on_db_action_list_for_note(app.db, note);
    gint64 uid   = ((OnActionItem *)items->data)->uid;
    on_db_action_list_free(items);
    on_action_sync_poll(&app);

    on_editor_window_open(&app, note, NotesEditorRevealNone, 0, nil);
    pump(0.3);
    NSWindow      *window = editor_window_titled(@"Outside");
    NSScrollView  *scroll = (NSScrollView *)find_view(window.contentView, NSScrollView.class, Nil);
    NotesNoteView *view   = scroll.documentView;
    on_note_view_feed_key(view, on_key_down, 0, on_mod_command);
    on_note_view_feed_key(view, on_key_end, 0, 0);
    for (int i = 0; i < 4; i++) on_note_view_feed_key(view, on_key_left, 0, on_mod_shift);
    OnPos     caret  = on_note_view_caret(view);
    NSString *chosen = on_note_view_selected_text(view);
    NSPoint   origin = scroll.contentView.bounds.origin;

    outside_sql(other, uid, "UPDATE tasks SET title = 'Renamed while open' WHERE id ="
                            " (SELECT task_id FROM note_task WHERE uid = ?1)");
    check(on_action_sync_poll(&app), "open note: the poll sees the other app's rename");
    OnDocument *live = on_note_view_document(view);
    check(strcmp(on_document_block(live, text_line(1))->text->text->str, "! Renamed while open due 2026-11-02") == 0,
          "open note: the rename is reconciled into the live document");
    gchar *body = on_db_note_body_text(app.db, note);
    check(body != NULL && strstr(body, "Renamed while open") != NULL,
          "open note: and saved at once, with its baseline");
    g_free(body);
    OnPos now = on_note_view_caret(view);
    check(now.block == caret.block && now.offset == caret.offset &&
          [on_note_view_selected_text(view) isEqualToString:chosen] &&
          NSEqualPoints(scroll.contentView.bounds.origin, origin),
          "open note: the caret, the selection and the scroll position stay");
    on_note_view_undo(view);
    check(strcmp(on_document_block(live, text_line(1))->text->text->str, "! Rename me live due 2026-11-02") == 0,
          "open note: the reconcile is one undo step");
    pump(1.8);
    sqlite3_stmt *st = NULL;
    sqlite3_prepare_v2(app.db->handle, "SELECT t.title FROM tasks t JOIN note_task n ON n.task_id = t.id"
                       " WHERE n.uid = ?", -1, &st, NULL);
    sqlite3_bind_int64(st, 1, uid);
    check(sqlite3_step(st) == SQLITE_ROW && strcmp((const char *)sqlite3_column_text(st, 0), "Rename me live") == 0,
          "open note: the undo is an edit, saved and pushed back to the task");
    sqlite3_finalize(st);

    /* Another writer rewrites the note; no unsaved edits here: reload.     */
    on_action_sync_poll(&app);
    outside_insert(other, note, text_line(2), "agent: ");
    on_action_sync_poll(&app);
    live = on_note_view_document(view);
    check(g_str_has_prefix(on_document_block(live, text_line(2))->text->text->str, "agent: second line"),
          "outside rewrite, nothing unsaved: the open editor reloads the note");

    /* With unsaved edits: they are kept, and Reload is offered.            */
    on_note_view_feed_key(view, on_key_down, 0, on_mod_command);
    on_note_view_feed_key(view, on_key_end, 0, 0);
    on_note_view_feed_text(view, " mine");
    outside_insert(other, note, text_line(2), "second agent: ");
    on_action_sync_poll(&app);
    live = on_note_view_document(view);
    check(g_str_has_suffix(on_document_block(live, text_line(3))->text->text->str, " mine") &&
          answer_panel(@"Keep Mine"),
          "outside rewrite, unsaved edits: they stay, and a tool panel offers Reload / Keep Mine");
    pump(1.8);
    body = on_db_note_body_text(app.db, note);
    check(body != NULL && strstr(body, " mine") != NULL && strstr(body, "second agent") == NULL,
          "Keep Mine: the editor's version replaces the other writer's");
    g_free(body);

    on_note_view_feed_text(view, " again");
    outside_insert(other, note, text_line(2), "third agent: ");
    on_action_sync_poll(&app);
    check(answer_panel(@"Reload"), "a second outside rewrite asks again");
    live = on_note_view_document(view);
    body = on_db_note_body_text(app.db, note);
    check(g_str_has_prefix(on_document_block(live, text_line(2))->text->text->str, "third agent: ") &&
          !g_str_has_suffix(on_document_block(live, text_line(3))->text->text->str, " again") &&
          body != NULL && strstr(body, "third agent") != NULL,
          "Reload: the other writer's version is shown and kept");
    g_free(body);

    on_editor_close_notes(&note, 1);
    pump(0.2);
    on_db_close(other);
}

static void (*library_refresh)(OnApp *app);   /* the library's own hook  */
static int  refreshes_in_txn;        /* library refreshes made inside a write
                                        transaction (must stay 0)           */

/*
 * refresh_recorder — OnApp.notify_notes_changed while the sync tests run:
 * note a refresh made while a write transaction is open, then do it.
 *
 * Inputs:
 *   a — the application context
 */
static void
refresh_recorder(OnApp *a)
{
    if (sqlite3_get_autocommit(a->db->handle) == 0) refreshes_in_txn++;
    library_refresh(a);
}

/*
 * task_title_of — the title of the task behind a uid, on the app's
 * connection.
 *
 * Inputs:
 *   uid — the item
 *
 * Output: a new string ("" when there is none); g_free it.
 */
static gchar *
task_title_of(gint64 uid)
{
    gchar        *title = NULL;
    sqlite3_stmt *st    = NULL;
    sqlite3_prepare_v2(app.db->handle, "SELECT t.title FROM tasks t JOIN note_task n ON n.task_id = t.id"
                       " WHERE n.uid = ?", -1, &st, NULL);
    sqlite3_bind_int64(st, 1, uid);
    if (sqlite3_step(st) == SQLITE_ROW) title = g_strdup((const char *)sqlite3_column_text(st, 0));
    sqlite3_finalize(st);
    return title != NULL ? title : g_strdup("");
}

/*
 * test_open_note_sync — the pull and the save with the note OPEN:
 *   - a title the line refuses (blank; ending in a due date) leaves the
 *     open line alone and the line's text goes back to the task at once
 *     (live_save pushes every line);
 *   - the pull refreshes no UI inside its transaction, and an editor whose
 *     pull transaction rolls back stays dirty: check_outside does not
 *     reload over its text, and the autosave writes it later;
 *   - a rewrite by another writer in the same second to the same size is
 *     still seen (the blob hash): the dirty editor's autosave writes
 *     nothing and the changed-outside panel asks.
 */
static void
test_open_note_sync(void)
{
    OnDatabase *other = on_db_open(app.db->path, NULL);
    gint64 note = new_note("Open sync\n! Keep this title\nsecond line\nthird line");
    GList *items = on_db_action_list_for_note(app.db, note);
    gint64 uid   = ((OnActionItem *)items->data)->uid;
    on_db_action_list_free(items);
    on_action_sync_poll(&app);
    library_refresh          = app.notify_notes_changed;
    app.notify_notes_changed = refresh_recorder;
    refreshes_in_txn         = 0;

    on_editor_window_open(&app, note, NotesEditorRevealNone, 0, nil);
    pump(0.3);
    NSWindow      *window = editor_window_titled(@"Open sync");
    NSScrollView  *scroll = (NSScrollView *)find_view(window.contentView, NSScrollView.class, Nil);
    NotesNoteView *view   = scroll.documentView;
    OnDocument    *live   = on_note_view_document(view);

    static const char *const refused[] = {
        "UPDATE tasks SET title = '' WHERE id = (SELECT task_id FROM note_task WHERE uid = ?1)",
        "UPDATE tasks SET title = 'Looks dated due 2026-01-01'"
        " WHERE id = (SELECT task_id FROM note_task WHERE uid = ?1)",
    };
    for (guint i = 0; i < G_N_ELEMENTS(refused); i++) {
        outside_sql(other, uid, refused[i]);
        on_action_sync_poll(&app);
        gchar *title = task_title_of(uid);
        GArray *pending = on_db_action_pending(app.db, 0);
        check(strcmp(on_document_block(live, text_line(1))->text->text->str, "! Keep this title") == 0 &&
              strcmp(title, "Keep this title") == 0 && pending->len == 0,
              i == 0 ? "open note: a blank title is refused; the line's text goes back to the task at once"
                     : "open note: a title ending in a due date is refused; the line's text goes back");
        g_array_unref(pending);
        g_free(title);
    }
    check(refreshes_in_txn == 0, "open note: the pull refreshes nothing inside its transaction");

    /* The pull's transaction rolls back (here: its caller's, as an edit
     * from the Action Items view does when a later step fails).           */
    on_note_view_feed_key(view, on_key_down, 0, on_mod_command);
    on_note_view_feed_key(view, on_key_end, 0, 0);
    on_note_view_feed_text(view, " kept");
    outside_sql(other, uid, "UPDATE tasks SET title = 'Renamed, rolled back'"
                            " WHERE id = (SELECT task_id FROM note_task WHERE uid = ?1)");
    gboolean own = FALSE;
    check(on_db_txn_begin(app.db, &own) && own && on_action_sync_note(&app, note),
          "rolled back: the pull rewrites and writes the open note inside the caller's transaction");
    on_db_txn_end(app.db, own, FALSE);
    app.check_editors(&app);
    gchar *body = on_db_note_body_text(app.db, note);
    check(strcmp(on_document_block(live, text_line(1))->text->text->str, "! Renamed, rolled back") == 0 &&
          g_str_has_suffix(on_document_block(live, text_line(3))->text->text->str, " kept") &&
          body != NULL && strstr(body, " kept") == NULL,
          "rolled back: the editor keeps its text (no reload over it); nothing was stored");
    g_free(body);
    pump(1.8);
    body = on_db_note_body_text(app.db, note);
    gchar *title = task_title_of(uid);
    check(body != NULL && strstr(body, " kept") != NULL && strstr(body, "Renamed, rolled back") != NULL &&
          strcmp(title, "Renamed, rolled back") == 0,
          "rolled back: the editor stayed dirty and its autosave stores everything");
    g_free(body);
    g_free(title);
    on_action_sync_poll(&app);

    /* Same second, same size: only the hash tells.                         */
    on_note_view_feed_text(view, " mine");
    OnNoteStamp before;
    on_db_note_stamp(app.db, note, &before);
    OnDocument *theirs = on_note_document_load(other, note);
    OnPos       at     = { text_line(2), -1, 0 };
    on_document_delete_text(theirs, at, 1);
    on_document_insert_text(theirs, at, "S", 1, 0);
    on_note_document_save(other, note, theirs, TRUE, NULL);
    on_document_free(theirs);
    sqlite3_stmt *st = NULL;
    sqlite3_prepare_v2(other->handle, "UPDATE notes SET updated_at = ? WHERE id = ?", -1, &st, NULL);
    sqlite3_bind_int64(st, 1, before.updated_at);
    sqlite3_bind_int64(st, 2, note);
    sqlite3_step(st);
    sqlite3_finalize(st);
    OnNoteStamp after;
    on_db_note_stamp(app.db, note, &after);
    check(after.updated_at == before.updated_at && after.size == before.size && after.hash != before.hash,
          "same-second rewrite: same updated_at and size, another hash");
    pump(1.8);                       /* the autosave fires before any poll  */
    body = on_db_note_body_text(app.db, note);
    check(body != NULL && strstr(body, "Second line") != NULL && strstr(body, " mine") == NULL,
          "same-second rewrite: the dirty editor's autosave does not overwrite it");
    g_free(body);
    /* While the panel waits, the pull leaves the note alone: no rollback,
     * no failure retried every tick; the answer runs it.                   */
    outside_sql(other, uid, "UPDATE tasks SET title = 'Renamed while asking'"
                            " WHERE id = (SELECT task_id FROM note_task WHERE uid = ?1)");
    on_action_sync_poll(&app);
    GArray *pending = on_db_action_pending(app.db, 0);
    check(app.live_held(&app, note) && pending->len == 1 && !app.pull_failed &&
          strcmp(on_document_block(live, text_line(1))->text->text->str, "! Renamed, rolled back") == 0,
          "panel up: the pull leaves the note alone, and that is no failure to retry");
    g_array_unref(pending);
    check(answer_panel(@"Keep Mine"), "same-second rewrite: the changed-outside panel asks");
    pending = on_db_action_pending(app.db, 0);
    check(!app.live_held(&app, note) && pending->len == 0 &&
          strcmp(on_document_block(live, text_line(1))->text->text->str, "! Renamed while asking") == 0,
          "the answer runs the pull: the rename reaches the kept version");
    g_array_unref(pending);
    pump(1.8);
    body = on_db_note_body_text(app.db, note);
    check(body != NULL && strstr(body, " mine") != NULL && strstr(body, "Renamed while asking") != NULL,
          "Keep Mine: the editor's version is then saved over it, deliberately");
    g_free(body);

    app.notify_notes_changed = library_refresh;
    on_editor_close_notes(&note, 1);
    pump(0.2);
    on_db_close(other);
}

/*
 * main — run the test.
 *
 * Output: 0 when every check held.
 */
int
main(void)
{
    @autoreleasepool {
        check_data_dir();
        on_app_config_init();
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];

        check(check_create_db() && on_app_open_db(&app, NULL), "the test database opens");
        on_app_prefs_load(&app);
        new_note("First note\n! Something to do due 2026-12-01");

        NotesLibrary *lib = on_library_create(&app);
        on_commands_install();
        on_editor_install(&app);
        on_library_window_install(lib);
        on_library_commands_install(lib);
        on_library_notes_install(lib);
        on_settings_install(lib);
        on_search_install(lib);
        on_media_install(lib);
        check(app.open_note != NULL && app.live_document != NULL && app.live_edited != NULL &&
              app.live_held != NULL && app.live_save != NULL && app.check_editors != NULL && app.flush_editors != NULL &&
              app.notify_notes_changed != NULL && app.notify_note_saved != NULL &&
              app.notify_status != NULL && app.notify_outside_commit != NULL,
              "the modules install the hooks the core calls");

        test_library(lib);
        test_editor();
        test_outside_changes();
        test_open_note_sync();
        test_editor_commands();
        test_shrink_repaint();
        test_previous_meeting();
        test_inline_image();
        test_file_attachment();
        test_drop_last_line();
        test_accessibility();
        test_strike_snapshot();
        test_action_colour();
        test_layout_speed();
        test_tag_suggestions();
        test_pointer();
        test_edit_tag(lib);
        test_editor_tags(lib);
        test_trash(lib);
        test_sidebar(lib);
        test_day_planner(lib);
        test_notes_pane(lib);
        test_shell(lib);
        test_secondary_windows(lib);

        test_heap();

        pump(0.3);
        mach_vm_size_t largest = largest_image_region();
        printf("     largest decoded-image region: %llu KB\n", largest / 1024);
        check(largest < IMAGE_REGION_LIMIT,
              "no megabyte image region: icons are decoded at display size into framed views");
        test_image_rule_control(lib.window);

        on_app_shutdown(&app);
        check(app.db == NULL, "shutdown closes the database");
    }
    return check_result();
}
