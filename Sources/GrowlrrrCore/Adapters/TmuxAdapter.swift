import Foundation

/// tmux running inside a terminal: returns to the pane that sent the
/// notification, and to the Ghostty terminal displaying that tmux client.
public final class TmuxAdapter: ApplicationAdapter {
    public init() {}

    public func applies(in context: AdapterContext) -> Bool {
        TmuxOrigin.isCandidate(environment: context.environment)
    }

    public func clickCommand(in context: AdapterContext) -> String? {
        let fallback = TmuxReactivation.originFallback(in: context)
        guard let origin = TmuxOrigin.capture(in: context),
            let executable = context.growlrrrExecutable,
            executable.path.hasPrefix("/"),
            FileManager.default.isExecutableFile(atPath: executable.path)
        else { return fallback }
        return TmuxReactivation.clickCommand(
            executable: executable, origin: origin, fallback: fallback)
    }
}
