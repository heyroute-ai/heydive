import AppKit
import HeyDiveCore

/// Finds new versions in the background and installs one when the user asks for it. Main thread only.
final class UpdateController {
    private enum State {
        case idle
        case working
        /// Downloaded and checked; waiting for the current call or dictation to end.
        case ready(PreparedUpdate)
    }

    private let vm: HeyDiveIslandViewModel
    private let isBusy: () -> Bool
    private let toast: (String, TimeInterval) -> Void
    private var state = State.idle
    private var available: UpdateRelease?
    private var timers: [Timer] = []

    init(vm: HeyDiveIslandViewModel, isBusy: @escaping () -> Bool, toast: @escaping (String, TimeInterval) -> Void) {
        self.vm = vm
        self.isBusy = isBusy
        self.toast = toast
    }

    func start(arguments: [String] = CommandLine.arguments) {
        if arguments.contains("--updated") {
            // Still responsive two seconds in: tell the helper to keep this version.
            after(2) { controller in
                AppUpdater.confirmHealthy()
                HeyDiveLogger.info("update.installed", fields: ["version": HeyDiveConfigStore.version])
                controller.toast("已更新到 \(HeyDiveConfigStore.version)", 3)
            }
        } else if arguments.contains("--update-failed") {
            HeyDiveLogger.error("update.rolled_back", fields: ["version": HeyDiveConfigStore.version])
            after(1) { $0.toast("更新失败，已还原", 3) }
        }
        guard !HeyDiveConfigStore.updatePublicKey.isEmpty else { return }
        if arguments.contains("--update-now") {
            after(1) { $0.updateNow() }
        } else {
            after(5) { $0.checkInBackground() }
        }
        timers.append(Timer.scheduledTimer(withTimeInterval: 24 * 3600, repeats: true) { [weak self] _ in
            self?.checkInBackground()
        })
    }

    /// The footer button: installs the known update, or looks for one first.
    func updateNow() {
        guard case .idle = state else {
            if case .ready = state { toast("结束后自动更新", 2) }
            return
        }
        guard !HeyDiveConfigStore.updatePublicKey.isEmpty else { return toast("此版本不支持更新", 2) }
        state = .working
        vm.updateLabel = "正在更新…"
        Task { @MainActor in
            do {
                let release: UpdateRelease?
                if let known = available {
                    release = known
                } else {
                    vm.updateLabel = "正在检查…"
                    release = try await AppUpdater.check(current: HeyDiveConfigStore.version)
                }
                guard let release = release else {
                    finish(message: "已是最新版本")
                    return
                }
                available = release
                vm.updateLabel = "正在更新…"
                let app = Bundle.main.bundleURL
                guard AppUpdater.canReplace(app) else {
                    HeyDiveLogger.warn("update.not_replaceable")
                    finish(message: "请手动下载安装")
                    if let url = UpdateSource.production.manualDownloadURL(release) { NSWorkspace.shared.open(url) }
                    return
                }
                let prepared = try await AppUpdater.prepare(release, replacing: app)
                HeyDiveLogger.info("update.ready", fields: ["version": release.version])
                state = .ready(prepared)
                if isBusy() {
                    vm.updateLabel = "结束后更新"
                    toast("结束后自动更新", 2)
                }
                installWhenIdle()
            } catch {
                HeyDiveLogger.error("update.failed", fields: ["error": error.localizedDescription])
                finish(message: available == nil ? "检查更新失败" : "更新失败，稍后再试")
            }
        }
    }

    private func checkInBackground() {
        guard case .idle = state, available == nil else { return }
        Task { @MainActor in
            guard let release = try? await AppUpdater.check(current: HeyDiveConfigStore.version) else { return }
            available = release
            HeyDiveLogger.info("update.available", fields: ["version": release.version])
            guard case .idle = state else { return }
            vm.updateLabel = idleLabel
            if !isBusy() { toast("有新版 \(release.version)", 3) }
        }
    }

    private func installWhenIdle() {
        guard case .ready(let prepared) = state else { return }
        guard !isBusy() else { return after(1) { $0.installWhenIdle() } }
        do {
            try prepared.installAfterQuit()
            NSApp.terminate(nil)
        } catch {
            HeyDiveLogger.error("update.failed", fields: ["error": error.localizedDescription])
            finish(message: "更新失败，稍后再试")
        }
    }

    private var idleLabel: String? { available.map { "更新到 \($0.version)" } }

    private func finish(message: String) {
        state = .idle
        vm.updateLabel = idleLabel
        toast(message, 2.4)
    }

    private func after(_ seconds: TimeInterval, _ action: @escaping (UpdateController) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            if let self = self { action(self) }
        }
    }
}
