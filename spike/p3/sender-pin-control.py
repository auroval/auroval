#!/usr/bin/env python3
"""Does the sender pin, and only the sender pin, stop a forged VerifyStatus?

WHY THIS EXISTS, AND WHY IT IS NOT NUSHELL. L19's defence is that the signal
match pins the sender to the unique name that owns `net.reactivated.Fprint`.
Testing that claim needs a D-Bus client that installs a match rule with
`AddMatch` and reports what it receives. `busctl monitor` and `dbus-monitor`
cannot stand in for one: they use `BecomeMonitor`, which the system bus
refuses to an ordinary user -- `Access denied`, which reads as "received
nothing" if you only look at the match count. That false negative is why this
file exists at all.

HOW TO USE IT. Run it twice against the same forged emit, which any ordinary
process of the session may send:

    # A: no pin -- what a naive client would have
    python3 sender-pin-control.py - &
    busctl --system emit /net/reactivated/Fprint/Device/0 \
        net.reactivated.Fprint.Device VerifyStatus sb "verify-match" true

    # B: pinned to fprintd's own unique name -- what our client has.
    # fprintd is Type=dbus and leaves the bus when idle, so activate it first
    # and check the owner is still the same AFTER the window: an empty pin is
    # no pin, and that is a pass that measured nothing.
    busctl --system call net.reactivated.Fprint /net/reactivated/Fprint/Manager \
        net.reactivated.Fprint.Manager GetDefaultDevice
    OWNER=$(busctl --system call org.freedesktop.DBus /org/freedesktop/DBus \
        org.freedesktop.DBus GetNameOwner s net.reactivated.Fprint | \
        awk '{gsub(/"/,"");print $2}')
    python3 sender-pin-control.py "$OWNER" &
    # ...same emit...

Measured 2026-12-13: A received it, B did not. See spike/p3/RESULTS.md.
This tests the bus, not the locker; l19-spoof-round.nu tests the locker.
"""
import sys, dbus, dbus.mainloop.glib
from gi.repository import GLib
dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
pin = sys.argv[1] if len(sys.argv) > 1 and sys.argv[1] != "-" else None
bus = dbus.SystemBus()
got = []
def cb(result, done, sender=None):
    print(f"RECEIVED {result!r} done={done} from {sender}", flush=True)
    got.append(1)
kw = dict(signal_name="VerifyStatus",
          dbus_interface="net.reactivated.Fprint.Device",
          path="/net/reactivated/Fprint/Device/0",
          sender_keyword="sender")
if pin:
    kw["bus_name"] = pin
bus.add_signal_receiver(cb, **kw)
print(f"listening, sender pinned to: {pin}", flush=True)
loop = GLib.MainLoop()
GLib.timeout_add_seconds(6, lambda: loop.quit() or False)
loop.run()
print(f"RESULT received={len(got)}", flush=True)
