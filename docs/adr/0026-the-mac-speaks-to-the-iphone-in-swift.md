---
status: accepted
---

# The Mac speaks to the iPhone through its own Swift port of pymobiledevice3

A Files Side can look at the iPhone plugged into the Mac or on its Wi-Fi. Reaching the phone's
files takes four protocols: usbmux to find the phone and open a connection to it, lockdown to
pair and start services, and AFC and house_arrest to read and write files. macOS already runs
usbmuxd, and none of the four needs root or the developer tunnel that iOS 17 added.

Sesh carries its own Swift port of just those four, from pymobiledevice3, built on
Network.framework and `PropertyListSerialization`. Both projects are GPLv3.

We weighed two other ways. libimobiledevice is mature C, but it brings libplist, libusbmuxd and
an OpenSSL build into the Xcode project for a few hundred lines of protocol. Running
`pymobiledevice3` itself needs Python on the Mac, which a shipped app cannot assume.

The cost is that Sesh follows Apple's changes to these protocols itself, by watching what
pymobiledevice3 changes.
