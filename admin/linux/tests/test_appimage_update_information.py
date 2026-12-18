#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

from fnmatch import fnmatch
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


class AppImageUpdateInformationTest(unittest.TestCase):
    repository = Path(__file__).resolve().parents[3]
    build_script = repository / "admin/linux/build-appimage.sh"
    update_information = (
        "gh-releases-zsync|nextcloud-releases|desktop|latest|"
        "Nextcloud-*-x86_64.AppImage.zsync"
    )

    def packaging_commands(self):
        lines = self.build_script.read_text(encoding="utf-8").splitlines()
        commands = []
        for index, line in enumerate(lines):
            if line.startswith("LD_LIBRARY_PATH=") and " appimagetool " in line:
                command = line
                while lines[index].endswith("\\"):
                    index += 1
                    command += "\n" + lines[index]
                commands.append(command)
        return commands

    def test_packaging_embeds_update_information(self):
        commands = self.packaging_commands()
        self.assertEqual(len(commands), 1, commands)
        with tempfile.TemporaryDirectory(prefix="appimage update information ") as temporary:
            root = Path(temporary)
            appimagetool = root / "appimagetool-squashfs-root/usr/bin/appimagetool"
            appimagetool.parent.mkdir(parents=True)
            recorded_arguments = root / "arguments"
            appimagetool.write_text(
                "#!/bin/sh\n"
                f"printf '%s\\n' \"$@\" > '{recorded_arguments}'\n",
                encoding="utf-8",
            )
            appimagetool.chmod(0o755)
            environment = os.environ.copy()
            environment.update(
                PWD=str(root),
                APPIMAGE_NAME="Nextcloud-35.0.6-x86_64.AppImage",
            )
            result = subprocess.run(
                ["bash", "-c", commands[0]], cwd=root, env=environment,
                capture_output=True, text=True, timeout=10,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            arguments = recorded_arguments.read_text(encoding="utf-8").splitlines()
        self.assertIn("-n", arguments)
        self.assertIn("-u", arguments)
        self.assertEqual(arguments[arguments.index("-u") + 1], self.update_information)
        self.assertEqual(
            arguments[-2:], ["./squashfs-root", "Nextcloud-35.0.6-x86_64.AppImage"]
        )

    def test_update_information_matches_release_assets(self):
        transport, owner, repository, release, filename = self.update_information.split("|")
        self.assertEqual(transport, "gh-releases-zsync")
        self.assertEqual(f"{owner}/{repository}", "nextcloud-releases/desktop")
        self.assertEqual(release, "latest")
        self.assertTrue(fnmatch("Nextcloud-35.0.6-x86_64.AppImage.zsync", filename))
        self.assertTrue(fnmatch("Nextcloud-35.0.6-x86_64.AppImage", filename.removesuffix(".zsync")))


if __name__ == "__main__":
    unittest.main()
