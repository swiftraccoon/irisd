//! `apple`: the build steps of the Apple viewer, each a subcommand that a
//! `just` recipe of one line runs. `docs/research/15-apple-clients.md` §4
//! decides what each step does.

mod check;
mod child;
mod command;
mod device;
mod ffi;
mod files;
mod handoff;
mod live;
mod mac;
mod signing;
mod simulator;

pub use command::{Args, run};
