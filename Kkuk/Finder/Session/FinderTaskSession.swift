import Foundation

package struct FinderCompressionRequest: Identifiable {
    package let id = UUID()
    package let inputs: [URL]
    package let inputCount: Int

    package init(inputs: [URL]) {
        self.inputs = inputs
        inputCount = Set(inputs).count
    }
}

package struct FailedFinderRequest: Identifiable {
    package let request: FinderCompressionRequest
    package let reason: String
    package let relativePath: String?
    package let requiresReselection: Bool
    package var id: UUID { request.id }
}

// Session records own identity and transitions; execution and UI remain outside.
package struct FinderTaskSession {
    package private(set) var pending: [FinderCompressionRequest] = []
    package private(set) var failures: [FailedFinderRequest] = []
    package private(set) var active: FinderCompressionRequest?

    package init() {}

    package var hasTasks: Bool { !pending.isEmpty || !failures.isEmpty }
    package func canFinish(busy: Bool, acceptsInput: Bool, hasResult: Bool) -> Bool {
        !busy && acceptsInput && hasResult && active == nil && !hasTasks
    }
    package mutating func enqueue(_ inputs: [URL]) { pending.append(FinderCompressionRequest(inputs: inputs)) }
    // Selection and activation are one transition: callers cannot dequeue a task
    // without recording it as active, or replace work already in progress.
    package mutating func startNext() -> FinderCompressionRequest? {
        guard active == nil, !pending.isEmpty else { return nil }
        let request = pending.removeFirst()
        active = request
        return request
    }
    package mutating func startRetry(id: UUID) -> FinderCompressionRequest? {
        guard active == nil, !pending.contains(where: { $0.id == id }),
              let failure = failures.first(where: { $0.id == id }), !failure.requiresReselection else { return nil }
        active = failure.request
        return failure.request
    }
    package mutating func succeed() {
        if let active { failures.removeAll { $0.id == active.id } }
        active = nil
    }
    package mutating func fail(reason: String?, relativePath: String? = nil, requiresReselection: Bool = false) {
        defer { active = nil }
        guard let active, let reason else { return }
        let record = FailedFinderRequest(request: active, reason: reason, relativePath: relativePath,
                                         requiresReselection: requiresReselection)
        if let index = failures.firstIndex(where: { $0.id == active.id }) { failures[index] = record }
        else { failures.append(record) }
    }
    package func canDismiss(id: UUID) -> Bool {
        active?.id != id && failures.contains { $0.id == id }
    }
    package mutating func dismiss(id: UUID) -> Bool {
        guard active?.id != id, let index = failures.firstIndex(where: { $0.id == id }) else { return false }
        failures.remove(at: index)
        return true
    }
    package mutating func removePending(id: UUID) { pending.removeAll { $0.id == id } }
    package mutating func discardPending() { pending.removeAll() }
}
