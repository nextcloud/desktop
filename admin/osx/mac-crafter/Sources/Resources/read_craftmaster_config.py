# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

import configparser
from contextlib import ExitStack, redirect_stdout
import importlib.util
import io
import json
import os
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory


def main():
    (
        path,
        target,
        blueprint,
        craftmaster_directory,
        kde_revision_key,
        client_revision_key,
        override_path,
        build_tests_override,
        blueprint_root_only,
        kde_blueprints_url,
        client_blueprints_url,
        prepare_craft,
    ) = sys.argv[1:]
    config_file = Path(craftmaster_directory).absolute() / "Config.py"
    if not config_file.is_file():
        raise FileNotFoundError(f"CraftMaster configuration module does not exist: {config_file}")

    sys.path.insert(0, str(config_file.parent))
    spec = importlib.util.spec_from_file_location("Config", config_file)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)

    class ReadOnlyConfig(module.Config):
        preparing_checkout = False

        def get(self, section, key, *args, **kwargs):
            # CraftMaster can write expanded settings during initialization.
            if (section, key) == ("General", "DumpConfig"):
                return False
            # An early checkout must never replace an existing Craft clone.
            if self.preparing_checkout and (section, key) == ("General", "ForceClone"):
                return "False"
            return super().get(section, key, *args, **kwargs)

    paths = [Path(path).absolute()]
    if override_path:
        paths.append(Path(override_path).absolute())
    config = ReadOnlyConfig(paths, variables=None)

    work_dir = Path(config.get("Variables", "Root", default=str(config_file.parent.parent)))
    craft_root = Path(os.path.abspath(work_dir / config.get("Settings", "Root", default=target, target=target)))
    managed_checkout = work_dir / "craft-clone"
    general_sections = ("GeneralSettings", f"{target}-GeneralSettings", target)
    craft_settings = None

    def blueprint_value(key):
        return config.get("BlueprintSettings", key, default=None, target=target) or None

    def prepare_checkout(directory):
        # Only the checkout is needed here. CraftMaster will generate settings with the final overlay.
        from CraftMaster import CraftMaster

        master = CraftMaster.__new__(CraftMaster)
        master.config = config
        master.verbose = False
        run = master._run
        master._run = lambda arguments: run(arguments, stdout=sys.stderr)
        config.preparing_checkout = True
        try:
            master._init(directory)
        finally:
            config.preparing_checkout = False

    def read_craft_settings():
        can_prepare = prepare_craft == "true"
        fresh_checkout = can_prepare and not os.path.lexists(managed_checkout) and not os.path.lexists(craft_root / "craft")
        if fresh_checkout:
            prepare_checkout(work_dir)
        craft_dir = craft_root / "craft"
        if not (craft_dir / "craftenv.ps1").is_file():
            craft_dir = managed_checkout
        craft_dir = craft_dir.resolve()
        settings = configparser.ConfigParser(interpolation=configparser.ExtendedInterpolation())
        revision = config.get("General", "CraftRevision", default=None)
        uses_managed_checkout = craft_dir == managed_checkout.resolve()
        read_pinned = revision and uses_managed_checkout and (craft_dir / ".git").exists()
        source_dir = craft_dir

        def read_defaults(file):
            if not read_pinned:
                settings.read(source_dir / file, encoding="utf-8")
                return

            blob = f"{revision}:{file}"
            result = subprocess.run(
                ["git", "-C", str(craft_dir), "show", "--end-of-options", blob],
                capture_output=True,
                encoding="utf-8",
            )
            if result.returncode == 0:
                settings.read_string(result.stdout, source=blob)
            elif file == "CraftSettings.ini.template":
                raise ValueError(result.stderr.strip())

        # Inspect a requested fresh clone without replacing the build's existing checkout.
        with ExitStack() as stack:
            if can_prepare and not fresh_checkout and uses_managed_checkout and config.getBool("General", "ForceClone"):
                directory = Path(stack.enter_context(TemporaryDirectory(prefix="mac-crafter-craft-")))
                prepare_checkout(directory)
                source_dir = directory / "craft-clone"
                read_pinned = False

            read_defaults("etc/CraftCoreSettings.ini")
            settings.read_dict({"Variables": {"CraftRoot": str(craft_root), "CraftDir": str(craft_dir)}})
            read_defaults("CraftSettings.ini.template")

        # CraftMaster writes the settings with interpolation disabled. Craft reads them back.
        generated = configparser.ConfigParser(interpolation=None)
        generated.optionxform = str
        for section in general_sections:
            if section not in config:
                continue
            for key, value in config.getSection(section):
                group, separator, option = key.partition("/")
                if not separator:
                    continue
                if group not in generated:
                    generated.add_section(group)
                generated[group][option] = value
        stream = io.StringIO()
        generated.write(stream)
        stream.seek(0)
        settings.read_file(stream)
        return settings

    def target_setting(key, *, boolean=False):
        nonlocal craft_settings
        for section in reversed(general_sections):
            if (section, key) not in config:
                continue
            value = config.get(section, key)
            if value is None or "$" not in value:
                return config.getBool(section, key) if boolean else value
            break

        if craft_settings is None:
            craft_settings = read_craft_settings()
        get_value = craft_settings.getboolean if boolean else craft_settings.get
        return get_value(*key.split("/", 1), fallback=None)

    def blueprint_root():
        value = target_setting("Blueprints/BlueprintRoot")
        return str(Path(value).absolute()) if value is not None else None

    if blueprint_root_only == "true":
        return {"blueprintRoot": blueprint_root(), "craftRoot": str(craft_root)}

    tests_key = f"{blueprint}.buildTests"
    build_tests = None
    if build_tests_override:
        build_tests = build_tests_override == "true"
    elif blueprint_value(tests_key) is not None:
        build_tests = config.getBool("BlueprintSettings", tests_key, target=target)

    kde_revision = blueprint_value(kde_revision_key)
    client_revision = blueprint_value(client_revision_key)
    work_offline = target_setting("General/WorkOffline", boolean=True)
    kde_url = kde_blueprints_url if kde_revision else ""
    client_url = client_blueprints_url if client_revision else ""
    rewrites = {}
    if not work_offline and (kde_url or client_url):
        hosts = configparser.ConfigParser()
        hosts.read(craft_root / "etc" / "crafthosts.conf", encoding="utf-8")
        rewrites = {hosts.get(section, "host"): hosts.get(section, "replace") for section in hosts.sections()}

    def probe_url(url):
        for host, replacement in rewrites.items():
            if host in url:
                return url.replace(host, replacement)
        return None

    return {
        "kdeBlueprintsRevision": kde_revision,
        "clientBlueprintsRevision": client_revision,
        "kdeBlueprintsProbeURL": probe_url(kde_url) if kde_url else None,
        "clientBlueprintsProbeURL": probe_url(client_url) if client_url else None,
        "compileBuildType": target_setting("Compile/BuildType") or None,
        "blueprintBuildType": blueprint_value(f"{blueprint}.buildType"),
        "buildTests": build_tests,
        "workOffline": work_offline,
        "craftRoot": str(craft_root),
        "blueprintRoot": blueprint_root() if not work_offline and (kde_url or client_url) else None,
    }


if __name__ == "__main__":
    with redirect_stdout(sys.stderr):
        values = main()
    print(json.dumps(values))
