//! An export as a file a viewer downloaded: whether the file is the whole
//! export the daemon built.
//!
//! A transport can end a download without an error when the daemon cuts the
//! body short (`docs/research/15-apple-clients.md` §3.11), so the viewer
//! checks the file against what the file says. An export is an init segment
//! and then whole fragments, each with its checksum. The edit list of the
//! first track, the picture, says how long the presentation is, and the
//! daemon writes it before it sends any fragment. So a whole export scans to
//! its last byte, and its picture reaches the end its edit declares.
//!
//! [`check`] takes the init segment and the scan of the file, which
//! [`iris_mp4::reader::scan`] gives: this crate reads no file. The check is of
//! an export of a picture, a main or a sub stream. The daemon cuts the start
//! of an export of sound alone another way, and no viewer asks for one.
//!
//! One cut passes: the one that removes only the sound that follows the last
//! fragment of the picture, two seconds at most in the exports §3.11 read.
//!
//! # Example
//!
//! ```
//! use std::io::Cursor;
//!
//! use iris_client::export_file::{self, ExportFault};
//! use iris_mp4::reader::{ScanOptions, scan};
//!
//! // A file that is no export does not scan, and is refused.
//! let file = b"not an export".to_vec();
//! let options = ScanOptions {
//!     verify_crc: true,
//!     collect_samples: false,
//! };
//! let report = scan(Cursor::new(&file), options)?;
//! let init = &file[..report.init_len as usize];
//! let refused = export_file::check(init, &report);
//! assert_eq!(refused, Err(ExportFault::Damaged { offset: 0 }));
//! # Ok::<(), std::io::Error>(())
//! ```

use iris_core::time::TIMESCALE;
use iris_mp4::export;
use iris_mp4::init::MOVIE_TIMESCALE;
use iris_mp4::reader::{ScanReport, ScanStop};
use thiserror::Error;

/// The track of the picture: the first track of an export, and the one track
/// of a recording.
const PICTURE_TRACK: u32 = 1;

/// Media ticks in a millisecond, the unit an edit gives its length in.
const TICKS_PER_MS: u64 = (TIMESCALE / MOVIE_TIMESCALE) as u64;

/// Why a file is not the whole export. The text of each is the one a viewer
/// shows. The example of the [module](self) reads one.
#[derive(Clone, Debug, PartialEq, Eq, Error)]
#[non_exhaustive]
pub enum ExportFault {
    /// The scan stopped before the end of the file: a box or a fragment is
    /// cut or malformed, a checksum is wrong, or the rest of the file is zeros.
    #[error("the export is damaged at byte {offset}")]
    Damaged {
        /// How many bytes from the start of the file are sound.
        offset: u64,
    },
    /// The file holds more fragments than the scan accepts.
    #[error("the export has more fragments than a check reads")]
    TooManyFragments,
    /// The first track of the init segment has no edit that says how long
    /// the export is.
    #[error("the export does not say how long it is")]
    NoLength,
    /// The picture ends before the end its edit declares.
    #[error("the export ends early: it holds {held_ms} ms of {declared_ms} ms")]
    EndsEarly {
        /// How much of the presentation the picture covers, in milliseconds.
        held_ms: u64,
        /// How long the presentation is, in milliseconds.
        declared_ms: u64,
    },
}

/// Checks that a file is a whole export of a picture. `init` is the init
/// segment of the file, its first [`init_len`](ScanReport::init_len) bytes,
/// and `scan` the scan of the file with every checksum verified. The example
/// of the [module](self) checks a file.
///
/// # Errors
///
/// - [`ExportFault::TooManyFragments`] when the scan stopped at its limit.
/// - [`ExportFault::Damaged`] when it stopped anywhere else.
/// - [`ExportFault::NoLength`] when the first track has no edit.
/// - [`ExportFault::EndsEarly`] when the last fragment of the picture ends a
///   millisecond or more before the end that the edit declares.
pub fn check(init: &[u8], scan: &ScanReport) -> Result<(), ExportFault> {
    match scan.stop {
        Some(ScanStop::FragmentLimit { .. }) => return Err(ExportFault::TooManyFragments),
        Some(_) => {
            return Err(ExportFault::Damaged {
                offset: scan.valid_len,
            });
        }
        None => {}
    }
    let edit = export::first_edit(init).ok_or(ExportFault::NoLength)?;
    let picture = scan
        .fragments
        .iter()
        .rev()
        .find(|fragment| fragment.track_id == PICTURE_TRACK);
    let end = picture.map_or(0, |last| {
        last.decode_time.saturating_add(u64::from(last.duration))
    });
    let length = edit.duration_ms.saturating_mul(TICKS_PER_MS);
    let declared = edit.media_time.saturating_add(length);
    if end.saturating_add(TICKS_PER_MS) > declared {
        return Ok(());
    }
    Err(ExportFault::EndsEarly {
        held_ms: end.saturating_sub(edit.media_time) / TICKS_PER_MS,
        declared_ms: edit.duration_ms,
    })
}

#[cfg(test)]
mod tests {
    use std::io::Cursor;

    use bytes::Bytes;
    use iris_core::time::WallUs;
    use iris_mp4::export::{retrack_fragment, with_edit_list};
    use iris_mp4::fragment::{FragmentHeader, Sample, encode_fragment};
    use iris_mp4::init::{SampleEntry, build_init_segment};
    use iris_mp4::reader::{ScanOptions, scan, scan_with_limit};

    use super::*;

    /// One fragment of `track` that starts at `decode_time` and holds two
    /// samples of `duration / 2` ticks each.
    fn fragment(track: u32, sequence: u32, decode_time: u64, duration: u32) -> Vec<u8> {
        let sample = |is_sync| Sample {
            data: Bytes::from_static(&[7; 32]),
            duration: duration / 2,
            is_sync,
        };
        let samples = [sample(true), sample(track == 2)];
        let header = FragmentHeader {
            sequence,
            decode_time,
            wall: WallUs::new(1_000_000),
        };
        let encoded = encode_fragment(&header, &samples).unwrap();
        let mut bytes = Vec::new();
        for slice in encoded.io_slices(&samples) {
            bytes.extend_from_slice(&slice);
        }
        if track != 1 {
            retrack_fragment(&mut bytes, track).unwrap();
        }
        bytes
    }

    /// The init segment of an export whose picture presents `duration_ms`
    /// from `media_time` ticks into its media.
    fn init(media_time: u64, duration_ms: u64) -> Vec<u8> {
        let entry = Bytes::from_static(b"\0\0\0\x10hvc1\0\0\0\0\0\0\0\0");
        let entry = SampleEntry::new(entry, "hvc1".into(), 16, 16);
        with_edit_list(&build_init_segment(&entry), media_time, duration_ms).unwrap()
    }

    /// An export of four seconds from half a second into its media: three
    /// fragments of the picture, of two seconds, two seconds, and half a
    /// second, each followed by its sound.
    fn export() -> Vec<Vec<u8>> {
        vec![
            init(45_000, 4_000),
            fragment(1, 1, 0, 180_000),
            fragment(2, 2, 0, 180_000),
            fragment(1, 3, 180_000, 180_000),
            fragment(2, 4, 180_000, 180_000),
            fragment(1, 5, 360_000, 45_000),
            fragment(2, 6, 360_000, 44_000),
        ]
    }

    /// The check of the file `parts` make, scanned with every checksum
    /// verified and at most `limit` fragments.
    fn checked_within(parts: &[Vec<u8>], limit: usize) -> Result<(), ExportFault> {
        let file = parts.concat();
        let options = ScanOptions {
            verify_crc: true,
            collect_samples: false,
        };
        let report = scan_with_limit(Cursor::new(&file), options, limit).unwrap();
        check(&file[..report.init_len as usize], &report)
    }

    /// The check of the file `parts` make.
    fn checked(parts: &[Vec<u8>]) -> Result<(), ExportFault> {
        checked_within(parts, 1_000)
    }

    /// The offset of the part `index` in the file `parts` make.
    fn offset(parts: &[Vec<u8>], index: usize) -> u64 {
        parts[..index].iter().map(|part| part.len() as u64).sum()
    }

    #[test]
    fn a_whole_export_passes() {
        assert_eq!(checked(&export()), Ok(()));
    }

    #[test]
    fn a_picture_that_ends_within_a_millisecond_of_its_declared_end_passes() {
        // The daemon rounds the length up to a millisecond: 89 ticks at most.
        let mut parts = export();
        parts[5] = fragment(1, 5, 360_000, 44_912);
        assert_eq!(checked(&parts), Ok(()));
    }

    #[test]
    fn a_picture_that_ends_a_millisecond_before_its_declared_end_ends_early() {
        let mut parts = export();
        parts[5] = fragment(1, 5, 360_000, 44_910);
        let fault = ExportFault::EndsEarly {
            held_ms: 3_999,
            declared_ms: 4_000,
        };
        assert_eq!(checked(&parts), Err(fault));
    }

    #[test]
    fn an_export_cut_before_its_last_picture_fragment_ends_early() {
        let parts = export();
        let fault = ExportFault::EndsEarly {
            held_ms: 3_500,
            declared_ms: 4_000,
        };
        assert_eq!(checked(&parts[..5]), Err(fault));
    }

    #[test]
    fn an_export_of_its_init_segment_alone_holds_nothing() {
        let parts = export();
        let fault = ExportFault::EndsEarly {
            held_ms: 0,
            declared_ms: 4_000,
        };
        assert_eq!(checked(&parts[..1]), Err(fault));
    }

    #[test]
    fn sound_past_the_end_of_the_picture_does_not_stand_for_it() {
        let mut parts = export();
        parts.remove(5);
        parts.push(fragment(2, 7, 404_000, 90_000));
        let fault = ExportFault::EndsEarly {
            held_ms: 3_500,
            declared_ms: 4_000,
        };
        assert_eq!(checked(&parts), Err(fault));
    }

    /// The limit the module names: the picture is whole, so the check has
    /// nothing to hold the sound to.
    #[test]
    fn a_cut_that_removes_only_the_sound_after_the_last_picture_fragment_passes() {
        let parts = export();
        assert_eq!(checked(&parts[..6]), Ok(()));
    }

    #[test]
    fn an_export_cut_inside_a_fragment_is_damaged_where_the_fragment_starts() {
        let parts = export();
        let mut file = parts.clone();
        let last = file.len() - 1;
        file[last].truncate(40);
        let fault = ExportFault::Damaged {
            offset: offset(&parts, 6),
        };
        assert_eq!(checked(&file), Err(fault));
    }

    #[test]
    fn an_export_with_a_changed_byte_is_damaged_at_its_fragment() {
        let parts = export();
        let mut file = parts.clone();
        let middle = file[3].len() - 40;
        file[3][middle] ^= 1;
        let fault = ExportFault::Damaged {
            offset: offset(&parts, 3),
        };
        assert_eq!(checked(&file), Err(fault));
    }

    #[test]
    fn a_file_that_is_no_mp4_is_damaged_at_its_start() {
        let file = vec![b"<html>not an export</html>".to_vec()];
        assert_eq!(checked(&file), Err(ExportFault::Damaged { offset: 0 }));
    }

    #[test]
    fn an_export_without_an_edit_list_does_not_say_how_long_it_is() {
        let entry = Bytes::from_static(b"\0\0\0\x10hvc1\0\0\0\0\0\0\0\0");
        let entry = SampleEntry::new(entry, "hvc1".into(), 16, 16);
        let mut parts = export();
        parts[0] = build_init_segment(&entry).to_vec();
        assert_eq!(checked(&parts), Err(ExportFault::NoLength));
    }

    #[test]
    fn an_export_of_more_fragments_than_the_scan_reads_is_refused_as_such() {
        assert_eq!(
            checked_within(&export(), 5),
            Err(ExportFault::TooManyFragments)
        );
    }

    #[test]
    fn an_export_of_as_many_fragments_as_the_scan_reads_passes() {
        assert_eq!(checked_within(&export(), 6), Ok(()));
    }

    /// A length whose ticks pass what 64 bits count. Wrapped, it would be 74
    /// ticks, which the picture covers.
    #[test]
    fn a_length_past_the_range_of_ticks_ends_early() {
        let length = 204_963_823_041_217_241;
        let mut parts = export();
        parts[0] = init(45_000, length);
        let fault = ExportFault::EndsEarly {
            held_ms: 4_000,
            declared_ms: length,
        };
        assert_eq!(checked(&parts), Err(fault));
    }

    /// An end whose ticks pass what 64 bits count. Wrapped, it would be 81
    /// ticks, which the picture passes.
    #[test]
    fn a_declared_end_past_the_range_of_ticks_ends_early() {
        let length = 102_481_911_520_608_621;
        let mut parts = export();
        parts[0] = init(i64::MAX.cast_unsigned(), length);
        let fault = ExportFault::EndsEarly {
            held_ms: 0,
            declared_ms: length,
        };
        assert_eq!(checked(&parts), Err(fault));
    }

    /// A picture whose end passes what 64 bits count. Saturated, it lies past
    /// the declared end, so the export passes.
    #[test]
    fn a_picture_that_ends_past_the_range_of_ticks_passes() {
        let mut parts = export();
        parts[5] = fragment(1, 5, u64::MAX - 1_000, 180_000);
        assert_eq!(checked(&parts), Ok(()));
    }

    #[test]
    fn each_fault_has_the_text_a_viewer_shows() {
        let texts = [
            ExportFault::Damaged { offset: 812 }.to_string(),
            ExportFault::TooManyFragments.to_string(),
            ExportFault::NoLength.to_string(),
            ExportFault::EndsEarly {
                held_ms: 3_500,
                declared_ms: 4_000,
            }
            .to_string(),
        ];
        assert_eq!(
            texts,
            [
                "the export is damaged at byte 812",
                "the export has more fragments than a check reads",
                "the export does not say how long it is",
                "the export ends early: it holds 3500 ms of 4000 ms",
            ]
        );
    }

    /// The plain scan of the crate reads an export too, so a caller may use
    /// either.
    #[test]
    fn the_scan_without_a_limit_reads_an_export() {
        let file = export().concat();
        let report = scan(Cursor::new(&file), ScanOptions::default()).unwrap();
        assert_eq!(check(&file[..report.init_len as usize], &report), Ok(()));
    }
}
