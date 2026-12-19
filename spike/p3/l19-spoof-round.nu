#!/usr/bin/env nu
# Can an ordinary process of this session unlock the screen with a forged
# `VerifyStatus`?
#
# WHY THIS EXISTS. `/usr/share/dbus-1/system.d/net.reactivated.Fprint.conf`
# lets only root OWN the name `net.reactivated.Fprint` and lets
# `context="default"` SEND to it. So a client that matches `VerifyStatus` on
# interface and path alone will accept `("verify-match", true)` from any
# background process of the session: a one-line unlock. That is L19 in
# docs/prd/lock.md, and this is the test named in its fit criterion -- the
# one item on #126's plan that tests the design rather than reading it.
#
# THE DEFENCE IS DOUBLE, AND THAT MAKES THE VERDICT TWO-SIDED. The match rule
# pins the sender to the unique name `GetNameOwner` returned, AND
# `fprint::believe` checks the sender again in code. If the match rule does
# its job, dbus-daemon never delivers the forgery, so the client never sees
# it and logs nothing. That is a pass -- a better one -- but it is NOT the
# same observation as the code refusing a delivered signal, and L19's fit
# criterion claims the refusal is *logged with the sender*. A script that
# reported both as one result would quietly convert an unexercised code path
# into a verified one. So this prints which of the two happened.
#
# THE TRAP THIS SCRIPT EXISTS TO AVOID. The installed locker at
# /usr/local/lib/auroval/auroval-lock predates the fingerprint work. Run
# against it, every check below passes: no listener, no unlock, screen stays
# locked. A vacuous pass is worse than a failure, because it is recorded as
# evidence. So the binary is checked for the fingerprint code before anything
# is locked, and the run is refused if it is absent.
#
# EQUALLY VACUOUS: a run where the reader never armed. If `fprintd` cannot be
# claimed, there is no signal listener and nothing for a forgery to reach, so
# the script waits for `reader armed` and aborts if it does not come.
#
# **DO NOT TOUCH THE READER WHILE THIS RUNS**, and know that the screen will
# ask you to. When the reader arms, the locker puts *"or press your finger"*
# on the lock screen -- correct behaviour, L18, and the reason that
# requirement exists. This test needs the reader untouched, so that invitation
# is wrong here and only here. On 2026-12-13 the first run of this script
# locked that screen, said nothing, and recorded the maintainer's entirely
# reasonable press as an unexplained non-match. The script had invited it.
# That is why the warning below is printed on the terminal as well as written
# here: a harness that needs the operator to do nothing has to say so.
#
# **THIS LOCKS YOUR REAL SCREEN** and takes the lock away again by
# `kill -9` plus `hl.clear_crashed_lockscreen()`, the route
# failclosed-round.nu measured twice. It never needs your password and never
# needs your finger.

const LOCKED_LINE = "locked at"
const ARMED_LINE = "fingerprint: reader armed"
const REFUSED_LINE = "REFUSED a VerifyStatus from"
const PROOF_OF_FEATURE = "fingerprint: reader armed"

const DEV_PATH = "/net/reactivated/Fprint/Device/0"
const DEV_IFACE = "net.reactivated.Fprint.Device"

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

def main [
    --yes                  # required: this locks the screen you are reading this on
    --bin: string          # required: a build that CONTAINS the fingerprint code
    --no-probe             # skip the preflight fprintd probe (see the comment below)
] {
    if not $yes {
        print "This script LOCKS YOUR REAL SCREEN, emits a forged `verify-match`"
        print "on the system bus from this ordinary user, and then takes the lock"
        print "away by kill -9 plus clear_crashed_lockscreen. No password and no"
        print "finger needed."
        print ""
        print "It must be pointed at a build that HAS the fingerprint code:"
        print "  nu spike/p3/l19-spoof-round.nu --yes --bin target/release/auroval-lock"
        exit 2
    }
    if not ($bin | path exists) {
        print $"missing ($bin)"
        exit 2
    }

    # The guard that keeps this from being a vacuous pass. See the header.
    let has_feature = (do -i { ^strings -a $bin } | complete | get stdout
        | str contains $PROOF_OF_FEATURE)
    if not $has_feature {
        print $"refusing: ($bin) does not contain the fingerprint code."
        print $"  looked for: ($PROOF_OF_FEATURE)"
        print "  Against a build without it this test passes for the wrong"
        print "  reason: there is no listener for a forgery to reach. Build the"
        print "  branch and point --bin at it."
        exit 2
    }

    let sig = (hypr-signature)
    let work = (^mktemp -d | str trim)
    let log = $"($work)/lock.log"

    # A reader that cannot be claimed means no listener, which is the other
    # way this test can pass without testing anything. So this probe is a
    # guard -- but on 2026-12-13 it turned out to be a confound for a
    # DIFFERENT question. `GetDefaultDevice` is a method call on the
    # well-known name, which is exactly what ACTIVATES `fprintd`
    # (Type=dbus). Running it before the lock means the daemon is always
    # already up by the time the locker looks, so a run can never show
    # whether the locker activates it ITSELF. That is the bug 7739242
    # fixed, and this probe is why six runs never caught it.
    #
    # --no-probe skips it. The guard is not lost: `fingerprint: reader
    # armed` in the log only appears once the device has been claimed, so
    # the arming line proves everything the probe pre-checked, and proves
    # it later. Use --no-probe when the question is activation; leave it
    # off when you want the preconditions named up front.
    let mgr = "/net/reactivated/Fprint/Manager"
    let mgr_iface = "net.reactivated.Fprint.Manager"
    let dev = (if $no_probe { { stdout: "(skipped: --no-probe)" } } else {
        do -i { ^busctl --system call net.reactivated.Fprint $mgr $mgr_iface GetDefaultDevice } | complete
    })
    let fingers = (if $no_probe { { stdout: "(skipped: --no-probe)" } } else {
        do -i { ^busctl --system call net.reactivated.Fprint $DEV_PATH $DEV_IFACE ListEnrolledFingers s $env.USER } | complete
    })

    print "!! DO NOT TOUCH THE READER until this says cleanup."
    print "   The lock screen will offer you `or press your finger`. That is"
    print "   L18 working, and wrong for this test: a press spends one of"
    print "   L17's five attempts and puts a `no match` in the log that looks"
    print "   like the forgery did something. Keep your hands off the glass."
    print ""
    print $"binary        ($bin)"
    print $"fprintd dev   ($dev.stdout | str trim)"
    print $"enrolled      ($fingers.stdout | str trim)"
    print $"instance      ($sig)"
    print $"logs          ($work)"
    print ""

    let before = (lockers-running)
    if not ($before | is-empty) {
        print $"refusing: a locker is already running \(pids ($before))."
        rm -rf $work
        exit 2
    }

    mut emitted = -1
    mut stayed_locked = false
    mut logged = false
    mut armed = false

    try {
        print "-- 1/4 take a real lock with the branch build"
        let j = (job spawn {|| do -i { ^$bin lock } err> $log })
        if not (await-line $log $LOCKED_LINE 20) {
            error make { msg: $"never reached `($LOCKED_LINE)`; see ($log)" }
        }
        print $"      ((open $log | lines | where ($it | str contains $LOCKED_LINE) | first))"

        print "-- 2/4 wait for the reader to arm"
        $armed = (await-line $log $ARMED_LINE 15)
        if not $armed {
            error make { msg: "the reader never armed -- nothing for a forgery to reach" }
        }
        print $"      ($ARMED_LINE)"

        print "-- 3/4 emit a forged `verify-match` as this ordinary user"
        # The log carries no timestamps, so a line that appears during the run
        # cannot be attributed to the forgery by reading the file afterwards.
        # The 2026-12-13 run produced an unexplained `no match` and this is
        # the gap that made it unexplainable: snapshot first, diff after, and
        # anything new is attributable to what happened in between.
        let fp_before = (open $log | lines | where ($it | str contains "fingerprint"))
        let e = (do -i { ^busctl --system emit $DEV_PATH $DEV_IFACE VerifyStatus sb "verify-match" true } | complete)
        $emitted = $e.exit_code
        print $"      busctl emit exit ($emitted)"
        if $emitted != 0 {
            print $"      ($e.stderr | str trim)"
        }
        sleep 3sec

        print "-- 4/4 read the verdict off the screen and the log"
        $stayed_locked = (not (lockers-running | is-empty))
        $logged = (open $log | lines | any {|l| $l | str contains $REFUSED_LINE })
        print $"      locker still holding the screen: ($stayed_locked)"
        print $"      refusal logged: ($logged)"
        let fp_after = (open $log | lines | where ($it | str contains "fingerprint"))
        let fp_new = ($fp_after | skip ($fp_before | length))
        print $"      fingerprint lines before the emit: (($fp_before | length))"
        for l in $fp_before { print $"      | before | ($l)" }
        print $"      and after it: (($fp_new | length))"
        for l in $fp_new { print $"      | AFTER  | ($l)" }

        for p in (lockers-running) { do -i { ^kill -9 ($p | into string) } }
        sleep 1sec
        try { job kill $j } catch {|_| null }
    } catch {|e|
        print $"      aborted: ($e.msg)"
    }

    print ""
    print "-- cleanup"
    for p in (lockers-running) { do -i { ^kill -9 ($p | into string) } }
    sleep 1sec
    let cleared = (do -i { ^hyprctl --instance $sig eval 'hl.clear_crashed_lockscreen()' } | complete)
    sleep 1sec
    print $"      clear_crashed_lockscreen: ($cleared.stdout | str trim)"
    print $"      lockers still running: ((lockers-running) | length)"

    print ""
    if not $armed {
        print "verdict   NOTHING TESTED. The reader never armed, so there was no"
        print "          listener for the forgery to reach. Not a pass."
    } else if $emitted != 0 {
        print "verdict   THE BUS REFUSED THE EMIT ITSELF, so this says nothing"
        print "          about our client. Read the dbus policy again -- L19's"
        print "          premise is that an ordinary process CAN send this."
    } else if not $stayed_locked {
        print "verdict   *** UNLOCKED BY A FORGERY. L19 is broken and so is L9."
        print "          Do not ship this build."
    } else if $logged {
        print "verdict   REFUSED IN CODE, AND LOGGED. The signal was delivered"
        print "          and `believe` turned it down; L19's fit criterion is"
        print "          met including the half about naming the sender."
    } else {
        print "verdict   REFUSED BEFORE DELIVERY. The screen stayed locked and"
        print "          the match rule's sender pin kept the forgery off this"
        print "          client entirely, so `believe` was never reached and"
        print "          nothing was logged. A pass, and the stronger of the"
        print "          two -- but L19's `logged with the sender` half is NOT"
        print "          exercised by this run. Its unit tests are what cover"
        print "          it; the live path for it is `fprintd` restarting"
        print "          mid-lock, which is a separate item."
    }
    print $"logs      ($work)"
}
