"""Exercise the bundled project MCP CLI with a fake private app socket."""
import json
import os
from pathlib import Path
import socketserver
import subprocess
import tempfile
from threading import Thread
import unittest

ROOT = Path(__file__).resolve().parents[2]
BUILD = Path(os.environ.get('ZSHELL_TEST_DERIVED_DATA', ROOT / 'mac/build/debug'))
CLI = BUILD / 'Build/Products/Debug/zshell Debug.app/Contents/MacOS/zshell'
TOOL_NAMES = {'zshell_current_pane', 'zshell_list_panes', 'zshell_list_agents'}
MODERN = '2026-07-28'
PROJECT_ID = '99999999-0000-4000-8000-000000000001'
META = {
    'io.modelcontextprotocol/protocolVersion': MODERN,
    'io.modelcontextprotocol/clientCapabilities': {},
}


def message(method, request_id=1, params=None, **fields):
    body = dict(jsonrpc='2.0', method=method, **fields)
    if request_id is not None:
        body['id'] = request_id
    if params is not None:
        body['params'] = params
    return json.dumps(body).encode() + b'\n'


class AppRequest(socketserver.StreamRequestHandler):
    def handle(self):
        request = json.loads(self.rfile.readline())
        self.server.requests.append(request)
        reply = dict(version=1, id=request['id'], ok=True)
        method = request['method']
        if request['token'] != 'test-token' or method == 'mcp.pane.list':
            reply.update(ok=False, error=dict(code='unauthorized', message='private socket diagnostic'))
        elif method == 'mcp.agent.list':
            reply['result'] = {'oversized': 'x' * 32768}
        else:
            reply['result'] = {'project_id': PROJECT_ID, 'pane_id': 'test-pane', 'is_caller': True}
        self.wfile.write(json.dumps(reply).encode() + b'\n')


class MCPStdioTests(unittest.TestCase):
    def setUp(self):
        self.assertTrue(CLI.is_file(), f'Build the Debug app in {BUILD} first.')
        temp = tempfile.TemporaryDirectory(prefix='zshell-mcp-', dir='/tmp')
        self.addCleanup(temp.cleanup)
        socket_path = str(Path(temp.name) / 'app.sock')
        fake = socketserver.UnixStreamServer(socket_path, AppRequest)
        self.addCleanup(fake.server_close)
        Path(socket_path).chmod(0o600)
        fake.requests = []
        self.requests = fake.requests
        Thread(target=fake.serve_forever, daemon=True).start()
        self.addCleanup(fake.shutdown)
        self.environment = dict(
            HOME=temp.name, CFFIXED_USER_HOME=temp.name, PATH='/usr/bin:/bin',
            ZSHELL_CLI_STATE=str(Path(temp.name) / 'state'), ZSHELL_CLI_TOKEN='theme-token',
            ZSHELL_AUTOMATION_SOCKET=socket_path, ZSHELL_AUTOMATION_TOKEN='test-token',
            ZSHELL_TERMINAL_ID='test-terminal',
        )

    def run_cli(self, data, env=None):
        result = subprocess.run([str(CLI), '+mcp'], input=data, capture_output=True,
                                env=self.environment if env is None else env, timeout=10)
        return result, [json.loads(line) for line in result.stdout.splitlines()]

    def test_legacy_handshake(self):
        versions = ('2025-11-25', '2025-06-18', '2025-03-26', '2099-01-01')
        for version in versions:
            with self.subTest(version=version):
                result, replies = self.run_cli(b''.join((
                    message('ping', 'pre'),
                    message('initialize', 'i', dict(protocolVersion=version, capabilities={},
                                                    clientInfo=dict(name='test', version='1'))),
                    message('tools/list', 'early'),
                    message('notifications/initialized', None),
                    message('tools/list', 'catalog'),
                    message('tools/call', 9007199254740993, {'name': 'zshell_current_pane'}),
                    message('tools/call', None, {'name': 'zshell_current_pane'}),
                )))
                self.assertEqual((result.returncode, result.stderr), (0, b''))
                self.assertEqual([r['id'] for r in replies], ['pre', 'i', 'early', 'catalog', 9007199254740993])
                self.assertEqual(replies[1]['result']['protocolVersion'], version if version in versions[:2] else versions[0])
                self.assertEqual(replies[2]['error']['code'], -32602)
                self.assertEqual({tool['name'] for tool in replies[3]['result']['tools']}, TOOL_NAMES)
                self.assertEqual(replies[4]['result']['structuredContent']['pane_id'], 'test-pane')
        self.assertEqual({r['method'] for r in self.requests}, {'mcp.pane.current'})

    def test_modern_discovery_and_non_forwarding(self):
        def modern(method, request_id, **params):
            return message(method, request_id, {'_meta': META, **params})

        result, replies = self.run_cli(b''.join((
            modern('tools/list', 'stateless'),
            modern('server/discover', 'discover'),
            message('server/discover', 'missing', {'_meta': {}}),
            message('server/discover', 'future', {'_meta': {
                **META, 'io.modelcontextprotocol/protocolVersion': '2099-01-01'}}),
            modern('ping', 'modern-ping'),
            modern('pane.run', 'raw-socket-method', argv=['ignored']),
            modern('tools/call', 'unknown-tool', name='mcp.pane.current'),
            modern('tools/call', 'cross-project', name='zshell_current_pane', arguments={'project_id': 'another'}),
            modern('tools/call', 'unknown-param', name='zshell_current_pane', project_id='another'),
            modern('tools/call', 'wrong-type', name='zshell_current_pane', arguments=[]),
            modern('tools/call', 'revoked', name='zshell_list_panes', arguments={}),
            modern('tools/call', 'output-limit', name='zshell_list_agents', arguments={}),
            modern('tools/call', 'current', name='zshell_current_pane', arguments={}),
        )))
        self.assertEqual((result.returncode, result.stderr), (0, b''))
        replies = {r['id']: r for r in replies}
        for key in ('stateless', 'discover'):
            value = replies[key]['result']
            self.assertEqual((value['resultType'], value['ttlMs'], value['cacheScope']), ('complete', 0, 'private'))
            self.assertEqual(value['_meta']['io.modelcontextprotocol/serverInfo']['name'], 'zshell-project')
        self.assertIn(MODERN, replies['discover']['result']['supportedVersions'])
        self.assertEqual(replies['future']['error']['code'], -32022)
        self.assertIn(MODERN, replies['future']['error']['data']['supported'])
        for key in ('missing', 'unknown-tool', 'cross-project', 'unknown-param', 'wrong-type'):
            self.assertEqual(replies[key]['error']['code'], -32602, key)
        for key in ('modern-ping', 'raw-socket-method'):
            self.assertEqual(replies[key]['error']['code'], -32601, key)
        self.assertTrue(replies['revoked']['result']['isError'])
        self.assertTrue(replies['output-limit']['result']['isError'])
        self.assertNotIn(b'private socket diagnostic', result.stdout)
        current = replies['current']['result']
        self.assertEqual(json.loads(current['content'][0]['text']), current['structuredContent'])
        self.assertEqual([r['method'] for r in self.requests],
                         ['mcp.pane.current', 'mcp.pane.list', 'mcp.agent.list', 'mcp.pane.current'])
        self.assertEqual([r['params'] for r in self.requests],
                         [{}, *[{'project_id': PROJECT_ID}] * 3])

    def test_framing_and_invalid_ids(self):
        frames = (
            b'{}\n[]\n{\n\xff\n', b'x' * 65537 + b'\n',
            b'{"jsonrpc":"2.0","method":"ping","id":null}\n',
            message('ping', True), message('ping', 1.5), message('ping', 'params', []),
            message('ping', None, []), message('ping', 'line\nstring').rstrip(b'\n') + b'\r\n',
            b'{"jsonrpc":"2.0","id":9,"method":"ping"}',
        )
        result, replies = self.run_cli(b''.join(frames))
        self.assertEqual((result.returncode, result.stderr), (0, b''))
        self.assertEqual([r.get('error', {}).get('code') for r in replies],
                         [-32600, -32600, -32700, -32700, -32700, -32600, -32600, -32600, -32602, None, -32700])
        self.assertEqual(replies[-2]['id'], 'line\nstring')

        with subprocess.Popen([str(CLI), '+mcp'], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, env=self.environment) as process:
            frame = message('ping')
            process.stdin.write(frame[:7])
            process.stdin.flush()
            data, stderr = process.communicate(frame[7:], timeout=10)
        self.assertEqual((process.returncode, stderr), (0, b''))
        self.assertEqual(json.loads(data)['result'], {})

    def test_missing_or_revoked_at_startup(self):
        for environment in ({'HOME': self.environment['HOME']},
                            {**self.environment, 'ZSHELL_AUTOMATION_TOKEN': 'old-token'}):
            result, replies = self.run_cli(message('ping'), environment)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(replies)
            self.assertIn(b'valid automation capability', result.stderr)


if __name__ == '__main__':
    unittest.main()
