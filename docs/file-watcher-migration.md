# Migrate plug-ins to the Quicksilver file watcher

Quicksilver uses FSEvents to watch catalog paths with a bounded number of open
file descriptors. Plug-ins that used the public VDKQueue API need to rebuild
against the new QSCore framework and update their subscriptions.

Use `[QSVoyeur sharedInstance]` and import `<QSCore/QSVoyeur.h>`. Register a
path with `addPath:notifyingAbout:` and remove it with `removePath:`. Observe
the corresponding notifications on the `NSWorkspace` notification center.
The notification object is the original path string object from the first
registration. A watched path stays registered through deletion and recreation.

| Old event | New event | New notification |
| --- | --- | --- |
| `VDKQueueEventWrite` | `QSVoyeurEventWrite` | `QSVoyeurWriteNotification` |
| `VDKQueueEventRename` | `QSVoyeurEventRename` | `QSVoyeurRenameNotification` |
| `VDKQueueEventDelete` | `QSVoyeurEventDelete` | `QSVoyeurDeleteNotification` |
| `VDKQueueEventAttributeChange` | `QSVoyeurEventAttributeChange` | `QSVoyeurAttributeChangeNotification` |

Update literal notification names as well as references to the old constants.
FSEvents does not reliably identify file growth, hard-link count changes, or
revocation of access to an open vnode. The new API has no corresponding
individual events. Use general change notifications and recheck the file or
directory state if those details matter to your plug-in.

Quicksilver removed the VDKQueue class, header, and delegate API. Delivery is
asynchronous and notifications can be coalesced. Dispatch UI updates to the
main queue.
