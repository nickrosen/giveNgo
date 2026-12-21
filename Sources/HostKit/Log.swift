import Foundation
import os

/// The host's diagnostic log (unified logging, subsystem com.givengo.host). Never log secrets or
/// screen contents here: the audit log and traces have their own redaction.
public enum HostLog {
    public static func logger(_ category: String) -> Logger {
        Logger(subsystem: "com.givengo.host", category: category)
    }
}
