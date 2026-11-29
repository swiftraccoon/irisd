import AVFoundation
import CoreMedia

/// The time of the host clock in nanoseconds: the running time that a view with sound reads
/// the arrival of each message from, and places each sample on.
func hostNanoseconds() -> UInt64 {
    let now = CMClockGetTime(CMClockGetHostTimeClock())
    let scaled = CMTimeConvertScale(now, timescale: 1_000_000_000, method: .default)
    return UInt64(clamping: scaled.value)
}

extension AVSampleBufferRenderSynchronizer {
    /// Runs the synchronizer on the time of the host clock, unless it runs. A sample then
    /// plays at the running time it carries, which a pairing counts on that clock.
    func runOnHostTime() {
        guard rate == 0 else {
            return
        }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        setRate(1, time: now, atHostTime: now)
    }
}
