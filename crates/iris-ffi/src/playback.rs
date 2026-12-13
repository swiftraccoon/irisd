//! A recorded window as a player takes it, as Swift asks it: the request and
//! the check of a VOD playlist, and the selection of the bodies a player is
//! handed.

use std::sync::Arc;

use iris_client::api::{self, Call, answer};
use iris_client::playback::{self, PlaybackSnapshot};
use iris_client::vod::PlaybackFragment;
use iris_core::id::{CameraId, StreamKind};
use uniffi::Object;

use crate::error::ClientError;
use crate::origin::ApiOrigin;
use crate::request::{AnswerHead, HttpRequest};
use crate::window::TimeWindow;

/// The VOD playlist of a window, checked: the [`VodPlaylist`](api::VodPlaylist)
/// of `iris-client` behind an object. Its references are absolute URLs on
/// the API origin, and its timing is read. Only
/// [`ApiOrigin::check_vod_playlist`] makes one, and a [`PlaybackSelection`]
/// takes it. The example on [`PlaybackSelection`] makes one of each.
///
/// The daemon answers a window in which nothing was recorded with 404, so a
/// viewer reads that from the segments of the window and asks for no
/// playlist.
#[derive(Debug, Object)]
pub struct VodPlaylist(api::VodPlaylist);

/// The bodies a player is handed for one recorded window, each under its
/// name: the selection of `iris-client`
/// ([`playback::PlaybackSelection`]), taken apart once, behind an object.
/// Without sound the entry is the video playlist. With sound the entry is
/// the multivariant playlist of the two,
/// which names the video playlist and the audio playlist beside itself.
///
/// The bodies stay the same however often a player asks. The `Debug` output
/// shows no body, whose references carry media capabilities.
///
/// # Example
///
/// ```
/// use iris_ffi::{AnswerHead, ApiOrigin, ClientError, PlaybackSelection};
/// use iris_ffi::{StreamKind, TimeWindow};
///
/// let origin = ApiOrigin::parse("https://nvr.example:8443")?;
/// let window = TimeWindow::new(0, 60_000_000)?;
/// let head = AnswerHead {
///     status: 200,
///     content_type: Some("application/vnd.apple.mpegurl".to_owned()),
///     final_url: origin.vod_playlist("cam1", StreamKind::Sub, &window)?.url(),
/// };
/// // The daemon answers with two seconds recorded from 10 s.
/// let body = "#EXTM3U\n\
///             #IRIS-FRAGMENT:WALL-US=10000000,DURATION-TICKS=180000\n\
///             #EXTINF:2.00000,\n/api/segments/1/file.mp4\n#EXT-X-ENDLIST\n";
/// let video = origin.check_vod_playlist(&head, Some(body.into()), &window)?;
/// let selection = PlaybackSelection::new(&video, None);
/// assert_eq!(selection.names(), ["vod.m3u8"]);
/// assert!(!selection.has_audio());
/// let entry = selection.body(&selection.entry()).unwrap_or_default();
/// let entry = String::from_utf8_lossy(&entry);
/// assert!(entry.contains("\nhttps://nvr.example:8443/api/segments/1/file.mp4\n"));
/// # Ok::<(), ClientError>(())
/// ```
#[derive(Debug, Object)]
pub struct PlaybackSelection {
    /// The fragments of the video playlist in served order, which a
    /// timeline maps through.
    pub(crate) fragments: Vec<PlaybackFragment>,
    snapshot: PlaybackSnapshot,
}

#[uniffi::export]
impl PlaybackSelection {
    /// The selection of `video`, played with `audio` when there is one, as
    /// [`PlaybackSelection::new`](playback::PlaybackSelection::new) of
    /// `iris-client` makes it. Each playlist is copied, so a playlist makes
    /// more than one selection. The example on [`PlaybackSelection`] makes
    /// one.
    #[must_use]
    #[uniffi::constructor]
    pub fn new(video: &VodPlaylist, audio: Option<Arc<VodPlaylist>>) -> Arc<Self> {
        let audio = audio.map(|audio| audio.0.clone());
        let selection = playback::PlaybackSelection::new(video.0.clone(), audio);
        let (fragments, snapshot) = selection.into_parts();
        Arc::new(Self {
            fragments,
            snapshot,
        })
    }

    /// The name of the body a player opens, `vod.m3u8`. The example on
    /// [`PlaybackSelection`] reads it.
    #[must_use]
    pub fn entry(&self) -> String {
        PlaybackSnapshot::ENTRY.to_owned()
    }

    /// Each name the selection holds: the entry first, and with sound the
    /// video playlist and then the audio playlist. The example on
    /// [`PlaybackSelection`] lists them.
    #[must_use]
    pub fn names(&self) -> Vec<String> {
        self.snapshot
            .iter()
            .map(|(name, _)| name.to_owned())
            .collect()
    }

    /// The body named `name`, copied, or nothing for a name the selection
    /// does not hold. A name matches whole and in its letter case. The
    /// example on [`PlaybackSelection`] reads the entry.
    #[must_use]
    pub fn body(&self, name: &str) -> Option<Vec<u8>> {
        self.snapshot
            .body(name)
            .map(|body| body.as_bytes().to_vec())
    }

    /// Whether the entry is a multivariant playlist with the recorded sound
    /// of the window, so that the player plays sound. The example on
    /// [`PlaybackSelection`] reads it.
    #[must_use]
    pub fn has_audio(&self) -> bool {
        self.snapshot.has_audio()
    }
}

#[uniffi::export]
impl ApiOrigin {
    /// The request of the VOD playlist of the stream `kind` of `camera` for
    /// `window`, `GET /api/streams/{camera}/{kind}/hls/vod.m3u8`, as
    /// [`vod_playlist`](iris_client::origin::ApiOrigin::vod_playlist) of
    /// `iris-client` builds it. `camera` is the id of a camera of the list,
    /// as text. The example on [`PlaybackSelection`] builds one.
    ///
    /// # Errors
    ///
    /// [`ClientError::Answer`] when `camera` is no camera id, with the text
    /// of the refusal of `iris-core`.
    pub fn vod_playlist(
        &self,
        camera: &str,
        kind: StreamKind,
        window: &TimeWindow,
    ) -> Result<Arc<HttpRequest>, ClientError> {
        let camera = CameraId::try_new(camera)?;
        let request = self.0.vod_playlist(&camera, kind, window.0);
        Ok(Arc::new(HttpRequest::new(request)))
    }

    /// Checks the answer to [`ApiOrigin::vod_playlist`] for `window`, as
    /// [`answer::vod_playlist`] of `iris-client` does. It reads the timing
    /// of the playlist and makes each of its references an absolute URL on
    /// this origin. `head` and `body` are those of
    /// [`ApiOrigin::check_cameras`]. The example on [`PlaybackSelection`]
    /// checks one.
    ///
    /// # Errors
    ///
    /// The refusals of [`ApiOrigin::check_cameras`], for this call. A
    /// playlist that breaks a rule of `iris-client` is a
    /// [`ClientError::Answer`]: a reference on another origin, a fragment
    /// outside the window, or a tag the daemon does not write.
    #[expect(
        clippy::needless_pass_by_value,
        reason = "UniFFI lifts each argument by value"
    )]
    pub fn check_vod_playlist(
        &self,
        head: &AnswerHead,
        body: Option<Vec<u8>>,
        window: &TimeWindow,
    ) -> Result<Arc<VodPlaylist>, ClientError> {
        let playlist = head.checked(Call::VodPlaylist, body.as_deref(), |answer| {
            answer::vod_playlist(&self.0, answer, window.0)
        })?;
        Ok(Arc::new(VodPlaylist(playlist)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The origin of these tests.
    fn origin() -> Arc<ApiOrigin> {
        ApiOrigin::parse("https://nvr.example:8443").expect("an origin")
    }

    /// The first minute of time.
    fn minute() -> Arc<TimeWindow> {
        TimeWindow::new(0, 60_000_000).expect("a window")
    }

    /// The URL that the request of the playlist of the stream `kind` of
    /// `cam1` is sent to.
    fn url(kind: &str) -> String {
        format!("https://nvr.example:8443/api/streams/cam1/{kind}/hls/vod.m3u8?from=0&to=60000000")
    }

    /// The head of an answer with `status` to the request of the main
    /// stream, with the content type of a playlist.
    fn head(status: u16) -> AnswerHead {
        AnswerHead {
            status,
            content_type: Some("application/vnd.apple.mpegurl".to_owned()),
            final_url: url("main"),
        }
    }

    /// Two seconds recorded from 10 s and one second from 30 s, as the
    /// daemon writes a playlist, with its media under `path`.
    fn recorded(path: &str) -> String {
        format!(
            "#EXTM3U\n\
             #IRIS-FRAGMENT:WALL-US=10000000,DURATION-TICKS=180000\n\
             #EXTINF:2.00000,\n{path}/1/file.mp4\n\
             #IRIS-FRAGMENT:WALL-US=30000000,DURATION-TICKS=90000\n\
             #EXTINF:1.00000,\n{path}/2/file.mp4\n#EXT-X-ENDLIST\n"
        )
    }

    /// The check of an answer of 200 with `body` for the first minute.
    fn checked(body: &str) -> Result<Arc<VodPlaylist>, ClientError> {
        origin().check_vod_playlist(&head(200), Some(body.as_bytes().to_vec()), &minute())
    }

    /// The playlist of the picture of these tests.
    fn video() -> Arc<VodPlaylist> {
        checked(&recorded("/api/segments")).expect("a playlist")
    }

    /// The playlist of the sound of these tests.
    fn audio() -> Arc<VodPlaylist> {
        checked(&recorded("/api/sound")).expect("a playlist")
    }

    /// The body named `name` of `selection`, as text.
    fn body(selection: &PlaybackSelection, name: &str) -> Option<String> {
        selection
            .body(name)
            .map(|body| String::from_utf8_lossy(&body).into_owned())
    }

    /// The text of the refusal of `result`.
    fn refusal<T>(result: Result<T, ClientError>) -> Option<String> {
        result.err().map(|refusal| refusal.to_string())
    }

    #[test]
    fn the_playlist_is_asked_of_the_stream_for_the_window() {
        let request = origin().vod_playlist("cam1", StreamKind::Main, &minute());
        assert_eq!(request.map(|request| request.url()), Ok(url("main")));
    }

    #[test]
    fn the_playlist_of_the_sound_is_asked_at_its_path() {
        let request = origin().vod_playlist("cam1", StreamKind::Audio, &minute());
        assert_eq!(request.map(|request| request.url()), Ok(url("audio")));
    }

    #[test]
    fn a_text_that_is_no_camera_id_gives_no_request() {
        let refused = origin().vod_playlist("Front Door", StreamKind::Main, &minute());
        assert_eq!(
            refusal(refused).as_deref(),
            Some("camera id \"Front Door\" must be 1-32 characters from [a-z0-9_-]")
        );
    }

    #[test]
    fn a_playlist_without_fragment_timing_is_refused() {
        assert_eq!(
            refusal(checked("#EXTM3U\n#EXT-X-ENDLIST\n")).as_deref(),
            Some("VOD playlist has no fragment timing metadata")
        );
    }

    #[test]
    fn an_answer_that_nothing_was_recorded_keeps_its_status() {
        let mut head = head(404);
        head.content_type = Some("application/json".to_owned());
        let body = br#"{"error":"not found"}"#.to_vec();
        let refused = origin().check_vod_playlist(&head, Some(body), &minute());
        assert!(matches!(
            refused,
            Err(ClientError::Refused { status: 404, .. })
        ));
    }

    #[test]
    fn a_reference_on_another_origin_is_refused() {
        let foreign = recorded("https://other.example/api/segments");
        assert!(matches!(checked(&foreign), Err(ClientError::Answer { .. })));
    }

    #[test]
    fn a_refused_status_keeps_its_number() {
        let body = br#"{"error":"the bearer is not valid"}"#.to_vec();
        let mut head = head(401);
        head.content_type = Some("application/json".to_owned());
        let refused = origin().check_vod_playlist(&head, Some(body), &minute());
        assert_eq!(
            refused.err(),
            Some(ClientError::Refused {
                status: 401,
                message: "fetching the VOD playlist failed with 401 Unauthorized: \
                          the bearer is not valid"
                    .to_owned(),
            })
        );
    }

    #[test]
    fn an_answer_whose_url_is_no_url_is_refused_as_from_another_origin() {
        let mut head = head(200);
        head.final_url = "no url".to_owned();
        let body = recorded("/api/segments").into_bytes();
        let refused = origin().check_vod_playlist(&head, Some(body), &minute());
        assert_eq!(
            refusal(refused).as_deref(),
            Some("VOD playlist response came from another origin")
        );
    }

    #[test]
    fn a_selection_without_sound_holds_the_entry_alone() {
        let selection = PlaybackSelection::new(&video(), None);
        assert_eq!(selection.names(), ["vod.m3u8"]);
    }

    #[test]
    fn the_entry_of_a_selection_is_named_vod_m3u8() {
        assert_eq!(PlaybackSelection::new(&video(), None).entry(), "vod.m3u8");
    }

    #[test]
    fn the_entry_without_sound_is_the_playlist_with_absolute_references() {
        let selection = PlaybackSelection::new(&video(), None);
        let entry = body(&selection, "vod.m3u8").unwrap_or_default();
        assert!(entry.contains("\nhttps://nvr.example:8443/api/segments/2/file.mp4\n"));
    }

    #[test]
    fn a_selection_without_sound_plays_none() {
        assert!(!PlaybackSelection::new(&video(), None).has_audio());
    }

    #[test]
    fn a_selection_without_sound_holds_no_media_playlist() {
        let selection = PlaybackSelection::new(&video(), None);
        assert_eq!(selection.body("video.m3u8"), None);
    }

    #[test]
    fn a_selection_with_sound_holds_three_playlists() {
        let selection = PlaybackSelection::new(&video(), Some(audio()));
        assert_eq!(selection.names(), ["vod.m3u8", "video.m3u8", "audio.m3u8"]);
    }

    #[test]
    fn a_selection_with_sound_plays_it() {
        assert!(PlaybackSelection::new(&video(), Some(audio())).has_audio());
    }

    #[test]
    fn the_entry_with_sound_names_both_media_playlists() {
        let selection = PlaybackSelection::new(&video(), Some(audio()));
        let entry = body(&selection, "vod.m3u8").unwrap_or_default();
        assert!(entry.contains("video.m3u8") && entry.contains("audio.m3u8"));
    }

    #[test]
    fn the_video_playlist_of_a_selection_with_sound_lists_the_picture() {
        let selection = PlaybackSelection::new(&video(), Some(audio()));
        let listed = body(&selection, "video.m3u8").unwrap_or_default();
        assert!(listed.contains("https://nvr.example:8443/api/segments/1/file.mp4"));
    }

    #[test]
    fn the_audio_playlist_of_a_selection_lists_the_sound() {
        let selection = PlaybackSelection::new(&video(), Some(audio()));
        let listed = body(&selection, "audio.m3u8").unwrap_or_default();
        assert!(listed.contains("https://nvr.example:8443/api/sound/1/file.mp4"));
    }

    #[test]
    fn a_name_the_selection_does_not_hold_has_no_body() {
        let selection = PlaybackSelection::new(&video(), Some(audio()));
        assert_eq!(selection.body("/vod.m3u8"), None);
    }

    #[test]
    fn a_playlist_makes_more_than_one_selection() {
        let video = video();
        let first = PlaybackSelection::new(&video, None);
        let second = PlaybackSelection::new(&video, None);
        assert_eq!(first.body("vod.m3u8"), second.body("vod.m3u8"));
    }
}
