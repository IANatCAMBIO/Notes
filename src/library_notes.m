/*
 * library_notes.m — the library's notes pane: the notes
 * of the current selection as a list or a grid, and the Action Items list
 * that replaces them while that sidebar row is selected.
 *
 * Specification: the GTK build's src/library_window.c —
 * refresh_notes, render_note_thumb and the thumbnail fill, the column
 * layout, the per-note menu, refresh_actions and the due-date dialog.
 *
 *   List          Title, Tags, Modified, Created; sortable headers (the
 *                 sort drives the grid too, Modified newest first by
 *                 default); headers reorder; a header menu shows and hides
 *                 columns; the layout persists in "list_columns"; Tags,
 *                 Modified and Created fit their content and Title takes
 *                 the rest (fit_columns:full:, as in Tasks).  Compact
 *                 or Comfortable density (bold title, its tags with emojis dimmed under it).
 *   Grid          square cards rendered as GTK renders them — a card, the
 *                 first image, the body text — on the main thread in short
 *                 slices, only while the grid shows; the bold title under
 *                 each card.
 *   Selection     ONE selection by note id, shared by both views, kept
 *                 across content refreshes; a navigation starts empty.
 *   Action Items  Done, Tags (the note's), Action, Due Date; sortable, reorderable,
 *                 persisted in "action_columns", fitted as the list's;
 *                 text cut short with "…", never wrapped; done items struck through
 *                 (or hidden: show_done_actions); due dates tinted by
 *                 local day; a double-click on a due date sets it in a tool
 *                 panel, anywhere else opens the note at the item.
 *
 * Both views open a note on a double-click or Return (activation.h), drag
 * notes (on_library_drag_item) and show the per-note menu on a right click.
 */

#import "library_notes.h"

#import "activation.h"
#import "commands.h"
#import "editor_window.h"
#import "library_commands.h"
#import "library_sidebar.h"
#import "library_window.h"
#import "look.h"
#import "ui_util.h"

#include "action_edit.h"
#include "app_core.h"
#include "config.h"
#include "db.h"
#include "image_io.h"
#include "paint.h"
#include "serialize.h"

#include <glib.h>

/* ── Sizes and limits ───────────────────────────────────────────────────── */

/* Column fitting is shared_ui_fit_columns (as Tasks' list); these are the
 * columns' floors. */
static const CGFloat fill_col_min_w   = 120.0;   /* Title, Action: the floor        */
static const CGFloat fit_col_min_w    = 40.0;    /* Tags, Modified, Created, Due    */

/* Body text a grid card shows at most. */
static const gint card_text_chars = 300;

/* A card's first image is decoded at most this many pixels on a side. */
static const int card_decode_px = 512;

/* A card's padding around the thumbnail, and its title's height (2 lines). */
static const CGFloat card_pad     = 6.0;
static const CGFloat card_title_h = 34.0;

/* ── Records ────────────────────────────────────────────────────────────── */

/* One note of the list and grid. */
@interface NotesNoteRecord : NSObject
@property (nonatomic, assign) gint64    note_id;
@property (nonatomic, copy)   NSString *title;
@property (nonatomic, copy)   NSString *tags;       /* "Salt, Stride"; "" for none */
@property (nonatomic, copy)   NSString *modified;
@property (nonatomic, copy)   NSString *created;
@property (nonatomic, copy)   NSString *tag_line;   /* tags with emojis, as Tasks' rows; "" = none */
@property (nonatomic, assign) gint64    updated_at;
@property (nonatomic, assign) gint64    created_at;
@end

@implementation NotesNoteRecord
@end

/* One row of Action Items. */
@interface NotesActionRecord : NSObject
@property (nonatomic, assign) gint64    uid;
@property (nonatomic, assign) gint64    note_id;
@property (nonatomic, assign) gint      ord;
@property (nonatomic, copy)   NSString *text;
@property (nonatomic, copy)   NSString *tags;       /* its note's, "Salt, Stride" */
@property (nonatomic, assign) BOOL      done;
@property (nonatomic, assign) gint64    due;        /* local midnight; 0 = none */
@end

@implementation NotesActionRecord
@end

/* A rendered grid card, for the note's modification time and appearance. */
@interface NotesCardEntry : NSObject
@property (nonatomic, assign) gint64   updated_at;
@property (nonatomic, assign) BOOL     dark;
@property (nonatomic, strong) NSImage *image;
@end

@implementation NotesCardEntry
@end

/* ── Text helpers ──────────────────────────────────────────────────────── */

/*
 * due_text — a due date as Action Items shows it, "Jun 3, 2026".
 *
 * Inputs:
 *   due — local-midnight UNIX time; 0 = none
 *
 * Output: the text; empty for none.
 */
static NSString *
due_text(gint64 due)
{
    return due ? shared_ui_format_date(due, shared_ui_date_day) : @"";
}

/*
 * due_colour — a due date's tint by local calendar day: passed red, today
 * yellow, ahead green (GTK on_action_due_bind).
 *
 * Inputs:
 *   due — local-midnight UNIX time (not 0)
 *
 * Output: the dynamic colour.
 */
static NSColor *
due_colour(gint64 due)
{
    NSCalendar *cal   = NSCalendar.currentCalendar;
    NSDate     *today = [cal startOfDayForDate:NSDate.date];
    NSDate     *day   = [cal startOfDayForDate:[NSDate dateWithTimeIntervalSince1970:(double)due]];
    NSComparisonResult order = [day compare:today];
    return shared_ui_color(order == NSOrderedAscending ? shared_look_due_overdue
                     : order == NSOrderedSame      ? shared_look_due_today : shared_look_due_ahead);
}

/*
 * tag_emojis — the emoji of every tag, for the tag line under a title.
 *
 * Inputs:
 *   db — the database
 *
 * Output: lower-cased tag name → emoji, for the tags that have one.
 */
static NSDictionary<NSString *, NSString *> *
tag_emojis(OnDatabase *db)
{
    NSMutableDictionary<NSString *, NSString *> *emojis = [NSMutableDictionary dictionary];
    GList *all = on_db_tag_list(db, ON_TAGS_CARRIED);
    for (GList *l = all; l != NULL; l = l->next) {
        const OnTag *t = l->data;
        if (t->emoji != NULL && t->emoji[0] != '\0') emojis[@(t->name).lowercaseString] = @(t->emoji);
    }
    on_db_tag_list_free(all);
    return emojis;
}

/*
 * tag_line — a note's tags as its list row shows them under the title:
 * each tag's emoji and name (shared_ui_tag_label), side by side.
 *
 * Inputs:
 *   tags   — the note's tag names, "Salt, Stride"; "" for none
 *   emojis — tag_emojis' map
 *
 * Output: the line; "" for none.
 */
static NSString *
tag_line(NSString *tags, NSDictionary<NSString *, NSString *> *emojis)
{
    NSMutableArray<NSString *> *labels = [NSMutableArray array];
    for (NSString *name in [tags componentsSeparatedByString:@", "]) {
        if (name.length > 0) [labels addObject:shared_ui_tag_label(emojis[name.lowercaseString], name)];
    }
    return [labels componentsJoinedByString:@"    "];
}

/*
 * note_record — one row of the notes pane from a note's stored data.
 *
 * Inputs:
 *   m       — the note's metadata
 *   tags    — its tag names, comma-separated, or NULL for none
 *   emojis  — tag_emojis' map
 *
 * Output: the new record.
 */
static NotesNoteRecord *
note_record(const OnNoteMeta *m, const gchar *tags, NSDictionary<NSString *, NSString *> *emojis)
{
    NotesNoteRecord *r = [[NotesNoteRecord alloc] init];
    r.note_id    = m->id;
    r.title      = @(m->title ?: "");
    r.updated_at = m->updated_at;
    r.created_at = m->created_at;
    r.modified   = shared_ui_format_date(m->updated_at, shared_ui_date_list);
    r.created    = shared_ui_format_date(m->created_at, shared_ui_date_list);
    r.tags       = tags != NULL ? @(tags) : @"";
    r.tag_line   = tag_line(r.tags, emojis);
    return r;
}

/*
 * casecmp — case-insensitive comparison, nil as empty.
 *
 * Inputs:
 *   a, b — the strings
 *
 * Output: the order.
 */
static NSComparisonResult
casecmp(NSString *a, NSString *b)
{
    return [a ?: @"" localizedCaseInsensitiveCompare:b ?: @""];
}

/*
 * note_order — the list's (and grid's) order for a column key: ascending
 * is the natural order (an earlier time first, as Tasks sorts); equal
 * tags fall back to the title.
 *
 * Inputs:
 *   key — "title", "tags", "modified" or "created"
 *   a,b — the records
 *
 * Output: the order.
 */
static NSComparisonResult
note_order(NSString *key, id ra, id rb)
{
    NotesNoteRecord *a = ra, *b = rb;
    if ([key isEqualToString:@"title"]) return casecmp(a.title, b.title);
    if ([key isEqualToString:@"tags"]) {
        NSComparisonResult r = casecmp(a.tags, b.tags);
        return r != NSOrderedSame ? r : casecmp(a.title, b.title);
    }
    gint64 ta = [key isEqualToString:@"created"] ? a.created_at : a.updated_at;
    gint64 tb = [key isEqualToString:@"created"] ? b.created_at : b.updated_at;
    return ta < tb ? NSOrderedAscending : ta > tb ? NSOrderedDescending : NSOrderedSame;
}

/*
 * action_order — Action Items' order for a column key: open items first;
 * tags and text alphabetically; the soonest due date first, undated last
 * (GTK cmp_action_*).
 *
 * Inputs:
 *   key — "done", "tags", "action" or "due"
 *   a,b — the records
 *
 * Output: the order.
 */
static NSComparisonResult
action_order(NSString *key, id ra, id rb)
{
    NotesActionRecord *a = ra, *b = rb;
    if ([key isEqualToString:@"done"])
        return a.done == b.done ? NSOrderedSame : a.done ? NSOrderedDescending : NSOrderedAscending;
    if ([key isEqualToString:@"tags"])   return casecmp(a.tags, b.tags);
    if ([key isEqualToString:@"action"])  return casecmp(a.text, b.text);
    gint64 da = a.due ? a.due : G_MAXINT64, db = b.due ? b.due : G_MAXINT64;
    return da < db ? NSOrderedAscending : da > db ? NSOrderedDescending : NSOrderedSame;
}

/*
 * newest_first — the list's default sort: Modified, descending.
 *
 * Output: the descriptor.
 */
static NSSortDescriptor *
newest_first(void)
{
    return [NSSortDescriptor sortDescriptorWithKey:@"modified" ascending:NO];
}

/*
 * sorted_by — records in a sort's order; a stable sort, so equal keys keep
 * the listing's order.
 *
 * Inputs:
 *   records — the records
 *   sd      — the sort (its key picks the column)
 *   order   — the column order (note_order or action_order)
 *
 * Output: the sorted records.
 */
static NSArray *
sorted_by(NSArray *records, NSSortDescriptor *sd, NSComparisonResult (*order)(NSString *, id, id))
{
    return [records sortedArrayWithOptions:NSSortStable usingComparator:^NSComparisonResult(id a, id b) {
        NSComparisonResult r = order(sd.key, a, b);
        return sd.ascending ? r : (NSComparisonResult)-r;
    }];
}

/* ── Column layout (shared by the list and Action Items) ─────────────────── */

/* One column of a table: its stable key, header, header-menu label, the
 * width it starts at, and whether it takes the leftover width. */
/* How a column is sized: by hand only (the checkbox), to its content
 * (fit_columns:full:), or with what the others leave (Title, Action). */
typedef enum { column_fixed, column_fit, column_fill } column_role_t;

typedef struct {
    NSString * __unsafe_unretained key;
    NSString * __unsafe_unretained title;
    NSString * __unsafe_unretained menu_label;
    CGFloat                        width;
    column_role_t                  role;
} column_spec_t;

static const column_spec_t note_columns[] = {
    { @"title",    @"Title",    @"Title",    240, column_fill },
    { @"tags",     @"Tags",     @"Tags",     140, column_fit  },
    { @"modified", @"Modified", @"Modified", 140, column_fit  },
    { @"created",  @"Created",  @"Created",  140, column_fit  },
};

static const column_spec_t action_columns[] = {
    { @"done",    @"",         @"Done",     28,  column_fixed },   /* shared_look_check_col_w */
    { @"tags",    @"Tags",     @"Tags",     120, column_fit   },
    { @"action",  @"Action",   @"Action",   260, column_fill  },
    { @"due",     @"Due Date", @"Due Date", 110, column_fit   },
};

/*
 * add_columns — give a table its columns, each sortable by its key, the
 * headers reorderable, the rows flat and full width (as Files has them).
 * A column's role is kept in its resizing mask: a fill column autoresizes,
 * a fitted one is resized by the user only, a fixed one not at all
 * (fit_columns:full: reads it back).
 *
 * Inputs:
 *   table — the table
 *   specs — the columns
 *   n     — how many
 */
static void
add_columns(NSTableView *table, const column_spec_t *specs, size_t n)
{
    for (size_t i = 0; i < n; i++) {
        NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:specs[i].key];
        col.title        = specs[i].title;
        col.width = specs[i].width;
        switch (specs[i].role) {
        case column_fixed:
            col.minWidth     = specs[i].width;
            col.resizingMask = NSTableColumnNoResizing;
            break;
        case column_fit:
            col.minWidth     = fit_col_min_w;
            col.resizingMask = NSTableColumnUserResizingMask;
            break;
        case column_fill:
            col.minWidth     = fill_col_min_w;
            col.resizingMask = NSTableColumnAutoresizingMask | NSTableColumnUserResizingMask;
            break;
        }
        col.sortDescriptorPrototype = [NSSortDescriptor sortDescriptorWithKey:specs[i].key ascending:YES];
        [table addTableColumn:col];
    }
    table.columnAutoresizingStyle = NSTableViewUniformColumnAutoresizingStyle;
    table.allowsColumnReordering  = YES;
    table.style                   = NSTableViewStylePlain;
}

/*
 * apply_layout — put back a table's saved column order and visibility
 * ("key:1,key:0,…" in display order), the default when none is saved;
 * unknown keys are skipped and at least one column stays visible (GTK
 * view_columns_install).
 *
 * Inputs:
 *   table    — the table
 *   cfg_key  — its ini key ("list_columns" / "action_columns")
 *   fallback — the default layout
 */
static void
apply_layout(NSTableView *table, const char *cfg_key, const char *fallback)
{
    gchar    *cfg    = on_app_config_get(cfg_key);
    NSString *layout = cfg && *cfg ? @(cfg) : @(fallback);
    g_free(cfg);
    NSInteger at = 0;
    for (NSString *entry in [layout componentsSeparatedByString:@","]) {
        NSArray<NSString *> *kv = [entry componentsSeparatedByString:@":"];
        NSInteger from = [table columnWithIdentifier:kv.firstObject];
        if (from < at) continue;          /* unknown, or listed twice */
        [table moveColumn:from toColumn:at];
        table.tableColumns[(NSUInteger)at].hidden = kv.count > 1 && [kv[1] isEqualToString:@"0"];
        at++;
    }
    BOOL any = NO;
    for (NSTableColumn *c in table.tableColumns) any |= !c.hidden;
    if (!any) table.tableColumns.firstObject.hidden = NO;
}

/*
 * saved_sort — a table's remembered sort (its ini key: "modified" for
 * ascending, "-modified" for descending), or a default.
 *
 * Inputs:
 *   table    — the table (its columns' keys)
 *   cfg_key  — its ini key ("list_sort" / "action_sort")
 *   fallback — the sort when none is saved; nil for none
 *
 * Output: the descriptor, or nil.
 */
static NSSortDescriptor *
saved_sort(NSTableView *table, const char *cfg_key, NSSortDescriptor *fallback)
{
    gchar *cfg = on_app_config_get(cfg_key);
    if (cfg == NULL || *cfg == '\0') {
        g_free(cfg);
        return fallback;
    }
    BOOL      ascending = cfg[0] != '-';
    NSString *key       = @(cfg + (ascending ? 0 : 1));
    g_free(cfg);
    return [table columnWithIdentifier:key] >= 0
         ? [NSSortDescriptor sortDescriptorWithKey:key ascending:ascending] : fallback;
}

/*
 * persist_sort — remember a table's sort under its ini key (see
 * saved_sort); no sort clears the key.
 *
 * Inputs:
 *   table   — the table
 *   cfg_key — its ini key
 */
static void
persist_sort(NSTableView *table, const char *cfg_key)
{
    NSSortDescriptor *sd = table.sortDescriptors.firstObject;
    on_app_config_set(cfg_key, sd ? [NSString stringWithFormat:@"%@%@", sd.ascending ? @"" : @"-", sd.key].UTF8String
                                  : NULL);
}

/*
 * persist_layout — write a table's column order and visibility to its ini
 * key.
 *
 * Inputs:
 *   table   — the table
 *   cfg_key — its ini key
 */
static void
persist_layout(NSTableView *table, const char *cfg_key)
{
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSTableColumn *c in table.tableColumns)
        [parts addObject:[NSString stringWithFormat:@"%@:%d", c.identifier, c.hidden ? 0 : 1]];
    on_app_config_set(cfg_key, [parts componentsJoinedByString:@","].UTF8String);
}

/* ── Grid cards ─────────────────────────────────────────────────────────── */

/*
 * card_body — what a card shows under its image: the note's text after
 * its tag line and its title line, blank lines dropped at the start, at most
 * card_text_chars characters (GTK render_note_thumb).
 *
 * Inputs:
 *   doc — the note
 *
 * Output: the text.
 */
static NSString *
card_body(const OnDocument *doc)
{
    gchar       *text = on_document_plain_text(doc);
    const gchar *body = strchr(text, '\n');   /* past the tag line        */
    body = body ? body + 1 : "";
    while (*body == '\n') body++;
    const gchar *nl = strchr(body, '\n');
    body = nl ? nl + 1 : "";
    while (*body == '\n') body++;
    const gchar *p = body;
    for (gint n = 0; *p && n < card_text_chars; n++) p = g_utf8_next_char(p);
    NSString *cut = [[NSString alloc] initWithBytes:body length:(NSUInteger)(p - body)
                                           encoding:NSUTF8StringEncoding] ?: @"";
    g_free(text);
    return cut;
}

/*
 * render_card — a note's grid card: a square on_look_thumb_size card in
 * the card colour with a 1 pt border and on_look_thumb_radius corners, its
 * first image (decoded capped at card_decode_px) fitted into the top, never
 * enlarged, then its body text, small and grey, clipped to the card (GTK
 * render_note_thumb).  Rendered
 * once into a bitmap at the screen's scale.  Runs on a worker.
 *
 * Inputs:
 *   db      — the worker's own connection
 *   note_id — the note
 *   dark    — render for a dark appearance
 *   scale   — the backing scale factor
 *
 * Output: the image.
 */
static NSImage *
render_card(OnDatabase *db, gint64 note_id, BOOL dark, CGFloat scale)
{
    const CGFloat sz  = on_look_thumb_size;
    OnDocument   *doc = on_note_document_load(db, note_id);   /* NULL: unreadable */
    CGImageRef    img = NULL;
    GBytes       *png = doc ? on_document_image_nth(doc, 0, NULL) : NULL;
    if (png) {
        gsize n;
        const guint8 *bytes = g_bytes_get_data(png, &n);
        img = on_image_decode_capped(bytes, n, card_decode_px);
    }
    NSString *body = doc ? card_body(doc) : @"";
    on_document_free(doc);

    /* Core Graphics and Core Text only: this runs on a worker, and AppKit's
     * drawing state (NSGraphicsContext, NSString drawing) is not for one.
     * The bitmap's own y-up coordinates throughout.                         */
    size_t          px  = (size_t)ceil(sz * scale);
    CGColorSpaceRef cs  = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef    ctx = CGBitmapContextCreate(NULL, px, px, 8, 0, cs,
                                                    (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (ctx == NULL) {
        CGImageRelease(img);
        return nil;
    }
    CGContextScaleCTM(ctx, scale, scale);

    /* Rounded: the corners outside the curve stay transparent, so the
     * grid's background (or the selection) shows there.                    */
    on_paint_rounded_rect(ctx, (on_rect_t){ 0, 0, sz, sz }, on_look_thumb_radius,
                          shared_look_pick(on_look_card, dark),
                          shared_look_pick(on_look_card_border, dark), 1.0);

    CGFloat top = card_pad;          /* used from the card's top edge down */
    if (img) {
        CGFloat iw = CGImageGetWidth(img), ih = CGImageGetHeight(img);
        CGFloat k  = MIN(MIN(on_look_thumb_image_w / iw, on_look_thumb_image_h / ih), 1.0);
        CGFloat dw = iw * k, dh = ih * k;
        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
        CGContextDrawImage(ctx, CGRectMake((sz - dw) / 2.0, sz - top - dh, dw, dh), img);
        CGImageRelease(img);
        top += dh + 4;
    }

    CGFloat text_h = sz - top - card_pad;
    if (text_h > 0 && body.length > 0) {
        shared_rgba_t tc    = shared_look_pick(on_look_card_text, dark);
        CTFontRef  font  = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, on_look_thumb_text_font, NULL);
        CGColorRef color = CGColorCreateSRGB(tc.r, tc.g, tc.b, tc.a);
        NSAttributedString *text = [[NSAttributedString alloc] initWithString:body attributes:@{
            (__bridge id)kCTFontAttributeName:            (__bridge id)font,
            (__bridge id)kCTForegroundColorAttributeName: (__bridge id)color,
        }];
        CTFramesetterRef setter = CTFramesetterCreateWithAttributedString((__bridge CFAttributedStringRef)text);
        CGPathRef        box    = CGPathCreateWithRect(CGRectMake(card_pad, card_pad, sz - 2 * card_pad, text_h), NULL);
        CTFrameRef       frame  = CTFramesetterCreateFrame(setter, CFRangeMake(0, 0), box, NULL);
        CGContextSetTextMatrix(ctx, CGAffineTransformIdentity);
        CTFrameDraw(frame, ctx);       /* only the lines that fit the box */
        CFRelease(frame);
        CGPathRelease(box);
        CFRelease(setter);
        CGColorRelease(color);
        CFRelease(font);
    }

    CGImageRef out = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (out == NULL) return nil;
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:out];
    CGImageRelease(out);
    rep.size = NSMakeSize(sz, sz);
    NSImage *image = [[NSImage alloc] initWithSize:rep.size];
    [image addRepresentation:rep];
    return image;
}

static void cards_appearance_changed(void);

/*
 * NotesCardView — a grid card: the thumbnail and, under it, the bold
 * title; a selected card sits on the selection colour.
 */
@interface NotesCardView : NSView
@property (nonatomic, strong) NSImageView *thumb;
@property (nonatomic, strong) NSTextField *title;
@property (nonatomic, assign) BOOL         selected;
@end

@implementation NotesCardView

/*
 * initWithFrame: — the card's two parts.
 *
 * Inputs:
 *   frame — the item's frame
 *
 * Output: the view.
 */
- (instancetype)
initWithFrame:(NSRect)frame
{
    if (!(self = [super initWithFrame:frame])) return nil;
    CGFloat sz = on_look_thumb_size;
    _thumb = shared_ui_image_view(nil, sz, sz);
    _thumb.translatesAutoresizingMaskIntoConstraints = NO;
    _title = [NSTextField wrappingLabelWithString:@""];
    _title.font                 = [NSFont boldSystemFontOfSize:shared_look_ui_font];
    _title.alignment            = NSTextAlignmentCenter;
    _title.maximumNumberOfLines = 2;
    _title.lineBreakMode        = NSLineBreakByTruncatingTail;
    _title.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_thumb];
    [self addSubview:_title];
    [NSLayoutConstraint activateConstraints:@[
        [_thumb.topAnchor     constraintEqualToAnchor:self.topAnchor constant:card_pad],
        [_thumb.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [_thumb.widthAnchor   constraintEqualToConstant:sz],
        [_thumb.heightAnchor  constraintEqualToConstant:sz],
        [_title.topAnchor     constraintEqualToAnchor:_thumb.bottomAnchor constant:4],
        [_title.widthAnchor   constraintEqualToConstant:sz],
        [_title.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
    ]];
    return self;
}

/*
 * drawRect: — the selection behind a selected card.
 *
 * Inputs:
 *   dirty — the area to draw (unused)
 */
- (void)
drawRect:(NSRect)dirty
{
    if (!self.selected) return;
    [NSColor.selectedContentBackgroundColor setFill];
    [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:6 yRadius:6] fill];
}

/*
 * viewDidChangeEffectiveAppearance — light and dark cards differ: the
 * grid re-renders its cards for the new appearance.
 */
- (void)
viewDidChangeEffectiveAppearance
{
    [super viewDidChangeEffectiveAppearance];
    cards_appearance_changed();
}

/*
 * setSelected: — show or stop showing the card selected.
 *
 * Inputs:
 *   selected — YES when selected
 */
- (void)
setSelected:(BOOL)selected
{
    _selected = selected;
    self.title.textColor = selected ? NSColor.alternateSelectedControlTextColor : NSColor.labelColor;
    self.needsDisplay = YES;
}

@end

/*
 * NotesGridHeader — a grid section's header (Group grid by): the group's
 * name, small and bold, over the pane's background.
 */
@interface NotesGridHeader : NSView
@property (nonatomic, strong) NSTextField *label;
@end

@implementation NotesGridHeader

/*
 * initWithFrame: — the label, inset as the cards are.
 *
 * Inputs:
 *   frame — the initial frame
 *
 * Output: the view.
 */
- (instancetype)
initWithFrame:(NSRect)frame
{
    if (!(self = [super initWithFrame:frame])) return nil;
    _label = [NSTextField labelWithString:@""];
    _label.font      = [NSFont boldSystemFontOfSize:shared_look_ui_font];
    _label.textColor = NSColor.secondaryLabelColor;
    _label.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:_label];
    [NSLayoutConstraint activateConstraints:@[
        [_label.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:2 * card_pad],
        [_label.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
    ]];
    return self;
}

@end

/*
 * NotesCardItem — the grid item of one note.
 */
@interface NotesCardItem : NSCollectionViewItem
@end

@implementation NotesCardItem

/*
 * loadView — the card view.
 */
- (void)
loadView
{
    self.view = [[NotesCardView alloc] initWithFrame:NSZeroRect];
}

/*
 * setSelected: — the card follows the item's selection.
 *
 * Inputs:
 *   selected — YES when selected
 */
- (void)
setSelected:(BOOL)selected
{
    [super setSelected:selected];
    ((NotesCardView *)self.view).selected = selected;
}

@end

/* ── The pane ───────────────────────────────────────────────────────────── */

@interface NotesNotesPane : NSObject <NSTableViewDataSource, NSTableViewDelegate,
                                      NSCollectionViewDataSource, NSCollectionViewDelegate,
                                      NSMenuDelegate>
@property (nonatomic, weak)   NotesLibrary         *lib;
@property (nonatomic, strong) NSView               *view;          /* the pane */
@property (nonatomic, strong) SharedTable *list;
@property (nonatomic, strong) NotesActivatingGrid  *grid;
@property (nonatomic, strong) SharedTable *actions;
@property (nonatomic, strong) NSScrollView         *list_scroll;
@property (nonatomic, strong) NSScrollView         *grid_scroll;
@property (nonatomic, strong) NSScrollView         *actions_scroll;
@property (nonatomic, strong) NSArray<NotesNoteRecord *>   *records;
@property (nonatomic, strong) NSArray<NSNumber *>  *group_starts;  /* the grid's sections: each one's
                                                                    * first record (regroup) */
@property (nonatomic, strong) NSArray<NSString *>  *group_titles;  /* ... and its header */
@property (nonatomic, strong) NSArray<NotesActionRecord *> *action_records;
@property (nonatomic, strong) NSMutableOrderedSet<NSNumber *> *selected;   /* note ids */
@property (nonatomic, assign) on_sb_kind_t  shown_kind;
@property (nonatomic, assign) gint64        shown_id;
@property (nonatomic, assign) BOOL          shown_any;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NotesCardEntry *> *cards;
@property (nonatomic, strong) NSMutableOrderedSet<NSNumber *> *card_queue;
@property (nonatomic, assign) BOOL          card_busy;     /* a worker is rendering */
@property (nonatomic, assign) NSUInteger    card_gen;      /* bumped by a refresh */
@end

/* The pane of the (one) library window. */
static NotesNotesPane *notes_pane;

/*
 * scroll_for — a view in a scroll view that fills the pane.
 *
 * Inputs:
 *   doc — the view
 *
 * Output: the scroll view.
 */
static NSScrollView *
scroll_for(NSView *doc)
{
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    scroll.documentView        = doc;
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers  = YES;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    return scroll;
}

/*
 * struck — text in the cell font, struck through (AppKit's strikethrough,
 * as Tasks strikes a done task's title) when asked, cut short with "…"
 * when the column is too narrow.  (An attributed string's paragraph style
 * replaces the label's line break mode, and the default one wraps.)
 *
 * Inputs:
 *   text   — the text
 *   strike — YES to strike it
 *   colour — its colour, or nil for the label colour
 *
 * Output: the attributed text.
 */
static NSAttributedString *
struck(NSString *text, BOOL strike, NSColor *colour)
{
    static NSParagraphStyle *one_line;
    static dispatch_once_t   once;
    dispatch_once(&once, ^{
        NSMutableParagraphStyle *p = [[NSMutableParagraphStyle alloc] init];
        p.lineBreakMode = NSLineBreakByTruncatingTail;
        one_line = p;
    });
    NSMutableDictionary *attrs = [NSMutableDictionary dictionaryWithDictionary:@{
        NSFontAttributeName:            [NSFont systemFontOfSize:shared_look_ui_font],
        NSForegroundColorAttributeName: colour ?: NSColor.labelColor,
        NSParagraphStyleAttributeName:  one_line,
    }];
    if (strike) attrs[NSStrikethroughStyleAttributeName] = @(NSUnderlineStyleSingle);
    return [[NSAttributedString alloc] initWithString:text ?: @"" attributes:attrs];
}

@implementation NotesNotesPane

/* ── Building ──────────────────────────────────────────────────────────── */

/*
 * init_with_lib: — the three views and the pane holding the visible one.
 *
 * Inputs:
 *   lib — the library
 *
 * Output: the pane.
 */
- (instancetype)
init_with_lib:(NotesLibrary *)lib
{
    if (!(self = [super init])) return nil;
    _lib            = lib;
    _records        = @[];
    _action_records = @[];
    _group_starts   = @[@0];
    _group_titles   = @[@""];
    _selected       = [NSMutableOrderedSet orderedSet];
    _cards          = [NSMutableDictionary dictionary];
    _card_queue     = [NSMutableOrderedSet orderedSet];

    _list = [[SharedTable alloc] initWithFrame:NSZeroRect];
    add_columns(_list, note_columns, sizeof note_columns / sizeof *note_columns);
    apply_layout(_list, "list_columns", "title:1,tags:1,modified:1,created:0");
    _list.sortDescriptors = @[saved_sort(_list, "list_sort", newest_first())];
    _list.allowsMultipleSelection = YES;
    _list.usesAlternatingRowBackgroundColors = YES;
    _list.target       = self;
    _list.doubleAction = @selector(list_activated:);
    _list.menu          = [[NSMenu alloc] initWithTitle:@""];
    _list.menu.delegate = self;
    _list.headerView.menu          = [[NSMenu alloc] initWithTitle:@""];
    _list.headerView.menu.delegate = self;
    [_list setDraggingSourceOperationMask:NSDragOperationMove forLocal:YES];
    _list.dataSource = self;
    _list.delegate   = self;
    _list_scroll = scroll_for(_list);

    NSCollectionViewFlowLayout *layout = [[NSCollectionViewFlowLayout alloc] init];
    layout.itemSize = NSMakeSize(on_look_thumb_size + 2 * card_pad,
                                 on_look_thumb_size + 2 * card_pad + 4 + card_title_h);
    layout.minimumInteritemSpacing = card_pad;
    layout.minimumLineSpacing      = card_pad;
    layout.sectionInset = NSEdgeInsetsMake(2 * card_pad, 2 * card_pad, 2 * card_pad, 2 * card_pad);
    _grid = [[NotesActivatingGrid alloc] initWithFrame:NSZeroRect];
    _grid.collectionViewLayout    = layout;
    _grid.selectable              = YES;
    _grid.allowsMultipleSelection = YES;
    _grid.backgroundColors        = @[NSColor.controlBackgroundColor];
    [_grid registerClass:NotesCardItem.class forItemWithIdentifier:@"card"];
    [_grid registerClass:NotesGridHeader.class
        forSupplementaryViewOfKind:NSCollectionElementKindSectionHeader withIdentifier:@"header"];
    layout.sectionHeadersPinToVisibleBounds = YES;
    [_grid setDraggingSourceOperationMask:NSDragOperationMove forLocal:YES];
    __weak NotesNotesPane *ws = self;
    _grid.activate_handler = ^(NSSet<NSIndexPath *> *paths) {
        for (NSIndexPath *ip in paths) [ws open_record:[ws record_at:ip]];
    };
    _grid.menu_handler = ^NSMenu *(NSIndexPath *path) {
        return [ws grid_menu:path];
    };
    _grid.dataSource = self;
    _grid.delegate   = self;
    _grid_scroll = scroll_for(_grid);

    _actions = [[SharedTable alloc] initWithFrame:NSZeroRect];
    add_columns(_actions, action_columns, sizeof action_columns / sizeof *action_columns);
    apply_layout(_actions, "action_columns", "done:1,tags:1,action:1,due:1");
    _actions.rowHeight    = on_look_row_h;
    _actions.sortDescriptors = saved_sort(_actions, "action_sort", nil)
                             ? @[saved_sort(_actions, "action_sort", nil)] : @[];
    _actions.usesAlternatingRowBackgroundColors = YES;
    _actions.target       = self;
    _actions.doubleAction = @selector(actions_activated:);
    _actions.headerView.menu          = [[NSMenu alloc] initWithTitle:@""];
    _actions.headerView.menu.delegate = self;
    _actions.dataSource = self;
    _actions.delegate   = self;
    _actions_scroll = scroll_for(_actions);

    _view = [[NSView alloc] initWithFrame:NSZeroRect];
    _view.translatesAutoresizingMaskIntoConstraints = NO;
    return self;
}

/*
 * show_view: — put one of the three views in the pane.
 *
 * Inputs:
 *   scroll — the view's scroll view
 */
- (void)
show_view:(NSScrollView *)scroll
{
    NSView *old = self.view.subviews.firstObject;
    if (old == scroll) return;
    [old removeFromSuperview];
    [self.view addSubview:scroll];
    shared_ui_pin_edges(scroll, self.view);
}

/* ── Populating ────────────────────────────────────────────────────────── */

/*
 * sort_records — order the notes by the list's sort, which the grid
 * shares (Modified, newest first, when there is none).
 */
- (void)
sort_records
{
    NSSortDescriptor *sd = self.list.sortDescriptors.firstObject ?: newest_first();
    self.records = sorted_by(self.records, sd, note_order);
    [self regroup];
}

/*
 * group_key — the day, week, month or year a record's date falls in, as the
 * grid's grouping wants it; the date is the one the list is sorted by
 * (Created when it sorts by Created, else Modified).
 *
 * Inputs:
 *   r     — the record
 *   group — the grouping (not none)
 *   title — receives the section's header for the key
 *
 * Output: the key: the seconds of the day's, week's or year's start.
 */
- (gint64)
group_key:(NotesNoteRecord *)r group:(on_grid_group_t)group title:(NSString **)title
{
    BOOL by_created = [self.list.sortDescriptors.firstObject.key isEqualToString:@"created"];
    gint64 ts = by_created ? r.created_at : r.updated_at;
    NSCalendar *cal  = NSCalendar.currentCalendar;
    NSDate     *date = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)ts];
    NSDate     *start = nil;
    switch (group) {
    case on_grid_group_day:
        start  = [cal startOfDayForDate:date];
        *title = shared_ui_format_date((gint64)start.timeIntervalSince1970, shared_ui_date_day);
        break;
    case on_grid_group_week:
        [cal rangeOfUnit:NSCalendarUnitWeekOfYear startDate:&start interval:NULL forDate:date];
        *title = [NSString stringWithFormat:@"Week of %@",
                  shared_ui_format_date((gint64)start.timeIntervalSince1970, shared_ui_date_day)];
        break;
    case on_grid_group_month: {
        [cal rangeOfUnit:NSCalendarUnitMonth startDate:&start interval:NULL forDate:date];
        NSDateFormatter *month = [[NSDateFormatter alloc] init];
        month.dateFormat = [NSDateFormatter dateFormatFromTemplate:@"MMMM y" options:0
                                                            locale:NSLocale.currentLocale];
        *title = [month stringFromDate:start];
        break;
    }
    default:
        [cal rangeOfUnit:NSCalendarUnitYear startDate:&start interval:NULL forDate:date];
        *title = [NSString stringWithFormat:@"%ld", (long)[cal component:NSCalendarUnitYear fromDate:date]];
        break;
    }
    return (gint64)start.timeIntervalSince1970;
}

/*
 * regroup — the grid's sections from the records (the grid_group
 * preference): none, or one per day, week, month or year, newest first, the
 * records put in that order (within a group, the list's order holds) so
 * that a section is a run of them.  The flow layout gets its headers
 * while there are groups.
 */
- (void)
regroup
{
    on_grid_group_t group = self.lib.app->grid_group;
    NSCollectionViewFlowLayout *layout = (NSCollectionViewFlowLayout *)self.grid.collectionViewLayout;
    if (group == on_grid_group_none) {
        self.group_starts = @[@0];
        self.group_titles = @[@""];
        layout.headerReferenceSize = NSZeroSize;
        return;
    }
    NSMutableArray<NSNumber *> *keys = [NSMutableArray arrayWithCapacity:self.records.count];
    NSMutableArray<NSString *> *titles = [NSMutableArray arrayWithCapacity:self.records.count];
    for (NotesNoteRecord *r in self.records) {
        NSString *title = nil;
        [keys addObject:@([self group_key:r group:group title:&title])];
        [titles addObject:title];
    }
    NSMutableArray<NSNumber *> *order = [NSMutableArray arrayWithCapacity:self.records.count];
    for (NSUInteger i = 0; i < self.records.count; i++) [order addObject:@(i)];
    [order sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
        gint64 ka = keys[a.unsignedIntegerValue].longLongValue, kb = keys[b.unsignedIntegerValue].longLongValue;
        return ka > kb ? NSOrderedAscending : ka < kb ? NSOrderedDescending : NSOrderedSame;
    }];
    NSMutableArray<NotesNoteRecord *> *records = [NSMutableArray arrayWithCapacity:order.count];
    NSMutableArray<NSNumber *> *starts = [NSMutableArray array];
    NSMutableArray<NSString *> *names  = [NSMutableArray array];
    gint64 last = 0;
    for (NSNumber *n in order) {
        NSUInteger i = n.unsignedIntegerValue;
        if (starts.count == 0 || keys[i].longLongValue != last) {
            [starts addObject:@(records.count)];
            [names addObject:titles[i]];
            last = keys[i].longLongValue;
        }
        [records addObject:self.records[i]];
    }
    self.records      = records;
    self.group_starts = starts.count ? starts : @[@0];
    self.group_titles = names.count ? names : @[@""];
    layout.headerReferenceSize = NSMakeSize(0, on_look_grid_header_h);
}

/*
 * path_for: — a record's place in the grid.
 *
 * Inputs:
 *   i — the record's index
 *
 * Output: its index path.
 */
- (NSIndexPath *)
path_for:(NSUInteger)i
{
    NSInteger section = 0;
    for (NSUInteger g = 1; g < self.group_starts.count; g++) {
        if (self.group_starts[g].unsignedIntegerValue <= i) section = (NSInteger)g;
    }
    return [NSIndexPath indexPathForItem:(NSInteger)(i - self.group_starts[(NSUInteger)section].unsignedIntegerValue)
                               inSection:section];
}

/*
 * record_at: — the record a grid index path names.
 *
 * Inputs:
 *   path — the index path
 *
 * Output: the record's index, or NSNotFound for a path beyond the records.
 */
- (NSUInteger)
record_at:(NSIndexPath *)path
{
    if (path == nil || (NSUInteger)path.section >= self.group_starts.count) return NSNotFound;
    NSUInteger i = self.group_starts[(NSUInteger)path.section].unsignedIntegerValue + (NSUInteger)path.item;
    return i < self.records.count ? i : NSNotFound;
}

/*
 * sort_actions — order Action Items by its sort; with none, the listing's
 * own order stays.
 */
- (void)
sort_actions
{
    NSSortDescriptor *sd = self.actions.sortDescriptors.firstObject;
    if (sd != nil)
        self.action_records = sorted_by(self.action_records, sd, action_order);
}

/*
 * load_records — the notes of the selection, as rows: tags from one query
 * for the listed notes alone.
 */
- (void)
load_records
{
    OnDatabase *db    = self.lib.app->db;
    GList      *notes = on_library_notes_for_selection(self.lib);
    gsize       n     = 0;
    gint64     *ids   = on_db_note_list_ids(notes, &n);
    GHashTable *tags  = on_db_note_tag_names_map(db, ids, n);
    NSDictionary<NSString *, NSString *> *emojis = tag_emojis(db);
    g_free(ids);
    NSMutableArray<NotesNoteRecord *> *records = [NSMutableArray array];
    for (GList *l = notes; l != NULL; l = l->next) {
        const OnNoteMeta *m = l->data;
        [records addObject:note_record(m, g_hash_table_lookup(tags, &m->id), emojis)];
    }
    on_db_note_list_free(notes);
    g_hash_table_destroy(tags);
    self.records = records;
    [self regroup];
    [self sort_records];

    /* Cards are kept for the notes listed, no more (~300 KB each).        */
    NSMutableSet<NSNumber *> *listed = [NSMutableSet setWithCapacity:records.count];
    for (NotesNoteRecord *r in records) [listed addObject:@(r.note_id)];
    for (NSNumber *nid in self.cards.allKeys)
        if (![listed containsObject:nid]) [self.cards removeObjectForKey:nid];
}

/*
 * load_actions — every action item (completed ones only while they are
 * shown), as rows, each with its note's tags (one query for the items'
 * notes).
 */
- (void)
load_actions
{
    NSMutableArray<NotesActionRecord *> *rows = [NSMutableArray array];
    GList      *items = on_db_action_list(self.lib.app->db);
    gsize       n     = g_list_length(items);
    gint64     *ids   = g_new(gint64, n + 1);
    gsize       i     = 0;
    for (GList *l = items; l != NULL; l = l->next) ids[i++] = ((const OnActionItem *)l->data)->note_id;
    GHashTable *tags  = on_db_note_tag_names_map(self.lib.app->db, ids, n);
    g_free(ids);
    for (GList *l = items; l != NULL; l = l->next) {
        const OnActionItem *it = l->data;
        if (it->done && !self.lib.app->show_done_actions) continue;
        NotesActionRecord *r = [[NotesActionRecord alloc] init];
        r.uid     = it->uid;
        r.note_id = it->note_id;
        r.ord     = it->ord;
        r.text    = @(it->text ?: "");
        const gchar *names = g_hash_table_lookup(tags, &it->note_id);
        r.tags    = names != NULL ? @(names) : @"";
        r.done    = it->done;
        r.due     = it->due;
        [rows addObject:r];
    }
    on_db_action_list_free(items);
    g_hash_table_destroy(tags);
    self.action_records = rows;
    [self sort_actions];
}

/*
 * index_of_note: — where a note is in the records.
 *
 * Inputs:
 *   note_id — the note
 *
 * Output: its index, or NSNotFound.
 */
- (NSUInteger)
index_of_note:(gint64)note_id
{
    return [self.records indexOfObjectPassingTest:^BOOL(NotesNoteRecord *r, NSUInteger i, BOOL *stop) {
        return r.note_id == note_id;
    }];
}

/*
 * show_selection — select, in the view on screen, the notes of `selected`
 * that are listed; the others leave the selection.  (The hidden view is
 * not reloaded meanwhile, so it is not touched.)
 */
- (void)
show_selection
{
    NSMutableIndexSet   *rows  = [NSMutableIndexSet indexSet];
    NSMutableSet        *paths = [NSMutableSet set];
    NSMutableOrderedSet *kept  = [NSMutableOrderedSet orderedSet];
    for (NSNumber *nid in self.selected) {
        NSUInteger i = [self index_of_note:nid.longLongValue];
        if (i == NSNotFound) continue;
        [kept addObject:nid];
        [rows addIndex:i];
        [paths addObject:[self path_for:i]];
    }
    self.selected = kept;
    self.lib.populating++;
    if (on_library_view(self.lib) == on_library_view_grid) self.grid.selectionIndexPaths = paths;
    else                                                     [self.list selectRowIndexes:rows byExtendingSelection:NO];
    self.lib.populating--;
}

/*
 * reload_notes — the view on screen from the records, the selection put
 * back.  (The other is reloaded by the refresh that switches to it.)
 */
- (void)
reload_notes
{
    self.lib.populating++;
    if (on_library_view(self.lib) == on_library_view_grid) [self.grid reloadData];
    else                                                     [self.list reloadData];
    self.lib.populating--;
    [self show_selection];
}

/*
 * refresh — repopulate the pane for the library's selection (GTK
 * refresh_notes): Action Items swaps in its own view; otherwise the list
 * or grid.  The same selection as last time is a content refresh — the
 * scroll position and the selected notes stay; a navigation starts at the
 * top with nothing selected.  A list's columns are fitted to the rows: a
 * navigation fits them afresh, a content refresh only widens them.
 */
- (void)
refresh
{
    NotesLibrary      *lib  = self.lib;
    BOOL               keep = self.shown_any && lib.sel_kind == self.shown_kind && lib.sel_id == self.shown_id;
    on_library_view_t  mode = on_library_view(lib);
    NSScrollView *scroll = mode == on_library_view_actions ? self.actions_scroll
                         : mode == on_library_view_grid    ? self.grid_scroll : self.list_scroll;
    NSPoint origin = scroll.contentView.bounds.origin;   /* kept on a content refresh */

    [self.card_queue removeAllObjects];
    self.card_gen++;                 /* cards in flight are for the old listing */
    if (mode == on_library_view_actions) {
        [self load_actions];
        self.lib.populating++;
        [self.actions reloadData];
        self.lib.populating--;
    } else {
        if (!keep) [self.selected removeAllObjects];
        [self load_records];
        self.list.rowHeight = lib.app->comfortable_list ? on_look_row_comfortable_h : on_look_row_h;
        [self reload_notes];
        if (mode == on_library_view_grid) [self queue_cards];
    }
    [self show_view:scroll];
    if (mode != on_library_view_grid) {
        [scroll layoutSubtreeIfNeeded];
        [self fit_columns:(NSTableView *)scroll.documentView full:!keep];
    }
    if (!keep) {
        /* The top is above zero: the column headers float over the
         * content, and the clip view's top inset makes room for them. */
        NSEdgeInsets insets = scroll.contentView.contentInsets;
        origin = NSMakePoint(-insets.left, -insets.top);
    }
    [scroll.contentView scrollToPoint:origin];
    [scroll reflectScrolledClipView:scroll.contentView];
    self.shown_kind = lib.sel_kind;
    self.shown_id   = lib.sel_id;
    self.shown_any  = YES;
}

/*
 * refresh_note: — one note was saved (GTK library_notify_note_saved): its
 * row's title and time are updated in place and it re-sorts; the
 * grid re-renders its card.  Action Items take the full refresh (a save
 * can add, drop or reorder items).
 *
 * Inputs:
 *   note_id — the note
 */
- (void)
refresh_note:(gint64)note_id
{
    on_library_view_t mode = on_library_view(self.lib);
    if (mode == on_library_view_actions) {
        [self refresh];
        return;
    }
    NSUInteger  i = [self index_of_note:note_id];
    OnNoteMeta *m = i != NSNotFound ? on_db_note_get(self.lib.app->db, note_id) : NULL;
    if (m == NULL) return;
    NotesNoteRecord *r = self.records[i];
    r.title      = @(m->title ?: "");
    r.updated_at = m->updated_at;
    r.modified   = shared_ui_format_date(m->updated_at, shared_ui_date_list);
    on_db_note_meta_free(m);
    [self sort_records];
    if ([self index_of_note:note_id] != i) {
        [self reload_notes];               /* it moved: the order changed */
    } else if (mode == on_library_view_list) {
        [self.list reloadDataForRowIndexes:[NSIndexSet indexSetWithIndex:i]
                             columnIndexes:[NSIndexSet indexSetWithIndexesInRange:
                                            NSMakeRange(0, (NSUInteger)self.list.numberOfColumns)]];
    }
    if (mode == on_library_view_list) [self fit_columns:self.list full:NO];
    if (mode == on_library_view_grid) {
        [self.card_queue addObject:@(note_id)];
        [self schedule_cards];
    }
}

/*
 * add_note: — a note was just created by this window: put its row in the
 * list or grid without re-reading the other notes.  A new note carries no
 * tag, so only All Notes lists it; a tag's view, Pinned, Trash and Action
 * Items do not.
 *
 * Inputs:
 *   note_id — the new note
 */
- (void)
add_note:(gint64)note_id
{
    NotesLibrary *lib = self.lib;
    if (lib.sel_kind != on_sb_all) return;
    OnNoteMeta *m = on_db_note_get(lib.app->db, note_id);
    if (m == NULL) return;
    on_library_view_t mode   = on_library_view(lib);
    NotesNoteRecord  *r      = note_record(m, NULL, nil);       /* a new note carries no tag */
    on_db_note_meta_free(m);

    self.records = [self.records arrayByAddingObject:r];
    [self sort_records];
    [self reload_notes];
    if (mode == on_library_view_list) [self fit_columns:self.list full:NO];
    if (mode == on_library_view_grid) {
        [self.card_queue addObject:@(note_id)];
        [self schedule_cards];
    }
}

/* ── Grid cards ───────────────────────────────────────────────────────── */

/*
 * queue_cards — queue a render for every card missing or out of date (a
 * stale card still shows until its replacement is ready).
 */
- (void)
queue_cards
{
    BOOL dark = shared_ui_is_dark(self.grid);
    for (NotesNoteRecord *r in self.records) {
        NotesCardEntry *e = self.cards[@(r.note_id)];
        if (e == nil || e.updated_at != r.updated_at || e.dark != dark) [self.card_queue addObject:@(r.note_id)];
    }
    [self schedule_cards];
}

/*
 * schedule_cards — render the queued cards on a worker (GTK
 * thumb_fill_idle, off the main thread as §7 asks): one batch at a time,
 * over the worker's own connection; each card is handed to its item as it
 * is done, and what was queued meanwhile goes in the next batch.  Cards
 * of an older listing (card_gen) or for a grid no longer showing are
 * dropped.
 */
- (void)
schedule_cards
{
    if (self.card_busy || self.card_queue.count == 0) return;
    if (on_library_view(self.lib) != on_library_view_grid) {
        [self.card_queue removeAllObjects];
        return;
    }
    NSArray<NSNumber *> *batch = [self.card_queue.array copy];   /* .array is a live view */
    [self.card_queue removeAllObjects];
    self.card_busy = YES;
    BOOL        dark  = shared_ui_is_dark(self.grid);
    CGFloat     scale = self.grid.window.backingScaleFactor ?: 2.0;
    NSUInteger  gen   = self.card_gen;
    NSString   *path  = @(self.lib.app->db->path);
    __weak NotesNotesPane *ws = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        OnDatabase *db = on_db_open_existing(path.fileSystemRepresentation, NULL);
        for (NSNumber *nid in batch) {
            @autoreleasepool {
                NSImage *image = db ? render_card(db, nid.longLongValue, dark, scale) : nil;
                dispatch_async(dispatch_get_main_queue(), ^{ [ws card_done:nid image:image dark:dark gen:gen]; });
            }
        }
        on_db_close(db);
        dispatch_async(dispatch_get_main_queue(), ^{
            NotesNotesPane *s = ws;
            if (!s) return;
            s.card_busy = NO;
            [s schedule_cards];
        });
    });
}

/*
 * card_done:image:dark:gen: — a card came back from the worker: keep it
 * and show it, unless the listing has changed since it was asked for.
 *
 * Inputs:
 *   nid   — the note
 *   image — its card; nil when it could not be rendered
 *   dark  — the appearance it was rendered for
 *   gen   — card_gen when it was asked for
 */
- (void)
card_done:(NSNumber *)nid image:(NSImage *)image dark:(BOOL)dark gen:(NSUInteger)gen
{
    NSUInteger i = gen == self.card_gen ? [self index_of_note:nid.longLongValue] : NSNotFound;
    if (i == NSNotFound || image == nil) return;
    NotesCardEntry *e = [[NotesCardEntry alloc] init];
    e.updated_at = self.records[i].updated_at;
    e.dark       = dark;
    e.image      = image;
    self.cards[nid] = e;
    NSCollectionViewItem *item = [self.grid itemAtIndexPath:[self path_for:i]];
    ((NotesCardView *)item.view).thumb.image = e.image;
}

/* ── Opening ──────────────────────────────────────────────────────────── */

/*
 * open_record: — open a listed note in its editor.
 *
 * Inputs:
 *   i — its index in the records
 */
- (void)
open_record:(NSUInteger)i
{
    if (i < self.records.count && self.lib.app->open_note)
        self.lib.app->open_note(self.lib.app, self.records[i].note_id);
}

/*
 * list_activated: — the list's double-click or Return: open the notes.
 *
 * Inputs:
 *   sender — the table (unused)
 */
- (void)
list_activated:(id)sender
{
    [shared_ui_activated_rows(self.list) enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) {
        [self open_record:i];
    }];
}

/*
 * actions_activated: — Action Items' double-click or Return: hands the
 * rows and, for a double-click, the clicked column on.
 *
 * Inputs:
 *   sender — the table (unused)
 */
- (void)
actions_activated:(id)sender
{
    NSInteger col = self.actions.by_key ? -1 : self.actions.clickedColumn;
    [self activate_actions:shared_ui_activated_rows(self.actions)
                    column:col >= 0 ? self.actions.tableColumns[(NSUInteger)col].identifier : nil];
}

/*
 * activate_actions:column: — activated action items: a double-click on a
 * due date sets it; otherwise each item's note opens at the item.
 *
 * Inputs:
 *   rows — the items' rows
 *   key  — the clicked column's key; nil for Return
 */
- (void)
activate_actions:(NSIndexSet *)rows column:(NSString *)key
{
    BOOL on_due = [key isEqualToString:@"due"];
    [rows enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) {
        if (i >= self.action_records.count) return;
        NotesActionRecord *r = self.action_records[i];
        if (on_due) [self ask_due:r];
        else        on_editor_window_open(self.lib.app, r.note_id, NotesEditorRevealAction, r.ord, nil);
    }];
}

/* ── Action Items: done and due ───────────────────────────────────────── */

/*
 * toggle_action: — a row's checkbox: write the item's done state (task row
 * first, then its line); a completed item leaves the list at once while
 * completed items are hidden; the sidebar's open count follows.
 *
 * Inputs:
 *   sender — the checkbox (its row says which item)
 */
- (void)
toggle_action:(NSButton *)sender
{
    NSInteger row = [self.actions rowForView:sender];
    if (row < 0 || (NSUInteger)row >= self.action_records.count) return;
    NotesActionRecord *r = self.action_records[(NSUInteger)row];
    BOOL done = sender.state == NSControlStateValueOn;
    if (!on_action_edit_set_done(self.lib.app, r.uid, done)) {
        /* Nothing was written: show what the database holds.           */
        on_app_status(self.lib.app, "Could not save the action item");
        on_library_notes_refresh(self.lib);
        return;
    }
    r.done = done;
    NSIndexSet *rows = [NSIndexSet indexSetWithIndex:(NSUInteger)row];
    if (r.done && !self.lib.app->show_done_actions) {
        NSMutableArray *left = [self.action_records mutableCopy];
        [left removeObjectAtIndex:(NSUInteger)row];
        self.action_records = left;
        [self.actions removeRowsAtIndexes:rows withAnimation:NSTableViewAnimationEffectNone];
    } else {
        [self.actions reloadDataForRowIndexes:rows
                                columnIndexes:[NSIndexSet indexSetWithIndexesInRange:
                                               NSMakeRange(0, (NSUInteger)self.actions.numberOfColumns)]];
    }
    on_library_sidebar_refresh_counts(self.lib);
}

/*
 * ask_due: — an item's due date, in a tool panel with a calendar: Set
 * writes the picked day, Clear removes it (GTK action_due_dialog).
 *
 * Inputs:
 *   r — the item
 */
- (void)
ask_due:(NotesActionRecord *)r
{
    NSDatePicker *picker = [[NSDatePicker alloc] initWithFrame:NSZeroRect];
    picker.identifier         = @"due-picker";
    picker.datePickerStyle    = NSDatePickerStyleClockAndCalendar;
    picker.datePickerElements = NSDatePickerElementFlagYearMonthDay;
    picker.dateValue = r.due ? [NSDate dateWithTimeIntervalSince1970:(double)r.due] : NSDate.date;
    NSSize size = picker.fittingSize;
    picker.translatesAutoresizingMaskIntoConstraints = NO;
    [picker.widthAnchor  constraintEqualToConstant:size.width].active  = YES;
    [picker.heightAnchor constraintEqualToConstant:size.height].active = YES;

    __weak NotesNotesPane *ws = self;
    SharedToolPanel *panel = [SharedToolPanel
        panel_with_title:@"Due Date" headline:@"Due Date" subtitle:r.text symbol:@"calendar"
                 content:picker buttons:@[@"Set", @"Clear", @"Cancel"] destructive:-1
                 handler:^NSString *(NSInteger index) {
        NotesNotesPane *s = ws;
        if (s == nil || index == 2) return nil;
        gint64 due = 0;
        if (index == 0)
            due = (gint64)[NSCalendar.currentCalendar startOfDayForDate:picker.dateValue].timeIntervalSince1970;
        if (!on_action_edit_set_due(s.lib.app, r.uid, due)) return @"The due date could not be saved.";
        on_library_notes_refresh(s.lib);   /* the list may have changed while the panel was up */
        return nil;
    }];
    [panel show_over:self.lib.window];
}

/* ── Menus ─────────────────────────────────────────────────────────────── */

/*
 * fill_note_menu: — the per-note menu (GTK show_note_context_menu): Open;
 * in the Trash Restore and Delete Permanently; elsewhere Pin/Unpin, the
 * two exports, Add Tag in a section of its own (a submenu of the tags the
 * selection does not have yet, as Tasks' task menu; left out when there
 * is none) and Move to Trash.  Every item acts on the whole selection
 * (select_clicked: has put the clicked note in it).
 *
 * Inputs:
 *   menu — the menu to fill (emptied first)
 */
- (void)
fill_note_menu:(NSMenu *)menu
{
    [menu removeAllItems];
    NSMenuItem *open = [[NSMenuItem alloc] initWithTitle:@"Open" action:@selector(open_selected:)
                                           keyEquivalent:@""];
    open.target = self;
    [menu addItem:open];
    if (on_library_in_trash_view(self.lib)) {
        [menu addItem:shared_command_menu_item(@"note-restore", nil)];
        [menu addItem:NSMenuItem.separatorItem];
        [menu addItem:shared_command_menu_item(@"delete-note", nil)];
        return;
    }
    [menu addItem:shared_command_menu_item(@"note-pin", nil)];
    [menu addItem:NSMenuItem.separatorItem];
    [menu addItem:shared_command_menu_item(@"note-export-html", nil)];
    [menu addItem:shared_command_menu_item(@"note-export-md", nil)];
    [menu addItem:NSMenuItem.separatorItem];
    NSMenu *tags = [[NSMenu alloc] initWithTitle:@""];
    on_library_fill_tag_menu(self.lib, tags);
    if (tags.numberOfItems > 0) {
        NSMenuItem *holder = [[NSMenuItem alloc] initWithTitle:shared_command_find(@"add-tag")->title
                                                        action:NULL
                                                 keyEquivalent:@""];
        holder.submenu = tags;
        [menu addItem:holder];
        [menu addItem:NSMenuItem.separatorItem];
    }
    [menu addItem:shared_command_menu_item(@"delete-note", nil)];
}

/*
 * open_selected: — the menu's Open: an editor for every selected note,
 * in selection order (the editors cascade, see NotesEditorWindow's
 * place_window).
 *
 * Inputs:
 *   sender — the menu item (unused)
 */
- (void)
open_selected:(NSMenuItem *)sender
{
    if (!self.lib.app->open_note) return;
    for (NSNumber *nid in self.selected.array)
        self.lib.app->open_note(self.lib.app, nid.longLongValue);
}

/*
 * select_clicked: — a right click on a note outside the selection selects
 * just that note; inside the selection the selection stays.
 *
 * Inputs:
 *   i — the clicked note's index
 */
- (void)
select_clicked:(NSUInteger)i
{
    NSNumber *nid = @(self.records[i].note_id);
    if ([self.selected containsObject:nid]) return;
    [self.selected removeAllObjects];
    [self.selected addObject:nid];
    [self show_selection];
}

/*
 * grid_menu: — the grid's right-click menu.
 *
 * Inputs:
 *   path — the card clicked, or nil
 *
 * Output: the menu, or nil.
 */
- (NSMenu *)
grid_menu:(NSIndexPath *)path
{
    NSUInteger i = [self record_at:path];
    if (i == NSNotFound) return nil;
    [self select_clicked:i];
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
    [self fill_note_menu:menu];
    return menu;
}

/*
 * menuNeedsUpdate: — the list's note menu (for the row clicked), or a
 * header's column menu: one check item per column; the last visible
 * column cannot be hidden.
 *
 * Inputs:
 *   menu — the menu about to open
 */
- (void)
menuNeedsUpdate:(NSMenu *)menu
{
    [menu removeAllItems];
    if (menu == self.list.menu) {
        NSInteger row = self.list.clickedRow;
        if (row < 0 || (NSUInteger)row >= self.records.count) return;
        [self select_clicked:(NSUInteger)row];
        [self fill_note_menu:menu];
        return;
    }
    BOOL                 is_list = menu == self.list.headerView.menu;
    NSTableView         *table   = is_list ? self.list : self.actions;
    const column_spec_t *specs   = is_list ? note_columns : action_columns;
    size_t               n       = is_list ? sizeof note_columns / sizeof *note_columns
                                           : sizeof action_columns / sizeof *action_columns;
    NSUInteger visible = 0;
    for (NSTableColumn *c in table.tableColumns) visible += !c.hidden;
    menu.autoenablesItems = NO;
    for (size_t i = 0; i < n; i++) {
        NSTableColumn *c    = [table tableColumnWithIdentifier:specs[i].key];
        NSMenuItem    *item = [menu addItemWithTitle:specs[i].menu_label action:@selector(toggle_column:)
                                       keyEquivalent:@""];
        item.target            = self;
        item.representedObject = c;
        item.state             = c.hidden ? NSControlStateValueOff : NSControlStateValueOn;
        item.enabled           = c.hidden || visible > 1;
    }
}

/*
 * toggle_column: — a header menu item: show or hide its column, fit the
 * columns to their content and the table again (a column shown at the
 * end would otherwise sit past the edge), and keep the layout.
 *
 * Inputs:
 *   sender — the item (its object is the column)
 */
- (void)
toggle_column:(NSMenuItem *)sender
{
    NSTableColumn *c = sender.representedObject;
    c.hidden = !c.hidden;
    [self fit_columns:c.tableView full:YES];
    persist_layout(c.tableView, c.tableView == self.list ? "list_columns" : "action_columns");
}

/* ── Table data source and delegate ──────────────────────────────────── */

/*
 * numberOfRowsInTableView: — the notes, or the action items.
 *
 * Inputs:
 *   table — which table
 *
 * Output: the count.
 */
- (NSInteger)
numberOfRowsInTableView:(NSTableView *)table
{
    return (NSInteger)(table == self.list ? self.records.count : self.action_records.count);
}

/*
 * title_cell: — the list's Title cell: the title in the system font (its
 * default size, above the apps' 11 pt UI text) and, in Comfortable
 * density, the title (bold when that setting is on, "Untitled" when
 * empty) over its tags, each with its emoji, smaller
 * (on_look_tag_line_font) and dimmed.
 *
 * Inputs:
 *   r — the note
 *
 * Output: the cell.
 */
- (NSTableCellView *)
title_cell:(NotesNoteRecord *)r
{
    NSTableCellView *cell = [self.list makeViewWithIdentifier:@"title" owner:nil];
    if (cell == nil) {
        cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
        cell.identifier = @"title";
        NSTextField *title   = [NSTextField labelWithString:@""];
        NSTextField *tags = [NSTextField labelWithString:@""];
        tags.identifier = @"tag-line";
        tags.font       = [NSFont systemFontOfSize:on_look_tag_line_font];
        tags.alphaValue = on_look_tag_line_alpha;
        for (NSTextField *l in @[title, tags]) {
            l.lineBreakMode = NSLineBreakByTruncatingTail;
            [l setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                        forOrientation:NSLayoutConstraintOrientationHorizontal];
        }
        NSStackView *stack = [NSStackView stackViewWithViews:@[title, tags]];
        stack.orientation = NSUserInterfaceLayoutOrientationVertical;
        stack.alignment   = NSLayoutAttributeLeading;
        stack.spacing     = 0;
        stack.translatesAutoresizingMaskIntoConstraints = NO;
        [cell addSubview:stack];
        cell.textField = title;
        [NSLayoutConstraint activateConstraints:@[
            [stack.leadingAnchor  constraintEqualToAnchor:cell.leadingAnchor constant:shared_look_cell_pad_h],
            [stack.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor constant:-shared_look_cell_pad_h],
            [stack.centerYAnchor  constraintEqualToAnchor:cell.centerYAnchor],
        ]];
    }
    NSTextField *tags = (NSTextField *)cell.textField.superview.subviews.lastObject;
    BOOL comfy = self.lib.app->comfortable_list;
    cell.textField.stringValue = r.title.length ? r.title : comfy ? @"Untitled" : @"";
    cell.textField.font = comfy && self.lib.app->bold_list_titles
                        ? [NSFont boldSystemFontOfSize:NSFont.systemFontSize]
                        : [NSFont systemFontOfSize:NSFont.systemFontSize];
    tags.stringValue = r.tag_line;
    tags.hidden      = !(comfy && r.tag_line.length);
    return cell;
}

/*
 * text_of:key:row: — what a text cell of either table says: one function
 * for the cells and the column fit, so both measure the same text.
 *
 * Inputs:
 *   table — the list or Action Items
 *   key   — the column ("title", "tags", "modified", "created"; "action",
 *           "due")
 *   row   — the row
 *
 * Output: the text; "" for none.
 */
- (NSString *)
text_of:(NSTableView *)table key:(NSString *)key row:(NSUInteger)row
{
    if (table == self.list) {
        NotesNoteRecord *r = self.records[row];
        return [key isEqualToString:@"tags"]     ? r.tags
             : [key isEqualToString:@"modified"] ? r.modified
             : [key isEqualToString:@"created"]  ? r.created : r.title;
    }
    NotesActionRecord *r = self.action_records[row];
    return [key isEqualToString:@"tags"]   ? r.tags
         : [key isEqualToString:@"action"] ? r.text : due_text(r.due);
}

/*
 * fit_columns:full: — size a table's fitted columns to their content and
 * give its fill column (Title, Action) exactly what is left, so the table
 * is as wide as its pane (shared_ui_fit_columns, as Tasks' list).
 *
 * Inputs:
 *   table — the list or Action Items, in its scroll view
 *   full  — YES (a navigation, a column shown): every fitted column is
 *           reset to its width, even narrower; NO (a content refresh):
 *           one is only widened, so a column the user widened stays
 */
- (void)
fit_columns:(NSTableView *)table full:(BOOL)full
{
    __weak NotesNotesPane *ws = self;
    shared_ui_fit_columns(table, full, ^NSString *(NSTableColumn *column, NSInteger row) {
        return [ws text_of:table key:column.identifier row:(NSUInteger)row];
    });
}

/*
 * tableView:viewForTableColumn:row: — a cell of either table.
 *
 * Inputs:
 *   table  — the table
 *   column — the column
 *   row    — the row
 *
 * Output: the cell.
 */
- (NSView *)
tableView:(NSTableView *)table viewForTableColumn:(NSTableColumn *)column row:(NSInteger)row
{
    NSString *key = column.identifier;
    if (table == self.list) {
        NotesNoteRecord *r = self.records[(NSUInteger)row];
        if ([key isEqualToString:@"title"]) return [self title_cell:r];
        NSTableCellView *cell = on_ui_label_cell(table, key);
        cell.textField.stringValue = [self text_of:table key:key row:(NSUInteger)row];
        return cell;
    }
    NotesActionRecord *r = self.action_records[(NSUInteger)row];
    if ([key isEqualToString:@"done"]) {
        /* The checkbox centred in a cell view, as Tasks' done column. */
        NSTableCellView *cell = [table makeViewWithIdentifier:@"done" owner:nil];
        if (cell == nil) {
            cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
            cell.identifier = @"done";
            NSButton *check = [NSButton checkboxWithTitle:@"" target:self action:@selector(toggle_action:)];
            check.controlSize = NSControlSizeSmall;
            check.translatesAutoresizingMaskIntoConstraints = NO;
            [cell addSubview:check];
            [NSLayoutConstraint activateConstraints:@[
                [check.centerXAnchor constraintEqualToAnchor:cell.centerXAnchor],
                [check.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
            ]];
        }
        ((NSButton *)cell.subviews.firstObject).state = r.done ? NSControlStateValueOn : NSControlStateValueOff;
        return cell;
    }
    NSTableCellView *cell = on_ui_label_cell(table, key);
    NSString *text   = [self text_of:table key:key row:(NSUInteger)row];
    NSColor  *colour = [key isEqualToString:@"due"] && r.due ? due_colour(r.due) : nil;
    /* A done item's text is struck through, its tags and date left alone (as Tasks'). */
    cell.textField.attributedStringValue = struck(text, r.done && [key isEqualToString:@"action"], colour);
    return cell;
}

/*
 * tableView:sortDescriptorsDidChange: — a header was clicked: re-sort
 * (the grid shares the list's order), keeping the selection, and remember
 * the sort for the next launch.
 *
 * Inputs:
 *   table — the table
 *   old   — the previous sort (unused)
 */
- (void)
tableView:(NSTableView *)table sortDescriptorsDidChange:(NSArray<NSSortDescriptor *> *)old
{
    if (table == self.list) {
        persist_sort(table, "list_sort");
        [self sort_records];
        [self reload_notes];
    } else {
        persist_sort(table, "action_sort");
        [self sort_actions];
        [self.actions reloadData];
    }
}

/*
 * tableViewColumnDidMove: — a header was dragged: keep the layout.
 *
 * Inputs:
 *   note — the notification (its object is the table)
 */
- (void)
tableViewColumnDidMove:(NSNotification *)note
{
    NSTableView *table = note.object;
    persist_layout(table, table == self.list ? "list_columns" : "action_columns");
}

/*
 * note_selection_changed: — the user changed the selection: it is kept by
 * note id, and the status bar says how many are selected.
 *
 * Inputs:
 *   ids — the selected notes
 */
- (void)
note_selection_changed:(NSArray<NSNumber *> *)ids
{
    if (self.lib.populating > 0) return;
    self.selected = [NSMutableOrderedSet orderedSetWithArray:ids];
    if (ids.count > 0)
        on_app_status(self.lib.app, "%lu note%s selected", (unsigned long)ids.count, ids.count == 1 ? "" : "s");
}

/*
 * tableViewSelectionDidChange: — the list's selection changed.
 *
 * Inputs:
 *   note — the notification
 */
- (void)
tableViewSelectionDidChange:(NSNotification *)note
{
    if (note.object != self.list) return;
    NSMutableArray<NSNumber *> *ids = [NSMutableArray array];
    [self.list.selectedRowIndexes enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) {
        if (i < self.records.count) [ids addObject:@(self.records[i].note_id)];
    }];
    [self note_selection_changed:ids];
}

/*
 * tableView:pasteboardWriterForRow: — a dragged note row (one pasteboard
 * item per row; the sidebar reads them all).
 *
 * Inputs:
 *   table — the table
 *   row   — the row
 *
 * Output: the item, or nil for Action Items.
 */
- (id<NSPasteboardWriting>)
tableView:(NSTableView *)table pasteboardWriterForRow:(NSInteger)row
{
    if (table != self.list || (NSUInteger)row >= self.records.count) return nil;
    return on_library_drag_item(@[@(self.records[(NSUInteger)row].note_id)]);
}

/* ── Grid data source and delegate ────────────────────────────────────── */

/*
 * numberOfSectionsInCollectionView: — the groups (one without grouping).
 *
 * Inputs:
 *   cv — the grid (unused)
 *
 * Output: the count.
 */
- (NSInteger)
numberOfSectionsInCollectionView:(NSCollectionView *)cv
{
    return (NSInteger)self.group_starts.count;
}

/*
 * collectionView:numberOfItemsInSection: — a group's notes.
 *
 * Inputs:
 *   cv      — the grid (unused)
 *   section — the section
 *
 * Output: the count.
 */
- (NSInteger)
collectionView:(NSCollectionView *)cv numberOfItemsInSection:(NSInteger)section
{
    NSUInteger g     = (NSUInteger)section;
    NSUInteger start = self.group_starts[g].unsignedIntegerValue;
    NSUInteger end   = g + 1 < self.group_starts.count ? self.group_starts[g + 1].unsignedIntegerValue
                                                        : self.records.count;
    return (NSInteger)(end - start);
}

/*
 * collectionView:viewForSupplementaryElementOfKind:atIndexPath: — a
 * group's header, titled.
 *
 * Inputs:
 *   cv   — the grid
 *   kind — the element kind (a section header)
 *   path — the section
 *
 * Output: the header view.
 */
- (NSView *)
collectionView:(NSCollectionView *)cv viewForSupplementaryElementOfKind:(NSCollectionViewSupplementaryElementKind)kind
   atIndexPath:(NSIndexPath *)path
{
    NotesGridHeader *header = (NotesGridHeader *)[cv makeSupplementaryViewOfKind:kind
                                                                  withIdentifier:@"header"
                                                                    forIndexPath:path];
    header.label.stringValue = (NSUInteger)path.section < self.group_titles.count
                             ? self.group_titles[(NSUInteger)path.section] : @"";
    return header;
}

/*
 * collectionView:itemForRepresentedObjectAtIndexPath: — a card: its
 * rendered thumbnail when there is one (a stale one until replaced).
 *
 * Inputs:
 *   cv   — the grid
 *   path — which
 *
 * Output: the item.
 */
- (NSCollectionViewItem *)
collectionView:(NSCollectionView *)cv itemForRepresentedObjectAtIndexPath:(NSIndexPath *)path
{
    NSCollectionViewItem *item = [cv makeItemWithIdentifier:@"card" forIndexPath:path];
    NotesNoteRecord      *r    = self.records[[self record_at:path]];
    NotesCardView        *card = (NotesCardView *)item.view;
    card.thumb.image       = self.cards[@(r.note_id)].image;
    card.title.stringValue = r.title;
    return item;
}

/*
 * grid_selection_changed — the grid's selection changed: keep it.
 */
- (void)
grid_selection_changed
{
    NSMutableArray<NSNumber *> *ids = [NSMutableArray array];
    for (NSIndexPath *ip in self.grid.selectionIndexPaths) {
        NSUInteger i = [self record_at:ip];
        if (i != NSNotFound) [ids addObject:@(self.records[i].note_id)];
    }
    [self note_selection_changed:ids];
}

/*
 * collectionView:didSelectItemsAtIndexPaths: — cards were selected.
 *
 * Inputs:
 *   cv    — the grid (unused)
 *   paths — the items (unused)
 */
- (void)
collectionView:(NSCollectionView *)cv didSelectItemsAtIndexPaths:(NSSet<NSIndexPath *> *)paths
{
    [self grid_selection_changed];
}

/*
 * collectionView:didDeselectItemsAtIndexPaths: — cards were deselected.
 *
 * Inputs:
 *   cv    — the grid (unused)
 *   paths — the items (unused)
 */
- (void)
collectionView:(NSCollectionView *)cv didDeselectItemsAtIndexPaths:(NSSet<NSIndexPath *> *)paths
{
    [self grid_selection_changed];
}

/*
 * collectionView:canDragItemsAtIndexPaths:withEvent: — cards can be
 * dragged.
 *
 * Inputs:
 *   cv, paths, event — unused
 *
 * Output: YES.
 */
- (BOOL)
collectionView:(NSCollectionView *)cv canDragItemsAtIndexPaths:(NSSet<NSIndexPath *> *)paths
     withEvent:(NSEvent *)event
{
    return YES;
}

/*
 * collectionView:pasteboardWriterForItemAtIndexPath: — a dragged card.
 *
 * Inputs:
 *   cv   — the grid (unused)
 *   path — which
 *
 * Output: the pasteboard item.
 */
- (id<NSPasteboardWriting>)
collectionView:(NSCollectionView *)cv pasteboardWriterForItemAtIndexPath:(NSIndexPath *)path
{
    return on_library_drag_item(@[@(self.records[[self record_at:path]].note_id)]);
}

@end

/*
 * cards_appearance_changed — a card's appearance changed: queue the cards
 * that were rendered for the other one (a no-op unless the grid shows).
 * Every card on screen says so at once; one pass, after them, serves all.
 */
static void
cards_appearance_changed(void)
{
    static BOOL pending;             /* a pass is already coming            */
    if (pending) return;
    pending = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        pending = NO;
        if (notes_pane && on_library_view(notes_pane.lib) == on_library_view_grid) [notes_pane queue_cards];
    });
}

/* ── Commands ───────────────────────────────────────────────────────────── */

/*
 * run_view_list — "view-list": the list.
 *
 * Inputs:
 *   target — the NotesLibrary
 *   sender — the item (unused)
 */
static void
run_view_list(id target, id sender)
{
    ((NotesLibrary *)target).grid_pref = NO;
    on_library_notes_refresh(target);
}

/*
 * run_view_grid — "view-grid": the grid.
 *
 * Inputs:
 *   target — the NotesLibrary
 *   sender — the item (unused)
 */
static void
run_view_grid(id target, id sender)
{
    ((NotesLibrary *)target).grid_pref = YES;
    on_library_notes_refresh(target);
}

/*
 * run_toggle_view — "toggle-view": the other of list and grid.
 *
 * Inputs:
 *   target — the NotesLibrary
 *   sender — the item (unused)
 */
static void
run_toggle_view(id target, id sender)
{
    NotesLibrary *lib = target;
    lib.grid_pref = !lib.grid_pref;
    on_library_notes_refresh(lib);
}

/*
 * validate_toggle_view — the item shows what a click does: the list icon
 * while the grid shows, and the other way round.
 *
 * Inputs:
 *   target — the NotesLibrary
 *   item   — the item
 *   state  — the command's look, adjusted here
 *
 * Output: YES.
 */
static BOOL
validate_toggle_view(id target, id item, SharedCommandState *state)
{
    BOOL grid = ((NotesLibrary *)target).grid_pref;
    shared_command_state_set(state, grid ? @"Show as List" : @"Show as Grid",
                           grid ? @"list.bullet" : @"square.grid.2x2", NO);
    return YES;
}

/*
 * run_toggle_done — "toggle-done": hide or show completed action items;
 * the setting persists and everything is rebuilt (GTK done_set_shown).
 *
 * Inputs:
 *   target — the NotesLibrary
 *   sender — the item (unused)
 */
static void
run_toggle_done(id target, id sender)
{
    NotesLibrary *lib = target;
    lib.app->show_done_actions = !lib.app->show_done_actions;
    on_app_config_set("show_done_actions", lib.app->show_done_actions ? "1" : "0");
    on_library_refresh_all(lib);
}

/*
 * validate_toggle_done — the item says what a click does.
 *
 * Inputs:
 *   target — the NotesLibrary
 *   item   — the item
 *   state  — the command's look, adjusted here
 *
 * Output: YES.
 */
static BOOL
validate_toggle_done(id target, id item, SharedCommandState *state)
{
    BOOL shown = ((NotesLibrary *)target).app->show_done_actions;
    shared_command_state_set(state, shown ? @"Hide Completed" : @"Show Completed",
                           shown ? @"eye.slash" : @"eye", NO);
    return YES;
}

/*
 * run_delete_note — "delete-note": move the selected notes to the Trash
 * (their editors closed first), or, in the Trash view, delete them
 * permanently after one confirmation.
 *
 * Inputs:
 *   target — the NotesLibrary
 *   sender — the item (unused)
 */
static void
run_delete_note(id target, id sender)
{
    NotesLibrary *lib = target;
    NSArray<NSNumber *> *ids = on_library_notes_selected_ids(lib);
    if (ids.count == 0) return;
    if (on_library_in_trash_view(lib)) {
        on_library_delete_notes(lib, ids);
        return;
    }
    gint64 *note_ids = on_ui_ids(ids);
    if (on_library_trash_notes(lib, note_ids, ids.count)) on_library_refresh_all(lib);
    free(note_ids);
}

/*
 * validate_delete_note — notes are selected and no text field in the
 * library is being typed in (⌘⌫ there means "delete to the start of the
 * line", and a menu key equivalent would otherwise win over the field);
 * the item says "Delete Permanently" in the Trash view.
 *
 * Inputs:
 *   target — the NotesLibrary
 *   item   — the menu or toolbar item
 *   state  — the command's look, adjusted here
 *
 * Output: YES to enable it.
 */
static BOOL
validate_delete_note(id target, id item, SharedCommandState *state)
{
    NotesLibrary *lib = target;
    shared_command_state_set(state, on_library_in_trash_view(lib) ? @"Delete Permanently" : nil, nil, NO);
    if ([lib.window.firstResponder isKindOfClass:NSText.class]) return NO;
    return on_library_notes_selected_ids(lib).count > 0;
}

/*
 * run_note_restore — "note-restore": the selected notes come back out of
 * the Trash.
 *
 * Inputs:
 *   target — the NotesLibrary
 *   sender — the item (unused)
 */
static void
run_note_restore(id target, id sender)
{
    NotesLibrary *lib = target;
    NSArray<NSNumber *> *ids = on_library_notes_selected_ids(lib);
    if (ids.count == 0) return;
    for (NSNumber *n in ids) on_db_note_restore(lib.app->db, n.longLongValue);
    on_app_status(lib.app, "Restored %lu note%s", (unsigned long)ids.count, ids.count == 1 ? "" : "s");
    on_library_refresh_all(lib);
}

/*
 * validate_note_restore — notes are selected in a Trash view.
 *
 * Inputs:
 *   target — the NotesLibrary
 *   item   — the item (unused)
 *   state  — the command's look, adjusted here
 *
 * Output: YES to enable it.
 */
static BOOL
validate_note_restore(id target, id item, SharedCommandState *state)
{
    return on_library_in_trash_view(target) && on_library_notes_selected_ids(target).count > 0;
}

/*
 * first_selected_pinned — is the first selected note pinned?  Pin/Unpin
 * offers the opposite, for the whole selection.
 *
 * Inputs:
 *   lib — the library
 *
 * Output: YES when it is.
 */
static BOOL
first_selected_pinned(NotesLibrary *lib)
{
    NSNumber   *first = on_library_notes_selected_ids(lib).firstObject;
    OnNoteMeta *m     = first ? on_db_note_get(lib.app->db, first.longLongValue) : NULL;
    BOOL pinned = m && m->pinned;
    if (m) on_db_note_meta_free(m);
    return pinned;
}

/*
 * run_note_pin — "note-pin": pin every selected note, or unpin them all
 * when the first is pinned.
 *
 * Inputs:
 *   target — the NotesLibrary
 *   sender — the item (unused)
 */
static void
run_note_pin(id target, id sender)
{
    NotesLibrary *lib = target;
    gboolean      pin = !first_selected_pinned(lib);
    for (NSNumber *n in on_library_notes_selected_ids(lib))
        on_db_note_set_pinned(lib.app->db, n.longLongValue, pin);
    on_library_refresh_all(lib);
}

/*
 * validate_note_pin — notes are selected outside the Trash; the item says
 * Pin or Unpin.
 *
 * Inputs:
 *   target — the NotesLibrary
 *   item   — the item
 *   state  — the command's look, adjusted here
 *
 * Output: YES to enable it.
 */
static BOOL
validate_note_pin(id target, id item, SharedCommandState *state)
{
    NotesLibrary *lib = target;
    shared_command_state_set(state, first_selected_pinned(lib) ? @"Unpin" : @"Pin", nil, NO);
    return !on_library_in_trash_view(lib) && on_library_notes_selected_ids(lib).count > 0;
}

/* This module's commands.  Handlers receive the NotesLibrary. */
static const shared_command_handler_t notes_handlers[] = {
    { @"view-list",    run_view_list,    NULL                   },
    { @"view-grid",    run_view_grid,    NULL                   },
    { @"toggle-view",  run_toggle_view,  validate_toggle_view   },
    { @"toggle-done",  run_toggle_done,  validate_toggle_done   },
    { @"delete-note",  run_delete_note,  validate_delete_note   },
    { @"note-restore", run_note_restore, validate_note_restore  },
    { @"note-pin",     run_note_pin,     validate_note_pin      },
};

/* ── Public API ─────────────────────────────────────────────────────────── */

/*
 * on_library_notes_install — see library_notes.h.
 */
void
on_library_notes_install(NotesLibrary *lib)
{
    on_library_add_commands(notes_handlers, sizeof notes_handlers / sizeof notes_handlers[0]);
}

/*
 * on_library_notes_closed — see library_notes.h.
 */
void
on_library_notes_closed(void)
{
    notes_pane.card_gen++;           /* cards in flight have nowhere to go */
    notes_pane = nil;
}

/*
 * on_library_notes_new — see library_notes.h.
 */
NSView *
on_library_notes_new(NotesLibrary *lib)
{
    notes_pane = [[NotesNotesPane alloc] init_with_lib:lib];
    [notes_pane refresh];
    return notes_pane.view;
}

/*
 * on_library_notes_refresh — see library_notes.h.
 */
void
on_library_notes_refresh(NotesLibrary *lib)
{
    if (!notes_pane) return;
    [notes_pane refresh];
    on_library_window_location_changed(lib);
}

/*
 * on_library_notes_note_saved — see library_notes.h.
 */
void
on_library_notes_note_saved(NotesLibrary *lib, gint64 note_id)
{
    [notes_pane refresh_note:note_id];
}

/*
 * on_library_notes_note_added — see library_notes.h.
 */
void
on_library_notes_note_added(NotesLibrary *lib, gint64 note_id)
{
    [notes_pane add_note:note_id];
}

/*
 * on_library_notes_selected_ids — see library_notes.h.
 */
NSArray<NSNumber *> *
on_library_notes_selected_ids(NotesLibrary *lib)
{
    if (!notes_pane || on_library_view(lib) == on_library_view_actions) return @[];
    return notes_pane.selected.array;
}
