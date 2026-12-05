"""Exercise the production prompt router across its review-snapshot suspension.

python3 -B mac/tests/test_agent_prompt_scope.py
python3 -B mac/tests/test_agent_prompt_scope.py --source-ref <pre-fix-ref>

AppKit ownership, process recognition, terminal input and review preparation use
test doubles. The complete prompt, target lookup and response functions, agent
status models and wire protocol are compiled unchanged.
Fixtures mutate live ownership and agent state while begin is suspended; all
generated sources, binaries and module caches are removed after the run.
"""

import argparse
from pathlib import Path
import re
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]


def declaration(source, pattern, indent=""):
    match = re.search(rf"^{indent}{pattern}.*?^{indent}}}", source, re.MULTILINE | re.DOTALL)
    if match is None:
        raise AssertionError(f"Missing production declaration: {pattern}")
    return match[0] + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-ref", help="Run the same assertions against an earlier revision")
    options = parser.parse_args()

    def source(path):
        if options.source_ref:
            return subprocess.check_output(
                ["git", "show", f"{options.source_ref}:{path}"], cwd=ROOT, text=True)
        return (ROOT / path).read_text()

    router = source("mac/zshell/ZshellAutomationRouter.swift")
    agent = source("mac/zshell/AgentAutomation.swift")
    reporting = source("mac/zshell/AgentStatusReporting.swift")
    with tempfile.TemporaryDirectory(prefix="zshell-agent-prompt-scope-") as directory:
        temporary = Path(directory)
        protocol = temporary / "Protocol.swift"
        protocol.write_text(source("mac/zshell/ZshellAutomationProtocol.swift"))
        model = temporary / "AgentModels.swift"
        model.write_text("import Foundation\n" + "\n".join([
            declaration(agent, r"nonisolated enum ZshellAgentPhase\b"),
            declaration(agent, r"enum ZshellAgentStateAuthority\b"),
            declaration(agent, r"struct ZshellAgentStatus\b"),
            declaration(reporting, r"nonisolated enum ZshellAgentAttention\b"),
            declaration(reporting, r"struct ZshellAgentTaskStatus\b"),
        ]))
        probe = temporary / "Router.swift"
        methods = ["promptAgent", "targetPane", "targetAgent", "context", "projectContexts",
                   "paneSnapshot", "isSafePromptText", "readOnlyFailure", "inputFailure",
                   "success", "failure"]
        extracted = [declaration(router, r"struct PaneContext\b", "    ")]
        extracted += [declaration(router, rf"(?:private )?static func {name}\(", "    ") for name in methods]
        extracted += [declaration(router, r"private static func agentSnapshot\(", "    ")]
        probe.write_text("import Foundation\n@MainActor enum ZshellAutomationRouter {\n"
                         + "\n".join(extracted) + """
    static func submit(_ request: ZshellAutomationRequest, callerID: UUID) async -> ZshellAutomationResponse {
        guard let caller = context(forSession: callerID) else {
            return failure(request, "caller_closed", "Caller is closed")
        }
        return await promptAgent(request, caller: caller)
    }
}
""")
        binary = temporary / "agent-prompt-scope"
        subprocess.run([
            "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5", "-warnings-as-errors",
            "-default-isolation", "MainActor", "-enable-upcoming-feature", "NonisolatedNonsendingByDefault",
            "-module-cache-path", str(temporary / "ModuleCache"), str(protocol), str(model), str(probe),
            str(ROOT / "mac/tests/AgentPromptScopeTests.swift"), "-o", str(binary),
        ], check=True, cwd=ROOT, timeout=120)
        result = subprocess.run([str(binary)], cwd=ROOT, timeout=30)
    raise SystemExit(result.returncode)


if __name__ == "__main__":
    main()
