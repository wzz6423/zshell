import Combine

#if !ZSHELL_BUILT_APP
    enum AppCommand {
        case searchFileContents, openFile, find, findAndReplace, findNext, findPrevious, useSelectionForFind
    }

    @MainActor
    final class AppSettings: ObservableObject {
        static let shared = AppSettings()
        @Published private(set) var disabledCommands: Set<AppCommand> = []

        func isCommandEnabled(_ command: AppCommand) -> Bool {
            !disabledCommands.contains(command)
        }

        func setCommandEnabled(_ enabled: Bool, for command: AppCommand) {
            if enabled { disabledCommands.remove(command) } else { disabledCommands.insert(command) }
        }
    }
#endif
