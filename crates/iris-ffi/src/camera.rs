//! A camera of the list, as it crosses to Swift.

use iris_client::api::Camera;
use iris_core::id::CameraId;

// A camera id crosses as its text. Swift receives one in a camera of the list
// and hands none back as this type: `ApiOrigin::live_url` takes the id as
// text and checks it. The lift refuses a text that is no camera id, and the
// cause of its error is the `InvalidCameraId`.
uniffi::custom_type!(CameraId, String, {
    remote,
    lower: |id| id.as_str().to_owned(),
    try_lift: |text| Ok(CameraId::try_new(&text)?),
});

/// One camera as the daemon lists it: [`Camera`] of `iris-client`, declared
/// here so that UniFFI exports it as a record. A field that `iris-client`
/// adds fails this declaration at compile time. The example of the
/// [crate](crate) reads one from a checked list.
#[uniffi::remote(Record)]
pub struct Camera {
    /// The configured camera id, which crosses as its text.
    pub id: CameraId,
    /// The configured display name.
    pub name: String,
    /// Whether the camera was added through the API, so the API may remove
    /// it.
    pub provisioned: bool,
    /// Whether the daemon records the sound of the camera and serves it
    /// live.
    pub has_audio: bool,
}

#[cfg(test)]
mod tests {
    use uniffi::{Lift, Lower};

    use super::*;
    use crate::UniFfiTag;

    #[test]
    fn a_camera_id_crosses_as_its_text() {
        let id = CameraId::try_new("cam1").expect("a camera id");
        let lowered = <CameraId as Lower<UniFfiTag>>::lower(id);
        let text = <String as Lift<UniFfiTag>>::try_lift(lowered).expect("a string");
        assert_eq!(text, "cam1");
    }

    #[test]
    fn a_text_that_is_no_camera_id_fails_its_lift() {
        let lowered = <String as Lower<UniFfiTag>>::lower("Front Door".to_owned());
        let refused = <CameraId as Lift<UniFfiTag>>::try_lift(lowered).expect_err("a refusal");
        assert_eq!(
            refused.root_cause().to_string(),
            "camera id \"Front Door\" must be 1-32 characters from [a-z0-9_-]"
        );
    }
}
