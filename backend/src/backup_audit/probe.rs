use super::{CopyState, IndexedFile};
use std::{
    collections::HashMap,
    fs,
    io::ErrorKind,
    os::unix::fs::MetadataExt,
    path::{Component, Path, PathBuf},
};

#[cfg(target_os = "macos")]
fn physical_disk(path: &Path) -> Option<u64> {
    use std::{ffi::CString, os::unix::ffi::OsStrExt};
    extern "C" {
        fn potags_physical_disk_id(path: *const std::ffi::c_char) -> u64;
    }
    let path = CString::new(path.as_os_str().as_bytes()).ok()?;
    // SAFETY: the synchronous function only reads this live, NUL-terminated path.
    let disk = unsafe { potags_physical_disk_id(path.as_ptr()) };
    (disk != 0).then_some(disk)
}

#[cfg(not(target_os = "macos"))]
fn physical_disk(_: &Path) -> Option<u64> {
    // st_dev on its own identifies a volume, NOT the underlying medium.
    None
}

#[derive(Default)]
pub(super) struct Probe {
    pub(super) disks: HashMap<u64, Option<u64>>,
    roots: HashMap<PathBuf, Option<PathBuf>>,
}

impl Probe {
    pub(super) fn inspect(&mut self, file: &IndexedFile) -> Result<u64, CopyState> {
        if !file.online {
            return Err(CopyState::Offline);
        }
        if !file.root.is_absolute()
            || !file
                .relative
                .components()
                .all(|c| matches!(c, Component::Normal(_)))
        {
            return Err(CopyState::Unverified);
        }
        let root = self
            .roots
            .entry(file.root.clone())
            .or_insert_with(|| file.root.canonicalize().ok().filter(|p| p.is_dir()))
            .as_ref()
            .ok_or(CopyState::Offline)?;
        let path = root.join(&file.relative);
        let target = path.canonicalize().map_err(|e| {
            if e.kind() == ErrorKind::NotFound && root.is_dir() {
                CopyState::Missing
            } else {
                CopyState::Unverified
            }
        })?;
        if target != path {
            return Err(CopyState::Unverified);
        }
        let meta = fs::metadata(&path).map_err(|_| CopyState::Unverified)?;
        #[cfg(target_os = "macos")]
        {
            use std::{ffi::CString, os::unix::ffi::OsStrExt};
            extern "C" {
                fn potags_is_local_copy_readable(path: *const std::ffi::c_char) -> i32;
            }
            let name =
                CString::new(path.as_os_str().as_bytes()).map_err(|_| CopyState::Unverified)?;
            // SAFETY: synchronous read-only stat/access; never hydrate cloud placeholders.
            if unsafe { potags_is_local_copy_readable(name.as_ptr()) } == 0 {
                return Err(CopyState::Unverified);
            }
        }
        // The scheduler calculated the full BLAKE3. Rely on it only if the
        // indexed file still agrees with that observation, including ctime.
        let verified = chrono::DateTime::parse_from_rfc3339(&file.verified_at)
            .ok()
            .and_then(|t| t.timestamp_nanos_opt())
            .ok_or(CopyState::Unverified)?;
        if !meta.is_file()
            || file.state != "verified"
            || file.size == 0
            || file.size != meta.len()
            || blake3::Hash::from_hex(&file.hash).is_err()
            || i128::from(meta.mtime()) * 1_000_000_000 + i128::from(meta.mtime_nsec())
                != i128::from(file.mtime)
            || i128::from(meta.ctime()) * 1_000_000_000 + i128::from(meta.ctime_nsec())
                > i128::from(verified)
        {
            return Err(CopyState::Unverified);
        }
        // Cache the physical provider lookup, never use dev() as disk identity.
        self.disks
            .entry(meta.dev())
            .or_insert_with(|| physical_disk(&path))
            .ok_or(CopyState::UnknownDevice)
    }
}
