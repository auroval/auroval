#!/usr/bin/env nu
# Does the fingerprint window close by itself at 120 seconds, and does
# nothing reopen it?
#
# WHY THIS EXISTS. This is L17's load-bearing half and #126's item that
# calls itself "the one worth watching the journal for": an idle lock in
# an empty room must not hold the reader for an hour. `fprint::WINDOW` is
# 120 seconds and `Closed::Expired` is the only path that closes it
# without a press, so this watches a lock that nobody touches and reads
# whether that path fires -- and then whether anything quietly opens a
# new one.
#
# IT NEEDS NO FINGER AND NO PASSWORD, and that is the point: a press
# would close the window by a different route and prove nothing about
# the clock. **Do not touch the reader or the keyboard while this runs.**
# A key press is exactly what REARMS the window (that is a separate
# item), so one keystroke during the watch turns a pass into a fail that
# is really the operator's finger, not the code's.
#
# WHAT IT COSTS YOU: the screen is locked for about `--watch-mins`
# minutes plus three, with nothing to do. The machine keeps working
# behind it; only the screen is yours to wait for.
#
# HOW THE CLAIM IS READ. The item allows `busctl` in place of a
# `fprintd-verify` from the second VT. A `Claim` from a short-lived
# `busctl` is the cleanest probe there is: `fprintd` ties a claim to the
# D-Bus connection, so the claim is dropped the moment `busctl` exits
# (measured -- a following `Release` answers *"Device was not claimed
# before use"*). The probe therefore reads the state without taking it.
# Run BEFORE the expiry it must fail, AFTER it must succeed; the failing
# half is the control, and without it a success proves nothing, because
# a reader that was never claimed is free too.
#
# WHAT IS NOT OBSERVABLE AS #126 WROTE IT. The item asks for "no further
# `VerifyStart` in the journal". `fprintd` does not journal `VerifyStart`
# at the default level -- checked, the unit logs only start and stop --
# so that line cannot be read, and a script reporting "none found" would
# be reporting its own silence.
#
# The substitute this script was written around -- a reopened window
# must show up as a fresh `Started Fingerprint Authentication Daemon`,
# because `fprintd` is Type=dbus and exits on ~60 s of idleness -- turned
# out to be VACUOUS HERE, and the first run is what showed it. `fprintd`
# started with the lock at 00:18:19 and was still running at 00:25:44,
# straight through five idle minutes: the locker keeps its connection to
# the daemon open for the whole lock, even after the window has closed
# and the claim is back. A daemon that never stops cannot produce a
# second `Started`, so counting them proves nothing. The count is still
# printed, and it is still worth reading if it is ever non-zero, but it
# is NOT what carries this item.
#
# What carries it is the pair that does not depend on the daemon's
# lifetime: the claim, read free at expiry and still free at the end of
# the watch, and the locker's own log, which logs every arming and
# gained none. Those are direct.

const LOCKED_LINE = "locked at"
const ARMED_LINE = "fingerprint: reader armed"
const EXPIRED_LINE = "fingerprint: window expired"
const PROOF_OF_FEATURE = "fingerprint: reader armed"

const DEV_PATH = "/net/reactivated/Fprint/Device/0"
const DEV_IFACE = "net.reactivated.Fprint.Device"
const UNIT = "fprintd.service"

def hypr-signature []: nothing -> string {
    $env.HYPRLAND_INSTANCE_SIGNATURE? | default "0"
}

def lockers-running []: nothing -> list<int> {
    ps | where name in ["auroval-lock" "hyprlock"] | get pid
}

def await-line [log: string, needle: string, secs: int]: nothing -> bool {
    for _ in 1..($secs * 4) {
        if ($log | path exists) {
            if (open $log | lines | any {|l| $l | str contains $needle }) { return true }
        }
        sleep 250ms
    }
    false
}

# Claim the device and drop it again by exiting. Returns "free" when the
# claim succeeded, "held" when something else has it, "error: ..." when
# the call failed for any other reason -- which must not be read as
# either, since `fprintd` being absent looks like neither.
def claim-probe []: nothing -> string {
    let r = (do -i { ^busctl --system call net.reactivated.Fprint $DEV_PATH $DEV_IFACE Claim s "" } | complete)
    if $r.exit_code == 0 { return "free" }
    let msg = ($r.stderr | str trim)
    if ($msg | str contains "AlreadyInUse") or ($msg | str contains "already claimed") {
        return "held"
    }
    $"error: ($msg)"
}

# A frame of whatever is actually on the panel. The log says what the
# code PUT on the screen; only this says what was DRAWN. A notice set and
# never drawn, or drawn past the edge, logs identically.
def shoot [dir: string, name: string]: nothing -> string {
    if ($dir | is-empty) { return "(no --shots)" }
    mkdir $dir
    let path = $"($dir)/($name).png"
    let r = (do -i { ^grim $path } | complete)
    if $r.exit_code != 0 { return $"failed: ($r.stderr | str trim)" }
    $"($path)"
}

def fprintd-starts []: nothing -> int {
    let r = (do -i { ^journalctl -b --no-pager -u $UNIT } | complete)
    $r.stdout | lines | where ($it | str contains "Started Fingerprint") | length
}

def main [
    --yes                  # required: this locks the screen you are reading this on
    --bin: string          # required: a build that CONTAINS the fingerprint code
    --watch-mins: int = 5  # minutes to watch after the window has expired
    --shots: string        # directory for `grim` frames of the locked screen
] {
    if not $yes or ($bin | is-empty) {
        print "This LOCKS YOUR REAL SCREEN for about (watch-mins + 3) minutes and"
        print "needs you to touch NOTHING -- not the reader, not the keyboard."
        print "A key press rearms the window and would fail the run for the"
        print "wrong reason. The lock is taken away at the end by kill -9 plus"
        print "clear_crashed_lockscreen; no password and no finger needed."
        print ""
        print "  nu spike/p3/idle-window-round.nu --yes --bin target/release/auroval-lock"
        print ""
        print "  --watch-mins 5   how long to watch for a window reopening"
        exit 2
    }

    let has_feature = (do -i { ^strings -a $bin } | complete | get stdout
        | str contains $PROOF_OF_FEATURE)
    if not $has_feature {
        print $"refusing: ($bin) does not contain the fingerprint code."
        print "  Without it no window is ever opened, so `it closed on time`"
        print "  would be a statement about a window that never existed."
        exit 2
    }

    let before = (lockers-running)
    if not ($before | is-empty) {
        print $"refusing: a locker is already running \(pids ($before))."
        exit 2
    }

    let sig = (hypr-signature)
    let work = (^mktemp -d | str trim)
    let log = $"($work)/lock.log"
    let faillock_before = (do -i { ^faillock --user $env.USER } | complete | get stdout)

    print "!! HANDS OFF. No finger, no keyboard, until this says cleanup."
    print "   The screen will invite you to press your finger. Ignore it:"
    print "   this run is about the clock, and a press closes the window by"
    print "   another route. A KEY PRESS REARMS IT, which is worse."
    print ""
    print $"binary        ($bin)"
    print $"instance      ($sig)"
    print $"watch         ($watch_mins) min after expiry"
    print $"logs          ($work)"
    print ""

    mut armed = false
    mut held_during = ""
    mut expired = false
    mut expiry_secs = -1.0
    mut free_after = ""
    mut starts_at_watch = -1
    mut starts_after_watch = -1
    mut rearmed = false
    mut free_at_end = ""

    try {
        print "-- 1/6 take a real lock with the branch build"
        let j = (job spawn {|| do -i { ^$bin lock } err> $log })
        if not (await-line $log $LOCKED_LINE 20) {
            error make { msg: $"never reached `($LOCKED_LINE)`; see ($log)" }
        }
        print $"      ((open $log | lines | where ($it | str contains $LOCKED_LINE) | first))"

        print "-- 2/6 wait for the reader to arm"
        $armed = (await-line $log $ARMED_LINE 20)
        if not $armed {
            error make { msg: $"the reader never armed; nothing to expire. See ($log)" }
        }
        let armed_at = (date now)
        print $"      ($ARMED_LINE)"
        print $"      frame: ((shoot $shots "0-armed"))"

        print "-- 3/6 control: the claim must be HELD while the window is open"
        sleep 3sec
        $held_during = (claim-probe)
        print $"      claim during the window: ($held_during)"

        print "-- 4/6 wait for the window to expire on its own (120 s)"
        $expired = (await-line $log $EXPIRED_LINE 150)
        $expiry_secs = (((date now) - $armed_at) / 1sec)
        if $expired {
            print $"      ($EXPIRED_LINE) after ($expiry_secs | math round -p 1) s"
            print $"      frame: ((shoot $shots "1-expired"))"
        } else {
            print $"      NOT expired after ($expiry_secs | math round -p 1) s"
        }

        print "-- 5/6 the claim must be FREE now"
        $free_after = (claim-probe)
        print $"      claim after expiry: ($free_after)"

        print $"-- 6/6 watch ($watch_mins) min for a window reopening"
        # Counted from here, because the probe above just woke `fprintd`
        # and it needs its own idle minute before an absence means
        # anything.
        $starts_at_watch = (fprintd-starts)
        let armed_lines_at_watch = (open $log | lines | where ($it | str contains $ARMED_LINE) | length)
        sleep ($watch_mins * 1min)
        $starts_after_watch = (fprintd-starts)
        let armed_lines_after = (open $log | lines | where ($it | str contains $ARMED_LINE) | length)
        $rearmed = ($armed_lines_after > $armed_lines_at_watch)
        $free_at_end = (claim-probe)
        print $"      fprintd starts during the watch: (($starts_after_watch - $starts_at_watch))"
        print $"      new `reader armed` lines:        (($armed_lines_after - $armed_lines_at_watch))"
        print $"      claim at the end:               ($free_at_end)"
    } catch {|e|
        print $"-- aborted: ($e.msg)"
    }

    print ""
    print "-- cleanup"
    let pids = (lockers-running)
    if not ($pids | is-empty) {
        ^kill -9 ($pids | first | into string)
        sleep 1sec
        let c = (do -i { ^hyprctl --instance $sig eval "hl.clear_crashed_lockscreen()" } | complete)
        print $"      clear_crashed_lockscreen: ($c.stdout | str trim)"
    } else {
        print "      no locker left to kill"
    }
    print $"      lockers still running: ((lockers-running) | length)"

    let faillock_after = (do -i { ^faillock --user $env.USER } | complete | get stdout)
    let tally_same = ($faillock_before == $faillock_after)
    print $"      faillock unchanged: ($tally_same)"

    print ""
    print "-- what the locker said it put on screen"
    if ($log | path exists) {
        let sl = (open $log | lines | where ($it | str contains "screen:"))
        if ($sl | is-empty) { print "      (none -- or this build predates the `screen:` logging)" }
        $sl | each {|l| print $"      ($l)" }
    }

    print ""
    if not $armed {
        print "verdict   NOTHING TESTED. The reader never armed, so there was no"
        print "          window for the clock to close."
    } else if not $expired {
        print $"verdict   *** THE WINDOW DID NOT CLOSE. ($expiry_secs | math round -p 1) s after arming there"
        print "          is still no `window expired`. L17's time bound is the"
        print "          requirement that stops an idle lock holding the reader,"
        print "          and this run says it does not hold."
    } else if $held_during != "held" {
        print $"verdict   INCONCLUSIVE. The window expired, but the control says the"
        print $"          claim was `($held_during)` while it was still open, so a free"
        print "          claim afterwards says nothing: it may never have been"
        print "          taken. Check that `fprintd` is reachable and rerun."
    } else if $free_after != "free" {
        print $"verdict   *** THE WINDOW CLOSED BUT THE CLAIM DID NOT. `($free_after)` after"
        print "          `window expired`, so the reader is still held by a locker"
        print "          that has stopped listening to it -- the worst of both."
    } else if $rearmed or ($starts_after_watch > $starts_at_watch) {
        print "verdict   *** SOMETHING REOPENED THE WINDOW during the watch, with"
        print "          nothing pressed. L17 says only a key press rearms it."
    } else if $free_at_end != "free" {
        print $"verdict   *** THE CLAIM CAME BACK. Free after expiry, `($free_at_end)` at the"
        print "          end of the watch, so something retook the reader without"
        print "          logging an arming."
    } else {
        print $"verdict   CLOSED ON TIME AND STAYED CLOSED. `window expired` at"
        print $"          ($expiry_secs | math round -p 1) s, the claim went from held to free across"
        print $"          it, and ($watch_mins) min of watching found no reopening:"
        print "          no new `reader armed`, and the claim still free at the"
        print "          end. L17's time bound holds, and nothing rearms itself."
        print "          (The fprintd start count above is the WEAK leg: the"
        print "          daemon stays resident for the whole lock, so it cannot"
        print "          restart, and a zero there is not evidence of anything.)"
        print ""
        if ($shots | is-empty) {
            print "          NOT READ: what the screen SAID. The note should be"
            print "          `fingerprint off -- press a key to listen again` (L18)."
            print "          Rerun with --shots <dir> rather than asking a person"
            print "          to sit in front of a locked screen for two minutes."
        } else {
            print "          The frames are in --shots. LOOK at the one named"
            print "          `1-expired`: the log above says what was PUT on the"
            print "          screen, and only the frame says it was DRAWN."
        }
    }
    print $"logs      ($work)"
}
