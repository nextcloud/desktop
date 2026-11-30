# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

from contextlib import redirect_stdout
import json
import os
import sys
from pathlib import Path


def main():
    path, target, craftmaster_directory = sys.argv[1:]
    config_file = Path(craftmaster_directory).absolute() / "Config.py"
    if not config_file.is_file():
        raise FileNotFoundError(f"CraftMaster configuration module does not exist: {config_file}")

    sys.path.insert(0, str(config_file.parent))
    from Config import Config

    class ReadOnlyConfig(Config):
        def get(self, section, key, *args, **kwargs):
            # CraftMaster can write expanded settings during initialization.
            if (section, key) == ("General", "DumpConfig"):
                return False
            return super().get(section, key, *args, **kwargs)

    config = ReadOnlyConfig([Path(path).absolute()], variables=None)

    work_dir = Path(config.get("Variables", "Root", default=str(config_file.parent.parent)))
    craft_root = Path(os.path.abspath(work_dir / config.get("Settings", "Root", default=target, target=target)))

    def blueprint_value(key):
        return config.get("BlueprintSettings", key, default=None, target=target) or None

    def blueprint_url(key):
        value = (config.get("Variables", key, default=None) or "").strip()
        if not value:
            raise ValueError(f"[Variables] {key} must specify a blueprint repository URL in {path}.")
        return value

    return {
        "kdeBlueprintsURL": blueprint_url("KDEBlueprintsURL"),
        "kdeBlueprintsBranch": blueprint_value("craft/craft-blueprints-kde.branch"),
        "kdeBlueprintsRevision": blueprint_value("craft/craft-blueprints-kde.revision"),
        "clientBlueprintsURL": blueprint_url("NextcloudBlueprintsURL"),
        "clientBlueprintsBranch": blueprint_value("craft/craft-blueprints-nextcloud.branch"),
        "clientBlueprintsRevision": blueprint_value("craft/craft-blueprints-nextcloud.revision"),
        "craftRoot": str(craft_root),
    }


if __name__ == "__main__":
    with redirect_stdout(sys.stderr):
        values = main()
    print(json.dumps(values))
