# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

import ast
import socket
import types
import unittest
import urllib.parse
from pathlib import Path

# Extract only the tested definitions: importing the extension itself opens a
# desktop socket and registers Nautilus providers.
source = (Path(__file__).resolve().parents[1] / "syncstate.py").read_text(encoding="utf-8")
nodes = [node for node in ast.parse(source).body
         if isinstance(node, (ast.ClassDef, ast.FunctionDef))
         and node.name in {'SocketConnect', 'SyncStateExtension_Nextcloud', 'get_local_path'}]
class GLib:
    GObject = type('GObject', (), {})
    def __init__(self):
        self.removed = []
        self.retries = []
    def source_remove(self, watch):
        self.removed.append(watch)
    def timeout_add(self, delay, callback):
        self.retries.append((delay, callback))

glib = GLib()
path_api = types.SimpleNamespace(realpath=lambda path: path, isfile=lambda path: path == '/sync/one', isdir=lambda path: False)
ns = {'GObject': glib, 'python3': True, 'socket': socket,
      'Nautilus': types.SimpleNamespace(InfoProvider=type('InfoProvider', (), {})),
      'os': types.SimpleNamespace(path=path_api, sep='/'), 'urllib': urllib, 'appname': 'Nextcloud'}
exec(compile(ast.Module(body=nodes, type_ignores=[]), 'syncstate.py', 'exec'), ns)
SocketConnect = ns['SocketConnect']

class SocketTests(unittest.TestCase):
    def setUp(self):
        glib.removed.clear()
        glib.retries.clear()
        self.state = SocketConnect.__new__(SocketConnect)
        self.state.connected = True
        self.state._watch_id = 42
        self.state._remainder = b''
        self.state.registered_paths = {'/sync/': 1}
        self.invalidations = []
        self.emblems = []
        self.commands = []
        self.responses = []
        self.state._listeners = [self.state._update_registered_paths, lambda action, args: self.responses.append((action, args))]
        ns['socketConnect'] = self.state
        provider = ns['SyncStateExtension_Nextcloud']()
        def invalidate():
            self.invalidations.append((self.state.connected, list(self.state.registered_paths)))
            provider.update_file_info(self.item)
        self.item = types.SimpleNamespace(invalidate_extension_info=invalidate,
                                          get_uri_scheme=lambda: 'file', get_uri=lambda: 'file:///sync/one',
                                          is_directory=lambda: False, add_emblem=self.emblems.append)
        self.state.nautilusVFSFile_table['/sync/one'] = {'item': self.item, 'state': 'OK', 'skipNextUpdate': True}
        self.state.sendCommand = self.commands.append
        self.sock, self.peer = socket.socketpair()
        self.addCleanup(self.sock.close)
        self.addCleanup(self.peer.close)
        self.state._sock = self.sock

    def assert_closed(self):
        self.assertFalse(self.state._handle_notify(None, None))
        self.assertFalse(self.state.connected)
        self.assertEqual(self.sock.fileno(), -1)
        self.assertEqual(self.state._watch_id, 0)
        self.assertEqual(self.state._remainder, b'')
        self.assertEqual(glib.removed, [])
        self.assertEqual(glib.retries, [(5000, self.state._connectToSocketServer)])
        self.assertEqual(self.invalidations, [(False, [])])
        self.assertEqual(self.responses, [])
        self.assertFalse(self.state.registered_paths)
        self.assertEqual(self.commands, [])
        self.assertEqual(self.state.nautilusVFSFile_table, {
            '/sync/one': {'item': self.item, 'state': None, 'skipNextUpdate': False}
        })

    def test_clean_eof(self):
        self.peer.close()
        self.assert_closed()

    def test_partial_response_is_not_replayed_after_clean_eof(self):
        self.peer.sendall(b'STATUS:OK:/unfinished')
        self.assertTrue(self.state._handle_notify(None, None))
        self.peer.close()
        self.assert_closed()

        next_sock, next_peer = socket.socketpair()
        self.addCleanup(next_sock.close)
        self.addCleanup(next_peer.close)
        self.state._sock = next_sock
        self.state.connected = True
        self.state._watch_id = 43
        next_peer.sendall(b'REGISTER_PATH:/sync/\nSTATUS:NEW:/sync/one\n')
        self.assertTrue(self.state._handle_notify(None, None))
        self.assertEqual(self.responses, [('REGISTER_PATH', ['/sync/']), ('STATUS', ['NEW', '/sync/one'])])
        self.assertEqual(self.commands, ['RETRIEVE_FILE_STATUS:/sync/one\n'.replace(chr(10), chr(10))])
        self.assertEqual(self.emblems, ['Nextcloud_sync'])

    def test_last_unregister_removes_the_watch_once_and_notifies(self):
        self.peer.sendall(b'UNREGISTER_PATH:/sync/\n')
        self.state._handle_notify(None, None)
        self.assertFalse(self.state.connected)
        self.assertEqual(glib.removed, [42])
        self.assertEqual(glib.retries, [(5000, self.state._connectToSocketServer)])
        self.assertEqual(self.responses, [('UNREGISTER_PATH', ['/sync/'])])

if __name__ == '__main__':
    unittest.main()
