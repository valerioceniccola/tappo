//! Downloaded media, kept on disk only for a while.
//!
//! Files live in `data_dir/media`. The app sets how much room they may take
//! and how long they stay; the oldest-used go first. A file that was evicted
//! is simply downloaded again from WhatsApp when it is shown.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, SystemTime};

pub struct MediaCache {
    dir: PathBuf,
    max_bytes: AtomicU64,
    max_age_secs: AtomicU64,
}

impl MediaCache {
    pub fn new(dir: PathBuf) -> Self {
        let _ = std::fs::create_dir_all(&dir);
        Self {
            dir,
            max_bytes: AtomicU64::new(250 * 1024 * 1024),
            max_age_secs: AtomicU64::new(7 * 24 * 3600),
        }
    }

    pub fn set_policy(&self, max_bytes: u64, max_age_secs: u64) {
        self.max_bytes.store(max_bytes, Ordering::Relaxed);
        self.max_age_secs.store(max_age_secs, Ordering::Relaxed);
    }

    /// Where the file of a message goes: one name per chat and message.
    pub fn path_for(&self, chat_id: &str, message_id: &str, ext: &str) -> PathBuf {
        let name = format!("{}_{}.{}", hash(chat_id), sanitize(message_id), sanitize(ext));
        self.dir.join(name)
    }

    /// The cached file, if present; marks it as just used.
    pub fn lookup(&self, path: &Path) -> Option<PathBuf> {
        if path.is_file() {
            touch(path);
            Some(path.to_path_buf())
        } else {
            None
        }
    }

    pub fn store(&self, path: &Path, bytes: &[u8]) -> std::io::Result<()> {
        let tmp = path.with_extension("part");
        std::fs::write(&tmp, bytes)?;
        std::fs::rename(&tmp, path)?;
        self.evict();
        Ok(())
    }

    fn entries(&self) -> Vec<(PathBuf, u64, SystemTime)> {
        let Ok(dir) = std::fs::read_dir(&self.dir) else { return Vec::new() };
        dir.filter_map(Result::ok)
            .filter_map(|e| {
                let meta = e.metadata().ok()?;
                meta.is_file().then(|| (e.path(), meta.len(), meta.modified().unwrap_or(SystemTime::UNIX_EPOCH)))
            })
            .collect()
    }

    pub fn stats(&self) -> (u64, u32) {
        let entries = self.entries();
        (entries.iter().map(|e| e.1).sum(), entries.len() as u32)
    }

    /// Drops files unused for longer than the retention, then the least
    /// recently used until the cache fits its size.
    pub fn evict(&self) {
        let max_age = Duration::from_secs(self.max_age_secs.load(Ordering::Relaxed));
        let max_bytes = self.max_bytes.load(Ordering::Relaxed);
        let now = SystemTime::now();
        let mut entries: Vec<_> = self
            .entries()
            .into_iter()
            .filter(|(path, _, used)| {
                let stale = now.duration_since(*used).map(|age| age > max_age).unwrap_or(false);
                if stale {
                    let _ = std::fs::remove_file(path);
                }
                !stale
            })
            .collect();
        entries.sort_by_key(|e| e.2);
        let mut total: u64 = entries.iter().map(|e| e.1).sum();
        for (path, size, _) in entries {
            if total <= max_bytes {
                break;
            }
            if std::fs::remove_file(&path).is_ok() {
                total = total.saturating_sub(size);
            }
        }
    }

    pub fn clear(&self) {
        for (path, _, _) in self.entries() {
            let _ = std::fs::remove_file(path);
        }
    }
}

fn touch(path: &Path) {
    if let Ok(f) = std::fs::File::options().append(true).open(path) {
        let _ = f.set_modified(SystemTime::now());
    }
}

fn hash(s: &str) -> String {
    // FNV-1a: stable across runs, unlike the std hasher.
    let mut h: u64 = 0xcbf29ce484222325;
    for b in s.bytes() {
        h ^= b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    format!("{h:016x}")
}

fn sanitize(s: &str) -> String {
    s.chars().map(|c| if c.is_ascii_alphanumeric() || c == '-' { c } else { '_' }).collect()
}

/// File extension for a media type, so Quick Look and AVFoundation know it.
pub fn extension(mimetype: Option<&str>, file_name: Option<&str>) -> String {
    if let Some(ext) = file_name.and_then(|n| Path::new(n).extension()).and_then(|e| e.to_str()) {
        return ext.to_ascii_lowercase();
    }
    let mime = mimetype.unwrap_or_default().split(';').next().unwrap_or_default().trim();
    match mime {
        "image/jpeg" => "jpg",
        "image/png" => "png",
        "image/webp" => "webp",
        "image/gif" => "gif",
        "video/mp4" => "mp4",
        "video/quicktime" => "mov",
        "audio/ogg" => "ogg",
        "audio/mpeg" => "mp3",
        "audio/mp4" | "audio/aac" => "m4a",
        "application/pdf" => "pdf",
        _ => "bin",
    }
    .to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn evicts_oldest_beyond_size() {
        let dir = std::env::temp_dir().join(format!("tappo-media-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let cache = MediaCache::new(dir.clone());
        cache.set_policy(15, 3600);
        let a = cache.path_for("c", "a", "jpg");
        let b = cache.path_for("c", "b", "jpg");
        cache.store(&a, &[0; 10]).unwrap();
        let old = SystemTime::now() - Duration::from_secs(60);
        std::fs::File::options().append(true).open(&a).unwrap().set_modified(old).unwrap();
        cache.store(&b, &[0; 10]).unwrap();
        assert!(!a.exists() && b.exists());
        assert_eq!(cache.stats(), (10, 1));
        cache.set_policy(1000, 1);
        std::fs::File::options().append(true).open(&b).unwrap().set_modified(old).unwrap();
        cache.evict();
        assert_eq!(cache.stats(), (0, 0));
        assert_eq!(extension(Some("image/jpeg"), None), "jpg");
        assert_eq!(extension(None, Some("Fattura.PDF")), "pdf");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
