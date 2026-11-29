//! The Swift generator of UniFFI, built at the release the library is built
//! with, so the Swift it writes matches the library's scaffolding.

fn main() {
    uniffi::uniffi_bindgen_swift();
}
