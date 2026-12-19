use std::path::Path;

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

    pub fn changes_since(&self, path: &Path, stream: &str, id: i64) -> u32 {
        if self.stream != stream || self.id < id {
            return u32::MAX;
        }
        if self.id == id {
            return 0;
        }
        #[cfg(target_os = "macos")]
        return mac::replay(path, id).unwrap_or(u32::MAX);
        #[cfg(not(target_os = "macos"))]
        {
            let _ = path;
            u32::MAX
        }
    }
}

#[cfg(target_os = "macos")]
mod mac {
    use super::Cursor;
    use std::{
        ffi::{c_char, CStr, CString},
        os::unix::ffi::OsStrExt,
        path::Path,
    };

    extern "C" {
        fn potags_event_cursor(path: *const c_char, uuid: *mut c_char) -> u64;
        fn potags_replay_events(path: *const c_char, after: u64) -> u32;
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

    pub fn replay(path: &Path, after: i64) -> Option<u32> {
        let p = CString::new(path.as_os_str().as_bytes()).ok()?;
        // SAFETY: the blocking helper drains all callbacks before returning.
        Some(unsafe { potags_replay_events(p.as_ptr(), after.try_into().ok()?) })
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
