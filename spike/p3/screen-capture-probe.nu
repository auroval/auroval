#!/usr/bin/env nu
# Can `grim` photograph the lock screen?
#
# WHY THIS EXISTS. Several items on #126 are about what the screen SAYS:
# L16's "says the reader is unavailable", L17's cap notice, L18's
# "fingerprint off -- press a key to listen again". Up to now the only
# witness for those was the maintainer, sitting in front of his own
# locked screen. On 2026-12-14 that failed exactly as it had to: the
# 120-second run told him to keep his hands off the machine for eight
# minutes and then asked him what the screen had said two minutes in. He
# had walked away, which is what anyone would do.
#
# So the notice is now also written to the log, `auroval-lock: screen:
# ...`. That is what the code PUT on the screen, which is most of the
# way there -- but not the whole way, because a notice that is set and
# never drawn, or drawn off the edge of a 1440p panel, logs identically.
# A photograph closes that gap.
#
# `ext-session-lock-v1` surfaces are ordinary surfaces to
# `wlr-screencopy`, so `grim` should capture them. SHOULD. This probe
# locks for about twelve seconds, takes two frames, and leaves them for
# a human or a model to look at. It needs no finger and no password; the
# lock is taken away by kill -9 plus clear_crashed_lockscreen.

const LOCKED_LINE = "locked at"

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

def shoot [path: string]: nothing -> string {
    let r = (do -i { ^grim $path } | complete)
    if $r.exit_code != 0 { return $"failed: ($r.stderr | str trim)" }
    if not ($path | path exists) { return "failed: no file" }
    $"ok, ((ls $path | get size.0))"
}

def main [
    --yes                  # required: this locks the screen you are reading this on
    --bin: string          # required: the locker to run
    --out: string = "/tmp/auroval-screenshots"
] {
    if not $yes or ($bin | is-empty) {
        print "Locks your real screen for about twelve seconds, photographs it"
        print "twice, and unlocks itself. No finger, no password, nothing for"
        print "you to do -- and nothing for you to watch, which is the point."
        print ""
        print "  nu spike/p3/screen-capture-probe.nu --yes --bin target/release/auroval-lock"
        exit 2
    }

    let before = (lockers-running)
    if not ($before | is-empty) {
        print $"refusing: a locker is already running \(pids ($before))."
        exit 2
    }

    mkdir $out
    let sig = (hypr-signature)
    let work = (^mktemp -d | str trim)
    let log = $"($work)/lock.log"

    # The control: the desktop, before anything is locked. If this frame
    # and the locked ones are the same picture, `grim` is photographing
    # something other than what is in front of the user.
    print $"-- 1/4 photograph the UNLOCKED desktop \(the control)"
    print $"      ((shoot $"($out)/0-unlocked.png"))"

    print "-- 2/4 lock"
    let j = (job spawn {|| do -i { ^$bin lock } err> $log })
    if not (await-line $log $LOCKED_LINE 20) {
        print $"      never reached `($LOCKED_LINE)`; see ($log)"
    } else {
        print $"      ((open $log | lines | where ($it | str contains $LOCKED_LINE) | first))"
    }

    print "-- 3/4 photograph the LOCKED screen, twice"
    sleep 2sec
    print $"      early: ((shoot $"($out)/1-locked-early.png"))"
    sleep 5sec
    print $"      later: ((shoot $"($out)/2-locked-later.png"))"

    print "-- 4/4 cleanup"
    let pids = (lockers-running)
    if not ($pids | is-empty) {
        ^kill -9 ($pids | first | into string)
        sleep 1sec
        let c = (do -i { ^hyprctl --instance $sig eval "hl.clear_crashed_lockscreen()" } | complete)
        print $"      clear_crashed_lockscreen: ($c.stdout | str trim)"
    }
    print $"      lockers still running: ((lockers-running) | length)"

    print ""
    print "-- what the locker said it put on screen"
    if ($log | path exists) {
        let screen_lines = (open $log | lines | where ($it | str contains "screen:"))
        if ($screen_lines | is-empty) {
            print "      (none -- either nothing was noticed, or this build predates"
            print "       the `screen:` logging)"
        } else {
            $screen_lines | each {|l| print $"      ($l)" }
        }
    }

    print ""
    print "Now LOOK at the three files. The question this probe answers is"
    print "only whether the locked frames differ from the control and show"
    print "the lock screen; nothing here decides it for you."
    ls $out | select name size | print
    print $"logs      ($work)"
}
