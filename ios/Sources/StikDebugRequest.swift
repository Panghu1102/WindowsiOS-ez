// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

enum JITReadiness: Equatable {
    case usable
    case unavailable
    case activationUnsuccessful
    case unableToDetermine

    static func classify(live: Bool, debuggerStatus: Int32, activationAttempted: Bool) -> Self {
        if live { return .usable }
        if debuggerStatus < 0 { return .unableToDetermine }
        if activationAttempted { return .activationUnsuccessful }
        if debuggerStatus == 0 { return .unavailable }
        return .unableToDetermine
    }

    var title: String {
        switch self {
        case .usable: "JIT enabled and usable"
        case .unavailable: "JIT unavailable"
        case .activationUnsuccessful: "JIT activation unsuccessful"
        case .unableToDetermine: "JIT status unknown"
        }
    }
}

enum StikDebugRequest {
    static func url(bundleIdentifier: String?, processIdentifier: Int32, script: Data? = nil) -> URL? {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty, processIdentifier > 0 else { return nil }
        var components = URLComponents()
        components.scheme = "stikdebug"
        components.host = "enable-jit"
        components.queryItems = [
            URLQueryItem(name: "bundle-id", value: bundleIdentifier),
            URLQueryItem(name: "pid", value: String(processIdentifier)),
        ]
        if let script {
            components.queryItems?.append(URLQueryItem(name: "script-data", value: script.base64EncodedString()))
        }
        return components.url
    }

    static func isRunningInLiveContainer(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment["LC_HOME_PATH"] != nil
    }

    static func launchStatus(opened: Bool) -> String {
        opened
            ? "StikDebug opened. Return here and wait for the executable self-test; launch success alone does not enable JIT."
            : "Could not open StikDebug. Install and pair the authorized debugger, then retry."
    }
}
