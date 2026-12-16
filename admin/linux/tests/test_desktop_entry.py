#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

from configparser import ConfigParser
from pathlib import Path
import subprocess
import tempfile
import unittest


class DesktopEntryTest(unittest.TestCase):
    repository = Path(__file__).resolve().parents[3]

    def test_desktop_entry_matches_window_class(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        desktop = Path(temporary.name) / "client.desktop"
        configure = Path(temporary.name) / "configure-desktop-entry.cmake"
        configure.write_text('configure_file("${TEMPLATE}" "${OUTPUT}")\n', encoding="utf-8")
        for short_name, executable in (
            ("Nextcloud", "nextcloud"),
            ("Office.EU", "office-eu"),
        ):
            with self.subTest(short_name=short_name):
                subprocess.run(
                    [
                        "cmake",
                        f"-DTEMPLATE={self.repository / 'mirall.desktop.in'}",
                        f"-DOUTPUT={desktop}",
                        f"-DAPPLICATION_SHORTNAME={short_name}",
                        f"-DAPPLICATION_NAME={short_name} Client",
                        f"-DAPPLICATION_EXECUTABLE={executable}",
                        f"-DAPPLICATION_ICON_NAME=com.example.{executable}",
                        "-DAPPLICATION_URI_HANDLER_SCHEME=nc",
                        "-P",
                        str(configure),
                    ],
                    check=True,
                    timeout=10,
                )
                entry = ConfigParser(interpolation=None)
                entry.optionxform = str
                entry.read(desktop, encoding="utf-8")
                self.assertEqual(entry["Desktop Entry"].get("StartupWMClass"), short_name)


if __name__ == "__main__":
    unittest.main()
