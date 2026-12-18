import ExtensionFoundation
import Foundation
import os

private let workerLog = Logger(ashell_worker_log())

@available(iOS 26.0, *)
extension AppExtensionPoint {
    @Definition
    static var shellWorker: AppExtensionPoint { Name("ShellWorker") }
}

// Concurrent workers: the user's "worker_limit" setting (0 or unset = automatic, the physical
// core count), never more than the bundled ShellWorkerCount extensions. 0 means no workers.
enum ShellWorkerCapacity {
    static var bundled: Int {
        let configured = Bundle.main.object(forInfoDictionaryKey: "ShellWorkerCount")
        return (configured as? NSNumber)?.intValue ?? Int(configured as? String ?? "") ?? 0
    }

    static var physicalCores: Int {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.physicalcpu", &count, &size, nil, 0) == 0 ? Int(count) : 1
    }

    static var current: Int {
        let requested = UserDefaults.standard.integer(forKey: "worker_limit")
        return min(requested > 0 ? requested : physicalCores, bundled)
    }
}

@_cdecl("ashell_extension_capacity")
func shellExtensionCapacity() -> Int32 { Int32(ShellWorkerCapacity.current) }

// NOTE_EXIT without NOTE_EXITSTATUS proves death, not a wait status.
final class ExecutorExitWatch {
    private let source: DispatchSourceRead

    init(pid: pid_t, onExit: @escaping (Int32?) -> Void) throws {
        let queue = kqueue()
        guard queue >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        func fail(_ error: Int32) -> NSError {
            close(queue)
            return NSError(domain: NSPOSIXErrorDomain, code: Int(error))
        }
        guard fcntl(queue, F_SETFD, FD_CLOEXEC) != -1 else { throw fail(errno) }
        let statusFlag = UInt32(NOTE_EXITSTATUS)
        var change = kevent(ident: UInt(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
                            fflags: NOTE_EXIT | statusFlag, data: 0, udata: nil)
        if kevent(queue, &change, 1, nil, 0, nil) == -1 {
            let error = errno
            guard error == EACCES || error == EPERM || error == EINVAL || error == ENOTSUP else { throw fail(error) }
            change.fflags = NOTE_EXIT
            guard kevent(queue, &change, 1, nil, 0, nil) != -1 else { throw fail(errno) }
        }
        source = DispatchSource.makeReadSource(fileDescriptor: queue, queue: .main)
        source.setCancelHandler { close(queue) }
        source.setEventHandler {
            var event = kevent()
            var deadline = timespec(tv_sec: 0, tv_nsec: 0)
            guard kevent(queue, nil, 0, &event, 1, &deadline) == 1,
                  event.ident == UInt(pid), event.fflags & NOTE_EXIT != 0 else { return }
            let status = event.fflags & statusFlag != 0 && (0...0xffff).contains(event.data) ? Int32(event.data) : nil
            onExit(status)
        }
    }

    func start() { source.activate() }
    func cancel() { source.cancel() }
}

// Process lifetime and discovery belong to MainActor. Blocking C ABI calls wait
// only on the calling runner thread, never on the UI actor.
@available(iOS 26.0, *)
@MainActor
final class ShellWorkerPool {
    static let shared = ShellWorkerPool()
    private enum Slot {
        case launching(UUID)
        case connected(UUID, AppExtensionProcess, NSXPCConnection, ((Bool) -> Void)?)
        case retiring(UUID, ((Bool) -> Void)?)

        var generation: UUID {
            switch self {
            case .launching(let generation), .connected(let generation, _, _, _), .retiring(let generation, _): generation
            }
        }
    }
    private var slots: [String: Slot] = [:]

    func connect(requiredGroup: String?) async throws -> NSXPCConnection {
        guard Bundle.main.object(forInfoDictionaryKey: "ShellWorkerCount") != nil else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTSUP))
        }
        let monitor = try await AppExtensionPoint.Monitor(appExtensionPoint: .shellWorker)
        if let requiredGroup {
            guard requiredGroup == Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
            }
        }
        for _ in 0..<100 {
            let capacity = ShellWorkerCapacity.current
            if capacity > 0 && slots.count >= capacity {
                if slots.values.contains(where: { if case .retiring = $0 { return true }; return false }) {
                    try await Task.sleep(for: .milliseconds(100))
                    continue
                }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC), userInfo: [
                    NSLocalizedDescriptionKey: "All shell workers are in use. Close a pane before opening another.",
                    "AShellWorkerCapacityExceeded": true
                ])
            }
            if let identity = monitor.identities.sorted(by: { $0.bundleIdentifier < $1.bundleIdentifier }).first(where: { slots[$0.bundleIdentifier] == nil }) {
                let key = identity.bundleIdentifier
                let generation = UUID()
                slots[key] = .launching(generation)
                do {
                    let process = try await AppExtensionProcess(configuration: .init(appExtensionIdentity: identity, onInterruption: {
                        Task { @MainActor in
                            guard self.slots[key]?.generation == generation else { return }
                            // A connected worker is retired using its spawn-reply PID.
                            if case .launching = self.slots[key] {
                                self.slots.removeValue(forKey: key)
                            }
                        }
                    }))
                    guard slots[key]?.generation == generation else {
                        process.invalidate()
                        throw CancellationError()
                    }
                    let connection = try process.makeXPCConnection()
                    connection.exportedInterface = ashell_spawn_broker_wire_interface()
                    connection.exportedObject = ashell_worker_spawn_broker(connection)
                    slots[key] = .connected(generation, process, connection, nil)
                    return connection
                } catch {
                    if slots[key]?.generation == generation { slots.removeValue(forKey: key) }
                    throw error
                }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT), userInfo: [NSLocalizedDescriptionKey: "Shell worker discovery timed out"])
    }

    func observe(_ connection: NSXPCConnection, pid: pid_t, onExit: ((Int32) -> Void)?, registered: @escaping @Sendable (Int32) -> Void) {
        for (key, slot) in slots {
            guard case .connected(let generation, let process, let stored, nil) = slot, stored === connection else { continue }
            // Names the process to attach a debugger to; see docs/debugging-workers.md.
            workerLog.info("Shell worker process: identity=\(key, privacy: .public) real_pid=\(pid)")
            let finish: (Int32?) -> Void = { [weak self] status in
                Task { @MainActor in
                    guard let self, let current = self.slots[key], current.generation == generation else { return }
                    let cancel: ((Bool) -> Void)?
                    switch current {
                    case .connected(_, _, _, let value), .retiring(_, let value): cancel = value
                    case .launching: return
                    }
                    cancel?(false)
                    onExit?(status ?? Int32(AShellExecutorDeathWithoutStatus))
                    connection.invalidate()
                    process.invalidate()
                    self.slots.removeValue(forKey: key)
                    workerLog.info("Shell worker process exited: identity=\(key, privacy: .public) real_pid=\(pid)")
                }
            }
            if onExit == nil {
                // Immediate launches still use their original liveness-only source.
                let exit = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
                slots[key] = .connected(generation, process, connection, { _ in exit.cancel() })
                exit.setEventHandler { finish(nil) }
                exit.setRegistrationHandler { registered(0) }
                exit.activate()
            } else {
                do {
                    let exit = try ExecutorExitWatch(pid: pid, onExit: finish)
                    slots[key] = .connected(generation, process, connection, { expired in
                        exit.cancel()
                        if expired { onExit?(Int32(AShellExecutorObservationExpired)) }
                    })
                    exit.start()
                    registered(0)
                } catch { registered(Int32((error as NSError).code)) }
            }
            return
        }
        registered(ESRCH)
    }

    func disconnect(_ connection: NSXPCConnection) {
        for (key, slot) in slots {
            guard case .connected(let generation, let process, let stored, let exit) = slot, stored === connection else { continue }
            if exit == nil {
                connection.invalidate()
                process.invalidate()
                slots.removeValue(forKey: key)
                return
            }
            slots[key] = .retiring(generation, exit)
            // Keep the process assertion until exit, with a deadline if observation fails.
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                guard case .retiring(let current, let source) = self.slots[key], current == generation else { return }
                source?(true)
                connection.invalidate()
                process.invalidate()
                self.slots.removeValue(forKey: key)
            }
            return
        }
    }
}

@_cdecl("ashell_extension_observe")
func shellExtensionObserve(_ connection: NSXPCConnection, _ pid: pid_t, _ onExit: (@convention(block) (Int32) -> Void)?) -> Int32 {
    guard #available(iOS 26.0, *) else { return ENOTSUP }
    guard pid > 0 else { return EINVAL }
    guard !Thread.isMainThread else { return EDEADLK }
    let registered = DispatchSemaphore(value: 0)
    let status = OSAllocatedUnfairLock(initialState: EPIPE)
    Task { @MainActor in
        ShellWorkerPool.shared.observe(connection, pid: pid, onExit: onExit) { result in
            status.withLock { $0 = result }
            registered.signal()
        }
    }
    guard registered.wait(timeout: .now() + 1) == .success else { return ETIMEDOUT }
    return status.withLock { $0 }
}

@_cdecl("ashell_extension_disconnect")
func shellExtensionDisconnect(_ connection: NSXPCConnection) {
    if #available(iOS 26.0, *) { Task { @MainActor in ShellWorkerPool.shared.disconnect(connection) } }
}

@_cdecl("ashell_extension_connect")
func shellExtensionConnect(_ requiredGroup: UnsafePointer<CChar>?, _ callback: @escaping @convention(block) (NSXPCConnection?, NSError?) -> Void) {
    guard #available(iOS 26.0, *) else { callback(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTSUP))); return }
    let group = requiredGroup.map { String(cString: $0) }
    Task { @MainActor in
        do { callback(try await ShellWorkerPool.shared.connect(requiredGroup: group), nil) }
        catch { callback(nil, error as NSError) }
    }
}
