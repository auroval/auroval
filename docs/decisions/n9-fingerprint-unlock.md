# N9 — how does a fingerprint reach `auroval-lock`?

Status: **decided and implemented in code — option A, `fprintd` over D-Bus,
beside the PAM path and never on the PAM stack.** Written 2026-12-10, the day
the reader arrived; taken by the maintainer and built 2026-12-11.
**"Implemented in code" is the honest limit of that claim**: the window, the
cap, the sender check and the two routes are written and unit-tested, and
nothing in this feature has yet met a finger. Everything that needs the
hardware, a suspend, or an adversarial sender is on the test plan and none of
it is ticked. Issue
[#126](https://github.com/auroval/auroval/issues/126) is the request and
carries the test plan; [#67](https://github.com/auroval/auroval/issues/67) is
the parent.

**This question reverses a WON'T**, which is why it is a document rather than a
commit. [`lock.md`](../prd/lock.md) §"WON'T (v1)" names *"fingerprint or
smartcard"* in a list whose other entries are refusals on principle — an
emergency bypass, a faillock reset, anything that spawns a process. Fingerprint
is in that list for a different reason: there was no reader. One arrived on
2026-12-10 and works, so the only honest thing to do with the line is to say
which half of it moved and why the rest of the list has not.

What is **not** reversed: the reader is a *second* route to an unlock, not a
replacement for the first. Every requirement in lock.md's
§"Failing towards still locked, still unlockable" applies to it unchanged, and
L16 below is written so that the reader going missing is one of those failures
rather than a special case.

## What is true on the machine, 2026-12-10

Measured here, as the user, unless marked otherwise.

- **The hardware.** A DigitalPersona U.are.U 4500, USB `05ba:000a`, on
  `libfprint` 1.94.100 via the `uru4000` driver, with `fprintd` 1.94.5-2.1.
  The right index finger is enrolled and `fprintd-verify` matches reliably —
  established in the `pc-setup` session, not here.
- **`fprintd` needs nothing enabled.** `systemctl is-active fprintd` said
  `inactive`; a bare `busctl --system introspect` of
  `/net/reactivated/Fprint/Manager` answered anyway, because the unit is
  `Type=dbus` with `BusName=net.reactivated.Fprint`. It is activated by the
  first call and stops again when idle. There is no unit for a deployment step
  to enable and no daemon for the locker to start.
- **The device, as the bus describes it.**
  `Manager.GetDefaultDevice` → `/net/reactivated/Fprint/Device/0`, name
  *"Digital Persona U.are.U 4000/4000B/4500"*, `scan-type = "press"`,
  `num-enroll-stages = 6`, with `finger-needed` and `finger-present` as
  change-emitting properties. `press` matters: a press reader produces one
  attempt per press, so "the reader rescanning" is really *the client calling
  `VerifyStart` again*, which is a decision this code makes rather than
  something the hardware does on its own.
- **The API is small.** `Claim(s username)`, `VerifyStart(s finger)`,
  `VerifyStop()`, `Release()`, `ListEnrolledFingers(s) -> as`; and two signals,
  `VerifyStatus(s result, b done)` and `VerifyFingerSelected(s)`. That is the
  whole of what a locker needs.
- **`libfprint` directly is not an option, and a file mode is what says so.**
  `fprintd.service` carries `StateDirectory=fprint` with
  `StateDirectoryMode=0700`, and
  `ls /var/lib/fprint/dirk/uru4000/0/` as `dirk` answers
  `Permission denied`. The enrolled template is not readable by the process
  that would match against it. So `fprintd` is not a convenience layer that
  could be cut out in the name of owning our own code the way
  [`pam.rs`](../../crates/lock/src/pam.rs) and `crates/greetd-proto` are — it
  is the only path to the print, and the alternative is a root-owned daemon of
  our own, which is a worse version of the one that ships.
- **Polkit: verifying needs an *active* session.**
  `/usr/share/polkit-1/actions/net.reactivated.fprint.device.policy` gives
  `net.reactivated.fprint.device.verify` as `allow_any=no`,
  `allow_inactive=no`, **`allow_active=yes`**. No prompt, no agent, nothing for
  a locked screen to fail to show — *provided the session counts as active
  while it is locked*. **Read while locked on 2026-12-13, and it holds — but
  one of the two reasons given here for expecting it was wrong.** This said
  *"locking sets logind's `LockedHint`"*. It does not: **this** locker never
  calls `SetLockedHint`, so logind does not learn the screen is locked, and
  `LockedHint` read `no` throughout. What carries the result is the other
  half, that the lock does not hand the seat to anybody else —
  `Active=yes`, `State=active` with the lock held, four samples over eight
  seconds, and `pkcheck --action-id net.reactivated.fprint.device.verify`
  answering **allowed** in every one of them. That last part is the evidence
  that matters: `Active` is a property, while `pkcheck` asks the authority
  that will actually decide, down the same path `fprintd`'s own check takes.
  The harness is [`spike/p3/locked-session-state.nu`](../../spike/p3/locked-session-state.nu)
  and the numbers are in [`spike/p3/RESULTS.md`](../../spike/p3/RESULTS.md).

  **`LockedHint` staying `no` is a loose end of its own**, outside this
  decision: anything on the machine that reads it to find out whether the
  screen is locked — a sleep hook, a monitoring check, `loginctl` itself — is
  wrong about this locker. It is a system-side item, and L11's own wording
  says nothing about it. `setusername` is `auth_admin_keep`, so
  claiming the device for *another* user would need an admin prompt — which is
  L3 enforced by someone else's policy file, for free.
- **D-Bus policy: only root may own the name; anyone may send to it.**
  `/usr/share/dbus-1/system.d/net.reactivated.Fprint.conf` allows
  `own` to `user="root"` and `send_destination` to `context="default"`. The
  second half has a consequence that is the sharpest thing in this document —
  see §"The signal is spoofable".
- **`pam_fprintd.so` is installed** at `/usr/lib/security/pam_fprintd.so`,
  shipped by `fprintd`. No PAM stack on this machine points at it.
- **`/etc/pam.d/system-auth`, the `auth` block, because option B turns on its
  exact order:**

  ```
  auth required                   pam_faillock.so  preauth
  -auth [success=2 default=ignore] pam_systemd_home.so
  auth [success=1 default=bad]    pam_unix.so      try_first_pass nullok
  auth [default=die]              pam_faillock.so  authfail
  auth optional                   pam_permit.so
  auth required                   pam_env.so
  auth required                   pam_faillock.so  authsucc
  ```

  `/etc/security/faillock.conf` is still entirely commented out, so the
  defaults still apply: three failures, ten minutes. C19 unchanged.

## The collision, which is the whole question

Three sentences that cannot all stay as they are.

1. **L10 forbids retrying.** *"Never submit an authentication attempt the user
   did not ask for, and never retry one automatically."* Every password
   submission is a deliberate Enter, and `Auth::InFlight` drops keys while one
   is in flight so that a held Return cannot become two attempts.
2. **Fingerprint authentication is retry-shaped.** A press reader answers
   `verify-retry-scan`, `verify-finger-not-centered`,
   `verify-remove-and-retry` as often as it answers `verify-no-match`, and the
   usable product is a window that keeps listening. Each listen is an attempt
   nobody pressed a key for.
3. **`/etc/pam.d/auroval-lock` inherits faillock at its defaults.** Three bad
   attempts and the owner is shut out of a running session for ten minutes.

The PAM file's own comment already names which of these is load-bearing:

> faillock is INHERITED at its defaults … It is left alone on purpose: the trap
> is sprung by a locker that RETRIES, not by the policy. auroval-lock's L10
> forbids retrying … If that ever stops being true, tune it here rather than in
> the system stack.

So the question is not *"does fingerprint retry"* — it does, and no design
makes it stop. The question is **whether its retries reach `pam_faillock`**.
That is what separates the two options, and it is why the answer is not
"tune faillock": tuning is what you do once the attempts are already arriving.

## Option A — `fprintd` over D-Bus, beside the PAM path

A second authentication route in the locker's own process, structurally
parallel to the existing one. The shape follows the PAM worker exactly, because
that shape has already been tested against L7: a thread owns the blocking
thing, the render loop learns about it with `try_recv`, and nothing on the draw
path can be held up by it.

```
            ┌─ worker thread ── pam_authenticate ───────────┐
 press_key ─┤                                               ├─ mpsc ─ poll_auth ─ release()
            └─ worker thread ── fprintd: Claim, VerifyStart ┘
                                VerifyStatus, VerifyStop, Release
```

One window per arming: `VerifyStart`, then a `VerifyStatus` carries
`(result, done)`. `done = true` ends that window — on `verify-match` the locker
unlocks, on `verify-no-match` it counts one against its own cap. `done = false`
is the reader saying *that press was not usable*; the window is still open and
nothing has been decided. The two are not the same event and must not share a
counter.

- **For.** `pam_faillock` never sees a scan, because no scan goes near PAM. The
  ten-minute trap stays unsprung without touching the policy, without
  abandoning `include system-auth`, and without a `pc-setup` change at all —
  the system half of this feature is *nothing*, which given that the system
  half is where a mistake locks somebody out is the strongest thing on this
  list.
- **For.** The password field keeps working while the reader is listening,
  because they are two independent conversations on two threads. That is
  lock.md's inversion restated: the appearance may fail, the lock may not lift,
  the unlock path must survive — and here *both* unlock paths survive each
  other.
- **For.** The screen can say what the reader is doing. `finger-present`,
  `VerifyFingerSelected` and the `verify-*` results are specific, so
  *"try again, centre your finger"* is reachable, and a fingerprint failure is
  distinguishable from a password denial (L18).
- **For.** The retry policy is ours and is therefore boundable and testable, in
  the same way `may_submit` is a free function with a thousand-Return test
  attached.
- **Against.** It is a second authentication route written here rather than
  inherited, in a crate whose own PRD says the greeter's structural safety
  *"has to be refused here on discipline instead, and that is a real loss of
  safety"* (C20). This makes that loss larger. The mitigation is that the route
  is narrow: it accepts exactly one message, from exactly one sender, and the
  only thing it can do is call the function PAM success already calls.
- **Against.** It needs a D-Bus client in the dependency list, which is the
  first dependency this crate takes that it could not transcribe from a header
  (§"Sub-questions").
- **Against.** It trusts `fprintd`'s answer rather than PAM's. A root daemon
  either way, but the trust boundary moves from a library in our address space
  to a message on a shared bus — see §"The signal is spoofable", which is the
  whole of what that costs.

## Option B — `pam_fprintd` on the stack, and faillock tuned for this service

The PAM file already names itself as the place to tune faillock, so this is the
option the system side was written to allow. It is still wrong, and the reasons
are structural rather than matters of taste.

**B1. The placement fights `faillock`'s own two halves.** `auroval-lock` is one
line, `auth include system-auth`, and `pam_faillock preauth` / `authsucc` live
*inside* that include. A `pam_fprintd` line can only go before it:

- With `[success=done]`, a fingerprint unlock returns before `authsucc` runs.
  `authsucc` is what **clears** the tally. So a fingerprint unlock after two
  password typos leaves two failures standing, and the third typo — whenever it
  comes, days later — locks the account. A convenience that quietly stops the
  counter from ever being cleared is the worst possible interaction with a
  ten-minute lockout.
- With anything that falls through, a failed scan reaches `pam_unix` with no
  authtok, fails, and hits `[default=die] pam_faillock.so authfail`. **A bad
  press costs one of three.** That is precisely the automatic attempt L10
  exists to prevent, arriving by the route the PAM comment predicted.

Neither is tunable. They are consequences of where the only available line can
go.

**B2. Tuning faillock for this service means giving up the include.** `deny=`
and `unlock_time=` are per-line arguments, so a lock-screen-specific policy
means `auroval-lock` stops including the system stack and carries a hand-written
copy of it with its own faillock arguments. That is the arrangement the PAM
comment refuses in its second paragraph — *"this includes the system stack
rather than having opinions of its own"* — and it is C21's two-owners argument
one level down. The alternative, relaxing `deny` globally, weakens brute-force
protection on the password path, which is the route that actually guards the
account.

**B3. And the one that decides it: `pam_authenticate` blocks, and the locker
has one of them.** `pam_fprintd` waits for a finger *inside* the call. The
locker's design — tested, and the reason L7 passed — is one PAM call on one
worker thread with `Auth::InFlight` dropping every keystroke until it answers.
So arming the reader under option B would **disable the password field for as
long as the reader is listening**, and there is no way to cut it short: no
second handle, no cancel, no timeout of ours. A lock screen that stops
accepting a password because it is waiting for a finger is the exact failure
lock.md inverts its whole requirement set to prevent. Option A does not have
this problem because the two conversations never share a thread or a state.

**What B would have bought, stated so the trade is visible.** Zero code here,
and it is the arrangement C20 promises for everything else: *"Cloud identity,
if it ever works for login (Q7), arrives here through PAM and needs no code."*
**Fingerprint is the first case where that promise does not hold**, and it is
worth recording as a correction rather than an exception, because the sentence
is in both PRDs. It does not hold for the narrow reason that this factor is
*interactive and open-ended* — it needs a cancel, a per-attempt bound and a
display, and PAM's conversation gives a blocking call and coarse text. A factor
that answers in one shot still arrives through PAM and still needs no code.

## Recommendation: A

**Because the harm C19 names is a faillock tally, and option A produces none.**
Everything else is secondary to that: the password field surviving, the screen
being able to say what the reader is doing, and the system half of this feature
being empty on a machine where the system half is where a mistake strands
somebody.

**And because L10 does not have to be bent to get there.** The resolution is
not to weaken L10 but to *scope* it to what its own receipts are about. C19 and
the PAM comment both derive L10 from `pam_faillock`; the requirement was
written in a locker that had exactly one authentication route, so it never had
to say which one it meant. It means the PAM one. The fingerprint route gets its
own bound, written as its own requirement (L17) with its own cap, rather than
inheriting a rule by analogy and then arguing about whether a scan is a
"submission". Two routes, two explicit limits, neither borrowed.

**The price, said plainly.** Option A is auroval owning a security decision it
could have inherited, in the one crate whose failure mode is somebody locked out
of their own machine. The cap in L17 is a brute-force limit we chose rather than
one the system chose, and if it is wrong it is wrong here. The PAM comment's
closing line stays true and stays the fallback: if this is ever reversed, tune
faillock in that file, and the order is strict for the same reason the
`account`-stanza reversal's order is strict.

## The signal is spoofable, and that is a one-line unlock

The system bus lets **any** process send to `net.reactivated.Fprint`; only root
may *own* the name. Nothing stops a process of this user from emitting a signal
with interface `net.reactivated.Fprint.Device`, path
`/net/reactivated/Fprint/Device/0` and body `("verify-match", true)` on the
system bus. A client whose match rule is interface-and-path would accept it and
unlock the screen.

**Measured 2026-12-13, and it is no longer an argument from a policy file.**
The same forged emit was put on the bus by an ordinary process of this user
and offered to two clients
([`spike/p3/sender-pin-control.py`](../../spike/p3/sender-pin-control.py)): the
one matching on interface and path **received it** — `verify-match`,
`done=1`, sender `:1.502` — and the one with the sender pinned to fprintd's
unique name did **not**. The sentence above is literally true of a real
client on this machine. Against the locker itself
([`spike/p3/l19-spoof-round.nu`](../../spike/p3/l19-spoof-round.nu)), with the
screen locked and the reader armed, the emit succeeded and the screen stayed
locked — and logged nothing, because the match rule refused delivery before
`believe` could be reached. Both halves of the defence are real; only the
first one got to act. See [`spike/p3/RESULTS.md`](../../spike/p3/RESULTS.md).

This is the same class of hole as the `AUROVAL_LOCK_PAM_SERVICE` override that
an adversarial review found on 2026-11-09 — a convenience that cost the entire
authentication — and it is reachable by anything that can talk to the system
bus as this user, which on a locked desktop includes every background process
of the session.

`hyprlock` checks. Its installed binary at 0.9.8-1.1 carries the strings
`fprint: ignoring signal from sender {} which does not own {}`,
`fprint: ignoring signal with no sender` and
`fprint: ignoring signal, could not resolve owner of {} ({})`. Three separate
refusals, which is what a project looks like when it has thought about this
rather than when it has not.

**So: the match rule pins the sender to the unique name that owns
`net.reactivated.Fprint`, resolved with `GetNameOwner` and re-resolved on
`NameOwnerChanged`, and a signal with no sender or an unresolved owner is
dropped and logged.** That is L19 and it is a MUST, not a hardening pass.

## What option A requires that `lock.md` does not say yet

Five requirements, added to [`lock.md`](../prd/lock.md) by the PR that carries
this document, none of them met:

| | |
|---|---|
| **L15** | The fingerprint route is never on the PAM stack, and no scan reaches `pam_faillock`. |
| **L16** | The password path is unaffected by the reader being absent, unplugged, busy, broken, or mid-scan. |
| **L17** | The scan window is armed deliberately, bounded, and never rearms itself. |
| **L18** | The screen says what the reader is doing, and a scan failure is distinguishable from a password denial. |
| **L19** | Only a `VerifyStatus` from the owner of `net.reactivated.Fprint` is believed. |

## Sub-questions, none blocking the choice above

**This heading said "all open" when it was written, and that is no longer
accurate — 2026-12-10.** Four of the six now carry a recommendation firm
enough to implement against: which finger (`"any"`, and the screen does not
name one), the cap and the time bound, the arming policy, and the D-Bus
client. They are still the maintainer's to overrule, and each says what it
rests on so that overruling one does not mean re-deriving it.

The two that remain genuinely unresolved are unresolved for different
reasons, and neither is a matter of taste: **the greeter's answer** belongs to
`greet.md` and may legitimately be the opposite of this one, and **suspend and
resume** cannot be settled by argument at all — it needs the reader, a
suspend, and the journal.

- **Which finger, and does the locker ask?** `VerifyStart` takes a finger name
  or `"any"`, and `ListEnrolledFingers` says what is enrolled. `"any"` is the
  obvious default; the question is whether a locker should ever name a finger,
  and the answer is probably not — a screen that says *"use your right index"*
  is a screen that leaks which finger is enrolled.
- **The cap, and what rearms it.** L17 needs a number. Three is the faillock
  echo and is tempting for exactly the wrong reason — the whole point is that
  this counter is not that one. `hyprlock` has a cap and names it in a message
  (*"Fingerprint auth disabled (too many failed attempts)"*), and the number is
  not readable from the binary. **Recommendation, firmed up 2026-12-10: five
  consecutive non-matches, and a time bound as well — the window closes after
  120 seconds whether or not anything was pressed.** The earlier line here
  said to pick the number against a screen in use rather than now, which is
  the right instinct about taste and the wrong answer about a MUST: L17 cannot
  be implemented against an unchosen number, and "unchosen" in a requirement
  becomes whatever the first commit happens to do.

  Why five rather than three: three is the faillock echo and borrowing it
  would import the one thing this design exists to avoid — it would make the
  two counters look like one, which is exactly the confusion L10's amendment
  spent a paragraph undoing. Five is also past the honest false-reject range
  of a press-type reader on a cold or dry finger, where three is not; this one
  is `scan-type="press"` with `num-enroll-stages=6`, so six good presses were
  needed to enrol and a cap below that is a cap that distrusts the hardware
  more than the enrolment did.

  **The time bound is the part that is not a nuisance-versus-security
  trade-off at all.** The cap alone is spent only by presses, so an idle lock
  with nobody in the room holds the device claim for as long as the screen is
  up — which is `fprintd` claimed, the reader lit, and `fprintd-verify`
  refused for every other consumer, for an hour, for nothing. 120 seconds is
  chosen as a round number comfortably past someone walking up and pressing;
  it is the one of these two numbers worth revisiting against a screen in use,
  and the one whose wrong value is merely annoying rather than structural.

  Either bound closing the window must say so on screen rather than go quiet
  (L18), and only a key press rearms it (L17).
- **Is the window armed when the screen appears, or after a key press?** The
  honest tension: `SUPER + SHIFT + L` is a deliberate act and the reader should
  be listening when the screen arrives; an idle timeout is not, and a reader
  listening to an empty room for an hour is attempts nobody asked for in the
  sense L10 cares about even if faillock never hears them. **Recommendation:
  armed at lock, disarmed by the cap, rearmed only by a key press** — and a
  disarm after a long idle period is a refinement, not a v1.
- **The D-Bus client.** There is none in the tree; `Cargo.lock` has no `zbus`
  and no `dbus`. This crate's dependency list is a document about a boundary
  and transcribing a protocol from a header is this project's habit, but D-Bus
  is not an ABI — it is wire marshalling, a SASL handshake, name resolution and
  signal matching, and a hand-written one would be the first place to look
  after the first unexplained unlock. **Recommendation: `zbus`, its blocking
  API, on the worker thread**, with the exact version and a read of what it
  pulls in recorded in the implementing PR rather than guessed at here.

  **Done 2026-12-11, and both halves of that sentence came back changed.**
  `zbus` 5.19.0, `default-features = false` with only `async-io`, and the read
  it asked for: **45 new entries in `Cargo.lock`**, 38 of them in this
  platform's normal tree. That is the largest single thing in this crate's
  dependency list, and it is the price of the paragraph above rather than an
  accident — an executor, a reactor, a SASL handshake and `zvariant`'s
  marshalling are what a D-Bus client *is*.

  **And it is not the blocking API.** The blocking signal iterator can only be
  waited on forever, and both of L17's bounds need a wait that can be cut
  short: the 120-second deadline has to fire with no signal arriving at all,
  and the render loop has to be able to say *disarm now* when a password
  unlocks the screen. So the worker is `zbus::block_on` around the async API,
  waiting on either the next signal or a 200 ms tick. **What the
  recommendation was actually about is intact** — no D-Bus call happens on the
  render thread, and the worker talks to the loop through an `mpsc` exactly as
  `pam.rs` does. `async-io` and `futures-lite` are named in `Cargo.toml` for
  the timer and the `or`; both were already inside zbus's default tree, so
  neither added a crate to the count above.
- **Does the greeter get this too, and the answer may be the opposite one.**
  `auroval-greet` never authenticates anything; greetd owns PAM (C1, C11, C20).
  So for the greeter, fingerprint *is* option B — a `pam_fprintd` line in
  `/etc/pam.d/greetd`, no code in this repository, and B3's blocking argument
  does not apply because the greeter is not the thing holding the field. B1's
  faillock interaction still does. That is a separate question for `greet.md`
  and it is not answered by this document.
- **Suspend and resume.** `fprintd` links `fp_device_suspend` and
  `fp_device_resume` and watches logind's `PrepareForSleep`; `hyprlock` carries
  `fprint: device suspended` and `fprint: PrepareForSleep (start: {})`, so it
  tracks the same signal. What a held claim and an open verify window do across
  a suspend on *this* reader is unknown, and the device is on USB and may
  re-enumerate. It is in the test plan, and L16 is what makes a wrong answer
  survivable: the worst case must be a reader that stops working until the next
  lock, with the password still unlocking.

## One thing this changes about the order, found 2026-12-10

This document was written as though fingerprint sat beside a working
alternative: hyprlock has config-only fingerprint, so there was no hurry.
That is not where the machine stands.

`hypridle`'s `lock_cmd` already runs `auroval-lock lock`, so the idle timeout
and the pre-suspend lock are this locker. hyprlock keeps `SUPER + L` and is
the last resort inside `auroval-idle-lock.sh` — see **C25** in
[`../prd/lock.md`](../prd/lock.md), added the same day.

So hyprlock's fingerprint is reachable from the deliberate keybind and from
the failure paths, and nowhere else. **The moment `SUPER + L` moves to
`auroval-lock`, this document stops describing a convenience and starts
describing the only way the reader works on this machine.** That is an
argument for N9 landing before that keybind moves, not after — and it is
worth saying plainly that it does not change the choice between A and B, only
when the work is wanted.

### The keybind moved first, and the gap did not open — 2026-12-11

The maintainer chose the other order: `SUPER + L` runs `auroval-lock lock` as
of today, accepting a period with no fingerprint unlock in this locker. The
period turned out to be free, because hyprlock was **swapped rather than
unbound** — it is on `SUPER + SHIFT + L`, so its fingerprint stays reachable
on purpose instead of only through the failure paths. The paragraph above
still holds for the day hyprlock loses its keybind; it just is not that day.

**And the reader is now known to work on this machine, which this document
had only inferred.** `pc-setup` reports hyprlock unlocking with the U.are.U
4500 through its `auth:fingerprint` setting — which is fprintd over D-Bus
with no PAM involvement, the same shape as option A below. That is the
strongest evidence yet for the choice, and it is someone else's working
implementation rather than a measurement of ours: it says the device, the
driver and the enrolled prints are sound, not that our client will be.
