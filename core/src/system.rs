//! Group events shown in the chat as small centered lines ("Marco ha
//! aggiunto Anna"). People are written as `⁅jid⁆` and named when the
//! message is read, so a name learned later still shows up.

use crate::store::Store;

#[derive(Debug, Clone, PartialEq)]
pub enum GroupEvent {
    Create { subject: Option<String> },
    Add { targets: Vec<String> },
    /// Joined by themselves (invite link, request accepted).
    Join { targets: Vec<String> },
    Remove { targets: Vec<String> },
    Leave { targets: Vec<String> },
    Promote { targets: Vec<String> },
    Demote { targets: Vec<String> },
    Subject { subject: String },
    Icon { removed: bool },
    Description,
    ChangeNumber,
}

const OPEN: char = '⁅';
const CLOSE: char = '⁆';

fn person(jid: &str, is_me: &dyn Fn(&str) -> bool) -> String {
    if is_me(jid) { format!("{OPEN}me{CLOSE}") } else { format!("{OPEN}{jid}{CLOSE}") }
}

fn list(targets: &[String], is_me: &dyn Fn(&str) -> bool) -> String {
    let names: Vec<String> = targets.iter().map(|t| person(t, is_me)).collect();
    match names.len() {
        0 => "qualcuno".into(),
        1 => names[0].clone(),
        n => format!("{} e {}", names[..n - 1].join(", "), names[n - 1]),
    }
}

/// The sentence for an event; `actor` is who did it, when known.
pub fn sentence(event: &GroupEvent, actor: Option<&str>, is_me: &dyn Fn(&str) -> bool) -> String {
    let actor = actor.filter(|a| !a.is_empty());
    let mine = actor.is_some_and(is_me);
    let who = actor.map(|a| person(a, is_me));
    let only_me = |t: &[String]| t.len() == 1 && is_me(&t[0]);
    // No one else did it: they joined or left by themselves.
    let by_themselves = |t: &[String]| actor.is_none_or(|a| t.iter().any(|x| x == a));
    let joined = |t: &[String]| {
        if only_me(t) {
            "Ti sei unito al gruppo".to_string()
        } else {
            format!("{} {}", list(t, is_me), if t.len() == 1 { "si è unito" } else { "si sono uniti" })
        }
    };
    let left = |t: &[String]| {
        if only_me(t) {
            "Sei uscito dal gruppo".to_string()
        } else {
            format!("{} {}", list(t, is_me), if t.len() == 1 { "è uscito" } else { "sono usciti" })
        }
    };
    use GroupEvent::*;
    match event {
        Create { subject } => {
            let name = subject.as_ref().map(|s| format!(" “{s}”")).unwrap_or_default();
            match (mine, who) {
                (true, _) => format!("Hai creato il gruppo{name}"),
                (_, Some(w)) => format!("{w} ha creato il gruppo{name}"),
                _ => format!("Gruppo{name} creato"),
            }
        }
        Join { targets } => joined(targets),
        Add { targets } if by_themselves(targets) => joined(targets),
        Add { targets } => match (mine, who) {
            (true, _) => format!("Hai aggiunto {}", list(targets, is_me)),
            (_, Some(w)) if only_me(targets) => format!("{w} ti ha aggiunto"),
            (_, w) => format!("{} ha aggiunto {}", w.unwrap_or_default(), list(targets, is_me)),
        },
        Leave { targets } => left(targets),
        Remove { targets } if by_themselves(targets) => left(targets),
        Remove { targets } => match (mine, who) {
            (true, _) => format!("Hai rimosso {}", list(targets, is_me)),
            (_, Some(w)) if only_me(targets) => format!("{w} ti ha rimosso"),
            (_, w) => format!("{} ha rimosso {}", w.unwrap_or_default(), list(targets, is_me)),
        },
        Promote { targets } if only_me(targets) => "Ora sei amministratore".into(),
        Promote { targets } => {
            let verb = if targets.len() == 1 { "ora è amministratore" } else { "ora sono amministratori" };
            format!("{} {verb}", list(targets, is_me))
        }
        Demote { targets } if only_me(targets) => "Non sei più amministratore".into(),
        Demote { targets } => {
            let verb = if targets.len() == 1 { "non è più amministratore" } else { "non sono più amministratori" };
            format!("{} {verb}", list(targets, is_me))
        }
        Subject { subject } => match (mine, who) {
            (true, _) => format!("Hai cambiato il nome del gruppo in “{subject}”"),
            (_, Some(w)) => format!("{w} ha cambiato il nome del gruppo in “{subject}”"),
            _ => format!("Il nome del gruppo ora è “{subject}”"),
        },
        Icon { removed } => {
            let what = if *removed { "eliminato" } else { "cambiato" };
            match (mine, who) {
                (true, _) => format!("Hai {what} l'immagine del gruppo"),
                (_, Some(w)) => format!("{w} ha {what} l'immagine del gruppo"),
                _ => format!("Immagine del gruppo {}", if *removed { "eliminata" } else { "cambiata" }),
            }
        }
        Description => match (mine, who) {
            (true, _) => "Hai cambiato la descrizione del gruppo".into(),
            (_, Some(w)) => format!("{w} ha cambiato la descrizione del gruppo"),
            _ => "La descrizione del gruppo è cambiata".into(),
        },
        ChangeNumber => match who {
            Some(w) if !mine => format!("{w} ha cambiato numero di telefono"),
            _ => "Hai cambiato numero di telefono".into(),
        },
    }
}

/// From a history-sync stub (`messageStubType` and its parameters).
pub fn from_stub(stub: i32, params: &[String]) -> Option<GroupEvent> {
    let targets = || params.to_vec();
    Some(match stub {
        20 => GroupEvent::Create { subject: params.first().cloned() },
        21 => GroupEvent::Subject { subject: params.first().cloned().unwrap_or_default() },
        22 => GroupEvent::Icon { removed: false },
        24 => GroupEvent::Description,
        27 => GroupEvent::Add { targets: targets() },
        28 => GroupEvent::Remove { targets: targets() },
        29 => GroupEvent::Promote { targets: targets() },
        30 => GroupEvent::Demote { targets: targets() },
        31 | 71 | 140 | 141 => GroupEvent::Join { targets: targets() },
        32 => GroupEvent::Leave { targets: targets() },
        33 => GroupEvent::ChangeNumber,
        _ => return None,
    })
}

impl Store {
    /// Replaces each `⁅jid⁆` with the person's name ("te" for oneself).
    pub fn resolve_people(&self, text: &str) -> String {
        if !text.contains(OPEN) {
            return text.to_string();
        }
        let mut out = String::with_capacity(text.len());
        let mut rest = text;
        while let Some(start) = rest.find(OPEN) {
            out.push_str(&rest[..start]);
            let after = &rest[start + OPEN.len_utf8()..];
            let Some(end) = after.find(CLOSE) else {
                out.push_str(&rest[start..]);
                return out;
            };
            let jid = &after[..end];
            if jid == "me" {
                out.push_str("te");
            } else {
                let canonical = self.canonical(jid);
                let name = self.display_name(&canonical).unwrap_or_else(|| {
                    if canonical.ends_with("@s.whatsapp.net") {
                        crate::store::fallback_title(&canonical)
                    } else {
                        "un partecipante".into()
                    }
                });
                out.push_str(&name);
            }
            rest = &after[end + CLOSE.len_utf8()..];
        }
        out.push_str(rest);
        // A sentence starting with a name in lower case ("un partecipante").
        let mut chars = out.chars();
        match chars.next() {
            Some(c) if c.is_lowercase() => c.to_uppercase().collect::<String>() + chars.as_str(),
            _ => out,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sentences() {
        let me = |j: &str| j == "me@s.whatsapp.net";
        let a = "1@s.whatsapp.net".to_string();
        let b = "2@s.whatsapp.net".to_string();
        let add = GroupEvent::Add { targets: vec![b.clone()] };
        assert_eq!(sentence(&add, Some(&a), &me), "⁅1@s.whatsapp.net⁆ ha aggiunto ⁅2@s.whatsapp.net⁆");
        assert_eq!(sentence(&add, Some("me@s.whatsapp.net"), &me), "Hai aggiunto ⁅2@s.whatsapp.net⁆");
        assert_eq!(sentence(&add, Some(&b), &me), "⁅2@s.whatsapp.net⁆ si è unito");
        let leave = GroupEvent::Remove { targets: vec![a.clone()] };
        assert_eq!(sentence(&leave, Some(&a), &me), "⁅1@s.whatsapp.net⁆ è uscito");
        let two = GroupEvent::Add { targets: vec![a.clone(), "me@s.whatsapp.net".into()] };
        assert_eq!(sentence(&two, Some(&b), &me), "⁅2@s.whatsapp.net⁆ ha aggiunto ⁅1@s.whatsapp.net⁆ e ⁅me⁆");
        assert_eq!(
            sentence(&GroupEvent::Subject { subject: "Calcetto".into() }, Some(&a), &me),
            "⁅1@s.whatsapp.net⁆ ha cambiato il nome del gruppo in “Calcetto”"
        );

        let s = Store::open_in_memory().unwrap();
        s.set_push_name("1@s.whatsapp.net", "Marco").unwrap();
        assert_eq!(s.resolve_people("⁅1@s.whatsapp.net⁆ ha aggiunto ⁅2@s.whatsapp.net⁆ e ⁅me⁆"), "Marco ha aggiunto +2 e te");
        assert_eq!(s.resolve_people("⁅9@lid⁆ è uscito"), "Un partecipante è uscito");
    }
}
