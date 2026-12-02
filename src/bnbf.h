/* ===========================================================================
 * bnbf.h — the BNBF note format: flags, records, reader and writer
 *
 * GLib only — no GTK.  This is the half of the old serialize.[ch] that
 * describes BYTES, split out so the document model (document.[ch]) and its
 * headless tests can read and write notes without a toolkit.  serialize.c
 * (the GtkTextBuffer side, until the block model replaces it) drives the
 * same reader and writer.
 *
 * BNBF layout (all integers little-endian):
 *
 *   [4 bytes]  magic "BNBF"
 *   [u32]      format version (9 is written; 8 is still read, see below)
 *   ...records...
 *   [u8 0x00]  end marker
 *
 * Record types:
 *   [u8 0x01]  TEXT  : [u32 flags] [u32 byte_len] [byte_len UTF-8 bytes]
 *   [u8 0x02]  IMAGE : [i64 id] [u32 display_width]
 *                      a picture: the id of the note_file row that holds
 *                      its PNG bytes (0 only in a fragment on the
 *                      pasteboard: an image not stored yet) and how wide
 *                      the user chose to show it (0 = default thumbnail
 *                      sizing).  In a VERSION 8 blob the record is
 *                      [u32 display_width] [u32 png_len] [png_len bytes]
 *                      instead: the bytes inline.
 *   [u8 0x03]  TABLE : [u32 tflags]                   (bit 0 = header row)
 *                      [u32 rows] [u32 cols]
 *                      rows*cols x ([u32 len] [len UTF-8 bytes]) row-major
 *   [u8 0x04]  CHECK : [u8 state]
 *                      a task-list checkbox (0 = unchecked, 1 = checked)
 *   [u8 0x05]  ACTION: [i64 uid]
 *                      the stable identity of the '!' action line that
 *                      starts here — the note_task.uid of its task row.
 *                      Sits immediately before the line's first TEXT
 *                      record, like CHECK; never inside a line.
 *   [u8 0x06]  FILE  : [i64 id]
 *                      [u32 name_len] [name_len UTF-8 bytes]
 *                      an attached file: the id of its note_file row (the
 *                      bytes live in the database, not in the blob) and its
 *                      name (no path).  An object in the line it sits on,
 *                      like an inline image: several in a row sit side by
 *                      side.
 *
 * IMAGES AND FILES live in the database, not in the blob (since version
 * 9): a picture's PNG, at its ORIGINAL resolution, and an attached file's
 * bytes are each a note_file row of the note, and the blob names the row.
 * So a note's content stays small whatever it shows, reading its text
 * never drags pixels through memory, and a row goes when nothing names it
 * (on_note_files_sweep).  A version 8 blob — every note stored before
 * this — still carries its pictures inline; the reader accepts it so that
 * Notes can move each such note once at launch (on_note_images_to_files),
 * and so that a blob a build before this one wrote still opens.
 *
 * A TEXT record holds one "run": a maximal span of characters that all
 * share the same formatting flags.  Formatting is a bitmask (ON_FMT_*) so
 * the format is self-contained and easy to parse from any language.
 *
 * LINES.  Nothing in the format marks a paragraph: a line is the text
 * between two '\n' characters (which live inside TEXT records, and may sit
 * anywhere in one).  A paragraph style is a flag bit carried by every
 * character of its line INCLUDING the terminating newline.  Bulleted and
 * numbered lines start with a literal "\xe2\x80\xa2 " / "12. " prefix in
 * the text; a task line starts with a CHECK record followed by " ".
 * Images, tables and checkboxes occupy a character position on their line.
 * An ACTION record occupies none: it names the line, it is not in it.
 *
 * THE TAG LINE.  A note's first line is its tag line, under
 * ON_FMT_TAGLINE: the note's #tags, and the title is the line after it.
 * =========================================================================== */

#ifndef ON_BNBF_H
#define ON_BNBF_H

#include <glib.h>

/* ---------------------------------------------------------------------------
 * Formatting flag bits used in TEXT records.
 * ------------------------------------------------------------------------- */
typedef enum {
    ON_FMT_BOLD        = 1 << 0,   /* bold text                             */
    ON_FMT_ITALIC      = 1 << 1,   /* italic text                           */
    ON_FMT_UNDERLINE   = 1 << 2,   /* underlined text                       */
    ON_FMT_STRIKE      = 1 << 3,   /* strikethrough text                    */
    ON_FMT_H1          = 1 << 4,   /* heading level 1 (paragraph)           */
    ON_FMT_H2          = 1 << 5,   /* heading level 2 (paragraph)           */
    ON_FMT_CODEBLOCK   = 1 << 6,   /* monospace code block (paragraph)      */
    ON_FMT_LIST_BULLET = 1 << 7,   /* bulleted list item (paragraph)        */
    ON_FMT_LIST_NUMBER = 1 << 8,   /* numbered list item (paragraph)        */
    ON_FMT_TAG         = 1 << 9,   /* inline #tag token                     */
    ON_FMT_LIST_CHECK  = 1 << 10,  /* task-list item with checkbox (para)   */
    ON_FMT_TAGLINE     = 1 << 11,  /* the note's tag line, its first (para) */
} OnFormatFlags;

/* Format-bit groups: the four inline (character) styles, the seven mutually
 * exclusive paragraph styles (whole lines only — at most one PARA bit is
 * ever set on a character), and the RUN mask — every bit that can vary
 * WITHIN a line, i.e. the inline styles plus the #tag marker.             */
#define ON_FMT_INLINE_MASK (ON_FMT_BOLD | ON_FMT_ITALIC | \
                            ON_FMT_UNDERLINE | ON_FMT_STRIKE)
#define ON_FMT_PARA_MASK   (ON_FMT_H1 | ON_FMT_H2 | ON_FMT_CODEBLOCK | \
                            ON_FMT_LIST_BULLET | ON_FMT_LIST_NUMBER | \
                            ON_FMT_LIST_CHECK | ON_FMT_TAGLINE)
#define ON_FMT_RUN_MASK    (ON_FMT_INLINE_MASK | ON_FMT_TAG)

/* The bullet prefix a bulleted line carries in its text: U+2022 + space.  */
#define ON_BULLET_PREFIX "\xe2\x80\xa2 "

/* on_list_prefix_chars() — length in CHARACTERS of the literal list
 * prefix at the start of `head` ("\xe2\x80\xa2 " bullet or "12. "), or 0
 * if none.  `head` is a short UTF-8 probe of the line start (callers pass
 * ~7 chars).  The one parser the editor (prefix stripping), the exporters
 * and the document loader use.                                            */
glong on_list_prefix_chars(const gchar *head);

/* ---------------------------------------------------------------------------
 * on_action_split_due() — locate a trailing "due <date>" in an action
 * item's rest-of-line text.  The date is ISO "YYYY-MM-DD" (what the app
 * writes) or "M/D/YY" / "M/D/YYYY"; the last word-boundary "due" whose
 * remainder parses wins.  The one parser both the extractor and the
 * editor's due-date rewriting use (like on_list_prefix_chars).
 *   rest      — the text after the line's '!' (NUL-terminated).
 *   due_start — receives the BYTE offset in `rest` of the "due" word
 *               (the item text ends before it, whitespace-trimmed).
 *   due       — receives local midnight of the date as a UNIX timestamp.
 * Returns TRUE when a due date was found and parsed.
 * ------------------------------------------------------------------------- */
gboolean on_action_split_due(const gchar *rest, gsize *due_start,
                             gint64 *due);

/* ---------------------------------------------------------------------------
 * OnTable — the cells of a TABLE record, as the reader hands them out and
 * as the GtkTextBuffer side keeps them on a table anchor.
 *
 * Fields:
 *   rows/cols — current dimensions.
 *   header    — whether the first row is styled/exported as a header.
 *   cells     — rows*cols owned strings, row-major (never NULL entries;
 *               cell text may contain newlines).
 * ------------------------------------------------------------------------- */
typedef struct {
    gint       rows;
    gint       cols;
    gboolean   header;
    GPtrArray *cells;
} OnTable;

/* on_table_free() — release a table and its cell strings (NULL is a no-op). */
void on_table_free(OnTable *table);

/* ---------------------------------------------------------------------------
 * READER — one cursor over a blob's records, so the header validation, the
 * per-record-type framing and every truncation check exist ONCE.  Every
 * consumer drives it: the document loader and the image-ordinal walks
 * (serialize.c).
 *
 * The reader never warns; it records why it stopped in `error` and lets
 * the caller decide (the deserializer reports, the extractor stops quietly).
 * ------------------------------------------------------------------------- */

/* The format version the writer emits (9).  The reader accepts it and
 * ON_BNBF_VERSION_INLINE_IMAGES (8), the last version whose IMAGE records
 * hold the picture's bytes; nothing older is read.                        */
#define ON_BNBF_VERSION 9u
#define ON_BNBF_VERSION_INLINE_IMAGES 8u

/* Record type bytes.                                                      */
#define ON_REC_END   0x00            /* end of document                     */
#define ON_REC_TEXT  0x01            /* formatted text run                  */
#define ON_REC_IMAGE 0x02            /* a picture: its note_file row        */
#define ON_REC_TABLE 0x03            /* embedded table of text cells        */
#define ON_REC_CHECK 0x04            /* task-list checkbox                  */
#define ON_REC_ACTION 0x05           /* action line identity (uid)          */
#define ON_REC_FILE  0x06            /* an attached file: its row + name    */

typedef struct {
    const guint8 *data;              /* the blob                            */
    gsize         len;               /* its size                            */
    gsize         pos;               /* read cursor                         */
    guint32       version;           /* format version from the header      */
    gboolean      saw_end;           /* an ON_REC_END was reached           */
    const gchar  *error;             /* why the walk stopped, or NULL       */
} OnBnbfReader;

/* One record, as handed to the caller.  Only the fields belonging to
 * `type` are meaningful; `text`, `name` and `png` point INTO the blob.    */
typedef struct {
    guint8        type;              /* ON_REC_TEXT / IMAGE / TABLE / CHECK
                                        / ACTION / FILE                     */
    guint32       flags;             /* TEXT: ON_FMT_* bits of the run      */
    const gchar  *text;              /* TEXT: run bytes (NOT terminated)    */
    guint32       n_text;
    const guint8 *png;               /* IMAGE in a version 8 blob: the
                                        encoded bytes; NULL in version 9    */
    guint32       n_png;
    guint32       display_width;     /* IMAGE: stored display width         */
    gboolean      checked;           /* CHECK: the box's state              */
    gint64        uid;               /* ACTION: the line's item uid (> 0)   */
    gint64        file_id;           /* IMAGE (version 9): its note_file
                                        row, 0 = not stored yet; FILE: its
                                        note_file row (> 0)                 */
    const gchar  *name;              /* FILE: the file's name (NOT
                                        terminated)                         */
    guint32       n_name;
    OnTable      *table;             /* TABLE: parsed; the CALLER owns it   */
} OnBnbfRecord;

/* on_bnbf_open() — validate the header and position at the first record.
 * Returns FALSE (with reader->error set) on a bad magic or version.       */
gboolean on_bnbf_open(OnBnbfReader *r, const guint8 *data, gsize len);

/* ---------------------------------------------------------------------------
 * on_bnbf_next() — read the next record, fully consuming it.
 * Returns FALSE at ON_REC_END (reader->saw_end set), when the blob runs
 * out, or on a malformed record (reader->error set).  A TABLE record
 * arrives with rec->table allocated; the caller frees it with
 * on_table_free().
 * ------------------------------------------------------------------------- */
gboolean on_bnbf_next(OnBnbfReader *r, OnBnbfRecord *rec);

/* ---------------------------------------------------------------------------
 * WRITER — the record framing, once.  Start with on_bnbf_writer_init (the
 * magic and current version), append records, finish to take the bytes.
 * Text runs are written exactly as given — the caller merges adjacent
 * same-flag runs if it wants maximal ones (the document serializer does).
 * ------------------------------------------------------------------------- */
typedef struct {
    GByteArray *out;                 /* the growing blob                    */
} OnBnbfWriter;

/* on_bnbf_writer_init() — a fresh blob with header written.               */
void on_bnbf_writer_init(OnBnbfWriter *w);

/* on_bnbf_write_text() — a TEXT record of `n` bytes under `flags`.  An
 * empty record (n == 0) IS written: it carries a paragraph style for a
 * line that has no text — the one way a trailing empty heading or code
 * line keeps its kind (the loader treats it as an empty piece).           */
void on_bnbf_write_text(OnBnbfWriter *w, guint32 flags, const gchar *text,
                        gsize n);

/* on_bnbf_write_image() — an IMAGE record: the note_file row holding the
 * picture (`id`, 0 for one not stored yet) and its display width.         */
void on_bnbf_write_image(OnBnbfWriter *w, gint64 id, guint32 display_width);

/* on_bnbf_write_file() — a FILE record: the note_file row's id (positive)
 * and the file's name.                                                    */
void on_bnbf_write_file(OnBnbfWriter *w, gint64 id, const gchar *name,
                        gsize n_name);

/* on_bnbf_write_check() — a CHECK record.                                 */
void on_bnbf_write_check(OnBnbfWriter *w, gboolean checked);

/* on_bnbf_write_action() — an ACTION record naming the line that follows.
 * `uid` must be positive (a zero uid is "no identity": do not write one). */
void on_bnbf_write_action(OnBnbfWriter *w, gint64 uid);

/* on_bnbf_write_table_begin() / on_bnbf_write_table_cell() — a TABLE
 * record: the header, then EXACTLY rows*cols cells in row-major order
 * (the writer counts nothing; that is the caller's contract).             */
void on_bnbf_write_table_begin(OnBnbfWriter *w, gboolean header, gint rows,
                               gint cols);
void on_bnbf_write_table_cell(OnBnbfWriter *w, const gchar *text, gsize n);

/* on_bnbf_writer_finish() — append the end marker and hand over the bytes
 * (g_free() them); `out_len` receives their count.  The writer is spent. */
guint8 *on_bnbf_writer_finish(OnBnbfWriter *w, gsize *out_len);

#endif /* ON_BNBF_H */
