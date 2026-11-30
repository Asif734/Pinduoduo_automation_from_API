import Foundation

enum PDDUIOperationContext {
    @TaskLocal static var lease: UIOperationLease?
}

final class PDDUIOperationLeaseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var current: UIOperationLease?

    func activate(_ lease: UIOperationLease) {
        lock.lock()
        current = lease
        lock.unlock()
    }

    func validate() throws {
        lock.lock()
        let lease = current
        lock.unlock()
        guard let lease else { throw UIOperationLeaseError.revoked }
        if let owner = PDDUIOperationContext.lease {
            guard owner == lease else { throw UIOperationLeaseError.revoked }
            try owner.validate()
        }
        try lease.validate()
    }

    func revoke(operationID: UUID) {
        lock.lock()
        if current?.operationID == operationID { current = nil }
        lock.unlock()
    }
}

@MainActor
final class LeaseValidatedPDDAXBackend: PDDAXBackend {
    private let base: any PDDAXBackend
    private let gate: PDDUIOperationLeaseGate

    init(base: any PDDAXBackend, gate: PDDUIOperationLeaseGate) {
        self.base = base
        self.gate = gate
    }

    func requestAccessibilityRefresh() throws {
        try gate.validate()
        try base.requestAccessibilityRefresh()
        try gate.validate()
    }

    func readSemanticTree() throws -> PDDAXSemanticTree {
        try gate.validate()
        let result = try base.readSemanticTree()
        try gate.validate()
        return result
    }

    func readSemanticTreeForObservation() throws -> PDDAXSemanticTree {
        try gate.validate()
        let result = try base.readSemanticTreeForObservation()
        try gate.validate()
        return result
    }

    func bindElement(_ id: AXElementToken) throws -> @MainActor (AXElementToken) -> Bool {
        try gate.validate()
        return try base.bindElement(id)
    }

    func performPress(_ id: AXElementToken) throws {
        try gate.validate()
        try base.performPress(id)
        try gate.validate()
    }

    func scrollToVisible(_ id: AXElementToken) throws -> Bool {
        try gate.validate()
        let scrolled = try base.scrollToVisible(id)
        try gate.validate()
        return scrolled
    }

    func setValue(_ text: String, on id: AXElementToken) throws {
        try gate.validate()
        try base.setValue(text, on: id)
        try gate.validate()
    }

    func value(of id: AXElementToken) throws -> String {
        try gate.validate()
        let result = try base.value(of: id)
        try gate.validate()
        return result
    }
}
