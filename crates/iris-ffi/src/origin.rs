//! The origin of the daemon's API, as Swift holds it.

use std::sync::Arc;

use iris_client::api::{Call, Camera, answer};
use iris_client::origin::{self, PlainHttp};
use iris_core::id::{CameraId, StreamKind};
use uniffi::Object;

use crate::error::ClientError;
use crate::request::{AnswerHead, HttpRequest};

/// The origin of the daemon's API, accepted under the policy of the app:
/// `https` at any host, and plain HTTP only on the loopback or at an address
/// of a private or shared range ([`PlainHttp::PrivateAddresses`]). The
/// binding exports no other policy. The example of the [crate](crate) parses
/// one.
#[derive(Debug, Object)]
pub struct ApiOrigin(pub(crate) origin::ApiOrigin);

#[uniffi::export]
impl ApiOrigin {
    /// Parses `text` as the origin, as
    /// [`ApiOrigin::parse`](origin::ApiOrigin::parse) of `iris-client` does
    /// under [`PlainHttp::PrivateAddresses`]. The example of the
    /// [crate](crate) parses one and shows a refusal.
    ///
    /// # Errors
    ///
    /// [`ClientError::Origin`] with the text of the
    /// [`OriginError`](origin::OriginError). The refusals are a text that is
    /// no URL, a scheme other than `http` or `https`, userinfo, and a path, a
    /// query, or a fragment. Plain HTTP to a host the policy does not admit
    /// is refused too.
    #[uniffi::constructor]
    pub fn parse(text: &str) -> Result<Arc<Self>, ClientError> {
        let origin = origin::ApiOrigin::parse(text, PlainHttp::PrivateAddresses)?;
        Ok(Arc::new(Self(origin)))
    }

    /// The URL of the origin as text, which ends in `/`. The example of the
    /// [crate](crate) reads it.
    #[must_use]
    pub fn url(&self) -> String {
        self.0.url().to_string()
    }

    /// Whether the scheme is `https`, so that requests travel encrypted. An
    /// `http` origin carries the bearer and the video in the clear. The
    /// example of the [crate](crate) reads it.
    #[must_use]
    pub fn is_encrypted(&self) -> bool {
        self.0.is_encrypted()
    }

    /// The request of the camera list, `GET /api/cameras`, as
    /// [`cameras`](origin::ApiOrigin::cameras) of `iris-client` builds it.
    /// The example of the [crate](crate) builds it.
    #[must_use]
    pub fn cameras(&self) -> Arc<HttpRequest> {
        Arc::new(HttpRequest::new(self.0.cameras()))
    }

    /// The URL of the live WebSocket feed of the stream `kind` of `camera`,
    /// as [`live_url`](origin::ApiOrigin::live_url) of `iris-client` builds
    /// it: under `ws` for an `http` origin, and under `wss` for an `https`
    /// one. `camera` is the id of a camera of the list, as text.
    ///
    /// # Errors
    ///
    /// [`ClientError::Answer`] when `camera` is no camera id, with the text
    /// of the refusal of `iris-core`. The id of a listed camera is one, so
    /// the text is then a value that no answer gave.
    ///
    /// # Example
    ///
    /// ```
    /// use iris_ffi::{ApiOrigin, ClientError, StreamKind};
    ///
    /// let origin = ApiOrigin::parse("https://nvr.example:8443")?;
    /// assert_eq!(
    ///     origin.live_url("cam1", StreamKind::Sub)?,
    ///     "wss://nvr.example:8443/api/streams/cam1/sub/live"
    /// );
    /// # Ok::<(), ClientError>(())
    /// ```
    pub fn live_url(&self, camera: &str, kind: StreamKind) -> Result<String, ClientError> {
        let camera = CameraId::try_new(camera)?;
        Ok(self.0.live_url(&camera, kind).to_string())
    }

    /// Checks the answer to the camera list, as
    /// [`answer::cameras`] of `iris-client` does. `head` is the head of the
    /// answer, and `body` is what the transport holds of its body: the whole
    /// body, read as the request said, or `None`. The example of the
    /// [crate](crate) checks a list and a refusal.
    ///
    /// # Errors
    ///
    /// - [`ClientError::Refused`] with the status, for a status that is not
    ///   `2xx`. Its text holds the message of the daemon when the body gave
    ///   one.
    /// - [`ClientError::Answer`] for an answer whose URL is not on this
    ///   origin, or is no URL.
    /// - [`ClientError::Answer`] for a value with no body, which is a body
    ///   past the byte limit of the call.
    /// - [`ClientError::Answer`] for a body that is no JSON list of cameras,
    ///   or a list that breaks a rule of `iris-client`.
    #[expect(
        clippy::needless_pass_by_value,
        reason = "UniFFI lifts each argument by value"
    )]
    pub fn check_cameras(
        &self,
        head: &AnswerHead,
        body: Option<Vec<u8>>,
    ) -> Result<Vec<Camera>, ClientError> {
        head.checked(Call::Cameras, body.as_deref(), |answer| {
            answer::cameras(&self.0, answer)
        })
    }
}

#[cfg(test)]
mod tests {
    use std::net::Ipv4Addr;

    use super::*;

    /// The refusal of `text`.
    fn err(text: &str) -> ClientError {
        ApiOrigin::parse(text).expect_err("a refusal")
    }

    /// The message of a refusal to carry the bearer over plain HTTP to `host`.
    fn plain_http_refusal(host: &str) -> ClientError {
        ClientError::Origin {
            message: format!(
                "refusing plain HTTP to {host}: the bearer token and video would cross the \
                 network unencrypted"
            ),
        }
    }

    /// The live URL that `origin` gives for the camera `cam1` and `kind`.
    fn live(origin: &str, kind: StreamKind) -> Result<String, ClientError> {
        ApiOrigin::parse(origin)
            .expect("an origin")
            .live_url("cam1", kind)
    }

    #[test]
    fn a_plain_origin_gives_a_ws_url() {
        assert_eq!(
            live("http://127.0.0.1:8554", StreamKind::Sub).as_deref(),
            Ok("ws://127.0.0.1:8554/api/streams/cam1/sub/live")
        );
    }

    #[test]
    fn an_encrypted_origin_gives_a_wss_url() {
        assert_eq!(
            live("https://nvr.example:8443", StreamKind::Sub).as_deref(),
            Ok("wss://nvr.example:8443/api/streams/cam1/sub/live")
        );
    }

    #[test]
    fn an_origin_without_a_port_gives_a_url_without_one() {
        assert_eq!(
            live("https://nvr.example", StreamKind::Sub).as_deref(),
            Ok("wss://nvr.example/api/streams/cam1/sub/live")
        );
    }

    #[test]
    fn the_url_names_the_camera() {
        let origin = ApiOrigin::parse("https://nvr.example").expect("an origin");
        assert_eq!(
            origin.live_url("front-door", StreamKind::Sub).as_deref(),
            Ok("wss://nvr.example/api/streams/front-door/sub/live")
        );
    }

    #[test]
    fn the_main_stream_is_named_main_in_the_url() {
        assert_eq!(
            live("https://nvr.example", StreamKind::Main).as_deref(),
            Ok("wss://nvr.example/api/streams/cam1/main/live")
        );
    }

    #[test]
    fn the_audio_stream_is_named_audio_in_the_url() {
        assert_eq!(
            live("https://nvr.example", StreamKind::Audio).as_deref(),
            Ok("wss://nvr.example/api/streams/cam1/audio/live")
        );
    }

    #[test]
    fn a_text_that_is_no_camera_id_gives_no_live_url() {
        let origin = ApiOrigin::parse("https://nvr.example").expect("an origin");
        assert_eq!(
            origin.live_url("cam1/../x", StreamKind::Sub),
            Err(ClientError::Answer {
                message: "camera id \"cam1/../x\" must be 1-32 characters from [a-z0-9_-]"
                    .to_owned(),
            })
        );
    }

    /// The check of the camera list on an example origin, for an answer of
    /// `status` with `body` that came from `final_url`.
    fn checked(
        status: u16,
        final_url: &str,
        body: Option<&[u8]>,
    ) -> Result<Vec<Camera>, ClientError> {
        let origin = ApiOrigin::parse("https://nvr.example:8443").expect("an origin");
        let head = AnswerHead {
            status,
            content_type: Some("application/json".to_owned()),
            final_url: final_url.to_owned(),
        };
        origin.check_cameras(&head, body.map(<[u8]>::to_vec))
    }

    /// The URL the request of the camera list names on the example origin.
    const CAMERAS: &str = "https://nvr.example:8443/api/cameras";

    #[test]
    fn a_camera_list_passes_the_check_of_iris_client() {
        let body = br#"[{"id":"cam1","name":"Front","provisioned":false,"has_audio":true}]"#;
        assert_eq!(
            checked(200, CAMERAS, Some(body)),
            Ok(vec![Camera {
                id: CameraId::try_new("cam1").expect("a camera id"),
                name: "Front".to_owned(),
                provisioned: false,
                has_audio: true,
            }])
        );
    }

    #[test]
    fn a_refusal_keeps_its_status_with_the_daemons_message() {
        let body = br#"{"error":"the bearer is not valid"}"#;
        assert_eq!(
            checked(401, CAMERAS, Some(body)),
            Err(ClientError::Refused {
                status: 401,
                message: "listing the cameras failed with 401 Unauthorized: the bearer is not \
                          valid"
                    .to_owned()
            })
        );
    }

    #[test]
    fn an_answer_from_another_origin_is_refused() {
        assert_eq!(
            checked(200, "https://other.example/api/cameras", Some(b"[]")),
            Err(ClientError::Answer {
                message: "the answer to listing the cameras came from another origin".to_owned()
            })
        );
    }

    #[test]
    fn a_final_url_that_does_not_parse_is_from_another_origin() {
        assert_eq!(
            checked(200, "not a url", Some(b"[]")),
            Err(ClientError::Answer {
                message: "the answer to listing the cameras came from another origin".to_owned()
            })
        );
    }

    #[test]
    fn a_value_not_handed_over_is_too_large() {
        assert_eq!(
            checked(200, CAMERAS, None),
            Err(ClientError::Answer {
                message: "the answer to listing the cameras exceeds its byte limit".to_owned()
            })
        );
    }

    #[test]
    fn a_body_that_does_not_decode_is_refused_with_the_decoders_reason() {
        assert_eq!(
            checked(200, CAMERAS, Some(b"nope")),
            Err(ClientError::Answer {
                message: "decoding the answer to listing the cameras: expected ident at line 1 \
                          column 2"
                    .to_owned()
            })
        );
    }

    #[test]
    fn an_https_origin_is_parsed_at_any_host() {
        let origin = ApiOrigin::parse("https://nvr.example:8443").expect("an origin");
        assert_eq!(
            (origin.url().as_str(), origin.is_encrypted()),
            ("https://nvr.example:8443/", true)
        );
    }

    #[test]
    fn plain_http_is_admitted_on_the_loopback() {
        let origin = ApiOrigin::parse("http://127.0.0.1:8443").expect("an origin");
        assert!(!origin.is_encrypted());
    }

    #[test]
    fn plain_http_is_admitted_at_a_private_address() {
        let text = format!("http://{}:8443", Ipv4Addr::new(10, 0, 0, 0));
        let origin = ApiOrigin::parse(&text).expect("an origin");
        assert_eq!(origin.url(), format!("{text}/"));
    }

    #[test]
    fn plain_http_is_refused_at_a_public_address() {
        assert_eq!(
            err("http://192.0.2.7:8443"),
            plain_http_refusal("192.0.2.7")
        );
    }

    #[test]
    fn a_text_without_a_scheme_is_refused_with_the_parsers_reason() {
        assert_eq!(
            err("nvr.example"),
            ClientError::Origin {
                message: "the API URL does not parse: relative URL without a base".to_owned()
            }
        );
    }

    #[test]
    fn an_origin_with_a_path_is_refused() {
        assert_eq!(
            err("https://nvr.example:8443/api"),
            ClientError::Origin {
                message: "the API URL must name only the daemon's origin, such as \
                          https://nvr.example:8443; a path, query, or fragment is not supported"
                    .to_owned()
            }
        );
    }
}
