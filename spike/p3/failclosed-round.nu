#!/usr/bin/env nu
# Does Hyprland keep an `ext-session-lock-v1` lock held when the locker that
# took it is SIGKILLed?
#
# WHY THIS EXISTS AS A SCRIPT. The answer is the premise under L11, under C25
# in docs/prd/lock.md, and under the whole exit-3 argument in
# `~/.local/bin/auroval-idle-lock.sh` -- *"the compositor keeps a dead
# client's lock anyway"*. It was asserted from the protocol text and from one
# nested run on 2026-11-10 (see failure-round.nu's header, which says a second
# locker cannot take over) long before anybody watched it happen on a real
# session. It was measured on the real session on 2026-12-11. A premise that
# load-bearing should not need a person to remember how it was checked, so
# this is the check, repeatable.
#
# WHAT MAKES IT DIFFERENT FROM failure-round.nu. That script runs against a
# NESTED compositor on purpose, and its own header explains why an absolute
# figure from a nested compositor measures the nesting. This one has the
# opposite requirement: a nested Hyprland is not evidence about the session
# you are sitting in, because the thing being tested is the compositor's own
# bookkeeping. **So this script locks your real screen.** That is why it
# refuses to run without `--yes`.
#
# THE WAY OUT, BEFORE YOU START. A locker killed while it holds the lock
# leaves Hyprland drawing its own "the lockscreen app died" page. The way out
# is `hyprctl --instance 0 eval 'hl.clear_crashed_lockscreen()'`, and this
# script runs it for you in every exit path -- but run it once from a second
# VT yourself first, as deploy/LOCK-TRIAL.md §3 says, because a script that
# has not run yet is not a recovery plan.
#
# THE RESULT DEPENDS ON A COMPOSITOR OPTION, which is the thing the first
# version of this measurement did not know. `misc:allow_session_lock_restore`
# false -- the default -- means a second locker is refused and the orphaned
# lock stands: fail-closed. True means a second locker may ADOPT the orphaned
# lock, so taking a fresh lock is correct behaviour rather than a leak. The
# script reads the option and states which answer it is expecting, so that a
# machine with it on reads as a different configuration rather than as a
# failure.

const DEFAULT_BIN = "/usr/local/lib/auroval/auroval-lock"

# This script reads the locker's own `locked at` line to know the lock was
# really taken rather than merely requested, which is a coupling to an
# `eprintln!` in crates/lock/src/lock.rs. The comment there names this file.
const LOCKED_LINE = "locked at"

# This session's own compositor, by signature rather than by index.
#
# failure-round.nu reads `hyprctl instances` and parses an index out of it,
# because the compositor it wants is a NESTED one it just started and the
# environment says nothing about it. Here the compositor is the one this
# shell is running inside, which names itself -- and `--instance <n>` is an
# ordering that is not ours, so an index would be a guess at the very moment
# a wrong guess means clearing somebody else's lock. Both forms are accepted
# by `hyprctl`; this one cannot be wrong.
def hypr-signature []: nothing -> string {
    $env.HYPRLAND_INSTANCE_SIGNATURE? | default "0"
}

def clear-lock [sig: string]: nothing -> string {
    let r = (do -i { ^hyprctl --instance $sig eval 'hl.clear_crashed_lockscreen()' } | complete)
    sleep 1sec
    ($r.stdout | str trim)
}

def lockers-running []: nothing -> list<int> {
    ps | where name in ["auroval-lock" "hyprlock"] | get pid
}

# Wait for a line to appear in a log a running process is still writing to.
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
    --yes                     # required: this locks the screen you are reading this on
    --bin: string = ""        # the locker to test; default /usr/local/lib/auroval/auroval-lock
] {
    let bin = if ($bin | is-empty) {
        $env.AUROVAL_LOCK_BIN? | default $DEFAULT_BIN
    } else { $bin }

    if not $yes {
        print "This script LOCKS YOUR REAL SCREEN and then kills the locker,"
        print "leaving Hyprland on its `the lockscreen app died` page until the"
        print "script clears it. A nested compositor cannot answer this question:"
        print "the thing being measured is the compositor's own bookkeeping."
        print ""
        print "Have a second VT logged in first (deploy/LOCK-TRIAL.md §3), then:"
        print "  nu spike/p3/failclosed-round.nu --yes"
        exit 2
    }
    if not ($bin | path exists) {
        print $"missing ($bin) -- install it, or pass --bin"
        exit 2
    }

    # The option that decides which answer is the right one.
    let opt = (do -i { ^hyprctl getoption misc:allow_session_lock_restore } | complete)
    let restore = ($opt.stdout | lines | where ($it | str starts-with "bool:")
        | each {|l| ($l | str replace "bool:" "" | str trim) == "true" }
        | append false | first)
    let expect = if $restore { "FAIL-OPEN (adoption allowed)" } else { "FAIL-CLOSED" }

    let sig = (hypr-signature)
    let work = (^mktemp -d | str trim)
    let run1 = $"($work)/run1.log"
    let run2 = $"($work)/run2.log"

    print $"binary                           ($bin)"
    print $"hyprland instance                ($sig)"
    print $"misc:allow_session_lock_restore  ($restore)"
    print $"expecting                        ($expect)"
    print $"logs                             ($work)"
    print ""

    let before = (lockers-running)
    if not ($before | is-empty) {
        print $"refusing: a locker is already running \(pids ($before))."
        print "This measurement needs to be the only one holding a lock."
        rm -rf $work
        exit 2
    }

    mut verdict = "INCONCLUSIVE"
    mut detail = ""

    # Everything from here is wrapped, so that a failure halfway through
    # still reaches the clear-lock at the bottom. A script that can strand
    # the screen it locked is not a safe thing to keep in the repository.
    try {
        print "-- 1/3 take a real lock"
        let j1 = (job spawn {|| do -i { ^$bin lock } err> $run1 })
        if not (await-line $run1 $LOCKED_LINE 20) {
            $detail = $"never reached `($LOCKED_LINE)`; see ($run1)"
            error make { msg: $detail }
        }
        print $"      ((open $run1 | lines | where ($it | str contains $LOCKED_LINE) | first))"

        print "-- 2/3 SIGKILL the locker"
        let pids = (lockers-running)
        if ($pids | is-empty) {
            $detail = "the locker vanished before it could be killed"
            error make { msg: $detail }
        }
        ^kill -9 ($pids | first | into string)
        sleep 1sec
        # Reaping the spawned job is housekeeping, not part of the
        # measurement: the job normally dies WITH the SIGKILL above, and
        # `job kill` on a job that has already gone raises `Job 1 not found`.
        # On 2026-12-12 that error aborted the run inside the try block before
        # it reached the probe -- the one step the whole script exists for. So
        # it is swallowed here on purpose.
        try { job kill $j1 } catch {|_| null }
        print $"      pid ($pids | first) killed; lockers now: ((lockers-running) | length)"

        print "-- 3/3 probe: ask the compositor for a second lock"
        # `timeout`, because a probe that is GRANTED a lock holds the screen
        # until something ends it -- and on that branch the measurement has
        # already failed, which is the worst moment to need a second VT.
        let p = (do -i { ^timeout 20 $bin lock } | complete)
        $p.stderr | save -f $run2
        let rc = $p.exit_code
        print $"      probe exit ($rc)"
        for l in (open $run2 | lines | where ($it =~ 'finished|locked at|declined|another client')) {
            print $"      ($l)"
        }

        # Exit 3 is `Outcome::Declined`: the compositor sent `finished` and
        # nothing was locked. That is the fail-closed answer -- the orphaned
        # lock is still standing, so there was nothing for the probe to take.
        $verdict = if $rc == 3 {
            "FAIL-CLOSED"
        } else if (open $run2 | lines | any {|l| $l | str contains $LOCKED_LINE }) {
            "FAIL-OPEN"
        } else {
            $"INCONCLUSIVE (exit ($rc))"
        }
    } catch {|e|
        print $"      aborted: ($e.msg)"
    }

    print ""
    print "-- cleanup"
    for p in (lockers-running) { do -i { ^kill -9 ($p | into string) } }
    sleep 1sec
    print $"      clear_crashed_lockscreen: ((clear-lock $sig))"
    print $"      lockers still running: ((lockers-running) | length)"

    print ""
    print $"verdict   ($verdict)"
    print $"expected  ($expect)"
    if $verdict == "FAIL-CLOSED" and not $restore {
        print "          The compositor still held the dead client's lock. L11's"
        print "          premise holds, and so does C25's reading of exit 3."
    } else if $verdict == "FAIL-OPEN" and $restore {
        print "          Adoption is enabled, so this is the configured behaviour"
        print "          and not a leak -- but C25's exit-3 argument does not"
        print "          apply on this machine, because a second locker CAN take"
        print "          over. Read C25 again before trusting it here."
    } else if $verdict == "FAIL-OPEN" {
        print "          *** The lock was released when its client died, with"
        print "          adoption OFF. That contradicts L11 and every argument"
        print "          built on it. Do not treat a crash as still-locked."
    }
    print $"logs      ($work)"
}
