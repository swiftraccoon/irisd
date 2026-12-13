//! The export of a recording, as Swift asks for one. It gives the range
//! between the two marks a person sets on a timeline. It gives the request
//! of the MP4 of that range with the check of its answer, and the name of
//! its file. The example of [`export_window`] reads a range, and the example
//! of [`ApiOrigin::export`] asks for its export.

use std::fs::File;
use std::io::{self, Read as _, Seek as _, SeekFrom};
use std::sync::Arc;

use iris_client::api::{Call, answer};
use iris_client::export_file::ExportFault;
use iris_client::{export_file, playback};
use iris_core::id::{CameraId, StreamKind};
use iris_core::time::WallUs;
use iris_mp4::reader::{ScanOptions, ScanReport, scan_with_limit};

use crate::error::ClientError;
use crate::origin::ApiOrigin;
use crate::request::{AnswerHead, HttpRequest};
use crate::window::TimeWindow;

#[uniffi::export]
impl ApiOrigin {
    /// The request of the MP4 export of `window` of the stream `kind` of
    /// `camera`, as [`export`](iris_client::origin::ApiOrigin::export) of
    /// `iris-client` builds it. The export of a main stream holds the
    /// recorded sound of the camera as a second track.
    ///
    /// # Errors
    ///
    /// [`ClientError::Answer`] when `camera` is no camera id.
    ///
    /// # Example
    ///
    /// ```
    /// use iris_ffi::{
    ///     AnswerHead, ApiOrigin, BodyRead, ClientError, StreamKind, TimeWindow,
    /// };
    ///
    /// let origin = ApiOrigin::parse("https://nvr.example:8443")?;
    /// let window = TimeWindow::new(0, 60_000_000)?;
    /// let export = origin.export("cam1", StreamKind::Main, &window)?;
    /// assert_eq!(
    ///     export.url(),
    ///     "https://nvr.example:8443/api/cameras/cam1/export.mp4?from=0&to=60000000"
    /// );
    /// // The check of an export reads its head alone: the body is the file.
    /// let mp4 = Some("video/mp4".to_owned());
    /// assert_eq!(export.body_to_read(200, mp4.clone()), BodyRead::Nothing);
    /// let head = AnswerHead {
    ///     status: 200,
    ///     content_type: mp4,
    ///     final_url: export.url(),
    /// };
    /// origin.check_export(&head, None)?;
    /// # Ok::<(), ClientError>(())
    /// ```
    pub fn export(
        &self,
        camera: &str,
        kind: StreamKind,
        window: &TimeWindow,
    ) -> Result<Arc<HttpRequest>, ClientError> {
        let camera = CameraId::try_new(camera)?;
        let request = self.0.export(&camera, kind, window.0);
        Ok(Arc::new(HttpRequest::new(request)))
    }

    /// Checks the head of the answer to [`ApiOrigin::export`], as
    /// [`answer::export`] of `iris-client` checks it: 200 and the content
    /// type `video/mp4`. `body` is what the transport read of the body by
    /// the rule of the request: the message of a refusal, or nothing. The
    /// transport keeps the body of an answer that passes in a file. The
    /// example of [`ApiOrigin::export`] checks a head.
    ///
    /// # Errors
    ///
    /// [`ClientError::Answer`] for an answer from another origin or of
    /// another content type, and [`ClientError::Refused`] for any status but
    /// 200, with the message of the daemon when it gave one.
    #[expect(
        clippy::needless_pass_by_value,
        reason = "UniFFI lifts each argument by value"
    )]
    pub fn check_export(
        &self,
        head: &AnswerHead,
        body: Option<Vec<u8>>,
    ) -> Result<(), ClientError> {
        head.checked(Call::Export, body.as_deref(), |answer| {
            answer::export(&self.0, answer)
        })
    }
}

/// The file name of an export of the stream `kind` of `camera` that starts
/// at `from`, as [`export_name`](playback::export_name) of `iris-client`
/// gives it: the camera, the kind, and the start in UTC to the second.
///
/// # Errors
///
/// [`ClientError::Answer`] when `camera` is no camera id.
///
/// # Example
///
/// ```
/// use iris_core::time::WallUs;
/// use iris_ffi::{ClientError, StreamKind, export_name};
///
/// // 2026-11-01 00:00:00 UTC.
/// let from = WallUs::new(1_793_491_200_000_000);
/// let name = export_name("cam1", StreamKind::Main, from)?;
/// assert_eq!(name, "cam1-main-20261101T000000Z.mp4");
/// # Ok::<(), ClientError>(())
/// ```
#[uniffi::export]
pub fn export_name(camera: &str, kind: StreamKind, from: WallUs) -> Result<String, ClientError> {
    let camera = CameraId::try_new(camera)?;
    Ok(playback::export_name(&camera, kind, from))
}

/// The export range of the marks `mark_in` and `mark_out`, as
/// [`export_window`](iris_client::playback::export_window) of `iris-client`
/// gives it. It is `None` unless both are set and the out mark is after the
/// in mark, and otherwise the window between the marks.
///
/// # Errors
///
/// [`ClientError::Answer`] with "time range exceeds seven days" for marks
/// further apart than that.
///
/// # Example
///
/// ```
/// use iris_core::time::WallUs;
/// use iris_ffi::{ClientError, export_window};
///
/// let (mark_in, mark_out) = (WallUs::new(1_000_000), WallUs::new(91_000_000));
/// let range = export_window(Some(mark_in), Some(mark_out))?;
/// let ends = range.map(|range| (range.from_us(), range.to_us()));
/// assert_eq!(ends, Some((1_000_000, 91_000_000)));
/// // One mark alone is no range.
/// assert!(export_window(Some(mark_in), None)?.is_none());
/// # Ok::<(), ClientError>(())
/// ```
#[uniffi::export]
pub fn export_window(
    mark_in: Option<WallUs>,
    mark_out: Option<WallUs>,
) -> Result<Option<Arc<TimeWindow>>, ClientError> {
    let Some(range) = playback::export_window(mark_in, mark_out) else {
        return Ok(None);
    };
    Ok(Some(Arc::new(TimeWindow(range?))))
}

/// The most fragments the scan of an export reads: more than a day of a
/// picture with its sound holds, when each has a fragment every sixth of a
/// second. The scan holds about a hundred bytes for each fragment.
const MAX_EXPORT_FRAGMENTS: usize = 1 << 20;

const _: () = assert!(
    MAX_EXPORT_FRAGMENTS >= 2 * 6 * 86_400,
    "the scan reads a fragment of each of two tracks every sixth of a second, for a day"
);

/// The most bytes of the init segment of an export that the check reads. An
/// init segment holds the description of each track and no sample: the
/// parameter sets of a picture, the `AudioSpecificConfig` of a sound, and an
/// edit for each. The bound is far above that, so that it refuses no export
/// the daemon builds. The daemon serves no recording whose init segment
/// passes 4 MiB (`MAX_INIT_BYTES`, `crates/iris-api/src/hls.rs`). An export
/// describes the tracks of two recordings at most, a picture and its sound,
/// and a mebibyte more covers the boxes around them.
const MAX_EXPORT_INIT_BYTES: u32 = 9 << 20;

const _: () = assert!(
    MAX_EXPORT_INIT_BYTES > 2 * (4 << 20),
    "an export describes two tracks, each from an init segment of 4 MiB at most"
);

/// Checks that the file at `path` is a whole export of a picture, as
/// [`export_file::check`] of `iris-client` checks its scan. The binding reads
/// the file, with the checksum of every fragment verified, and `iris-client`
/// holds the rule. A download can end without an error when the daemon cut
/// the body short (`docs/research/15-apple-clients.md` §3.11), so a viewer
/// keeps a file only once this passes. The call reads the whole file, and
/// Swift makes it off the main thread.
///
/// A file whose init segment is longer than 9 MiB is no export of the
/// daemon. It is refused as a file damaged at its first byte, and its init
/// segment is not read into memory.
///
/// # Errors
///
/// [`ClientError::File`] with the text of the [`ExportFault`], or with
/// "reading the export failed" and the error of the system.
///
/// # Example
///
/// ```
/// use iris_ffi::check_export_file;
///
/// let missing = std::env::temp_dir().join("iris-ffi-no-such-export.mp4");
/// let refused = check_export_file(missing.to_string_lossy().into_owned());
/// let shown = refused.err().map(|refusal| refusal.to_string());
/// let unread = "reading the export failed: ";
/// assert!(shown.is_some_and(|text| text.starts_with(unread)));
/// ```
#[uniffi::export]
#[expect(
    clippy::needless_pass_by_value,
    reason = "UniFFI lifts each argument by value"
)]
pub fn check_export_file(path: String) -> Result<(), ClientError> {
    check_file_within(&path, MAX_EXPORT_FRAGMENTS)
}

/// [`check_export_file`] with a scan of at most `limit` fragments.
fn check_file_within(path: &str, limit: usize) -> Result<(), ClientError> {
    // The init segment and the scan of the file, or nothing for a file
    // whose init segment passes the bound, which is not read.
    let read = |path: &str| -> io::Result<Option<(Vec<u8>, ScanReport)>> {
        let mut file = File::open(path)?;
        let options = ScanOptions {
            verify_crc: true,
            collect_samples: false,
        };
        let report = scan_with_limit(&file, options, limit)?;
        if report.init_len > MAX_EXPORT_INIT_BYTES {
            return Ok(None);
        }
        let mut init = Vec::new();
        file.seek(SeekFrom::Start(0))?;
        file.take(u64::from(report.init_len))
            .read_to_end(&mut init)?;
        Ok(Some((init, report)))
    };
    let read = read(path).map_err(|error| ClientError::File {
        message: format!("reading the export failed: {error}"),
    })?;
    // The scan takes any `ftyp` and `moov` as an init segment. One past the
    // bound is that of no export, so no byte of the file counts as sound.
    let Some((init, report)) = read else {
        return Err(ExportFault::Damaged { offset: 0 }.into());
    };
    Ok(export_file::check(&init, &report)?)
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU32, Ordering};

    use bytes::Bytes;
    use iris_client::api::BodyRead;
    use iris_mp4::export::with_edit_list;
    use iris_mp4::fragment::{FragmentHeader, Sample, encode_fragment};
    use iris_mp4::init::{SampleEntry, build_init_segment};

    use super::*;

    /// One fragment of the picture that starts at `decode_time` and lasts
    /// `duration` ticks.
    fn fragment(sequence: u32, decode_time: u64, duration: u32) -> Vec<u8> {
        let samples = [Sample {
            data: Bytes::from_static(&[7; 32]),
            duration,
            is_sync: true,
        }];
        let header = FragmentHeader {
            sequence,
            decode_time,
            wall: WallUs::new(1_000_000),
        };
        let encoded = encode_fragment(&header, &samples).expect("a fragment");
        let mut bytes = Vec::new();
        for slice in encoded.io_slices(&samples) {
            bytes.extend_from_slice(&slice);
        }
        bytes
    }

    /// An export of four seconds: its init segment and two fragments of two
    /// seconds.
    fn export() -> Vec<Vec<u8>> {
        let entry = Bytes::from_static(b"\0\0\0\x10hvc1\0\0\0\0\0\0\0\0");
        let entry = SampleEntry::new(entry, "hvc1".into(), 16, 16);
        let init = with_edit_list(&build_init_segment(&entry), 0, 4_000).expect("an init");
        vec![init, fragment(1, 0, 180_000), fragment(2, 180_000, 180_000)]
    }

    /// A file of a test, removed when the test ends.
    struct Kept(PathBuf);

    impl Kept {
        /// A file that holds `bytes`.
        fn holding(bytes: &[u8]) -> Self {
            static NEXT: AtomicU32 = AtomicU32::new(0);
            let name = format!(
                "iris-ffi-export-{}-{}.mp4",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            );
            let path = std::env::temp_dir().join(name);
            fs::write(&path, bytes).expect("a file");
            Self(path)
        }

        /// The path, as Swift hands one over.
        fn path(&self) -> String {
            self.0.to_string_lossy().into_owned()
        }
    }

    impl Drop for Kept {
        fn drop(&mut self) {
            let _ = fs::remove_file(&self.0);
        }
    }

    /// The text of the refusal of the file that `parts` make, or nothing
    /// when the file passes.
    fn file_refusal(parts: &[Vec<u8>]) -> Option<String> {
        let file = Kept::holding(&parts.concat());
        check_export_file(file.path())
            .err()
            .map(|refusal| refusal.to_string())
    }

    #[test]
    fn a_whole_export_file_passes() {
        assert_eq!(file_refusal(&export()), None);
    }

    #[test]
    fn an_export_file_cut_at_a_fragment_ends_early() {
        assert_eq!(
            file_refusal(&export()[..2]).as_deref(),
            Some("the export ends early: it holds 2000 ms of 4000 ms")
        );
    }

    #[test]
    fn an_export_file_cut_inside_a_fragment_is_damaged() {
        let mut parts = export();
        let start = parts[0].len() + parts[1].len();
        parts[2].truncate(40);
        assert_eq!(
            file_refusal(&parts),
            Some(format!("the export is damaged at byte {start}"))
        );
    }

    #[test]
    fn an_export_file_with_a_changed_byte_fails_its_checksum() {
        let mut parts = export();
        let start = parts[0].len();
        let last = parts[1].len() - 40;
        parts[1][last] ^= 1;
        assert_eq!(
            file_refusal(&parts),
            Some(format!("the export is damaged at byte {start}"))
        );
    }

    #[test]
    fn an_empty_file_is_no_export() {
        assert_eq!(
            file_refusal(&[]).as_deref(),
            Some("the export is damaged at byte 0")
        );
    }

    #[test]
    fn a_file_that_is_not_there_is_refused_as_unread() {
        let gone = Kept::holding(b"");
        let path = gone.path();
        drop(gone);
        let refused = check_export_file(path).expect_err("a refusal");
        assert!(matches!(refused, ClientError::File { .. }), "{refused:?}");
        let text = refused.to_string();
        assert!(text.starts_with("reading the export failed: "), "{text}");
    }

    #[test]
    fn a_fault_of_the_file_crosses_as_a_file_refused() {
        let file = Kept::holding(&export()[..2].concat());
        let refused = check_export_file(file.path()).expect_err("a refusal");
        assert!(matches!(refused, ClientError::File { .. }), "{refused:?}");
    }

    /// The parts of [`export`] with a `free` box at the end of the `moov` of
    /// the init segment, which makes the init segment `len` bytes long.
    fn export_with_init_of(len: usize) -> Vec<Vec<u8>> {
        let size = |at: &[u8]| -> usize {
            let size: [u8; 4] = at[..4].try_into().expect("four bytes");
            u32::from_be_bytes(size) as usize
        };
        let mut parts = export();
        let init = &mut parts[0];
        let moov = size(init);
        assert_eq!(moov + size(&init[moov..]), init.len());
        let padding = u32::try_from(len - init.len()).expect("a padding of 32 bits");
        let grown = u32::try_from(len - moov).expect("a box of 32 bits");
        init[moov..moov + 4].copy_from_slice(&grown.to_be_bytes());
        init.extend_from_slice(&padding.to_be_bytes());
        init.extend_from_slice(b"free");
        init.resize(len, 0);
        parts
    }

    #[test]
    fn an_export_file_with_an_init_segment_as_long_as_the_bound_passes() {
        let parts = export_with_init_of(MAX_EXPORT_INIT_BYTES as usize);
        assert_eq!(file_refusal(&parts), None);
    }

    #[test]
    fn an_export_file_with_an_init_segment_past_the_bound_is_no_export() {
        let parts = export_with_init_of(MAX_EXPORT_INIT_BYTES as usize + 1);
        assert_eq!(
            file_refusal(&parts).as_deref(),
            Some("the export is damaged at byte 0")
        );
    }

    #[test]
    fn an_export_file_of_more_fragments_than_the_scan_reads_is_refused() {
        let file = Kept::holding(&export().concat());
        let refused = check_file_within(&file.path(), 1).err();
        assert_eq!(
            refused.map(|refusal| refusal.to_string()).as_deref(),
            Some("the export has more fragments than a check reads")
        );
    }

    #[test]
    fn an_export_file_of_as_many_fragments_as_the_scan_reads_passes() {
        let file = Kept::holding(&export().concat());
        assert_eq!(check_file_within(&file.path(), 2), Ok(()));
    }

    /// The origin of these tests.
    fn origin() -> Arc<ApiOrigin> {
        ApiOrigin::parse("https://nvr.example:8443").expect("an origin")
    }

    /// The first minute of time.
    fn minute() -> Arc<TimeWindow> {
        TimeWindow::new(0, 60_000_000).expect("a window")
    }

    /// The URL that the export of the main stream of `cam1` is asked at.
    const URL: &str = "https://nvr.example:8443/api/cameras/cam1/export.mp4\
                       ?from=0&to=60000000";

    /// The head of an answer with `status` and `content_type` from [`URL`].
    fn head(status: u16, content_type: &str) -> AnswerHead {
        AnswerHead {
            status,
            content_type: Some(content_type.to_owned()),
            final_url: URL.to_owned(),
        }
    }

    /// The text of the refusal of an export answer, or nothing when it
    /// passes.
    fn refusal(head: &AnswerHead, body: Option<&str>) -> Option<String> {
        let body = body.map(|body| body.as_bytes().to_vec());
        origin()
            .check_export(head, body)
            .err()
            .map(|refusal| refusal.to_string())
    }

    #[test]
    fn the_export_of_a_main_stream_is_asked_of_its_camera_for_the_window() {
        let request = origin().export("cam1", StreamKind::Main, &minute());
        assert_eq!(request.map(|request| request.url()).as_deref(), Ok(URL));
    }

    #[test]
    fn the_export_of_a_sub_stream_is_asked_of_the_stream() {
        let request = origin().export("cam1", StreamKind::Sub, &minute());
        assert_eq!(
            request.map(|request| request.url()).as_deref(),
            Ok("https://nvr.example:8443/api/streams/cam1/sub/export.mp4?from=0&to=60000000")
        );
    }

    #[test]
    fn an_export_is_asked_with_get() {
        let request = origin().export("cam1", StreamKind::Main, &minute());
        assert_eq!(
            request.map(|request| request.method()).as_deref(),
            Ok("GET")
        );
    }

    #[test]
    fn a_text_that_is_no_camera_id_gives_no_export_request() {
        let refused = origin().export("Front Door", StreamKind::Main, &minute());
        assert_eq!(
            refused.err().map(|refusal| refusal.to_string()).as_deref(),
            Some("camera id \"Front Door\" must be 1-32 characters from [a-z0-9_-]")
        );
    }

    #[test]
    fn none_of_the_body_of_an_export_is_read_before_its_check() {
        let request = origin()
            .export("cam1", StreamKind::Main, &minute())
            .expect("a request");
        let read = request.body_to_read(200, Some("video/mp4".to_owned()));
        assert_eq!(read, BodyRead::Nothing);
    }

    #[test]
    fn the_message_of_a_refused_export_is_read() {
        let request = origin()
            .export("cam1", StreamKind::Main, &minute())
            .expect("a request");
        let read = request.body_to_read(404, Some("application/json".to_owned()));
        assert_eq!(
            read,
            BodyRead::Message {
                max_bytes: 16 << 10
            }
        );
    }

    #[test]
    fn an_export_of_200_that_is_an_mp4_passes() {
        assert_eq!(refusal(&head(200, "video/mp4"), None), None);
    }

    #[test]
    fn an_export_of_another_content_type_is_refused() {
        let refused = refusal(&head(200, "text/html"), None);
        assert_eq!(refused.as_deref(), Some("response is not video/mp4"));
    }

    #[test]
    fn an_export_refused_with_404_keeps_the_message_of_the_daemon() {
        let refused = origin()
            .check_export(
                &head(404, "application/json"),
                Some(br#"{"error":"not found"}"#.to_vec()),
            )
            .expect_err("a refusal");
        assert_eq!(
            refused,
            ClientError::Refused {
                status: 404,
                message: "requesting the export failed with 404 Not Found: not found".to_owned(),
            }
        );
    }

    #[test]
    fn an_export_refused_without_a_message_keeps_its_status() {
        let refused = refusal(&head(401, "application/json"), None);
        assert_eq!(
            refused.as_deref(),
            Some("requesting the export failed with 401 Unauthorized")
        );
    }

    #[test]
    fn an_export_answered_from_another_origin_is_refused() {
        let head = AnswerHead {
            final_url: "https://other.example/api/cameras/cam1/export.mp4".to_owned(),
            ..head(200, "video/mp4")
        };
        assert_eq!(
            refusal(&head, None).as_deref(),
            Some("the answer to requesting the export came from another origin")
        );
    }

    #[test]
    fn an_export_name_names_the_stream_at_its_utc_start() {
        let name = export_name("cam1", StreamKind::Sub, WallUs::new(1_793_571_648_056_937));
        assert_eq!(name.as_deref(), Ok("cam1-sub-20261101T222048Z.mp4"));
    }

    #[test]
    fn a_text_that_is_no_camera_id_gives_no_export_name() {
        let refused = export_name("Front Door", StreamKind::Main, WallUs::new(0));
        assert_eq!(
            refused.err().map(|refusal| refusal.to_string()).as_deref(),
            Some("camera id \"Front Door\" must be 1-32 characters from [a-z0-9_-]")
        );
    }

    /// Microseconds in seven days.
    const SEVEN_DAYS_US: i64 = 7 * 86_400 * 1_000_000;

    /// The ends of the export range of two marks, each in microseconds.
    fn range(mark_in: Option<i64>, mark_out: Option<i64>) -> Option<(i64, i64)> {
        export_window(mark_in.map(WallUs::new), mark_out.map(WallUs::new))
            .expect("no refusal")
            .map(|range| (range.from_us(), range.to_us()))
    }

    #[test]
    fn two_marks_in_order_give_the_window_between_them() {
        assert_eq!(range(Some(5), Some(9)), Some((5, 9)));
    }

    #[test]
    fn no_marks_give_no_range() {
        assert_eq!(range(None, None), None);
    }

    #[test]
    fn an_in_mark_alone_gives_no_range() {
        assert_eq!(range(Some(5), None), None);
    }

    #[test]
    fn an_out_mark_alone_gives_no_range() {
        assert_eq!(range(None, Some(9)), None);
    }

    #[test]
    fn an_out_mark_at_the_in_mark_gives_no_range() {
        assert_eq!(range(Some(5), Some(5)), None);
    }

    #[test]
    fn an_out_mark_before_the_in_mark_gives_no_range() {
        assert_eq!(range(Some(9), Some(5)), None);
    }

    #[test]
    fn marks_seven_days_apart_give_their_window() {
        assert_eq!(
            range(Some(0), Some(SEVEN_DAYS_US)),
            Some((0, SEVEN_DAYS_US))
        );
    }

    #[test]
    fn marks_further_apart_than_seven_days_are_refused_with_the_text_to_show() {
        let (mark_in, mark_out) = (WallUs::new(0), WallUs::new(SEVEN_DAYS_US + 1));
        let refused = export_window(Some(mark_in), Some(mark_out)).expect_err("a refusal");
        assert!(matches!(refused, ClientError::Answer { .. }), "{refused:?}");
        assert_eq!(refused.to_string(), "time range exceeds seven days");
    }
}
