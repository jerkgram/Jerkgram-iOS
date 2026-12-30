import Foundation

// Scheduling and replacement belong to the view on the main thread. The queue
// can only read the ticket. No operation holds the slot or its owning view.
final class TideRenderSlot {
    final class Ticket: @unchecked Sendable {
        private let lock = NSLock()
        private var valid = true
        private var work: (@Sendable (Ticket) -> Void)?

        fileprivate init(_ work: @escaping @Sendable (Ticket) -> Void) {
            self.work = work
        }

        var current: Bool {
            lock.lock()
            defer { lock.unlock() }
            return valid
        }

        // A completed DispatchWorkItem stays in the slot until replacement.
        // Move its captures to the worker or discard them on cancellation.
        // The ticket must stay valid for results already posted to the UI.
        fileprivate func takeWork(cancelling: Bool) -> (@Sendable (Ticket) -> Void)? {
            lock.lock()
            defer { lock.unlock() }
            if cancelling { valid = false }
            let work = self.work
            self.work = nil
            return work
        }
    }

    private var pending: (Ticket, DispatchWorkItem)?

    func cancel() {
        _ = pending?.0.takeWork(cancelling: true)
        pending?.1.cancel()
        pending = nil
    }

    func submit(on queue: DispatchQueue, delay: Double = 0, work: @escaping @Sendable (Ticket) -> Void) {
        cancel()
        let ticket = Ticket(work)
        let job = DispatchWorkItem {
            ticket.takeWork(cancelling: false)?(ticket)
        }
        pending = (ticket, job)
        if delay > 0 {
            queue.asyncAfter(deadline: .now() + delay, execute: job)
        } else {
            queue.async(execute: job)
        }
    }

    deinit { cancel() }
}
