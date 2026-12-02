# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

from contextlib import redirect_stdout
import json
import sys
from pathlib import Path


def main():
    path, target, craftmaster_directory, build_type_variable = sys.argv[1:]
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

    build_type = config.get("Variables", build_type_variable, default=None) if build_type_variable else None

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
        "buildType": (build_type or "").strip() or None,
    }


if __name__ == "__main__":
    with redirect_stdout(sys.stderr):
        values = main()
    print(json.dumps(values))
