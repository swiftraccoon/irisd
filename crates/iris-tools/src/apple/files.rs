//! What the steps do with files: a removal that takes an absent thing as
//! removed, a file made for its owner alone, and whether two trees hold the
//! same bytes.

use std::ffi::OsString;
use std::fs::{self, File, FileType, OpenOptions};
use std::io::{self, Read};
use std::os::unix::fs::OpenOptionsExt as _;
use std::path::Path;

/// The outcome `removed` of a removal, for a caller that wants the thing
/// gone: success too when the removal failed because nothing was there.
pub(super) fn unless_absent(removed: io::Result<()>) -> io::Result<()> {
    match removed {
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        removed => removed,
    }
}

/// Creates the file at `path` for writing, readable and writable by its
/// owner alone. It is an error when a file is there.
pub(super) fn create_private(path: &Path) -> io::Result<File> {
    OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)
}

/// How many bytes of each of two files [`same_tree`] holds at a time.
const CHUNK: usize = 1 << 16;

/// The kind of what is at `path`, a link not followed, or nothing when
/// nothing is there.
fn kind(path: &Path) -> io::Result<Option<FileType>> {
    match fs::symlink_metadata(path) {
        Ok(metadata) => Ok(Some(metadata.file_type())),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

/// The names of what the directory `dir` holds, in order.
fn names(dir: &Path) -> io::Result<Vec<OsString>> {
    let mut names = Vec::new();
    for entry in fs::read_dir(dir)? {
        names.push(entry?.file_name());
    }
    names.sort();
    Ok(names)
}

/// Reads from `file` until `chunk` is full or the file ends, and returns how
/// many bytes it read.
fn fill(file: &mut File, chunk: &mut [u8]) -> io::Result<usize> {
    let mut filled = 0;
    while filled < chunk.len() {
        match file.read(&mut chunk[filled..]) {
            Ok(0) => break,
            Ok(read) => filled += read,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
    Ok(filled)
}

/// Whether the files at `one` and `other` hold the same bytes.
fn same_bytes(one: &Path, other: &Path) -> io::Result<bool> {
    let (mut first, mut second) = (File::open(one)?, File::open(other)?);
    if first.metadata()?.len() != second.metadata()?.len() {
        return Ok(false);
    }
    let (mut left, mut right) = (vec![0; CHUNK], vec![0; CHUNK]);
    loop {
        let read = fill(&mut first, &mut left)?;
        if read != fill(&mut second, &mut right)? || left[..read] != right[..read] {
            return Ok(false);
        }
        if read == 0 {
            return Ok(true);
        }
    }
}

/// Whether what is at `one` and what is at `other` are the same. Two files
/// are the same when they hold the same bytes, and two links when they lead
/// to the same place. Two directories are the same when they hold the same
/// names, each the same in both. A name that one directory lacks is a
/// difference, and so is a thing that is absent. Modes and modification
/// times are not compared.
pub(super) fn same_tree(one: &Path, other: &Path) -> io::Result<bool> {
    let (Some(first), Some(second)) = (kind(one)?, kind(other)?) else {
        return Ok(false);
    };
    if first.is_dir() && second.is_dir() {
        let held = names(one)?;
        if held != names(other)? {
            return Ok(false);
        }
        for name in &held {
            if !same_tree(&one.join(name), &other.join(name))? {
                return Ok(false);
            }
        }
        Ok(true)
    } else if first.is_symlink() && second.is_symlink() {
        Ok(fs::read_link(one)? == fs::read_link(other)?)
    } else if first.is_file() && second.is_file() {
        same_bytes(one, other)
    } else {
        Ok(false)
    }
}

#[cfg(test)]
mod tests {
    use std::os::unix::fs::{PermissionsExt as _, symlink};
    use std::time::{Duration, SystemTime};

    use super::*;

    #[test]
    fn a_removal_of_what_is_absent_counts_as_made() {
        let dir = tempfile::tempdir().unwrap();
        let removed = unless_absent(fs::remove_file(dir.path().join("absent")));
        assert!(removed.is_ok(), "{removed:?}");
    }

    #[test]
    fn a_removal_that_was_made_stays_made() {
        let dir = tempfile::tempdir().unwrap();
        fs::write(dir.path().join("there"), "").unwrap();
        let removed = unless_absent(fs::remove_file(dir.path().join("there")));
        assert!(removed.is_ok(), "{removed:?}");
    }

    #[test]
    fn a_removal_that_failed_for_another_reason_stays_failed() {
        let dir = tempfile::tempdir().unwrap();
        fs::create_dir_all(dir.path().join("directory/inside")).unwrap();
        let removed = unless_absent(fs::remove_file(dir.path().join("directory")));
        assert!(removed.is_err(), "a directory is no file to remove");
    }

    #[test]
    fn a_private_file_is_readable_by_its_owner_alone() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("private");
        create_private(&path).unwrap();
        let mode = fs::metadata(path).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
    }

    /// Two directories beside each other, each with the files `files` gives
    /// it: a path under the directory and the bytes of the file.
    fn trees(one: &[(&str, &[u8])], other: &[(&str, &[u8])]) -> tempfile::TempDir {
        let dir = tempfile::tempdir().unwrap();
        for (name, files) in [("one", one), ("other", other)] {
            fs::create_dir(dir.path().join(name)).unwrap();
            for (path, bytes) in files {
                let path = dir.path().join(name).join(path);
                fs::create_dir_all(path.parent().unwrap()).unwrap();
                fs::write(path, bytes).unwrap();
            }
        }
        dir
    }

    /// Whether `same_tree` finds the two directories of `dir` the same.
    fn same(dir: &tempfile::TempDir) -> bool {
        same_tree(&dir.path().join("one"), &dir.path().join("other")).unwrap()
    }

    #[test]
    fn two_trees_of_the_same_files_are_the_same() {
        let files: [(&str, &[u8]); 2] = [("a/b.swift", b"swift"), ("c.plist", b"plist")];
        assert!(same(&trees(&files, &files)));
    }

    #[test]
    fn two_empty_trees_are_the_same() {
        assert!(same(&trees(&[], &[])));
    }

    #[test]
    fn a_file_of_other_bytes_is_a_difference() {
        assert!(!same(&trees(&[("a", b"one")], &[("a", b"two")])));
    }

    #[test]
    fn a_longer_file_is_a_difference() {
        assert!(!same(&trees(&[("a", b"one")], &[("a", b"one more")])));
    }

    #[test]
    fn a_last_byte_past_the_first_chunk_that_differs_is_a_difference() {
        let mut long = vec![7; CHUNK + 1];
        let dir = trees(&[("a", &long)], &[]);
        long[CHUNK] = 8;
        fs::write(dir.path().join("other/a"), &long).unwrap();
        assert!(!same(&dir));
    }

    #[test]
    fn two_files_of_the_same_bytes_past_the_first_chunk_are_the_same() {
        let long = vec![7; CHUNK + 1];
        assert!(same(&trees(&[("a", &long)], &[("a", &long)])));
    }

    #[test]
    fn a_file_missing_from_the_second_tree_is_a_difference() {
        assert!(!same(&trees(
            &[("a", b"one"), ("b", b"two")],
            &[("a", b"one")]
        )));
    }

    #[test]
    fn a_file_the_second_tree_has_beyond_the_first_is_a_difference() {
        assert!(!same(&trees(
            &[("a", b"one")],
            &[("a", b"one"), ("b", b"two")]
        )));
    }

    #[test]
    fn a_file_under_another_name_is_a_difference() {
        assert!(!same(&trees(&[("a", b"one")], &[("b", b"one")])));
    }

    #[test]
    fn an_empty_directory_the_second_tree_has_beyond_the_first_is_a_difference() {
        let dir = trees(&[("a", b"one")], &[("a", b"one")]);
        fs::create_dir(dir.path().join("other/empty")).unwrap();
        assert!(!same(&dir));
    }

    #[test]
    fn a_directory_in_the_place_of_a_file_is_a_difference() {
        assert!(!same(&trees(&[("a", b"one")], &[("a/b", b"one")])));
    }

    #[test]
    fn a_tree_that_is_absent_is_a_difference() {
        let dir = trees(&[], &[]);
        fs::remove_dir(dir.path().join("other")).unwrap();
        assert!(!same(&dir));
    }

    #[test]
    fn a_file_in_the_place_of_a_tree_is_a_difference() {
        let dir = trees(&[], &[]);
        fs::remove_dir(dir.path().join("other")).unwrap();
        fs::write(dir.path().join("other"), "a file").unwrap();
        assert!(!same(&dir));
    }

    #[test]
    fn a_later_modification_time_is_no_difference() {
        let dir = trees(&[("a", b"one")], &[("a", b"one")]);
        let later = SystemTime::now() + Duration::from_secs(60);
        let file = File::open(dir.path().join("other/a")).unwrap();
        file.set_modified(later).unwrap();
        assert!(same(&dir));
    }

    #[test]
    fn two_links_to_the_same_place_are_the_same() {
        let dir = trees(&[], &[]);
        symlink("place", dir.path().join("one/link")).unwrap();
        symlink("place", dir.path().join("other/link")).unwrap();
        assert!(same(&dir));
    }

    #[test]
    fn a_link_to_another_place_is_a_difference() {
        let dir = trees(&[], &[]);
        symlink("place", dir.path().join("one/link")).unwrap();
        symlink("elsewhere", dir.path().join("other/link")).unwrap();
        assert!(!same(&dir));
    }

    #[test]
    fn a_link_in_the_place_of_a_file_is_a_difference() {
        let dir = trees(&[("a", b"one"), ("link", b"one")], &[("a", b"one")]);
        symlink("a", dir.path().join("other/link")).unwrap();
        assert!(!same(&dir));
    }

    #[test]
    fn a_private_file_takes_the_place_of_none() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("private");
        fs::write(&path, "earlier").unwrap();
        let error = create_private(&path).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::AlreadyExists);
    }
}
