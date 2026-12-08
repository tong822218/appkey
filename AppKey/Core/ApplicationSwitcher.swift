import AppKit
import Foundation

struct RunningApplicationDescriptor: Equatable, Sendable {
    let processIdentifier: pid_t
    let bundleIdentifier: String?
    let bundlePath: String?
    let isFrontmost: Bool
}

enum AppSwitchDecision: Equatable, Sendable {
    case launch(path: String)
    case reopen(processIdentifier: pid_t)
    case hide(processIdentifier: pid_t)
    case missing
}

struct AppSwitchResolver {
    func resolve(
        binding: AppBinding,
        runningApplications: [RunningApplicationDescriptor],
        fileExists: Bool
    ) -> AppSwitchDecision {
        let targetPath = URL(fileURLWithPath: binding.appPath).standardizedFileURL.path
        let exactMatches = runningApplications.filter {
            guard let path = $0.bundlePath else { return false }
            return URL(fileURLWithPath: path).standardizedFileURL.path == targetPath
        }

        let selected: RunningApplicationDescriptor?
        if let frontmostExact = exactMatches.first(where: \.isFrontmost) {
            selected = frontmostExact
        } else if let exact = exactMatches.first {
            selected = exact
        } else if fileExists, let bundleIdentifier = binding.bundleIdentifier {
            let bundleMatches = runningApplications.filter { $0.bundleIdentifier == bundleIdentifier }
            selected = bundleMatches.count == 1 ? bundleMatches[0] : nil
        } else {
            selected = nil
        }

        if let selected {
            return selected.isFrontmost
                ? .hide(processIdentifier: selected.processIdentifier)
                : .reopen(processIdentifier: selected.processIdentifier)
        }

        return fileExists ? .launch(path: targetPath) : .missing
    }
}

@MainActor
protocol ApplicationSwitchingRuntime: AnyObject {
    var runningApplications: [RunningApplicationDescriptor] { get }

    func fileExists(at path: String) -> Bool
    func launch(path: String, completion: @escaping @MainActor (pid_t?, String?) -> Void)
    func bringToFront(processIdentifier: pid_t)
    func reopen(processIdentifier: pid_t) -> Bool
    func hide(processIdentifier: pid_t)
    func signalMissingApplication()
}

@MainActor
final class AppKitApplicationSwitchingRuntime: ApplicationSwitchingRuntime {
    private static let activationRetryDelays: [Duration] = [
        .zero,
        .milliseconds(120),
        .milliseconds(280),
        .milliseconds(600)
    ]

    var runningApplications: [RunningApplicationDescriptor] {
        NSWorkspace.shared.runningApplications.map {
            RunningApplicationDescriptor(
                processIdentifier: $0.processIdentifier,
                bundleIdentifier: $0.bundleIdentifier,
                bundlePath: $0.bundleURL?.path,
                isFrontmost: $0.isActive
            )
        }
    }

    func fileExists(at path: String) -> Bool {
        FileManager.default.fileExists(atPath: path)
    }

    func launch(path: String, completion: @escaping @MainActor (pid_t?, String?) -> Void) {
        open(applicationURL: URL(fileURLWithPath: path), appleEvent: nil, completion: completion)
    }

    func bringToFront(processIdentifier: pid_t) {
        guard let application = NSRunningApplication(processIdentifier: processIdentifier) else { return }
        Task { @MainActor in
            await Self.activate(application)
        }
    }

    /// 发送与再次点击 Dock 图标相同的重开事件，让应用恢复窗口。
    func reopen(processIdentifier: pid_t) -> Bool {
        guard let application = NSRunningApplication(processIdentifier: processIdentifier),
              !application.isTerminated,
              let applicationURL = application.bundleURL?.standardizedFileURL else {
            return false
        }

        let reopenEvent = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEReopenApplication),
            targetDescriptor: NSAppleEventDescriptor(applicationURL: applicationURL),
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        open(applicationURL: applicationURL, appleEvent: reopenEvent) { [weak self] reopenedPID, errorMessage in
            if let errorMessage {
                NSLog("AppKey failed to reopen %@: %@", applicationURL.path, errorMessage)
            }
            self?.bringToFront(processIdentifier: reopenedPID ?? processIdentifier)
        }
        return true
    }

    func hide(processIdentifier: pid_t) {
        NSRunningApplication(processIdentifier: processIdentifier)?.hide()
    }

    func signalMissingApplication() {
        NSSound.beep()
    }

    private func open(
        applicationURL: URL,
        appleEvent: NSAppleEventDescriptor?,
        completion: @escaping @MainActor (pid_t?, String?) -> Void
    ) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.hides = false
        configuration.createsNewApplicationInstance = false
        configuration.allowsRunningApplicationSubstitution = false
        configuration.appleEvent = appleEvent
        NSWorkspace.shared.openApplication(
            at: applicationURL.standardizedFileURL,
            configuration: configuration
        ) { application, error in
            let processIdentifier = application?.processIdentifier
            let errorMessage = error?.localizedDescription
            Task { @MainActor in
                completion(processIdentifier, errorMessage)
            }
        }
    }

    private static func activate(_ application: NSRunningApplication) async {
        // 启动服务可能在应用接受激活前返回，短时间重试可避免稍后抢走焦点。
        for delay in activationRetryDelays {
            if delay != .zero {
                try? await Task.sleep(for: delay)
            }

            guard !application.isTerminated, !application.isActive else { return }

            if application.isHidden {
                _ = application.unhide()
            }
            _ = application.activate(options: [.activateAllWindows])
        }
    }
}

@MainActor
final class ApplicationSwitcher {
    private let resolver = AppSwitchResolver()
    private let runtime: any ApplicationSwitchingRuntime

    init(runtime: any ApplicationSwitchingRuntime = AppKitApplicationSwitchingRuntime()) {
        self.runtime = runtime
    }

    func perform(_ binding: AppBinding) {
        let decision = resolver.resolve(
            binding: binding,
            runningApplications: runtime.runningApplications,
            fileExists: runtime.fileExists(at: binding.appPath)
        )
        NSLog("AppKey switch decision for %@: %@", binding.displayName, String(describing: decision))

        switch decision {
        case let .launch(path):
            launchAndActivate(path: path)
        case let .reopen(processIdentifier):
            if !runtime.reopen(processIdentifier: processIdentifier) {
                // 目标进程可能在匹配后退出，按绑定路径重新启动。
                launchAndActivate(path: binding.appPath)
            }
        case let .hide(processIdentifier):
            runtime.hide(processIdentifier: processIdentifier)
        case .missing:
            runtime.signalMissingApplication()
        }
    }

    private func launchAndActivate(path: String) {
        runtime.launch(path: path) { [weak self] processIdentifier, errorMessage in
            if let errorMessage {
                NSLog("AppKey failed to launch %@: %@", path, errorMessage)
                return
            }
            guard let processIdentifier else {
                NSLog("AppKey opened %@ without receiving a running application", path)
                return
            }
            self?.runtime.bringToFront(processIdentifier: processIdentifier)
        }
    }
}
