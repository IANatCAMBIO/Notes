/* ===========================================================================
 * document.h — OnDocument, the block model of a note
 *
 * GLib only — no GTK.  A note is an array of BLOCKS: paragraphs, headings,
 * list items, code lines, images and tables.  Each text block owns its
 * text and the RUNS of inline flags over it; the block boundary IS the
 * newline, so no text block contains one.  This is the shape BNBF
 * (bnbf.h) already has — a flat record stream whose lines carry a
 * paragraph style — made explicit, and it is what BLOCK_MODEL.md
 * specifies; read that first.
 *
 * Loading and saving are on_document_from_bnbf() / on_document_to_bnbf().
 * A blob the editor wrote round-trips BYTE-IDENTICAL; the loader
 * normalizes the few shapes the format allows but the model does not (a
 * table in the middle of a line, a check line without its box) and counts
 * each in an OnDocLoadReport so the step-1 scan can say what it changed.
 *
 * Every mutation of a document goes through the OPERATIONS (on_document_*
 * below): they keep the invariants, keep the undo log and notify the
 * observer.  Direct field writes are for constructors and the loader only.
 * =========================================================================== */

#ifndef ON_DOCUMENT_H
#define ON_DOCUMENT_H

#include <glib.h>

#include "bnbf.h"                    /* OnFormatFlags, OnTable              */

/* ---------------------------------------------------------------------------
 * BLOCKS
 * ------------------------------------------------------------------------- */
typedef enum {
    ON_BLOCK_PARA,                   /* body text                            */
    ON_BLOCK_H1,                     /* heading 1                            */
    ON_BLOCK_H2,                     /* heading 2                            */
    ON_BLOCK_BULLET,                 /* bulleted list item                   */
    ON_BLOCK_NUMBER,                 /* numbered list item                   */
    ON_BLOCK_CHECK,                  /* task item: `checked` is the state    */
    ON_BLOCK_CODE,                   /* ONE code line; consecutive CODE
                                        blocks are one visual code block     */
    ON_BLOCK_IMAGE,                  /* an image on a line of its own        */
    ON_BLOCK_TABLE,                  /* rows × cols of text cells            */
    ON_BLOCK_TAGS,                   /* the note's tag line: block 0 only,
                                        never split, joined, removed or
                                        re-kinded; the title follows it      */
    ON_N_BLOCK_KINDS
} OnBlockKind;

/* One run of identically-styled text.  Runs TILE a text exactly.          */
typedef struct {
    gsize   len;                     /* bytes, never 0                       */
    guint32 flags;                   /* ON_FMT_RUN_MASK bits only            */
} OnRun;

/* What an inline object is.                                              */
typedef enum {
    ON_OBJECT_IMAGE,                 /* a picture: `png`                     */
    ON_OBJECT_FILE,                  /* an attached file: `file_id`, `file_name` */
} OnObjectKind;

/* An object INSIDE a line of text (see BLOCK_MODEL.md, "Inline images"):
 * the text carries U+FFFC at `offset`, this is what it stands for — a
 * picture, or an attached file (a tile with the file's icon and name that
 * flows in the line, so several sit side by side).                        */
typedef struct {
    OnObjectKind kind;
    gsize    offset;                 /* byte offset of the U+FFFC            */
    GBytes  *png;                    /* IMAGE: the PNG bytes, verbatim —
                                        never re-encoded.  NULL only in a
                                        document straight from a version 9
                                        blob until on_document_fetch_images
                                        reads them from the row            */
    guint32  display_width;          /* IMAGE: 0 = default thumbnail sizing  */
    gint64   file_id;                /* the note_file row holding the bytes:
                                        IMAGE: 0 until a save stores it
                                        (on_document_store_images); FILE:
                                        always > 0                           */
    gchar   *file_name;              /* FILE: the name shown under the icon:
                                        no path, valid UTF-8, never empty    */
    gpointer pixels;                 /* a view's decode cache (an image's
                                        pixels, a file's icon), see OnBlock  */
    GDestroyNotify pixels_free;
} OnInlineObject;

/* The UTF-8 encoding of U+FFFC, the object replacement character.        */
#define ON_OBJ_CHAR     "\xef\xbf\xbc"
#define ON_OBJ_CHAR_LEN 3

/* Text of a text block, or of one table cell.                             */
typedef struct {
    GString *text;                   /* UTF-8; NO newline (cells excepted),
                                        NO list prefix, NO checkbox          */
    GArray  *runs;                   /* OnRun, adjacent equal flags merged   */
    GArray  *objects;                /* OnInlineObject, ascending offset;
                                        always empty in a cell               */
} OnText;

typedef struct {
    OnBlockKind kind;
    OnText     *text;                /* every kind but IMAGE and TABLE       */
    gboolean    checked;             /* CHECK                                */
    guint32     eol_flags;           /* ON_FMT_RUN_MASK bits the line's
                                        NEWLINE carries in the blob.  Pure
                                        fidelity: a newline's inline style
                                        shows nothing, but the editor tags
                                        it like any typed character, so it
                                        is remembered and written back      */
    /* IMAGE */
    GBytes     *png;                 /* the PNG bytes, VERBATIM — never
                                        re-encoded; NULL only until
                                        on_document_fetch_images (see
                                        OnInlineObject.png)                  */
    gint64      file_id;             /* the note_file row holding the bytes,
                                        0 until a save stores it             */
    guint32     display_width;       /* 0 = default thumbnail sizing         */
    gpointer    pixels;              /* whatever a VIEW decoded from `png`
                                        (a texture), NULL until it needs it;
                                        freed with the block by pixels_free.
                                        A copy never shares it               */
    GDestroyNotify pixels_free;
    /* TABLE */
    gint        rows, cols;
    gboolean    header;              /* first row is a header row            */
    GPtrArray  *cells;               /* OnText*, rows*cols, row-major        */
    /* identity — NOT serialized, survives every edit of this block         */
    gint64      action_uid;          /* the item's note_task.uid, 0 = none
                                        yet; serialized as the ACTION record
                                        while the block is a real action
                                        line; survives every edit of it     */
} OnBlock;

/* ---------------------------------------------------------------------------
 * OnText
 * ------------------------------------------------------------------------- */

/* on_text_new() — empty text, no runs.                                    */
OnText *on_text_new(void);

/* on_text_free() — release a text, its runs and inline images.            */
void on_text_free(OnText *t);

/* on_text_copy() — a deep copy (images share their GBytes).               */
OnText *on_text_copy(const OnText *t);

/* ---------------------------------------------------------------------------
 * on_text_insert() — insert `n` bytes of `s` at byte offset `off` under
 * `flags`, splitting the run there; inline images after `off` shift.
 * `off` must be a character boundary <= the text length.  Newlines are
 * refused at the DOCUMENT level (on_document_insert_text) for block text;
 * a table cell may hold them.
 * ------------------------------------------------------------------------- */
void on_text_insert(OnText *t, gsize off, const gchar *s, gsize n,
                    guint32 flags);

/* on_text_append() — on_text_insert at the end.                            */
void on_text_append(OnText *t, const gchar *s, gsize n, guint32 flags);

/* ---------------------------------------------------------------------------
 * on_text_delete() — remove the `n` bytes at `off`: runs shrink, empty
 * ones go, equal neighbours merge, inline images inside the span are
 * dropped and those after it shift.  Both ends must be character
 * boundaries.
 * ------------------------------------------------------------------------- */
void on_text_delete(OnText *t, gsize off, gsize n);

/* ---------------------------------------------------------------------------
 * on_text_set_flags() — set (on) or clear (off) the bits of `mask` over the
 * `n` bytes at `off`; other bits are untouched.  Runs split and re-merge.
 * ------------------------------------------------------------------------- */
void on_text_set_flags(OnText *t, gsize off, gsize n, guint32 mask,
                       gboolean on);

/* on_text_flags_at() — the run flags of the character at byte `off`, or of
 * the last character when `off` is the text length (0 for empty text).   */
guint32 on_text_flags_at(const OnText *t, gsize off);

/* on_text_add_image() — record an inline image at `off`, where the text
 * must already hold U+FFFC (the loader inserts that first).  Takes its
 * own reference on `png`.                                                 */
void on_text_add_image(OnText *t, gsize off, GBytes *png,
                       guint32 display_width);

/* on_text_add_file() — record an attached file at `off`, where the text
 * must already hold U+FFFC.  `id` is its note_file row (> 0); `name` is
 * copied (UTF-8, no path, not empty).                                     */
void on_text_add_file(OnText *t, gsize off, gint64 id, const gchar *name);

/* on_text_walk() — a text in order, as THE writers see it: `text` gets each
 * stretch of a run between inline objects, with the run's flags (a stretch
 * may be empty), `object` each inline object (image or file) where it sits;
 * the U+FFFC placeholders themselves are passed to neither.  `object` may
 * be NULL.                                                                */
typedef struct {
    void (*text)(const gchar *s, gsize n, guint32 flags, gpointer data);
    void (*object)(const OnInlineObject *obj, gpointer data);
} OnTextWalk;
void on_text_walk(const OnText *t, const OnTextWalk *walk, gpointer data);

/* ---------------------------------------------------------------------------
 * BLOCK constructors / destructor
 * ------------------------------------------------------------------------- */

/* on_block_new_text() — an empty block of a text kind.                    */
OnBlock *on_block_new_text(OnBlockKind kind);

/* on_block_new_image() — an image block not yet stored (file_id 0);
 * takes its own reference on png.                                         */
OnBlock *on_block_new_image(GBytes *png, guint32 display_width);

/* on_block_new_table() — a rows×cols table of empty cells (min 1×1).      */
OnBlock *on_block_new_table(gint rows, gint cols);

/* on_block_free() — release a block and everything it owns.               */
void on_block_free(OnBlock *b);

/* on_block_copy() — a deep copy, uid included.                            */
OnBlock *on_block_copy(const OnBlock *b);

/* on_block_kind_is_text() — PARA/H1/H2/BULLET/NUMBER/CHECK/CODE/TAGS.     */
gboolean on_block_kind_is_text(OnBlockKind kind);

/* on_block_kind_is_list() — BULLET/NUMBER/CHECK: a list line.             */
gboolean on_block_kind_is_list(OnBlockKind kind);

/* on_block_number() — THE numbering of a numbered list, carried along a
 * walk of the blocks: a NUMBER line's number given the number of the line
 * before it (0 for none), or 0 for any other kind, which ends the run.    */
gint on_block_number(gint previous, OnBlockKind kind);

/* on_block_cell() — a table's cell (row r, column c); NULL out of range.  */
OnText *on_block_cell(const OnBlock *b, gint r, gint c);

/* on_block_kind_para_flag() — the ON_FMT_PARA_MASK bit a kind is stored
 * under (0 for PARA, IMAGE and TABLE).                                    */
guint32 on_block_kind_para_flag(OnBlockKind kind);

/* ---------------------------------------------------------------------------
 * DOCUMENT
 * ------------------------------------------------------------------------- */
typedef struct OnDocument OnDocument;

/* on_document_new() — an empty note: its empty tag line and ONE empty
 * PARA block (the title line).                                            */
OnDocument *on_document_new(void);

/* on_document_new_from_block() — a one-block document; takes `block`.    */
OnDocument *on_document_new_from_block(OnBlock *block);

/* on_document_free() — release the document and every block.             */
void on_document_free(OnDocument *d);

/* on_document_n_blocks() / on_document_block() — the block array.        */
guint    on_document_n_blocks(const OnDocument *d);
OnBlock *on_document_block(const OnDocument *d, guint i);

/* on_document_check() — verify every invariant BLOCK_MODEL.md lists.
 * A TAGS block anywhere but block 0 is a failure; a document without one
 * (a clipboard fragment) is not.
 * Returns TRUE when they hold; otherwise FALSE with the first failure
 * described in `why` (if given).  Cheap enough for tests to call after
 * every operation (the tests and bnbf-scan do).                           */
gboolean on_document_check(const OnDocument *d, GString *why);

/* ---------------------------------------------------------------------------
 * LOADING AND SAVING
 *
 * What the loader normalizes, counted per document:
 *   mixed_para     — a line whose runs disagree on the paragraph bit; the
 *                    first character's wins, as in the editor
 *   unknown_flags  — a run carried bits outside PARA|RUN; dropped
 *   bullet_no_prefix — a bulleted line without its "• " (it gains one)
 *   number_renumbered — a numbered line whose "N. " was not its position
 *   styled_prefix  — a list prefix carrying inline flags (they are dropped;
 *                    the saver writes a prefix with none)
 *   check_no_space — a CHECK record not followed by a space (gains one)
 *   check_no_tag   — a CHECK line whose text is not under LIST_CHECK
 *   check_no_box   — a LIST_CHECK line with no CHECK record (gains one)
 *   split_check    — a CHECK record mid-line: the line splits there
 *   split_table    — a TABLE record on a line with anything else: splits
 *   image_inline   — an IMAGE record sharing a line with text (kept as an
 *                    inline image — informational, round-trips exactly)
 *   cr_newlines    — a line ended in "\r\n", a lone "\r" or U+2029 (a
 *                    Windows paste): the editor and Pango break there, so
 *                    the model does too, and the saver writes "\n"
 *   run_split      — two consecutive TEXT records carried the same flags
 *                    (builds before 2026-08 wrote the title line as its
 *                    own record); the saver writes the maximal run
 *   action_dup     — an ACTION record repeated a uid already seen in the
 *                    blob (a copy of a line): dropped, that line has none
 *   action_stray   — an ACTION record mid-line, doubled, or on a line that
 *                    is not a real action line: kept on the block but not
 *                    written back
 *   stray_tag_line — a line under ON_FMT_TAGLINE that is not the first:
 *                    it becomes a PARA line
 *   bad_utf8       — a TEXT record or table cell that was not valid UTF-8:
 *                    each bad sequence becomes U+FFFD (the model's text is
 *                    always UTF-8; the editor, the title and the search
 *                    walk it as such)
 * `error` is the reader's message when the blob was malformed; the
 * document holds what parsed before that point.
 * ------------------------------------------------------------------------- */
typedef struct {
    guint mixed_para, unknown_flags;
    guint bullet_no_prefix, number_renumbered, styled_prefix;
    guint check_no_space, check_no_tag, check_no_box, split_check;
    guint split_table, image_inline;
    guint run_split, cr_newlines;
    guint action_dup, action_stray;
    guint stray_tag_line, bad_utf8;
    const gchar *error;
} OnDocLoadReport;

/* on_document_from_bnbf() — a document from a blob.  NULL/empty data is an
 * empty note.  `rep` is optional and is zeroed first.  Never returns NULL. */
OnDocument *on_document_from_bnbf(const guint8 *data, gsize len,
                                  OnDocLoadReport *rep);

/* on_document_to_bnbf() — the document as a new BNBF blob (g_free it);
 * `out_len` receives its size.  Adjacent same-flag runs — across block
 * boundaries too — merge into one TEXT record, so the output is the
 * maximal-run form the GtkTextBuffer serializer produces.                 */
guint8 *on_document_to_bnbf(const OnDocument *d, gsize *out_len);

/* on_document_add_tag_line() — give a note without a tag line (a note
 * with no content yet, a document from on_document_from_text) an empty
 * one at block 0; a no-op when it has one.  Like the loader, NOT an operation: no
 * undo step, no observer call — for a document not yet shown.            */
void on_document_add_tag_line(OnDocument *d);

/* on_document_load_report_is_clean() — no normalization counted, no
 * error (image_inline does not count).                  */
gboolean on_document_load_report_is_clean(const OnDocLoadReport *rep);

/* ---------------------------------------------------------------------------
 * POSITIONS
 * ------------------------------------------------------------------------- */
typedef struct {
    guint block;                     /* index into the blocks               */
    gint  cell;                      /* row*cols+col inside a TABLE, -1
                                        elsewhere                            */
    gsize offset;                    /* BYTE offset into that text          */
} OnPos;

/* on_document_text_at() — the OnText a position addresses: the block's
 * text, or the cell's; NULL for an image block or an invalid position.   */
OnText *on_document_text_at(const OnDocument *d, OnPos pos);

/* ---------------------------------------------------------------------------
 * OPERATIONS — every mutation.  Each keeps the invariants, records its
 * inverse in the undo log and notifies the observer.  All return FALSE
 * (and do nothing) on an invalid argument; the tests assert on TRUE.
 *
 * Text ops take an OnPos and work on block text or a cell alike.  Block
 * ops take a block index.  A group (on_document_begin_group /
 * end_group, nestable) makes several ops one undo step; an op outside
 * any group is a step of its own.
 * ------------------------------------------------------------------------- */

/* on_document_insert_text() — `n` bytes of `s` at `pos` under `flags`
 * (ON_FMT_RUN_MASK bits).  Refuses any line break in block text
 * (on_document_text_has_line_break); a cell may hold "\n".               */
gboolean on_document_insert_text(OnDocument *d, OnPos pos, const gchar *s,
                                 gsize n, guint32 flags);

/* on_document_delete_text() — the `n` bytes at `pos` (inline images in
 * the span go with it; undo brings them back).                            */
gboolean on_document_delete_text(OnDocument *d, OnPos pos, gsize n);

/* on_document_set_flags() — set or clear `mask` over the `n` bytes at
 * `pos`.                                                                  */
gboolean on_document_set_flags(OnDocument *d, OnPos pos, gsize n,
                               guint32 mask, gboolean on);

/* on_document_split_block() — cut text block `pos.block` at `pos.offset`:
 * the tail becomes a new block of the SAME kind right after it (list
 * continuation and "Enter on an empty item ends the list" are the
 * caller's policy, applied with set_kind afterwards).  The first half's
 * newline takes `eol_flags` (the inline flags the caller has armed); the
 * second keeps the original one.  `pos.cell` must be -1.  The tag line
 * is never split: FALSE.                                                  */
gboolean on_document_split_block(OnDocument *d, OnPos pos,
                                 guint32 eol_flags);

/* on_document_join_blocks() — append text block i+1 to text block i and
 * remove it; block i keeps its kind and takes i+1's newline flags.  The
 * tag line is never joined, to the title or to anything: FALSE.         */
gboolean on_document_join_blocks(OnDocument *d, guint i);

/* on_document_set_kind() — change a text block's kind (text kinds only;
 * never the tag line's, and never to TAGS: FALSE).                       */
gboolean on_document_set_kind(OnDocument *d, guint i, OnBlockKind kind);

/* on_document_set_checked() — a CHECK block's state.                     */
gboolean on_document_set_checked(OnDocument *d, guint i, gboolean checked);

/* on_document_set_eol_flags() — the inline flags on block i's newline.   */
gboolean on_document_set_eol_flags(OnDocument *d, guint i, guint32 flags);

/* on_document_insert_block() — put `block` at index i (<= n_blocks);
 * ownership passes to the document.  A TAGS block goes only at 0 of a
 * document without one, and nothing goes in front of the tag line:
 * FALSE (the block is not taken).                                         */
gboolean on_document_insert_block(OnDocument *d, guint i, OnBlock *block);

/* on_document_remove_block() — remove block i.  The last remaining block
 * (after the tag line) cannot be removed (a document is never empty), nor
 * the tag line: FALSE.                                                    */
gboolean on_document_remove_block(OnDocument *d, guint i);

/* ---------------------------------------------------------------------------
 * RANGES — what a selection is to the model.  Positions are ordered by
 * on_pos_cmp; an IMAGE or TABLE block is one unit: offset 0 is before it,
 * 1 after, and a range that crosses it takes the whole block.
 * ------------------------------------------------------------------------- */

/* on_pos_cmp() — document order: block, then cell, then offset.          */
gint on_pos_cmp(OnPos a, OnPos b);

/* on_document_copy_range() — a new document holding [a, b): partial first
 * and last text blocks, whole blocks between, uids cleared.  Two ends in
 * one table cell copy that cell's text as a PARA; ends in different
 * cells of one table copy the whole table.  Never NULL.                  */
OnDocument *on_document_copy_range(const OnDocument *d, OnPos a, OnPos b);

/* on_document_delete_range() — remove [a, b) as one undo group and join
 * what is left around it; `out` (optional) receives where the caret
 * belongs afterwards.  FALSE (nothing done) for an empty or invalid
 * range.                                                                  */
gboolean on_document_delete_range(OnDocument *d, OnPos a, OnPos b,
                                  OnPos *out);

/* on_document_insert_fragment() — insert the blocks of `frag` at `pos`
 * as one undo group: a single text block goes INTO the block at pos (runs
 * and inline images kept); more than one splits it and the fragment's
 * blocks land between the halves, keeping their kinds (a copied tag line
 * is always the fragment's first block, so it joins the line at pos as
 * text).  `out` (optional) receives the position just after the
 * inserted content.  Only at a text position (a cell takes plain text
 * alone: its lines join with spaces; the tag line takes the fragment's
 * words as #tags, on_document_append_tag).                               */
gboolean on_document_insert_fragment(OnDocument *d, OnPos pos,
                                     const OnDocument *frag, OnPos *out);

/* on_document_last_change() — the position the most recent operation
 * (or undo/redo step) touched: where a view puts the caret after undo. */
OnPos on_document_last_change(const OnDocument *d);

/* on_document_set_image_width() — the display width of an IMAGE block
 * (`inline_ord` -1) or of a text block's `inline_ord`-th inline image;
 * 0 = the default thumbnail size.                                         */
gboolean on_document_set_image_width(OnDocument *d, guint i, gint inline_ord,
                                     guint32 width);

/* on_document_table_set_header() — a TABLE block's header-row flag.      */
gboolean on_document_table_set_header(OnDocument *d, guint i,
                                      gboolean header);

/* on_document_table_insert_row() / remove_row() / insert_col() /
 * remove_col() — reshape TABLE block i at row/column `at` (insert: 0..n
 * inclusive; remove: 0..n-1, never the last one).                         */
gboolean on_document_table_insert_row(OnDocument *d, guint i, gint at);
gboolean on_document_table_remove_row(OnDocument *d, guint i, gint at);
gboolean on_document_table_insert_col(OnDocument *d, guint i, gint at);
gboolean on_document_table_remove_col(OnDocument *d, guint i, gint at);

/* ---------------------------------------------------------------------------
 * UNDO — a log of inverse operations, grouped.
 * ------------------------------------------------------------------------- */

/* on_document_begin_group() / end_group() — bracket several ops into one
 * undo step; nests.  An unbalanced begin leaves the group open, which is
 * what a view does while typing: it ends the group on the pause.         */
void on_document_begin_group(OnDocument *d);
void on_document_end_group(OnDocument *d);

/* on_document_undo() / redo() — step the log; FALSE when there is
 * nothing to step to.  Undo closes an open group first.                  */
gboolean on_document_undo(OnDocument *d);
gboolean on_document_redo(OnDocument *d);
gboolean on_document_can_undo(const OnDocument *d);
gboolean on_document_can_redo(const OnDocument *d);

/* on_document_undo_depth() — how many undo steps the log holds (an open
 * group counts as one).  A host that remembers the depth at its last save
 * knows whether the document has changed since without comparing bytes. */
guint on_document_undo_depth(const OnDocument *d);

/* on_document_clear_undo() — forget the whole history (after a load).    */
void on_document_clear_undo(OnDocument *d);

/* ---------------------------------------------------------------------------
 * ATTACHED FILES AND IMAGES — which note_file rows a document names.  A
 * picture's bytes and an attached file's bytes are each a note_file row of
 * the note; the document carries the row's id (OnInlineObject.file_id,
 * OnBlock.file_id).  The model knows nothing of the database: the host
 * hands it the reads and writes as callbacks.
 *
 * on_document_file_ids() — the id of every attached file and every STORED
 * image (file_id > 0) in the document, in order; with `with_history`,
 * also those the undo and redo history holds (text that was deleted but
 * can come back).  Ids may repeat.  A save keeps exactly these rows: with
 * the history, because an undo must find its row; without it (the history
 * just cleared), the rows the note's content names.  Returns a new GArray
 * of gint64 (free it with g_array_unref).
 *
 * on_document_fetch_images() — give every image whose bytes are not in
 * memory (a document straight from a version 9 blob) the bytes
 * `fetch(file_id, data)` returns (a new reference, or NULL when the row is
 * gone).  Returns FALSE when any image stayed without bytes — such a
 * document cannot be shown or saved.
 *
 * on_document_store_images() — give every image not stored yet
 * (file_id 0) the row `store(png, data)` makes for its bytes (0 when it
 * could not).  What a save does before it writes the blob, so a stored
 * blob never names row 0.  Returns FALSE when any image stayed unstored.
 *
 * on_document_remap_files() — for a DETACHED document (a fragment on its
 * way into a note): give every attached file the id `map(old, data)`
 * returns; a file it maps to 0 is removed from its line.  Every image is
 * forgotten as stored (file_id 0): its bytes are in memory and the next
 * save of the receiving note stores them as a row of its own; an image
 * with no bytes is removed from its line.  The undo history is cleared.
 * ------------------------------------------------------------------------- */
GArray *on_document_file_ids(const OnDocument *d, gboolean with_history);
gboolean on_document_fetch_images(OnDocument *d,
                                  GBytes *(*fetch)(gint64 id, gpointer data),
                                  gpointer data);
gboolean on_document_store_images(OnDocument *d,
                                  gint64 (*store)(GBytes *png, gpointer data),
                                  gpointer data);
void on_document_remap_files(OnDocument *d,
                             gint64 (*map)(gint64 id, gpointer data),
                             gpointer data);

/* ---------------------------------------------------------------------------
 * OBSERVER — what changed, for the layout.  Every callback is optional.
 * `block_changed(i)` — block i's content, kind, state or eol changed;
 * `blocks_inserted(i, n)` — n new blocks now sit at i (blocks after them
 * shifted); `blocks_removed(i, n)` — the n blocks at i are gone.
 * ------------------------------------------------------------------------- */
typedef struct {
    void (*block_changed)(OnDocument *d, guint i, gpointer data);
    void (*blocks_inserted)(OnDocument *d, guint i, guint n, gpointer data);
    void (*blocks_removed)(OnDocument *d, guint i, guint n, gpointer data);
} OnDocumentObserver;

void on_document_set_observer(OnDocument *d, const OnDocumentObserver *obs,
                              gpointer data);

/* ---------------------------------------------------------------------------
 * CHANGE FLAGS — what the host needs to know at save time, kept live by
 * the operations (never by scanning).  Each read clears its flag.
 *   tags    — an op created, changed or removed a run carrying ON_FMT_TAG
 *   actions — an op touched a block that was or became an action line,
 *             or changed the block structure
 * ------------------------------------------------------------------------- */
gboolean on_document_take_tags_modified(OnDocument *d);
gboolean on_document_take_actions_modified(OnDocument *d);

/* ---------------------------------------------------------------------------
 * DERIVED READS — computed from the blocks, nothing stored.
 * ------------------------------------------------------------------------- */

/* on_block_action_mark() — the byte offset of the '!' that opens the
 * block's action item, or -1 when the block holds none.  THE action-line
 * contract, in one place:
 *   - the kind must be PARA, H1 or H2: in a bullet, numbered or task line
 *     the first character is the prefix, and a code line is never an item;
 *   - the '!' must begin a word — the start of the line, or whitespace
 *     before it — so the one in "shipped it!" is prose;
 *   - with nothing but whitespace before it the '!' may be followed by
 *     anything, so a line of its own is an item however deeply indented
 *     under a heading ("\t! Call the vet"); further along the line a
 *     LETTER OR DIGIT must follow it at once ("asked Ann !send the
 *     quote") — the same thing a #tag asks of its '#' — which is what
 *     leaves "we shipped ! and went home" and "great work !!!"
 *     sentences;
 *   - the first '!' that qualifies is the mark, and the rest of the line
 *     after it is the item.
 * on_note_document_save (serialize.c) derives the note's task rows
 * through this same test.                                                */
gssize on_block_action_mark(const OnBlock *b);

/* on_block_is_action() — whether the block carries an action mark.       */
gboolean on_block_is_action(const OnBlock *b);

/* Titles derived from a note's first line are cut to this many characters
 * (the list views' sanity bound).                                         */
#define ON_TITLE_MAX_CHARS 80

/* ---------------------------------------------------------------------------
 * on_document_title_block() — the index of the title line: 1 when block 0
 * is the tag line, else 0 (a document without one).
 * ------------------------------------------------------------------------- */
guint on_document_title_block(const OnDocument *d);

/* ---------------------------------------------------------------------------
 * on_document_title() — the note's title: the first line after the tag
 * line that holds anything (text, or an image/table), rendered as plain
 * text and
 * whitespace-trimmed; `fallback` when that leaves nothing (no such line,
 * an object line, a blank line); cut to `max_chars` characters.  The
 * rule on_buffer_first_line applies to the GtkTextBuffer, so the two
 * agree on every note.  Returns a new string.
 * ------------------------------------------------------------------------- */
gchar *on_document_title(const OnDocument *d, const gchar *fallback,
                         glong max_chars);

/* ---------------------------------------------------------------------------
 * on_document_text_has_line_break() — whether `s` holds anything the loader
 * breaks a line at: "\n", "\r" (alone or in "\r\n") or U+2029 PARAGRAPH
 * SEPARATOR (U+2028 is not one).  THE one list (document.c line_break):
 * a line's text never holds one, so every path that puts outside text into
 * a line — typing, an action item's text, a title pulled from a task —
 * asks this.
 *   s — the bytes; n — their count.
 * ------------------------------------------------------------------------- */
gboolean on_document_text_has_line_break(const gchar *s, gsize n);

/* ---------------------------------------------------------------------------
 * on_document_from_text() — a document of PARA blocks, one per line of
 * `text` (broken like the loader breaks lines: "\n", "\r\n", "\r",
 * U+2029).  What `note new` and `note set` build, and a plain-text paste.
 * Invalid UTF-8 becomes U+FFFD and U+FFFC (an object with no image behind
 * it) is dropped.  Never NULL.
 * ------------------------------------------------------------------------- */
OnDocument *on_document_from_text(const gchar *text);

/* ---------------------------------------------------------------------------
 * on_document_tag_char() — THE rule for a #tag's word: can this character
 * be part of it?  Letters, digits, '_' and '-'.  The editor's tag capture
 * follows it.
 * ------------------------------------------------------------------------- */
gboolean on_document_tag_char(gunichar c);

/* ---------------------------------------------------------------------------
 * on_document_collect_tags() — the distinct #tag names in the note (runs
 * carrying ON_FMT_TAG, whitespace-trimmed, without the leading '#'), in
 * document order.  Returns a GList of new strings; g_list_free_full(list,
 * g_free).
 * ------------------------------------------------------------------------- */
GList *on_document_collect_tags(const OnDocument *d);

/* ---------------------------------------------------------------------------
 * on_document_tag_word() — a tag name as a #tag's word: what is not a tag
 * character (on_document_tag_char) is dropped, and a name of several
 * words is joined with each word capitalized ("Old Projects" →
 * "OldProjects", "Captain's Log" → "CaptainsLog"); one word is kept as it
 * is.  Returns a new string, or NULL when nothing is left; g_free it.
 * ------------------------------------------------------------------------- */
gchar *on_document_tag_word(const gchar *name);

/* ---------------------------------------------------------------------------
 * on_document_append_tag() — put "#word" (a word as on_document_tag_word
 * makes it) at the end of the tag line, after a space, unless a #tag of
 * the note already has that word in any case.  One undo step.  The
 * document must have a tag line (on_document_add_tag_line).
 * Returns TRUE when the tag was added.
 * ------------------------------------------------------------------------- */
gboolean on_document_append_tag(OnDocument *d, const gchar *word);

/* ---------------------------------------------------------------------------
 * on_document_lift_tag() — move the #tag whose span holds `at` (a body
 * line's text, not the tag line's) to the tag line: the span leaves the
 * line with the whitespace that set it off (as on_document_remove_tag
 * takes it) and its word goes on the tag line (on_document_append_tag;
 * already there in any case, it is only removed).  The line stays even
 * when nothing else is left on it.  One undo step.
 *   caret — a position in `d`, moved with the edit (may be NULL).
 * Returns TRUE when a tag was moved.
 * ------------------------------------------------------------------------- */
gboolean on_document_lift_tag(OnDocument *d, OnPos at, OnPos *caret);


/* ---------------------------------------------------------------------------
 * on_document_remove_tag() — take every #tag whose word is `word` (any
 * case) out of the note's text, with the space that set it off.  A body
 * paragraph left with nothing else on it is removed; the tag line and the
 * title line never are.  One undo step.
 * Returns TRUE when a tag was removed.
 * ------------------------------------------------------------------------- */
gboolean on_document_remove_tag(OnDocument *d, const gchar *word);

/* ---------------------------------------------------------------------------
 * ACTION ITEMS BY ORDINAL — the note's REAL action lines numbered in
 * document order: a block carrying an action mark (on_block_action_mark)
 * whose rest of line is more than whitespace and a "due <date>" (bare
 * "!" lines and lines that are only a due date do not count — the
 * extractor's numbering, so ord n here is ord n in the action_items
 * table).  Each
 * rewrite is one undo group and returns FALSE when there is no such item.
 * ------------------------------------------------------------------------- */

/* on_document_action_blocks() — block indices of the real action lines,
 * ord order.  Returns a new GArray of guint; g_array_unref() it.         */
GArray *on_document_action_blocks(const OnDocument *d);

/* on_document_action_ord() — the ord (position among the real action
 * lines) of the line carrying `uid`, or -1.  THE uid → line resolution
 * every writer uses, so an edit addressed by identity lands on the line
 * that identity is on now, unsaved edits included.                        */
gint on_document_action_ord(const OnDocument *d, gint64 uid);

/* on_document_block_action() — the fields of the real action item in
 * block `block`: `text` (new string — after the '!' and its leading
 * whitespace, before any "due <date>", trailing whitespace trimmed),
 * `due` (local-midnight UNIX time, 0 = none) and `done` (every non-space
 * character after the '!' carries STRIKE).  Any output may be NULL.
 * FALSE — nothing written — when the block is not a real action line.
 * on_document_action_blocks() + this is how the action_items mirror is
 * extracted, so what it reports IS what ord n in the table means.       */
gboolean on_document_block_action(const OnDocument *d, guint block,
                                  gchar **text, gint64 *due, gboolean *done);

/* on_document_action_strike() — strike (done) or un-strike everything
 * after the '!'.                                                          */
gboolean on_document_action_strike(OnDocument *d, gint ord, gboolean done);

/* on_document_action_due() — rewrite the "due <date>" suffix: any
 * existing one is removed, then " due YYYY-MM-DD" appended for a non-zero
 * `due` (local-midnight UNIX time); the appended text takes the item
 * text's strike state so a done item stays done.                         */
gboolean on_document_action_due(OnDocument *d, gint ord, gint64 due);

/* on_document_action_text() — replace the item TEXT, keeping the '!'
 * prefix, the line's own spacing and any trailing "due <date>"; the new
 * text (less its outer spaces) is given the old text's strike state.  Refused (FALSE,
 * the document unchanged) when `text` is empty, not UTF-8, holds a line
 * break (on_document_text_has_line_break) or U+FFFC, would not read back as itself less its outer spaces (it ends
 * in what parses as a due date), would leave the line no longer an item,
 * or when the old text holds an inline image.             */
gboolean on_document_action_text(OnDocument *d, gint ord,
                                 const gchar *text);

/* on_document_plain_text() — the note as plain text: one line per block
 * (list prefixes rendered, U+FFFC dropped), table cells space-separated
 * on the table's line.  Returns a new string.                             */
gchar *on_document_plain_text(const OnDocument *d);

/* on_document_plain_range() — blocks `first` to `last` (inclusive; `last`
 * is clamped to the final block) as plain text, one line per block, each
 * rendered exactly as on_document_plain_text() renders it (numbered lines
 * keep the number of the run they belong to).  Returns a new string.      */
gchar *on_document_plain_range(const OnDocument *d, guint first, guint last);

/* on_document_image_count() — every image, block and inline, in document
 * order: the ordinal the media browser addresses images by.              */
gint on_document_image_count(const OnDocument *d);

/* on_document_image_nth() — the `ord`-th image's bytes (borrowed; NULL
 * until on_document_fetch_images) and display width, or NULL when there
 * is no such image.                                                      */
GBytes *on_document_image_nth(const OnDocument *d, gint ord,
                              guint32 *display_width);

#endif /* ON_DOCUMENT_H */
