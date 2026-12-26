import Foundation

enum ConcordClientError: LocalizedError {
    case coreNotRunning
    case sessionClosed
    case encodingFailed
    case sendFailed
    case timeout(String)
    case rpcError(code: String, message: String, data: [String: Any]?)

    var errorDescription: String? {
        switch self {
        case .coreNotRunning:
            return "Concord core is not running"
        case .sessionClosed:
            return "Concord RPC session is closed"
        case .encodingFailed:
            return "Failed to encode JSON-RPC payload"
        case .sendFailed:
            return "Failed to send JSON-RPC message to Concord"
        case .timeout(let method):
            return "Concord RPC \(method) timed out"
        case .rpcError(let code, let message, _):
            return "Concord RPC error [\(code)]: \(message)"
        }
    }
}

private func concordDeliverTrampoline(
    context: UnsafeMutableRawPointer?,
    data: UnsafePointer<UInt8>,
    len: Int
) -> Bool {
    guard let context = context else { return false }
    let client = Unmanaged<ConcordClient>.fromOpaque(context).takeUnretainedValue()
    let frame = Data(bytes: data, count: len)
    return client.onDeliver(frame)
}

private func concordReleaseTrampoline(context: UnsafeMutableRawPointer?) {
    guard let context = context else { return }
    Unmanaged<ConcordClient>.fromOpaque(context).release()
}

/// Thread-safe in-process JSON-RPC 2.0 client over `concord_open_callback`.
final class ConcordClient {
    private let lock = NSLock()
    private var session: UInt64 = 0
    private var nextId: Int64 = 0
    private var closed = false
    private var pending: [Int64: (Result<Any?, Error>) -> Void] = [:]

    func open() throws {
        lock.lock()
        defer { lock.unlock() }
        if session != 0 {
            return
        }
        closed = false
        let context = Unmanaged.passRetained(self).toOpaque()
        let handle = concord_open_callback(
            concordDeliverTrampoline,
            context,
            concordReleaseTrampoline
        )
        if handle == 0 {
            // `concordReleaseTrampoline` was already called synchronously by `concord_open_callback`.
            throw ConcordClientError.coreNotRunning
        }
        session = handle
    }

    func close() {
        let handle: UInt64
        let waiters: [(Result<Any?, Error>) -> Void]

        lock.lock()
        handle = session
        session = 0
        closed = true
        waiters = Array(pending.values)
        pending.removeAll()
        lock.unlock()

        if handle != 0 {
            concord_close(handle)
        }
        for waiter in waiters {
            waiter(.failure(ConcordClientError.sessionClosed))
        }
    }

    @discardableResult
    func call(
        method: String,
        params: [String: Any]? = nil,
        timeout: TimeInterval = 30.0
    ) throws -> Any? {
        let semaphore = DispatchSemaphore(value: 0)
        var outcome: Result<Any?, Error> = .failure(ConcordClientError.timeout(method))

        let id: Int64
        let handle: UInt64

        lock.lock()
        if closed || session == 0 {
            lock.unlock()
            throw ConcordClientError.sessionClosed
        }
        nextId += 1
        id = nextId
        handle = session
        pending[id] = { result in
            outcome = result
            semaphore.signal()
        }
        lock.unlock()

        var body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
        ]
        if let params = params {
            body["params"] = params
        }

        guard let encoded = try? JSONSerialization.data(withJSONObject: body, options: []) else {
            removePending(id)
            throw ConcordClientError.encodingFailed
        }

        let sent: Int32 = encoded.withUnsafeBytes { rawBuffer in
            guard let ptr = rawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                return 0
            }
            return concord_send(handle, ptr, encoded.count)
        }

        if sent == 0 {
            removePending(id)
            throw ConcordClientError.sendFailed
        }

        let waitResult = semaphore.wait(timeout: .now() + timeout)
        if waitResult == .timedOut {
            removePending(id)
            throw ConcordClientError.timeout(method)
        }

        switch outcome {
        case .success(let value):
            return value
        case .failure(let error):
            throw error
        }
    }

    private func removePending(_ id: Int64) {
        lock.lock()
        pending.removeValue(forKey: id)
        lock.unlock()
    }

    fileprivate func onDeliver(_ frame: Data) -> Bool {
        lock.lock()
        let isClosed = closed
        lock.unlock()
        if isClosed {
            return false
        }

        guard let object = try? JSONSerialization.jsonObject(with: frame, options: []) as? [String: Any] else {
            return true
        }
        guard let idNum = object["id"] as? NSNumber else {
            return true
        }
        let id = idNum.int64Value

        lock.lock()
        let waiter = pending.removeValue(forKey: id)
        lock.unlock()

        guard let callback = waiter else {
            return true
        }

        if let err = object["error"] as? [String: Any] {
            let data = err["data"] as? [String: Any]
            let code = (data?["kind"] as? String)
                ?? (data?["code"] as? String)
                ?? (err["code"] as? NSNumber)?.stringValue
                ?? "rpc_error"
            let message = (err["message"] as? String) ?? "Unknown RPC error"
            callback(.failure(ConcordClientError.rpcError(code: code, message: message, data: data)))
        } else {
            callback(.success(object["result"]))
        }
        return true
    }
}
