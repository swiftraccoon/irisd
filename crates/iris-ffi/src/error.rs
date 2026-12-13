//! The refusal that crosses to Swift, and the text it carries.

use std::error::Error;

use iris_client::api::ApiError;
use iris_client::export_file::ExportFault;
use iris_client::forms::FormProblem;
use iris_client::origin::OriginError;
use iris_core::id::InvalidCameraId;
use thiserror::Error as Refusal;
use uniffi::Error as Lowered;

/// A refusal of `iris-client`, as Swift takes it: a variant for each way the
/// app answers a refusal, with the text to show. The text is that of the
/// error of `iris-client`, then that of each source below it, joined by a
/// colon and a space. The Linux viewer prints a refusal the same way. The
/// example of the [crate](crate) shows one.
///
/// The enum is exhaustive, because UniFFI lowers a non-exhaustive enum with
/// an arm that panics (`docs/research/15-apple-clients.md` §4). A variant is
/// added with the Swift that reads it.
#[derive(Clone, Debug, PartialEq, Eq, Refusal, Lowered)]
pub enum ClientError {
    /// The text is no origin the viewer may reach: an [`OriginError`] of
    /// `iris-client`.
    #[error("{message}")]
    Origin {
        /// The text of the refusal, with the text of each source below it.
        message: String,
    },
    /// The daemon answered with a status the call does not expect:
    /// [`ApiError::Refused`] of `iris-client`. The app tells a refused bearer
    /// by the status.
    #[error("{message}")]
    Refused {
        /// The HTTP status code as the transport received it.
        status: u16,
        /// The text of the refusal, with the message of the daemon when it
        /// gave one.
        message: String,
    },
    /// The answer breaks a rule of `iris-client`: any other [`ApiError`]. The
    /// variant also carries the refusal of an argument that no answer gave.
    /// That is a text that is no camera id, a window the API does not take, a
    /// wait outside the range of a discovery probe, and a number that is no
    /// event id.
    #[error("{message}")]
    Answer {
        /// The text of the refusal, with the text of each source below it.
        message: String,
    },
    /// A file the viewer downloaded is not what the daemon built: an
    /// [`ExportFault`] of `iris-client`, or the failure to read the file.
    #[error("{message}")]
    File {
        /// The text of the fault.
        message: String,
    },
    /// A form is not filled as the daemon takes it: a [`FormProblem`] of
    /// `iris-client`, which names what a person mends.
    #[error("{message}")]
    Form {
        /// The text of the problem.
        message: String,
    },
}

impl From<FormProblem> for ClientError {
    fn from(problem: FormProblem) -> Self {
        Self::Form {
            message: chain(&problem),
        }
    }
}

impl From<ExportFault> for ClientError {
    fn from(fault: ExportFault) -> Self {
        Self::File {
            message: chain(&fault),
        }
    }
}

impl From<ApiError> for ClientError {
    fn from(error: ApiError) -> Self {
        let message = chain(&error);
        // `ApiError` may gain a variant, which crosses as an answer refused.
        match error {
            ApiError::Refused { status, .. } => Self::Refused { status, message },
            _ => Self::Answer { message },
        }
    }
}

impl From<InvalidCameraId> for ClientError {
    /// A text that is no camera id. Swift hands back the id of a listed
    /// camera, so such a text is a value that no answer gave.
    fn from(error: InvalidCameraId) -> Self {
        Self::Answer {
            message: chain(&error),
        }
    }
}

impl From<OriginError> for ClientError {
    fn from(error: OriginError) -> Self {
        Self::Origin {
            message: chain(&error),
        }
    }
}

/// The text of `error`, then the text of each source below it, joined by a
/// colon and a space.
pub(crate) fn chain(error: &dyn Error) -> String {
    let mut text = error.to_string();
    let mut below = error.source();
    while let Some(source) = below {
        text.push_str(": ");
        text.push_str(&source.to_string());
        below = source.source();
    }
    text
}

#[cfg(test)]
mod tests {
    use iris_client::api::Call;
    use iris_client::origin::{ApiOrigin, PlainHttp};

    use super::*;

    /// The refusal of `text` as an origin under the loopback policy.
    fn refusal(text: &str) -> OriginError {
        ApiOrigin::parse(text, PlainHttp::LoopbackOnly).expect_err("a refusal")
    }

    #[test]
    fn an_origin_error_crosses_as_origin() {
        assert_eq!(
            ClientError::from(refusal("ftp://nvr.example")),
            ClientError::Origin {
                message: "the API URL must use http or https".to_owned()
            }
        );
    }

    #[test]
    fn a_refused_answer_crosses_as_refused_with_its_status() {
        let refused = ApiError::Refused {
            call: Call::Cameras,
            status: 503,
            detail: None,
        };
        assert_eq!(
            ClientError::from(refused),
            ClientError::Refused {
                status: 503,
                message: "listing the cameras failed with 503 Service Unavailable".to_owned()
            }
        );
    }

    #[test]
    fn another_api_error_crosses_as_answer() {
        let oversized = ApiError::Oversized {
            call: Call::Cameras,
        };
        assert_eq!(
            ClientError::from(oversized),
            ClientError::Answer {
                message: "the answer to listing the cameras exceeds its byte limit".to_owned()
            }
        );
    }

    #[test]
    fn a_message_joins_each_source_with_a_colon() {
        assert_eq!(
            ClientError::from(refusal("nvr.example")).to_string(),
            "the API URL does not parse: relative URL without a base"
        );
    }
}
