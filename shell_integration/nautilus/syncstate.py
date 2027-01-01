# SPDX-FileCopyrightText: 2018 Nextcloud GmbH and Nextcloud contributors
# SPDX-FileCopyrightText: 2014 ownCloud GmbH
# SPDX-License-Identifier: GPL-2.0-or-later
#
# This program is the core of the nextcloud integration to Nautilus
# It will be installed on /usr/share/nautilus-python/extensions/ with the paquet Nextcloud-client-nautilus
# (https://github.com/nextcloud/desktop/edit/master/shell_integration/nautilus/syncstate.py)

import sys
python3 = sys.version_info[0] >= 3

import os
import urllib
if python3:
    import urllib.parse

from gi.repository import Gio, GLib, GObject, Nautilus

# Note: setappname.sh will search and replace 'Nextcloud' on this file to update this line and other
# occurrences of the name
appname = 'Nextcloud'

# CMake fills in the D-Bus name and path of the client.
service_name = '@CLOUD_CLIENT_API_DBUS_SERVICE@'
object_path = '@CLOUD_CLIENT_API_DBUS_PATH@'
interface_name = 'com.nextcloud.desktopclient.CloudClientApi1'

# The file manager is blocked until the client replies.
menu_timeout_ms = 100

print("Initializing "+appname+"-client-nautilus extension")
print("Using python version {}".format(sys.version_info))

def get_local_path(url):
    if url[0:7] == 'file://':
        url = url[7:]
    unquote = urllib.parse.unquote if python3 else urllib.unquote
    return unquote(url)


class CloudClient(GObject.GObject):
    """Calls the D-Bus API of the desktop client and keeps the state that the extensions share."""

    def __init__(self):
        GObject.GObject.__init__(self)
        self.registered_paths = {}
        self.strings = {}
        self.nautilusVFSFile_table = {}  # not needed in this object actually but shared
                                         # all over the other objects.
        self._listeners = [self._update_registered_paths]

        self._proxy = Gio.DBusProxy.new_for_bus_sync(
            Gio.BusType.SESSION, Gio.DBusProxyFlags.DO_NOT_AUTO_START, None,
            service_name, object_path, interface_name, None)
        self._proxy.connect('g-signal', self._handle_signal)
        self._proxy.connect('notify::g-name-owner', self._handle_owner_change)
        self._handle_owner_change()

    def addListener(self, listener):
        self._listeners.append(listener)

    def call(self, method, parameters=None, callback=None):
        """Calls a method without waiting. The callback receives the result if the call succeeds."""
        def finish(proxy, result):
            try:
                reply = proxy.call_finish(result)
            except GLib.Error as e:
                print("{} failed: {}".format(method, e.message))
                return
            if callback:
                callback(*reply.unpack())

        self._proxy.call(method, parameters, Gio.DBusCallFlags.NO_AUTO_START, -1, None, finish)

    def retrieve_status(self, method, path):
        self.call(method, GLib.Variant('(s)', (path,)),
                  lambda status: self._notify_listeners('StatusChanged', path, status))

    def get_menu_items(self, files):
        """Returns the menu entries, or None if the client does not reply in time."""
        try:
            reply = self._proxy.call_sync('GetMenuItems', GLib.Variant('(as)', (files,)),
                                          Gio.DBusCallFlags.NO_AUTO_START, menu_timeout_ms, None)
        except GLib.Error as e:
            print("GetMenuItems failed: " + e.message)
            return None
        return reply.unpack()[0]

    def _notify_listeners(self, signal, *args):
        for listener in self._listeners:
            listener(signal, args)

    def _handle_signal(self, proxy, sender, signal, parameters):
        self._notify_listeners(signal, *parameters.unpack())

    def _handle_owner_change(self, *args):
        if self._proxy.get_name_owner():
            self.call('GetStrings', GLib.Variant('(s)', ('',)), self._set_strings)
            self.call('RegisteredPaths', None, self._add_registered_paths)
        else:
            for path in list(self.registered_paths):
                self._notify_listeners('PathUnregistered', path)

    def _set_strings(self, strings):
        self.strings = strings

    def _add_registered_paths(self, paths):
        for path in paths:
            self._notify_listeners('PathRegistered', path)

    def _update_registered_paths(self, signal, args):
        if signal == 'PathRegistered':
            self.registered_paths[args[0]] = 1
        elif signal == 'PathUnregistered':
            self.registered_paths.pop(args[0], None)

cloudClient = CloudClient()


class MenuExtension_Nextcloud(GObject.GObject, Nautilus.MenuProvider):
    def __init__(self):
        GObject.GObject.__init__(self)

    def check_registered_paths(self, filename):
        topLevelFolder = False
        internalFile = False
        absfilename = os.path.realpath(filename)
        for reg_path in cloudClient.registered_paths:
            if absfilename == reg_path:
                topLevelFolder = True
                break
            if absfilename.startswith(reg_path):
                internalFile = True
                # you can't have a registered path below another so it is save to break here
                break
        return (topLevelFolder, internalFile)

    # The get_file_items method of Nautilus.MenuProvider no longer takes
    # the window argument. To keep supporting older versions of Nautilus,
    # we can use variadic arguments.
    def get_file_items(self, *args):
        # Show the menu extension to share a file or folder

        files = args[-1]
        # Get usable file paths from the uris
        all_internal_files = True
        for i, file_uri in enumerate(files):
            filename = get_local_path(file_uri.get_uri())
            filename = os.path.realpath(filename)

            # Check if its a folder (ends with an /), if yes add a "/"
            # otherwise it will not find the entry in the table
            isDir = os.path.isdir(filename + os.sep)
            if isDir:
                filename += os.sep

            # Check if toplevel folder, we need to ignore those as they cannot be shared
            topLevelFolder, internalFile = self.check_registered_paths(filename)
            if not internalFile:
                all_internal_files = False

            files[i] = filename

        # Don't show a context menu if some selected files aren't in a sync folder
        if not all_internal_files:
            return []

        return self.ask_for_menu_items(files)

    def ask_for_menu_items(self, files):
        menu_items = cloudClient.get_menu_items(files)
        if menu_items is None:
            return self.legacy_menu_items(files)

        if len(menu_items) == 0:
            return []

        # Set up the 'Nextcloud...' submenu
        item_nextcloud = Nautilus.MenuItem(
            name='IntegrationMenu', label=cloudClient.strings.get('CONTEXT_MENU_TITLE', appname))
        menu = Nautilus.Menu()
        item_nextcloud.set_submenu(menu)

        for menu_item in menu_items:
            action = menu_item['command']
            item = Nautilus.MenuItem(name=action, label=menu_item['text'], sensitive='d' not in menu_item['flags'])
            item.connect("activate", self.context_menu_action, action, files)
            menu.append_item(item)

        return [item_nextcloud]


    def legacy_menu_items(self, files):
        # No legacy menu for a selection of several files
        if len(files) != 1:
            return []
        filename = files[0]

        entry = cloudClient.nautilusVFSFile_table.get(filename)
        if not entry:
            return []

        # Currently 'sharable' also controls access to private link actions,
        # and we definitely don't want to show them for IGNORED.
        shareable = False
        state = entry['state']
        state_ok = state.startswith('OK')
        state_sync = state.startswith('SYNC')
        isDir = os.path.isdir(filename + os.sep)
        if state_ok:
            shareable = True
        elif state_sync and isDir:
            # some file below is OK or SYNC
            for key, value in cloudClient.nautilusVFSFile_table.items():
                if key != filename and key.startswith(filename):
                    state = value['state']
                    if state.startswith('OK') or state.startswith('SYNC'):
                        shareable = True
                        break

        if not shareable:
            return []

        # Set up the 'Nextcloud...' submenu
        item_nextcloud = Nautilus.MenuItem(
            name='IntegrationMenu', label=cloudClient.strings.get('CONTEXT_MENU_TITLE', appname))
        menu = Nautilus.Menu()
        item_nextcloud.set_submenu(menu)

        # Add share menu option
        item = Nautilus.MenuItem(
            name='NautilusPython::ShareItem',
            label=cloudClient.strings.get('SHARE_MENU_TITLE', 'Share...'))
        item.connect("activate", self.context_menu_action, 'SHARE', files)
        menu.append_item(item)

        # Add permalink menu options, but hide these options for older clients
        # that don't have these actions.
        if 'COPY_PRIVATE_LINK_MENU_TITLE' in cloudClient.strings:
            item_copyprivatelink = Nautilus.MenuItem(
                name='CopyPrivateLink', label=cloudClient.strings.get('COPY_PRIVATE_LINK_MENU_TITLE', 'Copy private link to clipboard'))
            item_copyprivatelink.connect("activate", self.context_menu_action, 'COPY_PRIVATE_LINK', files)
            menu.append_item(item_copyprivatelink)

        if 'EMAIL_PRIVATE_LINK_MENU_TITLE' in cloudClient.strings:
            item_emailprivatelink = Nautilus.MenuItem(
                name='EmailPrivateLink', label=cloudClient.strings.get('EMAIL_PRIVATE_LINK_MENU_TITLE', 'Send private link by email...'))
            item_emailprivatelink.connect("activate", self.context_menu_action, 'EMAIL_PRIVATE_LINK', files)
            menu.append_item(item_emailprivatelink)

        return [item_nextcloud]


    def context_menu_action(self, menu, action, files):
        cloudClient.call('ExecuteCommand', GLib.Variant('(sas)', (action, files)))


class SyncStateExtension_Nextcloud(GObject.GObject, Nautilus.InfoProvider):
    def __init__(self):
        GObject.GObject.__init__(self)

        cloudClient.nautilusVFSFile_table = {}
        cloudClient.addListener(self.handle_signals)

    def find_item_for_file(self, path):
        if path in cloudClient.nautilusVFSFile_table:
            return cloudClient.nautilusVFSFile_table[path]
        else:
            return None

    def askForOverlay(self, file):
        # print("Asking for overlay for "+file)  # For debug only
        if os.path.isdir(file):
            cloudClient.retrieve_status('RetrieveFolderStatus', file)

        if os.path.isfile(file):
            cloudClient.retrieve_status('RetrieveFileStatus', file)

    def invalidate_items_underneath(self, path):
        update_items = []
        if not cloudClient.nautilusVFSFile_table:
            self.askForOverlay(path)
        else:
            for p in cloudClient.nautilusVFSFile_table:
                if p == path or p.startswith(path):
                    item = cloudClient.nautilusVFSFile_table[p]['item']
                    update_items.append(p)

            for path1 in update_items:
                cloudClient.nautilusVFSFile_table[path1]['item'].invalidate_extension_info()

    # Handles a signal of the client and sets the emblem
    def handle_signals(self, signal, args):
        if signal == 'StatusChanged':
            filename, newState = args

            itemStore = self.find_item_for_file(filename)
            if itemStore:
                if( not itemStore['state'] or newState != itemStore['state'] ):
                    item = itemStore['item']

                    # print("Setting emblem on " + filename + "<>" + emblem + "<>")  # For debug only

                    # If an emblem is already set for this item, we need to
                    # clear the existing extension info before setting a new one.
                    #
                    # That will also trigger a new call to
                    # update_file_info for this item! That's why we set
                    # skipNextUpdate to True: we don't want to pull the
                    # current data from the client after getting a push
                    # notification.
                    invalidate = itemStore['state'] != None
                    if invalidate:
                        item.invalidate_extension_info()
                    self.set_emblem(item, newState)

                    cloudClient.nautilusVFSFile_table[filename] = {
                        'item': item,
                        'state': newState,
                        'skipNextUpdate': invalidate }

        elif signal == 'ViewUpdated':
            # Search all items underneath this path and invalidate them
            if args[0] in cloudClient.registered_paths:
                self.invalidate_items_underneath(args[0])

        elif signal == 'PathRegistered':
            self.invalidate_items_underneath(args[0])
        elif signal == 'PathUnregistered':
            self.invalidate_items_underneath(args[0])

    def set_emblem(self, item, state):
        Emblems = { 'OK'        : [appname + '_ok'],
                    'SYNC'      : [appname + '_sync'],
                    'NEW'       : [appname + '_sync'],
                    'IGNORE'    : [appname + '_warn'],
                    'ERROR'     : [appname + '_error'],
                    'OK+SWM'    : [appname + '_a_shared', appname + '_ok'],
                    'SYNC+SWM'  : [appname + '_a_shared', appname + '_sync'],
                    'NEW+SWM'   : [appname + '_a_shared', appname + '_sync'],
                    'IGNORE+SWM': [appname + '_a_shared', appname + '_warn'],
                    'ERROR+SWM' : [appname + '_a_shared', appname + '_error'],
                    'NOP'       : ''
                  }

        emblem = 'NOP' # Show nothing if no emblem is defined.
        if state in Emblems:
            for emblem in Emblems[state]:
                item.add_emblem(emblem)

    def update_file_info(self, item):
        if item.get_uri_scheme() != 'file':
            return

        filename = get_local_path(item.get_uri())
        filename = os.path.realpath(filename)
        if item.is_directory():
            filename += os.sep

        inScope = False
        for reg_path in cloudClient.registered_paths:
            if filename.startswith(reg_path):
                inScope = True
                break

        if not inScope:
            return

        # Ask for the current state from the client -- unless this update was
        # triggered by receiving a STATUS message from the client in the first
        # place.
        itemStore = self.find_item_for_file(filename)
        if itemStore and itemStore['skipNextUpdate'] and itemStore['state']:
            itemStore['skipNextUpdate'] = False
            itemStore['item'] = item
            self.set_emblem(item, itemStore['state'])
        else:
            cloudClient.nautilusVFSFile_table[filename] = {
                'item': item,
                'state': None,
                'skipNextUpdate': False }

            # item.add_string_attribute('share_state', "share state")  # ?
            self.askForOverlay(filename)
