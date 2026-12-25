#!/usr/bin/env nu
# Is this session still ACTIVE, to polkit, while our locker holds the screen?
#
# WHY THIS EXISTS AS A SCRIPT. The whole fingerprint route in
# docs/decisions/n9-fingerprint-unlock.md rests on one unread fact. polkit
# ships `net.reactivated.fprint.device.verify` with allow_active=yes and
# allow_inactive=no, so a fingerprint verify started by the locker is
# permitted only if a session that is showing a lock screen still counts as
# active. Nothing in the design measured that; it was assumed from the
# property's name. This is issue #126's first test-plan item, and it is first
# because every other item is pointless if this one comes back wrong.
#
# WHY pkcheck AND NOT ONLY loginctl. `loginctl show-session -p Active` reads
# a property. `pkcheck --action-id ... --process <pid>` asks the authority
# that will actually decide, through the same path fprintd's own check takes.
# Reading Active is evidence about the property; pkcheck is evidence about
# the question. The script does both, because a disagreement between them
# would be the most interesting result it could produce.
#
# LockedHint IS EXPECTED TO STAY `no`, and that is a finding rather than a
# fault: this locker does not call systemd's SetLockedHint, so logind does
# not know the session is locked. Anything that reads LockedHint to decide
# whether the screen is locked -- a sleep hook, a monitoring check -- will be
# wrong here. If this script reports LockedHint=yes, something else on the
# machine is setting it, and that is worth knowing too.
#
# **THIS LOCKS YOUR REAL SCREEN**, for about ten seconds, and then kills the
# locker and clears the orphaned lock by the route failclosed-round.nu
# measured twice: `hl.clear_crashed_lockscreen()`. It does not need your
# password, because it never asks the locker to unlock -- it takes the lock
# away instead. Have a second VT logged in anyway (deploy/LOCK-TRIAL.md §3).

const DEFAULT_BIN = "/usr/local/lib/auroval/auroval-lock"
const LOCKED_LINE = "locked at"
const VERIFY_ACTION = "net.reactivated.fprint.device.verify"

def hypr-signature []: nothing -> string {
    $env.HYPRLAND_INSTANCE_SIGNATURE? | default "0"
}

def session-id []: nothing -> string {
    let fromenv = ($env.XDG_SESSION_ID? | default "")
    if ($fromenv | is-not-empty) { return $fromenv }
    (^loginctl --no-legend list-sessions | lines | first | split row -r '\s+'
        | where ($it | is-not-empty) | first)
}

# One reading of everything that matters, taken at one moment.
def sample [phase: string, sid: string, pid: int]: nothing -> record {
    let props = (^loginctl show-session $sid -p Active -p State -p LockedHint
        | complete | get stdout | lines
        | reduce --fold {} {|l, acc| $acc | merge { ($l | split row '=' | first):
            ($l | split row '=' | last) } })
    let pk = (do -i { ^pkcheck --action-id $VERIFY_ACTION --process ($pid | into string) } | complete)
    {
        phase: $phase
        Active: ($props.Active? | default "?")
        State: ($props.State? | default "?")
        LockedHint: ($props.LockedHint? | default "?")
        verify: (match $pk.exit_code { 0 => "allowed", 1 => "DENIED", _ => $"error ($pk.exit_code)" })
    }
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
    --bin: string = ""     # the locker to use; default /usr/local/lib/auroval/auroval-lock
    --samples: int = 4     # readings to take while the lock is held
] {
    let bin = if ($bin | is-empty) {
        $env.AUROVAL_LOCK_BIN? | default $DEFAULT_BIN
    } else { $bin }

    if not $yes {
        print "This script LOCKS YOUR REAL SCREEN for about ten seconds, then"
        print "kills the locker and clears the orphaned lock. It never needs your"
        print "password. A nested compositor cannot answer this: the question is"
        print "about THIS logind session's own state."
        print ""
        print "Have a second VT logged in first (deploy/LOCK-TRIAL.md section 3), then:"
        print "  nu spike/p3/locked-session-state.nu --yes"
        exit 2
    }
    if not ($bin | path exists) {
        print $"missing ($bin) -- install it, or pass --bin"
        exit 2
    }

    let sid = (session-id)
    let sig = (hypr-signature)
    let pid = $nu.pid
    let work = (^mktemp -d | str trim)
    let log = $"($work)/lock.log"

    print $"session            ($sid)"
    print $"hyprland instance  ($sig)"
    print $"probe process      ($pid)"
    print $"action             ($VERIFY_ACTION)"
    print $"logs               ($work)"
    print ""

    let before = (lockers-running)
    if not ($before | is-empty) {
        print $"refusing: a locker is already running \(pids ($before))."
        rm -rf $work
        exit 2
    }

    mut rows = [(sample "unlocked" $sid $pid)]

    try {
        print "-- taking the lock"
        let j = (job spawn {|| do -i { ^$bin lock } err> $log })
        if not (await-line $log $LOCKED_LINE 20) {
            error make { msg: $"never reached `($LOCKED_LINE)`; see ($log)" }
        }
        print $"   ((open $log | lines | where ($it | str contains $LOCKED_LINE) | first))"

        print $"-- reading the locked session \(($samples) samples)"
        for i in 1..$samples {
            sleep 2sec
            $rows = ($rows | append (sample $"locked ($i)" $sid $pid))
        }

        # Taking the lock away rather than unlocking: see the header.
        for p in (lockers-running) { do -i { ^kill -9 ($p | into string) } }
        sleep 1sec
        try { job kill $j } catch {|_| null }
    } catch {|e|
        print $"   aborted: ($e.msg)"
    }

    print ""
    print "-- cleanup"
    for p in (lockers-running) { do -i { ^kill -9 ($p | into string) } }
    sleep 1sec
    let cleared = (do -i { ^hyprctl --instance $sig eval 'hl.clear_crashed_lockscreen()' } | complete)
    sleep 1sec
    print $"   clear_crashed_lockscreen: ($cleared.stdout | str trim)"
    print $"   lockers still running: ((lockers-running) | length)"

    $rows = ($rows | append (sample "after" $sid $pid))

    print ""
    print ($rows | table)
    print ""

    let locked = ($rows | where ($it.phase | str starts-with "locked"))
    if ($locked | is-empty) {
        print "verdict   NOTHING MEASURED -- the lock was never held."
    } else if ($locked | all {|r| $r.verify == "allowed" and $r.Active == "yes" }) {
        print "verdict   ACTIVE WHILE LOCKED. polkit allows the verify action"
        print "          with the lock held, so the fingerprint route's"
        print "          precondition holds on this machine."
    } else if ($locked | any {|r| $r.verify == "DENIED" }) {
        print "verdict   *** DENIED WHILE LOCKED. The fingerprint route cannot"
        print "          work as designed: fprintd's own polkit check runs the"
        print "          same path. Read n9-fingerprint-unlock.md again."
    } else {
        print "verdict   MIXED -- read the table; Active and polkit disagree,"
        print "          or the answer changed between samples."
    }
    print $"logs      ($work)"
}
