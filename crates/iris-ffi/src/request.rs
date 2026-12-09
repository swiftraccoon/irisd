//! A request of the API as Swift reads it, with its rule for what to read of
//! an answer.

use std::time::Duration;

use iris_client::api::{self, Answer, ApiError, BodyRead, Call};
use uniffi::{Object, Record};
use url::Url;

use crate::error::ClientError;

/// A request of the API that `iris-client` built, read through its accessors.
/// The transport in Swift sends it and asks it what to read of the answer.
/// The example of the [crate](crate) reads one.
///
/// A request that sends a body gives it through [`HttpRequest::body`]. Its
/// `Debug` output shows the length of the body and none of its bytes.
#[derive(Debug, Object)]
pub struct HttpRequest(api::HttpRequest);

impl HttpRequest {
    /// Wraps `request`.
    pub(crate) fn new(request: api::HttpRequest) -> Self {
        Self(request)
    }
}

#[uniffi::export]
impl HttpRequest {
    /// The method as a request line names it: `GET`, `POST`, or `DELETE`. It
    /// crosses as text, since the method of `iris-client` is an enum that may
    /// gain a variant. The example of the [crate](crate) reads it.
    #[must_use]
    pub fn method(&self) -> String {
        self.0.method().to_string()
    }

    /// The URL of the request as text, with its query. The example of the
    /// [crate](crate) reads it.
    #[must_use]
    pub fn url(&self) -> String {
        self.0.url().to_string()
    }

    /// The body of the request, copied, or nothing for a request that sends
    /// none. A body is JSON, and a transport sends it with
    /// `Content-Type: application/json`. The example of
    /// [`ApiOrigin::retain_event`](crate::ApiOrigin::retain_event) reads one.
    #[must_use]
    pub fn body(&self) -> Option<Vec<u8>> {
        self.0.body().map(<[u8]>::to_vec)
    }

    /// How long the transport waits for the head of the answer or for its
    /// next body bytes, as [`read_idle`](api::HttpRequest::read_idle) of
    /// `iris-client` gives it. The example of the [crate](crate) reads it.
    #[must_use]
    pub fn read_idle(&self) -> Duration {
        self.0.read_idle()
    }

    /// What the transport reads of the body of an answer whose head has
    /// `status` and `content_type`, as
    /// [`body_to_read`](api::HttpRequest::body_to_read) of `iris-client`
    /// decides. `content_type` is the value of the `Content-Type` header,
    /// `None` when the answer has none that is text. The example of the
    /// [crate](crate) asks it.
    #[must_use]
    #[expect(
        clippy::needless_pass_by_value,
        reason = "UniFFI lifts each argument by value"
    )]
    pub fn body_to_read(&self, status: u16, content_type: Option<String>) -> BodyRead {
        self.0.body_to_read(status, content_type.as_deref())
    }
}

/// What a transport reads of the body of an answer before the check of the
/// call: [`BodyRead`] of `iris-client`, declared here so that UniFFI exports
/// it. A variant that `iris-client` adds fails this declaration at compile
/// time. The example of the [crate](crate) compares one.
#[uniffi::remote(Enum)]
pub enum BodyRead {
    /// Read none of the body, and hand the check no body.
    Nothing,
    /// The body holds the message of the daemon for a status the call does
    /// not expect. Hand the check the whole body when it is at most
    /// `max_bytes`, and no body when it is longer.
    Message {
        /// The most bytes of a message that the transport holds.
        max_bytes: u64,
    },
    /// The body holds the value of the call. Hand the check the whole body
    /// when it is at most `max_bytes`, and no body when it is longer.
    Value {
        /// The most bytes of a value that the transport holds.
        max_bytes: u64,
    },
}

/// The head of an answer as the transport received it, which Swift hands to a
/// check with the body. It holds owned values, as a record of UniFFI must:
/// the [`Answer`] of `iris-client` borrows its text and its URL. Any value of
/// each field is checked, so a record built from any answer is safe to hand
/// over. The example of the [crate](crate) builds two.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Record)]
pub struct AnswerHead {
    /// The HTTP status code as the transport received it.
    pub status: u16,
    /// The value of the `Content-Type` header, `None` when the answer has
    /// none that is text.
    pub content_type: Option<String>,
    /// The URL the answer came from, as text. A check refuses an answer
    /// whose URL is not on the origin, and a text that is no URL is on no
    /// origin.
    pub final_url: String,
}

impl AnswerHead {
    /// The answer of `iris-client` that this head makes with `final_url`,
    /// its URL once parsed, and `body`, what the transport holds of the body.
    pub(crate) fn answer<'received>(
        &'received self,
        final_url: &'received Url,
        body: Option<&'received [u8]>,
    ) -> Answer<'received> {
        Answer {
            status: self.status,
            content_type: self.content_type.as_deref(),
            final_url,
            body,
        }
    }

    /// What `check` makes of the answer of this head with `body`, what the
    /// transport holds of the body. A head whose URL is no URL came from no
    /// origin, and is refused as an answer to `call` from another origin.
    pub(crate) fn checked<T>(
        &self,
        call: Call,
        body: Option<&[u8]>,
        check: impl FnOnce(&Answer<'_>) -> Result<T, ApiError>,
    ) -> Result<T, ClientError> {
        let Ok(final_url) = Url::parse(&self.final_url) else {
            return Err(ApiError::ForeignOrigin { call }.into());
        };
        Ok(check(&self.answer(&final_url, body))?)
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use iris_client::api::{
        MAX_CAMERAS_BODY_BYTES, MAX_ERROR_BODY_BYTES, MAX_KEYFRAME_BYTES, READ_IDLE,
    };
    use iris_client::origin::{self, PlainHttp};
    use iris_core::id::{CameraId, StreamKind};
    use iris_core::time::WallUs;

    use super::*;
    use crate::origin::ApiOrigin;

    /// The request of the camera list on an example origin.
    fn cameras() -> Arc<HttpRequest> {
        ApiOrigin::parse("https://nvr.example:8443")
            .expect("an origin")
            .cameras()
    }

    #[test]
    fn the_camera_list_is_a_get_of_the_cameras_path() {
        let request = cameras();
        assert_eq!(
            (request.method().as_str(), request.url().as_str()),
            ("GET", "https://nvr.example:8443/api/cameras")
        );
    }

    #[test]
    fn the_camera_list_waits_the_read_idle_of_iris_client() {
        assert_eq!(cameras().read_idle(), READ_IDLE);
    }

    #[test]
    fn a_json_answer_of_200_is_read_as_a_value() {
        assert_eq!(
            cameras().body_to_read(200, Some("application/json".to_owned())),
            BodyRead::Value {
                max_bytes: MAX_CAMERAS_BODY_BYTES as u64
            }
        );
    }

    #[test]
    fn a_refused_status_is_read_as_a_message() {
        assert_eq!(
            cameras().body_to_read(403, Some("application/json".to_owned())),
            BodyRead::Message {
                max_bytes: MAX_ERROR_BODY_BYTES as u64
            }
        );
    }

    #[test]
    fn a_redirect_is_read_as_a_message() {
        assert_eq!(
            cameras().body_to_read(302, None),
            BodyRead::Message {
                max_bytes: MAX_ERROR_BODY_BYTES as u64
            }
        );
    }

    #[test]
    fn an_answer_holds_what_the_transport_received() {
        let head = AnswerHead {
            status: 206,
            content_type: Some("video/mp4".to_owned()),
            final_url: "https://nvr.example:8443/api/cameras".to_owned(),
        };
        let url = Url::parse(&head.final_url).expect("a URL");
        assert_eq!(
            head.answer(&url, Some(b"body")),
            Answer {
                status: 206,
                content_type: Some("video/mp4"),
                final_url: &url,
                body: Some(b"body"),
            }
        );
    }

    #[test]
    fn a_content_type_reaches_the_rule_of_iris_client() {
        let origin = origin::ApiOrigin::parse("https://nvr.example:8443", PlainHttp::LoopbackOnly)
            .expect("an origin");
        let camera = CameraId::try_new("cam1").expect("a camera id");
        let keyframe = HttpRequest::new(origin.keyframe(&camera, StreamKind::Main, WallUs::new(0)));
        assert_eq!(
            keyframe.body_to_read(200, Some("video/mp4".to_owned())),
            BodyRead::Value {
                max_bytes: MAX_KEYFRAME_BYTES as u64
            }
        );
    }
}
