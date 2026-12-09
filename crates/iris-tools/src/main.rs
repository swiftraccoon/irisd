//! `iris-tools`: the operations and research tools beside the daemon.
//!
//! - `daemon-stats LOG` summarises an `irisd run` log.
//! - `soak-sample` takes one host-side sample beside a running service.
//! - `soak-report DIR` computes the soak figures from a sampler directory.
//! - `replay-bench` measures the daemon against replayed cameras.
//! - `rtsp-probe` and `onvif-call` characterise a camera.
//! - `gh-commit` commits the difference from the remote branch through the
//!   GitHub API, which signs the commit.
//! - `standards` checks the tree, a range of commits, or a commit message
//!   against the mechanical rules of `STANDARDS.md` and `AGENTS.md`.
//! - `doc` documents the workspace with warnings as errors, so that the
//!   links between its crates resolve.
//! - `viewer-check` checks the Linux viewer's transport against a running
//!   daemon.
//!
//! No tool changes the recording service or a camera's configuration:
//! `onvif-call` sends only `Get` operations and the PullPoint subscription
//! operations, whose subscriptions expire.

mod apple;
mod bench;
mod daemon;
mod doc;
mod gh_commit;
mod logs;
mod onvif_call;
mod probe_parser;
mod report;
mod rtsp_probe;
mod sample;
mod secret;
mod standards;
mod stats;
mod summary;
mod time;
mod viewer_check;

use clap::{Parser, Subcommand};

#[derive(Parser)]
#[command(version, about)]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Summarise an `irisd run --stats-interval` log: rates and stalls per
    /// stream, writer and catalog peaks, the process trend, notable lines.
    DaemonStats(stats::Args),
    /// Append one host-side sample beside a running service (for a timer).
    SoakSample(sample::Args),
    /// Compute the soak exit-criteria figures from a sampler directory.
    SoakReport(report::Args),
    /// Run the daemon against replayed cameras and report its cost.
    ReplayBench(bench::Args),
    /// Speak RTSP to a camera and report its packetisation and timing.
    RtspProbe(rtsp_probe::Args),
    /// Issue one authenticated ONVIF SOAP read or event-subscription call.
    OnvifCall(onvif_call::Args),
    /// Commit the difference from the remote branch through the GitHub API, which signs it.
    GhCommit(gh_commit::Args),
    /// Check the tree or commits against the mechanical rules of `STANDARDS.md`.
    Standards(standards::Args),
    /// Document the workspace with warnings as errors, so that the links
    /// between its crates resolve.
    Doc,
    /// Check the Linux viewer's transport against a running daemon.
    ViewerCheck(viewer_check::Args),
    /// Run a build step of the Apple viewer.
    Apple(apple::Args),
}

fn main() -> anyhow::Result<()> {
    match Cli::parse().command {
        Command::DaemonStats(args) => stats::run(&args),
        Command::SoakSample(args) => sample::run(&args),
        Command::SoakReport(args) => report::run(&args),
        Command::ReplayBench(args) => bench::run(&args),
        Command::RtspProbe(args) => rtsp_probe::run(&args),
        Command::OnvifCall(args) => onvif_call::run(&args),
        Command::GhCommit(args) => gh_commit::run(&args),
        Command::Standards(args) => standards::run(&args),
        Command::Doc => doc::run(),
        Command::ViewerCheck(args) => viewer_check::run(&args),
        Command::Apple(args) => apple::run(&args),
    }
}
