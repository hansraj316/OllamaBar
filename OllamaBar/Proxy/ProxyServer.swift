import Foundation
import Network

/// A request the proxy refused, and why.
struct BlockEvent: Equatable {
    let source: String
    let reason: String
}

/// A generation request the proxy let through, reported before Ollama answers so that failing
/// requests count too.
struct RequestAttempt: Equatable {
    let source: String
    let fingerprint: String?
    var date = Date()
}

final class ProxyServer {
    var onRecord: ((UsageRecord) -> Void)?
    var onBlocked: ((BlockEvent) -> Void)?
    var onAttempt: ((RequestAttempt) -> Void)?
    var onError: ((ProxyError) -> Void)?
    var onReady: (() -> Void)?
    /// Called with the number of requests in flight whenever it changes.
    var onInFlightChange: ((Int) -> Void)?

    /// Written on the main actor, read by every new connection on the listener's queue. The lock
    /// matters now that the snapshot holds dictionaries: copying one while another thread
    /// replaces it could crash.
    var budgetSnapshot: BudgetSnapshot {
        get { snapshotLock.withLock { snapshot } }
        set { snapshotLock.withLock { snapshot = newValue } }
    }
    private var snapshot = BudgetSnapshot(dailyBudgetTokens: 0, todayTotalTokens: 0, budgetMode: .soft)
    private let snapshotLock = NSLock()

    private let port: NWEndpoint.Port
    private let targetURL: URL
    private var listener: NWListener?
    private var activeConnections: [ObjectIdentifier: ProxyConnection] = [:]
    private let connectionsLock = NSLock()

    enum ProxyError: Error { case portConflict, listenerFailed }

    init(port: Int = 11435, targetURL: URL = URL(string: "http://127.0.0.1:11434")!) {
        self.port = NWEndpoint.Port(integerLiteral: NWEndpoint.Port.IntegerLiteralType(port))
        self.targetURL = targetURL
    }

    /// Requests currently in flight through the proxy.
    var activeConnectionCount: Int {
        connectionsLock.withLock { activeConnections.count }
    }

    func start() throws {
        let l = try NWListener(using: .tcp, on: port)
        l.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.onReady?()
            case .failed:
                self.onError?(.listenerFailed)
            default:
                break
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            guard let self else { return }
            let connection = ProxyConnection(
                connection: conn,
                targetURL: self.targetURL,
                budgetSnapshot: self.budgetSnapshot,
                onRecord: self.onRecord,
                onBlocked: self.onBlocked,
                onAttempt: self.onAttempt
            )
            let key = ObjectIdentifier(connection)
            let opened = self.connectionsLock.withLock { () -> Int in
                self.activeConnections[key] = connection
                return self.activeConnections.count
            }
            self.onInFlightChange?(opened)
            connection.onDone = { [weak self] in
                guard let self else { return }
                let remaining = self.connectionsLock.withLock { () -> Int in
                    _ = self.activeConnections.removeValue(forKey: key)
                    return self.activeConnections.count
                }
                self.onInFlightChange?(remaining)
            }
            connection.start()
        }
        l.start(queue: .global(qos: .userInitiated))
        listener = l
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }
}
