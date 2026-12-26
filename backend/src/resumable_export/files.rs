use super::{
    snapshot::{Part, Snapshot, Source},
    Task,
};
use crate::{engine::uuid, scanner, Engine};
use anyhow::{anyhow, ensure, Result};
use rustix::{
    fs::{mkdirat, openat, renameat, renameat_with, statat, unlinkat, AtFlags, Mode, OFlags, RenameFlags},
    io::Errno,
};
use std::{
    fs::File,
    io::{self, Seek},
    os::unix::fs::MetadataExt,
    path::{Component, Path},
};

pub(super) struct Destination {
    pub path: String,
    pub identity: String,
    dir: File,
}

const DIR: OFlags = OFlags::DIRECTORY
    .union(OFlags::NOFOLLOW)
    .union(OFlags::CLOEXEC);
const INPUT: OFlags = OFlags::RDONLY
    .union(OFlags::NOFOLLOW)
    .union(OFlags::CLOEXEC)
    .union(OFlags::NONBLOCK);

fn leaf(name: &str) -> bool {
    Path::new(name).file_name().is_some_and(|v| v == name)
}

impl Destination {
    pub fn open(raw: &str) -> Result<Self> {
        ensure!(Path::new(raw).is_absolute(), "INVALID_PARAMS");
        let path = Path::new(raw)
            .canonicalize()
            .map_err(|_| anyhow!("请选择已连接的导出文件夹"))?;
        let dir: File = rustix::fs::open(&path, DIR, Mode::empty())?.into();
        let meta = dir.metadata()?;
        let identity = format!("{}:{}", meta.dev(), meta.ino());
        Ok(Self {
            path: path
                .into_os_string()
                .into_string()
                .map_err(|_| anyhow!("INVALID_PARAMS"))?,
            identity,
            dir,
        })
    }

    pub fn check_roots(&self, engine: &Engine) -> Result<()> {
        let roots = {
            let db = engine.db_lock();
            let mut stmt = db.conn.prepare("SELECT abs_path FROM watch_roots")?;
            let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
            rows.collect::<rusqlite::Result<Vec<_>>>()?
        };
        for root in roots {
            let original = Path::new(&root);
            let target = Path::new(&self.path);
            ensure!(
                !target.starts_with(original)
                    && !original.canonicalize().is_ok_and(|p| target.starts_with(p)),
                "请选择原片目录以外的文件夹"
            );
        }
        Ok(())
    }

    pub fn publish(
        &self,
        engine: &Engine,
        task: &Task,
        id: &str,
        mut snapshot: Snapshot,
    ) -> Result<&'static str> {
        ensure!(
            leaf(&snapshot.folder) && snapshot.parts.iter().all(|p| leaf(&p.name)),
            "INVALID_PARAMS"
        );
        let sources = snapshot.resolve(&engine.db_lock().conn, &task.library_id, id);
        let Ok(candidates) = sources else {
            return Ok("changed");
        };

        // If we crashed after the atomic rename but before committing 'done',
        // the journal contains the full BLAKE3 of every component. Never trust
        // just a filename, or adopt an unrelated file with the same size.
        let existing = match openat(&self.dir, &snapshot.folder, DIR, Mode::empty()) {
            Ok(d) => Some(File::from(d)),
            Err(Errno::NOENT) => None,
            Err(_) => return Ok("conflict"),
        };
        let mut stage = if existing.is_none() {
            Some(Stage::new(&self.dir)?)
        } else {
            None
        };
        for (part, choices) in snapshot.parts.iter_mut().zip(candidates) {
            if let Some(ref dir) = existing {
                let Ok(mut output) = open_regular(dir, &part.name) else {
                    return Ok("conflict");
                };
                let hash = digest(&mut output)?;
                if let Some(expected) = &part.hash {
                    if hash != *expected {
                        return Ok("conflict");
                    }
                } else {
                    let mut source = match verified_source(part, &choices) {
                        Ok(f) => f,
                        Err(reason) => return Ok(reason),
                    };
                    if hash != digest(&mut source)? {
                        return Ok("conflict");
                    }
                }
            } else if let Some(ref mut stage) = stage {
                let mut source = match verified_source(part, &choices) {
                    Ok(f) => f,
                    Err(reason) => return Ok(reason),
                };
                let before = source.metadata()?;
                let mut output = stage.create(&part.name)?;
                let written = io::copy(&mut source, &mut output)?;
                output.sync_all()?;
                let actual = digest(&mut output)?;
                if written != part.size
                    || scanner::mtime_ns(&before) != scanner::mtime_ns(&source.metadata()?)
                    || part.hash.as_ref().is_some_and(|h| *h != actual)
                {
                    return Ok("changed");
                }
                part.hash = Some(actual);
            }
        }
        if let Some(stage) = stage {
            // Recheck privacy and group membership immediately before publishing.
            // The digest checkpoint must commit *before* exposing any filenames.
            let db = engine.db_lock();
            if snapshot.resolve(&db.conn, &task.library_id, id).is_err() {
                return Ok("changed");
            }
            let updated = db.conn.execute(
                "UPDATE resumable_export_items SET snapshot_json=?1 WHERE export_id=?2 AND asset_id=?3",
                rusqlite::params![serde_json::to_string(&snapshot)?, task.export_id, id],
            )?;
            ensure!(updated == 1, "INVALID_PARAMS");
            match stage.commit(&snapshot.folder) {
                Ok(()) => (),
                Err(Errno::EXIST) => return Ok("conflict"),
                Err(e) => return Err(e.into()),
            }
        }
        Ok("done")
    }
}

fn open_regular(dir: &File, name: &str) -> rustix::io::Result<File> {
    let f: File = openat(dir, name, INPUT, Mode::empty())?.into();
    if !f.metadata().is_ok_and(|m| m.is_file()) {
        return Err(Errno::INVAL);
    }
    Ok(f)
}

// Resolve each component beneath the indexed root. Do not follow symlinked
// subdirectories, FIFOs, or imported "../" paths to data outside that root.
fn open_source(source: &Source) -> rustix::io::Result<File> {
    if !Path::new(&source.root).is_absolute() {
        return Err(Errno::INVAL);
    }
    let mut dir: File = rustix::fs::open(&source.root, DIR, Mode::empty())?.into();
    let mut components = Path::new(&source.relative).components().peekable();
    while let Some(component) = components.next() {
        let Component::Normal(name) = component else {
            return Err(Errno::INVAL);
        };
        if components.peek().is_none() {
            return open_regular(&dir, name.to_str().ok_or(Errno::INVAL)?);
        }
        dir = openat(&dir, name, DIR, Mode::empty())?.into();
    }
    Err(Errno::INVAL)
}

fn verified_source(part: &mut Part, choices: &[Source]) -> std::result::Result<File, &'static str> {
    let mut reason = "offline";
    for source in choices {
        let mut input = match open_source(source) {
            Ok(file) => file,
            Err(Errno::NOENT) => continue,
            Err(Errno::LOOP | Errno::INVAL | Errno::NOTDIR) => {
                reason = "changed";
                continue;
            }
            Err(_) => {
                reason = "failed";
                continue;
            }
        };
        let meta = input.metadata().map_err(|_| "failed")?;
        let expected = part.hash.as_ref().or(source.hash.as_ref());
        if meta.len() != part.size
            || (part.hash.is_none()
                && (scanner::mtime_ns(&meta) != source.mtime
                    || !part.mtimes.contains(&source.mtime)))
            || scanner::quick_hash_file(&mut input, part.size)
                .map_err(|_| "failed")?
                .0
                != part.quick
        {
            reason = "changed";
            continue;
        }
        if let Some(hash) = expected {
            if digest(&mut input).map_err(|_| "failed")? != *hash {
                reason = "changed";
                continue;
            }
            part.hash = Some(hash.clone());
        }
        input.rewind().map_err(|_| "failed")?;
        return Ok(input);
    }
    Err(reason)
}

fn digest(file: &mut File) -> io::Result<String> {
    file.rewind()?;
    let mut hasher = blake3::Hasher::new();
    hasher.update_reader(file)?;
    Ok(hasher.finalize().to_hex().to_string())
}

// A private directory on the destination volume gives Live Photo, RAW+JPEG
// and XMP a single visibility boundary. No copy / overwrite fallback on a
// filesystem that lacks atomic, exclusive directory rename.
struct Stage<'a> {
    target: &'a File,
    dir: File,
    name: String,
    files: Vec<String>,
    published: bool,
}

impl<'a> Stage<'a> {
    fn new(target: &'a File) -> Result<Self> {
        let name = format!(".potags-{}.partial", uuid());
        mkdirat(target, &name, Mode::RWXU)?;
        let dir = openat(target, &name, DIR, Mode::empty())?.into();
        Ok(Self {
            target,
            dir,
            name,
            files: vec![],
            published: false,
        })
    }

    fn create(&mut self, name: &str) -> Result<File> {
        let file = openat(
            &self.dir,
            name,
            OFlags::CREATE | OFlags::EXCL | OFlags::RDWR | OFlags::CLOEXEC,
            Mode::RUSR | Mode::WUSR,
        )?;
        self.files.push(name.to_owned());
        Ok(file.into())
    }

    fn commit(mut self, folder: &str) -> rustix::io::Result<()> {
        match renameat_with(
            self.target,
            &self.name,
            self.target,
            folder,
            RenameFlags::NOREPLACE,
        ) {
            Ok(()) => {}
            // ExFAT/FAT32/SMB 等文件系统不支持 RENAME_EXCL，退化为存在性检查后原子 rename
            Err(e) if e == Errno::NOTSUP || e == Errno::OPNOTSUPP => {
                match statat(self.target, folder, AtFlags::SYMLINK_NOFOLLOW) {
                    Ok(_) => return Err(Errno::EXIST),
                    Err(Errno::NOENT) => renameat(self.target, &self.name, self.target, folder)?,
                    Err(se) => return Err(se),
                }
            }
            Err(e) => return Err(e),
        }
        self.published = true;
        Ok(())
    }
}

impl Drop for Stage<'_> {
    fn drop(&mut self) {
        if self.published {
            return;
        }
        for name in &self.files {
            let _ = unlinkat(&self.dir, name, AtFlags::empty());
        }
        let _ = unlinkat(self.target, &self.name, AtFlags::REMOVEDIR);
    }
}
