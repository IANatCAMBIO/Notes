/* ===========================================================================
 * serialize.c — the blob side of a note (implementation)
 *
 * What reads or writes a note's BNBF blob WITHOUT building a document:
 * the record walks behind the body_text cache and the image ordinals the
 * media browser addresses, and on_note_document_load /
 * on_note_document_save — the document's two ends.
 * =========================================================================== */

#include "serialize.h"
#include "db.h"                      /* OnActionItem (extraction result)    */

#include <string.h>

/*
 * on_note_count_images — see serialize.h.
 */
gint
on_note_count_images(const guint8 *data, gsize len)
{
    OnBnbfReader r;                  /* the shared record walker            */
    if (data == NULL || !on_bnbf_open(&r, data, len))
        return 0;

    gint n = 0;                      /* images seen so far                  */
    OnBnbfRecord rec;                /* the record being walked past        */
    while (on_bnbf_next(&r, &rec)) {
        if (rec.type == ON_REC_IMAGE)
            n++;
        else if (rec.type == ON_REC_TABLE)
            on_table_free(rec.table);    /* the reader hands ownership over */
    }
    return n;
}

/*
 * on_note_image_nth_png — see serialize.h.
 */
GBytes *
on_note_image_nth_png(OnDatabase *db, const guint8 *data, gsize len, gint ord)
{
    OnBnbfReader r;                  /* the shared record walker            */
    if (data == NULL || ord < 0 || !on_bnbf_open(&r, data, len))
        return NULL;

    gint n = 0;                      /* images seen so far                  */
    OnBnbfRecord rec;                /* the record being walked past        */
    GBytes *out = NULL;              /* the one picture we take             */
    while (on_bnbf_next(&r, &rec)) {
        if (rec.type == ON_REC_TABLE) {
            on_table_free(rec.table);
        } else if (rec.type == ON_REC_IMAGE && n++ == ord) {
            out = rec.png != NULL ? g_bytes_new(rec.png, rec.n_png)
                                  : on_db_note_file_bytes(db, rec.file_id);
            break;
        }
    }
    return out;
}

/*
 * fetch_image_row — on_document_fetch_images' read: a picture's bytes
 * from its note_file row.
 *
 * Inputs:
 *   id   — the row
 *   data — the OnDatabase
 *
 * Output: a new GBytes, or NULL when the row is gone.
 */
static GBytes *
fetch_image_row(gint64 id, gpointer data)
{
    return on_db_note_file_bytes(data, id);
}

/*
 * StoreImages — what store_image_row is handed: the database and the note
 * whose rows the pictures become.
 */
typedef struct {
    OnDatabase *db;
    gint64      note_id;
} StoreImages;

/*
 * store_image_row — on_document_store_images' write: a picture's bytes
 * into a new note_file row of the note being saved.
 *
 * Inputs:
 *   png  — the picture's bytes
 *   data — the StoreImages
 *
 * Output: the new row's id, or 0 when it could not be written.
 */
static gint64
store_image_row(GBytes *png, gpointer data)
{
    const StoreImages *si = data;
    gsize n;
    const guint8 *bytes = g_bytes_get_data(png, &n);
    return on_db_note_file_add_bytes(si->db, si->note_id, ON_IMAGE_FILE_NAME,
                                     bytes, n);
}

/*
 * on_note_extract_text — see serialize.h.
 */
gchar *
on_note_extract_text(const guint8 *data, gsize len)
{
    /* Through the model, so there is ONE definition of a line's text.
     * Parsing decodes no image — the PNG bytes are carried verbatim.     */
    OnDocLoadReport rep;             /* what the reader met                 */
    OnDocument *doc = on_document_from_bnbf(data, len, &rep);
    gchar *text = rep.error == NULL ? on_document_plain_text(doc) : NULL;
    on_document_free(doc);
    return text;
}

/*
 * on_note_text_cached — see serialize.h.
 */
gchar *
on_note_text_cached(OnDatabase *db, gint64 id)
{
    gchar *cached = on_db_note_body_text(db, id);
    if (cached != NULL)
        return cached;

    gsize   blob_len = 0;            /* stored blob size                    */
    guint8 *blob = NULL;             /* the stored blob                     */
    if (!on_db_note_load(db, id, &blob, &blob_len))
        return NULL;
    if (blob == NULL)
        return g_strdup("");

    gchar *text = on_note_extract_text(blob, blob_len);
    g_free(blob);
    if (text != NULL)
        on_db_note_set_body_text(db, id, text);
    return text;
}

/*
 * on_note_document_load — see serialize.h.
 */
OnDocument *
on_note_document_load(OnDatabase *db, gint64 id)
{
    gsize   blob_len = 0;            /* stored blob size                    */
    guint8 *blob = NULL;             /* the stored blob                     */
    if (!on_db_note_load(db, id, &blob, &blob_len))
        return NULL;

    OnDocLoadReport rep;             /* what the reader met                 */
    OnDocument *doc = on_document_from_bnbf(blob, blob_len, &rep);
    g_free(blob);
    if (rep.error != NULL) {
        /* A partial document saved back would truncate the note.          */
        g_warning("note %" G_GINT64_FORMAT " cannot be read: %s", id, rep.error);
        on_document_free(doc);
        return NULL;
    }
    if (!on_document_fetch_images(doc, fetch_image_row, db)) {
        /* A document saved back without the picture would drop it.        */
        g_warning("note %" G_GINT64_FORMAT " cannot be read: an image's row "
                  "is missing", id);
        on_document_free(doc);
        return NULL;
    }
    on_document_add_tag_line(doc);   /* a note with no content yet        */
    return doc;
}

/* ---------------------------------------------------------------------------
 * FreshUids — the uids one save handed to a document's lines
 * (on_db_action_uid_alloc), kept until its transaction ends: they exist
 * only if it commits.
 * ------------------------------------------------------------------------- */
typedef struct {
    OnDocument *doc;                 /* the saved document (not owned)      */
    GHashTable *uids;                /* gint64 uid -> itself (owned keys)   */
} FreshUids;

/*
 * fresh_uids_end — an on_db_txn_on_end hook: the save's transaction ended.
 * Not committed: every line still carrying one of the save's fresh uids
 * goes back to uid 0, so the next save allocates again — a rolled-back
 * uid left in the document would be handed out a second time and two
 * lines would claim one task.  Committed: nothing to do.  Frees `data`.
 *
 * Inputs:
 *   data      — the FreshUids
 *   committed — whether the save's transaction committed
 *
 * Output: none.
 */
static void
fresh_uids_end(gpointer data, gboolean committed)
{
    FreshUids *fresh = data;
    if (!committed) {
        GArray *blocks = on_document_action_blocks(fresh->doc);
        for (guint i = 0; i < blocks->len; i++) {
            OnBlock *b = on_document_block(fresh->doc, g_array_index(blocks, guint, i));
            if (g_hash_table_contains(fresh->uids, &b->action_uid))
                b->action_uid = 0;
        }
        g_array_unref(blocks);
    }
    g_hash_table_destroy(fresh->uids);
    g_free(fresh);
}

/*
 * on_note_document_save — see serialize.h.
 */
gboolean
on_note_document_save(OnDatabase *db, gint64 id, OnDocument *doc,
                      gboolean sync_actions, gboolean *changed)
{
    return on_note_document_save_holding(db, id, doc, sync_actions, G_MAXUINT, changed);
}

/*
 * on_note_document_save_holding — see serialize.h.
 */
gboolean
on_note_document_save_holding(OnDatabase *db, gint64 id, OnDocument *doc,
                              gboolean sync_actions, guint hold_block,
                              gboolean *changed)
{
    if (changed != NULL)
        *changed = FALSE;
    gboolean own;                    /* this call's transaction?            */
    if (!on_db_txn_begin(db, &own))
        return FALSE;

    /* 1. Identities, before the bytes: dedupe, then allocate.  The fresh
     *    uids are taken back if the transaction does not commit.          */
    GArray *blocks = on_document_action_blocks(doc);
    GHashTable *seen = g_hash_table_new(g_int64_hash, g_int64_equal);
    FreshUids *fresh = g_new0(FreshUids, 1);
    fresh->doc  = doc;
    fresh->uids = g_hash_table_new_full(g_int64_hash, g_int64_equal, g_free, NULL);
    on_db_txn_on_end(db, fresh_uids_end, fresh);
    GList *items = NULL;             /* the lines as OnActionItem, reversed */
    gboolean ok = TRUE;              /* the outcome                         */
    for (guint i = 0; i < blocks->len && ok; i++) {
        OnBlock *b = on_document_block(doc, g_array_index(blocks, guint, i));
        if (b->action_uid != 0 && g_hash_table_contains(seen, &b->action_uid))
            b->action_uid = 0;       /* a pasted copy: a new item           */
        if (b->action_uid == 0) {
            b->action_uid = on_db_action_uid_alloc(db);
            ok = b->action_uid != 0;
            if (ok)
                g_hash_table_add(fresh->uids, g_memdup2(&b->action_uid, sizeof b->action_uid));
        }
        g_hash_table_add(seen, &b->action_uid);
        OnActionItem *it = g_new0(OnActionItem, 1);
        guint block = g_array_index(blocks, guint, i);
        on_document_block_action(doc, block, &it->text, &it->due, &it->done);
        guint first = on_document_title_block(doc);  /* never the tag line */
        if (block > first + ON_ACTION_CONTEXT_BEFORE)
            first = block - ON_ACTION_CONTEXT_BEFORE;
        it->context = on_document_plain_range(doc, first, block);
        it->held    = block == hold_block;
        it->uid     = b->action_uid;
        it->ord     = (gint)i;
        it->note_id = id;
        items = g_list_prepend(items, it);
    }
    items = g_list_reverse(items);
    g_hash_table_destroy(seen);
    g_array_unref(blocks);

    /* 2. The pictures not stored yet, then the note itself.               */
    if (ok) {
        StoreImages si = { db, id };
        ok = on_document_store_images(doc, store_image_row, &si);
    }
    if (ok) {
        gsize blob_len;              /* serialized content size             */
        guint8 *blob  = on_document_to_bnbf(doc, &blob_len);
        gchar  *title = on_document_title(doc, SHARED_DB_NOTE_DEFAULT_TITLE,
                                          ON_TITLE_MAX_CHARS);
        gchar  *body  = on_document_plain_text(doc);
        ok = on_db_note_save(db, id, title, blob, blob_len, body);
        g_free(body);
        g_free(title);
        g_free(blob);
    }
    if (ok) {
        GArray *files = on_document_file_ids(doc, TRUE);
        ok = on_db_note_files_keep(db, id, (const gint64 *)files->data, files->len);
        g_array_unref(files);
    }

    /* 3. The tasks the lines are: the push.                               */
    if (ok && sync_actions)
        ok = on_db_note_save_actions(db, id, items, changed);
    on_db_action_list_free(items);
    return on_db_txn_end(db, own, ok);
}

/*
 * on_note_files_sweep — see serialize.h.
 */
gboolean
on_note_files_sweep(OnDatabase *db, gint64 note_id)
{
    GArray *notes;                   /* the notes to settle                 */
    if (note_id != 0) {
        notes = g_array_new(FALSE, FALSE, sizeof(gint64));
        g_array_append_val(notes, note_id);
    } else {
        notes = on_db_note_ids_with_files(db);
    }
    gboolean all = TRUE;             /* every note settled so far           */
    for (guint i = 0; i < notes->len; i++) {
        gint64  id = g_array_index(notes, gint64, i);
        guint8 *blob = NULL;
        gsize   len  = 0;
        if (!on_db_note_load(db, id, &blob, &len))
            continue;                /* gone (its files went with it)       */
        GArray *keep = g_array_new(FALSE, FALSE, sizeof(gint64));
        OnBnbfReader r;
        OnBnbfRecord rec;
        gboolean readable = blob == NULL;    /* no content: names nothing   */
        if (blob != NULL && on_bnbf_open(&r, blob, len)) {
            while (on_bnbf_next(&r, &rec)) {
                if (rec.type == ON_REC_TABLE)
                    on_table_free(rec.table);
                else if ((rec.type == ON_REC_FILE || rec.type == ON_REC_IMAGE) &&
                         rec.file_id > 0)
                    g_array_append_val(keep, rec.file_id);
            }
            readable = r.error == NULL && r.saw_end;
        }
        g_free(blob);
        if (readable)
            all = on_db_note_files_keep(db, id, (const gint64 *)keep->data,
                                        keep->len) && all;
        else
            g_warning("note %" G_GINT64_FORMAT ": unreadable content, "
                      "its files are kept", id);
        g_array_unref(keep);
    }
    g_array_unref(notes);
    return all;
}

/*
 * on_note_images_to_files — see serialize.h.
 */
gint
on_note_images_to_files(OnDatabase *db)
{
    GArray *notes = on_db_notes_before_version(db, ON_BNBF_VERSION);
    gint    done  = 0;               /* notes moved                         */
    for (guint i = 0; i < notes->len; i++) {
        gint64      note_id = g_array_index(notes, gint64, i);
        OnNoteStamp stamp;           /* updated_at before the rewrite       */
        gboolean    own;             /* this note's transaction?            */
        if (!on_db_txn_begin(db, &own))
            continue;
        OnDocument *doc = NULL;      /* the note, its pictures in memory    */
        gboolean ok = on_db_note_stamp(db, note_id, &stamp) &&
                      (doc = on_note_document_load(db, note_id)) != NULL &&
                      on_note_document_save(db, note_id, doc, TRUE, NULL) &&
                      on_db_note_set_updated_at(db, note_id, stamp.updated_at);
        if (!ok)
            g_warning("images: note %" G_GINT64_FORMAT " could not be moved "
                      "into the database's file rows", note_id);
        if (on_db_txn_end(db, own, ok) && ok)
            done++;
        on_note_document_release(db, doc);
    }
    g_array_unref(notes);
    return done;
}

/*
 * on_note_document_save_tags — see serialize.h.
 */
gboolean
on_note_document_save_tags(OnDatabase *db, gint64 id, const OnDocument *doc)
{
    GList   *tags = on_document_collect_tags(doc);
    gboolean ok   = on_db_note_set_text_tags(db, id, tags);
    g_list_free_full(tags, g_free);
    return ok;
}

/*
 * on_note_new_from_text — see serialize.h.
 */
gint64
on_note_new_from_text(OnDatabase *db, const gchar *tag, const gchar *text)
{
    return on_note_new_from_document(db, tag, on_document_from_text(text));
}

/*
 * on_note_new_from_document — see serialize.h.
 */
gint64
on_note_new_from_document(OnDatabase *db, const gchar *tag, OnDocument *doc)
{
    gboolean own;                    /* this call's transaction?            */
    if (!on_db_txn_begin(db, &own)) {
        on_document_free(doc);
        return 0;
    }
    gint64      id   = on_db_note_create(db);
    on_document_add_tag_line(doc);
    gchar      *word = on_document_tag_word(tag);
    if (word != NULL)
        on_document_append_tag(doc, word);
    g_free(word);
    /* Tags first: the task of every '!' line takes the note's tags.      */
    gboolean    ok   = id != 0 &&
                      on_note_document_save_tags(db, id, doc) &&
                      on_note_document_save(db, id, doc, TRUE, NULL);
    on_note_document_release(db, doc);
    return on_db_txn_end(db, own, ok) ? id : 0;
}

/*
 * document_free_end — an on_db_txn_on_end hook: free a document once the
 * transaction its save joined has ended (its FreshUids hook, registered
 * earlier, has run by then).
 *
 * Inputs:
 *   data      — the OnDocument
 *   committed — unused
 *
 * Output: none.
 */
static void
document_free_end(gpointer data, gboolean committed)
{
    (void)committed;
    on_document_free(data);
}

/*
 * on_note_document_release — see serialize.h.
 */
void
on_note_document_release(OnDatabase *db, OnDocument *doc)
{
    if (doc != NULL && !on_db_txn_on_end(db, document_free_end, doc))
        on_document_free(doc);
}

/*
 * action_unmark — turn the real action line in `block` into a plain line:
 * delete the line's '!' (wherever on the line it is — on_block_action_mark)
 * and the whitespace after it, again while a '!' follows (so "!! x" does
 * not stay an item), as one undo group; the rest — whatever stood before
 * the mark, the text, a "due <date>" suffix, its formatting — stays.
 * The block's uid is cleared, so the line is no longer that item (an undo
 * brings the '!' back as a NEW item, the deleted task staying deleted).
 *
 * `mark` goes where the '!' was (serialize.h: ON_ACTION_DONE_MARK for a
 * task completed before it went, ON_ACTION_DROPPED_MARK for one given up
 * on), so that the line says how its work ended rather than reading as an
 * ordinary sentence someone once wrote.  It is inserted with NO inline
 * flags, so it stays upright beside the struck text of a line Tasks had
 * already ticked.  NULL leaves the line bare, which is what a line that
 * never stood for a task of the user's wants (on_note_for_event).
 *
 * Inputs:
 *   doc   — the document
 *   block — the block index of an action line (on_block_is_action)
 *   mark  — the text to put in the '!'s place, or NULL for none
 *
 * Output: none.
 */
static void
action_unmark(OnDocument *doc, guint block, const gchar *mark)
{
    OnBlock     *b    = on_document_block(doc, block);
    const gchar *text = b->text->text->str;
    gsize        mark_at = (gsize)on_block_action_mark(b);
    gsize        n       = mark_at;  /* end of the mark run to delete       */
    while (text[n] == '!') {
        n++;
        while (text[n] != '\0' && g_ascii_isspace((guchar)text[n]))
            n++;
    }
    OnPos at = { block, -1, mark_at };
    on_document_begin_group(doc);
    on_document_delete_text(doc, at, n - mark_at);
    if (mark != NULL)
        on_document_insert_text(doc, at, mark, strlen(mark), 0);
    on_document_end_group(doc);
    b->action_uid = 0;
}

/* The line above an event note's attendees. */
static const char event_attendees_head[] = "Attendees:";

/*
 * put_line — copy one line of text and end it, a line break inside it made
 * a space (it would split the line).
 *
 * Inputs:
 *   at   — where to write; room for strlen(text) + 1 bytes
 *   text — the line
 *
 * Output: where the next line goes.
 */
static char *
put_line(char *at, const char *text)
{
    for (; *text != '\0'; text++)
        *at++ = *text == '\n' || *text == '\r' ? ' ' : *text;
    *at++ = '\n';
    return at;
}

/*
 * event_note_text — the plain text of an event's new note: the title on
 * the first line; then, when it has attendees, event_attendees_head, one
 * line per attendee and an empty line setting them apart; then one empty
 * line, where the writing starts.
 *
 * Inputs:
 *   title       — the title
 *   attendees   — the attendees' names
 *   n_attendees — how many
 *
 * Output: the text (free()), or NULL when memory runs out.
 */
static char *
event_note_text(const char *title, const char *const *attendees, size_t n_attendees)
{
    size_t size = strlen(title) + sizeof event_attendees_head + 3;
    for (size_t i = 0; i < n_attendees; i++)
        size += strlen(attendees[i]) + 1;
    char *text = malloc(size);
    if (text == NULL)
        return NULL;
    char *at = put_line(text, title);
    if (n_attendees > 0)
        at = put_line(at, event_attendees_head);
    for (size_t i = 0; i < n_attendees; i++)
        at = put_line(at, attendees[i]);
    if (n_attendees > 0)
        *at++ = '\n';
    *at = '\0';
    return text;
}

/*
 * on_note_for_event — see serialize.h.
 */
int64_t
on_note_for_event(OnDatabase *db, const char *event_id, int64_t occurrence, const char *title,
                  const char *const *attendees, size_t n_attendees, bool *created)
{
    if (created != NULL)
        *created = false;
    gboolean own;                    /* this call's transaction?            */
    if (!on_db_txn_begin(db, &own))
        return 0;
    int64_t note_id = on_db_event_note(db, event_id, occurrence);
    if (note_id != 0)
        return on_db_txn_end(db, own, TRUE) ? note_id : 0;

    char *text = event_note_text(title, attendees, n_attendees);
    if (text == NULL) {
        on_db_txn_end(db, own, FALSE);
        return 0;
    }
    OnDocument *doc = on_document_from_text(text);
    free(text);
    if (on_block_is_action(on_document_block(doc, 0)))
        action_unmark(doc, 0, NULL);    /* a generated title, never a task */
    /* Title, head, the attendees, two empty lines: bullets between. */
    for (guint i = 2; n_attendees > 0 && i + 2 < on_document_n_blocks(doc); i++)
        on_document_set_kind(doc, i, ON_BLOCK_BULLET);
    note_id = on_note_new_from_document(db, NULL, doc);
    bool ok = note_id != 0 && on_db_event_note_bind(db, event_id, occurrence, note_id);
    if (!on_db_txn_end(db, own, ok))
        return 0;
    if (created != NULL)
        *created = true;
    return note_id;
}

/*
 * on_note_document_reconcile — see serialize.h.
 */
gint
on_note_document_reconcile(OnDatabase *db, gint64 id, OnDocument *doc,
                           gboolean *changed)
{
    gboolean ok = TRUE;              /* every write succeeded               */
    gboolean edited = FALSE;         /* the document was rewritten          */
    gboolean push   = FALSE;         /* a render was refused                */
    GArray  *rows   = on_db_action_links(db, id);
    for (guint r = 0; r < rows->len && ok; r++) {
        OnActionLink *row = &g_array_index(rows, OnActionLink, r);
        gint ord = on_document_action_ord(doc, row->uid);
        if (row->deleted && !row->seen_deleted) {
            /* Deleted elsewhere: the line becomes plain text, marked for
             * how its work ended — `row->done` is the TASK's status, which
             * a tombstone keeps — and the link goes. */
            if (ord >= 0) {
                GArray *blocks = on_document_action_blocks(doc);
                action_unmark(doc, g_array_index(blocks, guint, ord),
                              row->done ? ON_ACTION_DONE_MARK : ON_ACTION_DROPPED_MARK);
                g_array_unref(blocks);
                edited = TRUE;
            }
            ok = on_db_action_link_delete(db, row->uid);
            continue;
        }
        if (row->deleted || row->seen_deleted)
            continue;                /* Notes' own tombstone, or restored
                                        elsewhere with no line: nothing to
                                        pull                                */
        gchar   *text = NULL;        /* the line as it reads now            */
        gint64   due  = 0;
        gboolean done = FALSE;
        if (ord >= 0) {
            GArray *blocks = on_document_action_blocks(doc);
            on_document_block_action(doc, g_array_index(blocks, guint, ord),
                                     &text, &due, &done);
            g_array_unref(blocks);
        }
        gboolean seen = FALSE;       /* a seen_* value moved to the task's  */
        if (on_db_action_link_title_moved(row)) {
            /* A title with a NUL or invalid UTF-8 is refused like one the
             * line cannot take (a line break, empty, ending in a due).     */
            gboolean same = row->title_ok && g_strcmp0(text, row->title) == 0;
            if (ord >= 0 && !same) {
                if (row->title_ok && on_document_action_text(doc, ord, row->title))
                    edited = TRUE;
                else
                    push = TRUE;     /* the line keeps its text; the push
                                        writes it back to the task          */
            }
            on_db_action_link_agree_title(row, row->title, row->title_len);
            seen = TRUE;
        }
        if (row->done != row->seen_done) {
            if (ord >= 0 && done != row->done)
                edited |= on_document_action_strike(doc, ord, row->done);
            row->seen_done = row->done;
            seen = TRUE;
        }
        if (row->due != row->seen_due) {
            if (ord >= 0 && due != row->due) {
                if (on_document_action_due(doc, ord, row->due))
                    edited = TRUE;
                else
                    push = TRUE;     /* a time the line cannot show        */
            }
            row->seen_due = row->due;
            seen = TRUE;
        }
        g_free(text);
        if (seen)
            ok = on_db_action_link_update(db, row);
    }
    g_array_unref(rows);
    if (changed != NULL)
        *changed = edited;
    if (!ok)
        return -1;
    return edited || push ? 1 : 0;
}
