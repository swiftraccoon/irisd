# Common tasks. Run `just` to list them.

set shell := ["bash", "-euo", "pipefail", "-c"]

# A gitignored `.env` beside this file sets what differs from one machine to the next, such
# as the C cross compiler and sysroot that `cross-check` names.
set dotenv-load := true

default:
    @just --list

# Format all crates.
fmt:
    cargo fmt --all

# Verify formatting, lints (warnings are errors), docs, tests, the vendored crates' tests, and
# the mechanical rules of STANDARDS.md.
check: fmt-check clippy test doc vendor-test standards

# Everything the CI workflow runs (`.github/workflows/check.yml`), and the tests once more
# with their temporary files on ext4, which is what a CI runner's are on. Run before a push.
ci: check standards-commits msrv audit fuzz-clippy fuzz-build cross-check cross-test references-check ext4-test

# Build and test on the minimum supported Rust version, in a target directory of its own.
msrv:
    CARGO_TARGET_DIR=target/msrv cargo +1.92.0 test --workspace --locked

# Run the tests with their temporary directory on a scratch ext4 image, which reuses a freed
# inode number at once and holds files a tmpfs does not. Needs `mkfs.ext4` and root to mount
# the image (`sudo -n`); it fails where it cannot mount, and does not pass by skipping.
ext4-test:
    #!/usr/bin/env bash
    set -euo pipefail
    image="$PWD/target/ext4-test.img"
    mount="$PWD/target/ext4-test"
    mkdir -p "$mount"
    rm -f "$image"
    truncate -s 8G "$image"
    mkfs.ext4 -q -F "$image"
    sudo -n mount -o loop "$image" "$mount"
    trap 'sudo -n umount "$mount"; rm -f "$image"' EXIT
    sudo -n chown "$(id -u):$(id -g)" "$mount"
    TMPDIR="$mount" cargo test --workspace --locked

# Check every file git tracks or would track against the mechanical rules of STANDARDS.md and
# AGENTS.md. `standards.toml` holds the accepted exceptions.
standards:
    cargo run --quiet --locked -p iris-tools -- standards tree

# Check the commits of a range the same way: the form of each message, and what each says of
# its change.
standards-commits range="origin/main..HEAD":
    cargo run --quiet --locked -p iris-tools -- standards commits {{range}}

# Make git run the checks in this clone: the tree before a commit, the message as it is made.
# The hooks are written into the clone's git directory; the tree holds no executable file.
hooks:
    cargo run --quiet --locked -p iris-tools -- standards hooks

# Lint the fuzz targets with the pinned nightly; `just fuzz-build` builds them.
fuzz-clippy:
    cd fuzz && cargo clippy --locked --bins -- -D warnings

fmt-check:
    cargo fmt --all -- --check
    cargo fmt --manifest-path fuzz/Cargo.toml --all -- --check

clippy:
    cargo clippy --workspace --all-targets --locked -- -D warnings

# The second command builds the binding alone, as the Apple build does. A feature that another
# crate of the workspace turns on for a shared dependency is then absent, so the tests run with
# the features of the Apple build.
test:
    cargo test --workspace --locked
    cargo test -p iris-ffi --locked

# rustdoc resolves a link to another crate of the workspace only when that
# crate's directory is in the output directory as rendering starts. Cargo
# removes a crate's directory while it documents that crate, documents the
# crates in no fixed order, and empties the output directory when another
# rustc made it. `iris-tools doc` checks the workspace, empties the output
# directory, makes each library's directory, documents one crate at a time,
# and documents again after Cargo empties the directory; its module
# documentation gives the whole account.
# Document every crate of the workspace, warnings as errors.
doc:
    cargo run --quiet --locked -p iris-tools -- doc

# The viewer's checks that need a display, which `just check` leaves out: on a virtual one
# (`xvfb-run`), with ffmpeg's libx264 and the GStreamer HLS and H.264 plugins. Run after any
# change to the viewer.
display-test:
    xvfb-run -a cargo test --locked -p iris-gui --bin iris-gui -- --ignored --test-threads=1
    cargo test --locked -p iris-gui --test playback_origin -- --ignored
    cargo test --locked -p iris-gui --test playback_snapshot -- --ignored

# On a machine whose cargo cache lacks these dependencies, run
# `cargo fetch --locked --manifest-path <manifest>` before this recipe.
#
# Test the vendored crates offline through their own manifests and lockfiles.
vendor-test:
    cargo test --offline --locked --manifest-path third_party/oxvif/Cargo.toml
    cargo test --offline --locked --manifest-path third_party/retina/Cargo.toml

# Supply-chain checks of every lockfile (install with `cargo install cargo-audit cargo-deny`).
audit:
    cargo audit
    cargo audit --file fuzz/Cargo.lock
    cargo audit --file third_party/oxvif/Cargo.lock
    cargo audit --file third_party/retina/Cargo.lock
    cargo audit --file .rust-reference/tools/reference-maintenance/Cargo.lock
    cargo deny check
    cargo deny --manifest-path fuzz/Cargo.toml check

# Build every fuzz target with the nightly toolchain pinned in fuzz/rust-toolchain.toml.
fuzz-build:
    cd fuzz && cargo fuzz build

# Mutation-test the given source files with cargo-mutants (`cargo install cargo-mutants`):
# a mutant that survives is logic no test pins down. Runs on a copy of the committed tree,
# because cargo-mutants copies the tree it runs in once per worker, build directories
# included. The lists of caught and missed mutants land in target/mutants/mutants.out, and
# the recipe fails when a mutant is missed.
mutants +files:
    #!/usr/bin/env bash
    set -euo pipefail
    copy=$(mktemp -d)
    trap 'rm -rf "$copy"' EXIT
    git archive HEAD | tar -x -C "$copy"
    out="$PWD/target/mutants"
    cd "$copy"
    cargo mutants -j 2 -o "$out" $(printf -- '-f %s ' {{files}})

# Run the tests of the crates without C dependencies as 64-bit ARM code. They run natively
# on a 64-bit ARM host, and elsewhere under user-mode emulation. The build is in release mode
# because emulated debug code is too slow for the timing tests. Needs
# `rustup target add aarch64-unknown-linux-musl` and, off ARM, a qemu-aarch64-static that
# implements openat2, which the store's tests call.
# Test the crates without C dependencies as 64-bit ARM code.
cross-test:
    #!/usr/bin/env bash
    set -euo pipefail
    export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER=rust-lld
    if [ "$(uname -m)" != aarch64 ]; then
        export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_RUNNER=qemu-aarch64-static
    fi
    cargo test --release --locked --target aarch64-unknown-linux-musl -p iris-core -p iris-h265 -p iris-mp4 -p iris-store -p iris-ingest -p iris-replay -p iris-client

# Lint every crate but the GUI (which needs a GTK sysroot) for 64-bit ARM. Needs
# `rustup target add aarch64-unknown-linux-gnu` and a C cross compiler named by
# CC_aarch64_unknown_linux_gnu; CFLAGS_aarch64_unknown_linux_gnu may add a --sysroot.
cross-check target="aarch64-unknown-linux-gnu":
    cargo clippy --workspace --exclude iris-gui --all-targets --locked --target {{target}} -- -D warnings

# On a Mac with Xcode and the five Apple targets of rustup: the static libraries of iris-ffi
# for iOS, the iOS simulator, and macOS, the Swift UniFFI generates from them, and the
# XCFramework, under apple/IrisKit/Generated/. The binding builds alone, in a target directory
# named for the deployment targets, which cargo does not track.
# Build the Apple viewer's binding and package it.
apple-ffi:
    cargo run --quiet --locked -p iris-tools -- apple ffi

# On a Mac: the binding packaged as `apple-ffi` does, the format of the hand-written Swift,
# the tests of the Swift package on macOS and then in an iPhone simulator that the tool picks,
# and the app built for macOS, the iOS simulator, and iOS, signed with the team of
# apple/Signing.local.xcconfig. Run after any change to apple/ or crates/iris-ffi; `just
# check` leaves these out.
# Check the Apple viewer.
apple-check:
    cargo run --quiet --locked -p iris-tools -- apple check

# When apple/Signing.local.xcconfig is absent, writes it: automatic signing with the team of
# this Mac's Apple Development identity, read from its certificate, and a bundle identifier of
# a fixed prefix and a random suffix, which names no one. Git ignores the file. The tool prints
# neither value, and stops when the certificates name more than one team.
# Write the Apple viewer's signing settings.
apple-signing:
    cargo run --quiet --locked -p iris-tools -- apple signing

# Builds the signed iOS app for the one paired physical iPhone, installs it with devicectl,
# and launches it. IRIS_DEVICE, or a line `IRIS_DEVICE = <udid>` in
# apple/Signing.local.xcconfig, names the device when more than one iPhone is paired. The tool
# prints no device identifier. When IRISD_API and IRISD_TOKEN name a daemon, in the shell or in
# the ignored .env, the tool hands both to the app, which then connects with nothing typed.
# Install the Apple viewer on the paired iPhone and launch it.
apple-device:
    cargo run --quiet --locked -p iris-tools -- apple device

# Builds the signed app for this Mac and opens it. When IRISD_API and IRISD_TOKEN name a
# daemon, in the shell or in the ignored .env, the tool hands both to the app first, which then
# connects with nothing typed. The tool prints neither value.
# Open the Apple viewer on this Mac.
apple-mac:
    cargo run --quiet --locked -p iris-tools -- apple mac

# On a Mac: fetches the camera list from a running daemon with the bearer and passes it
# through the check of iris-client, reads a live feed of each kind of its first camera (its
# sub stream, its main stream, and its sound when it has sound) through the live decoder and
# notes what each init segment configured, fetches the recording of a window through its
# checks, reads the events of a day of that camera page after page, and downloads an export
# of a minute of that camera's main stream through the app's export. IRISD_API names the
# origin of the daemon and IRISD_TOKEN its bearer, both exported in the shell (`read -rs
# IRISD_TOKEN && export IRISD_TOKEN`); neither is printed.
# Check the Apple viewer's camera list, the live feeds, a recording, the events of a day, and
# an export of a minute against a running daemon.
apple-live:
    cargo run --quiet --locked -p iris-tools -- apple live

# Sends each read-only call of the Linux viewer's transport to a running daemon and passes
# every answer through the check of iris-client. The calls are the camera list, the segments of
# the first camera's main stream in the last ten minutes, and its events in the last day. They
# also take the playlist of that window, a keyframe at the last segment's start, thirty samples
# of a live feed of its sub stream, of its main stream, and of its sound when the camera has
# it, and an export of a minute of its main stream. It requires that each init segment's
# configuration suits its feed, and prints what it configured. The export is scanned, checked,
# and removed. IRISD_API names the origin and IRISD_TOKEN its bearer, both exported in the shell
# (`read -rs IRISD_TOKEN && export IRISD_TOKEN`); neither is printed. Every call is a read, so
# nothing changes on the daemon. The export is written under the system's temporary directory.
# Check the Linux viewer's transport against a running daemon.
viewer-live *args:
    cargo run --quiet --locked -p iris-tools -- viewer-check {{args}}

# Release build of the daemon.
build:
    cargo build --release -p irisd

# Record the configured cameras for a given duration (example: just record 10m).
record duration="2m" root="data/recordings":
    cargo run --release -p irisd -- record --config config/cameras.local.toml --root {{root}} --duration {{duration}}

# Verify the reference pack's snapshots against its manifest and run the maintenance tool's tests.
references-check:
    cargo run --locked --manifest-path .rust-reference/tools/reference-maintenance/Cargo.toml -- sync --check
    cargo test --locked --manifest-path .rust-reference/tools/reference-maintenance/Cargo.toml
