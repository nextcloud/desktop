<!--
  - SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
  - SPDX-License-Identifier: GPL-2.0-or-later
-->

# Using the official AppImage

The Linux releases of the desktop client are published as AppImages. This page explains what that means, why the client ships this way, and how to run it.

## What an AppImage is

An AppImage is a single file that holds one application and the libraries it needs. Make the file executable and run it, either by double-clicking it in the file manager or from a terminal. See [AppImage concepts](https://docs.appimage.org/introduction/concepts.html) for the format itself.

## Why the client ships as an AppImage

Linux distributions package software differently and update on different schedules. One AppImage runs on all of them, so users get the current client without waiting for their distribution to package it and without adding a third-party repository.

## Download and run

1. Download the AppImage for your release from [All releases](https://github.com/nextcloud-releases/desktop/releases). The file is named `Nextcloud-<version>-x86_64.AppImage`.
2. Make it executable: `chmod +x Nextcloud-*.AppImage`, or right-click the file in your file manager and allow executing it as a program.
3. Run it: double-click the file, or start it from a terminal with `./Nextcloud-*.AppImage`.
4. On first run, the setup wizard asks for your server address and account. Your settings and synced folders live outside the AppImage file, in `~/.config/Nextcloud`, so replacing the file later keeps them.

## Updating

The AppImage does not update itself, and your system package manager cannot update it either. To update, download the new AppImage and replace the old file. Your settings stay untouched. If you keep the same file name and location, autostart keeps working. If you move or rename the file, turn autostart off and on again in the client settings so the autostart entry points at the new location.

## What it can and cannot do

It can:

- Run the full client: file sync, virtual files, notifications, and the setup wizard. The AppImage bundles the libraries and the virtual files plugin, so it behaves like the packaged client.
- Run from any folder, including a USB stick. No install step, no root permissions.
- Run on most Linux distributions. The published file is built for 64-bit Intel/AMD systems (x86_64).

It cannot:

- Update itself or through the system package manager. Download a new file instead.
- Install a start menu entry by itself. Use AppImageLauncher or create a `.desktop` file if you want one.
- Run sandboxed. It runs with your user permissions, like any other application you start.
- Add file manager extensions. The overlay icons and context menu entries for Nautilus, Nemo, and Caja are not bundled in the AppImage, so they do not appear when running it.

## Troubleshooting

- `Permission denied`: the file is not executable yet. Run `chmod +x` on it.
- Mount or FUSE errors (`Failed to mount`, `libfuse.so.2` missing): AppImages mount themselves with FUSE. Install `libfuse2` on your distribution, or run the file with `--appimage-extract-and-run` to skip mounting.
- The client does not start after you moved the file: the autostart entry still points at the old location. Turn autostart off and on again in the client settings.
- To look inside the file: `./Nextcloud-*.AppImage --appimage-extract` unpacks it into a `squashfs-root` folder.
