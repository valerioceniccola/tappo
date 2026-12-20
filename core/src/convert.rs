//! Turns WhatsApp protobuf messages into what the UI shows.

use whatsapp_rust::prelude::*;

use crate::types::{ContactCard, LinkPreview, MediaInfo, MessageExtra, MessageKind};

pub const DELETED_PREVIEW: &str = "🚫 Messaggio eliminato";

/// What a message is, after unwrapping ephemeral/view-once envelopes.
#[derive(Debug, Clone, PartialEq)]
pub enum Parsed {
    Content(Content),
    /// An edit of an earlier message.
    Edit { target_id: String, content: Content },
    /// "Delete for everyone".
    Revoke { target_id: String },
    Reaction { target_id: String, emoji: String },
    /// An encrypted poll vote.
    PollVote { poll_id: String, payload: Vec<u8>, iv: Vec<u8> },
    /// Pinned (for `duration_secs`, 0 = until unpinned) or unpinned.
    Pin { target_id: String, pin: bool, duration_secs: u32 },
    /// Protocol traffic with nothing to show (key shares, sync notices…).
    Ignore,
}

#[derive(Debug, Clone, PartialEq, Default)]
pub struct Content {
    pub kind: MessageKind,
    pub text: Option<String>,
    pub reply_to_id: Option<String>,
    pub reply_preview: Option<String>,
    /// Who wrote the quoted message (ContextInfo.participant), so the quote
    /// can be signed even when that message is not stored here.
    pub reply_sender: Option<String>,
}

pub fn parse(message: &wa::Message) -> Parsed {
    // "HD" photos and videos come twice: the normal one, then the HD copy
    // as a child pointing at it. The phone shows one: so do we (the copy
    // was stored as a second, identical-looking message).
    if dual_upload_parent(message).is_some() {
        return Parsed::Ignore;
    }
    let base = message.get_base_message();

    if let Some(p) = base.protocol_message.as_option() {
        let target_id = p.key.as_option().and_then(|k| k.id.clone()).unwrap_or_default();
        use wa::message::protocol_message::Type;
        return match p.r#type {
            Some(Type::REVOKE) if !target_id.is_empty() => Parsed::Revoke { target_id },
            Some(Type::MESSAGE_EDIT) if !target_id.is_empty() => match p.edited_message.as_option() {
                Some(edited) => Parsed::Edit { target_id, content: content(edited) },
                None => Parsed::Ignore,
            },
            _ => Parsed::Ignore,
        };
    }
    if let Some(p) = base.pin_in_chat_message.as_option() {
        use wa::message::pin_in_chat_message::Type;
        let target_id = p.key.as_option().and_then(|k| k.id.clone()).unwrap_or_default();
        if target_id.is_empty() {
            return Parsed::Ignore;
        }
        let duration_secs = message
            .message_context_info
            .as_option()
            .and_then(|c| c.message_add_on_duration_in_secs)
            .unwrap_or(7 * 24 * 3600);
        return match p.r#type {
            Some(Type::PIN_FOR_ALL) => Parsed::Pin { target_id, pin: true, duration_secs },
            Some(Type::UNPIN_FOR_ALL) => Parsed::Pin { target_id, pin: false, duration_secs: 0 },
            _ => Parsed::Ignore,
        };
    }
    if let Some(u) = base.poll_update_message.as_option() {
        let poll_id = u.poll_creation_message_key.as_option().and_then(|k| k.id.clone()).unwrap_or_default();
        return match u.vote.as_option() {
            Some(v) if !poll_id.is_empty() => Parsed::PollVote {
                poll_id,
                payload: v.enc_payload.clone().unwrap_or_default(),
                iv: v.enc_iv.clone().unwrap_or_default(),
            },
            _ => Parsed::Ignore,
        };
    }
    if let Some(r) = base.reaction_message.as_option() {
        let target_id = r.key.as_option().and_then(|k| k.id.clone()).unwrap_or_default();
        if target_id.is_empty() {
            return Parsed::Ignore;
        }
        return Parsed::Reaction { target_id, emoji: r.text.clone().unwrap_or_default() };
    }
    let c = content(base);
    if c.kind == MessageKind::Other && c.text.is_none() && !has_visible_payload(base) {
        return Parsed::Ignore;
    }
    Parsed::Content(c)
}

/// The message an HD (or original-quality) copy belongs to, when this is
/// one: its MessageAssociation sits in the MessageContextInfo of the
/// message or of one of its wrappers.
pub fn dual_upload_parent(message: &wa::Message) -> Option<String> {
    use wa::message_association::AssociationType as T;
    let mut current = message;
    for _ in 0..6 {
        if let Some(a) = current.message_context_info.as_option().and_then(|c| c.message_association.as_option()) {
            let dual = matches!(
                a.association_type,
                Some(T::HD_IMAGE_DUAL_UPLOAD | T::HD_VIDEO_DUAL_UPLOAD | T::ORIGINAL_IMAGE_DUAL_UPLOAD
                    | T::ORIGINAL_VIDEO_DUAL_UPLOAD | T::STREAMED_HD_VIDEO_DUAL_UPLOAD
                    | T::HEVC_VIDEO_DUAL_UPLOAD | T::AV1_VIDEO_DUAL_UPLOAD)
            );
            if dual {
                return a.parent_message_key.as_option().and_then(|k| k.id.clone()).filter(|id| !id.is_empty());
            }
        }
        let next = current.associated_child_message.as_option().and_then(|w| w.message.as_option())
            .or_else(|| current.device_sent_message.as_option().and_then(|w| w.message.as_option()))
            .or_else(|| current.ephemeral_message.as_option().and_then(|w| w.message.as_option()));
        match next {
            Some(inner) => current = inner,
            None => break,
        }
    }
    None
}

fn has_visible_payload(m: &wa::Message) -> bool {
    m.group_invite_message.is_set()
        || m.live_location_message.is_set()
        || m.event_message.is_set()
        || m.ptv_message.is_set()
        || m.album_message.is_set()
}

fn content(message: &wa::Message) -> Content {
    let m = message.get_base_message();
    let mut c = Content::default();

    if let Some(text) = m.text_content() {
        c.kind = MessageKind::Text;
        c.text = Some(text.to_string());
    } else if let Some(img) = m.image_message.as_option() {
        c.kind = MessageKind::Image;
        c.text = img.caption.clone();
    } else if let Some(v) = m.video_message.as_option() {
        c.kind = MessageKind::Video;
        c.text = v.caption.clone();
    } else if m.ptv_message.is_set() {
        c.kind = MessageKind::Video;
    } else if let Some(a) = m.audio_message.as_option() {
        c.kind = if a.ptt == Some(true) { MessageKind::Voice } else { MessageKind::Audio };
    } else if let Some(d) = m.document_message.as_option() {
        c.kind = MessageKind::Document;
        c.text = d.caption.clone().or_else(|| d.file_name.clone());
    } else if let Some(d) = m
        .document_with_caption_message
        .as_option()
        .and_then(|f| f.message.as_option())
        .and_then(|inner| inner.document_message.as_option())
    {
        c.kind = MessageKind::Document;
        c.text = d.caption.clone().or_else(|| d.file_name.clone());
    } else if m.sticker_message.is_set() || m.lottie_sticker_message.is_set() {
        c.kind = MessageKind::Sticker;
    } else if let Some(l) = m.location_message.as_option() {
        c.kind = MessageKind::Location;
        c.text = l.name.clone().or_else(|| l.address.clone());
    } else if m.live_location_message.is_set() {
        c.kind = MessageKind::Location;
        c.text = Some("Posizione in tempo reale".into());
    } else if let Some(ct) = m.contact_message.as_option() {
        c.kind = MessageKind::Contact;
        c.text = ct.display_name.clone();
    } else if m.contacts_array_message.is_set() {
        c.kind = MessageKind::Contact;
    } else if let Some(p) = m
        .poll_creation_message
        .as_option()
        .or(m.poll_creation_message_v2.as_option())
        .or(m.poll_creation_message_v3.as_option())
    {
        c.kind = MessageKind::Poll;
        c.text = p.name.clone();
    } else {
        c.kind = MessageKind::Other;
    }

    if let Some(ctx) = m.context_info()
        && let Some(stanza_id) = &ctx.stanza_id
        && let Some(quoted) = ctx.quoted_message.as_option()
    {
        c.reply_to_id = Some(stanza_id.clone());
        c.reply_sender = ctx.participant.clone().filter(|p| !p.is_empty());
        let q = content(quoted);
        c.reply_preview = Some(preview_text(q.kind, q.text.as_deref()));
    }
    c
}

/// One line for the chat list and reply bubbles.
pub fn preview_text(kind: MessageKind, text: Option<&str>) -> String {
    let label = match kind {
        MessageKind::Text => return first_line(text.unwrap_or_default()),
        MessageKind::Image => "📷 Foto",
        MessageKind::Video => "🎥 Video",
        MessageKind::Audio => "🎵 Audio",
        MessageKind::Voice => "🎤 Messaggio vocale",
        MessageKind::Document => "📄 Documento",
        MessageKind::Sticker => "Sticker",
        MessageKind::Location => "📍 Posizione",
        MessageKind::Contact => "👤 Contatto",
        MessageKind::Poll => "📊 Sondaggio",
        MessageKind::Other => "Messaggio non supportato",
        MessageKind::System => return text.unwrap_or_default().to_string(),
    };
    match text.map(first_line).filter(|t| !t.is_empty()) {
        Some(t) if kind == MessageKind::Document => format!("📄 {t}"),
        Some(t) => format!("{label} · {t}"),
        None => label.to_string(),
    }
}

fn first_line(text: &str) -> String {
    let line = text.lines().next().unwrap_or_default().trim();
    if line.chars().count() > 120 {
        line.chars().take(120).collect::<String>() + "…"
    } else {
        line.to_string()
    }
}

fn non_empty(b: &Option<Vec<u8>>) -> Option<Vec<u8>> {
    b.clone().filter(|b| !b.is_empty())
}

/// Media details and link preview of a stored message, for display.
/// 0 not forwarded, 1 forwarded, 2 forwarded many times (WhatsApp's
/// threshold is a forwarding score of 5).
pub fn forwarded(message: &wa::Message) -> u8 {
    use whatsapp_rust::wacore::proto_helpers::MessageExt;
    let Some(ctx) = message.get_base_message().context_info() else { return 0 };
    match (ctx.is_forwarded, ctx.forwarding_score) {
        (_, Some(score)) if score >= 5 => 2,
        (Some(true), _) => 1,
        _ => 0,
    }
}

/// Whether the message was sent with disappearing messages on.
pub fn disappearing(message: &wa::Message) -> bool {
    use whatsapp_rust::wacore::proto_helpers::MessageExt;
    message.ephemeral_message.as_option().is_some()
        || message.get_base_message().context_info().and_then(|c| c.expiration).unwrap_or(0) > 0
}

pub fn details(message: &wa::Message) -> (Option<MediaInfo>, Option<LinkPreview>) {
    let m = message.get_base_message();
    let media = if let Some(i) = m.image_message.as_option() {
        Some(MediaInfo {
            thumbnail: non_empty(&i.jpeg_thumbnail),
            width: i.width.unwrap_or(0),
            height: i.height.unwrap_or(0),
            mimetype: i.mimetype.clone(),
            file_size: i.file_length.unwrap_or(0),
            ..Default::default()
        })
    } else if let Some(v) = m.video_message.as_option().or(m.ptv_message.as_option()) {
        Some(MediaInfo {
            thumbnail: non_empty(&v.jpeg_thumbnail),
            width: v.width.unwrap_or(0),
            height: v.height.unwrap_or(0),
            duration_secs: v.seconds.unwrap_or(0),
            mimetype: v.mimetype.clone(),
            file_size: v.file_length.unwrap_or(0),
            is_gif: v.gif_playback == Some(true),
            ..Default::default()
        })
    } else if let Some(a) = m.audio_message.as_option() {
        Some(MediaInfo {
            waveform: non_empty(&a.waveform),
            duration_secs: a.seconds.unwrap_or(0),
            mimetype: a.mimetype.clone(),
            file_size: a.file_length.unwrap_or(0),
            ..Default::default()
        })
    } else if let Some(d) = document(m) {
        Some(MediaInfo {
            thumbnail: non_empty(&d.jpeg_thumbnail),
            mimetype: d.mimetype.clone(),
            file_name: d.file_name.clone(),
            file_size: d.file_length.unwrap_or(0),
            ..Default::default()
        })
    } else { m.sticker_message.as_option().map(|s| MediaInfo {
            thumbnail: non_empty(&s.png_thumbnail),
            width: s.width.unwrap_or(0),
            height: s.height.unwrap_or(0),
            mimetype: s.mimetype.clone(),
            file_size: s.file_length.unwrap_or(0),
            is_animated_sticker: s.is_animated == Some(true),
            ..Default::default()
        }) };
    let link = m
        .extended_text_message
        .as_option()
        .and_then(|e| {
            let url = e.matched_text.clone().filter(|u| !u.is_empty())?;
            Some(LinkPreview {
                url,
                title: e.title.clone().filter(|t| !t.is_empty()),
                description: e.description.clone().filter(|t| !t.is_empty()),
                thumbnail: non_empty(&e.jpeg_thumbnail),
            })
        })
        .or_else(|| {
            // No preview from the sender's phone: a card with just the site.
            // Nothing is fetched from the web.
            let text = m.conversation.as_deref().or(m.extended_text_message.as_option().and_then(|e| e.text.as_deref()))?;
            first_url(text).map(|url| LinkPreview { url, title: None, description: None, thumbnail: None })
        });
    (media, link)
}

/// The first web address in a text, without trailing punctuation.
pub fn first_url(text: &str) -> Option<String> {
    let start = text.find("https://").or_else(|| text.find("http://"))?;
    let rest = &text[start..];
    let end = rest.find(char::is_whitespace).unwrap_or(rest.len());
    let url = rest[..end].trim_end_matches(['.', ',', ';', ':', '!', '?', ')', '"', '\'', '»']);
    (url.len() > "https://".len()).then(|| url.to_string())
}

pub fn document(m: &wa::Message) -> Option<&wa::message::DocumentMessage> {
    m.document_message.as_option().or_else(|| {
        m.document_with_caption_message
            .as_option()
            .and_then(|f| f.message.as_option())
            .and_then(|inner| inner.document_message.as_option())
    })
}

/// The quoted author of a stored message, from its encoded protobuf.
pub fn reply_sender_of(raw: &[u8]) -> Option<String> {
    let m = protobuf_codec::message_decode(raw).ok()?;
    let ctx = m.get_base_message().context_info()?;
    ctx.participant.clone().filter(|p| !p.is_empty())
}

/// The protobuf kept on disk: the innermost message, still marked "view
/// once" when it came in one of the old wrappers that unwrapping drops.
pub fn stored_raw(message: &wa::Message) -> Vec<u8> {
    let base = message.get_base_message();
    if message.is_view_once() && !base.is_view_once() {
        let mut copy = base.clone();
        if let Some(i) = copy.image_message.as_option_mut() {
            i.view_once = Some(true);
        } else if let Some(v) = copy.video_message.as_option_mut() {
            v.view_once = Some(true);
        } else if let Some(a) = copy.audio_message.as_option_mut() {
            a.view_once = Some(true);
        }
        return protobuf_codec::message_to_vec(&copy);
    }
    protobuf_codec::message_to_vec(base)
}

/// The poll's secret, needed to read its (encrypted) votes.
pub fn message_secret(message: &wa::Message) -> Option<Vec<u8>> {
    let mut current = message;
    for _ in 0..4 {
        if let Some(secret) = current.message_context_info.as_option().and_then(|c| c.message_secret.clone())
            && !secret.is_empty() {
                return Some(secret);
            }
        match current.device_sent_message.as_option().and_then(|d| d.message.as_option()) {
            Some(inner) => current = inner,
            None => break,
        }
    }
    None
}

/// Locations, contact cards, poll options and "view once".
pub fn extra(message: &wa::Message) -> Option<MessageExtra> {
    let m = message.get_base_message();
    let mut e = MessageExtra { view_once: m.is_view_once(), ..Default::default() };
    if let Some(l) = m.location_message.as_option() {
        e.latitude = l.degrees_latitude;
        e.longitude = l.degrees_longitude;
        e.place_name = l.name.clone().filter(|s| !s.is_empty());
        e.place_address = l.address.clone().filter(|s| !s.is_empty());
        e.map_thumbnail = non_empty(&l.jpeg_thumbnail);
    } else if let Some(l) = m.live_location_message.as_option() {
        e.latitude = l.degrees_latitude;
        e.longitude = l.degrees_longitude;
        e.map_thumbnail = non_empty(&l.jpeg_thumbnail);
    } else if let Some(c) = m.contact_message.as_option() {
        e.contacts.push(contact_card(c.display_name.as_deref(), c.vcard.as_deref()));
    } else if let Some(a) = m.contacts_array_message.as_option() {
        for c in &a.contacts {
            e.contacts.push(contact_card(c.display_name.as_deref(), c.vcard.as_deref()));
        }
    } else if let Some(p) = m
        .poll_creation_message
        .as_option()
        .or(m.poll_creation_message_v2.as_option())
        .or(m.poll_creation_message_v3.as_option())
    {
        e.poll_options = p.options.iter().filter_map(|o| o.option_name.clone()).collect();
        e.poll_multiple = p.selectable_options_count.unwrap_or(0) != 1;
    } else if !e.view_once {
        return None;
    }
    Some(e)
}

/// Name and phone numbers from a vCard.
fn contact_card(display: Option<&str>, vcard: Option<&str>) -> ContactCard {
    let mut name = display.unwrap_or_default().to_string();
    let mut phones = Vec::new();
    for line in vcard.unwrap_or_default().lines() {
        let line = line.trim();
        let Some((key, value)) = line.split_once(':') else { continue };
        let key = key.to_ascii_uppercase();
        if name.is_empty() && (key == "FN" || key.starts_with("FN;")) {
            name = value.to_string();
        } else if key.starts_with("TEL") || key.contains(".TEL") {
            // "item1.TEL;waid=39333…:+39 333 …"
            if !value.trim().is_empty() {
                phones.push(value.trim().to_string());
            }
        }
    }
    ContactCard { name, phones }
}

#[cfg(test)]
mod tests {
    #[test]
    fn first_urls() {
        assert_eq!(super::first_url("guarda https://example.com/a?b=1."), Some("https://example.com/a?b=1".into()));
        assert_eq!(super::first_url("(http://x.it)"), Some("http://x.it".into()));
        assert_eq!(super::first_url("niente link"), None);
        assert_eq!(super::first_url("https://"), None);
    }

    #[test]
    fn contact_cards_and_locations() {
        let card = contact_card(None, Some("BEGIN:VCARD\nVERSION:3.0\nFN:Mario Rossi\nitem1.TEL;waid=393331234567:+39 333 123 4567\nTEL;TYPE=HOME:06 1234\nEND:VCARD"));
        assert_eq!(card.name, "Mario Rossi");
        assert_eq!(card.phones, vec!["+39 333 123 4567", "06 1234"]);

        let mut m = wa::Message::default();
        let mut l = wa::message::LocationMessage::default();
        l.degrees_latitude = Some(41.9);
        l.degrees_longitude = Some(12.5);
        l.name = Some("Colosseo".into());
        m.location_message = whatsapp_rust::waproto::protobuf::MessageField::some(l);
        let e = extra(&m).unwrap();
        assert_eq!((e.latitude, e.longitude, e.place_name.as_deref()), (Some(41.9), Some(12.5), Some("Colosseo")));
        assert!(!e.view_once);

        let mut img = wa::message::ImageMessage::default();
        img.view_once = Some(true);
        let mut m = wa::Message::default();
        m.image_message = whatsapp_rust::waproto::protobuf::MessageField::some(img);
        assert!(extra(&m).unwrap().view_once);
    }

    use super::*;

    #[test]
    fn hd_copy_is_not_a_second_message() {
        use whatsapp_rust::waproto::protobuf::MessageField;
        let mut img = wa::message::ImageMessage::default();
        img.mimetype = Some("image/jpeg".into());
        let mut inner = wa::Message::default();
        inner.image_message = MessageField::some(img.clone());
        let mut key = wa::MessageKey::default();
        key.id = Some("PARENT".into());
        let mut assoc = wa::MessageAssociation::default();
        assoc.association_type = Some(wa::message_association::AssociationType::HD_IMAGE_DUAL_UPLOAD);
        assoc.parent_message_key = MessageField::some(key);
        let mut ctx = wa::MessageContextInfo::default();
        ctx.message_association = MessageField::some(assoc);
        inner.message_context_info = MessageField::some(ctx);
        let mut fp = wa::message::FutureProofMessage::default();
        fp.message = MessageField::some(inner);
        let mut outer = wa::Message::default();
        outer.associated_child_message = MessageField::some(fp);
        assert_eq!(dual_upload_parent(&outer).as_deref(), Some("PARENT"));
        assert!(matches!(parse(&outer), Parsed::Ignore));

        // The normal photo itself is still a message.
        let mut plain = wa::Message::default();
        plain.image_message = MessageField::some(img);
        assert_eq!(dual_upload_parent(&plain), None);
        assert!(matches!(parse(&plain), Parsed::Content(_)));
    }

    #[test]
    fn plain_text() {
        let p = parse(&wa::Message::text("ciao"));
        assert_eq!(
            p,
            Parsed::Content(Content { kind: MessageKind::Text, text: Some("ciao".into()), ..Default::default() })
        );
    }

    #[test]
    fn reply_keeps_quoted_preview() {
        let quoted = wa::Message::text("domanda?");
        let ctx = whatsapp_rust::wacore::proto_helpers::build_quote_context("ID1", "1@s.whatsapp.net", &quoted);
        let reply = wa::Message::text_with_context("risposta", ctx);
        let Parsed::Content(c) = parse(&reply) else { panic!() };
        assert_eq!(c.text.as_deref(), Some("risposta"));
        assert_eq!(c.reply_to_id.as_deref(), Some("ID1"));
        assert_eq!(c.reply_preview.as_deref(), Some("domanda?"));
    }

    #[test]
    fn previews() {
        assert_eq!(preview_text(MessageKind::Image, None), "📷 Foto");
        assert_eq!(preview_text(MessageKind::Image, Some("mare")), "📷 Foto · mare");
        assert_eq!(preview_text(MessageKind::Document, Some("fattura.pdf")), "📄 fattura.pdf");
        assert_eq!(preview_text(MessageKind::Text, Some("riga 1\nriga 2")), "riga 1");
    }
}
