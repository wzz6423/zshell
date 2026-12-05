"""Keep resumed and forked provider configuration independent of the daemon environment.

Uses production history, the stdio bridge and real PTYs with disposable providers.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import uuid

from test_agents import Bridge, wait


CONFIGURATION_KEYS = {
    "claude": ("CLAUDE_CONFIG_DIR",),
    "codex": ("CODEX_HOME",),
    "pi": ("PI_CODING_AGENT_DIR",),
    "opencode": ("XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME",
                 "OPENCODE_CONFIG_DIR", "OPENCODE_CONFIG", "OPENCODE_TUI_CONFIG"),
}


def main(binary, operations=("agentResume", "agentFork")):
    checks = 0

    def check(condition, label):
        nonlocal checks
        assert condition, label
        checks += 1
        print("PASS " + label, flush=True)

    with tempfile.TemporaryDirectory(prefix="zs-agent-environment-", dir="/tmp") as temporary:
        root = Path(temporary).resolve()
        home, state, project, providers = [root / name for name in ("home", "state", "project", "providers")]
        for path in (home, project, providers):
            path.mkdir(mode=0o700)
        fixture = Path(__file__).resolve().parents[2] / "mac/tests/fixtures/agent-conversation.py"
        keys = {key for values in CONFIGURATION_KEYS.values() for key in values}
        for provider in CONFIGURATION_KEYS:
            path = providers / provider
            shutil.copyfile(fixture, path)
            path.write_text("#!/usr/bin/env python3\n" + path.read_text())
            path.chmod(0o700)
        environment = {key: value for key, value in os.environ.items()
                       if not key.startswith("ZSHELL_") and key not in keys | {"CODEX_THREAD_ID"}}
        environment.update(HOME=str(home), PATH=str(providers) + os.pathsep + "/usr/bin:/bin",
                           HISTORY_TEST_ROOT=str(root), HISTORY_TEST_REMOTE="1", HISTORY_TEST_SESSION=str(uuid.uuid4()))
        foreign = {key: str(root / "foreign" / key) for key in keys}
        bridge = Bridge(binary, state, environment)

        def info(terminal):
            return bridge.call("get", project, sessionId=terminal)["result"]

        def launch(terminal):
            wait(lambda: info(terminal).get("conversation"))
            path = root / f"launch-{terminal}.json"
            return json.loads(path.read_text())

        def restart():
            bridge.call("shutdown", project)
            bridge.close()

        try:
            sources = []
            for provider, provider_keys in CONFIGURATION_KEYS.items():
                for full in ((False, True) if provider == "opencode" else (False,)):
                    session_id = str(uuid.uuid4())
                    if provider == "opencode":
                        session_id = "ses_" + session_id
                    profile = home / session_id
                    profile.mkdir()
                    configuration = {key: str(profile / key) for key in provider_keys} if full else {provider_keys[0]: str(profile)}
                    Path(configuration[provider_keys[0]]).mkdir(exist_ok=True)
                    source_file = root / f"{session_id}.jsonl"
                    if provider == "pi":
                        source_file.write_text(json.dumps({"type": "session", "id": session_id, "cwd": str(project)}) + "\n")
                    configured = {**configuration, "HISTORY_TEST_SESSION": session_id,
                                  "HISTORY_TEST_SESSION_FILE": str(source_file)}
                    terminal = str(uuid.uuid4())
                    bridge.call("create", project, sessionId=terminal,
                                command=[str(providers / provider)], environment=configured)
                    identity = wait(lambda: info(terminal).get("conversation"))
                    check(identity["configurationEnvironment"] == configuration,
                          f"{provider} records its {'complete' if full else 'sparse'} configuration")
                    sources.append((provider, session_id, configuration))
            restart()
            environment.update(foreign)
            bridge = Bridge(binary, state, environment)

            for provider, session_id, configuration in sources:
                for operation in operations:
                    result = bridge.call(operation, project, provider=provider, conversationId=session_id)
                    check("error" not in result, f"{provider} {operation} launches: {result.get('error')}")
                    terminal = result["result"]["sessionId"]
                    launched = launch(terminal)["configuration"]
                    actual = {key: value for key, value in launched.items() if key in CONFIGURATION_KEYS[provider]}
                    check(actual == configuration,
                          f"{provider} {operation} restores only recorded configuration: {actual}")
                    check(all(launched.get(key) == value for key, value in foreign.items()
                              if key not in CONFIGURATION_KEYS[provider]),
                          f"{provider} {operation} preserves unrelated provider environment")
                    bridge.call("terminate", project, sessionId=terminal)

            for override in ({}, {"OPENCODE_CONFIG": str(root / "explicit.json")}):
                terminal = str(uuid.uuid4())
                configured = {**override, "HISTORY_TEST_SESSION": "ses_" + str(uuid.uuid4())}
                result = bridge.call("create", project, sessionId=terminal,
                                     command=[str(providers / "opencode")], environment=configured,
                                     environmentRemovals=list(keys))
                check("error" not in result, "ordinary create accepts its existing environment contract")
                check(launch(terminal)["configuration"] == {**foreign, **override},
                      "ordinary create inherits current configuration and ignores external removal fields")
                bridge.call("terminate", project, sessionId=terminal)

            restart()
            history_path = state / "conversations.json"
            records = json.loads(history_path.read_text())
            source_ids = {session_id for _, session_id, _ in sources}
            records = [record for record in records if record["identity"]["sessionID"] in source_ids]
            for record in records:
                identity = record["identity"]
                if identity["provider"] == "opencode":
                    # Older history retained the profile directory without a configuration map.
                    identity.pop("configurationEnvironment", None)
                else:
                    identity["configDirectory"] = None
                    identity["configurationEnvironment"] = {}
            history_path.write_text(json.dumps(records))
            bridge = Bridge(binary, state, environment)
            for provider, session_id, configuration in sources:
                expected = {CONFIGURATION_KEYS[provider][0]: configuration[CONFIGURATION_KEYS[provider][0]]} if provider == "opencode" else {}
                # Resume can replace legacy metadata when its new hook reports default paths.
                for operation in reversed(operations):
                    result = bridge.call(operation, project, provider=provider, conversationId=session_id)
                    check("error" not in result, f"{provider} {operation} accepts legacy or empty configuration")
                    terminal = result["result"]["sessionId"]
                    actual = {key: value for key, value in launch(terminal)["configuration"].items()
                              if key in CONFIGURATION_KEYS[provider]}
                    check(actual == expected,
                          f"{provider} {operation} excludes daemon configuration for legacy or empty history: {actual}")
                    bridge.call("terminate", project, sessionId=terminal)
        finally:
            try:
                if bridge.process.poll() is None:
                    bridge.call("shutdown", project)
            finally:
                bridge.close()
                subprocess.run([binary, "stop", "--state", str(state)], env=environment,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10, check=False)
    print(f"{checks} remote Agent environment production checks passed", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--operation", choices=("agentResume", "agentFork"))
    options = parser.parse_args()
    main(str(options.binary.resolve()), (options.operation,) if options.operation else ("agentResume", "agentFork"))
