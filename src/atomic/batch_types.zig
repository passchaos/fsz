//! Public types for `atomic.writeMany`.

const std = @import("std");
const Io = std.Io;

pub const FileSpec = struct {
    /// Path relative to the `dir` passed to `writeMany`; may contain
    /// subdirectories. The parent directory must already exist.
    path: []const u8,
    /// Bytes to write. Borrowed for the duration of the call.
    bytes: []const u8,
    /// Permissions for the new file. `null` uses `preserve_mode` when the
    /// target exists, otherwise the platform default.
    mode: ?Io.File.Permissions = null,
};

pub const BatchOptions = struct {
    /// fsync each temporary file before the commit phase.
    sync_data: bool = true,
    /// fsync the containing directories after the commit phase.
    sync_dir: bool = false,
    /// Move existing targets aside before replacing them so a failed commit
    /// can restore them. When false, rollback can only remove files that did
    /// not exist before the batch.
    backup_existing: bool = true,
    /// Reuse an existing regular file's permission bits when `mode == null`.
    preserve_mode: bool = true,
};

pub const BatchStats = struct {
    /// Number of files committed.
    files: usize,
    /// Number of pre-existing targets moved to backups.
    backups: usize,
    /// Total bytes written across all specs.
    bytes: u64,
};
