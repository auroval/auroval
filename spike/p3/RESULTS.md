# P3 — the lock surface, measured. No authentication was written.

Run on 2026-11-08 on the target machine: CachyOS, kernel 7.3.3-1-cachyos,
Hyprland 0.57.1 (`v0.57.1`, commit `acc1aa0`), NVIDIA, Dell S3220DGF.
Reproduce with [`lock-measure.nu`](lock-measure.nu); nested compositor config
in [`nested.lua`](nested.lua).

> **Pairs 1 and 2 in §3 were taken against a compositor that was running on
> its defaults, not on the config this file cites.** The nested config was
> `nested.conf`, in hyprlang, and Hyprland 0.57.1 reads a `-c` file as Lua:
> every `#` comment was a syntax error, the config was abandoned whole, and
> the compositor came up in emergency mode with animations and blur ON. The
> error is drawn as an overlay on the nested window and does not reach the
> log, so nothing here showed it; it was found on 2026-11-09 by the operator
> reading his own screen. The file is Lua now and parses.
>
> It has since been re-measured. Pairs 3 and 4 in §3 were taken against the
> compositor reading `nested.lua`, and they land inside the spread the first
> two already had — so the broken config is not what moved these numbers, and
> nothing here needed withdrawing. What it did cost is the *direction* of the
> §3 claim: see pair 4.

**What this answers.** Three of issue #67's premises, and no more than three:
that `ext-session-lock-v1` is available here, that `crates/auroval-ui`'s
renderer draws on a lock surface, and that the video still lands in a GL
texture there. **What it deliberately does not answer** is anything about
unlocking, because `auroval-lock` cannot — there is no PAM code in the crate.
See [`docs/prd/lock.md`](../../docs/prd/lock.md) for the requirements, L9 for
the tripwire, and the PR for the boundary.

## 1. The protocol is there, at version 1

`auroval-lock probe` binds the manager global and locks nothing, so this was
taken on the live desktop:

| | |
|---|---|
| Protocol | `ext-session-lock-v1`, staging, in `/usr/share/wayland-protocols/staging/ext-session-lock/` |
| Manager global | **`ext_session_lock_manager_v1` version 1** |
| Hyprland | 0.57.1 — all three interfaces present in the binary and advertised on the registry |
| smithay-client-toolkit | 0.20 ships `session_lock`, binding `1..=1`, so no protocol code was written here at all |
| Outputs | 1 — `HDMI-A-1 2560x1440 scale 1`, Dell S3220DGF |
| Font | `/usr/share/fonts/TTF/MesloLGSNerdFont-Regular.ttf` — R11's face, loaded by path |

Version 1 is the only version the protocol defines, so "version 1" is not a
caveat; it is the whole protocol. Its own XML calls the staging phase out —
*"Backward compatible changes may be added together with the corresponding
interface version bump"* — so a future version 2 is possible and nothing here
would break, since sctk pins the range it asks for.

**That this is policy and not a guarantee is in the spec, not an inference.**
*"The compositor may choose to restrict this protocol to a special client
launched by the compositor itself or expose it to all privileged clients, this
is compositor policy."* Hyprland exposes it to any client of the session; a
compositor that did not would make this project's lock screen unbuildable on
it, which is why `probe` exists as its own mode and prints the answer.

## 2. The renderer draws on it, and the video stays on the GPU

| | |
|---|---|
| Surfaces created | 1, configured at **630x339 scale 2** (the output's logical size; 1259x678 physical) |
| Frame memory | **`memory:GLMemory`** — the decoded frame was already a texture in this renderer's context |
| Draw rate | 30/s against a 30 fps clip, i.e. one present per delivered frame |
| Clip | `/usr/local/share/auroval/nightshade-01.mp4`, R9 chain with `nightshade-01.png` behind it |

**Re-checked after the glib/gstreamer stack moved to 0.25** (#75, merged into
this branch): `greet videoprobe` through `auroval-ui`'s renderer still reports
`video/x-raw(memory:GLMemory)`, byte-for-byte the same caps string, with the
first frame at 240 ms warm and 28.8-29.0 frames/s over five runs. The first
run of a freshly linked binary read 256 ms and is dynamic-linker warm-up, not
a regression -- warm the binary before trusting a number here.

`memory:GLMemory` on a lock surface is the result worth having. Q5 settled
that `nvh264dec` negotiates it against a shared GL context and
`greet videoprobe` confirmed it against the greeter's own EGL context — but
both of those were an xdg surface or none at all. A lock surface is created by
a different protocol, and the question of whether the no-readback path
survives that was open until this run. It does, and nothing in
`crates/auroval-ui` needed changing for it: `render::Gl::target` takes a
`wl_surface` and has never known where it came from.

## 3. The present costs what the greeter's does — the protocol adds nothing

Both front ends, one after the other, on the same nested compositor, the same
clip, and — verified, not assumed — the same surface size. CPU is this
process's `utime + stime` out of `/proc/<pid>/stat`, sampled over a steady
window that starts 8 s in so that GStreamer's startup and the lock handshake
are outside it.

Pairs 1 and 2 were taken on 2026-11-08, against the compositor that was
silently running on its defaults. Pairs 3 and 4 were taken on 2026-11-09
against the same compositor reading `nested.lua`, at 1259x679 and 1259x678
logical with the scale pinned to 1.

| surface | protocol | pair 1 | pair 2 | pair 3 | pair 4 |
|---|---|---|---|---|---|
| `auroval-greet preview` | `xdg_shell` | 22.7% | 33.2% | 19.6% | 14.6% |
| `auroval-lock rehearse` | `ext-session-lock-v1` | 19.4% | 32.9% | 17.7% | 17.3% |
| difference, lock − greet | | −3.3 | −0.3 | −1.9 | **+2.7** |

**The fourth pair reverses the sign, and that is the useful result.** After
three pairs with the lock surface cheaper, the first phrasing of this section
read *"the cheaper one both times"*, which was a pattern in three samples and
not a property. Pair 4 has the lock surface 2.7 points dearer. What survives
all four is the magnitude: **the two surfaces are within ±3.3 points of each
other, in both directions.**

That band is smaller than the spread of one binary against itself. The
greeter alone covers 14.6% to 33.2% on the same clip at the same size — so
the difference the pairing is trying to resolve is below the noise it is
measured in. The honest claim is therefore bounded rather than directional:
*nothing here shows `ext-session-lock-v1` costing more than the greeter's
surface, and the resolution of this instrument is about three points.* A
difference smaller than that would not be visible; a difference large enough
to threaten R7 would be.

The spread itself is not new and is still unexplained. Q5 recorded it:
*"the GL path's run-to-run spread (26–42%, against the readback path's 2
points) is unexplained."* Pairing is the defence against it, which is why the
figures are only ever read within a pair — and pair 4 is why a *direction*
read across pairs is not safe either.

### What this is not, and the measurement that is still missing

**These are not R7's numbers.** R7's ceiling — 50% of one core for the whole
present path — is stated at 1440p60 under `cage` on a free VT, and R16's note
in the greeter's PRD records why that mattered: an earlier 1440p figure *"was
measuring the nesting"* of a nested `cage` at 1255x674 inside a live Hyprland
session, and was withdrawn. These runs are nested, at 1259x679
logical with the scale pinned to 1 — pairs 1 and 2 were at 630x339 logical,
scale 2, the same pixels through a different reported geometry — and against
a 30 fps clip rather than 60. Every one of those differences moves the
number.

Both figures sit under 50%, and that is worth nothing as evidence about R7.
**The 1440p60-on-a-free-VT measurement of the lock surface has not been
taken**, because taking it means a real Hyprland on a VT with the maintainer
present and a second TTY open — see L14 in the PRD. It is listed unticked on
issue #67 rather than quietly inferred from the figures above.

`cage` cannot stand in for it: it is a kiosk compositor and advertises no
`ext_session_lock_manager_v1`, which is why the greeter's harnesses could use
it and this one cannot.

## 4. Two findings nobody was looking for

**~~Hyprland takes 5.00 s to send `locked`.~~ It was waiting for us.**
Measured twice at 5000 ms from process start, with the first locked frame
23–29 ms *after* it. The flatness said deliberate delay rather than work, and
the conclusion drawn here was that the delay was the compositor's business.

**That was wrong, and the sentence that disproves it is quoted in the
paragraph it was written in.** The compositor may not send `locked` *"until a
new 'locked' frame has been presented on all outputs"* — so it was waiting for
a frame from this client. And this client created no lock surface until the
`locked` event arrived, because `get_lock_surface`'s *"These won't be
displayed by the compositor unless the lock is successful and the locked event
is sent"* had been read as a prohibition instead of as the reassurance it is.
Each side waited for the other; Hyprland broke the deadlock with a timeout and
showed its own fallback in the meantime.

Found on 2026-11-10 by the maintainer, who locked his own screen with the new
keybind and saw *"a black rectangle with large blown-up text in it"* smearing
under the mouse before the lock screen appeared — the compositor's fallback,
unrepainted, for five seconds. Nobody had seen it before because every
measurement until then was a nested window on a desktop that was repainting
it anyway.

Fixed by creating the surfaces immediately after `lock()`:

| | before | after |
|---|---|---|
| `locked` | 5000 ms | **34 ms** with a video background, **6 ms** with a still |
| first locked frame | 5034 ms | **27 ms** / **5 ms** |

Receipt: `failure-round-2026-11-10-handshake.txt`, the whole round re-run
against the fixed handshake — six of six, and the recovery sequence with it,
so nothing in L5–L8 or L11 depended on the inverted order.

**And confirmed on the real output, which is the only place it could be.**
The maintainer installed the fixed build and locked his own screen with
`SUPER + SHIFT + L`: no black rectangle, no smear, the lock screen straight
away. That confirmation cannot come from this harness — every nested
measurement in this file was a window on a desktop that repainted it anyway,
which is exactly why the symptom survived five days of green rounds.

And the order flipped: the frame now precedes `locked`, which is what the
protocol describes. The log had been printing the two the wrong way round for
five days, which was visible evidence of an inverted handshake that nobody
read — because the 5 s had a name, **N4**, and a thing with a name looks
handled.

So a locker's first-frame budget *is* the number a user experiences after all,
and N4 is answered rather than open.

**Fail-closed was demonstrated by accident, which is the best way to learn
it.** An early version of `lock-measure.nu` killed the locker before its own
timer fired and then ran the greeter. The greeter read **0.3% of one core**
and looked like a triumph; it was drawing into a session that was still
locked, where the protocol says its surface is not displayed. The next lock
attempt then got `finished` immediately — *"This might be sent because there
is already another `ext_session_lock_v1` object held by a client"* — and
exited. Both behaviours are correct, and together they are C5 and R14 observed
rather than asserted: killing the process left the session locked, and nothing
could draw on it afterwards.

This is also the argument for the skeleton having no signal handler at all.
`SIGTERM`, `SIGINT` and `SIGKILL` all leave the session locked, because sctk's
own `Drop` sends `destroy` rather than `unlock_and_destroy` — its comment
reads *"choosing not to unlock here results in us failing secure."* R14's
property is therefore already true of `auroval-lock`, before any
authentication exists to go wrong.

## 5. How to reproduce, and the safety that is built in

From the repository root, with the release binaries built:

```nu
cargo build --workspace --release
```

```nu
Hyprland -c spike/p3/nested.lua
```

```nu
nu spike/p3/lock-measure.nu wayland-2 40
```

The display argument is the nested compositor's socket, which is the one in
`$env.XDG_RUNTIME_DIR` that was not there before. **The script refuses to run
against `$env.WAYLAND_DISPLAY`**, and `auroval-lock rehearse` refuses to start
at all without `AUROVAL_LOCK_REHEARSAL=1`, and the harness always passes
`AUROVAL_LOCK_SECONDS` so that a run is bounded with nobody at the keyboard.
Since L9 that deadline **exits without unlocking**, so what bounds is the run
and not the lock: the nested compositor is left locked and §6 is how it is
handed back. Those three are there because `ext-session-lock-v1` fails closed
and the person most likely to lock their own screen with this is whoever is
least expecting it.

`auroval-lock probe` is safe anywhere: it binds the manager global and never
sends `lock`.

## 6. The failure round — what happens when the things around it break

```nu
nu spike/p3/failure-round.nu wayland-2
```

P3c's unattended half, run 2026-11-09 against a nested Hyprland 0.57.1 at
1259x678 scale 1. Five cases, each asserting that the locker **says what
broke, falls back, reaches `locked` and presents a frame**:

| case | requirement | what it did |
|---|---|---|
| config with a syntax error | L6 | named the file and the line, used defaults, locked at 5229 ms |
| config absent | L6 | said `No such file or directory`, used defaults, locked at 5000 ms |
| config unreadable, mode 000 | L6 | said `Permission denied`, used defaults, locked at 5000 ms |
| no GStreamer plugins | L5 | `no glsinkbin`, fell to the still, decoded it in 58 ms, locked |
| clip truncated mid-playback | L5 | played, then `Stream contains no data.`, fell to the still **while holding the lock**, did not panic |

The clip case **truncates rather than deletes**, and the difference is the
whole test: unlinking an open file changes nothing a reader can see, so a
round that deleted it would have proved only that Linux works.

**What this round cannot show is that any of these screens unlocks**, because
unlocking needs a password typed by a person. It does not type one: L10
forbids retrying, `pam_faillock` counts to three, and a wrong password left
behind by a harness is a tally nobody asked for. The script prints the
attended step instead.

### The recovery path, which is the compositor's and not ours

The question the round was really run to answer: **what gets you back in when
the locker dies holding the screen?** Asked by killing it with `SIGKILL` on a
held nested lock.

- Hyprland does **not** leave a black screen. It draws its own page — *"it
  looks like you locked your screen but the lockscreen app died"* — and names
  the way out: `hyprctl --instance 0 eval 'hl.clear_crashed_lockscreen()'`
  from another tty.
- That call **works**. The lock is released and the desktop comes back.
- A second `auroval-lock` **cannot take over**. Started against a compositor
  still holding the dead client's lock, it is sent `finished` and locks
  nothing.

That last one settles a design question before anything was built for it: **a
supervisor that restarts the binary on a crash is not a way out.** It would
restart a process the compositor refuses. The way out is the compositor's, it
is one command, and it needs a second tty — which is the same shape as the
greeter's rollback in `deploy/TRIAL.md`, and the reason the locker can be
dogfooded at all.

### One bug, found by asserting the obvious

L8 asks that a withdrawn or refused lock be *"reported, and exits non-zero"*.
It reported, and exited **0**. The same run printed `cpu 130.3% of one core`
and `R7 ceiling — OVER BUDGET` for a run that had been declined the lock and
presented no frames at all: 0.03 s of startup over a wall clock that had
barely started. Both are fixed — `finished` now exits **3**, and a run with no
frames in it gets no budget verdict — and both are the shape of the summary
that denied its own unlock a day earlier: a line that was true once, stated as
a constant, with nothing reading it back.

## 7. L7, and the two things that made it look broken

**2026-11-10.** The 2026-11-09 round could ask four of L5–L8 and not this
one: a broken config, a missing file, a truncated clip and a second locker
can all be arranged from outside the process, and taking a GL context away
cannot. So the binary carries the way to do it —
`Gl::break_context_on_purpose`, asked for with
`AUROVAL_LOCK_BREAK_GL=<frames>` — and the round has a sixth case. Receipt:
`failure-round-2026-11-10.txt`, six of six.

With the context destroyed three frames into a working lock, the locker
reports the loss **once** rather than per turn, keeps turning the loop at 63
turns a second drawing nothing, still reaches its own deadline afterwards,
and does not panic. The two ordering checks are the point: presence proves
nothing when the claim is *after*.

### The silence that was there before the hook was

`draw_all` had `if gl.make_current(target).is_err() { continue; }`. That is
the right thing to **do** and it says nothing — after a context is lost every
turn takes that branch, so a screen frozen on its last frame and a screen
with nothing to redraw are the same log. It reports once now.

### Why a FAIL in the middle of this was not a failure

The second run of the round printed six crosses against L7. Nothing was
wrong with L7. Two causes, both the operator's and neither the locker's:

1. **The nested window was not on the visible workspace.** Hyprland does not
   render a window you are not looking at, and a nested compositor that is
   not being rendered never finishes the `ext-session-lock-v1` handshake. The
   locker sat at `waiting for the compositor's locked` for ever and every
   assertion about it came out false. Diagnosed by the maintainer, from his
   own screen, which is the second time that has been the thing that caught
   it.
2. **A hand-run had left the lock held.** `AUROVAL_LOCK_SECONDS` exits
   *without* unlocking (L9), so every later run was sent `finished` and
   exited 3. That is L8 working, and it reads like a fault.

The round now reports **VOID** rather than FAIL for a case that never reached
`locked`, and names which of the two it was. A requirement that was never
asked has not been failed, and a harness that cannot tell the difference will
eventually send somebody to fix code that is fine.

### What the hook costs, and what it cannot reach

Measured rather than assumed, and the first version of this section had it
wrong. After the loss the process spends **11–18% of one core** with a video
background and **0–1%** with a still — unchanged by skipping the draw path,
because the cost is GStreamer decoding on its own threads whether or not
anyone pulls the samples.

Stopping the pipeline would reclaim that and is deliberately not done.
`Video` wraps **this** context — `GLContext::new_wrapped` over our own handle,
not a context of its own — so taking the pipeline to `Null` frees GLMemory
against the context that was just destroyed. That is the hazard, not the way
out of it.

The same wrapping is the honest limit of the hook. A real driver reset takes
GStreamer's view of the context with it, and GStreamer would then make GL
calls on a dead context from its own threads with none of our code in
between. Destroying a context between two frames does not reproduce that, and
L7 says so rather than claiming the stronger thing.

## 2026-12-11 — fail-closed, measured on the real session

`spike/p3/failclosed-round.nu`, and the reason it exists is that this had
never been measured where it counts. `failure-round.nu`'s header has said
since 2026-11-10 that a second locker cannot take over, and that was true of
a **nested** compositor; the premise under L11, under C25 and under
`auroval-idle-lock.sh`'s exit-3 branch is about the compositor you are
sitting in, and a nested Hyprland is not evidence about it.

Run on the maintainer's own session, with his go-ahead, in the `pc-setup`
session:

| | |
|---|---|
| lock taken | `locked at 28 ms` |
| locker | `kill -9` |
| second locker | **refused** — `finished`, *"another client may already hold one. Nothing was locked"*, exit 3 |
| recovery | `hl.clear_crashed_lockscreen()` → `ok`, no lock surfaces left |

**FAIL-CLOSED confirmed.** Hyprland keeps a dead client's lock.

**With one precondition that the first version of this measurement did not
know it had.** `misc:allow_session_lock_restore` was `false` — the default,
and this machine's value on Hyprland 0.57.2. With it `true` a second locker
may *adopt* the orphaned lock, which would make FAIL-OPEN the correct result
rather than a leak, and would make hyprlock's fallback on exit 3 right rather
than merely harmless. The script reads the option and prints which verdict it
is expecting, so a differently configured machine reads as a different
configuration instead of as a failure.

**Not re-run when the harness was written.** The measurement above is the
`pc-setup` session's, on Dirk's screen and with his permission for that run.
The session that wrote the harness did not run the `--yes` path on that
approval: an approval for one run of something that locks somebody's screen
is not an approval for the next.

## 2026-12-12 — the harness run, and what the first attempt caught

Dirk asked for the harness to be run to confirm the result above. It took two
attempts, and the first one is the more useful entry.

**Attempt 1 aborted without measuring anything.** The lock was taken
(`locked at 25 ms`) and the locker was killed, and then `job kill` on the
nushell job that had just died *with* that SIGKILL raised `Job 1 not found`.
That error was raised inside the `try` block, so it jumped straight to the
cleanup and skipped step 3 — the probe, which is the only step the script
exists for. Verdict `INCONCLUSIVE`; the screen was cleared and no lock was
stranded, so the safety half of the script worked exactly as intended while
the measuring half did not run at all.

It is worth naming what that near-miss was. The script was written so that
*any* failure still reaches `clear_crashed_lockscreen`, and that is why a bug
in it cost a screen lock and a re-run rather than a trip to a second VT. The
reap is now wrapped, with a comment saying it is housekeeping and not part of
the measurement.

**Attempt 2 measured it:**

| | |
|---|---|
| lock taken | `locked at 22 ms` |
| locker | `kill -9`, pid gone, no lockers left |
| second locker | **refused** — `finished`, *"another client may already hold one. Nothing was locked"*, exit 3 |
| recovery | `hl.clear_crashed_lockscreen()` → `ok`, nothing stranded |

`misc:allow_session_lock_restore` read `false` (set and effective) on
Hyprland 0.57.2, so `FAIL-CLOSED` is the verdict the script expected and the
one it got. **Two independent runs, two sessions, same answer** — and the
22 ms against the earlier 28 ms is the same lock-time order as
`lock-measure.nu` reports, which is a second small confirmation that nothing
about taking the lock changed.

The binary under test was the installed `/usr/local/lib/auroval/auroval-lock`
from 2026-11-10, which predates the fingerprint work. That is the right thing
to measure here: the subject is the compositor's bookkeeping, not this
locker's features, and the `locked at` line the harness greps for is in that
build.

## 2026-12-13 — the session stays active while locked, and polkit agrees

Issue #126's first test-plan item, and the one every other item depends on:
polkit ships `net.reactivated.fprint.device.verify` with `allow_active=yes`
and `allow_inactive=no`, so the whole fingerprint route works only if a
session showing a lock screen still counts as active. The harness is
[`locked-session-state.nu`](locked-session-state.nu), run on the maintainer's
own session at his request.

It reads two things rather than one. `loginctl show-session -p Active` reads
a property; `pkcheck --action-id net.reactivated.fprint.device.verify
--process <pid>` asks the authority that will actually decide, down the same
path `fprintd`'s own check takes. A disagreement between them would have been
the most interesting result available, so both are in the table.

| phase | Active | State | LockedHint | verify |
|---|---|---|---|---|
| unlocked | yes | active | no | allowed |
| locked 1–4 | yes | active | no | allowed |
| after | yes | active | no | allowed |

Four samples over eight seconds with the lock held, on Hyprland 0.57.2,
session 4, the installed 2026-11-10 build. **The precondition holds.**

**`LockedHint` never changed, and that corrects the decision note.**
`n9-fingerprint-unlock.md` had given two reasons for expecting the session to
stay active: that locking sets logind's `LockedHint`, and that the lock does
not hand the seat to anybody else. The first is false for this locker — it
never calls `SetLockedHint`, so logind does not learn the screen is locked.
Only the second reason carries the result. Anything on this machine that
reads `LockedHint` to find out whether the screen is locked is wrong about
this locker: that is a system-side loose end, not a fault in this measurement.

**One number out of line: `locked at 338 ms`**, against 22 ms and 25 ms the
day before. Inside R16's 500 ms budget, so not a breach, but 15× the earlier
figures and worth naming rather than averaging away. The likely cause is a
cold page cache — this was the first lock after a reboot, and the binary is
41 MiB — which would mean the figure belongs to the first lock of a boot and
not to the locker. Untested: the cache was warm by the time anybody noticed,
so testing it needs the next reboot, and this entry is the note that says to
look.

## 2026-12-13 — the forged `verify-match`, L19's own test

Issue #126's one item that tests the design rather than reading it. The
D-Bus policy in `/usr/share/dbus-1/system.d/net.reactivated.Fprint.conf`
lets only root *own* `net.reactivated.Fprint` and lets `context="default"`
*send* to it, so a client matching `VerifyStatus` on interface and path alone
would take `("verify-match", true)` from any background process of the
session. That is a one-line unlock, and until today it was an argument from a
policy file rather than a measurement.

**The installed locker could not be used.** It is the 2026-11-10 build and
has no fingerprint code, so every check would have passed for the wrong
reason: no listener, no unlock, screen stays locked. A vacuous pass is worse
than a failure because it gets recorded as evidence.
[`l19-spoof-round.nu`](l19-spoof-round.nu) therefore greps the binary for the
fingerprint code and refuses to lock anything without it — which was
confirmed by pointing it at the installed build and watching it refuse. The
branch build was used instead.

### The locker, with the lock held and the reader armed

| | |
|---|---|
| lock taken | `locked at 39 ms`, `fingerprint: reader armed` |
| forged emit | `busctl --system emit … VerifyStatus sb "verify-match" true`, **exit 0** |
| screen | **stayed locked** |
| `REFUSED` in the log | **no** |

**The emit succeeding is half the result**: it confirms L19's premise that an
ordinary process of this session may put that signal on the system bus.

**The absent `REFUSED` line is the other half, and it is a pass of a
different shape than L19's fit criterion describes.** The defence is double —
the match rule pins the sender *and* `fprint::believe` checks it in code —
and the match rule won. `dbus-daemon` never delivered the forgery, so
`believe` was never reached and there was nothing to log. The screen is safe
by the stronger of the two mechanisms, but L19's *"the drop is logged with
the sender that was refused"* is **not** exercised by this run. Its unit
tests cover it; the live path to it is `fprintd` restarting mid-lock, which
is a separate item on the plan.

### The bus-level control, which is where the proof actually is

The locker run shows the screen stayed locked. It does not show *why*, and
"nothing happened" is the same observation as "the test did not work". So the
mechanism was measured directly, against the same forged emit, with
[`sender-pin-control.py`](sender-pin-control.py):

| match rule | received the forgery |
|---|---|
| interface + path only (a naive client) | **yes** — `verify-match`, `done=1`, from `:1.502` |
| sender pinned to fprintd's owner `:1.506` | **no** |

fprintd's owner was confirmed unchanged across the pinned window, because
fprintd is `Type=dbus` and leaves the bus when idle: an empty pin is no pin,
and the first attempt at this control did exactly that and "passed" while
measuring nothing. **The sender pin is what stops it, and a client without
one would have unlocked.**

**`busctl monitor` and `dbus-monitor` cannot do this test.** They use
`BecomeMonitor`, which the system bus refuses to an ordinary user. The
refusal goes to the monitor's own output, so a pipeline that counts matches
reads it as "received nothing" — a false negative that looks exactly like a
pass. The first version of this control fell for it and was caught only by
reading the monitor's output file rather than its match count.

### The one unexplained line was the harness's fault, not the locker's

`fingerprint: no match (4 left)` appeared during the run with — as far as
this session could see — nobody touching the reader, and was written up here
as an unexplained non-match that L17's cap had been spent by invisibly.
**That reading was wrong, and the maintainer supplied the answer immediately:
he pressed the sensor, because he thought he had to.**

So the count behaved exactly as L17 says it should: a real press that did not
match, costing one of five. Nothing invisible, nothing to chase.

**What is a genuine defect is the harness, and it is this script's fault
twice over.** When the reader arms, the locker puts *"or press your finger"*
on the screen — correct L18 behaviour, and the whole point of that
requirement. This script then locks that screen, in a test whose entire
premise is that nobody touches the reader, and says nothing about it. It
invited the press and then recorded the press as an anomaly. A harness that
needs the operator to do nothing has to *say* so, on the terminal before it
starts and in its header, and this one did neither.

Both are fixed. The script now tells the operator, before the screen goes
down, that the lock screen will ask for a finger and that giving it one
spends an attempt and muddies the run. The attribution fix made at the same
time stands on its own merits — the harness snapshots the fingerprint lines
immediately before the emit and prints the new ones separately — but it would
not have explained this line either. **The log was not missing a timestamp.
The run was missing an instruction.**

### Fixed in passing

The `REFUSED` log line in `crates/lock/src/lock.rs` contained a run of
twenty-five spaces inside the string literal, so the one line this test
exists to read would have printed as `from :1.502, which
      does not own …`. Found by grepping for it before the run rather than by
reading the output after.

## 2026-12-13 — one suspend, and it found a bug that would have shipped

#126's suspend/resume block is four items that all need the same expensive
thing to happen once, so [`suspend-round.nu`](suspend-round.nu) takes one
suspend and reads everything on the far side of it. Run on the maintainer's
own machine; he woke it and typed his password.

### What the suspend answered

| | |
|---|---|
| lock before sleep | `locked at 100 ms` |
| after resume | **still locked** — `loginctl`-visible lock held across the sleep |
| then | he typed his password: `authenticated; unlocking` |
| USB reader | **re-enumerated**: `bus 001 dev 014` → `bus 001 dev 015` |
| monotonic clock | advanced 26.0 s |
| wall clock | advanced 34.8 s |

**L11 holds across a suspend, and the password still unlocks** — both halves
of that item, and the second one is the first time the branch build's password
path has been exercised at all. Every earlier run in this family ended by
killing the locker rather than authenticating to it.

**The reader re-enumerates.** `05ba:000a` came back on a new device number,
which is the thing the `lsusb` item was written to find out. What a claim
held across that boundary does is still unmeasured, for the reason below.

**L17's 120-second window is 120 seconds of *awake* time.** The suspend cost
the monotonic clock 8.8 seconds against the wall clock, and `fprint::Window`'s
deadline is a `std::time::Instant` — `CLOCK_MONOTONIC`, which does not run
while the machine is asleep. So a screen locked with a window open and
suspended overnight resumes with that window still open by its own reckoning.
Whether that is wrong is a judgement — nothing can press a reader on a
sleeping machine, and the claim is released either way — but it is not what
the number looks like it promises, and it was not a deliberate choice.

### The bug

The locker said **`fingerprint: unavailable: fprintd is not on the bus`** and
never armed the reader.

`fprintd.service` is `Type=dbus`. On an idle machine the name
`net.reactivated.Fprint` has no owner and the daemon is not running; a
*method call* on the well-known name is what makes `dbus-daemon` start it.
`verify()` resolved the owner first with `GetNameOwner`, which is not a method
call on that name and activates nothing, and gave up when it came back empty.

**So the fingerprint route would have been unavailable on essentially every
real lock.** Not sometimes: a desktop that has been idle for fifteen minutes
is exactly a desktop whose `fprintd` has exited. Every earlier measurement in
this feature's life passed because a `busctl` probe in the same session had
just woken the daemon — the test apparatus was keeping the subject alive.

The old comment at that line is the sharpest part of this. It said the
missing owner *"is also what 'not installed' looks like"* and treated the two
as the same case. They are not: one is a machine with no reader, the other is
every machine with one that nobody has touched for a minute.

Fixed by calling `GetDefaultDevice` first — which activates the service — and
resolving the owner afterwards. L19 is untouched: the match rules are
installed after both, so no signal can be received, let alone believed,
before the owner is known.

### Two harness faults, both fixed

**The verdict called a password unlock a broken L11.** It read "the locker is
gone" as "the screen opened by itself". The maintainer woke the machine, saw
his lock screen and typed his password, and the script called that
`*** L11 is broken`. The log distinguishes them — `authenticated` is a PAM
success and nothing else writes it — and the verdict now reads it.

**It then asked the compositor to clear a lock that was not there**, and
printed the resulting `session is not locked` error as if it were a cleanup
failure. It now only clears when there was still a locker to kill.

### Not covered by this run, and why

* **The fingerprint across the boundary** — whether a claim survives the
  re-enumeration, and whether a stale `verify-match` can arrive — needs the
  reader to have been armed, which the bug above prevented. It needs a re-run
  against the fixed build.
* **The hypridle path.** `before_sleep_cmd` is `loginctl lock-session` and
  hypridle's `lock_cmd` reaches this locker through
  `~/.local/bin/auroval-idle-lock.sh`, so that path exists and points here —
  but it runs the *installed* binary, which has no fingerprint code.
  Testing the fingerprint on the real pre-suspend path needs the branch build
  installed, which is an operator step and belongs on #126 as one.

## 2026-12-13 — the verification lock that verified the apparatus

One short lock with the branch build (`7739242`, the `Type=dbus`
activation fix), taken with `fprintd.service` **inactive** and
`GetNameOwner net.reactivated.Fprint` answering *"The name does not
have an owner"* a second earlier. The locker reached `fingerprint:
reader armed`, the forged `verify-match` was refused before delivery
again, and the screen came back on its own.

**That run does not prove the fix.** `spike/p3/l19-spoof-round.nu`
opens with a preflight `GetDefaultDevice` probe, at line 114, to
establish that the reader can be claimed at all. `GetDefaultDevice`
is a method call on the well-known name, which is the one thing that
*activates* a `Type=dbus` service. `systemctl show fprintd.service
-p ActiveEnterTimestamp` reads 20:57:52 — the probe, not the locker,
which took the lock at 20:58. By the time the locker looked, the
daemon was up, so the old code would have armed here too. The
measurement discriminates nothing.

This is the same confound that hid the bug for six runs, and it hid
it again in the very run meant to expose it. The guard against one
vacuous pass (no claimable reader → nothing for a forgery to reach)
is the confound for the other (no activation → nothing arms). Both
guards are real; they cannot both run first.

Resolved with `--no-probe`, which skips the preflight pair. Nothing
is given up: `fingerprint: reader armed` appears only after the
device has been claimed, so the arming line proves everything the
probe pre-checked, and proves it *after* the moment under test
rather than before it. The activation question needs one run with
that flag, from a cold `fprintd`.

Standing rule this earns: **a precondition check that touches the
subject is part of the experiment, not part of the setup.** Before
trusting a run, ask what the preflight itself did to the thing being
measured.

### The same lock again, with `--no-probe` — and this one counts

Immediately after, from a daemon that had gone cold on its own idle
timeout (`Deactivated successfully` at 20:58:52, one minute after the
probe woke it):

```
COLD CHECK  exit 1  Call failed: The name does not have an owner
is-active   inactive                       (20:59:45)
locked at 24 ms
fingerprint: reader armed
```

`ExecMainStartTimestamp=Sun 2026-12-13 20:59:52`, with the locker the
only thing that had spoken to the name in between. The journal shows
the whole shape plainly:

```
20:57:52  Started Fingerprint Authentication Daemon.     <- the probe
20:58:52  fprintd.service: Deactivated successfully.
20:59:52  Started Fingerprint Authentication Daemon.     <- the locker
```

**`7739242` is verified live.** `verify()` calls `default_device()`
before resolving the owner, that call activates the `Type=dbus`
service, and the reader arms on a machine where `fprintd` was not
running. The forged `verify-match` was refused before delivery again,
which also says the activation fix did not weaken the sender pin.

The idle timeout is worth keeping in mind for the items still open: it
gives a free cold daemon about sixty seconds after anything stops
talking to it, so a cold run needs no `sudo` and no masking — only
patience.

## 2026-12-14 — the 120-second window closes itself

`spike/p3/idle-window-round.nu --watch-mins 5`, branch build, nothing
touched for eight and a half minutes. Baseline `faillock --user dirk`
was **empty**, so "unchanged" here means "still no rows at all".

```
claim during the window:  held        <- the control
fingerprint: window expired after 120.0 s
claim after expiry:       free
5 min watch:  new `reader armed` lines 0,  claim at the end free
faillock unchanged: true
```

L17's time bound holds. The window closed on its own clock at 120.0 s
with no press, the claim went from held to free across that line, and
five idle minutes added no arming and left the reader free. The
control is what makes the second reading mean anything: a reader that
was never claimed is free too, and only the `held` before it rules
that out.

`fprintd` journals the control in its own words, which is better
evidence than the exit code alone:

```
Authorization denied to :1.913 to call method 'Claim' for device
'Digital Persona U.are.U 4000/4000B/4500': Device was already claimed
```

### The third leg of this item was vacuous, and the run showed it

`#126` asks for "no further `VerifyStart` in the journal". `fprintd`
does not journal `VerifyStart` at the default level, so the harness
substituted a reopened window showing up as a fresh `Started
Fingerprint Authentication Daemon` — `fprintd` is `Type=dbus` and had
twice that evening exited after sixty idle seconds.

It did not exit here. `ActiveEnterTimestamp` is 00:18:19 and the
daemon was still `active` at 00:26:26, straight through five idle
minutes and past the locker's own death at 00:25:45. **A daemon that
never stops cannot produce a second `Started`, so a zero start-count
proves nothing.** The substitute leg is withdrawn; the harness now
says so in its header and in its own verdict.

What carries the item is the pair that does not depend on the
daemon's lifetime: the claim, read free at expiry and still free five
minutes later, and the locker's log, which prints every arming and
gained none. Those are direct, and they are enough.

Why `fprintd` stayed resident is **not established**. The idle timer
had fired twice that evening at sixty seconds; here it did not fire
after the probe at 00:20:19, nor after the one at 00:25:20. A
plausible cause is a claim dropped by an abrupt client disconnect
(`busctl` exiting while holding it) leaving the daemon in a state its
idle timer does not count as idle — but that is a guess, it is
`fprintd`'s business rather than ours, and nothing in L17 depends on
it. Recorded here so the next person does not re-derive it.

### Still the maintainer's to confirm

What the screen *said*. `Closed::Expired` sets the notice
`fingerprint off — press a key to listen again`, which is L18's half
of L17, and nobody but the person in front of it can read it.

## 2026-12-17 — the screen can be photographed, so it needs no eyewitness

`spike/p3/screen-capture-probe.nu`, twelve seconds of lock, three
frames. `grim` captures an `ext-session-lock-v1` surface exactly like
any other: the control frame of the desktop is 1.0 MB, the two locked
frames 5.4 and 5.7 MB, and the locked ones show the lock screen.

`spike/p3/evidence/2026-12-17-l18-invitation.png` is the crop worth
keeping. It shows the clock, the date, the user name, the password
field, and **directly under that field** the notice `or press your
finger`. That is L18's invitation, in the place the maintainer said it
was when he read it off his own screen on 2026-12-14 — now
corroborated by a photograph rather than by memory.

The log carries it too, from the same run:

```
auroval-lock: screen: or press your finger
```

**What this unblocks.** Every remaining item whose fit criterion is
about what the screen SAYS — L16's "says the reader is unavailable",
L17's cap notice, L18's `fingerprint off — press a key to listen
again` — can now be read from a frame and a log line instead of from a
person sitting in front of a locked screen. The 120-second item's
outstanding half needs a run of about two and a half minutes with a
`grim` frame at t+121 s, not another eight-minute vigil.

**Two kinds of evidence, and they are not the same.** The log says what
the code PUT on the screen; the frame says what was DRAWN. A notice set
but never drawn, or drawn past the edge of the panel, logs identically
and photographs differently. Keep both.

## 2026-12-17 — the expiry notice, drawn and photographed

The outstanding half of the 120-second item, finished in two and a
half minutes instead of another eight and a half:
`idle-window-round.nu --watch-mins 0 --shots <dir>`.

`fingerprint: window expired` at **120.0 s** again, the claim `held`
during the window and `free` after it, `faillock` unchanged. The
locker's log carried both notices:

```
auroval-lock: screen: or press your finger
auroval-lock: screen: fingerprint off — press a key to listen again
```

and the frame taken at the expiry shows the second one **on the
panel**, in red, under the password field:
`spike/p3/evidence/2026-12-17-l18-window-expired.png`.

That is L18's half of L17, read from a photograph. The same reading
cost eight and a half minutes of a maintainer's attention on
2026-12-14 and was not obtained, because the run that needed it had
also told him to go away.

The verdict text no longer ends by asking a person what they saw.
Given `--shots` it points at the frame; without it, it says plainly
that the reading was **not taken** and names the flag — rather than
leaving a blank that a later reader could mistake for a pass.

## 2026-12-19 — round `a`, first leg: a non-match is drawn, and costs nothing

`nu spike/p3/finger-rounds.nu a --yes --bin target/release/auroval-lock
--patience 240 --shots …` — the first run of the lockout rounds, and the
first to carry `--shots` (added to this harness today, after grim was
proven on 2026-12-17).

What it measured:

```
no-match lines       1
armings              1
unlocked by password true
faillock rows        1 -> 1

screen: or press your finger
screen: finger not recognised — 4 left
```

The notice was **drawn**, not merely set: `spike/p3/evidence/
2026-12-19-l16-no-match.png` shows `finger not recognised — 4 left` in
red under the password field, with the counter at 4 of 5 — correct for
one spent scan. That is L16's user-facing half, photographed.

**The round is NOT complete.** It asks for THREE non-matches; one was
given, then the password. One press cannot separate "a non-match never
reaches `pam_faillock`" from "it reaches it, but stayed under `deny=3`",
and that distinction is the whole of L15. The tally reading below is
therefore evidence for n=1 only.

Two incidental readings, both worth keeping:

- The baseline was **1 row, not 0** — the first non-empty tally seen in
  this spike; origin not established (an earlier killed locker or a
  mistyped password). It makes the assertion weaker in form (1 -> 1
  rather than 0 -> 0) but not in substance: a row added by the scan
  would have read 2, since the read happens before `authsucc` lands.
- Reading `faillock` again a minute later showed **zero rows**: his
  correct password cleared the pre-existing row, as `system-auth`'s
  `pam_faillock authsucc` is supposed to. That also means **a round that
  ends in a correct password destroys its own tally evidence** — the
  before/after pair has to straddle the scans, not the unlock, which is
  what this harness already does.

### Correction, same day: it was the ENROLLED finger

He could not read the round's instructions — I printed them and started
the lock in the same turn, so the screen went dark about five seconds
later — and the one press was his **right index**, the enrolled finger,
not the wrong finger the round asks for.

So the entry above measures something other than what it set out to:

- **The L15 leg is unaffected.** A `verify-no-match` is a non-match
  whatever skin produced it, and it added no tally row. Still n=1.
- **The L16 frame is unaffected.** `finger not recognised — 4 left` was
  drawn, and the counter was right.
- **The round's premise is void.** "Any finger that is not the enrolled
  one" was not tested at all. Round `a` has to be run again, properly,
  all three presses.
- **One unplanned reading, and it belongs to round `e`:** a press of the
  ENROLLED finger came back `verify-no-match`, not `verify-retry-scan`.
  Round `e` assumes a poor press of the right finger yields `press
  again` and does not spend the cap. At least sometimes it does not —
  it spends one. Round `e` should expect a mixture and count both.

The harness now counts its lock-screen countdown down from 15 instead of
sleeping 5 silent seconds, but the countdown is not the fix: the fix is
that the run starts in the turn after he answers, never in the same one.
