use std::{
    collections::BTreeMap,
    path::{Component, Path, PathBuf},
};

pub(crate) const MAX_DIRTY_DIRS: usize = 64;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct DirtyDir {
    pub rel: String,
    pub recursive: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct RawEventPath {
    pub path: PathBuf,
    pub is_dir: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum ReplayOutcome {
    Clean,
    Dirty { flags: u32, dirs: Vec<DirtyDir> },
    FullScan(u32),
}

#[derive(Debug, Default)]
pub(crate) struct Cursor {
    pub stream: String,
    pub id: i64,
}

impl Cursor {
    // Missing history (including non-macOS) uses directory stamps and periodic
    // file verification. Never store an event ID sampled *after* a long walk.
    pub fn capture(path: &Path) -> Self {
        #[cfg(target_os = "macos")]
        if let Some(cursor) = mac::capture(path) {
            return cursor;
        }
        let _ = path;
        Self::default()
    }

    pub fn replay_since(&self, path: &Path, stream: &str, id: i64) -> ReplayOutcome {
        if self.stream != stream || self.id < id {
            return ReplayOutcome::FullScan(u32::MAX);
        }
        if self.id == id {
            return ReplayOutcome::Clean;
        }
        #[cfg(target_os = "macos")]
        {
            let Some((flags, overflow, entries)) = mac::replay_paths(path, id, MAX_DIRTY_DIRS * 2) else {
                return ReplayOutcome::FullScan(u32::MAX);
            };
            if flags == 0 && !overflow && entries.is_empty() {
                return ReplayOutcome::Clean;
            }
            if overflow || flags == u32::MAX || entries.is_empty() {
                return ReplayOutcome::FullScan(flags.max(1));
            }
            let canonical = std::fs::canonicalize(path).ok();
            return match classify_dirty_paths(path, canonical.as_deref(), &entries, MAX_DIRTY_DIRS) {
                Some(dirs) => ReplayOutcome::Dirty { flags, dirs },
                None => ReplayOutcome::FullScan(flags),
            };
        }
        #[cfg(not(target_os = "macos"))]
        {
            let _ = path;
            ReplayOutcome::FullScan(u32::MAX)
        }
    }
}

/// 将底层 FSEvents 原始路径归一化为监听根下的相对脏目录集合。
/// 任意越界路径、根变更、非 UTF-8 名称、父目录逃逸或数量超限均返回 `None` 触发全根回退。
pub(crate) fn classify_dirty_paths(
    root: &Path,
    canonical_root: Option<&Path>,
    entries: &[RawEventPath],
    max_dirs: usize,
) -> Option<Vec<DirtyDir>> {
    let mut by_rel: BTreeMap<String, bool> = BTreeMap::new();
    for entry in entries {
        let stripped = entry
            .path
            .strip_prefix(root)
            .ok()
            .or_else(|| canonical_root.and_then(|c| entry.path.strip_prefix(c).ok()))?;
        if !stripped.components().all(|c| matches!(c, Component::Normal(_))) {
            return None;
        }
        if stripped
            .components()
            .any(|c| c.as_os_str().to_str().is_some_and(crate::scanner_probe::should_skip_name))
        {
            continue;
        }
        let rel = stripped.to_str()?.to_owned();
        if rel.is_empty() && entry.is_dir {
            return None;
        }
        by_rel
            .entry(rel.clone())
            .and_modify(|rec| *rec |= entry.is_dir)
            .or_insert(entry.is_dir);
        if entry.is_dir {
            let parent = Path::new(&rel)
                .parent()
                .and_then(Path::to_str)
                .unwrap_or("")
                .to_owned();
            by_rel.entry(parent).or_insert(false);
        }
    }
    let recursive_roots: Vec<String> = by_rel
        .iter()
        .filter_map(|(k, &rec)| (rec && !k.is_empty()).then_some(k.clone()))
        .collect();
    let dirs: Vec<DirtyDir> = by_rel
        .into_iter()
        .filter(|(k, _)| {
            !recursive_roots.iter().any(|anc| {
                k != anc && k.strip_prefix(anc.as_str()).is_some_and(|rest| rest.starts_with('/'))
            })
        })
        .map(|(rel, recursive)| DirtyDir { rel, recursive })
        .collect();
    if dirs.len() > max_dirs {
        return None;
    }
    Some(dirs)
}

#[cfg(target_os = "macos")]
mod mac {
    use super::{Cursor, RawEventPath};
    use std::{
        ffi::{c_char, CStr, CString, OsStr},
        os::unix::ffi::OsStrExt,
        path::{Path, PathBuf},
    };

    const REPLAY_BUF_BYTES: usize = 64 * 1024;

    extern "C" {
        fn potags_event_cursor(path: *const c_char, uuid: *mut c_char) -> u64;
        fn potags_replay_events_paths(
            path: *const c_char,
            after: u64,
            out_flags: *mut u32,
            out_buf: *mut u8,
            out_cap: usize,
            max_entries: usize,
            out_len: *mut usize,
            out_overflow: *mut bool,
        ) -> bool;
    }

    pub fn capture(path: &Path) -> Option<Cursor> {
        let p = CString::new(path.as_os_str().as_bytes()).ok()?;
        let mut uuid = [0 as c_char; 37];
        // SAFETY: p is NUL-terminated and uuid has the 37 bytes required by the C helper.
        let id = unsafe { potags_event_cursor(p.as_ptr(), uuid.as_mut_ptr()) };
        if id == 0 {
            return None;
        }
        let stream = unsafe { CStr::from_ptr(uuid.as_ptr()) }.to_str().ok()?.to_owned();
        Some(Cursor {
            stream,
            id: id.try_into().ok()?,
        })
    }

    pub fn replay_paths(path: &Path, after: i64, max_entries: usize) -> Option<(u32, bool, Vec<RawEventPath>)> {
        let p = CString::new(path.as_os_str().as_bytes()).ok()?;
        let after_u64: u64 = after.try_into().ok()?;
        let mut flags = u32::MAX;
        let mut buf = vec![0u8; REPLAY_BUF_BYTES];
        let mut out_len = 0usize;
        let mut overflow = true;
        // SAFETY: the blocking helper drains all callbacks and only writes up to out_cap bytes.
        let ok = unsafe {
            potags_replay_events_paths(
                p.as_ptr(),
                after_u64,
                &mut flags,
                buf.as_mut_ptr(),
                buf.len(),
                max_entries,
                &mut out_len,
                &mut overflow,
            )
        };
        if !ok {
            return None;
        }
        if overflow {
            return Some((flags, true, Vec::new()));
        }
        let slice = buf.get(..out_len)?;
        let mut pos = 0usize;
        let mut entries = Vec::new();
        while pos < slice.len() {
            let header = slice.get(pos..pos + 5)?;
            let is_dir = header[0] != 0;
            let len = u32::from_ne_bytes([header[1], header[2], header[3], header[4]]) as usize;
            pos += 5;
            let raw = slice.get(pos..pos + len)?;
            pos += len;
            entries.push(RawEventPath {
                path: PathBuf::from(OsStr::from_bytes(raw)),
                is_dir,
            });
        }
        Some((flags, false, entries))
    }
}

#[cfg(target_os = "macos")]
pub fn volume_id(path: &Path) -> Option<String> {
    use std::{
        ffi::{c_char, CStr, CString},
        os::unix::ffi::OsStrExt,
    };
    extern "C" {
        fn potags_volume_id(path: *const c_char, uuid: *mut c_char) -> bool;
    }
    let p = CString::new(path.as_os_str().as_bytes()).ok()?;
    let mut uuid = [0 as c_char; 37];
    // SAFETY: p and uuid live across this synchronous call.
    if !unsafe { potags_volume_id(p.as_ptr(), uuid.as_mut_ptr()) } {
        return None;
    }
    Some(unsafe { CStr::from_ptr(uuid.as_ptr()) }.to_str().ok()?.to_owned())
}

#[cfg(target_os = "macos")]
pub fn volume_fs_info(path: &Path) -> Option<(String, String)> {
    use std::{
        ffi::{c_char, CStr, CString},
        os::unix::ffi::OsStrExt,
    };
    extern "C" {
        fn potags_volume_fs_info(
            path: *const c_char,
            fstype: *mut c_char,
            fstype_len: usize,
            mnt_on: *mut c_char,
            mnt_on_len: usize,
        ) -> bool;
    }
    let p = CString::new(path.as_os_str().as_bytes()).ok()?;
    let mut fstype = [0 as c_char; 32];
    let mut mnt_on = [0 as c_char; 1024];
    // SAFETY: p is NUL-terminated and both output buffers live across the call.
    if !unsafe {
        potags_volume_fs_info(
            p.as_ptr(),
            fstype.as_mut_ptr(),
            fstype.len(),
            mnt_on.as_mut_ptr(),
            mnt_on.len(),
        )
    } {
        return None;
    }
    let fs = unsafe { CStr::from_ptr(fstype.as_ptr()) }.to_str().ok()?.to_ascii_lowercase();
    let mnt = unsafe { CStr::from_ptr(mnt_on.as_ptr()) }.to_str().ok()?.to_owned();
    Some((fs, mnt))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn classify_dirty_paths_coalesces_dedups_and_handles_canonical_prefix() {
        let root = Path::new("/var/folders/tmp/root");
        let canon = Path::new("/private/var/folders/tmp/root");
        let entries = vec![
            RawEventPath {
                path: canon.join("2026/05"),
                is_dir: false,
            },
            RawEventPath {
                path: root.join("2026/05"),
                is_dir: false,
            },
            RawEventPath {
                path: canon.join("2026/06/sub"),
                is_dir: true,
            },
            RawEventPath {
                path: canon.join("2026/06/sub/child"),
                is_dir: false,
            },
            RawEventPath {
                path: canon.join(".git/objects"),
                is_dir: true,
            },
        ];
        let dirs = classify_dirty_paths(root, Some(canon), &entries, 16).expect("bounded");
        assert!(dirs.contains(&DirtyDir { rel: "2026/05".into(), recursive: false }));
        assert!(dirs.contains(&DirtyDir { rel: "2026/06".into(), recursive: false }));
        assert!(dirs.contains(&DirtyDir { rel: "2026/06/sub".into(), recursive: true }));
        assert!(!dirs.iter().any(|d| d.rel == "2026/06/sub/child"));
        assert!(!dirs.iter().any(|d| d.rel.starts_with(".git")));
    }

    #[test]
    fn classify_dirty_paths_falls_back_on_overflow_root_dir_or_outside_path() {
        let root = Path::new("/tmp/root");
        assert!(classify_dirty_paths(
            root,
            None,
            &[RawEventPath { path: root.to_path_buf(), is_dir: true }],
            16
        )
        .is_none());
        assert!(classify_dirty_paths(
            root,
            None,
            &[RawEventPath { path: PathBuf::from("/tmp/other/a"), is_dir: false }],
            16
        )
        .is_none());
        let many: Vec<RawEventPath> = (0..10)
            .map(|i| RawEventPath {
                path: root.join(format!("d{i}")),
                is_dir: false,
            })
            .collect();
        assert!(classify_dirty_paths(root, None, &many, 4).is_none());
        assert!(Cursor::default().replay_since(root, "uuid-x", 1) == ReplayOutcome::FullScan(u32::MAX));
    }
}
