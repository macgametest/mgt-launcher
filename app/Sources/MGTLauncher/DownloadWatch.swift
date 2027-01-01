import Foundation

/// A download that stops making progress is paused and resumed by the app, as had been done by hand when an
/// Xbox download hung on one slow server (Resume opens new connections). Only first installs (Pause keeps their files
/// and Resume starts the store's tool again); updates and checks are left alone. A download counts as stalled when
/// what it has downloaded grew by less than 1 MB in 2 minutes, once it has started and before it has finished. At
/// most 3 restarts per download; after that the log and status say it is stalled.
@MainActor
final class DownloadWatch {
    static let shared = DownloadWatch()
    static let stallSeconds: TimeInterval = 120
    static let maxRestarts = 3

    private var timer: Timer?
    private var last: [String: (mib: Double, since: Date)] = [:]
    private var restarts: [String: Int] = [:]
    /// Downloads this watch paused, so only those are resumed by it.
    private var autoPaused: Set<String> = []

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in
            MainActor.assumeIsolated { DownloadWatch.shared.tick() }
        }
    }

    private func tick() {
        let stores = Stores.shared
        let now = Date()
        for (id, progress) in stores.installs {
            guard progress.isFirstInstall, progress.pid > 0, !progress.paused, stores.downloads[id] != nil,
                  progress.downloadedMiB > 0, progress.percent < 99.5 else {
                last.removeValue(forKey: id)
                continue
            }
            guard let previous = last[id], progress.downloadedMiB <= previous.mib + 1 else {
                last[id] = (progress.downloadedMiB, now)
                continue
            }
            guard now.timeIntervalSince(previous.since) >= Self.stallSeconds else { continue }
            let count = restarts[id, default: 0]
            last[id] = (progress.downloadedMiB, now)
            if count >= Self.maxRestarts {
                if count == Self.maxRestarts {
                    restarts[id] = count + 1
                    let text = "\(progress.title) is not downloading (no progress after \(Self.maxRestarts) restarts). Check the network, or Pause and Resume later."
                    Engine.shared.status = text
                    Engine.shared.report("\(progress.store.title): \(text)")
                }
                continue
            }
            restarts[id] = count + 1
            autoPaused.insert(id)
            Engine.shared.report("\(progress.store.title): \(progress.title) made no progress for 2 minutes; restarting its download (\(count + 1) of \(Self.maxRestarts))")
            stores.pauseInstall(id)
            resumeWhenStopped(id, tries: 0)
        }
        last = last.filter { stores.installs[$0.key] != nil }
        restarts = restarts.filter { stores.installs[$0.key] != nil }
        autoPaused = autoPaused.filter { stores.installs[$0] != nil }
    }

    /// Resume once the paused tool has ended (up to 30 s), unless the user resumed or cancelled meanwhile.
    private func resumeWhenStopped(_ id: String, tries: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            MainActor.assumeIsolated {
                let watch = DownloadWatch.shared
                guard watch.autoPaused.contains(id), let progress = Stores.shared.installs[id], progress.paused else {
                    watch.autoPaused.remove(id)
                    return
                }
                if progress.pid == 0 {
                    watch.autoPaused.remove(id)
                    Stores.shared.resumeInstall(id)
                } else if tries < 15 {
                    watch.resumeWhenStopped(id, tries: tries + 1)
                } else {
                    watch.autoPaused.remove(id)
                    Engine.shared.report("\(progress.store.title): \(progress.title) did not stop for the restart; press Resume")
                }
            }
        }
    }
}
