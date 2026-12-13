//! Camera provisioning, as Swift asks for it. The module gives the request
//! of the cameras a discovery probe finds and the lookup of the stream URLs
//! of one camera. It gives the request that adds a camera and the request
//! that removes one. Each comes with the check of its answer. The module
//! holds the two forms as records without what may be a secret, the label of
//! a discovered camera, and the port that follows a scheme. The example of
//! [`ApiOrigin::discover`] checks the answer of a probe, and the example of
//! [`ApiOrigin::add_camera`] adds a camera.

use std::sync::Arc;
use std::time::Duration;

use iris_client::api::{Call, Camera, DiscoveredDevice, ProfileStream, answer};
use iris_client::forms::{self, CameraForm, DeviceScheme, LookupForm};
use iris_core::id::CameraId;
use uniffi::{Object, Record};

use crate::error::ClientError;
use crate::origin::ApiOrigin;
use crate::request::{AnswerHead, HttpRequest};

/// A camera that WS-Discovery found: [`DiscoveredDevice`] of `iris-client`,
/// declared here so that UniFFI exports it. It holds no credential. The
/// example of [`ApiOrigin::discover`] reads one.
#[uniffi::remote(Record)]
pub struct DiscoveredDevice {
    /// The endpoint reference of the device.
    pub endpoint: String,
    /// The host of its device service: a name, or an address without
    /// brackets.
    pub host: String,
    /// The port of its device service.
    pub port: u16,
    /// Whether the device service uses HTTPS.
    pub https: bool,
    /// The name scope of the device.
    pub name: Option<String>,
    /// The hardware scope of the device.
    pub hardware: Option<String>,
    /// The location scope of the device.
    pub location: Option<String>,
}

#[uniffi::export]
impl ApiOrigin {
    /// The request of the cameras that a WS-Discovery probe of the daemon
    /// finds within `wait_ms` milliseconds, as
    /// [`discover`](iris_client::origin::ApiOrigin::discover) of `iris-client`
    /// builds it. The transport waits the usual thirty seconds for its
    /// answer, which is past the longest probe.
    ///
    /// # Errors
    ///
    /// [`ClientError::Answer`] with "invalid discovery wait" for a wait
    /// outside 500 to 10,000 milliseconds, the range of the daemon.
    ///
    /// # Example
    ///
    /// ```
    /// use iris_ffi::{AnswerHead, ApiOrigin, ClientError};
    ///
    /// let origin = ApiOrigin::parse("https://nvr.example:8443")?;
    /// let probe = origin.discover(2_000)?;
    /// assert_eq!(
    ///     probe.url(),
    ///     "https://nvr.example:8443/api/onvif/devices?wait_ms=2000"
    /// );
    /// let head = AnswerHead {
    ///     status: 200,
    ///     content_type: Some("application/json".to_owned()),
    ///     final_url: probe.url(),
    /// };
    /// let body = br#"[{"endpoint":"urn:uuid:1","host":"192.0.2.10","port":80,
    ///                  "https":false,"name":"Front","hardware":null,
    ///                  "location":null}]"#;
    /// let found = origin.check_discover(&head, Some(body.to_vec()))?;
    /// assert_eq!(found[0].host, "192.0.2.10");
    /// assert_eq!(found[0].name.as_deref(), Some("Front"));
    /// # Ok::<(), ClientError>(())
    /// ```
    pub fn discover(&self, wait_ms: u32) -> Result<Arc<HttpRequest>, ClientError> {
        let wait = Duration::from_millis(u64::from(wait_ms));
        Ok(Arc::new(HttpRequest::new(self.0.discover(wait)?)))
    }

    /// Checks the answer to [`ApiOrigin::discover`], as [`answer::discover`]
    /// of `iris-client` checks it, and gives the devices in the order of the
    /// answer. The example of [`ApiOrigin::discover`] checks one.
    ///
    /// # Errors
    ///
    /// [`ClientError::Refused`] for a status that is no `2xx`, and
    /// [`ClientError::Answer`] for an answer that breaks a rule of
    /// `iris-client`.
    #[expect(
        clippy::needless_pass_by_value,
        reason = "UniFFI lifts each argument by value"
    )]
    pub fn check_discover(
        &self,
        head: &AnswerHead,
        body: Option<Vec<u8>>,
    ) -> Result<Vec<DiscoveredDevice>, ClientError> {
        head.checked(Call::Discover, body.as_deref(), |answer| {
            answer::discover(&self.0, answer)
        })
    }
}

/// The scheme a device service is reached over: [`DeviceScheme`] of
/// `iris-client`, declared here so that UniFFI exports it. The example of
/// [`port_for_scheme`] names one.
#[uniffi::remote(Enum)]
pub enum DeviceScheme {
    /// Plain HTTP, whose default port is 80.
    Http,
    /// HTTPS, whose default port is 443.
    Https,
}

/// The lookup part of the form that adds a camera, without what may be a
/// secret: the typed stream URL and the password are arguments of
/// [`ApiOrigin::stream_urls`], since a generated Swift struct prints every
/// field. The example of [`ApiOrigin::stream_urls`] fills one.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Record)]
pub struct LookupFields {
    /// The camera picked among those discovered.
    pub device: Option<DiscoveredDevice>,
    /// The port of the ONVIF device service.
    pub port: u16,
    /// Whether the device service is reached over HTTPS.
    pub https: bool,
    /// Whether the certificate of the camera is verified.
    pub tls_verify: bool,
    /// The user of the camera.
    pub username: String,
}

/// The form that adds a camera, without what may be a secret: the two stream
/// URLs and the password are arguments of [`ApiOrigin::add_camera`]. The
/// example of [`ApiOrigin::add_camera`] fills one.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Record)]
#[expect(
    clippy::struct_excessive_bools,
    reason = "each flag is one independent check box of the form"
)]
pub struct CameraFields {
    /// The id of the camera.
    pub id: String,
    /// The name a viewer shows for the camera.
    pub name: String,
    /// The user of the camera.
    pub username: String,
    /// Whether the daemon records the main stream.
    pub record_main: bool,
    /// Whether the daemon records the sub stream.
    pub record_sub: bool,
    /// Whether the events of the camera come from its Dahua CGI.
    pub dahua_cgi: bool,
    /// Whether the events of the camera come from its ONVIF pull point.
    pub onvif_pull_point: bool,
}

/// The stream URLs of the media profiles of a camera, as a stream lookup
/// answers them, behind an object. A URL may carry a password in its query,
/// and the `Debug` output of each profile redacts it. The example of
/// [`ApiOrigin::stream_urls`] reads one.
#[derive(Debug, Object)]
pub struct StreamProfiles(Vec<ProfileStream>);

#[uniffi::export]
impl StreamProfiles {
    /// The name of each profile as the camera labels it, in the order of the
    /// answer. The example of [`ApiOrigin::stream_urls`] reads them.
    #[must_use]
    pub fn names(&self) -> Vec<String> {
        self.0.iter().map(|stream| stream.name.clone()).collect()
    }

    /// The URL of the first profile, which fills the main stream URL of the
    /// form, as [`stream_fill`](forms::stream_fill) of `iris-client` gives it.
    /// The example of [`ApiOrigin::stream_urls`] reads it.
    #[must_use]
    pub fn main_url(&self) -> Option<String> {
        forms::stream_fill(&self.0).map(|(main, _)| main)
    }

    /// The URL of the second profile, which fills the sub stream URL of the
    /// form. The example of [`ApiOrigin::stream_urls`] reads it.
    #[must_use]
    pub fn sub_url(&self) -> Option<String> {
        forms::stream_fill(&self.0).and_then(|(_, sub)| sub)
    }
}

#[uniffi::export]
impl ApiOrigin {
    /// The request of the stream URLs of one camera, from the lookup part of
    /// the form as typed: `POST /api/onvif/streams`, as
    /// [`stream_request`](forms::stream_request) of `iris-client` reads the
    /// form and [`stream_urls`](iris_client::origin::ApiOrigin::stream_urls)
    /// builds the request. `rtsp_url` is the typed stream URL, whose host is
    /// asked when no camera is picked. The password goes into the body of the
    /// request and nowhere else.
    ///
    /// # Errors
    ///
    /// [`ClientError::Form`] with the first problem of the form.
    ///
    /// # Example
    ///
    /// ```
    /// use iris_ffi::{AnswerHead, ApiOrigin, ClientError, LookupFields};
    ///
    /// let origin = ApiOrigin::parse("https://nvr.example:8443")?;
    /// let fields = LookupFields {
    ///     device: None,
    ///     port: 80,
    ///     https: false,
    ///     tls_verify: true,
    ///     username: "viewer".to_owned(),
    /// };
    /// let typed = "rtsp://192.0.2.9/live".to_owned();
    /// let lookup = origin.stream_urls(fields, typed, "a password".to_owned())?;
    /// assert_eq!(lookup.url(), "https://nvr.example:8443/api/onvif/streams");
    /// // The request shows the length of its body and none of it.
    /// assert!(!format!("{lookup:?}").contains("a password"));
    ///
    /// let head = AnswerHead {
    ///     status: 200,
    ///     content_type: Some("application/json".to_owned()),
    ///     final_url: lookup.url(),
    /// };
    /// let body = br#"[{"token":"p1","name":"main","url":"rtsp://192.0.2.9/1"},
    ///                 {"token":"p2","name":"sub","url":"rtsp://192.0.2.9/2"}]"#;
    /// let profiles = origin.check_stream_urls(&head, Some(body.to_vec()))?;
    /// assert_eq!(profiles.names(), ["main", "sub"]);
    /// assert_eq!(profiles.main_url().as_deref(), Some("rtsp://192.0.2.9/1"));
    /// assert_eq!(profiles.sub_url().as_deref(), Some("rtsp://192.0.2.9/2"));
    /// # Ok::<(), ClientError>(())
    /// ```
    pub fn stream_urls(
        &self,
        fields: LookupFields,
        rtsp_url: String,
        password: String,
    ) -> Result<Arc<HttpRequest>, ClientError> {
        let request = forms::stream_request(&LookupForm {
            device: fields.device,
            rtsp_url,
            port: fields.port,
            https: fields.https,
            tls_verify: fields.tls_verify,
            username: fields.username,
            password,
        })?;
        Ok(Arc::new(HttpRequest::new(self.0.stream_urls(&request))))
    }

    /// Checks the answer to [`ApiOrigin::stream_urls`], as
    /// [`answer::stream_urls`] of `iris-client` checks it. The example of
    /// [`ApiOrigin::stream_urls`] checks one.
    ///
    /// # Errors
    ///
    /// [`ClientError::Refused`] for a status that is no `2xx`, and
    /// [`ClientError::Answer`] for an answer that breaks a rule of
    /// `iris-client`.
    #[expect(
        clippy::needless_pass_by_value,
        reason = "UniFFI lifts each argument by value"
    )]
    pub fn check_stream_urls(
        &self,
        head: &AnswerHead,
        body: Option<Vec<u8>>,
    ) -> Result<Arc<StreamProfiles>, ClientError> {
        let streams = head.checked(Call::StreamUrls, body.as_deref(), |answer| {
            answer::stream_urls(&self.0, answer)
        })?;
        Ok(Arc::new(StreamProfiles(streams)))
    }

    /// The request that adds a camera, from the form as typed:
    /// `POST /api/cameras`, as [`camera_from_form`](forms::camera_from_form)
    /// of `iris-client` reads the form and
    /// [`add_camera`](iris_client::origin::ApiOrigin::add_camera) builds the
    /// request. A blank `sub_url` leaves the sub stream to the daemon. The
    /// password goes into the body of the request and nowhere else.
    ///
    /// # Errors
    ///
    /// [`ClientError::Form`] with the first problem of the form.
    ///
    /// # Example
    ///
    /// ```
    /// use iris_ffi::{AnswerHead, ApiOrigin, CameraFields, ClientError};
    ///
    /// let origin = ApiOrigin::parse("https://nvr.example:8443")?;
    /// let fields = CameraFields {
    ///     id: "cam8".to_owned(),
    ///     name: "Garage".to_owned(),
    ///     username: "viewer".to_owned(),
    ///     record_main: true,
    ///     record_sub: false,
    ///     dahua_cgi: false,
    ///     onvif_pull_point: true,
    /// };
    /// let main = "rtsp://192.0.2.10/main".to_owned();
    /// let password = "a password".to_owned();
    /// let add = origin.add_camera(fields, main, String::new(), password)?;
    /// assert_eq!(add.method(), "POST");
    /// assert_eq!(add.url(), "https://nvr.example:8443/api/cameras");
    ///
    /// // The daemon answers 201 with the camera as its list gives it.
    /// let head = AnswerHead {
    ///     status: 201,
    ///     content_type: Some("application/json".to_owned()),
    ///     final_url: add.url(),
    /// };
    /// let body = br#"{"id":"cam8","name":"Garage","provisioned":true}"#.to_vec();
    /// let added = origin.check_add_camera(&head, Some(body), "cam8".to_owned())?;
    /// assert!(added.provisioned);
    /// # Ok::<(), ClientError>(())
    /// ```
    pub fn add_camera(
        &self,
        fields: CameraFields,
        rtsp_url: String,
        sub_url: String,
        password: String,
    ) -> Result<Arc<HttpRequest>, ClientError> {
        let camera = forms::camera_from_form(&CameraForm {
            id: fields.id,
            name: fields.name,
            rtsp_url,
            sub_url,
            username: fields.username,
            password,
            record_main: fields.record_main,
            record_sub: fields.record_sub,
            dahua_cgi: fields.dahua_cgi,
            onvif_pull_point: fields.onvif_pull_point,
        })?;
        Ok(Arc::new(HttpRequest::new(self.0.add_camera(&camera)?)))
    }

    /// Checks the answer to [`ApiOrigin::add_camera`] for the camera whose id
    /// was typed as `id`, as [`answer::add_camera`] of `iris-client` checks
    /// it, and gives the camera as the daemon lists it. The example of
    /// [`ApiOrigin::add_camera`] checks one.
    ///
    /// # Errors
    ///
    /// [`ClientError::Refused`] for any status but 201, and
    /// [`ClientError::Answer`] for an answer that breaks a rule of
    /// `iris-client`, among them a camera with another id. An `id` that is no
    /// camera id gives [`ClientError::Answer`] whatever the status.
    #[expect(
        clippy::needless_pass_by_value,
        reason = "UniFFI lifts each argument by value"
    )]
    pub fn check_add_camera(
        &self,
        head: &AnswerHead,
        body: Option<Vec<u8>>,
        id: String,
    ) -> Result<Camera, ClientError> {
        let sent = CameraId::try_new(id.trim())?;
        head.checked(Call::AddCamera, body.as_deref(), |answer| {
            answer::add_camera(&self.0, answer, &sent)
        })
    }

    /// The request that removes a camera the API added:
    /// `DELETE /api/cameras/{camera}`, as
    /// [`remove_camera`](iris_client::origin::ApiOrigin::remove_camera) of
    /// `iris-client` builds it.
    ///
    /// # Errors
    ///
    /// [`ClientError::Answer`] when `camera` is no camera id.
    ///
    /// # Example
    ///
    /// ```
    /// use iris_ffi::{AnswerHead, ApiOrigin, ClientError};
    ///
    /// let origin = ApiOrigin::parse("https://nvr.example:8443")?;
    /// let remove = origin.remove_camera("cam8")?;
    /// assert_eq!(remove.method(), "DELETE");
    /// assert_eq!(remove.url(), "https://nvr.example:8443/api/cameras/cam8");
    /// // The daemon answers 204, and the check reads its head alone.
    /// let head = AnswerHead {
    ///     status: 204,
    ///     content_type: None,
    ///     final_url: remove.url(),
    /// };
    /// origin.check_remove_camera(&head, None)?;
    /// # Ok::<(), ClientError>(())
    /// ```
    pub fn remove_camera(&self, camera: &str) -> Result<Arc<HttpRequest>, ClientError> {
        let camera = CameraId::try_new(camera)?;
        Ok(Arc::new(HttpRequest::new(self.0.remove_camera(&camera))))
    }

    /// Checks the answer to [`ApiOrigin::remove_camera`], as
    /// [`answer::remove_camera`] of `iris-client` checks it: 204. The example
    /// of [`ApiOrigin::remove_camera`] checks one.
    ///
    /// # Errors
    ///
    /// [`ClientError::Refused`] for any other status, with the message of
    /// the daemon when it gave one. [`ClientError::Answer`] for an answer from
    /// another origin.
    #[expect(
        clippy::needless_pass_by_value,
        reason = "UniFFI lifts each argument by value"
    )]
    pub fn check_remove_camera(
        &self,
        head: &AnswerHead,
        body: Option<Vec<u8>>,
    ) -> Result<(), ClientError> {
        head.checked(Call::RemoveCamera, body.as_deref(), |answer| {
            answer::remove_camera(&self.0, answer)
        })
    }
}

/// The label of a discovered camera, as
/// [`device_label`](forms::device_label) of `iris-client` gives it: its name
/// or its hardware, then its device service.
///
/// # Example
///
/// ```
/// use iris_ffi::{DiscoveredDevice, device_label};
///
/// let device = DiscoveredDevice {
///     endpoint: "urn:uuid:1".to_owned(),
///     host: "2001:db8::7".to_owned(),
///     port: 443,
///     https: true,
///     name: None,
///     hardware: Some("Dome".to_owned()),
///     location: None,
/// };
/// assert_eq!(device_label(device), "Dome (https://[2001:db8::7]:443)");
/// ```
#[must_use]
#[uniffi::export]
#[expect(
    clippy::needless_pass_by_value,
    reason = "UniFFI lifts each argument by value"
)]
pub fn device_label(device: DiscoveredDevice) -> String {
    forms::device_label(&device)
}

/// The port of a device service after its scheme changes to `scheme`, as
/// [`port_for_scheme`](forms::port_for_scheme) of `iris-client` gives it: a
/// port at the default of the other scheme follows the scheme.
///
/// # Example
///
/// ```
/// use iris_ffi::{DeviceScheme, port_for_scheme};
///
/// assert_eq!(port_for_scheme(80, DeviceScheme::Https), 443);
/// assert_eq!(port_for_scheme(8080, DeviceScheme::Https), 8080);
/// ```
#[must_use]
#[uniffi::export]
pub fn port_for_scheme(port: u16, scheme: DeviceScheme) -> u16 {
    forms::port_for_scheme(port, scheme)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The origin of these tests.
    fn origin() -> Arc<ApiOrigin> {
        ApiOrigin::parse("https://nvr.example:8443").expect("an origin")
    }

    /// The head of an answer with `status` from the URL of a probe of two
    /// seconds.
    fn head(status: u16) -> AnswerHead {
        AnswerHead {
            status,
            content_type: Some("application/json".to_owned()),
            final_url: "https://nvr.example:8443/api/onvif/devices?wait_ms=2000".to_owned(),
        }
    }

    /// Two devices as the daemon lists them.
    const TWO: &str = r#"[
        {"endpoint":"urn:uuid:1","host":"192.0.2.10","port":80,"https":false,
         "name":"Front","hardware":"Dome","location":null},
        {"endpoint":"urn:uuid:2","host":"192.0.2.11","port":443,"https":true,
         "name":null,"hardware":null,"location":"Yard"}]"#;

    /// The text of the refusal of `result`.
    fn refusal<T>(result: Result<T, ClientError>) -> Option<String> {
        result.err().map(|refusal| refusal.to_string())
    }

    #[test]
    fn a_probe_is_asked_with_its_wait_in_milliseconds() {
        let request = origin().discover(2_000);
        assert_eq!(
            request.map(|request| request.url()).as_deref(),
            Ok("https://nvr.example:8443/api/onvif/devices?wait_ms=2000")
        );
    }

    #[test]
    fn a_probe_is_asked_with_get() {
        let request = origin().discover(2_000);
        assert_eq!(
            request.map(|request| request.method()).as_deref(),
            Ok("GET")
        );
    }

    #[test]
    fn the_longest_probe_is_awaited_past_its_wait() {
        let request = origin().discover(10_000).expect("a request");
        assert_eq!(request.read_idle(), Duration::from_secs(30));
    }

    #[test]
    fn the_shortest_probe_is_asked() {
        assert!(origin().discover(500).is_ok());
    }

    #[test]
    fn a_wait_under_half_a_second_is_refused() {
        assert_eq!(
            refusal(origin().discover(499)).as_deref(),
            Some("invalid discovery wait")
        );
    }

    #[test]
    fn a_wait_over_ten_seconds_is_refused() {
        assert_eq!(
            refusal(origin().discover(10_001)).as_deref(),
            Some("invalid discovery wait")
        );
    }

    #[test]
    fn the_devices_of_an_answer_come_in_its_order() {
        let found = origin()
            .check_discover(&head(200), Some(TWO.as_bytes().to_vec()))
            .expect("devices");
        let hosts: Vec<&str> = found.iter().map(|device| device.host.as_str()).collect();
        assert_eq!(hosts, ["192.0.2.10", "192.0.2.11"]);
    }

    #[test]
    fn a_device_keeps_each_of_its_fields() {
        let found = origin()
            .check_discover(&head(200), Some(TWO.as_bytes().to_vec()))
            .expect("devices");
        let second = DiscoveredDevice {
            endpoint: "urn:uuid:2".to_owned(),
            host: "192.0.2.11".to_owned(),
            port: 443,
            https: true,
            name: None,
            hardware: None,
            location: Some("Yard".to_owned()),
        };
        assert_eq!(found.get(1), Some(&second));
    }

    #[test]
    fn an_answer_of_no_devices_is_an_empty_list() {
        let found = origin().check_discover(&head(200), Some(b"[]".to_vec()));
        assert_eq!(found, Ok(Vec::new()));
    }

    #[test]
    fn a_probe_that_the_daemon_refuses_keeps_its_status() {
        let body = Some(br#"{"error":"provisioning is disabled"}"#.to_vec());
        let refused = origin().check_discover(&head(403), body);
        assert!(
            matches!(refused, Err(ClientError::Refused { status: 403, .. })),
            "{refused:?}"
        );
    }

    #[test]
    fn an_answer_that_is_no_list_is_refused() {
        let refused = origin().check_discover(&head(200), Some(b"{}".to_vec()));
        assert!(
            matches!(refused, Err(ClientError::Answer { .. })),
            "{refused:?}"
        );
    }

    /// The tests of the stream lookup, of adding a camera, and of removing one.
    mod adding {
        use super::*;

        /// A password no test output may hold.
        const PASSWORD: &str = "a-sentinel-password";

        /// The head of an answer with `status` from `url`.
        fn head(status: u16, url: &str) -> AnswerHead {
            AnswerHead {
                status,
                content_type: Some("application/json".to_owned()),
                final_url: url.to_owned(),
            }
        }

        /// The URLs that the lookup and the add of a camera are asked at.
        const STREAMS: &str = "https://nvr.example:8443/api/onvif/streams";
        const CAMERAS: &str = "https://nvr.example:8443/api/cameras";

        /// The body of `request` as JSON.
        fn sent(request: &HttpRequest) -> serde_json::Value {
            serde_json::from_slice(&request.body().expect("a body")).expect("JSON")
        }

        fn lookup() -> LookupFields {
            LookupFields {
                device: None,
                port: 80,
                https: false,
                tls_verify: true,
                username: " viewer ".to_owned(),
            }
        }

        fn fields() -> CameraFields {
            CameraFields {
                id: " cam8 ".to_owned(),
                name: "Garage".to_owned(),
                username: "viewer".to_owned(),
                record_main: true,
                record_sub: true,
                dahua_cgi: true,
                onvif_pull_point: false,
            }
        }

        /// The request that adds the camera of [`fields`] at `main` and `sub`.
        fn adding(main: &str, sub: &str) -> Result<Arc<HttpRequest>, ClientError> {
            origin().add_camera(
                fields(),
                main.to_owned(),
                sub.to_owned(),
                PASSWORD.to_owned(),
            )
        }

        #[test]
        fn a_lookup_is_a_post_at_the_streams_route() {
            let request = origin()
                .stream_urls(
                    lookup(),
                    "rtsp://192.0.2.9/live".to_owned(),
                    PASSWORD.to_owned(),
                )
                .expect("a request");
            assert_eq!(
                (request.method().as_str(), request.url().as_str()),
                ("POST", STREAMS)
            );
        }

        #[test]
        fn a_lookup_asks_the_host_of_the_typed_url_with_the_form() {
            let request = origin()
                .stream_urls(
                    lookup(),
                    "rtsp://192.0.2.9/live".to_owned(),
                    PASSWORD.to_owned(),
                )
                .expect("a request");
            let body = sent(&request);
            assert_eq!(
                (
                    &body["host"],
                    &body["http_port"],
                    &body["https"],
                    &body["tls_verify"]
                ),
                (&"192.0.2.9".into(), &80.into(), &false.into(), &true.into())
            );
            assert_eq!(
                (&body["username"], &body["password"]),
                (&"viewer".into(), &PASSWORD.into())
            );
        }

        #[test]
        fn a_lookup_asks_the_picked_camera() {
            let picked = DiscoveredDevice {
                endpoint: "urn:uuid:1".to_owned(),
                host: "192.0.2.5".to_owned(),
                port: 80,
                https: false,
                name: None,
                hardware: None,
                location: None,
            };
            let fields = LookupFields {
                device: Some(picked),
                ..lookup()
            };
            let request = origin()
                .stream_urls(fields, String::new(), PASSWORD.to_owned())
                .expect("a request");
            assert_eq!(sent(&request)["host"], "192.0.2.5");
        }

        #[test]
        fn a_lookup_without_a_camera_names_the_problem_of_the_form() {
            let refused = origin().stream_urls(lookup(), String::new(), PASSWORD.to_owned());
            assert!(
                matches!(refused, Err(ClientError::Form { .. })),
                "{refused:?}"
            );
            assert_eq!(
                refusal(refused).as_deref(),
                Some("pick a discovered camera or type the camera's RTSP URL first")
            );
        }

        #[test]
        fn the_request_of_a_lookup_shows_no_password() {
            let request = origin()
                .stream_urls(
                    lookup(),
                    "rtsp://192.0.2.9/live".to_owned(),
                    PASSWORD.to_owned(),
                )
                .expect("a request");
            assert!(!format!("{request:?}").contains(PASSWORD), "{request:?}");
        }

        #[test]
        fn the_profiles_of_an_answer_fill_the_main_url_then_the_sub_url() {
            let body = br#"[{"token":"p1","name":"main","url":"rtsp://192.0.2.9/1"},
                            {"token":"p2","name":"sub","url":"rtsp://192.0.2.9/2"},
                            {"token":"p3","name":"third","url":"rtsp://192.0.2.9/3"}]"#;
            let profiles = origin()
                .check_stream_urls(&head(200, STREAMS), Some(body.to_vec()))
                .expect("profiles");
            assert_eq!(profiles.names(), ["main", "sub", "third"]);
            assert_eq!(profiles.main_url().as_deref(), Some("rtsp://192.0.2.9/1"));
            assert_eq!(profiles.sub_url().as_deref(), Some("rtsp://192.0.2.9/2"));
        }

        #[test]
        fn an_answer_of_one_profile_fills_the_main_url_alone() {
            let body = br#"[{"token":"p1","name":"main","url":"rtsp://192.0.2.9/1"}]"#;
            let profiles = origin()
                .check_stream_urls(&head(200, STREAMS), Some(body.to_vec()))
                .expect("profiles");
            assert_eq!(
                (profiles.main_url().as_deref(), profiles.sub_url()),
                (Some("rtsp://192.0.2.9/1"), None)
            );
        }

        #[test]
        fn an_answer_of_no_profile_is_refused() {
            let refused = origin().check_stream_urls(&head(200, STREAMS), Some(b"[]".to_vec()));
            assert_eq!(
                refusal(refused).as_deref(),
                Some("the daemon listed no usable stream")
            );
        }

        #[test]
        fn the_profiles_show_the_query_of_no_url() {
            let body = br#"[{"token":"p1","name":"main",
                             "url":"rtsp://192.0.2.9/1?key=a-sentinel-password"}]"#;
            let profiles = origin()
                .check_stream_urls(&head(200, STREAMS), Some(body.to_vec()))
                .expect("profiles");
            assert!(!format!("{profiles:?}").contains(PASSWORD), "{profiles:?}");
        }

        #[test]
        fn a_lookup_that_the_daemon_refuses_keeps_its_status() {
            let body = Some(br#"{"error":"the camera refused the credentials"}"#.to_vec());
            let refused = origin().check_stream_urls(&head(502, STREAMS), body);
            assert!(
                matches!(refused, Err(ClientError::Refused { status: 502, .. })),
                "{refused:?}"
            );
        }

        #[test]
        fn a_camera_is_added_with_a_post_at_the_cameras_route() {
            let request = adding("rtsp://192.0.2.10/main", "").expect("a request");
            assert_eq!(
                (request.method().as_str(), request.url().as_str()),
                ("POST", CAMERAS)
            );
        }

        #[test]
        fn the_request_of_an_add_holds_the_form_as_iris_client_reads_it() {
            let request = adding(" rtsp://192.0.2.10/main ", "  ").expect("a request");
            let body = sent(&request);
            assert_eq!(
                (&body["id"], &body["name"]),
                (&"cam8".into(), &"Garage".into())
            );
            assert_eq!(body["rtsp_url"], "rtsp://192.0.2.10/main");
            assert!(body.get("sub_url").is_none(), "{body}");
            assert_eq!(body["password"], PASSWORD);
            assert_eq!(body["record"], serde_json::json!(["main", "sub"]));
            assert_eq!(body["events"], serde_json::json!(["dahua_cgi"]));
        }

        #[test]
        fn a_typed_sub_url_is_sent() {
            let request =
                adding("rtsp://192.0.2.10/main", "rtsp://192.0.2.10/sub").expect("a request");
            assert_eq!(sent(&request)["sub_url"], "rtsp://192.0.2.10/sub");
        }

        #[test]
        fn a_form_with_a_problem_names_it() {
            let refused = adding("http://192.0.2.10/main", "");
            assert!(
                matches!(refused, Err(ClientError::Form { .. })),
                "{refused:?}"
            );
            assert_eq!(
                refusal(refused).as_deref(),
                Some("the RTSP URL must start with rtsp://")
            );
        }

        #[test]
        fn the_request_of_an_add_shows_no_password() {
            let request = adding("rtsp://192.0.2.10/main", "").expect("a request");
            assert!(!format!("{request:?}").contains(PASSWORD), "{request:?}");
        }

        #[test]
        fn the_answer_of_an_add_gives_the_camera() {
            let body = br#"{"id":"cam8","name":"Garage","provisioned":true}"#;
            let added = origin()
                .check_add_camera(
                    &head(201, CAMERAS),
                    Some(body.to_vec()),
                    " cam8 ".to_owned(),
                )
                .expect("a camera");
            assert_eq!((added.id.as_str(), added.provisioned), ("cam8", true));
        }

        #[test]
        fn an_answer_with_another_camera_is_refused() {
            let body = br#"{"id":"cam9","name":"Garage","provisioned":true}"#;
            let refused = origin().check_add_camera(
                &head(201, CAMERAS),
                Some(body.to_vec()),
                "cam8".to_owned(),
            );
            assert!(
                matches!(refused, Err(ClientError::Answer { .. })),
                "{refused:?}"
            );
        }

        #[test]
        fn an_add_that_the_daemon_refuses_keeps_its_status() {
            let body = Some(br#"{"error":"a camera with this id exists"}"#.to_vec());
            let refused = origin().check_add_camera(&head(409, CAMERAS), body, "cam8".to_owned());
            assert!(
                matches!(refused, Err(ClientError::Refused { status: 409, .. })),
                "{refused:?}"
            );
        }

        #[test]
        fn a_camera_is_removed_with_a_delete_at_its_path() {
            let request = origin().remove_camera("cam8").expect("a request");
            assert_eq!(
                (
                    request.method().as_str(),
                    request.url().as_str(),
                    request.body()
                ),
                ("DELETE", "https://nvr.example:8443/api/cameras/cam8", None)
            );
        }

        #[test]
        fn a_text_that_is_no_camera_id_gives_no_removal() {
            assert_eq!(
                refusal(origin().remove_camera("Front Door")).as_deref(),
                Some("camera id \"Front Door\" must be 1-32 characters from [a-z0-9_-]")
            );
        }

        #[test]
        fn a_removal_answered_204_passes() {
            let head = AnswerHead {
                status: 204,
                content_type: None,
                final_url: "https://nvr.example:8443/api/cameras/cam8".to_owned(),
            };
            assert_eq!(origin().check_remove_camera(&head, None), Ok(()));
        }

        #[test]
        fn a_removal_that_the_daemon_refuses_keeps_its_status() {
            let url = "https://nvr.example:8443/api/cameras/cam8";
            let body = Some(br#"{"error":"the camera is configured"}"#.to_vec());
            let refused = origin().check_remove_camera(&head(403, url), body);
            assert!(
                matches!(refused, Err(ClientError::Refused { status: 403, .. })),
                "{refused:?}"
            );
        }

        #[test]
        fn a_discovered_camera_has_its_label() {
            let device = DiscoveredDevice {
                endpoint: "urn:uuid:1".to_owned(),
                host: "192.0.2.5".to_owned(),
                port: 8080,
                https: false,
                name: Some("Garage".to_owned()),
                hardware: None,
                location: None,
            };
            assert_eq!(device_label(device), "Garage (http://192.0.2.5:8080)");
        }

        #[test]
        fn a_default_port_follows_its_scheme() {
            assert_eq!(port_for_scheme(80, DeviceScheme::Https), 443);
            assert_eq!(port_for_scheme(443, DeviceScheme::Http), 80);
            assert_eq!(port_for_scheme(8080, DeviceScheme::Https), 8080);
        }
    }
}
