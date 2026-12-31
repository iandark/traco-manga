import Foundation

/// The limits under which files from outside are decoded: those of linux/src/pdf.rs, and why they
/// differ here is in macos/README.md.
enum Protection {
    /// Address space that one request may take beyond what the process already uses. Well above
    /// what a real page needs: a 600 dpi A4 scan is about 100 MiB decoded.
    static let memoryBudget: UInt64 = 1 << 30

    /// Runs `work` with `memoryBudget` more than what is used now, plus `extra`. Set again for each
    /// request because malloc may keep the addresses of what was freed: with a limit set only once,
    /// they add up until a normal page is refused.
    static func limited<T>(extra: UInt64 = 0, _ work: () throws -> T) throws -> T {
        guard let used = virtualSize(), setLimit(used + extra + memoryBudget) else { throw DecoderError.unprotected }
        return try work()
    }

    /// Like `limited`, and ends the process after `seconds`: nothing can stop a decoder from outside.
    static func timed<T>(extra: UInt64 = 0, seconds: Double = pageTimeout, _ work: () throws -> T) throws -> T {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
        timer.schedule(deadline: .now() + seconds)
        timer.setEventHandler { _exit(9) }
        timer.resume()
        defer { timer.cancel() }
        return try limited(extra: extra, work)
    }

    /// Running out of memory aborts: expected with malicious files, so without a crash report.
    ///
    /// Not in main.swift: there the handler would belong to the main thread, and Swift, on checking
    /// that in the thread that aborts, would hang inside the handler.
    static func endQuietlyOnAbort() {
        signal(SIGABRT) { _ in _exit(8) }
    }

    /// Real memory of the process, which the limit of addresses does not tell.
    static func footprint() -> UInt64 {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? info.ri_phys_footprint : .max
    }

    private static func virtualSize() -> UInt64? {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.virtual_size : nil
    }

    /// Whether the limit is in force, read back.
    private static func setLimit(_ bytes: UInt64) -> Bool {
        var limit = rlimit()
        guard getrlimit(RLIMIT_AS, &limit) == 0 else { return false }
        limit.rlim_cur = min(bytes, limit.rlim_max)
        var applied = rlimit()
        return setrlimit(RLIMIT_AS, &limit) == 0 && getrlimit(RLIMIT_AS, &applied) == 0 && applied.rlim_cur == limit.rlim_cur
    }
}
