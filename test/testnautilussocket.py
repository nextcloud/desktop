# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

from pathlib import Path
import runpy
import socket
import sys
from types import SimpleNamespace
import unittest
from unittest import mock


class NautilusSocketTest(unittest.TestCase):
    def setUp(self):
        self.gobject = SimpleNamespace(
            GObject=type("GObject", (), {}),
            IO_IN=1,
            IO_ERR=8,
            IO_HUP=16,
            io_add_watch=mock.Mock(return_value=1),
            source_remove=mock.Mock(),
            timeout_add=mock.Mock(),
        )
        nautilus = SimpleNamespace(
            MenuProvider=type("MenuProvider", (), {}),
            InfoProvider=type("InfoProvider", (), {}),
        )
        repository = SimpleNamespace(GObject=self.gobject, Nautilus=nautilus)
        self.peer, client = self.socket_pair()
        self.next_peer, next_client = self.socket_pair()
        sockets = mock.patch.object(socket, "socket", side_effect=[client, next_client])
        sockets.start()
        self.addCleanup(sockets.stop)
        with mock.patch.dict(sys.modules, {"gi": SimpleNamespace(repository=repository), "gi.repository": repository}):
            extension = Path(__file__).resolve().parents[1] / "shell_integration/nautilus/syncstate.py"
            self.connection = runpy.run_path(str(extension))["socketConnect"]
        self.assert_handshake(self.peer)

    def socket_pair(self):
        peer, client = socket.socketpair()
        self.addCleanup(peer.close)
        self.addCleanup(client.close)
        peer.settimeout(1)
        connected_socket = mock.Mock(wraps=client)
        connected_socket.connect.return_value = None
        return peer, connected_socket

    def assert_handshake(self, peer):
        received = b""
        while received.count(b"\n") < 2:
            chunk = peer.recv(1024)
            self.assertTrue(chunk)
            received += chunk
        self.assertEqual(received, b"VERSION:\nGET_STRINGS:\n")

    def notify(self, condition):
        source, watched_conditions, callback = self.gobject.io_add_watch.call_args.args
        ready_conditions = condition & watched_conditions
        return callback(source, ready_conditions) if ready_conditions else True

    def test_eof_without_registered_paths_reconnects(self):
        self.peer.shutdown(socket.SHUT_WR)
        self.assertFalse(self.notify(self.gobject.IO_IN))
        self.assertFalse(self.connection.connected)
        self.gobject.timeout_add.assert_called_once()

        retry = self.gobject.timeout_add.call_args.args[1]
        self.assertFalse(retry())
        self.assert_handshake(self.next_peer)
        self.next_peer.sendall(b"REGISTER_PATH:/new-root\n")
        self.assertTrue(self.notify(self.gobject.IO_IN))
        self.assertEqual(list(self.connection.registered_paths), ["/new-root"])

    def test_hangup_clears_remaining_paths(self):
        listener = mock.Mock()
        self.connection.addListener(listener)
        self.peer.sendall(b"REGISTER_PATH:/root\n")
        self.assertTrue(self.notify(self.gobject.IO_IN))

        self.peer.shutdown(socket.SHUT_WR)
        self.assertFalse(self.notify(self.gobject.IO_HUP))
        self.assertFalse(self.connection.registered_paths)
        listener.assert_called_with("UNREGISTER_PATH", ["/root"])
        self.gobject.timeout_add.assert_called_once()

    def test_unregistering_last_path_keeps_connection(self):
        self.peer.sendall(b"REGISTER_PATH:/old-root\n")
        self.assertTrue(self.notify(self.gobject.IO_IN))
        self.peer.sendall(b"UNREGISTER_PATH:/old-root\n")
        self.assertTrue(self.notify(self.gobject.IO_IN))
        self.assertTrue(self.connection.connected)
        self.assertFalse(self.connection.registered_paths)

        self.peer.sendall(b"REGISTER_PATH:/new-root\n")
        self.assertTrue(self.notify(self.gobject.IO_IN))
        self.assertEqual(list(self.connection.registered_paths), ["/new-root"])
        self.gobject.timeout_add.assert_not_called()

    def test_eof_during_menu_read_reconnects(self):
        self.peer.shutdown(socket.SHUT_WR)
        self.assertFalse(self.connection.read_socket_data_with_timeout(0.1))
        self.assertFalse(self.connection.connected)
        self.gobject.timeout_add.assert_called_once()


if __name__ == "__main__":
    unittest.main()
