//! Fuzzes the check of a downloaded export (`iris_client::export_file::check`):
//! arbitrary bytes are scanned with and without CRC verification, and each
//! accepted scan's init segment is checked against the scan. Nothing may
//! panic. The scan without the checksum reaches the arithmetic far more
//! often, because arbitrary bytes need not carry a valid trailer.
#![no_main]

use std::io::Cursor;

use iris_client::export_file;
use iris_mp4::reader::{ScanOptions, scan};
use libfuzzer_sys::fuzz_target;

fuzz_target!(|data: &[u8]| {
    let verified = ScanOptions {
        verify_crc: true,
        collect_samples: false,
    };
    let unchecked = ScanOptions {
        verify_crc: false,
        collect_samples: false,
    };
    for options in [verified, unchecked] {
        let Ok(report) = scan(Cursor::new(data), options) else {
            continue;
        };
        let init_len = usize::try_from(report.init_len)
            .unwrap_or(usize::MAX)
            .min(data.len());
        let _ = export_file::check(&data[..init_len], &report);
    }
});
