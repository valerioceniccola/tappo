//! Types shared with the Swift app through UniFFI.

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ChatSummary {
    pub id: String,
    pub title: String,
    pub is_group: bool,
    /// Unix seconds.
    pub last_message_at: i64,
    pub last_message_preview: Option<String>,
    pub last_message_from_me: bool,
    pub unread_count: u32,
    pub pinned: bool,
    pub muted: bool,
    pub archived: bool,
    /// Status of the chat's last message; meaningful when it is ours.
    pub last_message_status: MessageStatus,
    /// The community a group belongs to, and its name, when it does.
    pub community_id: Option<String>,
    pub community_title: Option<String>,
    /// The community's announcement group: shown under the community's name.
    pub is_announcement: bool,
    /// A message still unread tags us.
    pub mentioned: bool,
    /// Whether we may write here (groups; `Unknown` until their metadata).
    pub send_rule: SendRule,
}

/// Who may write in a group, as far as we are concerned.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, uniffi::Enum)]
#[repr(i64)]
pub enum SendRule {
    /// Not known yet (or not a group): the composer shows.
    #[default]
    Unknown = 0,
    Allowed = 1,
    /// Announcement mode, and we are not an admin.
    AdminsOnly = 2,
    /// We left or were removed.
    NotMember = 3,
}

impl SendRule {
    pub fn from_i64(v: i64) -> Self {
        match v {
            1 => Self::Allowed,
            2 => Self::AdminsOnly,
            3 => Self::NotMember,
            _ => Self::Unknown,
        }
    }

    /// From the group's metadata: are we in it, an admin, may only admins write.
    pub fn from_metadata(member: bool, admin: bool, announcement: bool) -> Self {
        if !member {
            Self::NotMember
        } else if announcement && !admin {
            Self::AdminsOnly
        } else {
            Self::Allowed
        }
    }
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ChatMessage {
    pub id: String,
    pub chat_id: String,
    pub sender_id: String,
    pub sender_name: Option<String>,
    pub from_me: bool,
    /// Unix seconds.
    pub timestamp: i64,
    pub kind: MessageKind,
    /// Text, or the caption of a media message.
    pub text: Option<String>,
    pub status: MessageStatus,
    pub edited: bool,
    pub deleted: bool,
    pub reply_to_id: Option<String>,
    pub reply_preview: Option<String>,
    /// Reaction emoji, concatenated (e.g. "👍❤️").
    pub reactions: String,
    /// Author of the quoted message, when it is in the store.
    pub reply_from_me: bool,
    pub reply_sender_id: Option<String>,
    pub reply_sender_name: Option<String>,
    /// The reaction we put on this message, if any.
    pub my_reaction: Option<String>,
    /// Photos, videos, audio, documents, stickers.
    pub media: Option<MediaInfo>,
    /// The preview card WhatsApp attaches to a message with a link.
    pub link_preview: Option<LinkPreview>,
    /// 0 not forwarded, 1 forwarded, 2 forwarded many times.
    pub forwarded: u8,
    /// Locations, contact cards, polls, "view once".
    pub extra: Option<MessageExtra>,
    /// Marked as important ("Messaggi importanti").
    pub starred: bool,
    /// Sent with disappearing messages on: it will vanish after a while.
    pub disappearing: bool,
}

#[derive(Debug, Clone, PartialEq, Default, uniffi::Record)]
pub struct MediaInfo {
    /// Small JPEG (PNG for stickers) carried in the message itself: shown
    /// before, or instead of, downloading the file.
    pub thumbnail: Option<Vec<u8>>,
    pub width: u32,
    pub height: u32,
    pub duration_secs: u32,
    pub mimetype: Option<String>,
    pub file_name: Option<String>,
    pub file_size: u64,
    /// A video WhatsApp plays as a looping, silent GIF.
    pub is_gif: bool,
    pub is_animated_sticker: bool,
    /// Voice notes: 64 loudness samples (0–100) for the waveform.
    pub waveform: Option<Vec<u8>>,
    /// The downloaded file, while it is in the media cache.
    pub cached_path: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Default, uniffi::Record)]
pub struct LinkPreview {
    pub url: String,
    pub title: Option<String>,
    pub description: Option<String>,
    pub thumbnail: Option<Vec<u8>>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct MediaCacheStats {
    pub bytes: u64,
    pub files: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, uniffi::Enum)]
#[repr(i64)]
pub enum MessageKind {
    #[default]
    Text = 0,
    Image = 1,
    Video = 2,
    Audio = 3,
    Voice = 4,
    Document = 5,
    Sticker = 6,
    Location = 7,
    Contact = 8,
    Poll = 9,
    Other = 10,
    /// A group event: someone joined, left, renamed the group…
    System = 11,
}

impl MessageKind {
    pub fn from_i64(v: i64) -> Self {
        match v {
            0 => Self::Text,
            1 => Self::Image,
            2 => Self::Video,
            3 => Self::Audio,
            4 => Self::Voice,
            5 => Self::Document,
            6 => Self::Sticker,
            7 => Self::Location,
            8 => Self::Contact,
            9 => Self::Poll,
            11 => Self::System,
            _ => Self::Other,
        }
    }
}

/// Ordered: a status only ever moves to a higher value (Failed aside).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Default, uniffi::Enum)]
#[repr(i64)]
pub enum MessageStatus {
    Pending = 0,
    #[default]
    Sent = 1,
    Delivered = 2,
    Read = 3,
    Failed = 9,
}

impl MessageStatus {
    pub fn from_i64(v: i64) -> Self {
        match v {
            0 => Self::Pending,
            1 => Self::Sent,
            2 => Self::Delivered,
            3 => Self::Read,
            _ => Self::Failed,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ConnectionState {
    Connecting,
    /// Not linked yet: the app shows the QR code.
    WaitingForPairing,
    Connected,
    Disconnected,
    LoggedOut,
}

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum CoreError {
    #[error("storage error: {0}")]
    Storage(String),
    #[error("not connected")]
    NotConnected,
    #[error("invalid chat id: {0}")]
    InvalidChat(String),
    /// WhatsApp no longer has the file (or it could not be fetched).
    #[error("media unavailable: {0}")]
    MediaUnavailable(String),
    /// WhatsApp's servers no longer have the file: `redownload_media` asks
    /// the sender's phone for it again.
    #[error("media expired on the server")]
    MediaExpired,
}

impl From<rusqlite::Error> for CoreError {
    fn from(e: rusqlite::Error) -> Self {
        Self::Storage(e.to_string())
    }
}

/// Callbacks into the app. They run on a background thread: the Swift side
/// hops to the main actor before touching the UI.
#[uniffi::export(with_foreign)]
pub trait CoreListener: Send + Sync {
    fn on_connection_state(&self, state: ConnectionState);
    /// A new pairing QR payload; render it as a QR image.
    fn on_qr_code(&self, code: String);
    fn on_chats_changed(&self);
    fn on_messages_changed(&self, chat_id: String);
    /// A new incoming message, for notifications.
    fn on_incoming_message(&self, chat: ChatSummary, message: ChatMessage);
    /// History sync progress, 0–100.
    fn on_sync_progress(&self, percent: u32);
    /// Someone is typing or recording in a chat (or stopped: `Idle`).
    /// `name` is set in groups.
    fn on_chat_activity(&self, chat_id: String, name: Option<String>, activity: ChatActivityKind);
    /// A contact came online or went offline (`last_seen`: Unix seconds).
    fn on_presence(&self, chat_id: String, online: bool, last_seen: Option<i64>);
}

#[derive(Debug, Clone, Copy, PartialEq, uniffi::Enum)]
pub enum ChatActivityKind {
    Typing,
    Recording,
    Idle,
}

/// What the chat list's context menu can do; synced to the phone.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Enum)]
pub enum ChatAction {
    MarkRead,
    MarkUnread,
    Pin,
    Unpin,
    /// Unix seconds; -1 mutes for ever.
    Mute { until: i64 },
    Unmute,
    Archive,
    Unarchive,
    /// Removes the chat and its messages.
    Delete,
    /// Removes the messages, keeps the chat.
    Clear,
}

/// One person's reaction to a message.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ReactionInfo {
    pub sender_id: String,
    pub name: Option<String>,
    pub emoji: String,
    pub from_me: bool,
}

/// A message pinned at the top of a chat.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct PinnedMessage {
    pub message_id: String,
    pub preview: String,
    pub sender_name: Option<String>,
    pub from_me: bool,
}

/// How long to pin a message for.
#[derive(Debug, Clone, Copy, PartialEq, uniffi::Enum)]
pub enum PinChoice {
    Day,
    Week,
    Month,
    Unpin,
}

/// A file to send. The app prepares it (JPEG for photos, a thumbnail,
/// the size); the core encrypts, uploads and sends it.
#[derive(Debug, Clone, uniffi::Record)]
pub struct OutgoingMedia {
    pub path: String,
    /// Image, Video, Voice or Document.
    pub kind: MessageKind,
    pub mimetype: String,
    pub file_name: Option<String>,
    pub caption: Option<String>,
    pub thumbnail_jpeg: Option<Vec<u8>>,
    pub width: u32,
    pub height: u32,
    pub seconds: u32,
    /// A video that plays like a GIF: looping, silent.
    pub gif: bool,
    /// Voice notes: 64 loudness samples, 0–100.
    pub waveform: Option<Vec<u8>>,
}

#[derive(Debug, Clone, PartialEq, Default, uniffi::Record)]
pub struct MessageExtra {
    /// Media that WhatsApp shows only on the phone.
    pub view_once: bool,
    pub latitude: Option<f64>,
    pub longitude: Option<f64>,
    pub place_name: Option<String>,
    pub place_address: Option<String>,
    /// The small map WhatsApp puts in the message.
    pub map_thumbnail: Option<Vec<u8>>,
    pub contacts: Vec<ContactCard>,
    pub poll_options: Vec<String>,
    pub poll_multiple: bool,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct ContactCard {
    pub name: String,
    pub phones: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct PollOptionResult {
    pub name: String,
    pub votes: u32,
    pub mine: bool,
}

/// A starred message, for the list of all of them.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct StarredMessage {
    pub chat_id: String,
    pub message_id: String,
    pub timestamp: i64,
    pub preview: String,
    pub sender_name: Option<String>,
    pub from_me: bool,
}

/// What the details panel shows of a group.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct GroupInfo {
    pub subject: Option<String>,
    pub description: Option<String>,
    /// Unix seconds.
    pub created_at: Option<i64>,
    pub members: Vec<GroupMember>,
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct GroupMember {
    pub id: String,
    pub name: String,
    pub is_me: bool,
    pub is_admin: bool,
    /// The JID to put in a tag of this person.
    pub mention_id: String,
}

/// A message found by the search in the chat list: the chat it is in,
/// with the message's time and text in place of the last message.
#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct MessageHit {
    pub chat: ChatSummary,
    pub message_id: String,
}
