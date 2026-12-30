<!--
  - SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
  - SPDX-License-Identifier: GPL-2.0-or-later
-->

# D-Bus API

On Linux and BSD, the desktop client offers an API on the session bus. File managers use it to show the sync status and the context menu, and virtual file systems can use it to download files. The Dolphin, Nautilus, Nemo and Caja plugins in `shell_integration` are built on it.

- Interface: `com.nextcloud.desktopclient.CloudClientApi1`, the same for all brands
- Object path: `/com/nextcloud/desktopclient/CloudClientApi`, the same for all brands
- Bus name: `com.nextcloud.desktopclient.nextcloud` for the Nextcloud client. Development builds and branded clients have their own.

The reference for all methods and signals is [`com.nextcloud.desktopclient.CloudClientApi1.xml`](../src/gui/dbus/com.nextcloud.desktopclient.CloudClientApi1.xml). The client installs it to `<prefix>/share/dbus-1/interfaces`.

## Generate code

With Qt, CMake generates a class with one function per method and one Qt signal per D-Bus signal:

```cmake
find_package(Qt6 REQUIRED COMPONENTS DBus)
set(xml /usr/share/dbus-1/interfaces/com.nextcloud.desktopclient.CloudClientApi1.xml)
set_source_files_properties(${xml} PROPERTIES CLASSNAME CloudClientApiInterface)
qt_add_dbus_interface(sources ${xml} cloudclientapiinterface)
```

Register the types of `GetStrings` and `GetMenuItems` before the first call:

```cpp
qDBusRegisterMetaType<QMap<QString, QString>>();
qDBusRegisterMetaType<QList<QMap<QString, QString>>>();
```

With GLib, `gdbus-codegen` generates C code, or a readable reference in Markdown:

```sh
gdbus-codegen --generate-c-code cloudclientapi com.nextcloud.desktopclient.CloudClientApi1.xml
gdbus-codegen --generate-md reference com.nextcloud.desktopclient.CloudClientApi1.xml
```

Python needs no generated code. `shell_integration/nautilus/syncstate.py` shows how to use the API with `Gio.DBusProxy`.

## Try it

Show the folders that can sync, the status of a file and all signals:

```sh
gdbus call --session --dest com.nextcloud.desktopclient.nextcloud \
    --object-path /com/nextcloud/desktopclient/CloudClientApi \
    --method com.nextcloud.desktopclient.CloudClientApi1.RegisteredPaths
gdbus call --session --dest com.nextcloud.desktopclient.nextcloud \
    --object-path /com/nextcloud/desktopclient/CloudClientApi \
    --method com.nextcloud.desktopclient.CloudClientApi1.RetrieveFileStatus "$HOME/Nextcloud/Readme.md"
gdbus monitor --session --dest com.nextcloud.desktopclient.nextcloud \
    --object-path /com/nextcloud/desktopclient/CloudClientApi
```

The client logs failed calls as warnings in the category `nextcloud.gui.dbus.cloudclientapi`. With the option `--logdebug`, it also logs all calls, results and signals.

## Coming from the socket

The client still accepts the same commands on a local socket. Both transports run the same code.

| Socket | D-Bus |
| --- | --- |
| `VERSION` | `Version` |
| `GET_STRINGS` | `GetStrings` |
| `GET_MENU_ITEMS` | `GetMenuItems` |
| `RETRIEVE_FILE_STATUS`, `RETRIEVE_FOLDER_STATUS` | `RetrieveFileStatus`, `RetrieveFolderStatus` |
| `SHARE_MENU_TITLE` | `ShareMenuTitle` |
| `V2/HYDRATE_FILE` | `HydrateFile` |
| All commands of context menu entries, such as `SHARE` | `ExecuteCommand` |
| `REGISTER_PATH` | `RegisteredPaths` for the current folders, `PathRegistered` for later changes |
| `UNREGISTER_PATH` | `PathUnregistered` |
| `STATUS` | The result of `RetrieveFileStatus`, `StatusChanged` for later changes |
| `UPDATE_VIEW` | `ViewUpdated` |

The differences are:

- `StatusChanged` reaches all callers, also for folders that only another caller visited.
- `HydrateFile` fails if a download of the same file is already running. The socket does not reply in that case.
- Errors are D-Bus errors instead of `ERROR:` messages.
