//! The forms a viewer fills to add a camera: what a person typed, and the
//! request it makes or the first problem with it. A form holds the password
//! of a camera, so its `Debug` output shows none of it.
//!
//! A viewer discovers cameras, and a person picks one or types a stream URL.
//! [`stream_request`] turns the lookup part of the form into the request for
//! the stream URLs of the camera. [`stream_fill`] gives the URLs that the
//! answer fills in. [`camera_from_form`] turns the whole form into the camera
//! to add. The daemon validates each request fully: the forms name the first
//! problem a person can mend.
//!
//! # Example
//!
//! ```
//! use iris_client::forms::{self, CameraForm, FormProblem};
//!
//! let form = CameraForm {
//!     id: " cam8 ".to_owned(),
//!     name: "Garage".to_owned(),
//!     rtsp_url: "rtsp://192.0.2.10/main".to_owned(),
//!     username: "viewer".to_owned(),
//!     password: "a password".to_owned(),
//!     record_main: true,
//!     ..CameraForm::default()
//! };
//! let camera = forms::camera_from_form(&form)?;
//! // The id is trimmed, and the password is kept as it was typed.
//! assert_eq!(camera.id.as_str(), "cam8");
//! assert_eq!(camera.password, "a password");
//! // Neither the form nor the camera shows the password.
//! assert!(!format!("{form:?} {camera:?}").contains("a password"));
//!
//! // A form names its first problem in the words a viewer shows.
//! let nameless = CameraForm {
//!     name: String::new(),
//!     ..form
//! };
//! let problem = forms::camera_from_form(&nameless).err();
//! assert_eq!(problem, Some(FormProblem::Required("the camera name")));
//! assert_eq!(
//!     problem.map(|problem| problem.to_string()).as_deref(),
//!     Some("the camera name is required")
//! );
//! # Ok::<(), FormProblem>(())
//! ```

use std::fmt;

use iris_core::config::is_valid_host;
use iris_core::event::EventSource;
use iris_core::id::{CameraId, StreamKind};
use thiserror::Error;
use url::{Host, Url};

use crate::api::{
    DiscoveredDevice, NewCamera, ProfileStream, StreamUrlProblem, StreamUrlsRequest,
    rtsp_url_problem,
};

/// The first problem with a form, in the words a viewer shows. The example of
/// the [module](self) reads one.
#[derive(Clone, Debug, PartialEq, Eq, Error)]
#[non_exhaustive]
pub enum FormProblem {
    /// A field that must be filled is blank; the value names the field.
    #[error("{0} is required")]
    Required(&'static str),
    /// The camera id is no id the daemon takes.
    #[error("the camera id must be 1 to 32 lowercase letters, digits, - and _")]
    CameraId,
    /// The main stream URL has the problem it holds.
    #[error("the RTSP URL {0}")]
    RtspUrl(StreamUrlProblem),
    /// The sub stream URL has the problem it holds.
    #[error("the sub URL {0}")]
    SubUrl(StreamUrlProblem),
    /// No stream is marked to record.
    #[error("record at least one stream")]
    NoStreamToRecord,
    /// The lookup has no username.
    #[error("enter the camera's username first")]
    NoUsername,
    /// The port of the device service is zero.
    #[error("the ONVIF port must be 1 to 65535")]
    NoPort,
    /// No camera is picked and the typed stream URL does not parse.
    #[error("pick a discovered camera or type the camera's RTSP URL first")]
    NoCamera,
    /// The typed stream URL names no host.
    #[error("the RTSP URL names no host")]
    NoHost,
}

/// The form that adds a camera, as typed. The example of the [module](self)
/// fills one.
#[derive(Clone, Default, PartialEq, Eq)]
#[expect(
    clippy::struct_excessive_bools,
    reason = "each flag is one independent check box of the form"
)]
pub struct CameraForm {
    /// The id of the camera.
    pub id: String,
    /// The name a viewer shows for the camera.
    pub name: String,
    /// The main stream URL.
    pub rtsp_url: String,
    /// The sub stream URL, blank to leave it to the daemon.
    pub sub_url: String,
    /// The user of the camera.
    pub username: String,
    /// The password of the camera, which no `Debug` output shows.
    pub password: String,
    /// Whether the daemon records the main stream.
    pub record_main: bool,
    /// Whether the daemon records the sub stream.
    pub record_sub: bool,
    /// Whether the camera's events come from its Dahua CGI.
    pub dahua_cgi: bool,
    /// Whether the camera's events come from its ONVIF pull point.
    pub onvif_pull_point: bool,
}

impl fmt::Debug for CameraForm {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("CameraForm").finish_non_exhaustive()
    }
}

/// The host of `url` as the daemon names it: a domain as typed, or an address
/// without brackets. `None` when the URL has no host. A parsed URL gives no
/// empty name: one with an empty host has none.
fn typed_host(url: &Url) -> Option<String> {
    match url.host() {
        Some(Host::Domain(domain)) => Some(domain.to_owned()),
        Some(Host::Ipv4(address)) => Some(address.to_string()),
        Some(Host::Ipv6(address)) => Some(address.to_string()),
        _ => None,
    }
}

/// What is wrong with a typed camera stream URL: the problem that
/// [`rtsp_url_problem`] finds, or [`StreamUrlProblem::BadHost`] when the host
/// is not one the daemon takes ([`is_valid_host`]).
fn typed_url_problem(url: &str) -> Option<StreamUrlProblem> {
    if let Some(problem) = rtsp_url_problem(url) {
        return Some(problem);
    }
    let parsed = Url::parse(url).ok()?;
    let host = typed_host(&parsed)?;
    (!is_valid_host(&host)).then_some(StreamUrlProblem::BadHost)
}

/// Turns the form into the camera the daemon validates fully, or names the
/// first problem with it. Whitespace around the typed values is dropped,
/// except in the password. The stream URLs carry no credentials. The example
/// of the [module](self) makes a camera.
///
/// # Errors
///
/// The first [`FormProblem`] of the id, the name, the main stream URL, the
/// username, the sub stream URL, and the streams to record, in that order.
pub fn camera_from_form(form: &CameraForm) -> Result<NewCamera, FormProblem> {
    let required = |value: &str, what: &'static str| -> Result<String, FormProblem> {
        let value = value.trim();
        if value.is_empty() {
            Err(FormProblem::Required(what))
        } else {
            Ok(value.to_owned())
        }
    };
    let id = CameraId::try_new(&required(&form.id, "the camera id")?)
        .map_err(|_| FormProblem::CameraId)?;
    let name = required(&form.name, "the camera name")?;
    let rtsp_url = required(&form.rtsp_url, "the RTSP URL")?;
    if let Some(problem) = typed_url_problem(&rtsp_url) {
        return Err(FormProblem::RtspUrl(problem));
    }
    let username = required(&form.username, "the username")?;
    let sub_url = Some(form.sub_url.trim())
        .filter(|url| !url.is_empty())
        .map(str::to_owned);
    if let Some(problem) = sub_url.as_deref().and_then(typed_url_problem) {
        return Err(FormProblem::SubUrl(problem));
    }
    let mut record = Vec::new();
    if form.record_main {
        record.push(StreamKind::Main);
    }
    if form.record_sub {
        record.push(StreamKind::Sub);
    }
    if record.is_empty() {
        return Err(FormProblem::NoStreamToRecord);
    }
    let mut events = Vec::new();
    if form.dahua_cgi {
        events.push(EventSource::DahuaCgi);
    }
    if form.onvif_pull_point {
        events.push(EventSource::OnvifPullPoint);
    }
    Ok(NewCamera {
        id,
        name,
        rtsp_url,
        sub_url,
        username,
        password: form.password.clone(),
        record,
        events,
    })
}

/// The lookup part of the form, as typed. The example of [`stream_request`]
/// fills one.
#[derive(Clone, PartialEq, Eq)]
pub struct LookupForm {
    /// The camera picked among those discovered.
    pub device: Option<DiscoveredDevice>,
    /// The typed stream URL, whose host the lookup asks when no camera is
    /// picked.
    pub rtsp_url: String,
    /// The port of the ONVIF device service.
    pub port: u16,
    /// Whether the device service is reached over HTTPS.
    pub https: bool,
    /// Whether the certificate of the camera is verified.
    pub tls_verify: bool,
    /// The user of the camera.
    pub username: String,
    /// The password of the camera, which no `Debug` output shows.
    pub password: String,
}

impl fmt::Debug for LookupForm {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("LookupForm").finish_non_exhaustive()
    }
}

/// The lookup of the stream URLs of the picked camera, or of the host of the
/// typed stream URL when none is picked, at the port and the scheme of the
/// form. It needs a username.
///
/// # Errors
///
/// [`FormProblem::NoUsername`], then [`FormProblem::NoPort`], then
/// [`FormProblem::NoCamera`] or [`FormProblem::NoHost`] for a typed URL, and
/// [`FormProblem::RtspUrl`] with [`StreamUrlProblem::BadHost`] when its host
/// is not one the daemon takes.
///
/// # Example
///
/// ```
/// use iris_client::forms::{self, FormProblem, LookupForm};
///
/// let form = LookupForm {
///     device: None,
///     rtsp_url: "rtsp://192.0.2.9:554/live".to_owned(),
///     port: 80,
///     https: false,
///     tls_verify: true,
///     username: " viewer ".to_owned(),
///     password: "a password".to_owned(),
/// };
/// let request = forms::stream_request(&form)?;
/// assert_eq!((request.host.as_str(), request.http_port), ("192.0.2.9", 80));
/// assert_eq!(request.username, "viewer");
/// # Ok::<(), FormProblem>(())
/// ```
pub fn stream_request(form: &LookupForm) -> Result<StreamUrlsRequest, FormProblem> {
    let username = form.username.trim();
    if username.is_empty() {
        return Err(FormProblem::NoUsername);
    }
    if form.port == 0 {
        return Err(FormProblem::NoPort);
    }
    let host = if let Some(device) = &form.device {
        device.host.clone()
    } else {
        let url = Url::parse(form.rtsp_url.trim()).map_err(|_| FormProblem::NoCamera)?;
        let Some(host) = typed_host(&url) else {
            return Err(FormProblem::NoHost);
        };
        if !is_valid_host(&host) {
            return Err(FormProblem::RtspUrl(StreamUrlProblem::BadHost));
        }
        host
    };
    Ok(StreamUrlsRequest {
        host,
        http_port: form.port,
        https: form.https,
        tls_verify: form.tls_verify,
        username: username.to_owned(),
        password: form.password.clone(),
    })
}

/// The scheme a device service is reached over. The example of
/// [`port_for_scheme`] names one.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum DeviceScheme {
    /// Plain HTTP, whose default port is 80.
    Http,
    /// HTTPS, whose default port is 443.
    Https,
}

/// The port of the device service after its scheme changes to `scheme`: a
/// port at the default of the other scheme follows the scheme, and any other
/// port stays.
///
/// # Example
///
/// ```
/// use iris_client::forms::{DeviceScheme, port_for_scheme};
///
/// assert_eq!(port_for_scheme(80, DeviceScheme::Https), 443);
/// assert_eq!(port_for_scheme(8080, DeviceScheme::Https), 8080);
/// ```
#[must_use]
pub fn port_for_scheme(port: u16, scheme: DeviceScheme) -> u16 {
    match (port, scheme) {
        (80, DeviceScheme::Https) => 443,
        (443, DeviceScheme::Http) => 80,
        (port, _) => port,
    }
}

/// The main and the sub stream URL that the profiles of a camera fill in: the
/// first and the second.
///
/// # Example
///
/// ```
/// use iris_client::api::ProfileStream;
/// use iris_client::forms::stream_fill;
///
/// let main = ProfileStream {
///     token: "p1".to_owned(),
///     name: "main".to_owned(),
///     url: "rtsp://192.0.2.5/1".to_owned(),
/// };
/// let filled = stream_fill(&[main]);
/// assert_eq!(filled, Some(("rtsp://192.0.2.5/1".to_owned(), None)));
/// ```
#[must_use]
pub fn stream_fill(streams: &[ProfileStream]) -> Option<(String, Option<String>)> {
    let main = streams.first()?.url.clone();
    Some((main, streams.get(1).map(|stream| stream.url.clone())))
}

/// The label of a discovered camera: its name or its hardware, then its
/// device service, with an IPv6 address in brackets.
///
/// # Example
///
/// ```
/// use iris_client::api::DiscoveredDevice;
/// use iris_client::forms::device_label;
///
/// let device = DiscoveredDevice {
///     endpoint: "urn:uuid:1".to_owned(),
///     host: "192.0.2.5".to_owned(),
///     port: 8080,
///     https: false,
///     name: Some("Garage".to_owned()),
///     hardware: None,
///     location: None,
/// };
/// assert_eq!(device_label(&device), "Garage (http://192.0.2.5:8080)");
/// ```
#[must_use]
pub fn device_label(device: &DiscoveredDevice) -> String {
    let what = device
        .name
        .as_deref()
        .or(device.hardware.as_deref())
        .unwrap_or("camera");
    let scheme = if device.https { "https" } else { "http" };
    let host = if device.host.contains(':') {
        format!("[{}]", device.host)
    } else {
        device.host.clone()
    };
    format!("{what} ({scheme}://{host}:{})", device.port)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn valid_form() -> CameraForm {
        CameraForm {
            id: "cam8".into(),
            name: "Garage".into(),
            rtsp_url: "rtsp://192.0.2.10/x".into(),
            sub_url: "rtsp://192.0.2.10/y".into(),
            username: "viewer".into(),
            password: "p".into(),
            record_main: true,
            record_sub: false,
            dahua_cgi: false,
            onvif_pull_point: true,
        }
    }

    /// The request of the form as typed: spaces around the id, the RTSP URL,
    /// and the password, a blank sub URL, both streams to record, and the
    /// Dahua CGI events.
    fn typed_camera() -> NewCamera {
        camera_from_form(&CameraForm {
            id: " cam8 ".into(),
            rtsp_url: " rtsp://192.0.2.10:554/cam/realmonitor?channel=1&subtype=0 ".into(),
            sub_url: "  ".into(),
            password: " p ass ".into(),
            record_sub: true,
            dahua_cgi: true,
            onvif_pull_point: false,
            ..valid_form()
        })
        .unwrap()
    }

    /// The text of the first problem of `valid_form` after `mutate`.
    fn problem(mutate: impl Fn(&mut CameraForm)) -> Option<String> {
        let mut broken = valid_form();
        mutate(&mut broken);
        camera_from_form(&broken)
            .err()
            .map(|problem| problem.to_string())
    }

    #[test]
    fn the_add_camera_form_trims_the_id() {
        assert_eq!(typed_camera().id.as_str(), "cam8");
    }

    #[test]
    fn the_add_camera_form_trims_the_name() {
        let camera = camera_from_form(&CameraForm {
            name: " Garage ".into(),
            ..valid_form()
        })
        .unwrap();
        assert_eq!(camera.name, "Garage");
    }

    #[test]
    fn the_add_camera_form_trims_the_rtsp_url() {
        assert_eq!(
            typed_camera().rtsp_url,
            "rtsp://192.0.2.10:554/cam/realmonitor?channel=1&subtype=0"
        );
    }

    #[test]
    fn the_add_camera_form_trims_the_username() {
        let camera = camera_from_form(&CameraForm {
            username: " viewer ".into(),
            ..valid_form()
        })
        .unwrap();
        assert_eq!(camera.username, "viewer");
    }

    #[test]
    fn a_typed_sub_url_is_sent_trimmed() {
        let camera = camera_from_form(&CameraForm {
            sub_url: " rtsp://192.0.2.10/y ".into(),
            ..valid_form()
        })
        .unwrap();
        assert_eq!(camera.sub_url.as_deref(), Some("rtsp://192.0.2.10/y"));
    }

    #[test]
    fn a_blank_sub_url_is_left_to_the_daemon() {
        assert_eq!(typed_camera().sub_url, None);
    }

    #[test]
    fn the_password_keeps_its_spaces() {
        assert_eq!(typed_camera().password, " p ass ");
    }

    #[test]
    fn the_record_boxes_name_the_streams_to_record() {
        assert_eq!(typed_camera().record, [StreamKind::Main, StreamKind::Sub]);
    }

    #[test]
    fn the_main_box_alone_records_the_main_stream() {
        let camera = camera_from_form(&valid_form()).unwrap();
        assert_eq!(camera.record, [StreamKind::Main]);
    }

    #[test]
    fn the_event_boxes_name_the_event_sources() {
        assert_eq!(typed_camera().events, [EventSource::DahuaCgi]);
    }

    #[test]
    fn both_event_boxes_name_both_sources_in_their_order() {
        let camera = camera_from_form(&CameraForm {
            dahua_cgi: true,
            ..valid_form()
        })
        .unwrap();
        assert_eq!(
            camera.events,
            [EventSource::DahuaCgi, EventSource::OnvifPullPoint]
        );
    }

    #[test]
    fn the_request_sends_the_camera_id_as_text() {
        let json = serde_json::to_value(typed_camera()).unwrap();
        assert_eq!(json["id"], "cam8");
    }

    #[test]
    fn the_request_leaves_out_a_blank_sub_url() {
        let json = serde_json::to_value(typed_camera()).unwrap();
        assert!(
            json.as_object()
                .is_some_and(|fields| !fields.contains_key("sub_url")),
            "{json}"
        );
    }

    #[test]
    fn the_new_camera_redacts_its_password() {
        let camera = camera_from_form(&CameraForm {
            password: "p ass".into(),
            ..valid_form()
        })
        .unwrap();
        assert!(!format!("{camera:?}").contains("p ass"), "{camera:?}");
    }

    #[test]
    fn a_form_shows_nothing_of_what_was_typed() {
        let form = CameraForm {
            password: "a-sentinel-password".into(),
            ..valid_form()
        };
        assert_eq!(format!("{form:?}"), "CameraForm { .. }");
    }

    #[test]
    fn a_lookup_form_shows_nothing_of_what_was_typed() {
        let form = LookupForm {
            password: "a-sentinel-password".into(),
            ..lookup_form(None, "rtsp://192.0.2.9/live")
        };
        assert_eq!(format!("{form:?}"), "LookupForm { .. }");
    }

    #[test]
    fn a_blank_camera_id_is_required() {
        assert_eq!(
            problem(|form| form.id.clear()).as_deref(),
            Some("the camera id is required")
        );
    }

    #[test]
    fn a_camera_id_the_daemon_refuses_is_named() {
        assert_eq!(
            problem(|form| form.id = "Cam 8".into()).as_deref(),
            Some("the camera id must be 1 to 32 lowercase letters, digits, - and _")
        );
    }

    #[test]
    fn a_blank_camera_name_is_required() {
        assert_eq!(
            problem(|form| form.name = " ".into()).as_deref(),
            Some("the camera name is required")
        );
    }

    #[test]
    fn a_blank_rtsp_url_is_required() {
        assert_eq!(
            problem(|form| form.rtsp_url.clear()).as_deref(),
            Some("the RTSP URL is required")
        );
    }

    #[test]
    fn an_rtsp_url_of_another_scheme_is_named() {
        assert_eq!(
            problem(|form| form.rtsp_url = "http://x/".into()).as_deref(),
            Some("the RTSP URL must start with rtsp://")
        );
    }

    #[test]
    fn an_rtsp_url_with_credentials_is_named() {
        assert_eq!(
            problem(|form| form.rtsp_url = "rtsp://viewer:secret@192.0.2.10/x".into()).as_deref(),
            Some("the RTSP URL cannot carry credentials; enter them as the username and password")
        );
    }

    #[test]
    fn a_sub_url_with_a_problem_is_named() {
        assert_eq!(
            problem(|form| form.sub_url = "rtsp:y".into()).as_deref(),
            Some("the sub URL names no host")
        );
    }

    #[test]
    fn a_main_url_with_a_host_the_daemon_refuses_is_named() {
        assert_eq!(
            camera_from_form(&CameraForm {
                rtsp_url: "rtsp://камера.example/live".into(),
                ..valid_form()
            }),
            Err(FormProblem::RtspUrl(StreamUrlProblem::BadHost))
        );
    }

    #[test]
    fn a_sub_url_with_a_host_the_daemon_refuses_is_named() {
        assert_eq!(
            camera_from_form(&CameraForm {
                sub_url: "rtsp://%41.example/x".into(),
                ..valid_form()
            }),
            Err(FormProblem::SubUrl(StreamUrlProblem::BadHost))
        );
    }

    #[test]
    fn a_form_that_records_no_stream_is_named() {
        let none = |form: &mut CameraForm| {
            form.record_main = false;
            form.record_sub = false;
        };
        assert_eq!(problem(none).as_deref(), Some("record at least one stream"));
    }

    #[test]
    fn a_blank_username_is_required() {
        assert_eq!(
            problem(|form| form.username = " ".into()).as_deref(),
            Some("the username is required")
        );
    }

    #[test]
    fn the_first_problem_of_a_form_is_the_one_named() {
        let both = |form: &mut CameraForm| {
            form.id.clear();
            form.username.clear();
            form.record_main = false;
        };
        assert_eq!(problem(both).as_deref(), Some("the camera id is required"));
        let later = |form: &mut CameraForm| {
            form.username.clear();
            form.sub_url = "rtsp:y".into();
            form.record_main = false;
        };
        assert_eq!(problem(later).as_deref(), Some("the username is required"));
    }

    fn device(name: Option<&str>, host: &str, https: bool) -> DiscoveredDevice {
        DiscoveredDevice {
            endpoint: "urn:uuid:1".into(),
            host: host.into(),
            port: if https { 443 } else { 8080 },
            https,
            name: name.map(str::to_owned),
            hardware: Some("IPC".into()),
            location: None,
        }
    }

    fn lookup_form(device: Option<DiscoveredDevice>, rtsp_url: &str) -> LookupForm {
        LookupForm {
            device,
            rtsp_url: rtsp_url.into(),
            port: 80,
            https: false,
            tls_verify: true,
            username: " viewer ".into(),
            password: "secret".into(),
        }
    }

    #[test]
    fn a_stream_request_asks_the_picked_camera_at_the_form_port() {
        let form = LookupForm {
            port: 443,
            https: true,
            tls_verify: false,
            ..lookup_form(Some(device(Some("Garage"), "192.0.2.5", false)), "")
        };
        let request = stream_request(&form).unwrap();
        assert_eq!(
            (
                request.host.as_str(),
                request.http_port,
                request.https,
                request.tls_verify,
                request.username.as_str()
            ),
            ("192.0.2.5", 443, true, false, "viewer")
        );
    }

    #[test]
    fn a_stream_request_keeps_the_password_as_typed() {
        let form = LookupForm {
            password: " p ass ".into(),
            ..lookup_form(None, "rtsp://192.0.2.9/live")
        };
        assert_eq!(stream_request(&form).unwrap().password, " p ass ");
    }

    #[test]
    fn a_picked_camera_is_asked_though_a_url_is_typed() {
        let form = lookup_form(
            Some(device(None, "192.0.2.5", false)),
            "rtsp://192.0.2.9/live",
        );
        assert_eq!(stream_request(&form).unwrap().host, "192.0.2.5");
    }

    #[test]
    fn a_stream_request_without_a_pick_asks_the_typed_url_host() {
        let typed = stream_request(&lookup_form(None, " rtsp://192.0.2.9:554/live ")).unwrap();
        assert_eq!(
            (typed.host.as_str(), typed.http_port, typed.https),
            ("192.0.2.9", 80, false)
        );
    }

    #[test]
    fn a_typed_ipv6_host_is_asked_without_its_brackets() {
        let named = stream_request(&lookup_form(None, "rtsp://[2001:db8::9]/live")).unwrap();
        assert_eq!(named.host, "2001:db8::9");
    }

    #[test]
    fn a_typed_host_name_is_asked_by_its_name() {
        let named = stream_request(&lookup_form(None, "rtsp://camera.example/live")).unwrap();
        assert_eq!(named.host, "camera.example");
    }

    #[test]
    fn a_typed_host_the_daemon_refuses_is_named_by_the_lookup() {
        for url in ["rtsp://камера.example/live", "rtsp://%41.example/x"] {
            assert_eq!(
                stream_request(&lookup_form(None, url)),
                Err(FormProblem::RtspUrl(StreamUrlProblem::BadHost)),
                "{url}"
            );
        }
    }

    #[test]
    fn a_typed_host_the_daemon_takes_passes() {
        for (url, host) in [
            ("rtsp://CAM.Example/live", "CAM.Example"),
            ("rtsp://cam_1.example/x", "cam_1.example"),
            ("rtsp://192.0.2.9:554/live", "192.0.2.9"),
            ("rtsp://[2001:db8::7]/live", "2001:db8::7"),
        ] {
            assert_eq!(
                stream_request(&lookup_form(None, url)).unwrap().host,
                host,
                "{url}"
            );
        }
    }

    #[test]
    fn a_stream_request_needs_a_username_first() {
        let nameless = LookupForm {
            username: " ".into(),
            port: 0,
            ..lookup_form(None, "")
        };
        assert_eq!(stream_request(&nameless), Err(FormProblem::NoUsername));
    }

    #[test]
    fn a_stream_request_needs_a_port() {
        let portless = LookupForm {
            port: 0,
            ..lookup_form(None, "")
        };
        assert_eq!(stream_request(&portless), Err(FormProblem::NoPort));
    }

    #[test]
    fn a_stream_request_needs_a_camera() {
        assert_eq!(
            stream_request(&lookup_form(None, "")),
            Err(FormProblem::NoCamera)
        );
    }

    #[test]
    fn a_typed_url_without_a_host_is_named() {
        assert_eq!(
            stream_request(&lookup_form(None, "rtsp:live")),
            Err(FormProblem::NoHost)
        );
    }

    #[test]
    fn a_typed_url_with_an_empty_host_is_named() {
        assert_eq!(
            stream_request(&lookup_form(None, "rtsp:///live")),
            Err(FormProblem::NoHost)
        );
    }

    #[test]
    fn a_typed_address_under_a_web_scheme_is_asked() {
        // A URL of a scheme the URL standard knows holds an address as one,
        // where a URL of `rtsp` holds it as a name.
        let typed = stream_request(&lookup_form(None, "http://192.0.2.9/live")).unwrap();
        assert_eq!(typed.host, "192.0.2.9");
    }

    #[test]
    fn each_lookup_problem_has_the_words_a_viewer_shows() {
        let words = [
            FormProblem::NoUsername,
            FormProblem::NoPort,
            FormProblem::NoCamera,
            FormProblem::NoHost,
        ]
        .map(|problem| problem.to_string());
        assert_eq!(
            words,
            [
                "enter the camera's username first",
                "the ONVIF port must be 1 to 65535",
                "pick a discovered camera or type the camera's RTSP URL first",
                "the RTSP URL names no host",
            ]
        );
    }

    #[test]
    fn a_refused_host_is_named_in_the_words_a_viewer_shows() {
        assert_eq!(
            FormProblem::RtspUrl(StreamUrlProblem::BadHost).to_string(),
            "the RTSP URL names a host that is not a plain name or address"
        );
    }

    #[test]
    fn the_port_follows_the_scheme_only_from_its_default() {
        assert_eq!(port_for_scheme(80, DeviceScheme::Https), 443);
        assert_eq!(port_for_scheme(443, DeviceScheme::Http), 80);
        assert_eq!(port_for_scheme(8080, DeviceScheme::Https), 8080);
        assert_eq!(port_for_scheme(8443, DeviceScheme::Http), 8443);
        assert_eq!(port_for_scheme(443, DeviceScheme::Https), 443);
        assert_eq!(port_for_scheme(80, DeviceScheme::Http), 80);
    }

    #[test]
    fn profiles_fill_the_main_url_then_the_sub_url() {
        let stream = |token: &str, url: &str| ProfileStream {
            token: token.into(),
            name: token.into(),
            url: url.into(),
        };
        assert_eq!(stream_fill(&[]), None);
        assert_eq!(
            stream_fill(&[stream("p1", "rtsp://192.0.2.5/1")]),
            Some(("rtsp://192.0.2.5/1".to_owned(), None))
        );
        assert_eq!(
            stream_fill(&[
                stream("p1", "rtsp://192.0.2.5/1"),
                stream("p2", "rtsp://192.0.2.5/2"),
                stream("p3", "rtsp://192.0.2.5/3"),
            ]),
            Some((
                "rtsp://192.0.2.5/1".to_owned(),
                Some("rtsp://192.0.2.5/2".to_owned())
            ))
        );
    }

    #[test]
    fn a_device_label_names_the_camera_before_its_service() {
        assert_eq!(
            device_label(&device(Some("Garage"), "192.0.2.5", false)),
            "Garage (http://192.0.2.5:8080)"
        );
    }

    #[test]
    fn a_device_without_a_name_is_labelled_by_its_hardware() {
        assert_eq!(
            device_label(&device(None, "2001:db8::7", true)),
            "IPC (https://[2001:db8::7]:443)"
        );
    }

    #[test]
    fn a_device_with_neither_is_labelled_a_camera() {
        let bare = DiscoveredDevice {
            hardware: None,
            ..device(None, "192.0.2.5", false)
        };
        assert_eq!(device_label(&bare), "camera (http://192.0.2.5:8080)");
    }
}
