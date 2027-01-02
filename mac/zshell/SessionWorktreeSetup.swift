import Foundation

nonisolated enum SessionWorktreeSetup {
    struct Config: Equatable, Sendable {
        let setupCommand: String?
        let copyFiles: [String]
    }

    enum Configuration: Equatable, Sendable {
        case absent
        case invalid
        case configured(Config)

        var setupCommand: String? {
            if case .configured(let config) = self { return config.setupCommand }
            return nil
        }

        var copyFiles: [String] {
            if case .configured(let config) = self { return config.copyFiles }
            return []
        }
    }

    struct Approval {
        let target: SessionWorktreeService.Creation.Target
        let command: String
    }

    struct Launch {
        let approval: Approval
        let worktree: SessionWorktree
        let directoryIdentity: SessionWorktree.FileIdentity

        func script(claimIn directory: URL?, quote: (String) -> String) -> String {
            let unavailable = quote(String(localized: "Worktree setup could not start in this terminal."))
            guard let directory, let gitIdentity = worktree.gitDirectoryIdentity else {
                return "printf '%s\\n' \(unavailable) >&2"
            }
            let target = approval.target
            let root = quote("\(directoryIdentity.device):\(directoryIdentity.inode)")
            let git = quote("\(gitIdentity.device):\(gitIdentity.inode)")
            let branch = quote("refs/heads/\(target.branch)")
            let head = quote(target.head)
            let claim = quote(directory.appendingPathComponent("worktree-setup-claimed").path)
            let skipped = quote(String(localized: "The worktree changed. Setup was skipped."))
            let running = quote(String(localized: "Running worktree setup…"))
            let finished = quote(String(localized: "Worktree setup finished."))
            let failed = quote(String(localized: "Worktree setup failed. The worktree was kept."))

            // The persistent PTY and its fallback share these launch files.
            // Claim the command only once, after checking the live checkout.
            return """
                trap ':' INT
                (
                    trap ':' INT
                    unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_NAMESPACE GIT_INDEX_FILE
                    unset GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
                    unset GIT_QUARANTINE_PATH GIT_GRAFT_FILE GIT_REPLACE_REF_BASE
                    if ! cd -P \(quote(target.path)) ||
                        [ "$(/usr/bin/stat -f '%d:%i' . 2>/dev/null)" != \(root) ] ||
                        ! git_directory="$(/usr/bin/git rev-parse --absolute-git-dir 2>/dev/null)" ||
                        [ "$(/usr/bin/stat -L -f '%d:%i' "$git_directory" 2>/dev/null)" != \(git) ] ||
                        [ "$(/usr/bin/git symbolic-ref --quiet HEAD 2>/dev/null)" != \(branch) ] ||
                        [ "$(/usr/bin/git rev-parse --verify HEAD 2>/dev/null)" != \(head) ]
                    then
                        printf '%s\\n' \(skipped) >&2
                    elif /bin/mkdir \(claim) 2>/dev/null; then
                        printf '%s\\n' \(running)
                        /bin/sh -c \(quote(approval.command))
                        status=$?
                        if [ "$status" -eq 0 ]; then
                            printf '%s\\n' \(finished)
                        else
                            printf '%s (%s)\\n' \(failed) "$status" >&2
                        fi
                    elif [ ! -d \(claim) ]; then
                        printf '%s\\n' \(unavailable) >&2
                    fi
                )
                trap - INT
                """
        }
    }

    static func configuration(for target: SessionWorktreeService.Creation.Target, using runner: any GitCommandRunning)
        async -> Configuration
    {
        let path = ".zshell/worktree.toml"
        // Read the committed blob without following working-copy symlinks,
        // applying filters, or interpreting Git attributes.
        let listing = await runner.run(["ls-tree", "--long", target.head, "--", path], in: target.repositoryRoot)
        guard listing.status == 0 else { return .invalid }
        guard !listing.stdout.isEmpty else { return .absent }
        let entry = listing.stdout.split(whereSeparator: \.isWhitespace)
        guard entry.count == 5, entry[1] == "blob", ["100644", "100755"].contains(entry[0]),
            let size = Int(entry[3]), size <= 16_384
        else { return .invalid }
        let blob = await runner.run(["cat-file", "blob", String(entry[2])], in: target.repositoryRoot)
        guard blob.status == 0, blob.stdout.utf8.count == size else { return .invalid }
        return parse(blob.stdout)
    }

    /// Strictly parses `.zshell/worktree.toml` accepting `setup = "..."`,
    /// `copy_files = ["...", ...]`, or both, with no unknown or duplicate keys.
    static func parse(_ text: String) -> Configuration {
        let content = text.first == "\u{FEFF}" ? text.dropFirst() : text[...]
        var parser = ConfigParser(String(content))
        return parser.parse()
    }

    private struct ConfigParser {
        private let characters: [Character]
        private var offset = 0

        init(_ text: String) {
            self.characters = Array(text)
        }

        private var current: Character? {
            offset < characters.count ? characters[offset] : nil
        }

        private mutating func advance() {
            offset += 1
        }

        private mutating func skipHorizontalWhitespace() {
            while let ch = current, ch == " " || ch == "\t" {
                advance()
            }
        }

        private mutating func skipComment() {
            guard current == "#" else { return }
            while let ch = current, !isNewline(ch) {
                advance()
            }
        }

        private mutating func skipWhitespaceAndComments(newlines: Bool) {
            while let ch = current {
                if ch == " " || ch == "\t" || (newlines && isNewline(ch)) {
                    advance()
                } else if ch == "#" {
                    skipComment()
                } else {
                    break
                }
            }
        }

        private func isNewline(_ ch: Character) -> Bool {
            ch == "\n" || ch == "\r\n" || ch == "\r"
        }

        private mutating func parseIdentifier() -> String? {
            var key = ""
            while let ch = current, ch.isASCII && (ch.isLetter || ch.isNumber || ch == "_" || ch == "-") {
                key.append(ch)
                advance()
            }
            return key.isEmpty ? nil : key
        }

        // Uses the same strict escape rules as `TOML.parseStrictly(..., allowsLegacyEscapes: false)`.
        private mutating func parseBasicString() -> String? {
            guard current == "\"" else { return nil }
            advance()
            var result = ""
            while let ch = current {
                advance()
                if ch == "\"" {
                    return result
                }
                if isNewline(ch) {
                    return nil
                }
                if ch == "\\" {
                    guard let escaped = current else { return nil }
                    advance()
                    switch escaped {
                    case "n": result.append("\n")
                    case "r": result.append("\r")
                    case "t": result.append("\t")
                    case "\\", "\"": result.append(escaped)
                    default: return nil
                    }
                } else {
                    result.append(ch)
                }
            }
            return nil
        }

        private mutating func parseStringArray() -> [String]? {
            guard current == "[" else { return nil }
            advance()
            var items: [String] = []
            var expectsValue = false
            skipWhitespaceAndComments(newlines: true)
            while let ch = current {
                if ch == "]" {
                    advance()
                    return items
                }
                guard let value = parseBasicString() else { return nil }
                guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    value.utf8.count <= SessionWorktreeFileCopy.maximumPathBytes,
                    !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
                else {
                    return nil
                }
                items.append(value)
                guard items.count <= SessionWorktreeFileCopy.maximumFileCount else { return nil }
                expectsValue = false
                skipWhitespaceAndComments(newlines: true)
                if current == "," {
                    advance()
                    expectsValue = true
                    skipWhitespaceAndComments(newlines: true)
                    // Trailing comma before `]` is allowed by TOML 1.0.
                    if current == "]" {
                        expectsValue = false
                        continue
                    }
                } else if current != "]" {
                    return nil
                }
            }
            if expectsValue { return nil }
            return nil
        }

        mutating func parse() -> Configuration {
            var setupCommand: String?
            var copyFiles: [String]?
            skipWhitespaceAndComments(newlines: true)
            while current != nil {
                guard let key = parseIdentifier() else { return .invalid }
                skipHorizontalWhitespace()
                guard current == "=" else { return .invalid }
                advance()
                skipHorizontalWhitespace()
                switch key {
                case "setup":
                    guard setupCommand == nil, let command = parseBasicString(),
                        !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                        !command.unicodeScalars.contains(where: {
                            CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\t"
                        })
                    else { return .invalid }
                    setupCommand = command
                case "copy_files":
                    guard copyFiles == nil, let files = parseStringArray() else { return .invalid }
                    copyFiles = files
                default:
                    return .invalid
                }
                skipHorizontalWhitespace()
                skipComment()
                if let ch = current {
                    guard isNewline(ch) else { return .invalid }
                    advance()
                }
                skipWhitespaceAndComments(newlines: true)
            }
            let files = copyFiles ?? []
            guard setupCommand != nil || !files.isEmpty else { return .absent }
            return .configured(Config(setupCommand: setupCommand, copyFiles: files))
        }
    }
}
