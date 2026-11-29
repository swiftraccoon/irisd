import Foundation
import IrisFFI

/// What `decoder` reads of `message`: the configuration of an init segment or the sample of
/// a fragment. It gives nothing for a fragment that `iris-client` says to drop, which the
/// feed reads on past. The input of a picture and the input of a sound both read through it.
///
/// - Throws: the `LiveRefusal` that ends the session.
func item(of message: Data, by decoder: LiveDecoder) throws(LiveRefusal) -> LiveItem? {
    do {
        return try decoder.decode(message: message)
    } catch LiveRefusal.Dropped {
        return nil
    } catch let refusal as LiveRefusal {
        throw refusal
    } catch {
        throw .Ended(message: "the binding failed: \(error)")
    }
}

extension SampleBufferError {
    /// The refusal that ends a session whose configuration the platform refused.
    var endsSession: LiveRefusal {
        let status =
            switch self {
            case .configuration(let status), .sample(let status):
                "(\(status))"
            case .range:
                "(a sample outside its message)"
            }
        return .Ended(message: "the platform refused the configuration of the stream \(status)")
    }
}
