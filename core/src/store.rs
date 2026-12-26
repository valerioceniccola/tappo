//! Local message store.
//!
//! Tappo keeps chats and messages on disk in SQLite and only loads the page
//! the UI is showing. Nothing here holds a whole chat in memory, which is
//! what keeps the app's RAM low no matter how much history there is.

use std::path::Path;

use rusqlite::{Connection, OptionalExtension, params};

use crate::types::{PinnedMessage, ReactionInfo, ChatMessage, ChatSummary, MessageKind, MessageStatus, SendRule, StarredMessage};

const SCHEMA_VERSION: i64 = 1;

/// SQL for the name of the person at `jid_expr`: a saved address-book name
/// wins over a push name, and both are searched under the person's phone
/// number and LID, since WhatsApp files them under either.
fn name_sql(jid_expr: &str) -> String {
    person_name_sql(jid_expr, "COALESCE(NULLIF(k.name, ''), NULLIF(k.push_name, ''))")
}

/// Like `name_sql`, but only a name saved in the address book.
fn saved_name_sql(jid_expr: &str) -> String {
    person_name_sql(jid_expr, "NULLIF(k.name, '')")
}

fn person_name_sql(jid_expr: &str, value: &str) -> String {
    format!(
        "(SELECT {v}
          FROM contacts k
          WHERE (k.jid = {x}
                 OR k.jid = (SELECT canonical FROM aliases WHERE alias = {x})
                 OR k.jid IN (SELECT alias FROM aliases WHERE canonical = {x}))
            AND {v} IS NOT NULL
          ORDER BY COALESCE(k.name, '') <> '' DESC, k.jid = {x} DESC
          LIMIT 1)",
        x = jid_expr,
        v = value
    )
}

/// A message row with its encoded protobuf, decoded into media details.
struct RowMessage {
    msg: ChatMessage,
    raw: Option<Vec<u8>>,
}

impl RowMessage {
    fn finish(self) -> ChatMessage {
        let mut msg = self.msg;
        if let Some(raw) = self.raw
            && !msg.deleted
            && let Ok(proto) = whatsapp_rust::waproto::prelude::protobuf_codec::message_decode(&raw)
        {
            let (media, link) = crate::convert::details(&proto);
            msg.media = media;
            msg.link_preview = link;
            msg.forwarded = crate::convert::forwarded(&proto);
            msg.extra = crate::convert::extra(&proto);
            msg.disappearing = crate::convert::disappearing(&proto);
        }
        msg
    }
}

pub struct Store {
    conn: Connection,
}

/// A message as written to the store. `raw` is the encoded protobuf, kept on
/// disk so a reply can quote the original and media can be fetched later.
#[derive(Debug, Clone, Default)]
pub struct NewMessage {
    pub chat_id: String,
    pub id: String,
    pub sender_id: String,
    pub sender_name: Option<String>,
    pub from_me: bool,
    pub timestamp: i64,
    pub kind: MessageKind,
    pub text: Option<String>,
    pub status: MessageStatus,
    pub reply_to_id: Option<String>,
    pub reply_preview: Option<String>,
    pub reply_sender_id: Option<String>,
    pub raw: Option<Vec<u8>>,
}

#[derive(Debug, Clone, Default)]
pub struct ChatMeta {
    pub id: String,
    pub title: Option<String>,
    pub is_group: bool,
    pub unread: Option<u32>,
    pub pinned: Option<bool>,
    pub muted_until: Option<i64>,
    pub archived: Option<bool>,
    pub last_ts: Option<i64>,
    pub hidden: Option<bool>,
}

impl Store {
    pub fn open(path: &Path) -> rusqlite::Result<Self> {
        let conn = Connection::open(path)?;
        let store = Self::init(conn)?;
        // Chats saved twice before their two addresses were linked.
        store.merge_aliased_chats()?;
        Ok(store)
    }

    #[cfg(test)]
    pub fn open_in_memory() -> rusqlite::Result<Self> {
        Self::init(Connection::open_in_memory()?)
    }

    fn init(conn: Connection) -> rusqlite::Result<Self> {
        // Small page cache: the UI pages through the DB instead of caching.
        conn.execute_batch(
            "PRAGMA journal_mode = WAL;
             PRAGMA synchronous = NORMAL;
             PRAGMA cache_size = -2000;
             PRAGMA temp_store = FILE;
             PRAGMA foreign_keys = ON;",
        )?;
        let version: i64 = conn.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        if version < SCHEMA_VERSION {
            conn.execute_batch(
                "CREATE TABLE IF NOT EXISTS chats (
                    id TEXT PRIMARY KEY,
                    title TEXT,
                    is_group INTEGER NOT NULL DEFAULT 0,
                    last_ts INTEGER NOT NULL DEFAULT 0,
                    last_preview TEXT,
                    last_from_me INTEGER NOT NULL DEFAULT 0,
                    unread INTEGER NOT NULL DEFAULT 0,
                    pinned INTEGER NOT NULL DEFAULT 0,
                    muted_until INTEGER NOT NULL DEFAULT 0,
                    archived INTEGER NOT NULL DEFAULT 0
                );
                CREATE TABLE IF NOT EXISTS messages (
                    chat_id TEXT NOT NULL,
                    id TEXT NOT NULL,
                    sender_id TEXT NOT NULL,
                    sender_name TEXT,
                    from_me INTEGER NOT NULL,
                    ts INTEGER NOT NULL,
                    kind INTEGER NOT NULL,
                    text TEXT,
                    status INTEGER NOT NULL,
                    edited INTEGER NOT NULL DEFAULT 0,
                    deleted INTEGER NOT NULL DEFAULT 0,
                    reply_to_id TEXT,
                    reply_preview TEXT,
                    raw BLOB,
                    PRIMARY KEY (chat_id, id)
                ) WITHOUT ROWID;
                CREATE INDEX IF NOT EXISTS messages_by_time ON messages (chat_id, ts);
                CREATE TABLE IF NOT EXISTS reactions (
                    chat_id TEXT NOT NULL,
                    message_id TEXT NOT NULL,
                    sender_id TEXT NOT NULL,
                    emoji TEXT NOT NULL,
                    PRIMARY KEY (chat_id, message_id, sender_id)
                ) WITHOUT ROWID;
                CREATE TABLE IF NOT EXISTS contacts (
                    jid TEXT PRIMARY KEY,
                    name TEXT,
                    push_name TEXT
                );
                CREATE TABLE IF NOT EXISTS aliases (
                    alias TEXT PRIMARY KEY,
                    canonical TEXT NOT NULL
                );",
            )?;
            conn.pragma_update(None, "user_version", SCHEMA_VERSION)?;
        }
        // Names are looked up across the LID ↔ phone-number aliases of a person.
        conn.execute_batch(
            "CREATE INDEX IF NOT EXISTS aliases_by_canonical ON aliases (canonical);
             CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
             -- Starred messages; a star may arrive before its message.
             CREATE TABLE IF NOT EXISTS stars (
                 chat_id TEXT NOT NULL,
                 message_id TEXT NOT NULL,
                 starred_at INTEGER NOT NULL,
                 PRIMARY KEY (chat_id, message_id)
             ) WITHOUT ROWID;
             CREATE TABLE IF NOT EXISTS polls (
                 chat_id TEXT NOT NULL,
                 id TEXT NOT NULL,
                 secret BLOB NOT NULL,
                 PRIMARY KEY (chat_id, id)
             ) WITHOUT ROWID;
             -- One row per voter (their latest vote). `selected` holds the
             -- chosen options' 32-byte hashes once known (history sync gives
             -- them in clear; live votes are decrypted when first shown).
             CREATE TABLE IF NOT EXISTS poll_votes (
                 chat_id TEXT NOT NULL,
                 poll_id TEXT NOT NULL,
                 voter TEXT NOT NULL,
                 voter_raw TEXT NOT NULL,
                 ts INTEGER NOT NULL,
                 enc_payload BLOB,
                 enc_iv BLOB,
                 selected BLOB,
                 PRIMARY KEY (chat_id, poll_id, voter)
             ) WITHOUT ROWID;
             CREATE TABLE IF NOT EXISTS pins (
                 chat_id TEXT NOT NULL,
                 message_id TEXT NOT NULL,
                 pinned_at INTEGER NOT NULL,
                 expires_at INTEGER NOT NULL,   -- 0: until unpinned
                 PRIMARY KEY (chat_id, message_id)
             ) WITHOUT ROWID;
             -- When a message was really sent, for one that could not be read
             -- at first: the copy sent again later carries the arrival time.
             CREATE TABLE IF NOT EXISTS original_times (
                 id TEXT PRIMARY KEY,
                 ts INTEGER NOT NULL
             ) WITHOUT ROWID;",
        )?;
        // Added after the first schema: community parent groups, which have
        // no conversation of their own, are kept but not listed.
        let has_hidden: bool = conn
            .prepare("SELECT 1 FROM pragma_table_info('chats') WHERE name = 'hidden'")?
            .exists([])?;
        if !has_hidden {
            conn.execute_batch("ALTER TABLE chats ADD COLUMN hidden INTEGER NOT NULL DEFAULT 0;")?;
        }
        // Quoted authors, read once from the stored protobufs of older replies.
        let has_reply_sender: bool = conn
            .prepare("SELECT 1 FROM pragma_table_info('messages') WHERE name = 'reply_sender_id'")?
            .exists([])?;
        if !has_reply_sender {
            conn.execute_batch("ALTER TABLE messages ADD COLUMN reply_sender_id TEXT;")?;
            let rows: Vec<(String, String, Vec<u8>)> = conn
                .prepare("SELECT chat_id, id, raw FROM messages WHERE reply_to_id IS NOT NULL AND raw IS NOT NULL")?
                .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect::<rusqlite::Result<_>>()?;
            let tx = conn.unchecked_transaction()?;
            {
                let mut update = tx.prepare("UPDATE messages SET reply_sender_id = ?3 WHERE chat_id = ?1 AND id = ?2")?;
                for (chat, id, raw) in rows {
                    if let Some(sender) = crate::convert::reply_sender_of(&raw) {
                        update.execute(params![chat, id, sender])?;
                    }
                }
            }
            tx.commit()?;
        }
        move_hd_copies(&conn)?;
        // Communities: the parent of a group and its role in it
        // (1 a group, 2 the announcements, 3 the general chat).
        let has_parent: bool = conn
            .prepare("SELECT 1 FROM pragma_table_info('chats') WHERE name = 'parent_id'")?
            .exists([])?;
        if !has_parent {
            conn.execute_batch(
                "ALTER TABLE chats ADD COLUMN parent_id TEXT;
                 ALTER TABLE chats ADD COLUMN sub_kind INTEGER NOT NULL DEFAULT 0;",
            )?;
        }
        // When the chat was last read on another device of ours: messages up
        // to then arrive already read (a reconnection often delivers the
        // phone's read receipt before the messages it covers).
        let has_read_until: bool = conn
            .prepare("SELECT 1 FROM pragma_table_info('chats') WHERE name = 'read_until'")?
            .exists([])?;
        if !has_read_until {
            conn.execute_batch("ALTER TABLE chats ADD COLUMN read_until INTEGER NOT NULL DEFAULT 0;")?;
        }
        // Someone tagged us in a message still unread: the list shows "@".
        let has_mentioned: bool = conn
            .prepare("SELECT 1 FROM pragma_table_info('chats') WHERE name = 'mentioned'")?
            .exists([])?;
        if !has_mentioned {
            conn.execute_batch("ALTER TABLE chats ADD COLUMN mentioned INTEGER NOT NULL DEFAULT 0;")?;
        }
        // Whether we may write in a group (SendRule), from its metadata.
        let has_send_rule: bool = conn
            .prepare("SELECT 1 FROM pragma_table_info('chats') WHERE name = 'send_rule'")?
            .exists([])?;
        if !has_send_rule {
            conn.execute_batch("ALTER TABLE chats ADD COLUMN send_rule INTEGER NOT NULL DEFAULT 0;")?;
        }
        Ok(Self { conn })
    }

    /// Whether we may write in this group; true when it changed.
    pub fn set_send_rule(&self, chat_id: &str, rule: SendRule) -> rusqlite::Result<bool> {
        let n = self.conn.execute(
            "UPDATE chats SET send_rule = ?2 WHERE id = ?1 AND send_rule != ?2",
            params![chat_id, rule as i64],
        )?;
        Ok(n > 0)
    }

    /// A message still unread tags us.
    pub fn set_mentioned(&self, chat_id: &str) -> rusqlite::Result<()> {
        self.conn.execute("UPDATE chats SET mentioned = 1 WHERE id = ?1 AND unread > 0", [chat_id])?;
        Ok(())
    }

    /// The chat was read on another device of ours at `ts` (seconds): clear
    /// what is older, and keep counting only what came after.
    pub fn read_elsewhere(&self, chat_id: &str, ts: i64) -> rusqlite::Result<()> {
        self.conn.execute(
            "INSERT INTO chats (id, is_group, read_until) VALUES (?1, ?3, ?2)
             ON CONFLICT(id) DO UPDATE SET read_until = MAX(read_until, ?2)",
            params![chat_id, ts, chat_id.ends_with("@g.us")],
        )?;
        self.conn.execute(
            "UPDATE chats SET unread = (SELECT COUNT(*) FROM messages
                 WHERE chat_id = ?1 AND from_me = 0 AND kind != ?3 AND ts > chats.read_until)
             WHERE id = ?1 AND unread > 0",
            params![chat_id, ts, MessageKind::System as i64],
        )?;
        self.conn.execute(
            "UPDATE chats SET mentioned = 0 WHERE id = ?1 AND unread = 0",
            params![chat_id],
        )?;

        Ok(())
    }

    /// Maps a LID address to the phone-number address used as the chat key,
    /// so one person never shows up as two chats.
    pub fn add_alias(&self, alias: &str, canonical: &str) -> rusqlite::Result<()> {
        if alias == canonical {
            return Ok(());
        }
        self.conn.execute(
            "INSERT INTO aliases (alias, canonical) VALUES (?1, ?2)
             ON CONFLICT(alias) DO UPDATE SET canonical = excluded.canonical",
            params![alias, canonical],
        )?;
        self.merge_chat(alias, canonical)?;
        Ok(())
    }

    /// One chat that was kept under two addresses (its LID and its phone
    /// number, before they were known to be the same person) becomes one:
    /// everything moves to `canonical`; the other row stays, hidden, with
    /// only what was there twice. Nothing is deleted.
    pub fn merge_chat(&self, alias: &str, canonical: &str) -> rusqlite::Result<()> {
        let hidden: Option<bool> = self
            .conn
            .query_row("SELECT hidden FROM chats WHERE id = ?1", [alias], |r| r.get(0))
            .optional()?;
        if hidden != Some(false) {
            return Ok(());
        }
        for (table, column) in [
            ("messages", "chat_id"),
            ("reactions", "chat_id"),
            ("stars", "chat_id"),
            ("polls", "chat_id"),
            ("poll_votes", "chat_id"),
            ("pins", "chat_id"),
        ] {
            self.conn.execute(
                &format!("UPDATE OR IGNORE {table} SET {column} = ?2 WHERE {column} = ?1"),
                params![alias, canonical],
            )?;
        }
        // The merged chat: the newer of the two last messages, and what the
        // other row knew where this one knows nothing.
        self.conn.execute(
            "INSERT INTO chats (id, title, is_group, last_ts, last_preview, last_from_me, unread, pinned, muted_until, archived)
             SELECT ?2, title, is_group, last_ts, last_preview, last_from_me, unread, pinned, muted_until, archived
             FROM chats WHERE id = ?1
             ON CONFLICT(id) DO UPDATE SET
                 title = COALESCE(chats.title, excluded.title),
                 last_preview = CASE WHEN excluded.last_ts > chats.last_ts THEN excluded.last_preview ELSE chats.last_preview END,
                 last_from_me = CASE WHEN excluded.last_ts > chats.last_ts THEN excluded.last_from_me ELSE chats.last_from_me END,
                 last_ts = MAX(chats.last_ts, excluded.last_ts),
                 unread = MAX(chats.unread, excluded.unread),
                 pinned = MAX(chats.pinned, excluded.pinned),
                 muted_until = CASE WHEN chats.muted_until = 0 THEN excluded.muted_until ELSE chats.muted_until END",
            params![alias, canonical],
        )?;
        self.conn.execute("UPDATE chats SET hidden = 1 WHERE id = ?1", [alias])?;
        Ok(())
    }

    /// Merges every chat kept under an address now known to be an alias.
    pub fn merge_aliased_chats(&self) -> rusqlite::Result<usize> {
        let pairs: Vec<(String, String)> = self
            .conn
            .prepare("SELECT a.alias, a.canonical FROM aliases a JOIN chats c ON c.id = a.alias WHERE c.hidden = 0")?
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))?
            .collect::<rusqlite::Result<_>>()?;
        for (alias, canonical) in &pairs {
            self.merge_chat(alias, canonical)?;
        }
        Ok(pairs.len())
    }

    pub fn canonical(&self, jid: &str) -> String {
        self.conn
            .query_row(
                "SELECT canonical FROM aliases WHERE alias = ?1",
                [jid],
                |r| r.get(0),
            )
            .optional()
            .ok()
            .flatten()
            .unwrap_or_else(|| jid.to_string())
    }

    pub fn set_contact_name(&self, jid: &str, name: &str) -> rusqlite::Result<()> {
        self.conn.execute(
            "INSERT INTO contacts (jid, name) VALUES (?1, ?2)
             ON CONFLICT(jid) DO UPDATE SET name = excluded.name",
            params![jid, name],
        )?;
        Ok(())
    }

    pub fn set_push_name(&self, jid: &str, push_name: &str) -> rusqlite::Result<()> {
        if push_name.is_empty() {
            return Ok(());
        }
        self.conn.execute(
            "INSERT INTO contacts (jid, push_name) VALUES (?1, ?2)
             ON CONFLICT(jid) DO UPDATE SET push_name = excluded.push_name",
            params![jid, push_name],
        )?;
        Ok(())
    }

    /// Creates the chat if needed and applies whichever fields are set.
    /// Where a group sits in a community: its parent and its role.
    pub fn set_community(&self, id: &str, parent: Option<&str>, kind: i64) -> rusqlite::Result<()> {
        self.conn.execute(
            "UPDATE chats SET parent_id = ?2, sub_kind = ?3 WHERE id = ?1",
            params![id, parent, kind],
        )?;
        Ok(())
    }

    /// The groups of a community that are on this Mac, announcements first.
    pub fn community_groups(&self, parent: &str, now: i64) -> rusqlite::Result<Vec<ChatSummary>> {
        let sql = format!(
            "{} WHERE parent_id = ?1 AND hidden = 0 ORDER BY sub_kind = 2 DESC, last_ts DESC",
            Self::chat_select()
        );
        let mut stmt = self.conn.prepare_cached(&sql)?;
        let rows = stmt.query_map([parent], |r| Self::chat_from_row(r, now))?;
        rows.map(|c| c.map(|c| self.named_preview(c))).collect()
    }

    pub fn upsert_chat(&self, meta: &ChatMeta) -> rusqlite::Result<()> {
        self.conn.execute(
            "INSERT INTO chats (id, is_group) VALUES (?1, ?2) ON CONFLICT(id) DO NOTHING",
            params![meta.id, meta.is_group],
        )?;
        if let Some(title) = &meta.title
            && !title.is_empty()
        {
            self.conn.execute(
                "UPDATE chats SET title = ?2 WHERE id = ?1",
                params![meta.id, title],
            )?;
        }
        if let Some(unread) = meta.unread {
            self.conn.execute(
                "UPDATE chats SET unread = ?2 WHERE id = ?1",
                params![meta.id, unread],
            )?;
        }
        if let Some(pinned) = meta.pinned {
            self.conn.execute(
                "UPDATE chats SET pinned = ?2 WHERE id = ?1",
                params![meta.id, pinned],
            )?;
        }
        if let Some(muted_until) = meta.muted_until {
            self.conn.execute(
                "UPDATE chats SET muted_until = ?2 WHERE id = ?1",
                params![meta.id, muted_until],
            )?;
        }
        if let Some(archived) = meta.archived {
            self.conn.execute(
                "UPDATE chats SET archived = ?2 WHERE id = ?1",
                params![meta.id, archived],
            )?;
        }
        if let Some(hidden) = meta.hidden {
            self.conn.execute(
                "UPDATE chats SET hidden = ?2 WHERE id = ?1",
                params![meta.id, hidden],
            )?;
        }
        if let Some(ts) = meta.last_ts {
            self.conn.execute(
                "UPDATE chats SET last_ts = MAX(last_ts, ?2) WHERE id = ?1",
                params![meta.id, ts],
            )?;
        }
        Ok(())
    }

    /// Remembers when a message was sent, from its first, unreadable copy.
    pub fn remember_original_time(&self, id: &str, ts: i64) -> rusqlite::Result<()> {
        if ts <= 0 { return Ok(()); }
        self.conn.execute(
            "INSERT INTO original_times (id, ts) VALUES (?1, ?2)
             ON CONFLICT(id) DO UPDATE SET ts = MIN(ts, excluded.ts)",
            params![id, ts],
        )?;
        Ok(())
    }

    /// Stores a message. Returns false when it was already there.
    pub fn insert_message(&self, m: &NewMessage, count_unread: bool) -> rusqlite::Result<bool> {
        // Sent again after a failed first copy: the time it was really sent,
        // not the time the new copy arrived, so it sits where it belongs.
        let original: Option<i64> = self.conn
            .query_row("DELETE FROM original_times WHERE id = ?1 RETURNING ts", params![m.id], |r| r.get(0))
            .optional()?;
        let fixed;
        let m = match original {
            Some(ts) if ts < m.timestamp => {
                fixed = NewMessage { timestamp: ts, ..m.clone() };
                &fixed
            }
            _ => m,
        };
        self.upsert_chat(&ChatMeta {
            id: m.chat_id.clone(),
            is_group: m.chat_id.ends_with("@g.us"),
            ..Default::default()
        })?;
        let inserted = self.conn.execute(
            "INSERT INTO messages (chat_id, id, sender_id, sender_name, from_me, ts, kind, text,
                                   status, reply_to_id, reply_preview, raw, reply_sender_id)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13)
             ON CONFLICT(chat_id, id) DO NOTHING",
            params![
                m.chat_id,
                m.id,
                m.sender_id,
                m.sender_name,
                m.from_me,
                m.timestamp,
                m.kind as i64,
                m.text,
                m.status as i64,
                m.reply_to_id,
                m.reply_preview,
                m.raw,
                m.reply_sender_id,
            ],
        )? > 0;
        if !inserted {
            return Ok(false);
        }
        let mut preview = crate::convert::preview_text(m.kind, m.text.as_deref());
        if m.kind == MessageKind::System {
            preview = self.resolve_people(&preview);
        }
        self.conn.execute(
            "UPDATE chats SET last_ts = ?2, last_preview = ?3, last_from_me = ?4
             WHERE id = ?1 AND last_ts <= ?2",
            params![m.chat_id, m.timestamp, preview, m.from_me],
        )?;
        if count_unread && !m.from_me && m.kind != MessageKind::System {
            self.conn.execute(
                "UPDATE chats SET unread = unread + 1 WHERE id = ?1 AND read_until < ?2",
                params![m.chat_id, m.timestamp],
            )?;
        }
        if m.from_me {
            // Writing from another device means the chat has been read.
            self.conn
                .execute("UPDATE chats SET unread = 0, mentioned = 0 WHERE id = ?1", [&m.chat_id])?;
        }
        Ok(true)
    }

    /// Replaces the temporary id of a message we sent with the server's id.
    pub fn confirm_sent(&self, chat_id: &str, temp_id: &str, id: &str) -> rusqlite::Result<()> {
        self.conn.execute(
            "UPDATE messages SET id = ?3, status = ?4 WHERE chat_id = ?1 AND id = ?2",
            params![chat_id, temp_id, id, MessageStatus::Sent as i64],
        )?;
        Ok(())
    }

    pub fn set_status(&self, chat_id: &str, id: &str, status: MessageStatus) -> rusqlite::Result<bool> {
        // Status only moves forward (sent → delivered → read), except to Failed.
        let n = self.conn.execute(
            "UPDATE messages SET status = ?3
             WHERE chat_id = ?1 AND id = ?2 AND from_me = 1 AND (status < ?3 OR ?3 = ?4)",
            params![chat_id, id, status as i64, MessageStatus::Failed as i64],
        )?;
        Ok(n > 0)
    }

    pub fn edit_message(&self, chat_id: &str, id: &str, kind: MessageKind, text: Option<&str>) -> rusqlite::Result<bool> {
        let n = self.conn.execute(
            "UPDATE messages SET text = ?3, kind = ?4, edited = 1 WHERE chat_id = ?1 AND id = ?2",
            params![chat_id, id, text, kind as i64],
        )?;
        self.refresh_preview(chat_id)?;
        Ok(n > 0)
    }

    /// Removes a message from this Mac only ("Elimina per me").
    pub fn remove_message(&self, chat_id: &str, id: &str) -> rusqlite::Result<()> {
        self.conn.execute("DELETE FROM messages WHERE chat_id = ?1 AND id = ?2", params![chat_id, id])?;
        self.conn.execute("DELETE FROM reactions WHERE chat_id = ?1 AND message_id = ?2", params![chat_id, id])?;
        self.conn.execute("DELETE FROM pins WHERE chat_id = ?1 AND message_id = ?2", params![chat_id, id])?;
        self.refresh_preview(chat_id)?;
        Ok(())
    }

    pub fn set_raw(&self, chat_id: &str, id: &str, raw: &[u8]) -> rusqlite::Result<()> {
        self.conn.execute("UPDATE messages SET raw = ?3 WHERE chat_id = ?1 AND id = ?2", params![chat_id, id, raw])?;
        Ok(())
    }

    pub fn delete_message(&self, chat_id: &str, id: &str) -> rusqlite::Result<bool> {
        let n = self.conn.execute(
            "UPDATE messages SET text = NULL, raw = NULL, deleted = 1 WHERE chat_id = ?1 AND id = ?2",
            params![chat_id, id],
        )?;
        self.conn.execute(
            "DELETE FROM reactions WHERE chat_id = ?1 AND message_id = ?2",
            params![chat_id, id],
        )?;
        self.refresh_preview(chat_id)?;
        Ok(n > 0)
    }

    pub fn set_starred(&self, chat_id: &str, message_id: &str, starred: bool, at: i64) -> rusqlite::Result<()> {
        if starred {
            self.conn.execute(
                "INSERT OR IGNORE INTO stars (chat_id, message_id, starred_at) VALUES (?1, ?2, ?3)",
                params![chat_id, message_id, at],
            )?;
        } else {
            self.conn.execute("DELETE FROM stars WHERE chat_id = ?1 AND message_id = ?2", params![chat_id, message_id])?;
        }
        Ok(())
    }

    /// Every starred message we have, newest first.
    pub fn starred(&self) -> rusqlite::Result<Vec<StarredMessage>> {
        let sql = format!(
            "SELECT m.chat_id, m.id, m.ts, m.kind, m.text, m.from_me, COALESCE({}, NULLIF(m.sender_name, ''))
             FROM stars s JOIN messages m ON m.chat_id = s.chat_id AND m.id = s.message_id
             WHERE m.deleted = 0
             ORDER BY m.ts DESC LIMIT 1000",
            name_sql("m.sender_id")
        );
        let mut stmt = self.conn.prepare_cached(&sql)?;
        let rows = stmt.query_map([], |r| {
            let kind = MessageKind::from_i64(r.get(3)?);
            let text: Option<String> = r.get(4)?;
            Ok(StarredMessage {
                chat_id: r.get(0)?,
                message_id: r.get(1)?,
                timestamp: r.get(2)?,
                preview: crate::convert::preview_text(kind, text.as_deref()),
                from_me: r.get(5)?,
                sender_name: r.get(6)?,
            })
        })?;
        let mut list: Vec<StarredMessage> = rows.collect::<rusqlite::Result<_>>()?;
        for s in &mut list {
            s.preview = self.resolve_mentions(&s.preview);
        }
        Ok(list)
    }

    pub fn set_poll_secret(&self, chat_id: &str, id: &str, secret: &[u8]) -> rusqlite::Result<()> {
        self.conn.execute(
            "INSERT OR REPLACE INTO polls (chat_id, id, secret) VALUES (?1, ?2, ?3)",
            params![chat_id, id, secret],
        )?;
        Ok(())
    }

    pub fn poll_secret(&self, chat_id: &str, id: &str) -> rusqlite::Result<Option<Vec<u8>>> {
        self.conn
            .query_row("SELECT secret FROM polls WHERE chat_id = ?1 AND id = ?2", params![chat_id, id], |r| r.get(0))
            .optional()
    }

    /// A voter's vote; an older one never replaces a newer one.
    #[allow(clippy::too_many_arguments)]
    pub fn set_poll_vote(
        &self,
        chat_id: &str,
        poll_id: &str,
        voter: &str,
        voter_raw: &str,
        ts: i64,
        encrypted: Option<(&[u8], &[u8])>,
        selected: Option<&[u8]>,
    ) -> rusqlite::Result<()> {
        self.conn.execute(
            "INSERT INTO poll_votes (chat_id, poll_id, voter, voter_raw, ts, enc_payload, enc_iv, selected)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
             ON CONFLICT (chat_id, poll_id, voter) DO UPDATE SET
                 voter_raw = ?4, ts = ?5, enc_payload = ?6, enc_iv = ?7, selected = ?8
             WHERE excluded.ts >= poll_votes.ts",
            params![chat_id, poll_id, voter, voter_raw, ts, encrypted.map(|e| e.0), encrypted.map(|e| e.1), selected],
        )?;
        Ok(())
    }

    /// (voter, voter as addressed, encrypted payload and iv, selected hashes).
    #[allow(clippy::type_complexity)]
    pub fn poll_votes(
        &self,
        chat_id: &str,
        poll_id: &str,
    ) -> rusqlite::Result<Vec<(String, String, Option<Vec<u8>>, Option<Vec<u8>>, Option<Vec<u8>>)>> {
        let mut stmt = self.conn.prepare_cached(
            "SELECT voter, voter_raw, enc_payload, enc_iv, selected FROM poll_votes WHERE chat_id = ?1 AND poll_id = ?2",
        )?;
        let rows = stmt.query_map(params![chat_id, poll_id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)))?;
        rows.collect()
    }

    pub fn set_poll_selected(&self, chat_id: &str, poll_id: &str, voter: &str, selected: &[u8]) -> rusqlite::Result<()> {
        self.conn.execute(
            "UPDATE poll_votes SET selected = ?4 WHERE chat_id = ?1 AND poll_id = ?2 AND voter = ?3",
            params![chat_id, poll_id, voter, selected],
        )?;
        Ok(())
    }

    /// Pins or unpins a message. `expires_at` 0 keeps it until unpinned.
    /// An older pin event never overrides a newer one.
    pub fn set_pin(&self, chat_id: &str, message_id: &str, pin: bool, at: i64, expires_at: i64) -> rusqlite::Result<()> {
        if pin {
            self.conn.execute(
                "INSERT INTO pins (chat_id, message_id, pinned_at, expires_at) VALUES (?1, ?2, ?3, ?4)
                 ON CONFLICT (chat_id, message_id) DO UPDATE SET pinned_at = ?3, expires_at = ?4
                 WHERE excluded.pinned_at >= pins.pinned_at",
                params![chat_id, message_id, at, expires_at],
            )?;
        } else {
            self.conn.execute(
                "DELETE FROM pins WHERE chat_id = ?1 AND message_id = ?2 AND pinned_at <= ?3",
                params![chat_id, message_id, at],
            )?;
        }
        Ok(())
    }

    /// The chat's pinned messages still in force, newest pin first.
    pub fn pinned(&self, chat_id: &str, now: i64) -> rusqlite::Result<Vec<PinnedMessage>> {
        let sql = format!(
            "SELECT p.message_id, m.kind, m.text, m.from_me, {}
             FROM pins p JOIN messages m ON m.chat_id = p.chat_id AND m.id = p.message_id
             WHERE p.chat_id = ?1 AND (p.expires_at = 0 OR p.expires_at > ?2) AND m.deleted = 0
             ORDER BY p.pinned_at DESC LIMIT 3",
            name_sql("m.sender_id")
        );
        let mut stmt = self.conn.prepare_cached(&sql)?;
        let rows = stmt.query_map(params![chat_id, now], |r| {
            let kind = MessageKind::from_i64(r.get(1)?);
            let text: Option<String> = r.get(2)?;
            Ok(PinnedMessage {
                message_id: r.get(0)?,
                preview: crate::convert::preview_text(kind, text.as_deref()),
                from_me: r.get(3)?,
                sender_name: r.get(4)?,
            })
        })?;
        rows.collect()
    }

    /// Who reacted to a message, ours first.
    pub fn reactions(&self, chat_id: &str, message_id: &str) -> rusqlite::Result<Vec<ReactionInfo>> {
        let sql = format!(
            "SELECT r.sender_id, {}, r.emoji,
                    r.sender_id = COALESCE((SELECT value FROM meta WHERE key = 'own_jid'), '')
             FROM reactions r WHERE r.chat_id = ?1 AND r.message_id = ?2
             ORDER BY 4 DESC, 2",
            name_sql("r.sender_id")
        );
        let mut stmt = self.conn.prepare_cached(&sql)?;
        let rows = stmt.query_map(params![chat_id, message_id], |r| {
            Ok(ReactionInfo { sender_id: r.get(0)?, name: r.get(1)?, emoji: r.get(2)?, from_me: r.get(3)? })
        })?;
        rows.collect()
    }

    pub fn set_reaction(&self, chat_id: &str, message_id: &str, sender_id: &str, emoji: &str) -> rusqlite::Result<()> {
        if emoji.is_empty() {
            self.conn.execute(
                "DELETE FROM reactions WHERE chat_id = ?1 AND message_id = ?2 AND sender_id = ?3",
                params![chat_id, message_id, sender_id],
            )?;
        } else {
            self.conn.execute(
                "INSERT INTO reactions (chat_id, message_id, sender_id, emoji) VALUES (?1, ?2, ?3, ?4)
                 ON CONFLICT DO UPDATE SET emoji = excluded.emoji",
                params![chat_id, message_id, sender_id, emoji],
            )?;
        }
        Ok(())
    }

    /// Our own address, so our reaction can be told apart from others'.
    /// A one-time job already done (see `set_flag`).
    pub fn flag(&self, key: &str) -> bool {
        self.conn
            .query_row("SELECT 1 FROM meta WHERE key = ?1", [key], |_| Ok(()))
            .optional()
            .ok()
            .flatten()
            .is_some()
    }

    pub fn set_flag(&self, key: &str) -> rusqlite::Result<()> {
        self.conn.execute("INSERT OR REPLACE INTO meta (key, value) VALUES (?1, '1')", [key])?;
        Ok(())
    }

    pub fn own_jid(&self) -> Option<String> {
        self.conn
            .query_row("SELECT value FROM meta WHERE key = 'own_jid'", [], |r| r.get(0))
            .optional()
            .ok()
            .flatten()
    }

    pub fn set_own_jid(&self, jid: &str) -> rusqlite::Result<()> {
        self.conn.execute(
            "INSERT INTO meta (key, value) VALUES ('own_jid', ?1)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            [jid],
        )?;
        Ok(())
    }

    /// Whether a message is ours and who sent it, for building its key.
    pub fn message_origin(&self, chat_id: &str, id: &str) -> rusqlite::Result<Option<(bool, String)>> {
        self.conn
            .query_row(
                "SELECT from_me, sender_id FROM messages WHERE chat_id = ?1 AND id = ?2",
                params![chat_id, id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()
    }

    pub fn mark_read(&self, chat_id: &str) -> rusqlite::Result<()> {
        self.conn
            .execute("UPDATE chats SET unread = 0, mentioned = 0 WHERE id = ?1", [chat_id])?;
        Ok(())
    }

    /// Ids and senders of the incoming messages still to acknowledge as read.
    pub fn latest_incoming(&self, chat_id: &str, limit: u32) -> rusqlite::Result<Vec<(String, String)>> {
        let mut stmt = self.conn.prepare_cached(
            "SELECT id, sender_id FROM messages WHERE chat_id = ?1 AND from_me = 0
             ORDER BY ts DESC LIMIT ?2",
        )?;
        let rows = stmt.query_map(params![chat_id, limit], |r| Ok((r.get(0)?, r.get(1)?)))?;
        rows.collect()
    }

    pub fn raw_message(&self, chat_id: &str, id: &str) -> rusqlite::Result<Option<(Vec<u8>, String)>> {
        self.conn
            .query_row(
                "SELECT raw, sender_id FROM messages WHERE chat_id = ?1 AND id = ?2 AND raw IS NOT NULL",
                params![chat_id, id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()
    }

    /// "Marco ha reagito con 😂 a: “ciao”" as the chat's preview, like
    /// WhatsApp; the next message (or any refresh) puts the usual one back.
    pub fn set_reaction_preview(&self, chat_id: &str, message_id: &str, who: &str, from_me: bool, emoji: &str) -> rusqlite::Result<()> {
        let target: Option<(i64, Option<String>)> = self
            .conn
            .query_row(
                "SELECT kind, text FROM messages WHERE chat_id = ?1 AND id = ?2 AND deleted = 0",
                params![chat_id, message_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let Some((kind, text)) = target else { return Ok(()) };
        let quoted = crate::convert::preview_text(MessageKind::from_i64(kind), text.as_deref());
        let quoted: String = if quoted.chars().count() > 40 {
            quoted.chars().take(40).collect::<String>() + "…"
        } else {
            quoted
        };
        let is_group = chat_id.ends_with("@g.us");
        let preview = if from_me {
            format!("Hai reagito con {emoji} a: “{quoted}”")
        } else if is_group {
            let name = self.display_name(who).unwrap_or_else(|| fallback_title(who));
            format!("{name} ha reagito con {emoji} a: “{quoted}”")
        } else {
            format!("Ha reagito con {emoji} a: “{quoted}”")
        };
        // No ticks next to a reaction, as in WhatsApp.
        self.conn.execute(
            "UPDATE chats SET last_preview = ?2, last_from_me = 0 WHERE id = ?1",
            params![chat_id, preview],
        )?;
        Ok(())
    }

    pub fn refresh_preview(&self, chat_id: &str) -> rusqlite::Result<()> {
        let last: Option<(i64, Option<String>, bool, bool)> = self
            .conn
            .query_row(
                "SELECT kind, text, from_me, deleted FROM messages WHERE chat_id = ?1
                 ORDER BY ts DESC LIMIT 1",
                [chat_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            )
            .optional()?;
        if let Some((kind, text, from_me, deleted)) = last {
            let preview = if deleted {
                crate::convert::DELETED_PREVIEW.to_string()
            } else {
                self.resolve_people(&crate::convert::preview_text(MessageKind::from_i64(kind), text.as_deref()))
            };
            self.conn.execute(
                "UPDATE chats SET last_preview = ?2, last_from_me = ?3 WHERE id = ?1",
                params![chat_id, preview, from_me],
            )?;
        }
        Ok(())
    }

    fn chat_select() -> String {
        format!(
            "SELECT id, name, is_group, last_ts, last_preview, last_from_me, unread, pinned,
                    muted_until, archived, last_status, hidden, parent_id, sub_kind,
                    (SELECT NULLIF(p.title, '') FROM chats p WHERE p.id = parent_id) AS community,
                    mentioned, send_rule
             FROM (SELECT c.*,
                          CASE WHEN c.is_group THEN COALESCE(NULLIF(c.title, ''), {name})
                          -- One-to-one: the address-book name wins; a title that is
                          -- only a phone number, even masked (+39 •••• 09, +39∙∙∙∙09), never
                          -- hides a known push name.
                          ELSE COALESCE({saved},
                                        CASE WHEN c.title GLOB '*[^0-9 +()•·∙⋅*.-]*' THEN NULLIF(c.title, '') END,
                                        {name}, NULLIF(c.title, '')) END AS name,
                          (SELECT m.status FROM messages m WHERE m.chat_id = c.id
                            ORDER BY m.ts DESC LIMIT 1) AS last_status
                   FROM chats c)",
            name = name_sql("c.id"),
            saved = saved_name_sql("c.id")
        )
    }

    fn chat_from_row(r: &rusqlite::Row<'_>, now: i64) -> rusqlite::Result<ChatSummary> {
        let id: String = r.get(0)?;
        let title: Option<String> = r.get(1)?;
        let muted_until: i64 = r.get(8)?;
        let community_id: Option<String> = r.get(12)?;
        let is_announcement = r.get::<_, i64>(13)? == 2;
        let community_title: Option<String> = r.get(14)?;
        // The announcement group goes by its community's name, as in WhatsApp.
        let title = if is_announcement { community_title.clone().or(title) } else { title };
        let mentioned = r.get::<_, i64>(15).unwrap_or(0) > 0;
        let send_rule = SendRule::from_i64(r.get::<_, i64>(16).unwrap_or(0));
        Ok(ChatSummary {
            mentioned,
            send_rule,
            community_id,
            community_title,
            is_announcement,
            title: title.unwrap_or_else(|| fallback_title(&id)),
            id,
            is_group: r.get(2)?,
            last_message_at: r.get(3)?,
            last_message_preview: r.get(4)?,
            last_message_from_me: r.get(5)?,
            unread_count: r.get(6)?,
            pinned: r.get::<_, i64>(7)? > 0,
            // -1 means "muted forever".
            muted: muted_until == -1 || muted_until > now,
            archived: r.get(9)?,
            last_message_status: MessageStatus::from_i64(r.get::<_, Option<i64>>(10)?.unwrap_or(0)),
        })
    }

    pub fn chats(&self, archived: bool, query: Option<&str>, now: i64) -> rusqlite::Result<Vec<ChatSummary>> {
        let sql = format!(
            "{} WHERE archived = ?1 AND last_ts > 0 AND hidden = 0
               AND (?2 IS NULL OR COALESCE(name, id) LIKE '%' || ?2 || '%')
             ORDER BY pinned DESC, last_ts DESC",
            Self::chat_select()
        );
        let mut stmt = self.conn.prepare_cached(&sql)?;
        let rows = stmt.query_map(params![archived, query], |r| Self::chat_from_row(r, now))?;
        rows.map(|c| c.map(|c| self.named_preview(c))).collect()
    }

    pub fn chat(&self, id: &str, now: i64) -> rusqlite::Result<Option<ChatSummary>> {
        let sql = format!("{} WHERE id = ?1", Self::chat_select());
        self.conn
            .query_row(&sql, [id], |r| Self::chat_from_row(r, now))
            .optional()
            .map(|c| c.map(|c| self.named_preview(c)))
    }

    /// Tags in the list's preview read "@Name", as in the bubble; plain text.
    /// Costs nothing for a preview without "@".
    fn named_preview(&self, mut c: ChatSummary) -> ChatSummary {
        c.last_message_preview = c.last_message_preview.map(|p| self.resolve_mentions(&p));
        c
    }

    /// Messages of every listed chat whose text contains `query` (any
    /// case), newest first, at most `limit`: a scan of the texts, a few
    /// tens of ms for tens of thousands of messages.
    pub fn search_messages(&self, query: &str, limit: u32, now: i64) -> rusqlite::Result<Vec<crate::types::MessageHit>> {
        let pattern = format!("%{}%", query.replace('\\', "\\\\").replace('%', "\\%").replace('_', "\\_"));
        let found: Vec<(String, String, i64, String, bool, Option<String>, Option<String>)> = {
            let mut stmt = self.conn.prepare_cached(
                "SELECT m.chat_id, m.id, m.ts, m.text, m.from_me, m.sender_id, m.sender_name
                 FROM messages m JOIN chats c ON c.id = m.chat_id AND c.hidden = 0
                 WHERE m.deleted = 0 AND m.text LIKE ?1 ESCAPE '\\'
                 ORDER BY m.ts DESC LIMIT ?2",
            )?;
            stmt.query_map(params![pattern, limit], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?, r.get(6)?))
            })?
            .collect::<rusqlite::Result<_>>()?
        };
        let mut chats: std::collections::HashMap<String, Option<ChatSummary>> = std::collections::HashMap::new();
        let mut hits = Vec::with_capacity(found.len());
        for (chat_id, id, ts, text, from_me, sender_id, sender_name) in found {
            let chat = match chats.get(&chat_id) {
                Some(c) => c.clone(),
                None => {
                    let c = self.chat(&chat_id, now)?;
                    chats.insert(chat_id.clone(), c.clone());
                    c
                }
            };
            let Some(mut chat) = chat else { continue };
            let text = self.resolve_mentions(&text.replace('\n', " "));
            let preview = if from_me {
                format!("Tu: {text}")
            } else if chat.is_group {
                let name = sender_id.as_deref().and_then(|j| self.display_name(j)).or(sender_name);
                match name { Some(n) => format!("{n}: {text}"), None => text }
            } else {
                text
            };
            chat.last_message_at = ts;
            chat.last_message_preview = Some(preview);
            chat.last_message_from_me = false;
            chat.unread_count = 0;
            hits.push(crate::types::MessageHit { chat, message_id: id });
        }
        Ok(hits)
    }

    /// Messages whose text contains `query` (any case), oldest first.
    pub fn search_in_chat(&self, chat_id: &str, query: &str) -> rusqlite::Result<Vec<String>> {
        let pattern = format!("%{}%", query.replace('\\', "\\\\").replace('%', "\\%").replace('_', "\\_"));
        let mut stmt = self.conn.prepare_cached(
            "SELECT id FROM (SELECT id, ts FROM messages
                             WHERE chat_id = ?1 AND deleted = 0 AND text LIKE ?2 ESCAPE '\\'
                             ORDER BY ts DESC LIMIT 500)
             ORDER BY ts",
        )?;
        let rows = stmt.query_map(params![chat_id, pattern], |r| r.get(0))?;
        rows.collect()
    }

    /// How many messages the chat has from `id` (included) to the newest:
    /// the page size that brings that message into view.
    pub fn count_from(&self, chat_id: &str, id: &str) -> rusqlite::Result<Option<u32>> {
        self.conn
            .query_row(
                "SELECT (SELECT COUNT(*) FROM messages WHERE chat_id = ?1 AND ts >= m.ts)
                 FROM messages m WHERE m.chat_id = ?1 AND m.id = ?2",
                params![chat_id, id],
                |r| r.get(0),
            )
            .optional()
    }

    /// One page of a chat, oldest first, ending just before `before_ts`.
    pub fn messages(&self, chat_id: &str, before_ts: Option<i64>, limit: u32) -> rusqlite::Result<Vec<ChatMessage>> {
        self.messages_where(chat_id, before_ts, limit, "")
    }

    /// The newest messages of the given kinds (shared media, documents),
    /// not deleted, newest first.
    pub fn messages_of_kinds(&self, chat_id: &str, kinds: &[MessageKind], limit: u32) -> rusqlite::Result<Vec<ChatMessage>> {
        let list: Vec<String> = kinds.iter().map(|k| (*k as i64).to_string()).collect();
        if list.is_empty() {
            return Ok(Vec::new());
        }
        let filter = format!(" AND m.deleted = 0 AND m.kind IN ({})", list.join(","));
        // A page comes oldest first: turn it, so the grid starts from the
        // newest as its doc says (it showed the oldest of the 60 on top).
        let mut page = self.messages_where(chat_id, None, limit, &filter)?;
        page.reverse();
        Ok(page)
    }

    fn messages_where(&self, chat_id: &str, before_ts: Option<i64>, limit: u32, filter: &str) -> rusqlite::Result<Vec<ChatMessage>> {
        let sql = format!(
            "SELECT m.id,
                    COALESCE((SELECT a.canonical FROM aliases a WHERE a.alias = m.sender_id), m.sender_id),
                    COALESCE({}, NULLIF(m.sender_name, '')),
                    m.from_me, m.ts, m.kind, m.text, m.status, m.edited, m.deleted,
                    m.reply_to_id, m.reply_preview,
                    (SELECT group_concat(emoji, '') FROM reactions r
                      WHERE r.chat_id = m.chat_id AND r.message_id = m.id),
                    COALESCE(q.from_me, rs.canonical = (SELECT value FROM meta WHERE key = 'own_jid')),
                    COALESCE(q.sender_id, rs.canonical),
                    COALESCE({}, NULLIF(q.sender_name, '')),
                    (SELECT r.emoji FROM reactions r
                      WHERE r.chat_id = m.chat_id AND r.message_id = m.id
                        AND r.sender_id = (SELECT value FROM meta WHERE key = 'own_jid')),
                    CASE WHEN m.kind <> 0 OR m.text LIKE '%http%' OR m.text LIKE '%www.%'
                              -- ContextInfo.isForwarded = true, as encoded
                              OR instr(m.raw, X'B00101') > 0 THEN m.raw END,
                    EXISTS (SELECT 1 FROM stars s WHERE s.chat_id = m.chat_id AND s.message_id = m.id)
             FROM messages m
             LEFT JOIN messages q ON q.chat_id = m.chat_id AND q.id = m.reply_to_id
             LEFT JOIN (SELECT m2.chat_id, m2.id,
                               COALESCE((SELECT a.canonical FROM aliases a WHERE a.alias = m2.reply_sender_id),
                                        m2.reply_sender_id) AS canonical
                        FROM messages m2 WHERE m2.chat_id = ?1 AND m2.reply_sender_id IS NOT NULL) rs
                    ON rs.chat_id = m.chat_id AND rs.id = m.id
             WHERE m.chat_id = ?1 AND m.ts < ?2{}
             ORDER BY m.ts DESC LIMIT ?3",
            name_sql("m.sender_id"),
            name_sql("COALESCE(q.sender_id, rs.canonical)"),
            filter
        );
        let mut stmt = self.conn.prepare_cached(&sql)?;
        let rows = stmt.query_map(
            params![chat_id, before_ts.unwrap_or(i64::MAX), limit],
            |r| {
                Ok(RowMessage { raw: r.get::<_, Option<Vec<u8>>>(17)?, msg: ChatMessage {
                    id: r.get(0)?,
                    chat_id: chat_id.to_string(),
                    sender_id: r.get(1)?,
                    sender_name: r.get(2)?,
                    from_me: r.get(3)?,
                    timestamp: r.get(4)?,
                    kind: MessageKind::from_i64(r.get(5)?),
                    text: r.get(6)?,
                    status: MessageStatus::from_i64(r.get(7)?),
                    edited: r.get(8)?,
                    deleted: r.get(9)?,
                    reply_to_id: r.get(10)?,
                    reply_preview: r.get(11)?,
                    reactions: r.get::<_, Option<String>>(12)?.unwrap_or_default(),
                    reply_from_me: r.get::<_, Option<bool>>(13)?.unwrap_or(false),
                    reply_sender_id: r.get(14)?,
                    reply_sender_name: r.get(15)?,
                    my_reaction: r.get(16)?,
                    media: None,
                    link_preview: None,
                    forwarded: 0,
                    extra: None,
                    starred: r.get(18)?,
                    disappearing: false,
                }})
            },
        )?;
        let rows: Vec<RowMessage> = rows.collect::<rusqlite::Result<_>>()?;
        drop(stmt);
        let mut page: Vec<ChatMessage> = rows.into_iter().rev().map(RowMessage::finish).collect();
        for m in &mut page {
            m.text = m.text.take().map(|t| {
                if m.kind == MessageKind::System { self.resolve_people(&t) } else { self.mark_mentions(&t) }
            });
            m.reply_preview = m.reply_preview.take().map(|t| self.resolve_mentions(&t));
        }
        Ok(page)
    }

    /// The best known name of a person: saved contact name, then push name,
    /// looked up under both their phone-number and LID addresses.
    pub fn display_name(&self, jid: &str) -> Option<String> {
        let sql = format!("SELECT {}", name_sql("?1"));
        self.conn
            .query_row(&sql, [jid], |r| r.get::<_, Option<String>>(0))
            .ok()
            .flatten()
    }

    /// Turns "@393331234567" or "@<lid>" mentions into "@Name" when the
    /// person is known.
    pub fn resolve_mentions(&self, text: &str) -> String {
        self.mentions(text, false)
    }

    /// As `resolve_mentions`, with each tag between U+2068 and U+2069
    /// (invisible isolates) so the app can draw it as a tag.
    pub fn mark_mentions(&self, text: &str) -> String {
        self.mentions(text, true)
    }

    fn mentions(&self, text: &str, mark: bool) -> String {
        let (open, close) = if mark { ("\u{2068}", "\u{2069}") } else { ("", "") };
        if !text.contains('@') {
            return text.to_string();
        }
        let mut out = String::with_capacity(text.len());
        let mut rest = text;
        while let Some(at) = rest.find('@') {
            out.push_str(&rest[..at]);
            let after = &rest[at + 1..];
            let digits = after.len() - after.trim_start_matches(|c: char| c.is_ascii_digit()).len();
            if digits >= 5 {
                let number = &after[..digits];
                let lid = format!("{number}@lid");
                let pn = format!("{number}@s.whatsapp.net");
                let found = self
                    .display_name(&lid)
                    .map(|n| (n, &lid))
                    .or_else(|| self.display_name(&pn).map(|n| (n, &pn)));
                // Marked tags carry whom they name, after U+2063, for a click.
                let name = found.map(|(n, id)| if mark { format!("{n}\u{2063}{}", self.canonical(id)) } else { n });
                match name {
                    Some(name) => out.push_str(&format!("{open}@{name}{close}")),
                    None => out.push_str(&format!("{open}{}{close}", &rest[at..at + 1 + digits])),
                }
                rest = &after[digits..];
            } else {
                out.push('@');
                rest = after;
            }
        }
        out.push_str(rest);
        out
    }

    /// The oldest stored message of a chat: (id, from_me, unix seconds).
    pub fn oldest_message(&self, chat_id: &str) -> rusqlite::Result<Option<(String, bool, i64)>> {
        self.conn
            .query_row(
                "SELECT id, from_me, ts FROM messages WHERE chat_id = ?1 ORDER BY ts ASC LIMIT 1",
                [chat_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()
    }

    /// Removes a chat's messages; with `remove_chat`, the chat too.
    pub fn clear_chat(&self, chat_id: &str, remove_chat: bool) -> rusqlite::Result<()> {
        self.conn.execute("DELETE FROM messages WHERE chat_id = ?1", [chat_id])?;
        self.conn.execute("DELETE FROM reactions WHERE chat_id = ?1", [chat_id])?;
        if remove_chat {
            self.conn.execute("DELETE FROM chats WHERE id = ?1", [chat_id])?;
        } else {
            self.conn.execute(
                "UPDATE chats SET last_preview = NULL, unread = 0 WHERE id = ?1",
                [chat_id],
            )?;
        }
        Ok(())
    }

    pub fn clear_all(&self) -> rusqlite::Result<()> {
        self.conn.execute_batch(
            "DELETE FROM messages; DELETE FROM chats; DELETE FROM reactions;
             DELETE FROM contacts; DELETE FROM aliases; VACUUM;",
        )
    }

    pub fn begin(&self) -> rusqlite::Result<()> {
        self.conn.execute_batch("BEGIN")
    }

    pub fn commit(&self) -> rusqlite::Result<()> {
        self.conn.execute_batch("COMMIT")
    }
}

/// "393331234567@s.whatsapp.net" → "+39 333 1234567"-ish: the bare number.
pub fn fallback_title(jid: &str) -> String {
    let user = jid.split('@').next().unwrap_or(jid);
    let user = user.split(':').next().unwrap_or(user);
    if jid.ends_with("@s.whatsapp.net") && user.chars().all(|c| c.is_ascii_digit()) {
        format!("+{user}")
    } else {
        user.to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn msg(chat: &str, id: &str, ts: i64, from_me: bool, text: &str) -> NewMessage {
        NewMessage {
            chat_id: chat.into(),
            id: id.into(),
            sender_id: if from_me { "me@s.whatsapp.net".into() } else { chat.into() },
            from_me,
            timestamp: ts,
            kind: MessageKind::Text,
            text: Some(text.into()),
            status: if from_me { MessageStatus::Sent } else { MessageStatus::Delivered },
            ..Default::default()
        }
    }

    #[test]
    fn read_on_the_phone_before_the_messages_arrive() {
        let store = Store::open_in_memory().unwrap();
        let chat = "393330000000@s.whatsapp.net";
        let msg = |id: &str, ts: i64| NewMessage {
            chat_id: chat.into(), id: id.into(), sender_id: chat.into(), timestamp: ts,
            kind: MessageKind::Text, text: Some("x".into()), ..Default::default()
        };
        store.insert_message(&msg("a", 100), true).unwrap();
        // The phone's receipt (read at 200) comes before two of the messages.
        store.read_elsewhere(chat, 200).unwrap();
        store.insert_message(&msg("b", 150), true).unwrap();
        store.insert_message(&msg("c", 190), true).unwrap();
        assert_eq!(store.chat(chat, 0).unwrap().unwrap().unread_count, 0);
        // Something new after the read still counts.
        store.insert_message(&msg("d", 250), true).unwrap();
        assert_eq!(store.chat(chat, 0).unwrap().unwrap().unread_count, 1);
        // A later read clears it, an older receipt changes nothing.
        store.read_elsewhere(chat, 120).unwrap();
        assert_eq!(store.chat(chat, 0).unwrap().unwrap().unread_count, 1);
        store.read_elsewhere(chat, 260).unwrap();
        assert_eq!(store.chat(chat, 0).unwrap().unwrap().unread_count, 0);
    }

    #[test]
    fn chat_list_follows_latest_message_and_counts_unread() {
        let s = Store::open_in_memory().unwrap();
        s.insert_message(&msg("1@s.whatsapp.net", "a", 10, false, "ciao"), true).unwrap();
        s.insert_message(&msg("2@s.whatsapp.net", "b", 20, false, "ehi"), true).unwrap();
        s.insert_message(&msg("1@s.whatsapp.net", "c", 30, false, "ci sei?"), true).unwrap();
        // A duplicate delivery must not count twice.
        assert!(!s.insert_message(&msg("1@s.whatsapp.net", "c", 30, false, "ci sei?"), true).unwrap());

        let chats = s.chats(false, None, 0).unwrap();
        assert_eq!(chats[0].id, "1@s.whatsapp.net");
        assert_eq!(chats[0].unread_count, 2);
        assert_eq!(chats[0].last_message_preview.as_deref(), Some("ci sei?"));
        assert_eq!(chats[0].title, "+1");

        s.set_contact_name("1@s.whatsapp.net", "Marco").unwrap();
        s.mark_read("1@s.whatsapp.net").unwrap();
        let chat = s.chat("1@s.whatsapp.net", 0).unwrap().unwrap();
        assert_eq!(chat.title, "Marco");
        assert_eq!(chat.unread_count, 0);
    }

    #[test]
    fn pinned_chats_come_first_and_archived_are_separate() {
        let s = Store::open_in_memory().unwrap();
        s.insert_message(&msg("1@s.whatsapp.net", "a", 10, false, "x"), false).unwrap();
        s.insert_message(&msg("2@s.whatsapp.net", "b", 20, false, "y"), false).unwrap();
        s.insert_message(&msg("3@s.whatsapp.net", "c", 30, false, "z"), false).unwrap();
        s.upsert_chat(&ChatMeta { id: "1@s.whatsapp.net".into(), pinned: Some(true), ..Default::default() }).unwrap();
        s.upsert_chat(&ChatMeta { id: "3@s.whatsapp.net".into(), archived: Some(true), ..Default::default() }).unwrap();
        let ids: Vec<_> = s.chats(false, None, 0).unwrap().into_iter().map(|c| c.id).collect();
        assert_eq!(ids, vec!["1@s.whatsapp.net", "2@s.whatsapp.net"]);
        assert_eq!(s.chats(true, None, 0).unwrap().len(), 1);
    }

    #[test]
    fn messages_page_backwards_in_time() {
        let s = Store::open_in_memory().unwrap();
        for i in 0..10 {
            s.insert_message(&msg("1@s.whatsapp.net", &format!("m{i}"), i, i % 2 == 0, "t"), false).unwrap();
        }
        let page = s.messages("1@s.whatsapp.net", None, 4).unwrap();
        let ids: Vec<_> = page.iter().map(|m| m.id.as_str()).collect();
        assert_eq!(ids, vec!["m6", "m7", "m8", "m9"]);
        let older = s.messages("1@s.whatsapp.net", Some(page[0].timestamp), 4).unwrap();
        assert_eq!(older.last().unwrap().id, "m5");
    }

    #[test]
    fn status_only_moves_forward_and_edits_update_preview() {
        let s = Store::open_in_memory().unwrap();
        s.insert_message(&msg("1@s.whatsapp.net", "tmp", 5, true, "bozza"), false).unwrap();
        s.confirm_sent("1@s.whatsapp.net", "tmp", "ABC").unwrap();
        assert!(s.set_status("1@s.whatsapp.net", "ABC", MessageStatus::Read).unwrap());
        assert!(!s.set_status("1@s.whatsapp.net", "ABC", MessageStatus::Delivered).unwrap());
        s.edit_message("1@s.whatsapp.net", "ABC", MessageKind::Text, Some("finale")).unwrap();
        let m = &s.messages("1@s.whatsapp.net", None, 10).unwrap()[0];
        assert_eq!(m.status, MessageStatus::Read);
        assert!(m.edited);
        assert_eq!(s.chat("1@s.whatsapp.net", 0).unwrap().unwrap().last_message_preview.as_deref(), Some("finale"));

        s.set_reaction("1@s.whatsapp.net", "ABC", "2@s.whatsapp.net", "👍").unwrap();
        assert_eq!(s.messages("1@s.whatsapp.net", None, 10).unwrap()[0].reactions, "👍");
        assert_eq!(s.messages("1@s.whatsapp.net", None, 10).unwrap()[0].my_reaction, None);
        s.set_own_jid("9@s.whatsapp.net").unwrap();
        s.set_reaction("1@s.whatsapp.net", "ABC", "9@s.whatsapp.net", "❤️").unwrap();
        let m = &s.messages("1@s.whatsapp.net", None, 10).unwrap()[0];
        assert_eq!(m.my_reaction.as_deref(), Some("❤️"));
        assert_eq!(m.reactions.chars().count(), 3);
        s.set_reaction_preview("1@s.whatsapp.net", "ABC", "1@s.whatsapp.net", false, "😂").unwrap();
        assert!(s.chat("1@s.whatsapp.net", 0).unwrap().unwrap().last_message_preview.unwrap().starts_with("Ha reagito con 😂 a: “"));
        s.set_pin("1@s.whatsapp.net", "ABC", true, 100, 0).unwrap();
        assert_eq!(s.pinned("1@s.whatsapp.net", 200).unwrap()[0].message_id, "ABC");
        s.set_pin("1@s.whatsapp.net", "ABC", false, 50, 0).unwrap(); // older unpin: ignored
        assert_eq!(s.pinned("1@s.whatsapp.net", 200).unwrap().len(), 1);
        s.set_pin("1@s.whatsapp.net", "ABC", true, 300, 400).unwrap();
        assert!(s.pinned("1@s.whatsapp.net", 500).unwrap().is_empty()); // expired
        s.set_pin("1@s.whatsapp.net", "ABC", false, 600, 0).unwrap();
        let who = s.reactions("1@s.whatsapp.net", "ABC").unwrap();
        assert_eq!(who.len(), 2);
        assert!(who[0].from_me && who[0].emoji == "❤️");
        assert_eq!((who[1].sender_id.as_str(), who[1].from_me), ("2@s.whatsapp.net", false));
        assert_eq!(s.message_origin("1@s.whatsapp.net", "ABC").unwrap(), Some((true, "me@s.whatsapp.net".to_string())));
        s.set_reaction("1@s.whatsapp.net", "ABC", "9@s.whatsapp.net", "").unwrap();
        assert_eq!(s.messages("1@s.whatsapp.net", None, 10).unwrap()[0].my_reaction, None);
        s.delete_message("1@s.whatsapp.net", "ABC").unwrap();
        let m = &s.messages("1@s.whatsapp.net", None, 10).unwrap()[0];
        assert!(m.deleted && m.text.is_none() && m.reactions.is_empty());
    }

    #[test]
    fn poll_votes_keep_the_latest() {
        let s = Store::open_in_memory().unwrap();
        s.set_poll_vote("g", "P", "a", "a", 10, None, Some(&[1u8; 32])).unwrap();
        s.set_poll_vote("g", "P", "a", "a", 5, None, Some(&[2u8; 32])).unwrap(); // older: ignored
        s.set_poll_vote("g", "P", "b", "b", 7, Some((&[9u8], &[8u8])), None).unwrap();
        let votes = s.poll_votes("g", "P").unwrap();
        assert_eq!(votes.len(), 2);
        assert_eq!(votes.iter().find(|v| v.0 == "a").unwrap().4.as_deref(), Some(&[1u8; 32][..]));
        s.set_poll_selected("g", "P", "b", &[3u8; 32]).unwrap();
        assert!(s.poll_votes("g", "P").unwrap().iter().all(|v| v.4.is_some()));
    }

    #[test]
    fn stars() {
        let s = Store::open_in_memory().unwrap();
        s.set_starred("1@s.whatsapp.net", "M0", true, 5).unwrap(); // before the message
        s.insert_message(&NewMessage {
            chat_id: "1@s.whatsapp.net".into(),
            id: "M0".into(),
            sender_id: "1@s.whatsapp.net".into(),
            timestamp: 1,
            text: Some("ricordati".into()),
            ..Default::default()
        }, false).unwrap();
        assert!(s.messages("1@s.whatsapp.net", None, 10).unwrap()[0].starred);
        assert_eq!(s.starred().unwrap()[0].preview, "ricordati");
        s.set_starred("1@s.whatsapp.net", "M0", false, 6).unwrap();
        assert!(s.starred().unwrap().is_empty());
    }

    #[test]
    fn search_and_count() {
        let s = Store::open_in_memory().unwrap();
        for (i, t) in ["Ciao Marco", "100% vero", "ciao a tutti", "altro"].iter().enumerate() {
            s.insert_message(&NewMessage {
                chat_id: "1@s.whatsapp.net".into(),
                id: format!("M{i}"),
                sender_id: "1@s.whatsapp.net".into(),
                timestamp: i as i64,
                text: Some(t.to_string()),
                ..Default::default()
            }, false).unwrap();
        }
        assert_eq!(s.search_in_chat("1@s.whatsapp.net", "CIAO").unwrap(), vec!["M0", "M2"]);
        assert_eq!(s.search_in_chat("1@s.whatsapp.net", "100%").unwrap(), vec!["M1"]);
        assert_eq!(s.search_in_chat("1@s.whatsapp.net", "%").unwrap(), vec!["M1"]);
        assert_eq!(s.count_from("1@s.whatsapp.net", "M1").unwrap(), Some(3));
        assert_eq!(s.count_from("1@s.whatsapp.net", "X").unwrap(), None);
    }

    #[test]
    fn quote_author_without_the_quoted_message() {
        let s = Store::open_in_memory().unwrap();
        s.add_alias("777@lid", "39777@s.whatsapp.net").unwrap();
        s.set_push_name("39777@s.whatsapp.net", "Christian").unwrap();
        s.insert_message(&NewMessage {
            chat_id: "g@g.us".into(),
            id: "R".into(),
            sender_id: "39777@s.whatsapp.net".into(),
            timestamp: 10,
            text: Some("riman a facc".into()),
            reply_to_id: Some("OLD".into()),
            reply_preview: Some("ma com'è possibile".into()),
            reply_sender_id: Some("777@lid".into()),
            ..Default::default()
        }, false).unwrap();
        let m = &s.messages("g@g.us", None, 10).unwrap()[0];
        assert_eq!(m.reply_sender_name.as_deref(), Some("Christian"));
        assert!(!m.reply_from_me);
    }

    #[test]
    fn late_copy_keeps_the_original_time() {
        let s = Store::open_in_memory().unwrap();
        let c = "39333@s.whatsapp.net";
        s.insert_message(&msg(c, "A", 1000, false, "prima"), true).unwrap();
        s.insert_message(&msg(c, "B", 1100, true, "risposta"), true).unwrap();
        // "C" could not be read when it came at 900; its copy arrives at 5000.
        s.remember_original_time("C", 900).unwrap();
        s.insert_message(&msg(c, "C", 5000, false, "domanda"), true).unwrap();
        let ids: Vec<_> = s.messages(c, None, 10).unwrap().into_iter().map(|m| (m.id, m.timestamp)).collect();
        assert_eq!(ids, vec![("C".into(), 900), ("A".into(), 1000), ("B".into(), 1100)]);
        // Used once: a later message with the same id keeps its own time.
        s.insert_message(&msg("altro@s.whatsapp.net", "C", 6000, false, "x"), true).unwrap();
        assert_eq!(s.messages("altro@s.whatsapp.net", None, 10).unwrap()[0].timestamp, 6000);
        // A first copy later than the arrival changes nothing.
        s.remember_original_time("D", 9000).unwrap();
        s.insert_message(&msg(c, "D", 7000, false, "y"), true).unwrap();
        assert_eq!(s.messages(c, None, 10).unwrap().last().unwrap().timestamp, 7000);
    }

    #[test]
    fn send_rule_follows_group_metadata() {
        let s = Store::open_in_memory().unwrap();
        let g = "123@g.us";
        s.upsert_chat(&ChatMeta { id: g.into(), title: Some("Gruppo".into()), is_group: true, ..Default::default() }).unwrap();
        s.insert_message(&NewMessage { chat_id: g.into(), id: "A".into(), sender_id: "1@s.whatsapp.net".into(),
                                       timestamp: 10, text: Some("ciao".into()), ..Default::default() }, false).unwrap();
        // Unknown until the metadata answers: the composer stays.
        assert_eq!(s.chat(g, 0).unwrap().unwrap().send_rule, SendRule::Unknown);
        assert_eq!(SendRule::from_metadata(true, false, true), SendRule::AdminsOnly);
        assert_eq!(SendRule::from_metadata(true, true, true), SendRule::Allowed);
        assert_eq!(SendRule::from_metadata(true, false, false), SendRule::Allowed);
        assert_eq!(SendRule::from_metadata(false, false, false), SendRule::NotMember);
        assert!(s.set_send_rule(g, SendRule::AdminsOnly).unwrap());
        // The same again changes nothing, so the app is not told twice.
        assert!(!s.set_send_rule(g, SendRule::AdminsOnly).unwrap());
        assert_eq!(s.chat(g, 0).unwrap().unwrap().send_rule, SendRule::AdminsOnly);
        assert!(s.set_send_rule(g, SendRule::Allowed).unwrap());
        assert_eq!(s.chats(false, None, 0).unwrap()[0].send_rule, SendRule::Allowed);
    }

    #[test]
    fn names_resolve_across_aliases() {
        let s = Store::open_in_memory().unwrap();
        // Chat keyed by phone number, push name only known under the LID.
        s.add_alias("12345678@lid", "39333@s.whatsapp.net").unwrap();
        s.set_push_name("12345678@lid", "Michele").unwrap();
        s.insert_message(&NewMessage {
            chat_id: "39333@s.whatsapp.net".into(),
            id: "A".into(),
            sender_id: "12345678@lid".into(),
            timestamp: 10,
            text: Some("ciao @12345678 e @999999".into()),
            ..Default::default()
        }, false).unwrap();
        s.upsert_chat(&ChatMeta { id: "39333@s.whatsapp.net".into(), title: Some("+39 •••• 33".into()), ..Default::default() }).unwrap();
        let chat = s.chat("39333@s.whatsapp.net", 0).unwrap().unwrap();
        assert_eq!(chat.title, "Michele");
        // The list's preview names the tag too, as plain text.
        assert_eq!(chat.last_message_preview.as_deref(), Some("ciao @Michele e @999999"));
        // The same with the dots WhatsApp uses in history sync.
        s.upsert_chat(&ChatMeta { id: "39333@s.whatsapp.net".into(), title: Some("+39∙∙∙∙∙∙∙∙33".into()), ..Default::default() }).unwrap();
        assert_eq!(s.chat("39333@s.whatsapp.net", 0).unwrap().unwrap().title, "Michele");
        let m = &s.messages("39333@s.whatsapp.net", None, 10).unwrap()[0];
        assert_eq!(m.sender_name.as_deref(), Some("Michele"));
        assert_eq!(m.sender_id, "39333@s.whatsapp.net");
        // Tags come marked by invisible isolates, for the app to draw them.
        assert_eq!(m.text.as_deref(), Some("ciao \u{2068}@Michele\u{2063}39333@s.whatsapp.net\u{2069} e \u{2068}@999999\u{2069}"));
        s.insert_message(&NewMessage {
            chat_id: "39333@s.whatsapp.net".into(),
            id: "B".into(),
            from_me: true,
            timestamp: 11,
            text: Some("risposta".into()),
            reply_to_id: Some("A".into()),
            ..Default::default()
        }, false).unwrap();
        let reply = &s.messages("39333@s.whatsapp.net", None, 10).unwrap()[1];
        assert_eq!(reply.reply_sender_name.as_deref(), Some("Michele"));
        assert!(!reply.reply_from_me);
        // A saved address-book name wins over the push name.
        s.set_contact_name("39333@s.whatsapp.net", "Michele S.").unwrap();
        assert_eq!(s.chat("39333@s.whatsapp.net", 0).unwrap().unwrap().title, "Michele S.");
        assert_eq!(s.chats(false, Some("Michele"), 0).unwrap().len(), 1);
    }

    #[test]
    fn clear_and_delete_chat() {
        let s = Store::open_in_memory().unwrap();
        for (chat, id) in [("1@s.whatsapp.net", "A"), ("2@s.whatsapp.net", "B")] {
            s.insert_message(&NewMessage { chat_id: chat.into(), id: id.into(), timestamp: 5, text: Some("x".into()), ..Default::default() }, true).unwrap();
        }
        s.clear_chat("1@s.whatsapp.net", false).unwrap();
        assert!(s.messages("1@s.whatsapp.net", None, 10).unwrap().is_empty());
        let chat = s.chat("1@s.whatsapp.net", 0).unwrap().unwrap();
        assert_eq!((chat.unread_count, chat.last_message_preview), (0, None));
        s.clear_chat("2@s.whatsapp.net", true).unwrap();
        assert!(s.chat("2@s.whatsapp.net", 0).unwrap().is_none());
    }

    #[test]
    fn aliases_resolve_to_canonical_chat() {
        let s = Store::open_in_memory().unwrap();
        s.add_alias("123@lid", "39333@s.whatsapp.net").unwrap();
        assert_eq!(s.canonical("123@lid"), "39333@s.whatsapp.net");
        assert_eq!(s.canonical("999@lid"), "999@lid");
    }

    #[test]
    fn merges_a_chat_kept_under_two_addresses() {
        let s = Store::open_in_memory().unwrap();
        let msg = |chat: &str, id: &str, ts: i64| NewMessage {
            chat_id: chat.into(),
            id: id.into(),
            timestamp: ts,
            kind: MessageKind::Text,
            text: Some(id.into()),
            ..Default::default()
        };
        s.insert_message(&msg("9@lid", "A", 10), false).unwrap();
        s.insert_message(&msg("9@lid", "B", 30), false).unwrap();
        s.insert_message(&msg("39@s.whatsapp.net", "B", 30), false).unwrap();
        s.insert_message(&msg("39@s.whatsapp.net", "C", 20), false).unwrap();
        s.add_alias("9@lid", "39@s.whatsapp.net").unwrap();
        let ids: Vec<String> = s
            .conn
            .prepare("SELECT id FROM messages WHERE chat_id = '39@s.whatsapp.net' ORDER BY ts")
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap();
        assert_eq!(ids, ["A", "C", "B"]);
        let hidden: bool = s.conn.query_row("SELECT hidden FROM chats WHERE id = '9@lid'", [], |r| r.get(0)).unwrap();
        assert!(hidden);
        let last: i64 = s.conn.query_row("SELECT last_ts FROM chats WHERE id = '39@s.whatsapp.net'", [], |r| r.get(0)).unwrap();
        assert_eq!(last, 30);
        assert_eq!(s.merge_aliased_chats().unwrap(), 0);
    }
}

/// Before HD copies were recognised, a photo or video sent "in HD" was kept
/// twice: the normal one, then 1–5 s later the HD copy, same sender, same
/// shape, larger. The copy has lost its link to the original (unwrapping
/// dropped it) but not the pattern: only the original carries the
/// MessageContextInfo. Copies move, whole, to `hd_copies`: nothing is
/// deleted, and they can be put back. Once.
fn move_hd_copies(conn: &Connection) -> rusqlite::Result<()> {
    let done: bool = conn
        .prepare("SELECT 1 FROM meta WHERE key = 'hd_copies_moved'")?
        .exists([])?;
    if done {
        return Ok(());
    }
    conn.execute_batch(
        "CREATE TABLE IF NOT EXISTS hd_copies AS SELECT * FROM messages WHERE 0;",
    )?;
    struct Row { chat: String, sender: String, ts: i64, kind: i64, id: String, w: u32, h: u32, ctx: bool }
    let mut rows: Vec<Row> = Vec::new();
    {
        let mut stmt = conn.prepare(
            "SELECT chat_id, sender_id, ts, kind, id, raw FROM messages
             WHERE kind IN (1, 2) AND deleted = 0 AND raw IS NOT NULL
             ORDER BY chat_id, sender_id, ts",
        )?;
        let mut q = stmt.query([])?;
        while let Some(r) = q.next()? {
            let raw: Vec<u8> = r.get(5)?;
            let Ok(m) = whatsapp_rust::waproto::prelude::protobuf_codec::message_decode(&raw) else { continue };
            let (w, h) = if let Some(i) = m.image_message.as_option() {
                (i.width.unwrap_or(0), i.height.unwrap_or(0))
            } else if let Some(v) = m.video_message.as_option() {
                (v.width.unwrap_or(0), v.height.unwrap_or(0))
            } else {
                continue;
            };
            if w == 0 || h == 0 {
                continue;
            }
            rows.push(Row {
                chat: r.get(0)?, sender: r.get(1)?, ts: r.get(2)?, kind: r.get(3)?, id: r.get(4)?,
                w, h, ctx: m.message_context_info.is_set(),
            });
        }
    }
    let tx = conn.unchecked_transaction()?;
    for pair in rows.windows(2) {
        let (a, b) = (&pair[0], &pair[1]);
        if is_hd_copy(a.chat == b.chat && a.sender == b.sender && a.kind == b.kind, b.ts - a.ts,
                      (a.w, a.h, a.ctx), (b.w, b.h, b.ctx)) {
            tx.execute("INSERT INTO hd_copies SELECT * FROM messages WHERE chat_id = ?1 AND id = ?2",
                       params![b.chat, b.id])?;
            tx.execute("DELETE FROM messages WHERE chat_id = ?1 AND id = ?2", params![b.chat, b.id])?;
        }
    }
    tx.execute("INSERT OR REPLACE INTO meta (key, value) VALUES ('hd_copies_moved', '1')", [])?;
    tx.commit()
}

/// The second of two media is the first's HD copy: same chat, sender and
/// kind, 0–5 s later, the same shape at least 1.5× the pixels, and only
/// the first with a MessageContextInfo.
fn is_hd_copy(same: bool, gap: i64, a: (u32, u32, bool), b: (u32, u32, bool)) -> bool {
    let (aw, ah, actx) = (a.0 as f64, a.1 as f64, a.2);
    let (bw, bh, bctx) = (b.0 as f64, b.1 as f64, b.2);
    same && (0..=5).contains(&gap) && actx && !bctx
        && bw * bh > aw * ah * 1.5
        && (aw / ah - bw / bh).abs() < 0.02
}

#[cfg(test)]
mod hd_copy_tests {
    #[test]
    fn hd_copy_pattern() {
        // A photo seen in testing: 1599×899, then 3840×2160 a second later.
        assert!(super::is_hd_copy(true, 1, (1599, 899, true), (3840, 2160, false)));
        // Two photos of their own: both with the context, or another shape.
        assert!(!super::is_hd_copy(true, 1, (1600, 900, true), (3840, 2160, true)));
        assert!(!super::is_hd_copy(true, 1, (1600, 900, true), (3000, 3000, false)));
        assert!(!super::is_hd_copy(true, 30, (1600, 900, true), (3840, 2160, false)));
        assert!(!super::is_hd_copy(false, 1, (1600, 900, true), (3840, 2160, false)));
    }
}
