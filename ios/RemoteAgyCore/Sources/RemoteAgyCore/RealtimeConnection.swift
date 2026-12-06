import Foundation
import Network

public final class RealtimeConnection: @unchecked Sendable {
    public typealias EventHandler = @Sendable (SequencedEvent) async -> Void
    public typealias StatusHandler = @Sendable (ConnectionStatus) async -> Void

    private let config: BridgeConfiguration
    private let onEvent: EventHandler
    private let onStatusChange: StatusHandler

    private let lock = NSLock()
    private var isStopped = false
    private var latestSeq: UInt64 = 0
    private var reconnectAttempt = 0
    private var currentTask: URLSessionWebSocketTask?
    private var loopTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var pathMonitor: NWPathMonitor?
    private let monitorQueue = DispatchQueue(label: "dev.remoteagy.network-monitor")
    private let decoder = JSONDecoder()

    public init(
        config: BridgeConfiguration,
        initialSeq: UInt64 = 0,
        onEvent: @escaping EventHandler,
        onStatusChange: @escaping StatusHandler
    ) {
        self.config = config
        self.latestSeq = initialSeq
        self.onEvent = onEvent
        self.onStatusChange = onStatusChange
    }

    public func updateCursor(_ seq: UInt64) {
        lock.withLock {
            if seq > latestSeq {
                latestSeq = seq
            }
        }
    }

    public func start() {
        lock.withLock {
            isStopped = false
        }
        startPathMonitor()
        startConnectionLoop()
    }

    public func stop() {
        lock.withLock {
            isStopped = true
        }
        heartbeatTask?.cancel()
        heartbeatTask = nil
        loopTask?.cancel()
        loopTask = nil
        cancelActiveSocket()
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    public func reconnectNow() {
        let stopped = lock.withLock { isStopped }
        guard !stopped else { return }
        cancelActiveSocket()
    }

    private func cancelActiveSocket() {
        let task = lock.withLock { () -> URLSessionWebSocketTask? in
            let t = currentTask
            currentTask = nil
            return t
        }
        task?.cancel(with: .goingAway, reason: nil)
    }

    private func startPathMonitor() {
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        var lastStatus: NWPath.Status?
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let changed = lastStatus != nil && lastStatus != path.status
            lastStatus = path.status
            if changed && path.status == .satisfied {
                self.reconnectNow()
            }
        }
        monitor.start(queue: monitorQueue)
        pathMonitor = monitor
    }

    private func startConnectionLoop() {
        loopTask?.cancel()
        loopTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let stopped = self.lock.withLock { self.isStopped }
                if stopped { break }

                let attempt = self.lock.withLock { self.reconnectAttempt }
                if attempt == 0 {
                    await self.onStatusChange(.connecting)
                } else {
                    await self.onStatusChange(.reconnecting(attempt: attempt))
                }

                await self.runSingleSession()

                let stillStopped = self.lock.withLock { self.isStopped }
                if stillStopped || Task.isCancelled { break }

                let nextAttempt = self.lock.withLock { () -> Int in
                    self.reconnectAttempt += 1
                    return self.reconnectAttempt
                }
                let backoffSeconds = min(15.0, pow(2.0, Double(min(nextAttempt - 1, 4))))
                try? await Task.sleep(nanoseconds: UInt64(backoffSeconds * 1_000_000_000))
            }
            await self.onStatusChange(.disconnected)
        }
    }

    private func runSingleSession() async {
        let cursor = lock.withLock { latestSeq }
        guard let wsURL = config.webSocketURL(afterSeq: cursor) else {
            await onStatusChange(.error("无法生成 WebSocket 地址"))
            return
        }

        let urlConfig = URLSessionConfiguration.default
        urlConfig.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: urlConfig)
        var req = URLRequest(url: wsURL)
        req.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")

        let wsTask = session.webSocketTask(with: req)
        lock.withLock {
            currentTask = wsTask
        }
        wsTask.resume()

        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak wsTask] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let wsTask else { break }
                do {
                    try await wsTask.send(.string("{\"type\":\"ping\"}"))
                } catch {
                    wsTask.cancel(with: .abnormalClosure, reason: nil)
                    break
                }
            }
        }

        defer {
            heartbeatTask?.cancel()
            heartbeatTask = nil
            wsTask.cancel(with: .goingAway, reason: nil)
            session.invalidateAndCancel()
            lock.withLock {
                if currentTask === wsTask {
                    currentTask = nil
                }
            }
        }

        var didReceiveFirstFrame = false
        while !Task.isCancelled {
            do {
                let message = try await wsTask.receive()
                if !didReceiveFirstFrame {
                    didReceiveFirstFrame = true
                    lock.withLock { reconnectAttempt = 0 }
                    await onStatusChange(.connected)
                }

                switch message {
                case .string(let text):
                    if let data = text.data(using: .utf8),
                       let seqEvent = try? decoder.decode(SequencedEvent.self, from: data) {
                        updateCursor(seqEvent.seq)
                        await onEvent(seqEvent)
                    }
                case .data(let data):
                    if let seqEvent = try? decoder.decode(SequencedEvent.self, from: data) {
                        updateCursor(seqEvent.seq)
                        await onEvent(seqEvent)
                    }
                @unknown default:
                    break
                }
            } catch {
                break
            }
        }
    }
}
