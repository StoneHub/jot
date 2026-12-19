import ApplicationServices

/// A delayed AX result belongs only to the press and application context that requested it.
struct ShortcutTargetTicket {
    let generation: Int
    let pid: pid_t?

    init(generation: Int, pid: pid_t?) {
        self.generation = generation
        self.pid = pid
    }

    func accepts(generation current: Int, frontmostPID: pid_t?) -> Bool {
        generation == current && frontmostPID == pid
    }

    func accepts(generation current: Int, frontmostPID: pid_t?, targetPID: pid_t, isNonActivating: Bool) -> Bool {
        guard generation == current else { return false }
        return isNonActivating ? frontmostPID == pid : frontmostPID == targetPID
    }
}
