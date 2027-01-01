//! What a shelf of albums needs to know before it rewrites anything: the drive, the files, who is holding them.
//! (grew out of three scripts; split it some day)
#![allow(unsafe_code)]

use std::ffi::CString;
use std::io;
use std::mem::MaybeUninit;
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};

// `statfs` has no safe wrapper that reports the filesystem magic, so the call
// is made directly.


/// `statfs` magic numbers for the filesystems we have an opinion about.
pub mod magic {
    /// btrfs.
    pub const BTRFS: i64 = 0x9123_683E;
    /// bcachefs.
    pub const BCACHEFS: i64 = 0xca45_1a4e;
    /// ext2/3/4.
    pub const EXT4: i64 = 0xEF53;
    /// XFS.
    pub const XFS: i64 = 0x5846_5342;
    /// F2FS.
    pub const F2FS: i64 = 0xF2F5_2010;
    /// ZFS (the Linux port's fake magic).
    pub const ZFS: i64 = 0x2fc1_2fc1;
    /// tmpfs.
    pub const TMPFS: i64 = 0x0102_1994;
    /// overlayfs.
    pub const OVERLAYFS: i64 = 0x794c_7630;
    /// Any FUSE filesystem.
    pub const FUSE: i64 = 0x6573_5546;
    /// NFS.
    pub const NFS: i64 = 0x6969;
    /// SMB1/CIFS.
    pub const CIFS: i64 = 0xFF53_4D42;
    /// SMB2+.
    pub const SMB2: i64 = 0xFE53_4D42;
    /// SquashFS.
    pub const SQUASHFS: i64 = 0x7371_7368;
    /// EROFS.
    pub const EROFS: i64 = 0xE0F5_E1E2;
    /// exFAT.
    pub const EXFAT: i64 = 0x2011_BAB0;
    /// VFAT.
    pub const MSDOS: i64 = 0x4d44;
    /// NTFS via the in-kernel ntfs3 driver.
    pub const NTFS3: i64 = 0x7366_744e;
}

/// One line of `/proc/self/mountinfo`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MountLine {
    /// Where it is mounted.
    pub mountpoint: PathBuf,
    /// Filesystem type, e.g. `btrfs`.
    pub fstype: String,
    /// Backing device or source, e.g. `/dev/nvme0n1p2`.
    pub source: String,
    /// Per-mount options (the ones before the ` - ` separator).
    pub options: Vec<String>,
    /// Per-superblock options (after the fstype), where `compress=zstd:1`
    /// lives.
    pub super_options: Vec<String>,
}

impl MountLine {
    /// Whether the mount or its superblock is read-only.
    ///
    /// A filesystem that flipped read-only after an error shows `rw` on the
    /// mount and `ro` on the superblock.
    pub fn read_only(&self) -> bool {
        self.options
            .iter()
            .chain(self.super_options.iter())
            .any(|o| o == "ro")
    }
}

/// What we know about the filesystem holding a directory.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Volume {
    /// Filesystem type name.
    pub fstype: String,
    /// `statfs` magic, for cross-checking and for types not in mountinfo.
    pub magic: i64,
    /// The mount point this path belongs to.
    pub mountpoint: PathBuf,
    /// Backing device or source.
    pub source: String,
    /// Mount and superblock options, concatenated.
    pub options: Vec<String>,
    /// Whether the mount is read-only.
    pub read_only: bool,
}

/// The mount source of the FUSE mount that serves a pack-tier album.
pub const LAYER_SOURCE: &str = "shelf-layer";

// `getuid` is the only unsafe call here, used to skip other users' processes.


/// A process, reduced to the paths that tell us whether it is using a album.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Task {
    /// Process id.
    pub pid: i32,
    /// `comm`, for the message shown to the user.
    pub name: String,
    /// The executable.
    pub exe: Option<PathBuf>,
    /// The working directory.
    pub cwd: Option<PathBuf>,
    /// The process's root, which is not `/` inside a container such as
    /// the sandbox.
    pub root: Option<PathBuf>,
    /// Open files, best effort.
    pub open_files: Vec<PathBuf>,
    /// Files mapped with execute permission, best effort. A the runtime album's
    /// executable shows up here while the process itself is the runtime's.
    pub exec_maps: Vec<PathBuf>,
}

impl Task {
    /// Whether any of this process's paths is inside `dir`.
    ///
    /// Some programs run inside the sandbox, whose mount namespace
    /// gives paths relative to its own root, so the directory is also tried
    /// with that root stripped.
    pub fn uses_dir(&self, dir: &Path) -> bool {
        self.any_inside(
            self.exe
                .iter()
                .chain(self.cwd.iter())
                .chain(self.open_files.iter()),
            dir,
        )
    }

    /// Whether this process is executing code from `dir`: its executable or
    /// a mapped executable file is inside it. A shell with its working
    /// directory there, or a catalogue reading the files, does not qualify.
    pub fn runs_from(&self, dir: &Path) -> bool {
        self.any_inside(self.exe.iter().chain(self.exec_maps.iter()), dir)
    }

    fn any_inside<'a>(&self, paths: impl Iterator<Item = &'a PathBuf>, dir: &Path) -> bool {
        for p in paths {
            if p.starts_with(dir) {
                return true;
            }
            if let Some(root) = &self.root
                && root != Path::new("/")
                && let Ok(rel) = p.strip_prefix(root)
                && Path::new("/").join(rel).starts_with(dir)
            {
                return true;
            }
        }
        false
    }
}

impl Volume {
    /// Whether this is the FUSE mount of a `shelf-layer` album, which sits
    /// over the album's own folder and says nothing about the drive below it.
    pub fn is_layer(&self) -> bool {
        self.magic == magic::FUSE && self.source == LAYER_SOURCE
    }

    /// The mount's transparent-compression setting, if any.
    ///
    /// Returns the algorithm and its level, e.g. `compress=zstd:1` →
    /// `("zstd", Some(1))`. Both `compress=` and `compress-force=` count.
    /// This matters for estimates: on such a mount the files are *already*
    /// compressed at that level, so the gain from recompressing is smaller
    /// than the raw ratio suggests.
    pub fn packed_by_mount(&self) -> Option<(String, Option<i32>)> {
        self.options.iter().find_map(|opt| {
            let value = opt
                .strip_prefix("compress-force=")
                .or_else(|| opt.strip_prefix("compress="))?;
            let (algo, level) = match value.split_once(':') {
                Some((a, l)) => (a, l.parse().ok()),
                None => (value, None),
            };
            Some((algo.to_owned(), level))
        })
    }
}

/// Which compression backend handles a directory.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Method {
    /// btrfs, via the defrag ioctl.
    Btrfs,
    /// bcachefs, via per-file options.
    Bcachefs,
    /// A shelf pack store plus a FUSE mount.
    Pack,
}

impl Method {
    /// The name shown in the UI.
    pub fn label(self) -> &'static str {
        match self {
            Self::Btrfs => "btrfs",
            Self::Bcachefs => "bcachefs",
            Self::Pack => "pack",
        }
    }
}

/// How a filesystem can be compressed, if at all.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Plan {
    /// The filesystem compresses files itself; nothing has to be mounted.
    Native(Method),
    /// Needs the pack store and a FUSE mount.
    Pack,
    /// Not supported, with a reason to show the user.
    Unsupported(&'static str),
}

/// A structural hint, separate from whether content actually compresses.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Format {
    /// No recognized header.
    #[default]
    Unknown,
    /// Uncompressed pixel data.
    RawTexture,
    /// Uncompressed audio samples.
    RawMedia,
    /// GPU block-compressed texture data, such as BC1 to BC7 or ASTC.
    BlockTexture,
    /// A ZIP whose first entry is stored, neither compressed nor encrypted.
    StoredArchive,
    /// The payload is already compressed or encoded by its own format.
    Encoded,
    /// A container whose members may be raw or already encoded.
    MixedContainer,
    /// A PE or ELF binary.
    Executable,
    /// A recognized magic followed by a header too short or inconsistent to read.
    Malformed,
}

impl Format {
    /// Encoded payloads get fewer distributed samples, never an automatic skip.
    pub fn sample_is_enough(self) -> bool {
        matches!(self, Self::Encoded | Self::BlockTexture)
    }
}

impl Plan {
    /// The backend this tier selects, if it is supported at all.
    pub fn backend(&self) -> Option<Method> {
        match self {
            Self::Native(kind) => Some(*kind),
            Self::Pack => Some(Method::Pack),
            Self::Unsupported(_) => None,
        }
    }
}

/// Decides the tier for a filesystem.
///
/// Reasons are written for the Drives page, so they say what the user can do
/// about it where there is something to do.
pub fn plan_for(fs: &Volume) -> Plan {
    if fs.read_only {
        return Plan::Unsupported("mounted read-only");
    }
    match fs.fstype.as_str() {
        "btrfs" => Plan::Native(Method::Btrfs),
        "bcachefs" => Plan::Native(Method::Bcachefs),
        "ext2" | "ext3" | "ext4" | "xfs" | "f2fs" => Plan::Pack,
        // ZFS compresses per dataset and setting it needs root, so the pack
        // store is the only thing we can do unprivileged.
        "zfs" => Plan::Pack,
        "tmpfs" => Plan::Unsupported("RAM-backed: compressing it saves nothing"),
        "overlay" => Plan::Unsupported("stacked filesystem"),
        "fuse" | "fuseblk" => {
            Plan::Unsupported("already a FUSE filesystem (e.g. ntfs-3g); stacking is unsafe")
        }
        "nfs" | "nfs4" | "cifs" | "smb3" | "smbfs" => {
            Plan::Unsupported("network filesystem: too slow and unsafe to lock")
        }
        "squashfs" | "erofs" | "iso9660" => Plan::Unsupported("read-only image"),
        "exfat" | "vfat" | "msdos" => Plan::Unsupported("no POSIX permissions or symlinks"),
        "ntfs3" | "ntfs" => Plan::Unsupported("NTFS: case-insensitive, no POSIX permissions"),
        _ => Plan::Unsupported("unrecognised filesystem"),
    }
}

/// Reads and parses `/proc/self/mountinfo`.
pub fn mounts() -> io::Result<Vec<MountLine>> {
    // One mount point that is not UTF-8, which any user's FUSE mount can
    // supply, must not make every other mount unreadable.
    let bytes = std::fs::read("/proc/self/mountinfo")?;
    Ok(parse_mountinfo(&String::from_utf8_lossy(&bytes)))
}

/// Parses the contents of a `mountinfo` file.
///
/// Malformed lines are skipped rather than failing the scan.
pub fn parse_mountinfo(text: &str) -> Vec<MountLine> {
    text.lines().filter_map(parse_mountinfo_line).collect()
}

fn parse_mountinfo_line(line: &str) -> Option<MountLine> {
    // 36 35 98:0 /mnt1 /mnt2 rw,noatime - ext4 /dev/sda1 rw,errors=continue
    let (before, after) = line.split_once(" - ")?;
    let mut fields = before.split(' ');
    let mountpoint = fields.nth(4).map(unescape_octal)?;
    let options = fields
        .next()
        .map(|o| o.split(',').map(str::to_owned).collect())
        .unwrap_or_default();
    let mut rest = after.split(' ');
    let fstype = rest.next()?.to_owned();
    let source = rest.next().map(unescape_octal).unwrap_or_default();
    let super_options: Vec<String> = rest
        .next()
        .map(|o| o.split(',').map(str::to_owned).collect())
        .unwrap_or_default();
    Some(MountLine {
        mountpoint: PathBuf::from(mountpoint),
        fstype,
        source,
        options,
        super_options,
    })
}

/// Where process information comes from.
///
/// Tests use a fake so busy detection can be exercised without real
/// processes.
pub trait TaskSource {
    /// Every process this source can see.
    fn processes(&self) -> Vec<Task>;

    /// [`processes`](Self::processes) plus whether the list can be trusted.
    fn scan(&self) -> Scan {
        Scan {
            processes: self.processes(),
            readable: true,
        }
    }
}

/// A process list and whether it says anything about what is running.
#[derive(Debug, Clone, Default)]
pub struct Scan {
    /// The processes found.
    pub processes: Vec<Task>,
    /// False when `/proc` could not be listed, or when other processes of this
    /// user exist and none of their links could be read.
    pub readable: bool,
}

/// What a scan concluded about a directory.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Holder {
    /// Nothing is using it.
    Free,
    /// This process is, described for the user.
    InUse(String),
    /// The scan could not see processes, so "free" would be a guess.
    Unknown,
}

impl Holder {
    /// The reason to stay paused, or `None` when work may continue.
    ///
    /// `Unknown` pauses, because a caller that treated it as free would
    /// rewrite a running album's files.
    pub fn blocking(&self) -> Option<String> {
        match self {
            Self::Free => None,
            Self::InUse(who) => Some(who.clone()),
            Self::Unknown => Some("process information is unavailable".to_owned()),
        }
    }
}

/// Reads processes from a `/proc` mount.
#[derive(Debug, Clone)]
pub struct ProcTree {
    root: PathBuf,
    /// Only processes with this uid are sniffed; others' `fd` entries are
    /// unreadable anyway.
    uid: u32,
    /// Whether to read `maps`, which costs a read per process.
    maps: bool,
}

/// Undoes mountinfo's octal escaping of space, tab, newline and backslash.
fn unescape_octal(s: &str) -> String {
    if !s.contains('\\') {
        return s.to_owned();
    }
    let mut out = String::with_capacity(s.len());
    let mut chars = s.chars();
    while let Some(c) = chars.next() {
        if c != '\\' {
            out.push(c);
            continue;
        }
        let digits: String = chars.clone().take(3).collect();
        match u32::from_str_radix(&digits, 8)
            .ok()
            .and_then(char::from_u32)
        {
            Some(decoded) if digits.len() == 3 => {
                out.push(decoded);
                let _ = chars.nth(2);
            }
            _ => out.push('\\'),
        }
    }
    out
}

/// Probes the drive under `path`, looking through `shelf-layer` mounts.
///
/// A pack-tier album is a FUSE mount on the album's folder. The tier, free
/// space and mount options of that folder are those of the drive it sits on,
/// so a pack mount is replaced by a probe of its parent folder.
pub fn probe_below(path: &Path) -> io::Result<Volume> {
    underlying_with(path, &probe)
}

fn underlying_with(path: &Path, probe: &dyn Fn(&Path) -> io::Result<Volume>) -> io::Result<Volume> {
    let mut fs = probe(path)?;
    while fs.is_layer() {
        let parent = fs
            .mountpoint
            .parent()
            .ok_or_else(|| io::Error::other("a pack mount has no parent folder"))?
            .to_path_buf();
        fs = probe(&parent)?;
    }
    Ok(fs)
}

/// The type name `mountinfo` uses, folded to what `statfs` can tell apart.
fn fs_kind_of(name: &str) -> &str {
    match name {
        "ext2" | "ext3" | "ext4" => "ext4",
        "fuse" | "fuseblk" => "fuse",
        n if n.starts_with("fuse.") => "fuse",
        "nfs" | "nfs4" => "nfs",
        "cifs" | "smb3" | "smbfs" => "cifs",
        "vfat" | "msdos" => "vfat",
        "ntfs" | "ntfs3" => "ntfs3",
        "devtmpfs" => "tmpfs",
        other => other,
    }
}

/// The recognized kind_of, suitable for explanations and future parsers.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Kind {
    #[default]
    Unknown,
    Dds,
    Zip,
    SevenZip,
    Rar,
    Gzip,
    Xz,
    Zstandard,
    Bzip2,
    Lz4,
    Cab,
    Wim,
    Squashfs,
    Psarc,
    CriCpk,
    Unity,
    UnrealIoStore,
    ValveVpk,
    Wad,
    Bethesda,
    Godot,
    BlizzardBlte,
    CriUsm,
    FmodFsb,
    XactWaveBank,
    Pe,
    Elf,
    Riff,
    Wav,
    Avi,
    Webp,
    Png,
    Jpeg,
    Ogg,
    Flac,
    Mp3,
    Bink,
    Mp4,
    Webm,
    Ktx,
    Astc,
    Pvr,
}

impl Kind {
    /// Stable name used in diagnostics and measurement records.
    pub fn label(self) -> &'static str {
        match self {
            Self::Unknown => "unknown data",
            Self::Dds => "DDS texture",
            Self::Zip => "ZIP/PK3/PK4 archive",
            Self::SevenZip => "7z archive",
            Self::Rar => "RAR archive",
            Self::Gzip => "gzip stream",
            Self::Xz => "xz stream",
            Self::Zstandard => "zstd stream",
            Self::Bzip2 => "bzip2 stream",
            Self::Lz4 => "LZ4 stream",
            Self::Cab => "Microsoft Cabinet archive",
            Self::Wim => "Windows Imaging archive",
            Self::Squashfs => "SquashFS image",
            Self::Psarc => "PlayStation archive",
            Self::CriCpk => "CRI CPK archive",
            Self::Unity => "Unity bundle",
            Self::UnrealIoStore => "Unreal IoStore",
            Self::ValveVpk => "Valve VPK",
            Self::Wad => "WAD archive",
            Self::Bethesda => "Bethesda archive",
            Self::Godot => "Godot package",
            Self::BlizzardBlte => "Blizzard BLTE data",
            Self::CriUsm => "CRI USM video",
            Self::FmodFsb => "FMOD sound bank",
            Self::XactWaveBank => "XACT wave bank",
            Self::Pe => "Windows executable",
            Self::Elf => "ELF executable",
            Self::Riff => "RIFF container",
            Self::Wav => "WAVE audio",
            Self::Avi => "AVI media",
            Self::Webp => "WebP image",
            Self::Png => "PNG image",
            Self::Jpeg => "JPEG image",
            Self::Ogg => "Ogg media",
            Self::Flac => "FLAC audio",
            Self::Mp3 => "MP3 audio",
            Self::Bink => "Bink video",
            Self::Mp4 => "MP4 media",
            Self::Webm => "WebM media",
            Self::Ktx => "KTX texture",
            Self::Astc => "ASTC texture",
            Self::Pvr => "PowerVR texture",
        }
    }
}

/// What the visible header says about payload access.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum Protection {
    #[default]
    None,
    /// The first ZIP entry has its encryption flag set.
    EncryptedMember,
    /// The payload is compressed or encoded by its own format.
    EncodedPayload,
}

/// Bounded evidence returned by the registry.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Finding {
    pub format: Format,
    pub kind_of: Kind,
    pub protection: Protection,
    /// First payload offset when the header provides one without allocation.
    pub member_offset: Option<u32>,
}

impl Finding {
    /// Evidence with no protection and no member offset.
    fn new(format: Format, kind_of: Kind) -> Self {
        Self {
            format,
            kind_of,
            protection: Protection::None,
            member_offset: None,
        }
    }

    /// Evidence for a format whose payload is already encoded.
    fn encoded(kind_of: Kind) -> Self {
        Self {
            format: Format::Encoded,
            kind_of,
            protection: Protection::EncodedPayload,
            member_offset: None,
        }
    }
}

impl Default for ProcTree {
    fn default() -> Self {
        Self::new()
    }
}

impl ProcTree {
    /// Reads the real `/proc` for the current user's processes.
    pub fn new() -> Self {
        // SAFETY: getuid() takes no arguments and cannot fail.
        let uid = unsafe { getuid() };
        Self {
            root: PathBuf::from("/proc"),
            uid,
            maps: false,
        }
    }

    /// Also reads each process's executable mappings into
    /// [`Task::exec_maps`], which [`opened_from`] needs.
    #[must_use]
    pub fn with_maps(self) -> Self {
        Self { maps: true, ..self }
    }

    /// Reads a different `/proc`-shaped tree, for tests.
    pub fn with_root(root: impl Into<PathBuf>, uid: u32) -> Self {
        Self {
            root: root.into(),
            uid,
            maps: false,
        }
    }

    fn read_one(&self, dir: &Path, pid: i32) -> Option<Task> {
        use std::os::unix::fs::MetadataExt;
        let meta = std::fs::metadata(dir).ok()?;
        if meta.uid() != self.uid {
            return None;
        }
        let name = std::fs::read_to_string(dir.join("comm"))
            .unwrap_or_default()
            .trim()
            .to_owned();
        let open_files = std::fs::read_dir(dir.join("fd"))
            .map(|entries| {
                entries
                    .flatten()
                    .filter_map(|e| std::fs::read_link(e.path()).ok())
                    // Sockets and pipes come back as "socket:[12345]", which
                    // is not a path and never matches a album directory.
                    .filter(|p| p.is_absolute())
                    .collect()
            })
            .unwrap_or_default();
        Some(Task {
            pid,
            name,
            exe: std::fs::read_link(dir.join("exe")).ok(),
            cwd: std::fs::read_link(dir.join("cwd")).ok(),
            root: std::fs::read_link(dir.join("root")).ok(),
            open_files,
            exec_maps: if self.maps {
                exec_maps(&dir.join("maps"))
            } else {
                Vec::new()
            },
        })
    }
}

/// The mount that holds `path`: the longest mount point above it whose type
/// agrees with the `statfs` magic, when the magic is one we know.
///
/// A mount hidden by a later mount over its parent matches by prefix but is
/// not the filesystem `statfs` reported.
fn select_mount<'a>(mounts: &'a [MountLine], path: &Path, magic: i64) -> Option<&'a MountLine> {
    let expected = fstype_from_magic(magic).map(fs_kind_of);
    mounts
        .iter()
        .filter(|m| path.starts_with(&m.mountpoint))
        .filter(|m| expected.is_none_or(|kind| fs_kind_of(&m.fstype) == kind))
        .max_by_key(|m| m.mountpoint.as_os_str().len())
}

/// Probes the filesystem holding `path`.
pub fn probe(path: &Path) -> io::Result<Volume> {
    let canonical = path.canonicalize()?;
    let magic = statfs_magic(&canonical)?;
    let all = mounts()?;
    Ok(match select_mount(&all, &canonical, magic) {
        Some(m) => {
            let mut options = m.options.clone();
            options.extend(m.super_options.iter().cloned());
            Volume {
                fstype: m.fstype.clone(),
                magic,
                mountpoint: m.mountpoint.clone(),
                source: m.source.clone(),
                read_only: m.read_only(),
                options,
            }
        }
        // No mountinfo entry (a stripped container, say): fall back to magic.
        None => Volume {
            fstype: fstype_from_magic(magic).unwrap_or("unknown").to_owned(),
            magic,
            mountpoint: PathBuf::from("/"),
            source: String::new(),
            options: Vec::new(),
            read_only: false,
        },
    })
}

/// Little-endian `u16` at `offset`, or `None` when the slice is too short.
fn u16_at(bytes: &[u8], offset: usize) -> Option<u16> {
    Some(u16::from_le_bytes(
        bytes.get(offset..offset.checked_add(2)?)?.try_into().ok()?,
    ))
}

/// The files a process has mapped executable, from its `maps` file.
///
/// Lines read `start-end perms offset dev inode path`. Anonymous mappings and
/// pseudo paths such as `[heap]` have no absolute path and are left out. A
/// file that cannot be read gives an empty list.
fn exec_maps(maps: &Path) -> Vec<PathBuf> {
    let Ok(text) = std::fs::read_to_string(maps) else {
        return Vec::new();
    };
    let mut files: Vec<PathBuf> = Vec::new();
    for line in text.lines() {
        let mut fields = line.splitn(6, ' ');
        let perms = fields.nth(1).unwrap_or_default();
        let path = fields.nth(3).unwrap_or_default().trim_start();
        if perms.contains('x') && path.starts_with('/') {
            files.push(PathBuf::from(path.trim_end_matches(" (deleted)")));
        }
    }
    files.sort();
    files.dedup();
    files
}

/// Whether `dir` is a copy of this process that has not yet become the
/// program it was started to run.
///
/// Between fork and exec a child still holds this process's open files and
/// working directory, so it would be reported as something using a album.
/// Such a child has this process as parent and the same program and
/// arguments.
fn is_unfinished_spawn(dir: &Path, own_dir: &Path, own: i32) -> bool {
    let Ok(stat) = std::fs::read_to_string(dir.join("stat")) else {
        return false;
    };
    // The parent id is the second field after the name, which is in
    // parentheses and may itself contain spaces or parentheses.
    let parent = stat
        .rsplit_once(')')
        .and_then(|(_, rest)| rest.split_whitespace().nth(1))
        .and_then(|field| field.parse::<i32>().ok());
    if parent != Some(own) {
        return false;
    }
    let same = |name: &str| match (
        std::fs::read(dir.join(name)),
        std::fs::read(own_dir.join(name)),
    ) {
        (Ok(theirs), Ok(ours)) => theirs == ours,
        _ => false,
    };
    let same_program = match (
        std::fs::read_link(dir.join("exe")),
        std::fs::read_link(own_dir.join("exe")),
    ) {
        (Ok(theirs), Ok(ours)) => theirs == ours,
        _ => false,
    };
    same_program && same("cmdline")
}

/// Little-endian `u32` at `offset`, or `None` when the slice is too short.
fn u32_at(bytes: &[u8], offset: usize) -> Option<u32> {
    Some(u32::from_le_bytes(
        bytes.get(offset..offset.checked_add(4)?)?.try_into().ok()?,
    ))
}

/// Classifies a DDS file as raw or block-compressed from the pixel format in
/// its 128-byte header and, for `DX10`, the DXGI format that follows it.
fn dds(bytes: &[u8]) -> Finding {
    // Offset 4 is the header size, 76 the pixel-format size, 80 its flags.
    if bytes.len() < 128 || u32_at(bytes, 4) != Some(124) || u32_at(bytes, 76) != Some(32) {
        return Finding::new(Format::Malformed, Kind::Dds);
    }
    let flags = u32_at(bytes, 80).unwrap_or(0);
    // Flag 4 marks a FourCC format. Without it the pixels are uncompressed
    // when the RGB, luminance or alpha flag is set.
    if flags & 4 == 0 {
        return Finding::new(
            if flags & (0x40 | 0x20000 | 2) != 0 {
                Format::RawTexture
            } else {
                Format::Unknown
            },
            Kind::Dds,
        );
    }
    let format = match bytes.get(84..88) {
        Some(
            b"DXT1" | b"DXT2" | b"DXT3" | b"DXT4" | b"DXT5" | b"ATI1" | b"ATI2" | b"BC4U" | b"BC4S"
            | b"BC5U" | b"BC5S",
        ) => Format::BlockTexture,
        Some(b"DX10") if bytes.len() < 148 => Format::Malformed,
        Some(b"DX10") => match u32_at(bytes, 128) {
            Some(70..=84 | 94..=99) => Format::BlockTexture,
            Some(1..=69 | 85..=93) => Format::RawTexture,
            _ => Format::Unknown,
        },
        _ => Format::Unknown,
    };
    Finding::new(format, Kind::Dds)
}

/// Reads the first local file header of a ZIP: flags at offset 6, method at
/// 8, name and extra-field lengths at 26 and 28. Method 0 means stored.
fn zip(bytes: &[u8]) -> Finding {
    if bytes.len() < 30 {
        return Finding::new(Format::Malformed, Kind::Zip);
    }
    let encrypted = u16_at(bytes, 6).is_some_and(|flags| flags & 1 != 0);
    let method = u16_at(bytes, 8);
    let name = u32::from(u16_at(bytes, 26).unwrap_or(0));
    let extra = u32::from(u16_at(bytes, 28).unwrap_or(0));
    Finding {
        format: if !encrypted && method == Some(0) {
            Format::StoredArchive
        } else {
            Format::MixedContainer
        },
        kind_of: Kind::Zip,
        protection: if encrypted {
            Protection::EncryptedMember
        } else if method == Some(0) {
            Protection::None
        } else {
            Protection::EncodedPayload
        },
        member_offset: 30u32.checked_add(name).and_then(|n| n.checked_add(extra)),
    }
}

/// Classifies a RIFF file by its form type. For WAVE it walks the chunks
/// inside `bytes` to `fmt ` and reads the codec: 1 (PCM) and 3 (float) are
/// raw, any other codec is encoded.
fn riff(bytes: &[u8]) -> Finding {
    if bytes.len() < 12 {
        return Finding::new(Format::Malformed, Kind::Riff);
    }
    match bytes.get(8..12) {
        Some(b"WAVE") => {
            let mut offset = 12usize;
            while offset.checked_add(8).is_some_and(|end| end <= bytes.len()) {
                let Some(name) = bytes.get(offset..offset + 4) else {
                    break;
                };
                let Some(length) = u32_at(bytes, offset + 4).and_then(|n| usize::try_from(n).ok())
                else {
                    break;
                };
                let payload = offset + 8;
                if name == b"fmt " {
                    let Some(codec) = u16_at(bytes, payload) else {
                        return Finding::new(Format::Malformed, Kind::Wav);
                    };
                    return if matches!(codec, 1 | 3) {
                        Finding::new(Format::RawMedia, Kind::Wav)
                    } else {
                        Finding::encoded(Kind::Wav)
                    };
                }
                // Chunks are padded to an even length.
                let Some(next) = payload
                    .checked_add(length)
                    .and_then(|end| end.checked_add(length % 2))
                else {
                    break;
                };
                if next <= offset || next > bytes.len() {
                    break;
                }
                offset = next;
            }
            Finding::new(Format::MixedContainer, Kind::Wav)
        }
        Some(b"AVI ") => Finding::encoded(Kind::Avi),
        Some(b"WEBP") => Finding::encoded(Kind::Webp),
        _ => Finding::new(Format::MixedContainer, Kind::Riff),
    }
}

impl TaskSource for ProcTree {
    fn processes(&self) -> Vec<Task> {
        self.scan().processes
    }

    fn scan(&self) -> Scan {
        let entries = match std::fs::read_dir(&self.root) {
            Ok(entries) => entries,
            Err(e) => {
                eprintln!("{}: {}: {e}", self.root.display(), "cannot read /proc, so a running album cannot be detected");
                return Scan::default();
            }
        };
        let own = std::process::id() as i32;
        let own_dir = self.root.join(own.to_string());
        let processes: Vec<Task> = entries
            .flatten()
            .filter_map(|entry| {
                let pid: i32 = entry.file_name().to_str()?.parse().ok()?;
                if pid != own && is_unfinished_spawn(&entry.path(), &own_dir, own) {
                    return None;
                }
                self.read_one(&entry.path(), pid)
            })
            .collect();
        // Landlock refuses the ptrace-level check behind these links for every
        // process outside the caller's domain, so a sandboxed caller reads
        // its own links and nothing else's.
        let seen = processes.iter().filter(|p| p.pid != own).count();
        let readable = processes
            .iter()
            .filter(|p| p.pid != own)
            .filter(|p| p.exe.is_some() || p.cwd.is_some() || p.root.is_some())
            .count();
        Scan {
            processes,
            readable: seen == 0 || readable > 0,
        }
    }
}

/// Who is using `dir`, or [`Holder::Unknown`] when the scan could not tell.
pub fn usage(dir: &Path, source: &dyn TaskSource) -> Holder {
    let own = std::process::id() as i32;
    let scan = source.scan();
    if let Some(p) = scan
        .processes
        .iter()
        .find(|p| p.pid != own && p.uses_dir(dir))
    {
        return Holder::InUse(format!("{} (pid {})", p.name, p.pid));
    }
    if scan.readable {
        Holder::Free
    } else {
        Holder::Unknown
    }
}

/// Scans `/proc` on a background thread and keeps the latest answer.
///
/// Landlock applies to the calling thread and the threads it starts later, so
/// a scanner started before the sandbox is switched on keeps its view of
/// other processes. Start it first, then restrict, and have the job read
/// [`latest`](Self::latest).
pub struct Watcher {
    latest: std::sync::Arc<std::sync::Mutex<Holder>>,
    stop: std::sync::Arc<std::sync::atomic::AtomicBool>,
    thread: Option<std::thread::JoinHandle<()>>,
}

impl Watcher {
    /// Scans once before returning, then again every `every`.
    pub fn start(dir: PathBuf, every: std::time::Duration) -> Self {
        Self::start_with(dir, every, ProcTree::new())
    }

    /// [`start`](Self::start) reading processes from `source`.
    pub fn start_with<S>(dir: PathBuf, every: std::time::Duration, source: S) -> Self
    where
        S: TaskSource + Send + 'static,
    {
        use std::sync::atomic::Ordering;
        use std::sync::{Arc, Mutex};
        let latest = Arc::new(Mutex::new(usage(&dir, &source)));
        let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let thread = std::thread::Builder::new()
            .name("busy-scan".to_owned())
            .spawn({
                let (latest, stop) = (Arc::clone(&latest), Arc::clone(&stop));
                move || {
                    let step = std::time::Duration::from_millis(100);
                    while !stop.load(Ordering::Relaxed) {
                        let mut waited = std::time::Duration::ZERO;
                        while waited < every && !stop.load(Ordering::Relaxed) {
                            std::thread::sleep(step);
                            waited += step;
                        }
                        let now = usage(&dir, &source);
                        if let Ok(mut slot) = latest.lock() {
                            *slot = now;
                        }
                    }
                }
            })
            .ok();
        Self {
            latest,
            stop,
            thread,
        }
    }

    /// The newest scan result. `Unknown` when the thread could not start.
    pub fn latest(&self) -> Holder {
        if self.thread.is_none() {
            return Holder::Unknown;
        }
        self.latest
            .lock()
            .map(|slot| slot.clone())
            .unwrap_or(Holder::Unknown)
    }
}

impl Drop for Watcher {
    fn drop(&mut self) {
        self.stop.store(true, std::sync::atomic::Ordering::Relaxed);
        if let Some(thread) = self.thread.take()
            && thread.join().is_err()
        {
            eprintln!("the scanner thread panicked");
        }
    }
}

/// Whether any process is running code from `dir`, as opposed to merely
/// having a file or working directory there. This process is not counted.
pub fn opened_from(dir: &Path, source: &dyn TaskSource) -> bool {
    let own = std::process::id() as i32;
    source
        .processes()
        .iter()
        .any(|p| p.pid != own && p.runs_from(dir))
}

/// The first process using `dir`, described for the user.
///
/// Returns `None` when the directory looks free.
pub fn process_using(dir: &Path, source: &dyn TaskSource) -> Option<String> {
    let own = std::process::id() as i32;
    source
        .processes()
        .into_iter()
        .find(|p| p.pid != own && p.uses_dir(dir))
        .map(|p| format!("{} (pid {})", p.name, p.pid))
}

unsafe extern "C" {
    fn getuid() -> u32;
}

/// The filesystem type name for a `statfs` magic, where we know it.
pub fn fstype_from_magic(magic: i64) -> Option<&'static str> {
    Some(match magic {
        magic::BTRFS => "btrfs",
        magic::BCACHEFS => "bcachefs",
        magic::EXT4 => "ext4",
        magic::XFS => "xfs",
        magic::F2FS => "f2fs",
        magic::ZFS => "zfs",
        magic::TMPFS => "tmpfs",
        magic::OVERLAYFS => "overlay",
        magic::FUSE => "fuse",
        magic::NFS => "nfs",
        magic::CIFS | magic::SMB2 => "cifs",
        magic::SQUASHFS => "squashfs",
        magic::EROFS => "erofs",
        magic::EXFAT => "exfat",
        magic::MSDOS => "vfat",
        magic::NTFS3 => "ntfs3",
        _ => return None,
    })
}

/// Warns when the subvolume holding a directory looks snapshotted.
///
/// Compressing rewrites every extent, and on most kernels that breaks the
/// sharing between a subvolume and its snapshots: the old copy stays pinned
/// in the snapshot while the new one is written, so the drive can end up
/// *fuller* than before. Snapshots are found without root by looking for a
/// `.snapshots` directory at the mount point and for a snapper config
/// covering it.
pub fn snapshot_risk(fs: &Volume) -> Option<String> {
    snapshot_risk_in(fs, Path::new("/"))
}

/// `"1 file"` or `"3 files"`: the count, a space, and `one` when `count` is 1,
/// otherwise `many`.
pub fn count(count: u64, one: &str, many: &str) -> String {
    format!("{count} {}", if count == 1 { one } else { many })
}

/// A whole number of seconds as `"45 s"`, `"3 min 5 s"` or `"1 h 2 min"`.
/// Seconds are dropped once the duration reaches an hour.
pub fn duration(seconds: u64) -> String {
    let (hours, minutes, seconds) = (seconds / 3600, seconds % 3600 / 60, seconds % 60);
    if hours > 0 {
        format!("{hours} h {minutes} min")
    } else if minutes > 0 {
        format!("{minutes} min {seconds} s")
    } else {
        format!("{seconds} s")
    }
}

/// [`snapshot_risk`], with the system root injectable for tests.
pub fn snapshot_risk_in(fs: &Volume, sysroot: &Path) -> Option<String> {
    // Only copy-on-write filesystems share extents with snapshots.
    if fs.fstype != "btrfs" && fs.fstype != "bcachefs" {
        return None;
    }
    let dot_snapshots = fs.mountpoint.join(".snapshots");
    if dot_snapshots.is_dir() {
        return Some(format!(
            "{} exists, so this drive is being snapshotted",
            dot_snapshots.display()
        ));
    }
    let configs = sysroot.join("etc/snapper/configs");
    let entries = std::fs::read_dir(&configs).ok()?;
    for entry in entries.flatten() {
        let Ok(text) = std::fs::read_to_string(entry.path()) else {
            continue;
        };
        let covers = text.lines().any(|line| {
            line.trim()
                .strip_prefix("SUBVOLUME=")
                .map(|v| Path::new(v.trim().trim_matches('"')) == fs.mountpoint)
                .unwrap_or(false)
        });
        if covers {
            return Some(format!(
                "snapper config {:?} covers {}",
                entry.file_name(),
                fs.mountpoint.display()
            ));
        }
    }
    None
}

/// Returns the `statfs` magic for a path.
pub fn statfs_magic(path: &Path) -> io::Result<i64> {
    let c_path = CString::new(path.as_os_str().as_bytes())
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, e))?;
    let mut buf = MaybeUninit::<[u64; 32]>::uninit();
    // SAFETY: `c_path` is a valid NUL-terminated string and `buf` is a
    // correctly sized, writable `statfs` allocation.
    let rc = unsafe { statfs(c_path.as_ptr(), buf.as_mut_ptr().cast()) };
    if rc != 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: statfs returned 0, so it initialised the struct.
    let stat = unsafe { buf.assume_init() };
    // f_type is the first word of the struct
    let magic = i64::from_ne_bytes(stat[0].to_ne_bytes());
    Ok(magic)
}

unsafe extern "C" {
    fn statfs(path: *const std::ffi::c_char, buf: *mut std::ffi::c_void) -> i32;
}

/// Inspects a caller-supplied header without reading lengths from the payload.
pub fn sniff(bytes: &[u8]) -> Finding {
    if bytes.starts_with(b"DDS ") {
        return dds(bytes);
    }
    if bytes.starts_with(b"PK\x03\x04") {
        return zip(bytes);
    }
    if bytes.starts_with(b"RIFF") {
        return riff(bytes);
    }
    // Containers whose members may be raw or already compressed.
    let mixed = [
        (b"UnityFS\0".as_slice(), Kind::Unity),
        (b"UnityRaw\0".as_slice(), Kind::Unity),
        (b"-==--==--==--==-".as_slice(), Kind::UnrealIoStore),
        (&[0x34, 0x12, 0xaa, 0x55], Kind::ValveVpk),
        (b"WAD2".as_slice(), Kind::Wad),
        (b"WAD3".as_slice(), Kind::Wad),
        (b"IWAD".as_slice(), Kind::Wad),
        (b"PWAD".as_slice(), Kind::Wad),
        (b"BSA\0".as_slice(), Kind::Bethesda),
        (b"BTDX".as_slice(), Kind::Bethesda),
        (b"GDPC".as_slice(), Kind::Godot),
        (b"MSCF".as_slice(), Kind::Cab),
        (b"MSWIM\0\0\0".as_slice(), Kind::Wim),
        (b"hsqs".as_slice(), Kind::Squashfs),
        (b"sqsh".as_slice(), Kind::Squashfs),
        (b"PSAR".as_slice(), Kind::Psarc),
        (b"CPK ".as_slice(), Kind::CriCpk),
    ];
    if let Some((_, kind_of)) = mixed.iter().find(|(magic, _)| bytes.starts_with(magic)) {
        return Finding::new(Format::MixedContainer, *kind_of);
    }
    if bytes.starts_with(b"MZ") {
        return Finding::new(Format::Executable, Kind::Pe);
    }
    if bytes.starts_with(b"\x7fELF") {
        return Finding::new(Format::Executable, Kind::Elf);
    }
    // Formats whose payload is normally compressed or encoded already.
    let encoded = [
        (b"7z\xbc\xaf\x27\x1c".as_slice(), Kind::SevenZip),
        (b"Rar!\x1a\x07".as_slice(), Kind::Rar),
        (b"\x1f\x8b".as_slice(), Kind::Gzip),
        (b"\xfd7zXZ\0".as_slice(), Kind::Xz),
        (b"\x28\xb5\x2f\xfd".as_slice(), Kind::Zstandard),
        (b"BZh".as_slice(), Kind::Bzip2),
        (b"\x04\x22\x4d\x18".as_slice(), Kind::Lz4),
        (b"BLTE".as_slice(), Kind::BlizzardBlte),
        (b"CRID".as_slice(), Kind::CriUsm),
        (b"FSB5".as_slice(), Kind::FmodFsb),
        (b"WBND".as_slice(), Kind::XactWaveBank),
        (b"\xabKTX 11\xbb\r\n\x1a\n".as_slice(), Kind::Ktx),
        (b"\xabKTX 20\xbb\r\n\x1a\n".as_slice(), Kind::Ktx),
        (b"\x13\xab\xa1\x5c".as_slice(), Kind::Astc),
        (b"PVR\x03".as_slice(), Kind::Pvr),
        (b"\x89PNG\r\n\x1a\n".as_slice(), Kind::Png),
        (b"\xff\xd8\xff".as_slice(), Kind::Jpeg),
        (b"OggS".as_slice(), Kind::Ogg),
        (b"fLaC".as_slice(), Kind::Flac),
        (b"ID3".as_slice(), Kind::Mp3),
        (b"BIK".as_slice(), Kind::Bink),
        (b"KB2f".as_slice(), Kind::Bink),
        (b"\x1a\x45\xdf\xa3".as_slice(), Kind::Webm),
    ];
    if let Some((_, kind_of)) = encoded.iter().find(|(magic, _)| bytes.starts_with(magic)) {
        return match *kind_of {
            Kind::Astc => Finding {
                format: Format::BlockTexture,
                kind_of: *kind_of,
                protection: Protection::EncodedPayload,
                member_offset: None,
            },
            // These containers can hold either encoded or raw payloads. Keep
            // the full distributed sample instead of guessing from the name.
            Kind::Ktx | Kind::Pvr | Kind::FmodFsb | Kind::XactWaveBank => {
                Finding::new(Format::MixedContainer, *kind_of)
            }
            _ => Finding::encoded(*kind_of),
        };
    }
    // MP4 has no magic at offset 0. Its first box type sits at offset 4.
    if bytes.get(4..8) == Some(b"ftyp") {
        return Finding::encoded(Kind::Mp4);
    }
    Finding::new(Format::Unknown, Kind::Unknown)
}

/// Compatibility wrapper used by the estimator.
pub fn header(bytes: &[u8]) -> Format {
    sniff(bytes).format
}

#[cfg(test)]
mod sniff_tests {
    use super::*;
    use crate::testutil::{Ctx, TestResult, check, check_eq};

    fn dds_bytes(flags: u32, fourcc: &[u8; 4], dxgi: u32) -> Result<Vec<u8>, String> {
        let mut bytes = vec![0; 148];
        for (offset, value) in [
            (0, *b"DDS "),
            (4, 124u32.to_le_bytes()),
            (76, 32u32.to_le_bytes()),
            (80, flags.to_le_bytes()),
            (84, *fourcc),
            (128, dxgi.to_le_bytes()),
        ] {
            bytes
                .get_mut(offset..offset + 4)
                .ctx("header field")?
                .copy_from_slice(&value);
        }
        Ok(bytes)
    }

    #[test]
    fn distinguishes_raw_and_block_textures_and_rejects_truncation() -> TestResult {
        check_eq(
            header(&dds_bytes(0x40, b"\0\0\0\0", 0)?),
            Format::RawTexture,
            "RGB stays a candidate",
        )?;
        check_eq(
            header(&dds_bytes(4, b"DXT1", 0)?),
            Format::BlockTexture,
            "legacy BC1",
        )?;
        check_eq(
            header(&dds_bytes(4, b"DX10", 98)?),
            Format::BlockTexture,
            "DX10 BC7",
        )?;
        check_eq(
            header(&dds_bytes(4, b"DX10", 87)?),
            Format::RawTexture,
            "DX10 BGRA",
        )?;
        let full = dds_bytes(4, b"DX10", 98)?;
        for length in 4..148 {
            check_eq(
                header(full.get(..length).ctx("truncated header")?),
                Format::Malformed,
                "short DDS",
            )?;
        }
        check(
            !Format::Unknown.sample_is_enough(),
            "unknown data receives full sampling",
        )
    }

    #[test]
    fn archive_encryption_remains_a_mixed_sample() -> TestResult {
        let mut zip = b"PK\x03\x04".to_vec();
        zip.resize(30, 0);
        check_eq(header(&zip), Format::StoredArchive, "stored first entry")?;
        *zip.get_mut(6).ctx("flags")? = 1;
        let evidence = sniff(&zip);
        check_eq(
            evidence.protection,
            Protection::EncryptedMember,
            "encryption is recorded",
        )?;
        check(
            !evidence.format.sample_is_enough(),
            "mixed archives receive full distributed sampling",
        )
    }

    #[test]
    fn common_album_families_have_stable_evidence() -> TestResult {
        for (bytes, kind_of, format) in [
            (
                b"UnityFS\0".as_slice(),
                Kind::Unity,
                Format::MixedContainer,
            ),
            (
                &[0x34, 0x12, 0xaa, 0x55],
                Kind::ValveVpk,
                Format::MixedContainer,
            ),
            (b"BTDX".as_slice(), Kind::Bethesda, Format::MixedContainer),
            (b"BLTE".as_slice(), Kind::BlizzardBlte, Format::Encoded),
            (b"\x7fELF".as_slice(), Kind::Elf, Format::Executable),
        ] {
            let evidence = sniff(bytes);
            check_eq(evidence.kind_of, kind_of, kind_of.label())?;
            check_eq(evidence.format, format, kind_of.label())?;
        }
        Ok(())
    }

    #[test]
    fn riff_payloads_and_additional_archives_are_classified() -> TestResult {
        let mut pcm = b"RIFF\x24\0\0\0WAVEfmt \x10\0\0\0".to_vec();
        pcm.extend_from_slice(&1u16.to_le_bytes());
        pcm.resize(36, 0);
        let evidence = sniff(&pcm);
        check_eq(evidence.kind_of, Kind::Wav, "WAVE kind_of")?;
        check_eq(
            evidence.format,
            Format::RawMedia,
            "PCM remains compressible",
        )?;

        let mut encoded = pcm;
        let codec = encoded.get_mut(20..22).ctx("WAVE codec")?;
        codec.copy_from_slice(&2u16.to_le_bytes());
        check_eq(
            sniff(&encoded).format,
            Format::Encoded,
            "ADPCM is encoded",
        )?;
        for (magic, kind_of) in [
            (b"MSCF".as_slice(), Kind::Cab),
            (b"MSWIM\0\0\0".as_slice(), Kind::Wim),
            (b"hsqs".as_slice(), Kind::Squashfs),
            (b"PSAR".as_slice(), Kind::Psarc),
            (b"CPK ".as_slice(), Kind::CriCpk),
        ] {
            check_eq(sniff(magic).kind_of, kind_of, kind_of.label())?;
        }
        for (magic, kind_of, format) in [
            (b"CRID".as_slice(), Kind::CriUsm, Format::Encoded),
            (b"FSB5".as_slice(), Kind::FmodFsb, Format::MixedContainer),
            (
                b"WBND".as_slice(),
                Kind::XactWaveBank,
                Format::MixedContainer,
            ),
            (
                b"\xabKTX 20\xbb\r\n\x1a\n".as_slice(),
                Kind::Ktx,
                Format::MixedContainer,
            ),
            (
                b"\x13\xab\xa1\x5c".as_slice(),
                Kind::Astc,
                Format::BlockTexture,
            ),
        ] {
            let evidence = sniff(magic);
            check_eq(evidence.kind_of, kind_of, kind_of.label())?;
            check_eq(evidence.format, format, kind_of.label())?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod word_tests {
    use super::*;
    use crate::testutil::{TestResult, check_eq};

    #[test]
    fn one_is_singular_and_everything_else_is_plural() -> TestResult {
        check_eq(count(1, "file", "files"), "1 file".to_owned(), "one")?;
        check_eq(count(0, "file", "files"), "0 files".to_owned(), "zero")?;
        check_eq(count(2, "album", "albums"), "2 albums".to_owned(), "two")
    }

    #[test]
    fn durations_use_the_two_largest_units() -> TestResult {
        check_eq(duration(0), "0 s".to_owned(), "zero")?;
        check_eq(duration(45), "45 s".to_owned(), "seconds")?;
        check_eq(duration(185), "3 min 5 s".to_owned(), "minutes")?;
        check_eq(duration(3725), "1 h 2 min".to_owned(), "hours")?;
        check_eq(duration(7200), "2 h 0 min".to_owned(), "whole hours")
    }
}

#[cfg(test)]
mod testutil {
use std::fmt::{Debug, Display};

/// What a test returns. The `String` is the failure message.
pub type TestResult = Result<(), String>;

/// Fails unless `cond` holds.
pub fn check(cond: bool, msg: impl Display) -> TestResult {
    if cond { Ok(()) } else { Err(msg.to_string()) }
}

/// Fails unless the two values are equal, showing both when they are not.
pub fn check_eq<T: PartialEq + Debug>(actual: T, expected: T, msg: impl Display) -> TestResult {
    if actual == expected {
        Ok(())
    } else {
        Err(format!(
            "{msg}\n  actual:   {actual:?}\n  expected: {expected:?}"
        ))
    }
}

/// Fails if the two values are equal.
pub fn check_ne<T: PartialEq + Debug>(a: T, b: T, msg: impl Display) -> TestResult {
    if a == b {
        Err(format!("{msg}\n  both were: {a:?}"))
    } else {
        Ok(())
    }
}

/// Turns an error or a `None` into a test failure message.
///
/// This replaces `.unwrap()` and `.expect(..)` in test bodies.
pub trait Ctx<T> {
    /// Adds context and converts the failure to a `String`.
    fn ctx(self, what: impl Display) -> Result<T, String>;
}

impl<T, E: Display> Ctx<T> for Result<T, E> {
    fn ctx(self, what: impl Display) -> Result<T, String> {
        self.map_err(|e| format!("{what}: {e}"))
    }
}

impl<T> Ctx<T> for Option<T> {
    fn ctx(self, what: impl Display) -> Result<T, String> {
        self.ok_or_else(|| format!("{what}: nothing there"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn check_reports_only_failures() -> TestResult {
        check(true, "fine")?;
        check_eq(1 + 1, 2, "arithmetic")?;
        check_ne(1, 2, "different")?;
        let failure = check_eq(1, 2, "mismatch");
        check(failure.is_err(), "a mismatch must fail")?;
        let msg = failure.err().unwrap_or_default();
        check(
            msg.contains("expected: 2"),
            "the message should show both values",
        )
    }

    #[test]
    fn ctx_converts_results_and_options() -> TestResult {
        let ok: Result<i32, String> = Ok(3);
        check_eq(ok.ctx("value")?, 3, "Ok passes through")?;
        let err: Result<i32, String> = Err("boom".to_owned());
        check_eq(
            err.ctx("value").err().unwrap_or_default(),
            "value: boom".to_owned(),
            "errors are labelled",
        )?;
        check(Option::<i32>::None.ctx("missing").is_err(), "None fails")
    }
}
}
// Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
