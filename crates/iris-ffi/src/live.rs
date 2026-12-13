//! The live feed, as Swift reads it: the limit of a message, and the live
//! decoder of `iris-client` behind an object. Swift hands the decoder each
//! message of a feed as its transport received it. An init segment gives the
//! configuration of a platform decoder, and a fragment gives its one sample
//! as a range of the message, which Swift wraps where it lies.
//! A refusal says whether the session ends or one fragment is dropped, by
//! [`LiveError::ends_session`] of `iris-client`.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use iris_client::live::{self, LIVE_MESSAGE_BYTES, LIVE_SILENCE, LiveError};
use iris_core::time::{TIMESCALE, WallUs};
use iris_mp4::decoder_config::DecoderConfig;
use thiserror::Error as Refusal;
use uniffi::{Enum, Error as Lowered, Object, Record};

use crate::error::chain;

/// The most bytes of one message of a live feed, its type byte included:
/// [`LIVE_MESSAGE_BYTES`] of `iris-client`. The transport of the viewer
/// admits no longer message, and ends a session on one.
///
/// # Example
///
/// ```
/// assert_eq!(iris_ffi::live_message_bytes(), (16 << 20) + 1);
/// ```
#[must_use]
#[uniffi::export]
pub fn live_message_bytes() -> u64 {
    // A `usize` is at most 64 bits wide on every target of the binding.
    LIVE_MESSAGE_BYTES as u64
}

/// The longest a live session waits for anything to arrive: [`LIVE_SILENCE`]
/// of `iris-client`, the answer to its handshake, its first message, and each
/// message after. Swift ends a session as failed when nothing arrives for
/// this long.
///
/// # Example
///
/// ```
/// use std::time::Duration;
///
/// assert_eq!(iris_ffi::live_silence(), Duration::from_secs(10));
/// ```
#[must_use]
#[uniffi::export]
pub fn live_silence() -> Duration {
    LIVE_SILENCE
}

/// The ticks in a second of the times of a [`LiveSample`]: [`TIMESCALE`] of
/// `iris-core`, 90 kHz.
///
/// # Example
///
/// ```
/// assert_eq!(iris_ffi::media_timescale(), 90_000);
/// ```
#[must_use]
#[uniffi::export]
pub fn media_timescale() -> u32 {
    TIMESCALE
}

/// What an init segment configures a decoder with: the [`DecoderConfig`] of
/// `iris-mp4` as owned values, which a record of UniFFI must hold. The
/// example on [`LiveDecoder`] reads one.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Enum)]
pub enum LiveConfig {
    /// An HEVC stream. Its samples carry NAL units behind lengths of four
    /// bytes.
    Hevc {
        /// The video, sequence, and picture parameter sets of the stream,
        /// each a whole NAL unit.
        parameter_sets: Vec<Vec<u8>>,
        /// The width of the picture in pixels.
        width: u16,
        /// The height of the picture in pixels.
        height: u16,
    },
    /// An AAC stream. Each sample is one raw frame.
    Aac {
        /// The `AudioSpecificConfig` of the stream.
        audio_specific_config: Vec<u8>,
        /// The sampling rate in hertz.
        sample_rate: u32,
        /// The number of channels.
        channels: u16,
    },
}

/// The one sample of a fragment, placed in the message that Swift holds:
/// [`LiveSample`](live::LiveSample) of `iris-client` as a record. Swift
/// wraps the range for its decoder. The example on [`LiveDecoder`] reads
/// one.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Record)]
pub struct LiveSample {
    /// Where the sample starts, counted from the first byte of the message,
    /// its type byte included.
    pub offset: u32,
    /// The length of the sample in bytes. The range lies inside the message.
    pub length: u32,
    /// The decode time in ticks of [`media_timescale`], which a viewer orders
    /// and times frames by. A feed has no frame that is shown out of its
    /// decode order, so it is the presentation time too.
    pub decode_time: i64,
    /// The duration in ticks of [`media_timescale`].
    pub duration: i64,
    /// Whether the sample is a sync sample, which a decoder can start at.
    pub is_sync: bool,
    /// The wall time that the daemon gave the sample, in microseconds since
    /// the epoch, or nothing for a fragment without one. It is a label and
    /// no order.
    pub wall_us: Option<i64>,
}

/// What one message of the live feed gives: [`LiveItem`](live::LiveItem) of
/// `iris-client`. The example on [`LiveDecoder`] matches both.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Enum)]
pub enum LiveItem {
    /// An init segment: the configuration that the samples after it decode
    /// with.
    Config {
        /// The configuration.
        config: LiveConfig,
    },
    /// A fragment: its one sample.
    Sample {
        /// The sample.
        sample: LiveSample,
    },
}

/// Why a message gave nothing, and what the viewer does about it. The text
/// is that of the [`LiveError`] of `iris-client`, then that of each source
/// below it. The example on [`LiveDecoder`] shows one.
///
/// The enum is exhaustive, as [`ClientError`](crate::ClientError) is.
#[derive(Clone, Debug, PartialEq, Eq, Refusal, Lowered)]
pub enum LiveRefusal {
    /// The viewer drops the fragment and reads on.
    #[error("{message}")]
    Dropped {
        /// The text of the refusal.
        message: String,
    },
    /// The viewer ends the session. The next one opens with an init segment.
    #[error("{message}")]
    Ended {
        /// The text of the refusal.
        message: String,
    },
}

impl From<LiveError> for LiveRefusal {
    fn from(error: LiveError) -> Self {
        let message = chain(&error);
        if error.ends_session() {
            Self::Ended { message }
        } else {
            Self::Dropped { message }
        }
    }
}

/// The text of the refusal of a configuration that this crate cannot hand
/// over.
const UNKNOWN_CONFIG: &str = "the decoder configuration is of a kind this viewer does not know";

/// Reads the messages of one live feed in order: the
/// [`LiveDecoder`](live::LiveDecoder) of `iris-client` behind a lock, since
/// an object of UniFFI is shared. A view keeps one for each feed, and resets
/// it as each session opens.
///
/// # Panics
///
/// A method panics when the lock is poisoned, which takes a panic in another
/// caller that holds it. The release profile aborts at that panic instead
/// (`panic = "abort"`).
///
/// # Example
///
/// ```
/// # use std::error::Error;
/// use std::slice;
///
/// use iris_client::live;
/// use iris_core::time::WallUs;
/// use iris_ffi::{LiveConfig, LiveDecoder, LiveItem, LiveRefusal};
/// use iris_mp4::fragment::{FragmentHeader, Sample, encode_fragment};
/// # use iris_mp4::boxes::BoxWriter;
/// # use iris_mp4::init::{SampleEntry, build_init_segment};
///
/// // `init` is the init message of an audio feed: AAC-LC at 64 kHz in one
/// // channel.
/// # let mut w = BoxWriter::default();
/// # let mp4a = w.begin(b"mp4a");
/// # w.zeros(6);
/// # w.u16(1); // data_reference_index
/// # w.zeros(8);
/// # w.u16(1); // channelcount
/// # w.u16(16); // samplesize
/// # w.zeros(4);
/// # w.u32(64_000 << 16); // samplerate
/// # let esds = w.begin_full(b"esds", 0, 0);
/// # w.bytes(&[0x03, 22, 0, 1, 0]); // ES_Descriptor: ES_ID 1, no flags
/// # w.bytes(&[0x04, 17, 0x40, 0x15]); // DecoderConfigDescriptor: MPEG-4 audio
/// # w.zeros(11); // bufferSizeDB, maxBitrate, avgBitrate
/// # w.bytes(&[0x05, 2, 0x11, 0x08]); // DecoderSpecificInfo
/// # w.end(esds);
/// # w.end(mp4a);
/// # let entry = SampleEntry::audio(w.into_bytes(), "mp4a.40.2".into());
/// # let mut init = vec![live::MSG_INIT];
/// # init.extend_from_slice(&build_init_segment(&entry));
///
/// // The message of one audio frame, as the daemon builds it.
/// let frame = Sample {
///     data: vec![0x21; 300].into(),
///     duration: 1440,
///     is_sync: true,
/// };
/// let header = FragmentHeader {
///     sequence: 1,
///     decode_time: 90_000,
///     wall: WallUs::new(5_000_000),
/// };
/// let encoded = encode_fragment(&header, slice::from_ref(&frame))?;
/// let mut message = vec![live::MSG_FRAGMENT];
/// message.extend_from_slice(&encoded.prefix);
/// message.extend_from_slice(&frame.data);
/// message.extend_from_slice(&encoded.trailer);
///
/// let decoder = LiveDecoder::new();
/// // Before any init segment nothing decodes in a session, so the viewer
/// // ends it.
/// let ended = LiveRefusal::Ended {
///     message: "live decoder has no configuration".to_owned(),
/// };
/// assert_eq!(decoder.decode(&message), Err(ended.clone()));
///
/// // An init segment gives what a platform decoder is configured with.
/// let LiveItem::Config { config } = decoder.decode(&init)? else {
///     return Err("an init segment gives a configuration".into());
/// };
/// let aac = LiveConfig::Aac {
///     audio_specific_config: vec![0x11, 0x08],
///     sample_rate: 64_000,
///     channels: 1,
/// };
/// assert_eq!(config, aac);
///
/// // A fragment gives its one sample as a range of the message.
/// let LiveItem::Sample { sample } = decoder.decode(&message)? else {
///     return Err("a fragment gives a sample".into());
/// };
/// let start = usize::try_from(sample.offset)?;
/// let end = start + usize::try_from(sample.length)?;
/// assert_eq!(message[start..end], frame.data[..]);
/// assert_eq!((sample.decode_time, sample.duration), (90_000, 1440));
/// assert!(sample.is_sync, "every audio frame is a sync sample");
/// assert_eq!(sample.wall_us, Some(5_000_000));
///
/// // A session opens: the decoder is reset, and refuses a fragment until
/// // the init segment of that session.
/// decoder.reset();
/// assert_eq!(decoder.decode(&message), Err(ended));
/// # Ok::<(), Box<dyn Error>>(())
/// ```
#[derive(Debug, Default, Object)]
pub struct LiveDecoder(Mutex<live::LiveDecoder>);

#[uniffi::export]
impl LiveDecoder {
    /// A decoder that holds no configuration, as at the start of a session.
    /// The example on [`LiveDecoder`] makes one.
    #[must_use]
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    /// Reads one message of the live feed as the transport received it, type
    /// byte included, as [`decode`](live::LiveDecoder::decode) of
    /// `iris-client` does. The message crosses without a copy. The example
    /// on [`LiveDecoder`] hands it an init segment and a fragment.
    ///
    /// # Errors
    ///
    /// [`LiveRefusal::Ended`] when the session ends. That is a message whose
    /// framing breaks the protocol, an init segment that yields no
    /// configuration, and a fragment while the decoder holds none. It is
    /// also a configuration of a kind this crate does not know.
    /// [`LiveRefusal::Dropped`] for a fragment the viewer drops: one that
    /// cannot be read, and one before the sync sample the decoder awaits.
    ///
    /// # Panics
    ///
    /// When the lock is poisoned (see [`LiveDecoder`]).
    pub fn decode(&self, message: &[u8]) -> Result<LiveItem, LiveRefusal> {
        let mut decoder = self.0.lock().expect("live decoder");
        match decoder.decode(message)? {
            live::LiveItem::Config(DecoderConfig::Hevc(hevc)) => Ok(LiveItem::Config {
                config: LiveConfig::Hevc {
                    parameter_sets: hevc.parameter_sets().to_vec(),
                    width: hevc.width(),
                    height: hevc.height(),
                },
            }),
            live::LiveItem::Config(DecoderConfig::Aac(aac)) => Ok(LiveItem::Config {
                config: LiveConfig::Aac {
                    audio_specific_config: aac.audio_specific_config().to_vec(),
                    sample_rate: aac.sample_rate(),
                    channels: aac.channels(),
                },
            }),
            // `DecoderConfig` may gain a variant, which Swift has no decoder
            // for. The decoder holds no configuration Swift was given.
            live::LiveItem::Config(_) => {
                decoder.reset();
                Err(LiveRefusal::Ended {
                    message: UNKNOWN_CONFIG.to_owned(),
                })
            }
            live::LiveItem::Sample(sample) => Ok(LiveItem::Sample {
                sample: LiveSample {
                    offset: sample.offset(),
                    length: sample.len(),
                    decode_time: sample.decode_time().get(),
                    duration: sample.duration().get(),
                    is_sync: sample.is_sync(),
                    wall_us: sample.wall().map(WallUs::get),
                },
            }),
        }
    }

    /// Forgets the configuration, as [`reset`](live::LiveDecoder::reset) of
    /// `iris-client` does. A view calls it as each session opens. The
    /// example on [`LiveDecoder`] resets one.
    ///
    /// # Panics
    ///
    /// When the lock is poisoned (see [`LiveDecoder`]).
    pub fn reset(&self) {
        self.0.lock().expect("live decoder").reset();
    }
}

#[cfg(test)]
mod tests {
    use std::fmt::Write as _;
    use std::thread;

    use iris_mp4::boxes::BoxWriter;
    use iris_mp4::fragment::{FragmentHeader, Sample, encode_fragment};
    use iris_mp4::init::{SampleEntry, build_init_segment};

    use super::*;

    /// A VPS, an SPS, and a PPS: each a NAL unit header of its type and a
    /// byte of payload, as the tests of `iris-client` build them.
    const PARAMETER_SETS: [[u8; 3]; 3] =
        [[32 << 1, 1, 0x0c], [33 << 1, 1, 0x01], [34 << 1, 1, 0xc1]];

    /// The wall time of every fragment of these tests.
    const WALL_US: i64 = 1_763_294_400_123_456;

    /// A VPS, an SPS, and a PPS of a stream of 64 by 64 pixels that ffmpeg
    /// wrote with libx265, as `crates/iris-mp4/tests/ffmpeg_hev1.rs` holds
    /// them. A platform decoder takes them, and does not take
    /// [`PARAMETER_SETS`].
    const DECODABLE_SETS: [&[u8]; 3] = [
        &[
            0x40, 0x01, 0x0c, 0x01, 0xff, 0xff, 0x01, 0x60, 0x00, 0x00, 0x03, 0x00, 0x90, 0x00,
            0x00, 0x03, 0x00, 0x00, 0x03, 0x00, 0x1e, 0x95, 0x98, 0x09,
        ],
        &[
            0x42, 0x01, 0x01, 0x01, 0x60, 0x00, 0x00, 0x03, 0x00, 0x90, 0x00, 0x00, 0x03, 0x00,
            0x00, 0x03, 0x00, 0x1e, 0xa0, 0x20, 0x81, 0x05, 0x96, 0x56, 0x69, 0x24, 0xca, 0xf0,
            0x16, 0x80, 0x80, 0x00, 0x00, 0x03, 0x00, 0x80, 0x00, 0x00, 0x03, 0x00, 0x84,
        ],
        &[0x44, 0x01, 0xc1, 0x72, 0xb4, 0x22, 0x40],
    ];

    /// The init message of an `hvc1` stream of 1920 by 1080 pixels.
    fn hevc_init() -> Vec<u8> {
        let sets: Vec<&[u8]> = PARAMETER_SETS.iter().map(<[u8; 3]>::as_slice).collect();
        hevc_init_of(&sets, 1920, 1080)
    }

    /// The init message of an `hvc1` stream of 64 by 64 pixels whose parameter
    /// sets a platform decoder takes.
    fn decodable_hevc_init() -> Vec<u8> {
        hevc_init_of(&DECODABLE_SETS, 64, 64)
    }

    /// The init message of an `hvc1` stream of `width` by `height` pixels with
    /// the VPS, the SPS, and the PPS of `sets`.
    fn hevc_init_of(sets: &[&[u8]], width: u16, height: u16) -> Vec<u8> {
        let mut w = BoxWriter::default();
        let entry = w.begin(b"hvc1");
        w.zeros(6); // reserved
        w.u16(1); // data_reference_index
        w.zeros(16); // pre_defined and reserved
        w.u16(width);
        w.u16(height);
        w.u32(0x0048_0000); // horizresolution, 72 dpi
        w.u32(0x0048_0000); // vertresolution
        w.u32(0); // reserved
        w.u16(1); // frame_count
        w.zeros(32); // compressorname
        w.u16(0x18); // depth
        w.i16(-1); // pre_defined
        let hvcc = w.begin(b"hvcC");
        w.u8(1); // configurationVersion
        w.bytes(&[0x01, 0x60, 0, 0, 0, 0x90, 0, 0, 0, 0, 0, 0x5a]); // profile, tier, and level
        w.bytes(&[0xf0, 0x00, 0xfc, 0xfd, 0xf8, 0xf8, 0, 0]); // through avgFrameRate
        w.u8(0x0f); // lengthSizeMinusOne: four-byte NAL lengths
        w.u8(3); // numOfArrays
        for nal in sets {
            w.u8(0x80 | (nal[0] >> 1)); // array_completeness and the NAL unit type
            w.u16(1); // numNalus
            w.u16(u16::try_from(nal.len()).expect("a parameter set is short")); // nalUnitLength
            w.bytes(nal);
        }
        w.end(hvcc);
        w.end(entry);
        let entry = SampleEntry::new(w.into_bytes(), "hvc1.1.6.L120.90".into(), width, height);
        init_message(&entry)
    }

    /// The init message of an `mp4a` stream: AAC-LC at 64 kHz in one channel.
    fn aac_init() -> Vec<u8> {
        let mut w = BoxWriter::default();
        let entry = w.begin(b"mp4a");
        w.zeros(6); // reserved
        w.u16(1); // data_reference_index
        w.zeros(8); // reserved
        w.u16(1); // channelcount
        w.u16(16); // samplesize
        w.zeros(4); // pre_defined and reserved
        w.u32(64_000 << 16); // samplerate
        let esds = w.begin_full(b"esds", 0, 0);
        w.bytes(&[0x03, 22, 0, 1, 0]); // ES_Descriptor: ES_ID 1, no flags
        w.bytes(&[0x04, 17, 0x40, 0x15]); // DecoderConfigDescriptor: MPEG-4 audio
        w.zeros(11); // bufferSizeDB, maxBitrate, avgBitrate
        w.bytes(&[0x05, 2, 0x11, 0x08]); // DecoderSpecificInfo
        w.end(esds);
        w.end(entry);
        init_message(&SampleEntry::audio(w.into_bytes(), "mp4a.40.2".into()))
    }

    /// The type byte of an init segment and the init segment of `entry`.
    fn init_message(entry: &SampleEntry) -> Vec<u8> {
        let mut message = vec![live::MSG_INIT];
        message.extend_from_slice(&build_init_segment(entry));
        message
    }

    /// The message of a fragment that holds `samples` at `decode_time`.
    fn fragment(decode_time: u64, samples: &[Sample]) -> Vec<u8> {
        let header = FragmentHeader {
            sequence: 1,
            decode_time,
            wall: WallUs::new(WALL_US),
        };
        let encoded = encode_fragment(&header, samples).expect("the fixture encodes");
        let mut message = vec![live::MSG_FRAGMENT];
        message.extend_from_slice(&encoded.prefix);
        for sample in samples {
            message.extend_from_slice(&sample.data);
        }
        message.extend_from_slice(&encoded.trailer);
        message
    }

    /// The message of one frame of four bytes at 9,000,003,000 ticks.
    fn small_fragment(is_sync: bool) -> Vec<u8> {
        let sample = Sample {
            data: vec![0xab; 4].into(),
            duration: 3000,
            is_sync,
        };
        fragment(9_000_003_000, &[sample])
    }

    /// A frame of 1000 bytes of `0xab` that lasts 3000 ticks.
    fn frame(is_sync: bool) -> Sample {
        Sample {
            data: vec![0xab; 1_000].into(),
            duration: 3000,
            is_sync,
        }
    }

    /// A decoder that has read the HEVC init message.
    fn configured() -> Arc<LiveDecoder> {
        let decoder = LiveDecoder::new();
        decoder.decode(&hevc_init()).expect("a configuration");
        decoder
    }

    /// The sample that a configured decoder reads from a sync frame at
    /// 9,000,003,000 ticks, with the message it lies in.
    fn sync_sample() -> (LiveSample, Vec<u8>) {
        let message = fragment(9_000_003_000, &[frame(/* is_sync */ true)]);
        match configured().decode(&message) {
            Ok(LiveItem::Sample { sample }) => (sample, message),
            other => panic!("no sample: {other:?}"),
        }
    }

    /// A refusal that drops a fragment with `message`.
    fn dropped(message: &str) -> Result<LiveItem, LiveRefusal> {
        Err(LiveRefusal::Dropped {
            message: message.to_owned(),
        })
    }

    /// A refusal that ends the session with `message`.
    fn ended(message: &str) -> Result<LiveItem, LiveRefusal> {
        Err(LiveRefusal::Ended {
            message: message.to_owned(),
        })
    }

    #[test]
    fn the_limit_of_a_message_is_that_of_iris_client() {
        assert_eq!(
            usize::try_from(live_message_bytes()),
            Ok(LIVE_MESSAGE_BYTES)
        );
    }

    #[test]
    fn the_limit_of_a_message_is_16_mib_with_one_byte_for_the_type() {
        assert_eq!(live_message_bytes(), (16 << 20) + 1);
    }

    #[test]
    fn the_limit_of_silence_is_that_of_iris_client() {
        assert_eq!(live_silence(), LIVE_SILENCE);
    }

    #[test]
    fn a_second_of_media_time_is_90_000_ticks() {
        assert_eq!(media_timescale(), 90_000);
    }

    #[test]
    fn an_hevc_init_message_gives_its_sets_with_the_size_of_the_picture() {
        assert_eq!(
            LiveDecoder::new().decode(&hevc_init()),
            Ok(LiveItem::Config {
                config: LiveConfig::Hevc {
                    parameter_sets: PARAMETER_SETS.map(Vec::from).to_vec(),
                    width: 1920,
                    height: 1080,
                },
            })
        );
    }

    #[test]
    fn an_aac_init_message_gives_its_configuration() {
        assert_eq!(
            LiveDecoder::new().decode(&aac_init()),
            Ok(LiveItem::Config {
                config: LiveConfig::Aac {
                    audio_specific_config: vec![0x11, 0x08],
                    sample_rate: 64_000,
                    channels: 1,
                },
            })
        );
    }

    #[test]
    fn a_sample_lies_in_its_message_at_its_offset_for_its_length() {
        let (sample, message) = sync_sample();
        let start = usize::try_from(sample.offset).expect("an offset");
        let end = start + usize::try_from(sample.length).expect("a length");
        assert_eq!(message[start..end], [0xab; 1_000]);
    }

    #[test]
    fn a_sample_carries_the_decode_time_of_its_fragment() {
        assert_eq!(sync_sample().0.decode_time, 9_000_003_000);
    }

    #[test]
    fn a_sample_carries_the_duration_of_its_fragment() {
        assert_eq!(sync_sample().0.duration, 3000);
    }

    #[test]
    fn a_sync_frame_is_a_sync_sample() {
        assert!(sync_sample().0.is_sync);
    }

    #[test]
    fn a_frame_after_the_sync_frame_is_no_sync_sample() {
        let decoder = configured();
        decoder
            .decode(&fragment(0, &[frame(/* is_sync */ true)]))
            .expect("the sync frame");
        let next = decoder.decode(&fragment(3000, &[frame(/* is_sync */ false)]));
        assert!(matches!(next, Ok(LiveItem::Sample { sample }) if !sample.is_sync));
    }

    #[test]
    fn a_sample_carries_the_wall_time_of_its_fragment() {
        assert_eq!(sync_sample().0.wall_us, Some(WALL_US));
    }

    #[test]
    fn an_empty_message_ends_the_session() {
        assert_eq!(LiveDecoder::new().decode(&[]), ended("empty live message"));
    }

    #[test]
    fn an_unknown_type_ends_the_session() {
        assert_eq!(
            LiveDecoder::new().decode(&[0x7f]),
            ended("unknown live message type 0x7f")
        );
    }

    #[test]
    fn a_fragment_before_any_init_segment_ends_the_session() {
        let message = fragment(0, &[frame(/* is_sync */ true)]);
        assert_eq!(
            LiveDecoder::new().decode(&message),
            ended("live decoder has no configuration")
        );
    }

    #[test]
    fn an_init_segment_with_no_sample_entry_ends_the_session() {
        let refused = LiveDecoder::new().decode(&[live::MSG_INIT]);
        assert!(matches!(refused, Err(LiveRefusal::Ended { message }) if !message.is_empty()));
    }

    #[test]
    fn a_frame_before_the_sync_frame_is_dropped() {
        let message = fragment(0, &[frame(/* is_sync */ false)]);
        assert_eq!(
            configured().decode(&message),
            dropped("live decoder awaits a sync sample")
        );
    }

    #[test]
    fn a_fragment_of_two_samples_is_dropped() {
        let message = fragment(0, &[frame(true), frame(false)]);
        assert_eq!(
            configured().decode(&message),
            dropped("live fragment holds 2 samples, not one")
        );
    }

    #[test]
    fn a_fragment_that_does_not_parse_is_dropped() {
        assert_eq!(
            configured().decode(&[live::MSG_FRAGMENT, 1, 2, 3]),
            dropped("malformed live fragment")
        );
    }

    #[test]
    fn a_reset_decoder_refuses_a_fragment_until_the_next_init_segment() {
        let decoder = configured();
        decoder.reset();
        let message = fragment(0, &[frame(/* is_sync */ true)]);
        assert_eq!(
            decoder.decode(&message),
            ended("live decoder has no configuration")
        );
    }

    /// The bytes of `message` in lowercase hexadecimal, two digits to a byte.
    fn hex(message: &[u8]) -> String {
        message.iter().fold(String::new(), |mut digits, byte| {
            write!(digits, "{byte:02x}").expect("a string takes every write");
            digits
        })
    }

    /// The hexadecimal digits of the messages that the Swift tests of the
    /// binding read, with the white space of the file removed.
    fn swift_messages() -> String {
        include_str!("../../../apple/IrisKit/Tests/LiveBytes/LiveBytes.swift")
            .split_whitespace()
            .collect()
    }

    #[test]
    fn the_swift_tests_read_the_hevc_init_message_built_here() {
        assert!(swift_messages().contains(&hex(&hevc_init())));
    }

    #[test]
    fn the_swift_tests_read_the_decodable_hevc_init_message_built_here() {
        assert!(swift_messages().contains(&hex(&decodable_hevc_init())));
    }

    #[test]
    fn the_decodable_hevc_init_message_configures_a_decoder() {
        let config = LiveDecoder::new().decode(&decodable_hevc_init());
        assert!(matches!(&config, Ok(LiveItem::Config { .. })), "{config:?}");
    }

    #[test]
    fn the_swift_tests_read_the_aac_init_message_built_here() {
        assert!(swift_messages().contains(&hex(&aac_init())));
    }

    #[test]
    fn the_swift_tests_read_the_sync_fragment_built_here() {
        assert!(swift_messages().contains(&hex(&small_fragment(/* is_sync */ true))));
    }

    #[test]
    fn the_swift_tests_read_the_fragment_built_here_that_is_no_sync_frame() {
        assert!(swift_messages().contains(&hex(&small_fragment(/* is_sync */ false))));
    }

    /// A decoder whose lock is poisoned: a thread panicked while it held the
    /// lock.
    fn poisoned() -> Arc<LiveDecoder> {
        let decoder = LiveDecoder::new();
        let held = Arc::clone(&decoder);
        let holder = thread::spawn(move || {
            let _guard = held.0.lock().expect("live decoder");
            panic!("a panic that holds the lock");
        });
        assert!(holder.join().is_err());
        decoder
    }

    /// Whether `call` panics.
    fn panics(call: impl FnOnce() + Send + 'static) -> bool {
        thread::spawn(call).join().is_err()
    }

    #[test]
    fn a_decoder_whose_lock_is_poisoned_decodes_nothing() {
        let decoder = poisoned();
        assert!(panics(move || {
            let _ = decoder.decode(&hevc_init());
        }));
    }

    #[test]
    fn a_decoder_whose_lock_is_poisoned_is_not_reset() {
        let decoder = poisoned();
        assert!(panics(move || decoder.reset()));
    }

    #[test]
    fn a_decoder_shared_by_two_threads_reads_for_both() {
        let decoder = configured();
        let message = fragment(0, &[frame(/* is_sync */ true)]);
        let read = |decoder: Arc<LiveDecoder>, message: Vec<u8>| {
            thread::spawn(move || decoder.decode(&message).is_ok())
        };
        let other = read(Arc::clone(&decoder), message.clone());
        let this = read(decoder, message);
        assert_eq!(
            (other.join().ok(), this.join().ok()),
            (Some(true), Some(true))
        );
    }
}
