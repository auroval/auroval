//! N9's fingerprint route: `fprintd` over D-Bus, beside the PAM path and
//! never on the PAM stack.
//!
//! The decision is [`docs/decisions/n9-fingerprint-unlock.md`]; this file is
//! option A. Read that document first — in particular §"The collision", which
//! is why none of this goes through PAM, and §"The signal is spoofable", which
//! is the only part of this file that is a security control rather than
//! plumbing.
//!
//! **What this module may do, exhaustively.** It sends one value to the render
//! loop. The loop's only reaction to [`Event::Match`] is the same `release()`
//! that a PAM success calls. There is no other effect, no process spawned, no
//! file written and no PAM call anywhere in this file — that last is L15, and
//! it is kept by there being nothing here to keep it with.
//!
//! **Why `block_on` around the async API when N9 recommended the blocking
//! one.** The recommendation was about where the blocking happens: not on the
//! render thread. That still holds — this whole module runs on a worker and
//! talks to the loop through an `mpsc`, the same shape as `pam.rs`. What did
//! not survive the first attempt is the blocking *signal iterator*: L17's
//! 120-second bound and the loop's "disarm now" both need a wait that can be
//! cut short, and `zbus::blocking::MessageIterator` can only be waited on
//! forever. So the worker waits on *either* the next signal or a 200 ms tick,
//! which gives the deadline and the cancel flag one mechanism between them.
//! No crate was added to the tree for it; see `Cargo.toml`.
//!
//! **Why the window is a plain struct with no D-Bus in it.** [`Window::step`]
//! is the whole of L17 and it is a pure function of (what the reader said,
//! what time it is). That is deliberate, for the reason `may_submit` in
//! `lock.rs` is a free function: a brute-force bound this project chose
//! itself has to be testable without the hardware that motivated it.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

/// How many *non-matches* close the window. L17.
///
/// Five, and the reasoning is in N9 §"The cap, and what rearms it": three is
/// `pam_faillock`'s number and borrowing it would make these two counters
/// look like one, which is the single confusion this design exists to avoid.
/// Five is also past the honest false-reject range of a press reader on a dry
/// finger, and this device needed six good presses to enrol — a cap below the
/// enrolment's own count distrusts the hardware more than the enrolment did.
pub const CAP: u32 = 5;

/// How long the window stays open whether or not anything is pressed. L17.
///
/// This is the half of L17 that is not a nuisance-versus-security trade. The
/// cap alone is spent only by presses, so an idle lock in an empty room would
/// hold the `fprintd` claim — reader lit, every other consumer refused — for
/// as long as the screen is up. 120 seconds is a round number comfortably
/// past someone walking to the desk and pressing.
pub const WINDOW: Duration = Duration::from_secs(120);

const BUS_NAME: &str = "net.reactivated.Fprint";
const MANAGER_PATH: &str = "/net/reactivated/Fprint/Manager";
const MANAGER_IFACE: &str = "net.reactivated.Fprint.Manager";
const DEVICE_IFACE: &str = "net.reactivated.Fprint.Device";

/// What the render loop learns from the reader. One per `try_recv`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Event {
    /// Claimed and listening. L18's "the screen says what the reader is
    /// doing" starts here, and nothing before it should claim a reader exists.
    Listening,
    /// There is no usable reader, and this is not a security event.
    ///
    /// No `fprintd`, no device, a claim refused by polkit, a bus that will not
    /// connect. **This is L16's whole point**: the password path has not been
    /// touched, so the only correct reaction is to say so once and carry on.
    Unusable(String),
    /// The reader wants that press again — `done = false`. Nothing has been
    /// decided and the window is still open. Never counted against [`CAP`]:
    /// N9 is explicit that `done = true` and `done = false` must not share a
    /// counter.
    Retry(String),
    /// A press that was a complete attempt and did not match. Counted.
    NoMatch {
        /// Presses left before the cap closes the window, for L18.
        left: u32,
    },
    /// A match. The loop's reaction is `release()` and nothing else.
    Match,
    /// The window is shut and will not reopen until a key press rearms it.
    Closed(Closed),
    /// **L19 fired: a `VerifyStatus` was dropped because its sender does not
    /// own `net.reactivated.Fprint`.**
    ///
    /// This is not a reader problem and not a user's problem. On a locked
    /// desktop every background process of the session can send to the system
    /// bus, so a signal arriving from anywhere else is a process of this user
    /// trying to open this screen. It is surfaced rather than merely dropped
    /// because a silently-dropped attack leaves no trace of itself anywhere.
    Refused {
        /// The unique name it came from, or `"(none)"`.
        sender: String,
    },
}

/// Why a window shut.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Closed {
    /// [`CAP`] non-matches.
    Cap,
    /// [`WINDOW`] elapsed. Reached by an idle screen, which is the case this
    /// bound exists for.
    Expired,
    /// The loop asked — a password unlocked the screen, or a key press is
    /// about to rearm.
    Asked,
    /// `fprintd` said something that ends a window on its own: the device
    /// disconnected, or an error that is not a verdict.
    Ended(String),
}

/// L17's bound, as a value with no D-Bus in it.
#[derive(Debug)]
pub struct Window {
    no_matches: u32,
    deadline: Instant,
}

/// What [`Window::step`] decided.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Step {
    /// Unlock. The only value in this module that reaches `release()`.
    Unlock,
    /// Still open. Carries what to tell the user, if anything.
    Open(Option<String>),
    /// One complete attempt, not a match, window still open.
    Counted { left: u32 },
    /// Shut.
    Shut(Closed),
}

impl Window {
    /// Open a window that expires [`WINDOW`] after `now`.
    pub fn opened_at(now: Instant) -> Self {
        Self {
            no_matches: 0,
            deadline: now + WINDOW,
        }
    }

    /// Has the time bound run out?
    ///
    /// Separate from [`step`](Self::step) because the expiry has to be
    /// noticed with no signal arriving at all — an empty room produces no
    /// presses, which is exactly the case the bound is for.
    pub fn expired(&self, now: Instant) -> bool {
        now >= self.deadline
    }

    /// Fold one `VerifyStatus` into the window.
    ///
    /// `result` is `fprintd`'s string and `done` is its boolean, passed
    /// through rather than pre-interpreted so that the mapping from status to
    /// verdict lives in one readable place and can be tested against the
    /// strings the daemon actually sends.
    pub fn step(&mut self, result: &str, done: bool, now: Instant) -> Step {
        // The time bound wins over a press that arrives after it. Without
        // this, a press landing in the same millisecond as the expiry would
        // be judged against a window that is already over.
        if self.expired(now) {
            return Step::Shut(Closed::Expired);
        }

        // `done = false` is the reader saying *that press was not usable*.
        // It is not an attempt and must not touch the counter.
        if !done {
            return Step::Open(retry_text(result));
        }

        match result {
            "verify-match" => Step::Unlock,
            "verify-no-match" => {
                self.no_matches += 1;
                if self.no_matches >= CAP {
                    Step::Shut(Closed::Cap)
                } else {
                    Step::Counted {
                        left: CAP - self.no_matches,
                    }
                }
            }
            // `done = true` and not a verdict: the device went away, or
            // `fprintd` gave up. Ends the window; L16 is what makes it
            // survivable, because the password field never knew.
            other => Step::Shut(Closed::Ended(other.to_string())),
        }
    }
}

/// What to say about a press that was not usable, or nothing.
///
/// Deliberately short and deliberately not naming a finger — N9 settled that
/// the screen never says which finger is enrolled.
fn retry_text(result: &str) -> Option<String> {
    Some(
        match result {
            "verify-retry-scan" => "press again",
            "verify-swipe-too-short" => "press again, hold it still",
            "verify-finger-not-centered" => "centre your finger",
            "verify-remove-and-retry" => "lift your finger and press again",
            _ => return None,
        }
        .to_string(),
    )
}

/// **L19.** Is this signal from the process that owns `net.reactivated.Fprint`?
///
/// The system bus lets any process *send* to that name; only root may *own*
/// it. So a match rule on interface and path alone would accept a
/// `("verify-match", true)` from any process of this user — a one-line unlock,
/// the same class of hole as the `AUROVAL_LOCK_PAM_SERVICE` override an
/// adversarial review found on 2026-11-09.
///
/// Both unknowns are refusals, and that is the whole of the function: a signal
/// with no sender is refused, and a signal arriving while the owner is
/// unresolved is refused. Neither is treated as "probably fine" — on this path
/// the cost of a wrong yes is the screen opening for somebody else, and the
/// cost of a wrong no is one press that has to be repeated.
pub fn believe(sender: Option<&str>, owner: Option<&str>) -> bool {
    match (sender, owner) {
        (Some(s), Some(o)) => s == o,
        _ => false,
    }
}

/// A handle on an armed window, held by the render loop.
///
/// Dropping it tells the worker to stop, which releases the device. That
/// matters more than it looks: a claim this process forgot to release is a
/// reader no other consumer can use until this process exits.
pub struct Armed {
    cancel: Arc<AtomicBool>,
}

impl Armed {
    /// Ask the worker to stop. Idempotent, and safe to call on a worker that
    /// has already finished.
    pub fn disarm(&self) {
        self.cancel.store(true, Ordering::SeqCst);
    }
}

impl Drop for Armed {
    fn drop(&mut self) {
        self.disarm();
    }
}

/// Arm the reader: claim the device and open one window.
///
/// Returns immediately. Everything else arrives on `tx`, and the window ends
/// itself — **it never rearms.** That is the rest of L17: this function is the
/// only way a window opens, and the render loop calls it from a key press and
/// from the moment the lock is taken, nowhere else.
pub fn arm(user: String, tx: std::sync::mpsc::Sender<Event>) -> Armed {
    let cancel = Arc::new(AtomicBool::new(false));
    let flag = Arc::clone(&cancel);

    std::thread::spawn(move || {
        let reason = zbus::block_on(verify(&user, &tx, &flag));
        if let Some(r) = reason {
            // A send that fails means the loop is gone, which is the ordinary
            // shutdown path. Same reasoning as the PAM worker's `let _ =`.
            let _ = tx.send(r);
        }
    });

    Armed { cancel }
}

/// The worker's whole life: claim, listen, release.
///
/// Returns the one last [`Event`] to send, if any. Every `?`-shaped failure in
/// here becomes [`Event::Unusable`] rather than a panic or a retry, because
/// L16 says the reader being absent, busy or broken is an ordinary state of
/// this machine and not an incident.
async fn verify(
    user: &str,
    tx: &std::sync::mpsc::Sender<Event>,
    cancel: &AtomicBool,
) -> Option<Event> {
    let conn = match zbus::Connection::system().await {
        Ok(c) => c,
        Err(e) => return Some(Event::Unusable(format!("no system bus: {e}"))),
    };

    let dbus = match zbus::fdo::DBusProxy::new(&conn).await {
        Ok(d) => d,
        Err(e) => return Some(Event::Unusable(format!("no bus driver: {e}"))),
    };

    // **This call comes first because it is what starts `fprintd`.**
    //
    // `fprintd.service` is `Type=dbus`, so on an idle machine the name
    // `net.reactivated.Fprint` has no owner at all and the daemon is not
    // running. A *method call* on the well-known name is what makes
    // `dbus-daemon` activate it; `GetNameOwner` is not a method call on that
    // name and activates nothing, so resolving the owner first and giving up
    // when it is absent means giving up almost every time.
    //
    // That is exactly what this code did until 2026-12-13, when a
    // suspend/resume run (`spike/p3/suspend-round.nu`) locked a screen on an
    // idle machine and reported `fprintd is not on the bus`. The old comment
    // here said that case was indistinguishable from "not installed" and
    // treated the two as the same thing. They are not: one is a machine
    // without a reader, the other is every machine with one that nobody has
    // touched for a minute. Every earlier run in this feature's life had
    // happened to work because a `busctl` probe had just woken the daemon.
    let device = match default_device(&conn).await {
        Ok(p) => p,
        Err(e) => return Some(Event::Unusable(e)),
    };

    // Resolve the owner before anything is believed, and after the call that
    // guarantees there is an owner to resolve. This is the first half of
    // L19; the second half is `believe` on every signal, and the third is
    // re-resolving on `NameOwnerChanged` below. The order change above does
    // not weaken any of the three: the match rules are installed after this
    // point, so no signal can be received -- let alone believed -- before
    // the owner is known.
    let name = match zbus::names::BusName::try_from(BUS_NAME) {
        Ok(n) => n,
        Err(e) => return Some(Event::Unusable(format!("bad bus name: {e}"))),
    };
    let mut owner: Option<String> = match dbus.get_name_owner(name.clone()).await {
        Ok(o) => Some(o.as_str().to_string()),
        // Reachable now only if `fprintd` left the bus between the call above
        // and this one, which is a race rather than a configuration.
        Err(e) => return Some(Event::Unusable(format!("fprintd left the bus: {e}"))),
    };

    let dev = match zbus::Proxy::new(&conn, BUS_NAME, device.clone(), DEVICE_IFACE).await {
        Ok(p) => p,
        Err(e) => return Some(Event::Unusable(format!("no device proxy: {e}"))),
    };

    // The match rules go on before `VerifyStart`, so that a reader fast
    // enough to answer during the call cannot answer into a stream that does
    // not exist yet.
    //
    // The sender is pinned in the rule *as well as* checked in code. The rule
    // is the cheap half and the check is the half that is tested: a rule I
    // got subtly wrong fails open, and `believe` is what stops that being an
    // unlock.
    let status_rule = match zbus::MatchRule::builder()
        .msg_type(zbus::message::Type::Signal)
        .interface(DEVICE_IFACE)
        .and_then(|b| b.member("VerifyStatus"))
        .and_then(|b| b.path(device.clone()))
        .and_then(|b| b.sender(owner.clone().unwrap_or_default()))
    {
        Ok(b) => b.build(),
        Err(e) => return Some(Event::Unusable(format!("bad match rule: {e}"))),
    };
    let owner_rule = match zbus::MatchRule::builder()
        .msg_type(zbus::message::Type::Signal)
        .interface("org.freedesktop.DBus")
        .and_then(|b| b.member("NameOwnerChanged"))
        .and_then(|b| b.arg(0, BUS_NAME))
    {
        Ok(b) => b.build(),
        Err(e) => return Some(Event::Unusable(format!("bad match rule: {e}"))),
    };

    let mut stream = zbus::MessageStream::from(&conn);
    for rule in [status_rule, owner_rule] {
        if let Err(e) = dbus.add_match_rule(rule).await {
            return Some(Event::Unusable(format!("cannot watch the reader: {e}")));
        }
    }

    // `Claim` with the user this process already resolved from
    // `getpwuid(getuid())`. Claiming for anybody else is `auth_admin_keep` in
    // fprintd's own polkit policy, which is L3 enforced by someone else's
    // file -- and this code never tries, so the prompt a locked screen could
    // not show is never raised.
    if let Err(e) = dev.call::<_, _, ()>("Claim", &(user,)).await {
        return Some(Event::Unusable(format!("reader is busy or refused: {e}")));
    }

    // From here on the device is ours and every exit must release it.
    let out = listen(&dev, &mut stream, tx, cancel, &mut owner, &dbus, name).await;
    let _ = dev.call::<_, _, ()>("VerifyStop", &()).await;
    let _ = dev.call::<_, _, ()>("Release", &()).await;
    out
}

/// `GetDefaultDevice`, with its two failures told apart.
async fn default_device(
    conn: &zbus::Connection,
) -> Result<zbus::zvariant::OwnedObjectPath, String> {
    let mgr = zbus::Proxy::new(conn, BUS_NAME, MANAGER_PATH, MANAGER_IFACE)
        .await
        .map_err(|e| format!("no fprintd manager: {e}"))?;
    mgr.call::<_, _, zbus::zvariant::OwnedObjectPath>("GetDefaultDevice", &())
        .await
        .map_err(|e| format!("no fingerprint reader: {e}"))
}

/// `VerifyStart`, then one window's worth of signals.
#[allow(clippy::too_many_arguments)]
async fn listen(
    dev: &zbus::Proxy<'_>,
    stream: &mut zbus::MessageStream,
    tx: &std::sync::mpsc::Sender<Event>,
    cancel: &AtomicBool,
    owner: &mut Option<String>,
    dbus: &zbus::fdo::DBusProxy<'_>,
    name: zbus::names::BusName<'_>,
) -> Option<Event> {
    use futures_lite::StreamExt;

    // `"any"` -- N9 settled that the locker never names a finger, because a
    // screen that says "use your right index" is a screen that leaks which
    // finger is enrolled.
    if let Err(e) = dev.call::<_, _, ()>("VerifyStart", &("any",)).await {
        return Some(Event::Unusable(format!("the reader would not start: {e}")));
    }

    let mut window = Window::opened_at(Instant::now());
    if tx.send(Event::Listening).is_err() {
        return None;
    }

    loop {
        if cancel.load(Ordering::SeqCst) {
            return Some(Event::Closed(Closed::Asked));
        }
        if window.expired(Instant::now()) {
            return Some(Event::Closed(Closed::Expired));
        }

        // Either the next signal or a tick. The tick is what makes the two
        // checks above reachable at all: fprintd sends nothing to an empty
        // room, and the deadline has to be noticed anyway.
        let next = futures_lite::future::or(async { Some(stream.next().await) }, async {
            async_io::Timer::after(Duration::from_millis(200)).await;
            None
        })
        .await;

        let msg = match next {
            // A tick. Round again and re-read the two bounds.
            None => continue,
            // The stream ended: the bus is gone. Not a verdict.
            Some(None) => return Some(Event::Closed(Closed::Ended("bus closed".into()))),
            Some(Some(Err(e))) => {
                return Some(Event::Closed(Closed::Ended(format!("bus error: {e}"))))
            }
            Some(Some(Ok(m))) => m,
        };

        let header = msg.header();
        let member = header.member().map(|m| m.as_str().to_string());

        // The owner changed under us. Re-resolve rather than trust the old
        // unique name -- that is the third half of L19, and without it a
        // restarted fprintd would have its signals refused forever while a
        // signal from the *previous* owner's recycled name would be believed.
        if member.as_deref() == Some("NameOwnerChanged") {
            *owner = dbus
                .get_name_owner(name.clone())
                .await
                .ok()
                .map(|o| o.as_str().to_string());
            continue;
        }
        if member.as_deref() != Some("VerifyStatus") {
            continue;
        }

        let sender = header.sender().map(|s| s.as_str().to_string());
        if !believe(sender.as_deref(), owner.as_deref()) {
            // Reported, not just dropped. A silent refusal leaves an attempt
            // on this path with no trace of itself anywhere.
            if tx
                .send(Event::Refused {
                    sender: sender.unwrap_or_else(|| "(none)".into()),
                })
                .is_err()
            {
                return None;
            }
            continue;
        }

        let Ok((result, done)) = msg.body().deserialize::<(String, bool)>() else {
            continue;
        };

        let event = match window.step(&result, done, Instant::now()) {
            Step::Unlock => Some(Event::Match),
            Step::Open(None) => None,
            Step::Open(Some(text)) => Some(Event::Retry(text)),
            Step::Counted { left } => Some(Event::NoMatch { left }),
            Step::Shut(why) => return Some(Event::Closed(why)),
        };
        if let Some(e) = event {
            if tx.send(e).is_err() {
                return None;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// L19, the whole of it, as a table. Every unknown is a refusal.
    #[test]
    fn only_the_name_owner_is_believed() {
        assert!(believe(Some(":1.42"), Some(":1.42")));
        assert!(
            !believe(Some(":1.99"), Some(":1.42")),
            "a signal from another process of this user is a one-line unlock \
             if this returns true"
        );
        assert!(
            !believe(None, Some(":1.42")),
            "a signal with no sender must be refused, not treated as the owner"
        );
        assert!(
            !believe(Some(":1.42"), None),
            "an unresolved owner must refuse, not fall back to accepting"
        );
        assert!(!believe(None, None));
    }

    #[test]
    fn the_cap_is_five_complete_attempts() {
        let now = Instant::now();
        let mut w = Window::opened_at(now);
        for left in [4, 3, 2, 1] {
            assert_eq!(
                w.step("verify-no-match", true, now),
                Step::Counted { left },
                "a non-match counts one and says how many are left"
            );
        }
        assert_eq!(
            w.step("verify-no-match", true, now),
            Step::Shut(Closed::Cap),
            "the fifth closes the window"
        );
    }

    /// The distinction N9 says must not share a counter.
    #[test]
    fn an_unusable_press_is_not_an_attempt() {
        let now = Instant::now();
        let mut w = Window::opened_at(now);
        for _ in 0..50 {
            assert_eq!(
                w.step("verify-retry-scan", false, now),
                Step::Open(Some("press again".into()))
            );
        }
        // Fifty bad presses later the cap is still untouched: the next five
        // complete attempts are all there.
        for left in [4, 3, 2, 1] {
            assert_eq!(w.step("verify-no-match", true, now), Step::Counted { left });
        }
        assert_eq!(
            w.step("verify-no-match", true, now),
            Step::Shut(Closed::Cap)
        );
    }

    #[test]
    fn a_match_unlocks_even_on_the_last_attempt() {
        let now = Instant::now();
        let mut w = Window::opened_at(now);
        for _ in 0..(CAP - 1) {
            w.step("verify-no-match", true, now);
        }
        assert_eq!(w.step("verify-match", true, now), Step::Unlock);
    }

    /// The time bound, which is the half that an empty room spends.
    #[test]
    fn the_window_closes_with_nothing_pressed() {
        let now = Instant::now();
        let w = Window::opened_at(now);
        assert!(!w.expired(now), "a window is open the instant it opens");
        assert!(!w.expired(now + WINDOW - Duration::from_millis(1)));
        assert!(
            w.expired(now + WINDOW),
            "120 seconds with no press must close it, or an idle lock holds \
             the claim for as long as the screen is up"
        );
    }

    #[test]
    fn a_press_after_the_deadline_is_not_judged() {
        let now = Instant::now();
        let mut w = Window::opened_at(now);
        assert_eq!(
            w.step("verify-match", true, now + WINDOW),
            Step::Shut(Closed::Expired),
            "the bound wins over a press that arrives after it"
        );
    }

    /// `done = true` with a result that is not a verdict ends the window.
    /// L16 is what makes this survivable, and this test is here so that a
    /// future `verify-disconnected` cannot quietly become an unlock.
    #[test]
    fn a_disconnect_ends_the_window_and_is_not_a_match() {
        let now = Instant::now();
        let mut w = Window::opened_at(now);
        assert_eq!(
            w.step("verify-disconnected", true, now),
            Step::Shut(Closed::Ended("verify-disconnected".into()))
        );
    }

    #[test]
    fn an_unknown_retry_status_says_nothing_rather_than_guessing() {
        let now = Instant::now();
        let mut w = Window::opened_at(now);
        assert_eq!(w.step("verify-something-new", false, now), Step::Open(None));
    }
}
