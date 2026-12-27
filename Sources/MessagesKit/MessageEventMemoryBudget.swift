import Darwin

/// A watch runs in a dedicated CLI process. Darwin's peak resident set includes
/// SQLite and Swift at the same time, even when their allocations have since
/// been released. Sampling stops further work, it cannot prevent an allocation.
final class MessageEventMemoryBudget {
    enum Failure: String, Error { case processMemory }

    private let peak: () -> Int?
    private var remaining = 256

    init(peak: @escaping () -> Int? = residentPeak) {
        self.peak = peak
    }

    private static func residentPeak() -> Int? {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return nil }
        return usage.ru_maxrss  // bytes on Darwin
    }

    func check() throws {
        guard let bytes = peak(), bytes > 0, bytes <= 512 << 20 else {
            throw Failure.processMemory
        }
    }

    /// Avoid a system call at every column or journal operation.
    func checkpoint() throws {
        remaining -= 1
        if remaining == 0 {
            remaining = 256
            try check()
        }
    }
}
