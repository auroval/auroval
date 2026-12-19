#!/usr/bin/env nu
# What does a suspend do to a held lock, to the reader, and to an open
# verify window?
#
# WHY THIS EXISTS. #126's suspend/resume block, which is four items that all
# need the same expensive thing to happen once: the machine actually going to
# sleep with the screen locked and a scan window open. Doing them one at a
# time would mean four suspends, and the state that matters -- what the USB
# reader did, what `fprintd` did to our claim, whether a stale `verify-match`
# arrives -- is only observable across the same boundary. So this takes one
# suspend and reads everything on the other side of it.
#
# WHAT IT CANNOT DO, AND WHY THAT IS NOT A GAP IN THE SCRIPT.
#
#   * **The hypridle path.** `before_sleep_cmd` is `loginctl lock-session`,
#     and hypridle's `lock_cmd` reaches this locker through
#     `~/.local/bin/auroval-idle-lock.sh`. That path runs the INSTALLED
#     binary, which has no fingerprint code. Testing the fingerprint on that
#     path needs the branch build installed, which is an operator step and is
#     on #126 as one. This script launches the locker itself instead, so what
#     it measures is the locker and not the hook.
#   * **"The password unlocks."** That needs the maintainer's own hands and
#     his own password. By default this script takes the lock away with
#     `kill -9` plus `hl.clear_crashed_lockscreen()` so that nothing waits on
#     a person. `--leave-locked` skips that and leaves the screen up for him
#     to type into, which is the only way that item gets ticked -- and the
#     branch build's password path has never been exercised, so that flag is
#     the one that can stand somebody in front of a screen that will not open.
#     Have a second VT logged in (deploy/LOCK-TRIAL.md section 3).
#
# **THE MACHINE WILL NOT WAKE ITSELF.** This is a desktop with `deep` in
# mem_sleep. Somebody has to press a key or the power button, and everything
# here -- including this script's own waiting -- is frozen until they do.
#
# DO NOT TOUCH THE READER. The lock screen will offer `or press your finger`,
# which is L18 working and wrong for this run: a press spends one of L17's
# five and leaves a `no match` that reads like the suspend caused it. That
# mistake has already been made once, on 2026-12-13.
#
# THE CLOCK QUESTION THIS ANSWERS BY ACCIDENT. `fprint::Window`'s deadline is
# a `std::time::Instant`, which on Linux is `CLOCK_MONOTONIC`, and that clock
# does not advance across a suspend. If that is so, L17's 120-second window
# is 120 seconds of *awake* time and not of wall time -- a lock suspended
# overnight could resume with its window still open. The script measures both
# clocks across the boundary so the claim is a number rather than a reading
# of the manual.

const LOCKED_LINE = "locked at"
const ARMED_LINE = "fingerprint: reader armed"
const READER_ID = "05ba:000a"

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

# `lsusb -d` for the reader, as "bus:device" -- the pair that changes if the
# device re-enumerated. The object path `/net/reactivated/Fprint/Device/0`
# can survive a re-enumeration while the claim behind it does not, which is
# the whole point of looking.
def reader-addr []: nothing -> string {
    let r = (do -i { ^lsusb -d $READER_ID } | complete | get stdout | str trim)
    if ($r | is-empty) { return "ABSENT" }
    let f = ($r | split row -r '\s+')
    $"bus ($f | get 1) dev ($f | get 3 | str replace ':' '')"
}

def fprintd-owner []: nothing -> string {
    # One line, deliberately. An external command wrapped across two lines
    # inside `do { }` parses as something else entirely and `complete` then
    # refuses it -- which cost a run of l19-spoof-round.nu the same way.
    let dbus = "org.freedesktop.DBus"
    let r = (do -i { ^busctl --system call $dbus /org/freedesktop/DBus $dbus GetNameOwner s net.reactivated.Fprint } | complete)
    if $r.exit_code != 0 { return "not on the bus" }
    ($r.stdout | str trim | str replace -a '"' '' | split row ' ' | last)
}

# Both clocks at once. monotonic is what `Instant` reads; wall is what the
# person experiences. Their divergence across the boundary IS the finding.
def clocks []: nothing -> record {
    let out = (^python3 -c "import time; print(time.monotonic(), time.time())" | str trim | split row ' ')
    { mono: ($out | first | into float), wall: ($out | last | into float) }
}

def main [
    --yes                # required: this suspends the machine with your screen locked
    --bin: string        # required: a build that CONTAINS the fingerprint code
    --leave-locked       # do not clear the lock at the end; you unlock with your password
    --watch: int = 150   # seconds to watch the resumed lock before finishing
] {
    if not $yes {
        print "This LOCKS YOUR SCREEN, arms the reader, and then SUSPENDS THE"
        print "MACHINE. Nothing here wakes it: you press a key or the power"
        print "button, and this script is frozen until you do."
        print ""
        print "  nu spike/p3/suspend-round.nu --yes --bin target/release/auroval-lock"
        print ""
        print "Add --leave-locked to test that your password still unlocks after"
        print "resume -- the one item that needs your hands. Second VT first."
        exit 2
    }
    if ($bin | is-empty) or (not ($bin | path exists)) {
        print $"missing --bin \(($bin))"
        exit 2
    }
    let has_feature = (do -i { ^strings -a $bin } | complete | get stdout
        | str contains $ARMED_LINE)
    if not $has_feature {
        print $"refusing: ($bin) has no fingerprint code, so the reader half of"
        print "this run would pass for want of a listener. Build the branch."
        exit 2
    }

    let sig = (hypr-signature)
    let work = (^mktemp -d | str trim)
    let log = $"($work)/lock.log"

    print "!! DO NOT TOUCH THE READER at any point in this run."
    print "   The lock screen will ask for a finger. That is L18 working and"
    print "   wrong here: a press spends an attempt and leaves a `no match`"
    print "   that reads like the suspend caused it."
    print ""
    print $"binary        ($bin)"
    print $"reader        ((reader-addr))"
    print $"fprintd       ((fprintd-owner))"
    print $"leave locked  ($leave_locked)"
    print $"logs          ($work)"
    print ""

    if not (lockers-running | is-empty) {
        print $"refusing: a locker is already running \((lockers-running))."
        rm -rf $work
        exit 2
    }

    let before = {
        addr: (reader-addr)
        owner: (fprintd-owner)
        clocks: (clocks)
        journal_since: (date now | format date "%Y-%m-%d %H:%M:%S")
    }

    mut resumed = false
    mut after = {}
    mut still_locked = false
    mut armed = false

    try {
        print "-- 1/4 lock, and wait for the window to open"
        let j = (job spawn {|| do -i { ^$bin lock } err> $log })
        if not (await-line $log $LOCKED_LINE 20) {
            error make { msg: $"never reached `($LOCKED_LINE)`" }
        }
        $armed = (await-line $log $ARMED_LINE 15)
        print $"      locked, reader armed: ($armed)"
        if not $armed {
            print "      (the stale-verify-match item needs an open window; the"
            print "       rest of the run still measures what it can)"
        }

        print "-- 2/4 suspending now. Press a key or the power button to wake."
        let s = (do -i { ^systemctl suspend } | complete)
        if $s.exit_code != 0 {
            error make { msg: $"systemctl suspend failed: ($s.stderr | str trim)" }
        }

        # `systemctl suspend` returns at once, so the sleep has not happened
        # yet. A wall-clock jump across a 2-second sleep is the resume: while
        # the machine is down this loop is frozen with everything else, so
        # iterations are not a timeout on the person -- they are a timeout on
        # the suspend never arriving.
        print "-- 3/4 waiting for the resume"
        for i in 1..150 {
            let a = (date now | into int) / 1_000_000_000
            sleep 2sec
            let b = (date now | into int) / 1_000_000_000
            if ($b - $a) > 10 {
                $resumed = true
                break
            }
        }
        if not $resumed {
            error make { msg: "no suspend/resume was detected -- did it sleep at all?" }
        }
        print "      resumed"

        print $"-- 4/4 reading the other side \(watching ($watch)s)"
        $after = {
            addr: (reader-addr)
            owner: (fprintd-owner)
            clocks: (clocks)
        }
        $still_locked = (not (lockers-running | is-empty))
        print $"      locker still holding the screen: ($still_locked)"
        print $"      reader before ($before.addr)  ->  after ($after.addr)"
        print $"      fprintd before ($before.owner)  ->  after ($after.owner)"

        let d_mono = ($after.clocks.mono - $before.clocks.mono)
        let d_wall = ($after.clocks.wall - $before.clocks.wall)
        print $"      monotonic advanced ($d_mono | math round -p 1) s"
        print $"      wall clock advanced ($d_wall | math round -p 1) s"
        if ($d_wall - $d_mono) > 5 {
            print $"      >> the suspend cost the monotonic clock (($d_wall - $d_mono) | math round -p 1) s,"
            print "         so L17's 120 s window is 120 s of AWAKE time"
        }

        # Watch for a stale match, an expiry, or a reader that recovered.
        for _ in 1..($watch / 5 | into int) {
            sleep 5sec
            if (lockers-running | is-empty) { break }
        }
        $still_locked = (not (lockers-running | is-empty))
    } catch {|e|
        print $"      aborted: ($e.msg)"
    }

    print ""
    print "-- the locker's own log, in full"
    if ($log | path exists) {
        for l in (open $log | lines) { print $"   | ($l)" }
    }

    print ""
    print "-- fprintd's journal across the boundary"
    let jr = (do -i { ^journalctl -b -u fprintd --since $before.journal_since --no-pager } | complete)
    for l in ($jr.stdout | lines | last 25) { print $"   | ($l)" }

    print ""
    if $leave_locked {
        print "-- NOT clearing the lock: type your password on the screen."
        print "   If it does not open, go to a second VT and run:"
        print $"     hyprctl --instance ($sig) eval 'hl.clear_crashed_lockscreen\(\)'"
    } else {
        print "-- cleanup"
        let had_locker = (not (lockers-running | is-empty))
        for p in (lockers-running) { do -i { ^kill -9 ($p | into string) } }
        sleep 1sec
        # Only if there was still a lock to clear. A session unlocked by a
        # password is not locked, and asking the compositor to clear a crashed
        # lockscreen then returns an error that reads like a failure.
        if $had_locker {
            let cleared = (do -i { ^hyprctl --instance $sig eval 'hl.clear_crashed_lockscreen()' } | complete)
            print $"      clear_crashed_lockscreen: ($cleared.stdout | str trim)"
        } else {
            print "      nothing to clear: the session was unlocked normally"
        }
        print $"      lockers still running: ((lockers-running) | length)"
    }

    print ""
    # A locker that is gone is not the same thing as a screen that opened by
    # itself. On the 2026-12-13 run the maintainer woke the machine, saw his
    # lock screen, and typed his password -- and this verdict called that
    # "L11 is broken". It was L11 holding and the password item passing. The
    # log says which: `authenticated` is a PAM success and nothing else can
    # write it.
    let authed = (if ($log | path exists) {
        open $log | lines | any {|l| $l | str contains "authenticated" }
    } else { false })

    if not $resumed {
        print "verdict   NOTHING MEASURED -- no suspend was observed."
    } else if (not $still_locked) and $authed {
        print "verdict   STILL LOCKED ACROSS THE SUSPEND, THEN OPENED BY A"
        print "          PASSWORD. L11 holds and the password item is ticked:"
        print "          the screen survived the suspend and a real"
        print "          authentication is what ended it."
    } else if not $still_locked {
        print "verdict   *** THE SCREEN CAME BACK UNLOCKED, with no"
        print "          authentication in the log. L11 is broken, and if the"
        print "          log shows a `verify-match` after the resume it is the"
        print "          stale-signal case and L19's territory."
    } else {
        print "verdict   STILL LOCKED ACROSS THE SUSPEND. L11 holds."
        print "          The reader and window lines above are the rest of the"
        print "          answer; the password half needs --leave-locked."
    }
    print $"logs      ($work)"
}
