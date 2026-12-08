enum NativeTerminalExitPresentation {
    static func outcome(rawWaitStatus: Int32?) -> String? {
        guard let rawWaitStatus, (0...0xffff).contains(rawWaitStatus) else { return nil }
        let status = UInt32(rawWaitStatus)
        let termination = status & 0x7f
        if termination == 0 {
            guard status & 0x80 == 0 else { return nil }
            return "exit \((status >> 8) & 0xff)"
        }
        if termination != 0x7f { return "signal \(termination)" }
        return nil
    }

    static func outcome(state: NativeTerminalSession.State, rawWaitStatus: Int32?) -> String? {
        guard state == .exited else { return nil }
        return outcome(rawWaitStatus: rawWaitStatus)
    }
}
