// Copyright 2026 Link Dupont
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import AppKit
import Foundation
import MatrixKit
import Network

/// Owns the sync loop, liveness ticker, and connectivity/wake subscriptions.
/// The facade decides how to handle errors and publishes observable sync state.
@MainActor
final class RelaySyncController {
    private var syncTask: Task<Void, Never>?
    private var watchTask: Task<Void, Never>?
    private var monitor: NWPathMonitor?
    private var wakeTask: Task<Void, Never>?
    private var restartTask: Task<Void, Never>?
    private var lastPathInterfaces: [String]?
    private var pathGeneration = UUID()
    private var loopGeneration = UUID()

    private(set) var stopRequested = false
    private(set) var usingSlidingSync = false
    private(set) var isRestarting = false
    private(set) var lastLivenessBaselineAt: Date?
    var hasLoop: Bool { syncTask != nil }

    func startLoop(
        client: MatrixClient, slidingEnabled: Bool, openRooms: Set<RoomId>,
        onError: @escaping @MainActor (Error) -> Void,
        checkLiveness: @escaping @MainActor () async -> Void
    ) {
        guard syncTask == nil else { return }
        stopRequested = false
        lastLivenessBaselineAt = Date()
        let useSliding = slidingEnabled && client.canUseSlidingSync
        usingSlidingSync = useSliding
        let generation = UUID()
        loopGeneration = generation
        syncTask = Task { [weak self] in
            do {
                if useSliding {
                    let subscriptions = Dictionary(uniqueKeysWithValues:
                        openRooms.map { roomId in
                            (roomId, SlidingSyncRoomSubscription(
                                requiredState: SlidingSyncClient.defaultLists["main"]?.requiredState,
                                timelineLimit: 50))
                        })
                    try await client.startSlidingSync(subscriptions: subscriptions)
                } else {
                    try await client.startSync(filter: .leanInitial)
                }
            } catch {
                guard self?.loopGeneration == generation else { return }
                onError(error)
            }
            if self?.loopGeneration == generation { self?.syncTask = nil }
        }
        startWatch(checkLiveness: checkLiveness)
    }

    private func startWatch(checkLiveness: @escaping @MainActor () async -> Void) {
        guard watchTask == nil else { return }
        watchTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { return }
                await checkLiveness()
            }
        }
    }

    func cancelLoop(stopRequested: Bool = false) {
        self.stopRequested = stopRequested
        loopGeneration = UUID()
        syncTask?.cancel()
        syncTask = nil
    }

    func beginRestart() -> Bool {
        guard !isRestarting else { return false }
        isRestarting = true
        return true
    }

    func finishRestart() {
        isRestarting = false
    }

    func markRestarted() {
        lastLivenessBaselineAt = Date()
    }

    func startNetworkMonitor(
        onPath: @escaping @MainActor (_ connected: Bool, _ interfacesChanged: Bool) -> Void
    ) {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        self.monitor = monitor
        let generation = UUID()
        pathGeneration = generation
        monitor.pathUpdateHandler = { [weak self] path in
            let connected = path.status == .satisfied
            let interfaces = path.availableInterfaces.map(\.name)
            Task { @MainActor in
                guard let self, self.pathGeneration == generation else { return }
                let changed = self.lastPathInterfaces.map { $0 != interfaces } ?? false
                self.lastPathInterfaces = interfaces
                onPath(connected, changed)
            }
        }
        monitor.start(queue: .global(qos: .background))
    }

    func startWakeObserver(onWake: @escaping @MainActor () async -> Void) {
        guard wakeTask == nil else { return }
        wakeTask = Task {
            let wakes = NSWorkspace.shared.notificationCenter.notifications(
                named: NSWorkspace.didWakeNotification)
            for await _ in wakes {
                await onWake()
            }
        }
    }

    func scheduleRestart(
        reason: String, restart: @escaping @MainActor (String) async -> Void
    ) {
        restartTask?.cancel()
        restartTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            await restart(reason)
        }
    }

    func stop() {
        cancelLoop(stopRequested: true)
        watchTask?.cancel()
        watchTask = nil
        monitor?.cancel()
        monitor = nil
        pathGeneration = UUID()
        lastPathInterfaces = nil
        lastLivenessBaselineAt = nil
        wakeTask?.cancel()
        wakeTask = nil
        restartTask?.cancel()
        restartTask = nil
    }
}
