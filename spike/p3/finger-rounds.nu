#!/usr/bin/env nu
# The lockout block of #126: what failed fingerprint scans cost, and what
# they must not cost.
#
# WHY THIS EXISTS. L15 says a fingerprint non-match must never reach
# `pam_faillock`, whose default `deny=3` would otherwise turn three
# clumsy presses into a ten-minute lockout of the password that is the
# only guaranteed way back in. L17 caps the scans at five and the window
# at 120 seconds. None of that can be read off the code: `auroval-lock`
# includes `system-auth`, which carries `pam_faillock` preauth/authfail/
# authsucc, so the tally is real and reachable -- it just must not be
# reachable from the reader. These rounds press the reader and then read
# the tally.
#
# IT NEEDS YOUR FINGER, and that is why it is split into rounds you run
# one at a time. You cannot read this terminal while your screen is
# locked, so each round has to be short enough to hold in your head, and
# ends by giving the screen back to you.
#
# WHAT COUNTS AS A NON-MATCH: any finger that is not the enrolled one.
# Only `right-index-finger` is enrolled, so a left thumb is a clean
# non-match. A deliberately bad press of the RIGHT finger (edge, too
# quick) is something else -- `verify-retry-scan` -- and round `e` is
# about exactly that difference.
#
# EVERY ROUND READS `faillock --user $USER` BEFORE AND AFTER, and prints
# both. The baseline on 2026-12-13 was empty, which makes the assertion
# sharp: any row at all is a row too many.

const LOCKED_LINE = "locked at"
const ARMED_LINE = "fingerprint: reader armed"
const NOMATCH_LINE = "fingerprint: no match"
const CAP_LINE = "non-matches; window closed"
const EXPIRED_LINE = "fingerprint: window expired"
const FP_UNLOCK_LINE = "fingerprint: match; unlocking"
const PW_UNLOCK_LINE = "authenticated; unlocking"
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

def await-gone [secs: int]: nothing -> bool {
    for _ in 1..($secs * 4) {
        if ((lockers-running) | is-empty) { return true }
        sleep 250ms
    }
    false
}

def count-line [log: string, needle: string]: nothing -> int {
    if not ($log | path exists) { return 0 }
    open $log | lines | where ($it | str contains $needle) | length
}

# See idle-window-round.nu for why a short-lived `busctl` Claim is a
# read and not a take: `fprintd` drops the claim when the connection
# closes.
def claim-probe []: nothing -> string {
    let r = (do -i { ^busctl --system call net.reactivated.Fprint $DEV_PATH $DEV_IFACE Claim s "" } | complete)
    if $r.exit_code == 0 { return "free" }
    let msg = ($r.stderr | str trim)
    if ($msg | str contains "AlreadyInUse") or ($msg | str contains "already claimed") { return "held" }
    $"error: ($msg)"
}

# grim captures `ext-session-lock-v1` surfaces (verified 2026-12-17), so
# the notice can be PHOTOGRAPHED rather than recalled. The log says what
# the code put on the screen; only the frame says it was drawn.
def shoot [dir: string, name: string]: nothing -> string {
    if ($dir | is-empty) { return "(no --shots)" }
    mkdir $dir
    let path = $"($dir)/($name).png"
    let r = (do -i { ^grim $path } | complete)
    if $r.exit_code != 0 { return $"failed: ($r.stderr | str trim)" }
    $"($path)"
}

const ROUNDS = {
    a: "THREE non-matches, then your PASSWORD.
       Press a finger that is NOT your right index three times, waiting
       for the screen to say `no match` each time. Then type your
       password and unlock. (L15: the tally must not move.)"
    b: "FIVE non-matches, then wait, then your PASSWORD.
       Press the wrong finger five times. The screen will say
       `fingerprint off -- type your password, or press a key`. Then
       TOUCH NOTHING for two minutes while this reads the claim -- not
       even a key, which would rearm it. After it, type your password.
       It must unlock at once, with no ten-minute wait."
    c: "FOUR non-matches, then the RIGHT finger.
       Wrong finger four times, then your right index. Four is one short
       of the cap, so it must still unlock."
    d: "FIVE non-matches, then ONE KEY, then the RIGHT finger.
       Wrong finger five times until the screen says fingerprint is off.
       Then press any key once -- that is the only thing allowed to
       rearm it -- and when the screen invites you again, press your
       right index. It must unlock."
    e: "TEN BAD presses of the RIGHT finger, then a GOOD one.
       Edge of the finger, too quick, half on the glass: you want
       `press again` on screen, not `no match`. Ten of those, then one
       proper press. Bad presses must not spend the cap of five."
    f: "TWO WRONG PASSWORDS, then the RIGHT finger.
       Type a wrong password twice, then unlock with your right index.
       Afterwards the tally must show TWO rows -- yours, from the
       passwords -- and the fingerprint must have neither added to them
       nor cleared them. NOTE: two is one short of `deny=3`. Typing your
       password correctly once anywhere clears it again, which round `a`
       or `b` will do for you."
}

def main [
    round?: string         # a b c d e f
    --yes                  # required: this locks the screen you are reading this on
    --bin: string          # required: a build that CONTAINS the fingerprint code
    --patience: int = 300  # seconds to wait for you to finish the round
    --shots: string = ""   # directory for grim frames of the lock screen
] {
    if ($round == null) or not ($round in ($ROUNDS | columns)) or not $yes or ($bin | is-empty) {
        print "Rounds, run ONE at a time. Each locks your real screen and gives"
        print "it back when you unlock it yourself.\n"
        for r in ($ROUNDS | columns) {
            print $"  ($r):  ($ROUNDS | get $r)\n"
        }
        print "  nu spike/p3/finger-rounds.nu a --yes --bin target/release/auroval-lock"
        exit 2
    }

    let has_feature = (do -i { ^strings -a $bin } | complete | get stdout
        | str contains $PROOF_OF_FEATURE)
    if not $has_feature {
        print $"refusing: ($bin) does not contain the fingerprint code."
        print "  The reader would never arm, so every press below would be a"
        print "  press on a screen that is not listening -- and the tally"
        print "  would be unchanged for the wrong reason."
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
    let fl_before = (do -i { ^faillock --user $env.USER } | complete | get stdout)
    let rows_before = ($fl_before | lines | skip 1 | where ($it | str trim | is-not-empty) | length)

    print $"-- round ($round)"
    print ($ROUNDS | get $round)
    print ""
    print $"binary        ($bin)"
    print $"instance      ($sig)"
    print $"faillock rows ($rows_before) before"
    print $"logs          ($work)"
    print ""
    # Counted, and long enough to read the round text above it. The real
    # guard is that this script is started only in the turn AFTER the
    # maintainer has answered the instructions -- on 2026-12-19 it was
    # not, and five silent seconds later he was pressing a finger he had
    # not been told to press. A countdown he can watch is the last line
    # of defence, not the first.
    for i in 1..15 {
        print -n $"\r  locking in ((16 - $i)) s  -- ctrl-c to stop     "
        sleep 1sec
    }
    print ""

    mut armed = false
    mut claim_after_cap = ""
    mut rearmed_after_cap = false
    mut finished = false
    mut frames = []

    try {
        let j = (job spawn {|| do -i { ^$bin lock } err> $log })
        if not (await-line $log $LOCKED_LINE 20) {
            error make { msg: $"never reached `($LOCKED_LINE)`; see ($log)" }
        }
        $armed = (await-line $log $ARMED_LINE 20)
        if not $armed {
            error make { msg: $"the reader never armed; a press would prove nothing. See ($log)" }
        }

        $frames = ($frames | append { name: "0-armed", at: (shoot $shots "0-armed") })
        if ($shots | is-not-empty) {
            # The first non-match is the notice under test for L16. Waiting
            # for the LOG line and then shooting means the frame is taken
            # while that notice is up, not before his finger lands.
            if (await-line $log $NOMATCH_LINE $patience) {
                $frames = ($frames | append { name: "1-no-match", at: (shoot $shots "1-no-match") })
            }
        }

        if $round == "b" {
            # The two-minute watch has to happen while the screen is still
            # locked, so it goes before the password, not after it.
            if (await-line $log $CAP_LINE ($patience)) {
                let armed_at_cap = (count-line $log $ARMED_LINE)
                sleep 2min
                $claim_after_cap = (claim-probe)
                $rearmed_after_cap = ((count-line $log $ARMED_LINE) > $armed_at_cap)
            }
        }

        if $round == "d" {
            if (await-line $log $CAP_LINE ($patience)) {
                let armed_at_cap = (count-line $log $ARMED_LINE)
                # His key press must produce a SECOND arming.
                $rearmed_after_cap = (await-line-count $log $ARMED_LINE ($armed_at_cap + 1) $patience)
            }
        }

        $finished = (await-gone $patience)
    } catch {|e|
        print $"-- aborted: ($e.msg)"
    }

    print "-- cleanup"
    let pids = (lockers-running)
    if not ($pids | is-empty) {
        print $"      you did not finish the round; taking the lock away \(pids ($pids))"
        ^kill -9 ($pids | first | into string)
        sleep 1sec
        let c = (do -i { ^hyprctl --instance $sig eval "hl.clear_crashed_lockscreen()" } | complete)
        print $"      clear_crashed_lockscreen: ($c.stdout | str trim)"
    }

    let fl_after = (do -i { ^faillock --user $env.USER } | complete | get stdout)
    let rows_after = ($fl_after | lines | skip 1 | where ($it | str trim | is-not-empty) | length)

    print ""
    print "-- what the log says"
    print $"      no-match lines      ((count-line $log $NOMATCH_LINE))"
    print $"      cap reached         ((count-line $log $CAP_LINE) > 0)"
    print $"      window expired      ((count-line $log $EXPIRED_LINE) > 0)"
    print $"      armings             ((count-line $log $ARMED_LINE))"
    print $"      unlocked by finger  ((count-line $log $FP_UNLOCK_LINE) > 0)"
    print $"      unlocked by password ((count-line $log $PW_UNLOCK_LINE) > 0)"
    print $"      faillock rows       ($rows_before) -> ($rows_after)"
    if $round == "b" {
        print $"      claim 2 min after the cap: ($claim_after_cap)"
        print $"      rearmed itself in those 2 min: ($rearmed_after_cap)"
    }
    if $round == "d" {
        print $"      rearmed after a key press: ($rearmed_after_cap)"
    }
    print ""
    print "-- what was PUT on the screen, in order"
    if ($log | path exists) {
        open $log | lines | where ($it | str contains "screen:") | each {|l| print $"      ($l)" }
    }

    print ""
    print "-- the fingerprint lines, in order"
    if ($log | path exists) {
        open $log | lines | where ($it | str contains "fingerprint") | each {|l| print $"      ($l)" }
    }
    print ""
    print $"logs      ($work)"
    print ""
    print "Read the verdict against the round's own wording above."
    if ($frames | is-empty) or ($shots | is-empty) {
        print ""
        print "NOT READ: whether those notices were DRAWN. Rerun with --shots"
        print "<dir> rather than asking a person to remember a locked screen."
    } else {
        print ""
        print "-- frames"
        for f in $frames { print $"      ($f.name)  ($f.at)" }
        print "      LOOK at them: the log above says what was put on the"
        print "      screen, and only a frame says it was drawn."
    }
}

# nushell has no `await` on a count, and round `d` needs one: the key
# press must produce an arming that was not there before.
def await-line-count [log: string, needle: string, want: int, secs: int]: nothing -> bool {
    for _ in 1..($secs * 4) {
        if (count-line $log $needle) >= $want { return true }
        sleep 250ms
    }
    false
}
