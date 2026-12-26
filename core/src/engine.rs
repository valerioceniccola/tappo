//! The WhatsApp connection and the glue between events, the store and the app.

use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use whatsapp_rust::prelude::*;
use whatsapp_rust::wacore_binary::jid::JidExt;
use whatsapp_rust::types::events::*;
use whatsapp_rust::waproto::prelude::protobuf_codec;

use crate::convert::{self, Parsed};
use crate::media::{self, MediaCache};
use crate::store::{ChatMeta, NewMessage, Store};
use crate::types::*;

const SESSION_DB: &str = "session.db";
const MESSAGES_DB: &str = "tappo.db";

#[derive(uniffi::Object)]
pub struct TappoCore {
    rt: tokio::runtime::Runtime,
    inner: Arc<Inner>,
}

struct Inner {
    data_dir: PathBuf,
    /// Set after a failed photo lookup (likely rate limiting).
    avatar_backoff: Mutex<Option<std::time::Instant>>,
    store: Mutex<Store>,
    listener: Arc<dyn CoreListener>,
    client: Mutex<Option<Arc<Client>>>,
    bot: Mutex<Option<BotHandle>>,
    media: MediaCache,
}

fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or_default()
}

#[uniffi::export]
impl TappoCore {
    /// Opens (or creates) the local data in `data_dir`. Call `start()` to connect.
    #[uniffi::constructor]
    pub fn new(data_dir: String, listener: Arc<dyn CoreListener>) -> Result<Arc<Self>, CoreError> {
        let data_dir = PathBuf::from(data_dir);
        std::fs::create_dir_all(&data_dir).map_err(|e| CoreError::Storage(e.to_string()))?;
        let store = Store::open(&data_dir.join(MESSAGES_DB))?;
        // Two worker threads are plenty for one account and keep memory low.
        let rt = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("tappo-core")
            .enable_all()
            .build()
            .map_err(|e| CoreError::Storage(e.to_string()))?;
        let media = MediaCache::new(data_dir.join("media"));
        Ok(Arc::new(Self {
            rt,
            inner: Arc::new(Inner {
                media,
                data_dir,
                avatar_backoff: Mutex::new(None),
                store: Mutex::new(store),
                listener,
                client: Mutex::new(None),
                bot: Mutex::new(None),
            }),
        }))
    }

    /// Connects to WhatsApp. If the Mac is not linked yet, a QR code arrives
    /// through `on_qr_code`.
    pub fn start(&self) {
        let inner = self.inner.clone();
        if inner.bot.lock().unwrap().is_some() {
            return;
        }
        inner.listener.on_connection_state(ConnectionState::Connecting);
        self.rt.spawn(async move {
            let path = inner.data_dir.join(SESSION_DB);
            let backend = match SqliteStore::open(path.to_string_lossy().as_ref()).await {
                Ok(b) => b,
                Err(e) => {
                    log(&format!("cannot open session store: {e}"));
                    inner.listener.on_connection_state(ConnectionState::Disconnected);
                    return;
                }
            };
            let handler_inner = inner.clone();
            let bot = Bot::builder()
                .with_backend(backend)
                // How the phone lists Tappo among its linked devices: read
                // only when linking, so an existing link keeps its old label.
                .with_device_props(
                    whatsapp_rust::wacore::store::DevicePropsOverride::new()
                        .with_os("Tappo")
                        .with_platform_type(whatsapp_rust::waproto::whatsapp::device_props::PlatformType::Desktop),
                )
                .on_event(move |event, client| {
                    let inner = handler_inner.clone();
                    async move { inner.handle_event(event, client).await }
                })
                .build()
                .await;
            match bot {
                Ok(bot) => {
                    *inner.client.lock().unwrap() = Some(bot.client());
                    *inner.bot.lock().unwrap() = Some(bot.spawn());
                }
                Err(e) => {
                    log(&format!("cannot start client: {e}"));
                    inner.listener.on_connection_state(ConnectionState::Disconnected);
                }
            }
        });
    }

    /// Chats, pinned first, then newest first.
    pub fn chats(&self, archived: bool) -> Result<Vec<ChatSummary>, CoreError> {
        Ok(self.inner.store.lock().unwrap().chats(archived, None, now())?)
    }

    pub fn search_chats(&self, query: String) -> Result<Vec<ChatSummary>, CoreError> {
        let q = query.trim();
        let store = self.inner.store.lock().unwrap();
        Ok(store.chats(false, (!q.is_empty()).then_some(q), now())?)
    }

    /// The groups of a community on this Mac, announcements first.
    pub fn community_groups(&self, community_id: String) -> Result<Vec<ChatSummary>, CoreError> {
        Ok(self.inner.store.lock().unwrap().community_groups(&community_id, now())?)
    }

    pub fn chat(&self, chat_id: String) -> Result<Option<ChatSummary>, CoreError> {
        Ok(self.inner.store.lock().unwrap().chat(&chat_id, now())?)
    }

    /// One page of messages, oldest first. Pass the timestamp of the oldest
    /// message on screen as `before_timestamp` to load the previous page.
    pub fn messages(&self, chat_id: String, before_timestamp: Option<i64>, limit: u32) -> Result<Vec<ChatMessage>, CoreError> {
        let mut page = self.inner.store.lock().unwrap().messages(&chat_id, before_timestamp, limit)?;
        for m in &mut page {
            if let Some(info) = &mut m.media {
                let ext = media::extension(info.mimetype.as_deref(), info.file_name.as_deref());
                let path = self.inner.media.path_for(&chat_id, &m.id, &ext);
                info.cached_path = self.inner.media.lookup(&path).map(|p| p.to_string_lossy().into_owned());
            }
        }
        Ok(page)
    }

    /// Downloads the media of a message into the cache (or finds it there)
    /// and returns the file path. Blocks: call it off the main thread.
    /// The cached profile photo of a chat, if there is one. Never waits.
    pub fn avatar_path(&self, chat_id: String) -> Option<String> {
        let path = self.avatar_file(&chat_id);
        path.exists().then(|| path.to_string_lossy().into_owned())
    }

    /// Fetches a chat's small profile photo when the cached one is missing or
    /// older than three days, and returns its path (None: no photo, or not
    /// visible to us). Blocks: call from a background thread.
    pub fn fetch_avatar(&self, chat_id: String) -> Result<Option<String>, CoreError> {
        const FRESH: Duration = Duration::from_secs(3 * 24 * 3600);
        let path = self.avatar_file(&chat_id);
        let none = path.with_extension("none");
        let fresh = |p: &std::path::Path| {
            std::fs::metadata(p)
                .and_then(|m| m.modified())
                .is_ok_and(|t| t.elapsed().unwrap_or_default() < FRESH)
        };
        if fresh(&path) {
            return Ok(Some(path.to_string_lossy().into_owned()));
        }
        if fresh(&none) {
            return Ok(None);
        }
        {
            let until = *self.inner.avatar_backoff.lock().unwrap();
            if until.is_some_and(|t| std::time::Instant::now() < t) {
                return Ok(path.exists().then(|| path.to_string_lossy().into_owned()));
            }
        }
        let jid: Jid = chat_id.parse().map_err(|_| CoreError::InvalidChat(chat_id.clone()))?;
        let client = self.inner.client.lock().unwrap().clone().ok_or(CoreError::NotConnected)?;
        use whatsapp_rust::{ProfilePictureRequest, ProfilePictureTarget, ProfilePictureType};
        let target = if jid.is_group() { ProfilePictureTarget::Group(&jid) } else { ProfilePictureTarget::Contact(&jid) };
        let lookup = self
            .rt
            .block_on(client.pictures().lookup(ProfilePictureRequest::new(target, ProfilePictureType::Preview)));
        let picture = match lookup {
            Ok(whatsapp_rust::ProfilePictureLookup::Found(p)) => p,
            Ok(_) => {
                let _ = std::fs::remove_file(&path);
                let _ = std::fs::write(&none, b"");
                return Ok(None);
            }
            Err(e) if e.to_string().contains("not connected") => return Err(CoreError::NotConnected),
            Err(e) => {
                // Probably rate limited: leave everyone alone for a while.
                log(&format!("avatar lookup failed: {e}"));
                *self.inner.avatar_backoff.lock().unwrap() =
                    Some(std::time::Instant::now() + Duration::from_secs(120));
                return Ok(path.exists().then(|| path.to_string_lossy().into_owned()));
            }
        };
        let response = self
            .rt
            .block_on(client.http_client().execute(whatsapp_rust::http::HttpRequest::get(picture.url.as_str())))
            .map_err(|e| CoreError::MediaUnavailable(e.to_string()))?;
        if response.status_code != 200 || response.body.is_empty() {
            return Err(CoreError::MediaUnavailable(format!("status {}", response.status_code)));
        }
        let _ = std::fs::create_dir_all(path.parent().unwrap());
        let part = path.with_extension("part");
        std::fs::write(&part, &response.body).map_err(|e| CoreError::Storage(e.to_string()))?;
        std::fs::rename(&part, &path).map_err(|e| CoreError::Storage(e.to_string()))?;
        let _ = std::fs::remove_file(&none);
        Ok(Some(path.to_string_lossy().into_owned()))
    }

    pub fn download_media(&self, chat_id: String, message_id: String) -> Result<String, CoreError> {
        self.fetch_media(&chat_id, &message_id, false)
    }

    /// For media WhatsApp's servers no longer have (`MediaExpired`): asks
    /// the phone that sent it to upload it again, then downloads it. Like
    /// tapping an expired photo in WhatsApp. Takes up to a minute.
    pub fn redownload_media(&self, chat_id: String, message_id: String) -> Result<String, CoreError> {
        self.fetch_media(&chat_id, &message_id, true)
    }
}

/// The media part of a message, copied so its download path can be swapped
/// for the one a re-upload returns.
enum MediaPart {
    Image(wa::message::ImageMessage),
    Video(wa::message::VideoMessage),
    Audio(wa::message::AudioMessage),
    Document(wa::message::DocumentMessage),
    Sticker(wa::message::StickerMessage),
}

impl MediaPart {
    fn of(m: &wa::Message) -> Option<Self> {
        if let Some(i) = m.image_message.as_option() {
            Some(Self::Image(i.clone()))
        } else if let Some(v) = m.video_message.as_option().or(m.ptv_message.as_option()) {
            Some(Self::Video(v.clone()))
        } else if let Some(a) = m.audio_message.as_option() {
            Some(Self::Audio(a.clone()))
        } else if let Some(d) = convert::document(m) {
            Some(Self::Document(d.clone()))
        } else {
            m.sticker_message.as_option().map(|s| Self::Sticker(s.clone()))
        }
    }

    fn downloadable(&self) -> &dyn whatsapp_rust::download::Downloadable {
        match self {
            Self::Image(x) => x,
            Self::Video(x) => x,
            Self::Audio(x) => x,
            Self::Document(x) => x,
            Self::Sticker(x) => x,
        }
    }

    fn media_key(&self) -> Option<[u8; 32]> {
        let key = match self {
            Self::Image(x) => x.media_key.as_ref(),
            Self::Video(x) => x.media_key.as_ref(),
            Self::Audio(x) => x.media_key.as_ref(),
            Self::Document(x) => x.media_key.as_ref(),
            Self::Sticker(x) => x.media_key.as_ref(),
        };
        key.and_then(|k| <[u8; 32]>::try_from(k.as_slice()).ok())
    }

    fn set_direct_path(&mut self, path: String) {
        match self {
            Self::Image(x) => x.direct_path = Some(path),
            Self::Video(x) => x.direct_path = Some(path),
            Self::Audio(x) => x.direct_path = Some(path),
            Self::Document(x) => x.direct_path = Some(path),
            Self::Sticker(x) => x.direct_path = Some(path),
        }
    }
}

impl TappoCore {
    fn fetch_media(&self, chat_id: &str, message_id: &str, reupload: bool) -> Result<String, CoreError> {
        use whatsapp_rust::download::{ClientDownloadError, DownloadLimits};
        let raw = self.inner.store.lock().unwrap().raw_message(chat_id, message_id)?;
        let (raw, sender) = raw.ok_or_else(|| CoreError::MediaUnavailable("message not stored".into()))?;
        let proto = protobuf_codec::message_decode(&raw).map_err(|e| CoreError::MediaUnavailable(e.to_string()))?;
        let m = proto.get_base_message();
        let (info, _) = convert::details(m);
        let info = info.ok_or_else(|| CoreError::MediaUnavailable("no media".into()))?;
        let ext = media::extension(info.mimetype.as_deref(), info.file_name.as_deref());
        let path = self.inner.media.path_for(chat_id, message_id, &ext);
        if let Some(found) = self.inner.media.lookup(&path) {
            return Ok(found.to_string_lossy().into_owned());
        }
        let client = self.inner.client.lock().unwrap().clone().ok_or(CoreError::NotConnected)?;
        let mut part = MediaPart::of(m).ok_or_else(|| CoreError::MediaUnavailable("no media".into()))?;
        if reupload {
            let key = part.media_key().ok_or_else(|| CoreError::MediaUnavailable("no media key".into()))?;
            let from_me = self
                .inner
                .store
                .lock()
                .unwrap()
                .message_origin(chat_id, message_id)?
                .map(|o| o.0)
                .unwrap_or(false);
            let chat: Jid = chat_id.parse().map_err(|_| CoreError::InvalidChat(chat_id.to_string()))?;
            let sender_jid = sender.parse::<Jid>().ok().filter(|_| !from_me && !chat.is_pn() && !chat_id.ends_with("@lid"));
            use whatsapp_rust::wacore::types::message_ref::{MessageId, MessageRef};
            let id = MessageId::new(message_id).map_err(|e| CoreError::MediaUnavailable(e.to_string()))?;
            let target = MessageRef::new(&chat, id, sender_jid.as_ref(), from_me)
                .map_err(|e| CoreError::MediaUnavailable(e.to_string()))?;
            let request = whatsapp_rust::MediaReuploadRequest { target, media_key: &key };
            let result = self
                .rt
                .block_on(async { tokio::time::timeout(Duration::from_secs(60), client.media_reupload().request(&request)).await })
                .map_err(|_| CoreError::MediaUnavailable("the phone did not answer".into()))?
                .map_err(|e| CoreError::MediaUnavailable(e.to_string()))?;
            match result {
                whatsapp_rust::MediaRetryResult::Success { direct_path, .. } => part.set_direct_path(direct_path),
                other => return Err(CoreError::MediaUnavailable(format!("{other:?}"))),
            }
        }
        let download = self.rt.block_on(async {
            tokio::time::timeout(Duration::from_secs(90), client.download(part.downloadable(), DownloadLimits::default())).await
        });
        let bytes = match download {
            Err(_) => return Err(CoreError::MediaUnavailable("download timed out".into())),
            Ok(Err(ClientDownloadError::ReferenceRejected(_))) => return Err(CoreError::MediaExpired),
            Ok(Err(e)) => return Err(CoreError::MediaUnavailable(e.to_string())),
            Ok(Ok(bytes)) => bytes,
        };
        self.inner.media.store(&path, &bytes).map_err(|e| CoreError::Storage(e.to_string()))?;
        Ok(path.to_string_lossy().into_owned())
    }
}

#[uniffi::export]
impl TappoCore {
    /// Asks the phone for older messages of a chat (before the oldest one
    /// stored here, or the latest ones if there are none). They arrive later
    /// as a history sync and show up through `on_messages_changed`.
    /// Checks whether we may write in a group (its metadata: announcement
    /// mode, our role, membership), e.g. when the chat opens. Blocking: call
    /// it off the main thread. The answer arrives as `on_chats_changed`.
    pub fn refresh_send_rule(&self, chat_id: String) {
        let Some(client) = self.inner.client.lock().unwrap().clone() else { return };
        let inner = self.inner.clone();
        self.rt.block_on(async move { inner.refresh_send_rule(client, &chat_id).await });
    }

    pub fn request_history(&self, chat_id: String, count: i32) -> Result<(), CoreError> {
        let jid: Jid = chat_id.parse().map_err(|_| CoreError::InvalidChat(chat_id.clone()))?;
        let client = self.inner.client.lock().unwrap().clone().ok_or(CoreError::NotConnected)?;
        let oldest = self.inner.store.lock().unwrap().oldest_message(&chat_id)?;
        let (id, from_me, ts) = oldest.unwrap_or((String::new(), false, now()));
        log("history requested from the phone");
        self.rt.spawn(async move {
            // Right after launch the connection may not be up yet: retry a bit.
            for attempt in 0..8 {
                match client.fetch_message_history(&jid, &id, from_me, ts * 1000, count).await {
                    Ok(_) => return,
                    Err(e) if attempt < 7 => {
                        log(&format!("history request retry: {e}"));
                        tokio::time::sleep(std::time::Duration::from_secs(4)).await;
                    }
                    Err(e) => log(&format!("history request failed: {e}")),
                }
            }
        });
        Ok(())
    }

    /// Applies a chat-list action here at once, then syncs it to the phone.
    pub fn chat_action(&self, chat_id: String, action: ChatAction) -> Result<(), CoreError> {
        let jid: Jid = chat_id.parse().map_err(|_| CoreError::InvalidChat(chat_id.clone()))?;
        {
            let store = self.inner.store.lock().unwrap();
            let mut meta = ChatMeta { id: chat_id.clone(), is_group: jid.is_group(), ..Default::default() };
            match action {
                ChatAction::MarkRead => meta.unread = Some(0),
                ChatAction::MarkUnread => meta.unread = Some(1),
                ChatAction::Pin => meta.pinned = Some(true),
                ChatAction::Unpin => meta.pinned = Some(false),
                ChatAction::Mute { until } => meta.muted_until = Some(until),
                ChatAction::Unmute => meta.muted_until = Some(0),
                ChatAction::Archive => meta.archived = Some(true),
                ChatAction::Unarchive => meta.archived = Some(false),
                ChatAction::Delete => store.clear_chat(&chat_id, true)?,
                ChatAction::Clear => store.clear_chat(&chat_id, false)?,
            }
            if !matches!(action, ChatAction::Delete | ChatAction::Clear) {
                store.upsert_chat(&meta)?;
            }
        }
        self.inner.listener.on_chats_changed();
        self.inner.notify_chat(&chat_id);

        let Some(client) = self.inner.client.lock().unwrap().clone() else { return Ok(()) };
        self.rt.spawn(async move {
            let actions = client.chat_actions();
            #[allow(deprecated)]
            let result = match action {
                ChatAction::MarkRead => actions.mark_chat_as_read(&jid, true, None).await,
                ChatAction::MarkUnread => actions.mark_chat_as_read(&jid, false, None).await,
                ChatAction::Pin => actions.pin_chat(&jid).await,
                ChatAction::Unpin => actions.unpin_chat(&jid).await,
                ChatAction::Mute { until } if until < 0 => actions.mute_chat(&jid).await,
                ChatAction::Mute { until } => actions.mute_chat_until(&jid, until * 1000).await,
                ChatAction::Unmute => actions.unmute_chat(&jid).await,
                ChatAction::Archive => actions.archive_chat(&jid, None).await,
                ChatAction::Unarchive => actions.unarchive_chat(&jid, None).await,
                ChatAction::Delete => actions.delete_chat(&jid, true, None).await,
                ChatAction::Clear => actions.clear_chat(&jid, false, true, None).await,
            };
            if let Err(e) = result {
                log(&format!("chat action {action:?} failed: {e}"));
            }
        });
        Ok(())
    }

    /// Tells the sender we listened to their voice note (as privacy allows).
    pub fn mark_played(&self, chat_id: String, message_id: String) {
        let Ok(chat) = chat_id.parse::<Jid>() else { return };
        let Some(client) = self.inner.client.lock().unwrap().clone() else { return };
        let origin = self.inner.store.lock().unwrap().message_origin(&chat_id, &message_id).ok().flatten();
        let Some((false, sender)) = origin else { return };
        self.rt.spawn(async move {
            let sender = if chat.is_group() { sender.parse::<Jid>().ok() } else { None };
            if let Err(e) = client.mark_as_played(&chat, sender.as_ref(), &[message_id.as_str()]).await {
                log(&format!("played receipt failed: {e}"));
            }
        });
    }

    /// How much room downloaded media may take and how long it stays.
    pub fn set_media_cache_policy(&self, max_bytes: u64, max_age_secs: u64) {
        self.inner.media.set_policy(max_bytes, max_age_secs);
        self.inner.media.evict();
    }

    pub fn evict_media_cache(&self) {
        self.inner.media.evict();
    }

    pub fn media_cache_stats(&self) -> MediaCacheStats {
        let (bytes, files) = self.inner.media.stats();
        MediaCacheStats { bytes, files }
    }

    pub fn clear_media_cache(&self) {
        self.inner.media.clear();
    }

    /// Sends a text message. It shows up at once as pending and turns into
    /// sent (or failed) when the server answers.
    /// `mentions`: the JIDs of the people tagged, each written in the text
    /// as "@" and the JID's user part, as WhatsApp does.
    pub fn send_text(&self, chat_id: String, text: String, reply_to_id: Option<String>, mentions: Vec<String>) -> Result<(), CoreError> {
        let text = text.trim_end().to_string();
        if text.is_empty() {
            return Ok(());
        }
        let jid: Jid = chat_id.parse().map_err(|_| CoreError::InvalidChat(chat_id.clone()))?;
        let client = self.inner.client.lock().unwrap().clone().ok_or(CoreError::NotConnected)?;

        let (message, reply_preview) = {
            let store = self.inner.store.lock().unwrap();
            let quoted = reply_to_id
                .as_deref()
                .and_then(|id| store.raw_message(&chat_id, id).ok().flatten())
                .and_then(|(raw, sender)| Some((protobuf_codec::message_decode(&raw).ok()?, sender)));
            match (&reply_to_id, quoted) {
                (Some(id), Some((quoted, sender))) => {
                    let preview = match convert::parse(&quoted) {
                        Parsed::Content(c) => Some(convert::preview_text(c.kind, c.text.as_deref())),
                        _ => None,
                    };
                    let mut ctx = whatsapp_rust::wacore::proto_helpers::build_quote_context(id.clone(), sender, &quoted);
                    ctx.mentioned_jid = mentions.clone();
                    (wa::Message::text_with_context(text.clone(), ctx), preview)
                }
                _ if !mentions.is_empty() => {
                    let mut ctx = wa::ContextInfo::default();
                    ctx.mentioned_jid = mentions.clone();
                    (wa::Message::text_with_context(text.clone(), ctx), None)
                }
                _ => (wa::Message::text(text.clone()), None),
            }
        };

        let temp_id = format!("tappo-{}", SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos());
        let own = client.pn().map(|j| j.to_non_ad_string()).unwrap_or_default();
        {
            let store = self.inner.store.lock().unwrap();
            store.insert_message(
                &NewMessage {
                    chat_id: chat_id.clone(),
                    id: temp_id.clone(),
                    sender_id: own,
                    from_me: true,
                    timestamp: now(),
                    kind: MessageKind::Text,
                    text: Some(text),
                    status: MessageStatus::Pending,
                    reply_to_id: reply_to_id.filter(|_| reply_preview.is_some()),
                    reply_preview,
                    raw: Some(protobuf_codec::message_to_vec(&message)),
                    ..Default::default()
                },
                false,
            )?;
        }
        self.inner.notify_chat(&chat_id);

        let inner = self.inner.clone();
        self.rt.spawn(async move {
            let result = client.send_message(jid, message).await;
            {
                let store = inner.store.lock().unwrap();
                match result {
                    Ok(sent) => {
                        let _ = store.confirm_sent(&chat_id, &temp_id, sent.message_id.as_ref());
                    }
                    Err(e) => {
                        log(&format!("send failed: {e}"));
                        let _ = store.set_status(&chat_id, &temp_id, MessageStatus::Failed);
                    }
                }
            }
            inner.notify_chat(&chat_id);
        });
        Ok(())
    }

    /// A poll's options with their votes. Live votes arrive encrypted and
    /// are decrypted here the first time (network-free, but needs the
    /// client for LID/phone aliases): call it off the main thread.
    pub fn poll_results(&self, chat_id: String, poll_id: String) -> Result<Vec<PollOptionResult>, CoreError> {
        let (options, votes, secret, creator) = {
            let store = self.inner.store.lock().unwrap();
            let Some((raw, sender)) = store.raw_message(&chat_id, &poll_id)? else { return Ok(Vec::new()) };
            let proto = protobuf_codec::message_decode(&raw).map_err(|e| CoreError::MediaUnavailable(e.to_string()))?;
            let options = convert::extra(&proto).map(|e| e.poll_options).unwrap_or_default();
            let from_me = store.message_origin(&chat_id, &poll_id)?.map(|o| o.0).unwrap_or(false);
            (options, store.poll_votes(&chat_id, &poll_id)?, store.poll_secret(&chat_id, &poll_id)?, (from_me, sender))
        };
        let client = self.inner.client.lock().unwrap().clone();
        let own = client.as_ref().and_then(|c| c.pn()).map(|j| j.to_non_ad_string()).unwrap_or_default();
        let creator_jid = if creator.0 { own.clone() } else { creator.1.clone() };
        let hashes: Vec<[u8; 32]> = options.iter().map(|o| whatsapp_rust::wacore::poll::compute_option_hash(o)).collect();
        let mut counts = vec![0u32; options.len()];
        let mut mine = vec![false; options.len()];
        for (voter, voter_raw, payload, iv, selected) in votes {
            let selected = match selected {
                Some(s) => s,
                None => {
                    let (Some(payload), Some(iv), Some(secret), Some(client)) = (&payload, &iv, &secret, &client) else { continue };
                    let voter_jid = if voter == "me" { own.clone() } else { voter_raw.clone() };
                    let (Ok(creator_j), Ok(voter_j)) = (creator_jid.parse::<Jid>(), voter_jid.parse::<Jid>()) else { continue };
                    let ciphertext = whatsapp_rust::wacore::poll::PollVoteCiphertext { enc_payload: payload, enc_iv: iv };
                    let result = self.rt.block_on(client.polls().decrypt_vote_raw(ciphertext, secret, &poll_id, &creator_j, &voter_j));
                    match result {
                        Ok(list) => {
                            let flat = list.concat();
                            let _ = self.inner.store.lock().unwrap().set_poll_selected(&chat_id, &poll_id, &voter, &flat);
                            flat
                        }
                        Err(e) => {
                            log(&format!("poll vote: {e}"));
                            continue;
                        }
                    }
                }
            };
            for chunk in selected.chunks(32) {
                if let Some(i) = hashes.iter().position(|h| h.as_slice() == chunk) {
                    counts[i] += 1;
                    if voter == "me" {
                        mine[i] = true;
                    }
                }
            }
        }
        Ok(options
            .into_iter()
            .enumerate()
            .map(|(i, name)| PollOptionResult { name, votes: counts[i], mine: mine[i] })
            .collect())
    }

    pub fn starred_messages(&self) -> Result<Vec<StarredMessage>, CoreError> {
        Ok(self.inner.store.lock().unwrap().starred()?)
    }

    /// Stars or unstars a message, here and on the other devices.
    pub fn star_message(&self, chat_id: String, message_id: String, starred: bool) -> Result<(), CoreError> {
        let now = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or_default();
        let (from_me, sender) = {
            let store = self.inner.store.lock().unwrap();
            store.set_starred(&chat_id, &message_id, starred, now)?;
            let origin = store.message_origin(&chat_id, &message_id)?;
            (origin.as_ref().map(|o| o.0).unwrap_or(false), origin.map(|o| o.1).unwrap_or_default())
        };
        self.inner.notify_chat(&chat_id);
        let Some(client) = self.inner.client.lock().unwrap().clone() else { return Ok(()) };
        self.rt.spawn(async move {
            let Ok(chat) = chat_id.parse::<Jid>() else { return };
            let sender_jid = sender.parse::<Jid>().ok().filter(|_| !from_me && chat_id.ends_with("@g.us"));
            let Ok(id) = whatsapp_rust::wacore::types::message_ref::MessageId::new(&message_id) else { return };
            let reference = match whatsapp_rust::wacore::types::message_ref::MessageRef::new(&chat, id, sender_jid.as_ref(), from_me) {
                Ok(r) => r,
                Err(e) => return log(&format!("star: {e}")),
            };
            let actions = client.chat_actions();
            let result = if starred { actions.star_message(&reference).await } else { actions.unstar_message(&reference).await };
            if let Err(e) = result {
                log(&format!("star failed: {e}"));
            }
        });
        Ok(())
    }

    /// Messages of all chats containing `query`, newest first: the
    /// "Messaggi" part of the chat-list search.
    pub fn search_messages(&self, query: String) -> Result<Vec<MessageHit>, CoreError> {
        let q = query.trim();
        if q.chars().count() < 2 {
            return Ok(Vec::new());
        }
        Ok(self.inner.store.lock().unwrap().search_messages(q, 60, now())?)
    }

    /// Ids of the chat's messages containing `query`, oldest first.
    pub fn search_in_chat(&self, chat_id: String, query: String) -> Result<Vec<String>, CoreError> {
        let query = query.trim();
        if query.is_empty() {
            return Ok(Vec::new());
        }
        Ok(self.inner.store.lock().unwrap().search_in_chat(&chat_id, query)?)
    }

    /// How many messages to load so that `message_id` is among them.
    pub fn count_from(&self, chat_id: String, message_id: String) -> Result<Option<u32>, CoreError> {
        Ok(self.inner.store.lock().unwrap().count_from(&chat_id, &message_id)?)
    }

    /// Online while Tappo is in front, as WhatsApp on the computer does;
    /// offline otherwise, so the phone keeps getting notifications.
    pub fn set_online(&self, online: bool) {
        let Some(client) = self.inner.client.lock().unwrap().clone() else { return };
        self.rt.spawn(async move {
            let result = if online { client.presence().set_available().await } else { client.presence().set_unavailable().await };
            if let Err(e) = result {
                log(&format!("presence failed: {e}"));
            }
        });
    }

    /// Asks to be told when a contact is online (one-to-one chats).
    pub fn subscribe_presence(&self, chat_id: String) {
        let Ok(jid) = chat_id.parse::<Jid>() else { return };
        if jid.is_group() {
            return;
        }
        let Some(client) = self.inner.client.lock().unwrap().clone() else { return };
        self.rt.spawn(async move {
            if let Err(e) = client.presence().subscribe(jid).await {
                log(&format!("presence subscribe failed: {e}"));
            }
        });
    }

    /// Tells the chat we are typing, recording or stopped.
    pub fn send_activity(&self, chat_id: String, activity: ChatActivityKind) {
        use whatsapp_rust::types::presence::ChatActivity;
        let Ok(jid) = chat_id.parse::<Jid>() else { return };
        let Some(client) = self.inner.client.lock().unwrap().clone() else { return };
        let state = match activity {
            ChatActivityKind::Typing => ChatActivity::Typing,
            ChatActivityKind::Recording => ChatActivity::RecordingAudio,
            ChatActivityKind::Idle => ChatActivity::Idle,
        };
        self.rt.spawn(async move {
            let _ = client.chatstate().send(&jid, state).await;
        });
    }

    /// Edits one of our text messages for everyone. Shown at once, then sent.
    pub fn edit_message(&self, chat_id: String, message_id: String, text: String) -> Result<(), CoreError> {
        let text = text.trim_end().to_string();
        if text.is_empty() {
            return Ok(());
        }
        let jid: Jid = chat_id.parse().map_err(|_| CoreError::InvalidChat(chat_id.clone()))?;
        let client = self.inner.client.lock().unwrap().clone().ok_or(CoreError::NotConnected)?;
        {
            let store = self.inner.store.lock().unwrap();
            match store.message_origin(&chat_id, &message_id)? {
                Some((true, _)) => {}
                _ => return Ok(()),
            }
            store.edit_message(&chat_id, &message_id, MessageKind::Text, Some(&text))?;
        }
        self.inner.notify_chat(&chat_id);
        self.rt.spawn(async move {
            let edit = client.edit_message_raw(jid, message_id, wa::Message::text(text), Default::default());
            if let Err(e) = edit.await {
                log(&format!("edit failed: {e}"));
            }
        });
        Ok(())
    }

    /// Deletes a message: for everyone (ours only) or from this Mac only.
    pub fn delete_message(&self, chat_id: String, message_id: String, for_everyone: bool) -> Result<(), CoreError> {
        if !for_everyone {
            self.inner.store.lock().unwrap().remove_message(&chat_id, &message_id)?;
            self.inner.notify_chat(&chat_id);
            return Ok(());
        }
        let jid: Jid = chat_id.parse().map_err(|_| CoreError::InvalidChat(chat_id.clone()))?;
        let client = self.inner.client.lock().unwrap().clone().ok_or(CoreError::NotConnected)?;
        {
            let store = self.inner.store.lock().unwrap();
            match store.message_origin(&chat_id, &message_id)? {
                Some((true, _)) => {}
                _ => return Ok(()),
            }
            store.delete_message(&chat_id, &message_id)?;
        }
        self.inner.notify_chat(&chat_id);
        self.rt.spawn(async move {
            let revoke = client.revoke_message_raw(jid, message_id, whatsapp_rust::RevokeType::Sender);
            if let Err(e) = revoke.await {
                log(&format!("revoke failed: {e}"));
            }
        });
        Ok(())
    }

    /// Sends a photo, video or document. Shown at once from the local file;
    /// encrypted, uploaded and sent in the background.
    pub fn send_media(&self, chat_id: String, media: OutgoingMedia, reply_to_id: Option<String>) -> Result<(), CoreError> {
        let jid: Jid = chat_id.parse().map_err(|_| CoreError::InvalidChat(chat_id.clone()))?;
        let client = self.inner.client.lock().unwrap().clone().ok_or(CoreError::NotConnected)?;
        let data = std::fs::read(&media.path).map_err(|e| CoreError::Storage(e.to_string()))?;
        let caption = media.caption.clone().map(|c| c.trim().to_string()).filter(|c| !c.is_empty());

        let (context, reply_preview) = {
            let store = self.inner.store.lock().unwrap();
            let quoted = reply_to_id
                .as_deref()
                .and_then(|id| store.raw_message(&chat_id, id).ok().flatten())
                .and_then(|(raw, sender)| Some((protobuf_codec::message_decode(&raw).ok()?, sender)));
            match (&reply_to_id, quoted) {
                (Some(id), Some((quoted, sender))) => {
                    let preview = match convert::parse(&quoted) {
                        Parsed::Content(c) => Some(convert::preview_text(c.kind, c.text.as_deref())),
                        _ => None,
                    };
                    (Some(whatsapp_rust::wacore::proto_helpers::build_quote_context(id.clone(), sender, &quoted)), preview)
                }
                _ => (None, None),
            }
        };

        let kind = match media.kind {
            MessageKind::Image | MessageKind::Video | MessageKind::Voice => media.kind,
            _ => MessageKind::Document,
        };
        let ext = media::extension(Some(&media.mimetype), media.file_name.as_deref());
        let caption_text = caption.clone();
        let len = data.len() as u64;
        // The message as it will be sent, minus the upload fields.
        let build = move |up: Option<&whatsapp_rust::upload::UploadResponse>| -> wa::Message {
            let mut m = wa::Message::default();
            let ctx = || match &context {
                Some(c) => whatsapp_rust::waproto::protobuf::MessageField::some(c.clone()),
                None => whatsapp_rust::waproto::protobuf::MessageField::none(),
            };
            macro_rules! fill {
                ($x:ident) => {
                    $x.mimetype = Some(media.mimetype.clone());
                    $x.caption = caption.clone();
                    $x.jpeg_thumbnail = media.thumbnail_jpeg.clone();
                    $x.file_length = Some(len);
                    $x.context_info = ctx();
                    if let Some(up) = up {
                        $x.url = Some(up.url.clone());
                        $x.direct_path = Some(up.direct_path.clone());
                        $x.media_key = Some(up.media_key.to_vec());
                        $x.file_enc_sha256 = Some(up.file_enc_sha256.to_vec());
                        $x.file_sha256 = Some(up.file_sha256.to_vec());
                        $x.media_key_timestamp = Some(up.media_key_timestamp);
                    }
                };
            }
            match kind {
                MessageKind::Image => {
                    let mut x = wa::message::ImageMessage::default();
                    fill!(x);
                    x.width = Some(media.width);
                    x.height = Some(media.height);
                    m.image_message = whatsapp_rust::waproto::protobuf::MessageField::some(x);
                }
                MessageKind::Video => {
                    let mut x = wa::message::VideoMessage::default();
                    fill!(x);
                    x.width = Some(media.width);
                    x.height = Some(media.height);
                    x.seconds = Some(media.seconds);
                    if media.gif {
                        x.gif_playback = Some(true);
                    }
                    if let Some(up) = up {
                        x.streaming_sidecar = up.streaming_sidecar.clone();
                    }
                    m.video_message = whatsapp_rust::waproto::protobuf::MessageField::some(x);
                }
                MessageKind::Voice => {
                    let mut x = wa::message::AudioMessage::default();
                    x.mimetype = Some(media.mimetype.clone());
                    x.file_length = Some(len);
                    x.seconds = Some(media.seconds);
                    x.ptt = Some(true);
                    x.waveform = media.waveform.clone();
                    x.context_info = ctx();
                    if let Some(up) = up {
                        x.url = Some(up.url.clone());
                        x.direct_path = Some(up.direct_path.clone());
                        x.media_key = Some(up.media_key.to_vec());
                        x.file_enc_sha256 = Some(up.file_enc_sha256.to_vec());
                        x.file_sha256 = Some(up.file_sha256.to_vec());
                        x.media_key_timestamp = Some(up.media_key_timestamp);
                        x.streaming_sidecar = up.streaming_sidecar.clone();
                    }
                    m.audio_message = whatsapp_rust::waproto::protobuf::MessageField::some(x);
                }
                _ => {
                    let mut x = wa::message::DocumentMessage::default();
                    fill!(x);
                    x.file_name = media.file_name.clone();
                    x.title = media.file_name.clone();
                    m.document_message = whatsapp_rust::waproto::protobuf::MessageField::some(x);
                }
            }
            m
        };

        let temp_id = format!("tappo-{}", SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos());
        let own = client.pn().map(|j| j.to_non_ad_string()).unwrap_or_default();
        {
            let store = self.inner.store.lock().unwrap();
            store.insert_message(
                &NewMessage {
                    chat_id: chat_id.clone(),
                    id: temp_id.clone(),
                    sender_id: own,
                    from_me: true,
                    timestamp: now(),
                    kind,
                    text: caption_text,
                    status: MessageStatus::Pending,
                    reply_to_id: reply_to_id.filter(|_| reply_preview.is_some()),
                    reply_preview,
                    raw: Some(protobuf_codec::message_to_vec(&build(None))),
                    ..Default::default()
                },
                false,
            )?;
        }
        // The bubble shows the local copy right away (it is in the cache).
        let temp_path = self.inner.media.path_for(&chat_id, &temp_id, &ext);
        let _ = self.inner.media.store(&temp_path, &data);
        self.inner.notify_chat(&chat_id);

        let media_type = match kind {
            MessageKind::Image => whatsapp_rust::download::MediaType::Image,
            MessageKind::Video => whatsapp_rust::download::MediaType::Video,
            MessageKind::Voice => whatsapp_rust::download::MediaType::Audio,
            _ => whatsapp_rust::download::MediaType::Document,
        };
        let inner = self.inner.clone();
        self.rt.spawn(async move {
            let result = match client.upload(data, media_type, Default::default()).await {
                Ok(up) => {
                    let message = build(Some(&up));
                    let raw = protobuf_codec::message_to_vec(&message);
                    client.send_message(jid, message).await.map(|sent| (sent, raw)).map_err(|e| e.to_string())
                }
                Err(e) => Err(e.to_string()),
            };
            {
                let store = inner.store.lock().unwrap();
                match result {
                    Ok((sent, raw)) => {
                        let id = sent.message_id.to_string();
                        let _ = store.confirm_sent(&chat_id, &temp_id, &id);
                        let _ = store.set_raw(&chat_id, &id, &raw);
                        let _ = std::fs::rename(&temp_path, inner.media.path_for(&chat_id, &id, &ext));
                    }
                    Err(e) => {
                        log(&format!("media send failed: {e}"));
                        let _ = store.set_status(&chat_id, &temp_id, MessageStatus::Failed);
                    }
                }
            }
            inner.notify_chat(&chat_id);
        });
        Ok(())
    }

    /// A group's members, named as in the chat list ("Tu" for us), named
    /// ones first. Blocks on the network the first time: background thread.
    /// Messages of these kinds in the chat, newest first: the details
    /// panel's shared media and documents.
    pub fn media_messages(&self, chat_id: String, kinds: Vec<MessageKind>, limit: u32) -> Result<Vec<ChatMessage>, CoreError> {
        let mut page = self.inner.store.lock().unwrap().messages_of_kinds(&chat_id, &kinds, limit)?;
        for m in &mut page {
            if let Some(info) = &mut m.media {
                let ext = media::extension(info.mimetype.as_deref(), info.file_name.as_deref());
                let path = self.inner.media.path_for(&chat_id, &m.id, &ext);
                info.cached_path = self.inner.media.lookup(&path).map(|p| p.to_string_lossy().into_owned());
            }
        }
        Ok(page)
    }

    /// Subject, description and members (admins marked) of a group, asked
    /// of WhatsApp: only reads.
    pub fn group_info(&self, chat_id: String) -> Result<GroupInfo, CoreError> {
        let jid: Jid = chat_id.parse().map_err(|_| CoreError::InvalidChat(chat_id.clone()))?;
        let client = self.inner.client.lock().unwrap().clone().ok_or(CoreError::NotConnected)?;
        let meta = self
            .rt
            .block_on(client.groups().fetch_metadata(&jid))
            .map_err(|e| CoreError::MediaUnavailable(e.to_string()))?;
        let own: Vec<String> = [client.pn(), client.lid()]
            .into_iter()
            .flatten()
            .map(|j| j.to_non_ad_string())
            .collect();
        let store = self.inner.store.lock().unwrap();
        let mut members = Vec::new();
        for p in &meta.participants {
            let ids: Vec<String> = [Some(&p.jid), p.phone_number.as_ref(), p.lid.as_ref()]
                .into_iter()
                .flatten()
                .map(|j| j.to_non_ad_string())
                .collect();
            let is_me = ids.iter().any(|id| own.contains(id));
            let pn = ids.iter().find(|id| id.ends_with("@s.whatsapp.net")).cloned();
            let id = pn.clone().unwrap_or_else(|| ids[0].clone());
            let name = if is_me {
                "Tu".to_string()
            } else if let Some(name) = ids.iter().find_map(|id| store.display_name(&store.canonical(id))) {
                name
            } else if let Some(pn) = &pn {
                format!("+{}", pn.split('@').next().unwrap_or_default())
            } else {
                "Partecipante".to_string()
            };
            let is_admin = p.is_admin();
            // Tags name people the way the group addresses them (LID or phone).
            let mention_id = p.jid.to_non_ad_string();
            members.push(GroupMember { id, name, is_me, is_admin, mention_id });
        }
        // Me first, then admins, then by name; numbers after names.
        members.sort_by_key(|m| (!m.is_me, !m.is_admin, m.name.starts_with('+'), m.name.to_lowercase()));
        Ok(GroupInfo {
            subject: meta.subject.clone(),
            description: meta.description.clone(),
            created_at: meta.creation_time.map(|t| t as i64),
            members,
        })
    }

    pub fn group_members(&self, chat_id: String) -> Result<Vec<String>, CoreError> {
        let jid: Jid = chat_id.parse().map_err(|_| CoreError::InvalidChat(chat_id.clone()))?;
        let client = self.inner.client.lock().unwrap().clone().ok_or(CoreError::NotConnected)?;
        let meta = self
            .rt
            .block_on(client.groups().fetch_metadata(&jid))
            .map_err(|e| CoreError::MediaUnavailable(e.to_string()))?;
        let own: Vec<String> = [client.pn(), client.lid()]
            .into_iter()
            .flatten()
            .map(|j| j.to_non_ad_string())
            .collect();
        let store = self.inner.store.lock().unwrap();
        let mut me = false;
        let mut named = Vec::new();
        let mut numbers = Vec::new();
        for p in &meta.participants {
            let ids: Vec<String> = [Some(&p.jid), p.phone_number.as_ref(), p.lid.as_ref()]
                .into_iter()
                .flatten()
                .map(|j| j.to_non_ad_string())
                .collect();
            if ids.iter().any(|id| own.contains(id)) {
                me = true;
                continue;
            }
            if let Some(name) = ids.iter().find_map(|id| store.display_name(&store.canonical(id))) {
                named.push(name);
            } else if let Some(pn) = ids.iter().find(|id| id.ends_with("@s.whatsapp.net")) {
                numbers.push(format!("+{}", pn.split('@').next().unwrap_or_default()));
            }
        }
        named.sort_by_key(|n| n.to_lowercase());
        if me {
            named.insert(0, "Tu".to_string());
        }
        named.extend(numbers);
        Ok(named)
    }

    /// The chat's pinned messages still in force, newest first (at most 3).
    pub fn pinned_messages(&self, chat_id: String) -> Result<Vec<PinnedMessage>, CoreError> {
        Ok(self.inner.store.lock().unwrap().pinned(&chat_id, now())?)
    }

    /// Pins a message for everyone (or unpins it). Shown at once, then sent.
    pub fn pin_message(&self, chat_id: String, message_id: String, choice: PinChoice) -> Result<(), CoreError> {
        let jid: Jid = chat_id.parse().map_err(|_| CoreError::InvalidChat(chat_id.clone()))?;
        let client = self.inner.client.lock().unwrap().clone().ok_or(CoreError::NotConnected)?;
        use whatsapp_rust::PinDuration;
        let (duration, secs) = match choice {
            PinChoice::Day => (Some(PinDuration::Hours24), 86_400),
            PinChoice::Week => (Some(PinDuration::Days7), 604_800),
            PinChoice::Month => (Some(PinDuration::Days30), 2_592_000),
            PinChoice::Unpin => (None, 0),
        };
        let (from_me, sender) = {
            let store = self.inner.store.lock().unwrap();
            let Some(origin) = store.message_origin(&chat_id, &message_id)? else { return Ok(()) };
            let at = now();
            store.set_pin(&chat_id, &message_id, duration.is_some(), at, if secs == 0 { 0 } else { at + secs })?;
            origin
        };
        self.inner.notify_chat(&chat_id);
        let mut key = wa::MessageKey::default();
        key.remote_jid = Some(chat_id.clone());
        key.from_me = Some(from_me);
        key.id = Some(message_id);
        if jid.is_group() && !from_me {
            key.participant = Some(sender);
        }
        self.rt.spawn(async move {
            let result = match duration {
                Some(d) => client.pin_message_raw(jid, key, d).await,
                None => client.unpin_message_raw(jid, key).await,
            };
            if let Err(e) = result {
                log(&format!("pin failed: {e}"));
            }
        });
        Ok(())
    }

    /// Our own address (phone number), for our own photo.
    pub fn own_jid(&self) -> Option<String> {
        self.inner.store.lock().unwrap().own_jid()
    }

    /// Who reacted to a message, with names, ours first.
    pub fn reactions(&self, chat_id: String, message_id: String) -> Result<Vec<ReactionInfo>, CoreError> {
        Ok(self.inner.store.lock().unwrap().reactions(&chat_id, &message_id)?)
    }

    /// Forwards a stored message to other chats, marked "forwarded". Media is
    /// relayed from WhatsApp's servers, not uploaded again. Each copy shows
    /// up at once as pending.
    pub fn forward_message(&self, chat_id: String, message_id: String, to: Vec<String>) -> Result<(), CoreError> {
        let client = self.inner.client.lock().unwrap().clone().ok_or(CoreError::NotConnected)?;
        let (raw, _) = self
            .inner
            .store
            .lock()
            .unwrap()
            .raw_message(&chat_id, &message_id)?
            .ok_or_else(|| CoreError::MediaUnavailable(message_id.clone()))?;
        let original = protobuf_codec::message_decode(&raw).map_err(|_| CoreError::MediaUnavailable(message_id.clone()))?;
        let prepared = {
            use whatsapp_rust::wacore::proto_helpers::MessageExt;
            original.get_base_message().prepare_for_forward()
        };
        let Parsed::Content(content) = convert::parse(&prepared) else {
            return Err(CoreError::MediaUnavailable(message_id));
        };
        let own = client.pn().map(|j| j.to_non_ad_string()).unwrap_or_default();
        for target in to {
            let Ok(jid) = target.parse::<Jid>() else { continue };
            let temp_id = format!("tappo-{}", SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos());
            self.inner.store.lock().unwrap().insert_message(
                &NewMessage {
                    chat_id: target.clone(),
                    id: temp_id.clone(),
                    sender_id: own.clone(),
                    from_me: true,
                    timestamp: now(),
                    kind: content.kind,
                    text: content.text.clone(),
                    status: MessageStatus::Pending,
                    raw: Some(protobuf_codec::message_to_vec(&prepared)),
                    ..Default::default()
                },
                false,
            )?;
            self.inner.notify_chat(&target);
            let inner = self.inner.clone();
            let client = client.clone();
            let message = prepared.clone();
            self.rt.spawn(async move {
                let result = client.send_message(jid, message).await;
                {
                    let store = inner.store.lock().unwrap();
                    match result {
                        Ok(sent) => {
                            let _ = store.confirm_sent(&target, &temp_id, sent.message_id.as_ref());
                        }
                        Err(e) => {
                            log(&format!("forward failed: {e}"));
                            let _ = store.set_status(&target, &temp_id, MessageStatus::Failed);
                        }
                    }
                }
                inner.notify_chat(&target);
            });
        }
        Ok(())
    }

    /// Reacts to a message; an empty `emoji` removes our reaction. Shown at
    /// once, then sent.
    pub fn send_reaction(&self, chat_id: String, message_id: String, emoji: String) -> Result<(), CoreError> {
        let jid: Jid = chat_id.parse().map_err(|_| CoreError::InvalidChat(chat_id.clone()))?;
        let client = self.inner.client.lock().unwrap().clone().ok_or(CoreError::NotConnected)?;
        let own = client.pn().map(|j| j.to_non_ad_string()).ok_or(CoreError::NotConnected)?;
        let (from_me, sender) = {
            let store = self.inner.store.lock().unwrap();
            let origin = store.message_origin(&chat_id, &message_id)?;
            let Some(origin) = origin else { return Ok(()) };
            store.set_own_jid(&own)?;
            store.set_reaction(&chat_id, &message_id, &own, &emoji)?;
            origin
        };
        self.inner.notify_chat(&chat_id);

        let mut key = wa::MessageKey::default();
        key.remote_jid = Some(chat_id.clone());
        key.from_me = Some(from_me);
        key.id = Some(message_id);
        if jid.is_group() && !from_me {
            key.participant = Some(sender);
        }
        let ts = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as i64;
        let message = whatsapp_rust::wacore::proto_helpers::build_reaction_message(key, emoji, ts);
        self.rt.spawn(async move {
            if let Err(e) = client.send_message(jid, message).await {
                log(&format!("reaction failed: {e}"));
            }
        });
        Ok(())
    }

    /// Clears the unread badge and sends read receipts (as your privacy
    /// settings allow).
    pub fn mark_chat_read(&self, chat_id: String) {
        let pending = {
            let store = self.inner.store.lock().unwrap();
            let unread = store.chat(&chat_id, now()).ok().flatten().map(|c| c.unread_count).unwrap_or(0);
            let _ = store.mark_read(&chat_id);
            if unread == 0 {
                Vec::new()
            } else {
                store.latest_incoming(&chat_id, unread.min(50)).unwrap_or_default()
            }
        };
        self.inner.listener.on_chats_changed();
        let Some(client) = self.inner.client.lock().unwrap().clone() else { return };
        let Ok(chat) = chat_id.parse::<Jid>() else { return };
        if pending.is_empty() {
            return;
        }
        self.rt.spawn(async move {
            let is_group = chat.is_group();
            if is_group {
                // Group receipts go per sender.
                let mut by_sender: std::collections::BTreeMap<String, Vec<String>> = Default::default();
                for (id, sender) in pending {
                    by_sender.entry(sender).or_default().push(id);
                }
                for (sender, ids) in by_sender {
                    let Ok(sender) = sender.parse::<Jid>() else { continue };
                    let ids: Vec<&str> = ids.iter().map(String::as_str).collect();
                    let _ = client.mark_as_read(&chat, Some(&sender), &ids).await;
                }
            } else {
                let ids: Vec<&str> = pending.iter().map(|(id, _)| id.as_str()).collect();
                let _ = client.mark_as_read(&chat, None, &ids).await;
            }
        });
    }

    /// Unlinks this Mac and deletes every local message.
    pub fn logout(&self) {
        let inner = self.inner.clone();
        let client = inner.client.lock().unwrap().take();
        let bot = inner.bot.lock().unwrap().take();
        self.rt.block_on(async move {
            if let Some(client) = client {
                let _ = client.logout().await;
            }
            if let Some(bot) = bot {
                bot.abort();
            }
        });
        inner.wipe();
        inner.listener.on_connection_state(ConnectionState::LoggedOut);
        inner.listener.on_chats_changed();
    }

    /// Bytes on disk used by messages and the session.
    pub fn storage_bytes(&self) -> u64 {
        std::fs::read_dir(&self.inner.data_dir)
            .map(|dir| dir.flatten().filter_map(|e| e.metadata().ok()).map(|m| m.len()).sum())
            .unwrap_or(0)
    }
}

impl Inner {
    fn on_group_update(&self, u: &GroupUpdate) {
        use crate::system::GroupEvent;
        use whatsapp_rust::wacore::stanza::groups::GroupNotificationAction as A;
        let chat_id = u.group_jid.to_non_ad_string();
        let people = |list: &Vec<whatsapp_rust::wacore::stanza::groups::GroupParticipantInfo>| {
            list.iter()
                .map(|p| p.phone_number.as_ref().unwrap_or(&p.jid).to_non_ad_string())
                .collect::<Vec<_>>()
        };
        let event = match &*u.action {
            A::Add { participants, .. } => GroupEvent::Add { targets: people(participants) },
            A::Remove { participants, .. } => GroupEvent::Remove { targets: people(participants) },
            A::Promote { participants, .. } => GroupEvent::Promote { targets: people(participants) },
            A::Demote { participants, .. } => GroupEvent::Demote { targets: people(participants) },
            A::Subject { subject, .. } => {
                let _ = self.store.lock().unwrap().upsert_chat(&ChatMeta {
                    id: chat_id.clone(),
                    title: Some(subject.clone()),
                    is_group: true,
                    unread: None,
                    pinned: None,
                    muted_until: None,
                    archived: None,
                    last_ts: None,
                    hidden: None,
                });
                GroupEvent::Subject { subject: subject.clone() }
            }
            A::Description { .. } => GroupEvent::Description,
            A::Create { .. } => GroupEvent::Create { subject: None },
            _ => return,
        };
        let actor = u.participant_pn.as_ref().or(u.participant.as_ref()).map(|j| j.to_non_ad_string());
        let id = format!(
            "gp-{}-{}",
            u.notification_id.clone().unwrap_or_else(|| u.timestamp.as_secs().to_string()),
            u.action_index
        );
        self.insert_group_event(&chat_id, id, actor, u.timestamp.as_secs(), event);
    }

    fn insert_group_event(&self, chat_id: &str, id: String, actor: Option<String>, ts: i64, event: crate::system::GroupEvent) {
        {
            let store = self.store.lock().unwrap();
            let chat_id = store.canonical(chat_id);
            let own = store.own_jid().unwrap_or_default();
            let actor = actor.map(|a| store.canonical(&a));
            let event = canonical_event(&store, event);
            let text = crate::system::sentence(&event, actor.as_deref(), &|j| !own.is_empty() && j == own);
            let from_me = actor.as_deref().is_some_and(|a| !own.is_empty() && a == own);
            let _ = store.insert_message(
                &NewMessage {
                    chat_id,
                    id,
                    sender_id: actor.unwrap_or_default(),
                    from_me,
                    timestamp: ts,
                    kind: MessageKind::System,
                    text: Some(text),
                    status: MessageStatus::Read,
                    ..Default::default()
                },
                false,
            );
        }
        self.notify_chat(chat_id);
    }

    /// Asks the group's metadata whether we may write there, keeps it and
    /// tells the app when it changed. A refused query (we are out of the
    /// group) means not a member; any other failure leaves it as it was.
    async fn refresh_send_rule(&self, client: Arc<Client>, chat_id: &str) {
        let Ok(jid) = chat_id.parse::<Jid>() else { return };
        if !chat_id.ends_with("@g.us") { return }
        let rule = match client.groups().fetch_metadata(&jid).await {
            Ok(meta) => {
                let own: Vec<String> = [client.pn(), client.lid()]
                    .into_iter()
                    .flatten()
                    .map(|j| j.to_non_ad_string())
                    .collect();
                let me = meta.participants.iter().find(|p| {
                    [Some(&p.jid), p.phone_number.as_ref(), p.lid.as_ref()]
                        .into_iter()
                        .flatten()
                        .any(|j| own.contains(&j.to_non_ad_string()))
                });
                SendRule::from_metadata(me.is_some(), me.is_some_and(|p| p.is_admin()), meta.is_announcement)
            }
            Err(e) => {
                let text = e.to_string().to_lowercase();
                // "code=403": we are not in it; "code=404": the group is gone.
                if ["code=403", "code=404", "forbidden", "not-authorized", "item-not-found"].iter().any(|k| text.contains(k)) {
                    SendRule::NotMember
                } else {
                    log(&format!("group metadata unavailable: {text}"));
                    return;
                }
            }
        };
        let changed = self.store.lock().unwrap().set_send_rule(chat_id, rule).unwrap_or(false);
        if changed {
            self.listener.on_chats_changed();
        }
    }

    fn notify_chat(&self, chat_id: &str) {
        self.listener.on_messages_changed(chat_id.to_string());
        self.listener.on_chats_changed();
    }

    fn wipe(&self) {
        let _ = self.store.lock().unwrap().clear_all();
        for suffix in ["", "-wal", "-shm"] {
            let _ = std::fs::remove_file(self.data_dir.join(format!("{SESSION_DB}{suffix}")));
        }
    }

    async fn handle_event(self: Arc<Self>, event: Arc<Event>, client: Arc<Client>) {
        match &*event {
            Event::PairingQrCode(qr) => {
                self.listener.on_connection_state(ConnectionState::WaitingForPairing);
                self.listener.on_qr_code(qr.code.clone());
            }
            Event::PairSuccess(_) => self.listener.on_connection_state(ConnectionState::Connecting),
            Event::Connected(_) => {
                log("connected");
                if let Some(own) = client.pn() {
                    let _ = self.store.lock().unwrap().set_own_jid(&own.to_non_ad_string());
                }
                self.listener.on_connection_state(ConnectionState::Connected);
                self.load_group_names(&client).await;
                // Once: replay the phone's settings from the start, so stars
                // set before this version of Tappo arrive too.
                let done = self.store.lock().unwrap().flag("appstate_replayed_v1");
                if !done {
                    let me = self.clone();
                    let client = client.clone();
                    tokio::spawn(async move {
                        use whatsapp_rust::{AppStateResyncMode, WAPatchName};
                        let collections = [WAPatchName::Regular, WAPatchName::RegularHigh, WAPatchName::RegularLow];
                        match client.resync_app_state(collections, AppStateResyncMode::Snapshot).await {
                            Ok(report) if report.all_synced() => {
                                let _ = me.store.lock().unwrap().set_flag("appstate_replayed_v1");
                                log("app state replayed");
                                me.listener.on_chats_changed();
                            }
                            // Not again at every reconnection: a stale
                            // collection asks the phone for keys each time.
                            Ok(_) => {
                                let _ = me.store.lock().unwrap().set_flag("appstate_replayed_v1");
                                log("app state replay: some collections still stale");
                            }
                            Err(e) => log(&format!("app state replay: {e}")),
                        }
                    });
                }
            }
            Event::Disconnected(_) => {
                log("disconnected");
                self.listener.on_connection_state(ConnectionState::Disconnected)
            }
            Event::LoggedOut(_) => {
                self.client.lock().unwrap().take();
                self.wipe();
                self.listener.on_connection_state(ConnectionState::LoggedOut);
                self.listener.on_chats_changed();
            }
            Event::Messages(_) => {
                for m in event.messages() {
                    self.on_message(m);
                }
            }
            Event::UndecryptableMessage(u) => {
                // Its copy, sent again, will carry the arrival time: keep
                // the real one for it.
                let ts = u.info.timestamp.as_secs();
                log(&format!("undecryptable message, sent at {ts}"));
                let _ = self.store.lock().unwrap().remember_original_time(&u.info.id, ts);
            }
            Event::Receipt(r) => self.on_receipt(r),
            Event::ChatPresence(p) => {
                use whatsapp_rust::types::presence::ChatActivity;
                if p.source.is_from_me {
                    return;
                }
                let activity = match p.state {
                    ChatActivity::Typing => ChatActivityKind::Typing,
                    ChatActivity::RecordingAudio => ChatActivityKind::Recording,
                    _ => ChatActivityKind::Idle,
                };
                let (chat_id, name) = {
                    let store = self.store.lock().unwrap();
                    let chat = store.canonical(&p.source.chat.to_non_ad_string());
                    let name = if p.source.is_group {
                        let sender = store.canonical(&p.source.sender.to_non_ad_string());
                        Some(store.display_name(&sender).unwrap_or_else(|| crate::store::fallback_title(&sender)))
                    } else {
                        None
                    };
                    (chat, name)
                };
                self.listener.on_chat_activity(chat_id, name, activity);
            }
            Event::GroupUpdate(u) => {
                self.on_group_update(u);
                // Who may write can have changed: announcement mode, our
                // role, or we were added or removed.
                use whatsapp_rust::wacore::stanza::groups::GroupNotificationAction as A;
                let own: Vec<String> = [client.pn(), client.lid()]
                    .into_iter()
                    .flatten()
                    .map(|j| j.to_non_ad_string())
                    .collect();
                // Only changes about us: not one query per member who joins.
                let about_me = |list: &Vec<whatsapp_rust::wacore::stanza::groups::GroupParticipantInfo>| {
                    list.iter().any(|p| {
                        [Some(&p.jid), p.phone_number.as_ref()]
                            .into_iter()
                            .flatten()
                            .any(|j| own.contains(&j.to_non_ad_string()))
                    })
                };
                let relevant = match &*u.action {
                    A::Announce | A::NotAnnounce => true,
                    A::Add { participants, .. } | A::Remove { participants, .. }
                    | A::Promote { participants, .. } | A::Demote { participants, .. } => about_me(participants),
                    _ => false,
                };
                if relevant {
                    let chat_id = u.group_jid.to_non_ad_string();
                    self.refresh_send_rule(client.clone(), &chat_id).await;
                }
            }
            Event::StarUpdate(s) => {
                let chat_id = {
                    let store = self.store.lock().unwrap();
                    let chat_id = store.canonical(&s.chat_jid.to_non_ad_string());
                    let starred = s.action.starred.unwrap_or(false);
                    let _ = store.set_starred(&chat_id, &s.message_id, starred, s.timestamp.as_secs());
                    chat_id
                };
                self.notify_chat(&chat_id);
            }
            Event::PictureUpdate(p) if p.jid.to_non_ad_string().ends_with("@g.us") => {
                let Some(author) = &p.author else { return };
                let chat_id = p.jid.to_non_ad_string();
                let id = format!("icon-{}-{}", p.timestamp.as_secs(), p.picture_id.clone().unwrap_or_default());
                self.insert_group_event(&chat_id, id, Some(author.to_non_ad_string()), p.timestamp.as_secs(),
                                        crate::system::GroupEvent::Icon { removed: p.removed });
            }
            Event::Presence(p) => {
                use whatsapp_rust::types::presence::PresenceStatus;
                let chat_id = self.store.lock().unwrap().canonical(&p.from.to_non_ad_string());
                let online = matches!(p.status, PresenceStatus::Available);
                self.listener.on_presence(chat_id, online, p.last_seen.as_ref().map(|t| t.as_secs()));
            }
            Event::HistorySync(_) => {
                // Decoding history is CPU work: keep it off the async workers.
                let inner = self.clone();
                let event = event.clone();
                let _ = tokio::task::spawn_blocking(move || {
                    if let Event::HistorySync(sync) = &*event {
                        inner.on_history_sync(sync);
                    }
                })
                .await;
            }
            Event::ContactUpdate(c) => {
                let name = c.action.full_name.clone().or_else(|| c.action.first_name.clone());
                if let Some(name) = name {
                    let jid = c.jid.to_non_ad_string();
                    let store = self.store.lock().unwrap();
                    let _ = store.set_contact_name(&jid, &name);
                    if let Some(pn) = &c.action.pn_jid {
                        let _ = store.add_alias(&jid, pn);
                        let _ = store.set_contact_name(pn, &name);
                    }
                    if let Some(lid) = &c.action.lid_jid {
                        let _ = store.add_alias(lid, &jid);
                    }
                    drop(store);
                    if !c.from_full_sync {
                        self.listener.on_chats_changed();
                    }
                }
            }
            Event::PinUpdate(p) => self.update_chat(&p.jid, |m| m.pinned = p.action.pinned),
            Event::ArchiveUpdate(a) => self.update_chat(&a.jid, |m| m.archived = a.action.archived),
            Event::MuteUpdate(u) => self.update_chat(&u.jid, |m| {
                m.muted_until = Some(if u.action.muted == Some(true) {
                    u.action.mute_end_timestamp.map(to_secs).unwrap_or(-1)
                } else {
                    0
                })
            }),
            Event::MarkChatAsReadUpdate(r) => {
                self.update_chat(&r.jid, |m| m.unread = Some(if r.action.read == Some(true) { 0 } else { 1 }))
            }
            _ => {}
        }
    }

    fn update_chat(&self, jid: &Jid, f: impl FnOnce(&mut ChatMeta)) {
        {
            let store = self.store.lock().unwrap();
            let mut meta = ChatMeta {
                id: store.canonical(&jid.to_non_ad_string()),
                is_group: jid.is_group(),
                ..Default::default()
            };
            f(&mut meta);
            let _ = store.upsert_chat(&meta);
        }
        self.listener.on_chats_changed();
    }

    async fn load_group_names(&self, client: &Client) {
        let Ok(groups) = client.groups().list_participating().await else { return };
        {
            let store = self.store.lock().unwrap();
            for g in groups {
                let parent = g.is_parent_group();
                let id = g.id.to_non_ad_string();
                let community = g.parent_group_jid().map(|p| p.to_non_ad_string());
                let kind = if community.is_none() { 0 }
                    else if g.is_default_sub_group() { 2 }
                    else if g.is_general_chat() { 3 }
                    else { 1 };
                let _ = store.upsert_chat(&ChatMeta {
                    id: id.clone(),
                    title: g.subject,
                    is_group: true,
                    hidden: Some(parent),
                    ..Default::default()
                });
                let _ = store.set_community(&id, community.as_deref(), kind);
            }
        }
        self.listener.on_chats_changed();
    }

    fn on_message(&self, m: &InboundMessage) {
        let info = &m.info;
        let src = &info.source;
        if info.is_status_stanza || src.chat.is_status_broadcast() || src.chat.is_newsletter() {
            return;
        }
        let parsed = convert::parse(&m.message);
        if parsed == Parsed::Ignore {
            return;
        }

        let store = self.store.lock().unwrap();
        // One person, one chat: file LID-addressed DMs under the phone number.
        let chat_raw = src.chat.to_non_ad_string();
        if !src.is_group {
            let alt = if src.is_from_me { src.recipient_alt.as_ref() } else { src.sender_alt.as_ref() };
            if let Some(alt) = alt {
                let alt = alt.to_non_ad_string();
                if src.chat.is_lid() {
                    let _ = store.add_alias(&chat_raw, &alt);
                }
            }
        }
        let chat_id = store.canonical(&chat_raw);
        let sender_id = store.canonical(&src.sender.to_non_ad_string());
        if !src.is_from_me {
            let _ = store.set_push_name(&sender_id, &info.push_name);
        }

        let mut incoming = None;
        match parsed {
            Parsed::Content(c) => {
                let msg = NewMessage {
                    chat_id: chat_id.clone(),
                    id: info.id.to_string(),
                    sender_id,
                    sender_name: (!info.push_name.is_empty()).then(|| info.push_name.to_string()),
                    from_me: src.is_from_me,
                    timestamp: info.timestamp.as_secs(),
                    kind: c.kind,
                    text: c.text,
                    status: if src.is_from_me { MessageStatus::Sent } else { MessageStatus::Delivered },
                    reply_to_id: c.reply_to_id,
                    reply_preview: c.reply_preview,
                    reply_sender_id: c.reply_sender.map(|s| store.canonical(&s)),
                    raw: Some(convert::stored_raw(&m.message)),
                };
                if let Some(secret) = convert::message_secret(&m.message)
                    && msg.kind == MessageKind::Poll {
                        let _ = store.set_poll_secret(&chat_id, &msg.id, &secret);
                    }
                if store.insert_message(&msg, true).unwrap_or(false) && !msg.from_me {
                    // Tagged: "@" and our number or LID in the text.
                    let me = self.client.lock().unwrap().clone();
                    let tagged = me.is_some_and(|client| msg.text.as_deref().is_some_and(|t| {
                        [client.pn(), client.lid()].into_iter().flatten()
                            .any(|j| t.contains(&format!("@{}", j.user)))
                    }));
                    if tagged { let _ = store.set_mentioned(&chat_id); }
                    incoming = Some(msg);
                }
            }
            Parsed::Edit { target_id, content } => {
                let _ = store.edit_message(&chat_id, &target_id, content.kind, content.text.as_deref());
            }
            Parsed::Revoke { target_id } => {
                let _ = store.delete_message(&chat_id, &target_id);
            }
            Parsed::Reaction { target_id, emoji } => {
                let _ = store.set_reaction(&chat_id, &target_id, &sender_id, &emoji);
                if !emoji.is_empty() {
                    let _ = store.set_reaction_preview(&chat_id, &target_id, &sender_id, src.is_from_me, &emoji);
                } else {
                    let _ = store.refresh_preview(&chat_id);
                }
                drop(store);
                self.notify_chat(&chat_id);
                return;
            }
            Parsed::PollVote { poll_id, payload, iv } => {
                let voter_raw = src.sender.to_non_ad_string();
                let voter = if src.is_from_me { "me".to_string() } else { sender_id.clone() };
                let _ = store.set_poll_vote(
                    &chat_id,
                    &poll_id,
                    &voter,
                    &voter_raw,
                    info.timestamp.as_secs(),
                    Some((&payload, &iv)),
                    None,
                );
            }
            Parsed::Pin { target_id, pin, duration_secs } => {
                let at = info.timestamp.as_secs();
                let expires = if duration_secs == 0 { 0 } else { at + duration_secs as i64 };
                let _ = store.set_pin(&chat_id, &target_id, pin, at, expires);
            }
            Parsed::Ignore => {}
        }

        let chat = incoming.as_ref().and_then(|_| store.chat(&chat_id, now()).ok().flatten());
        drop(store);
        self.notify_chat(&chat_id);
        if let (Some(msg), Some(chat)) = (incoming, chat)
            && !chat.muted
        {
            self.listener.on_incoming_message(chat, to_chat_message(msg));
        }
    }

    fn on_receipt(&self, r: &Receipt) {
        use whatsapp_rust::types::presence::ReceiptType;
        let status = match r.r#type {
            ReceiptType::Delivered => MessageStatus::Delivered,
            ReceiptType::Read | ReceiptType::Played => MessageStatus::Read,
            ReceiptType::ReadSelf | ReceiptType::PlayedSelf => {
                // We read it on the phone: clear the badge here too.
                let store = self.store.lock().unwrap();
                let chat_id = store.canonical(&r.source.chat.to_non_ad_string());
                let _ = store.read_elsewhere(&chat_id, r.timestamp.as_secs());
                log(&format!("read on another device{}", if r.offline { " (offline queue)" } else { "" }));
                drop(store);
                self.listener.on_chats_changed();
                return;
            }
            _ => return,
        };
        let chat_id;
        let mut changed = false;
        {
            let store = self.store.lock().unwrap();
            chat_id = store.canonical(&r.source.chat.to_non_ad_string());
            for id in &r.message_ids {
                changed |= store.set_status(&chat_id, id.as_ref(), status).unwrap_or(false);
            }
        }
        if changed {
            self.listener.on_messages_changed(chat_id);
        }
    }

    fn on_history_sync(&self, sync: &LazyHistorySync) {
        let mut stream = sync.stream();
        let mut touched = Vec::new();
        loop {
            let conv = match stream.next_conversation() {
                Ok(Some(conv)) => conv,
                Ok(None) => break,
                Err(e) => {
                    log(&format!("history sync: {e}"));
                    break;
                }
            };
            touched.push(conv.id.clone());
            self.store_conversation(conv);
        }
        if let Ok(rest) = stream.remainder() {
            let store = self.store.lock().unwrap();
            let _ = store.begin();
            for p in &rest.pushnames {
                if let (Some(id), Some(name)) = (&p.id, &p.pushname) {
                    let _ = store.set_push_name(id, name);
                }
            }
            for m in &rest.phone_number_to_lid_mappings {
                if let (Some(pn), Some(lid)) = (&m.pn_jid, &m.lid_jid) {
                    let _ = store.add_alias(lid, pn);
                }
            }
            let _ = store.commit();
        }
        log(&format!("history sync chunk: {} chats, progress {:?}", touched.len(), sync.progress()));
        if let Some(p) = sync.progress() {
            self.listener.on_sync_progress(p.min(100));
        }
        self.listener.on_chats_changed();
        // An open chat reloads when its history arrives (e.g. on demand).
        for id in touched {
            let canonical = self.store.lock().unwrap().canonical(&id);
            self.listener.on_messages_changed(canonical);
        }
    }

    fn store_conversation(&self, conv: wa::Conversation) {
        if conv.id.ends_with("@broadcast") || conv.id.ends_with("@newsletter") {
            return;
        }
        let store = self.store.lock().unwrap();
        let _ = store.begin();
        if conv.id.ends_with("@lid")
            && let Some(pn) = &conv.pn_jid
        {
            let _ = store.add_alias(&conv.id, pn);
        }
        if let Some(lid) = &conv.lid_jid {
            let _ = store.add_alias(lid, &conv.id);
        }
        let chat_id = store.canonical(&conv.id);
        let is_group = chat_id.ends_with("@g.us");

        let own = store.own_jid().unwrap_or_default();
        for item in &conv.messages {
            let Some(web) = item.message.as_option() else { continue };
            if is_group && web.message.as_option().is_none() {
                // Group events come as "stubs": a type and its parameters.
                let stub = web.message_stub_type.map(|t| t as i32).unwrap_or(0);
                let key = web.key.as_option();
                if let (Some(event), Some(id)) = (crate::system::from_stub(stub, &web.message_stub_parameters), key.and_then(|k| k.id.clone())) {
                    let from_me = key.is_some_and(|k| k.from_me == Some(true));
                    let actor = if from_me {
                        Some(own.clone())
                    } else {
                        key.and_then(|k| k.participant.clone()).or_else(|| web.participant.clone()).map(|a| store.canonical(&a))
                    };
                    let event = canonical_event(&store, event);
                    let text = crate::system::sentence(&event, actor.as_deref(), &|j| !own.is_empty() && j == own);
                    let _ = store.insert_message(
                        &NewMessage {
                            chat_id: chat_id.clone(),
                            id,
                            sender_id: actor.unwrap_or_default(),
                            from_me,
                            timestamp: web.message_timestamp.unwrap_or_default() as i64,
                            kind: MessageKind::System,
                            text: Some(text),
                            status: MessageStatus::Read,
                            ..Default::default()
                        },
                        false,
                    );
                }
                continue;
            }
            let Some(message) = web.message.as_option() else { continue };
            let Some(key) = web.key.as_option() else { continue };
            let Some(id) = key.id.clone() else { continue };
            let from_me = key.from_me == Some(true);
            let sender_raw = if from_me {
                String::new()
            } else if is_group {
                key.participant.clone().or_else(|| web.participant.clone()).unwrap_or_default()
            } else {
                chat_id.clone()
            };
            let sender_id = store.canonical(&sender_raw);
            if let Some(push) = &web.push_name {
                let _ = store.set_push_name(&sender_id, push);
            }
            match convert::parse(message) {
                Parsed::Content(c) => {
                    use wa::web_message_info::Status;
                    let status = match web.status {
                        Some(Status::READ) | Some(Status::PLAYED) => MessageStatus::Read,
                        Some(Status::DELIVERY_ACK) => MessageStatus::Delivered,
                        Some(Status::ERROR) => MessageStatus::Failed,
                        _ => MessageStatus::Sent,
                    };
                    let _ = store.insert_message(
                        &NewMessage {
                            chat_id: chat_id.clone(),
                            id,
                            sender_id,
                            sender_name: web.push_name.clone(),
                            from_me,
                            timestamp: web.message_timestamp.unwrap_or_default() as i64,
                            kind: c.kind,
                            text: c.text,
                            status,
                            reply_to_id: c.reply_to_id,
                            reply_preview: c.reply_preview,
                    reply_sender_id: c.reply_sender.map(|s| store.canonical(&s)),
                            raw: Some(convert::stored_raw(message)),
                        },
                        false,
                    );
                    if c.kind == MessageKind::Poll {
                        let secret = web.message_secret.clone().or_else(|| convert::message_secret(message));
                        if let Some(secret) = secret.filter(|s| !s.is_empty()) {
                            let _ = store.set_poll_secret(&chat_id, key.id.as_deref().unwrap_or_default(), &secret);
                        }
                    }
                }
                Parsed::PollVote { poll_id, payload, iv } => {
                    let voter = if from_me { "me".to_string() } else { sender_id.clone() };
                    let ts = web.message_timestamp.unwrap_or_default() as i64;
                    let _ = store.set_poll_vote(&chat_id, &poll_id, &voter, &sender_raw, ts, Some((&payload, &iv)), None);
                }
                Parsed::Edit { target_id, content } => {
                    let _ = store.edit_message(&chat_id, &target_id, content.kind, content.text.as_deref());
                }
                Parsed::Revoke { target_id } => {
                    let _ = store.delete_message(&chat_id, &target_id);
                }
                Parsed::Pin { target_id, pin, duration_secs } => {
                    let at = web.message_timestamp.unwrap_or_default() as i64;
                    let expires = if duration_secs == 0 { 0 } else { at + duration_secs as i64 };
                    let _ = store.set_pin(&chat_id, &target_id, pin, at, expires);
                }
                Parsed::Reaction { .. } | Parsed::Ignore => {}
            }
            if web.starred == Some(true) {
                let _ = store.set_starred(&chat_id, key.id.as_deref().unwrap_or_default(), true, web.message_timestamp.unwrap_or_default() as i64);
            }
            // A message pinned before the sync carries its pin with it.
            if let Some(p) = web.pin_in_chat.as_option() {
                use wa::pin_in_chat::Type;
                let pin = p.r#type == Some(Type::PIN_FOR_ALL);
                let at = p.server_timestamp_ms.or(p.sender_timestamp_ms).map(|ms| ms / 1000)
                    .unwrap_or(web.message_timestamp.unwrap_or_default() as i64);
                let secs = p.message_add_on_context_info.as_option().and_then(|c| c.message_add_on_duration_in_secs).unwrap_or(7 * 24 * 3600);
                let expires = if secs == 0 { 0 } else { at + secs as i64 };
                let _ = store.set_pin(&chat_id, key.id.as_deref().unwrap_or_default(), pin, at, expires);
            }
            // Votes on this poll, already decrypted by the phone.
            for u in &web.poll_updates {
                let Some(vote) = u.vote.as_option() else { continue };
                let Some(k) = u.poll_update_message_key.as_option() else { continue };
                let voter = if k.from_me == Some(true) {
                    "me".to_string()
                } else {
                    let raw = k.participant.clone().or(k.remote_jid.clone()).unwrap_or_default();
                    store.canonical(&raw)
                };
                let selected: Vec<u8> = vote.selected_options.concat();
                let ts = u.sender_timestamp_ms.unwrap_or_default() / 1000;
                let poll_id = key.id.clone().unwrap_or_default();
                let _ = store.set_poll_vote(&chat_id, &poll_id, &voter, &voter, ts, None, Some(&selected));
            }
            for r in &web.reactions {
                let target = id_of(key);
                let who = r.key.as_option().and_then(|k| {
                    if k.from_me == Some(true) { Some(String::new()) } else { k.participant.clone().or(k.remote_jid.clone()) }
                });
                if let (Some(target), Some(who), Some(emoji)) = (target, who, &r.text) {
                    let _ = store.set_reaction(&chat_id, &target, &store.canonical(&who), emoji);
                }
            }
        }

        let _ = store.upsert_chat(&ChatMeta {
            id: chat_id,
            title: conv.name.clone().or(conv.display_name.clone()),
            is_group,
            unread: conv.unread_count,
            pinned: conv.pinned.map(|p| p > 0),
            muted_until: conv.mute_end_time.map(|t| to_secs(t as i64)),
            archived: conv.archived,
            last_ts: conv.conversation_timestamp.or(conv.last_msg_timestamp).map(|t| t as i64),
            hidden: None,
        });
        let _ = store.commit();
    }
}

/// The same event with every person under their canonical address.
fn canonical_event(store: &Store, event: crate::system::GroupEvent) -> crate::system::GroupEvent {
    use crate::system::GroupEvent::*;
    let c = |t: Vec<String>| t.into_iter().map(|j| store.canonical(&j)).collect::<Vec<_>>();
    match event {
        Add { targets } => Add { targets: c(targets) },
        Join { targets } => Join { targets: c(targets) },
        Remove { targets } => Remove { targets: c(targets) },
        Leave { targets } => Leave { targets: c(targets) },
        Promote { targets } => Promote { targets: c(targets) },
        Demote { targets } => Demote { targets: c(targets) },
        other => other,
    }
}

fn id_of(key: &wa::MessageKey) -> Option<String> {
    key.id.clone()
}

/// WhatsApp mixes seconds and milliseconds; -1 means "forever".
fn to_secs(t: i64) -> i64 {
    if t > 100_000_000_000 { t / 1000 } else { t }
}

fn to_chat_message(m: NewMessage) -> ChatMessage {
    ChatMessage {
        id: m.id,
        chat_id: m.chat_id,
        sender_id: m.sender_id,
        sender_name: m.sender_name,
        from_me: m.from_me,
        timestamp: m.timestamp,
        kind: m.kind,
        text: m.text,
        status: m.status,
        edited: false,
        deleted: false,
        reply_to_id: m.reply_to_id,
        reply_preview: m.reply_preview,
        reactions: String::new(),
        reply_from_me: false,
        reply_sender_id: None,
        reply_sender_name: None,
        my_reaction: None,
        media: None,
        link_preview: None,
        forwarded: 0,
        extra: None,
        starred: false,
        disappearing: false,
    }
}

/// To stderr and to ~/Library/Logs/Tappo/core.log, which rolls over to
/// core.1.log past 2 MB. Long digit runs (phone numbers inside ids) are
/// masked; messages' texts are never logged.
fn log(msg: &str) {
    eprintln!("[tappo-core] {msg}");
    use std::io::Write;
    use std::sync::Mutex;
    static LOCK: Mutex<()> = Mutex::new(());
    let Some(home) = std::env::var_os("HOME") else { return };
    let dir = PathBuf::from(home).join("Library/Logs/Tappo");
    let _guard = LOCK.lock();
    let _ = std::fs::create_dir_all(&dir);
    let path = dir.join("core.log");
    if std::fs::metadata(&path).map(|m| m.len() > 2_000_000).unwrap_or(false) {
        let _ = std::fs::rename(&path, dir.join("core.1.log"));
    }
    let mut masked = String::with_capacity(msg.len());
    let mut digits = String::new();
    for c in msg.chars().chain(std::iter::once(' ')) {
        if c.is_ascii_digit() { digits.push(c); continue; }
        if digits.len() >= 6 { masked.push_str(&"•".repeat(4)); masked.push_str(&digits[digits.len() - 2..]); } else { masked.push_str(&digits); }
        digits.clear();
        masked.push(c);
    }
    masked.pop();
    let secs = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(&path) {
        let _ = writeln!(f, "{secs} {masked}");
    }
}

impl TappoCore {
    fn avatar_file(&self, chat_id: &str) -> PathBuf {
        let mut hash: u64 = 0xcbf29ce484222325;
        for b in chat_id.bytes() {
            hash ^= b as u64;
            hash = hash.wrapping_mul(0x100000001b3);
        }
        self.inner.data_dir.join("avatars").join(format!("{hash:016x}.jpg"))
    }
}
