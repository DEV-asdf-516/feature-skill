//! Shares the observations of the refresh loop with phones: one list text for all, check messages and
//! one refresh at a time. Without a subscription it builds and sends nothing.

use std::collections::BTreeSet;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use feature_watch_core::detail::{feature_cost, run_record};
use feature_watch_core::observe::Snapshot;
use tokio::sync::watch;
use tokio::time::timeout;

use super::Limits;
use super::view::{List, detail_text, run_tag};
use crate::watch::{Observed, Watch};

/// What every subscription reads. Only the latest value exists, so a slow phone skips older lists.
#[derive(Default)]
struct Feed {
    list: Option<NumberedList>,
    seen: Option<Seen>,
    checks: u64,
    /// Subscriptions with a lower id have ended.
    first_open: u64,
}

/// Which observation a message is about. A higher number is a later observation of the same hub.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Seen {
    pub number: u64,
    pub observed_at: SystemTime,
}

impl Seen {
    fn of(observed: &Observed) -> Seen {
        Seen {
            number: observed.number,
            observed_at: observed.snapshot.observed_at,
        }
    }
}

struct NumberedList {
    number: u64,
    text: Arc<str>,
}

/// The list the subscriptions have, with the snapshot it was last compared with.
struct Cached {
    snapshot: Arc<Snapshot>,
    list: List,
    text: Arc<str>,
}

#[derive(Default)]
struct State {
    /// Ids of the open subscriptions; the lowest is the oldest.
    open: BTreeSet<u64>,
    next_id: u64,
    cached: Option<Cached>,
    lists: u64,
    last_to_all: Option<SystemTime>,
    last_wake: Option<Wake>,
}

/// The latest wake for refreshes, which every refresh shares until it is answered.
struct Wake {
    at: Instant,
    /// An observation from this time on answers it.
    since: SystemTime,
    answered: bool,
}

#[derive(Default)]
struct Counters {
    lists_built: AtomicU64,
    lists_serialized: AtomicU64,
    events_sent: AtomicU64,
    details_read: AtomicU64,
    wakes_sent: AtomicU64,
}

/// Work done since the start.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Stats {
    pub lists_built: u64,
    pub lists_serialized: u64,
    pub events_sent: u64,
    pub details_read: u64,
    pub wakes_sent: u64,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Message {
    List { seen: Seen, text: Arc<str> },
    Check { seen: Seen },
}

/// The latest observation as a phone gets it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Current {
    pub seen: Seen,
    pub text: Arc<str>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Refreshed {
    pub current: Option<Current>,
    pub pending: bool,
}

/// Lock order: the hub state, then Watch. The wake runs without a lock, because it may publish.
pub struct Hub {
    watch: Arc<Watch>,
    wake: Box<dyn Fn() + Send + Sync>,
    limits: Limits,
    /// Start of this hub in milliseconds; tells its observation numbers from those of another run of
    /// the app. It is no order, because the clock may go back.
    epoch: u64,
    state: Mutex<State>,
    feed: watch::Sender<Feed>,
    /// Observation time of the latest publish; waiting refreshes read it.
    published: watch::Sender<Option<SystemTime>>,
    counters: Counters,
}

fn count(counter: &AtomicU64) {
    counter.fetch_add(1, Ordering::Relaxed);
}

impl Hub {
    pub fn new(
        watch: Arc<Watch>,
        wake: impl Fn() + Send + Sync + 'static,
        limits: Limits,
    ) -> Arc<Hub> {
        let started = SystemTime::now().duration_since(UNIX_EPOCH);
        Arc::new(Hub {
            watch,
            epoch: started.map_or(0, |since| since.as_millis() as u64),
            wake: Box::new(wake),
            limits,
            state: Mutex::default(),
            feed: watch::Sender::new(Feed::default()),
            published: watch::Sender::new(None),
            counters: Counters::default(),
        })
    }

    pub fn limits(&self) -> Limits {
        self.limits
    }

    pub fn epoch(&self) -> u64 {
        self.epoch
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Hands over the observation the refresh loop just made.
    pub fn publish(&self, now: SystemTime) {
        let observed_at = self.watch.latest().map(|s| s.observed_at);
        {
            let mut state = self.lock();
            if let Some(wake) = &mut state.last_wake {
                wake.answered |= observed_at.is_some_and(|at| at >= wake.since);
            }
            if !state.open.is_empty() {
                self.renew(&mut state, now);
            }
        }
        self.published.send_replace(observed_at);
    }

    /// Brings the shared list up to the latest snapshot and sends it when its content changed. Does
    /// nothing for a snapshot it has seen.
    fn renew(&self, state: &mut State, now: SystemTime) -> Option<Current> {
        let observed = self.watch.latest_observed()?;
        let seen = Seen::of(&observed);
        let snapshot = observed.snapshot;
        if let Some(cached) = &state.cached
            && Arc::ptr_eq(&cached.snapshot, &snapshot)
        {
            let text = cached.text.clone();
            return Some(Current { seen, text });
        }
        let list = self.build(&snapshot);
        if let Some(cached) = &mut state.cached
            && cached.list == list
        {
            cached.snapshot = snapshot;
            self.feed.send_if_modified(|feed| {
                feed.seen = Some(seen);
                false
            });
            let text = cached.text.clone();
            return Some(Current { seen, text });
        }
        let text = self.serialize(&list);
        state.lists += 1;
        state.last_to_all = Some(now);
        state.cached = Some(Cached {
            snapshot,
            list,
            text: text.clone(),
        });
        self.feed.send_modify(|feed| {
            feed.seen = Some(seen);
            feed.list = Some(NumberedList {
                number: state.lists,
                text: text.clone(),
            });
        });
        Some(Current { seen, text })
    }

    fn build(&self, snapshot: &Snapshot) -> List {
        count(&self.counters.lists_built);
        List::of(snapshot)
    }

    fn serialize(&self, list: &List) -> Arc<str> {
        count(&self.counters.lists_serialized);
        list.to_text().into()
    }

    /// Sends the time of the latest observation when all subscriptions were without a message for the
    /// limit. A clock that went backwards counts as due.
    pub fn check(&self, now: SystemTime) {
        let mut state = self.lock();
        let due = state.last_to_all.is_none_or(|at| {
            now.duration_since(at)
                .map_or(true, |since| since >= self.limits.check_after)
        });
        if state.cached.is_none() || !due {
            return;
        }
        state.last_to_all = Some(now);
        self.feed.send_modify(|feed| feed.checks += 1);
    }

    /// Opens a subscription; one above the limit ends the oldest.
    pub fn subscribe(self: &Arc<Self>, now: SystemTime) -> Subscription {
        let mut state = self.lock();
        let id = state.next_id;
        state.next_id += 1;
        state.open.insert(id);
        if state.open.len() > self.limits.streams
            && let Some(oldest) = state.open.pop_first()
        {
            self.feed.send_modify(|feed| feed.first_open = oldest + 1);
        }
        self.renew(&mut state, now);
        let feed = self.feed.subscribe();
        let checks = feed.borrow().checks;
        Subscription {
            hub: self.clone(),
            id,
            feed,
            list: 0,
            checks,
        }
    }

    fn release(&self, id: u64) {
        let mut state = self.lock();
        if state.open.remove(&id) && state.open.is_empty() {
            state.cached = None;
            self.feed.send_modify(|feed| feed.list = None);
        }
    }

    /// Ends every subscription and releases the shared list.
    pub fn close_all(&self) {
        let mut state = self.lock();
        state.open.clear();
        state.cached = None;
        self.feed.send_modify(|feed| {
            feed.list = None;
            feed.first_open = state.next_id;
        });
    }

    /// The latest observation; None before the first one. Never observes.
    pub fn current(&self) -> Option<Current> {
        {
            let mut state = self.lock();
            if !state.open.is_empty() {
                return self.renew(&mut state, SystemTime::now());
            }
        }
        let observed = self.watch.latest_observed()?;
        Some(Current {
            seen: Seen::of(&observed),
            text: self.serialize(&self.build(&observed.snapshot)),
        })
    }

    /// Answers with an observation that is recent or made for this refresh, which all devices share;
    /// after the wait limit with the latest one as pending.
    pub async fn refresh(&self) -> Refreshed {
        // Before the age is judged, so that no publish in between is missed.
        let mut published = self.published.subscribe();
        let now = SystemTime::now();
        let recent = self.watch.latest().is_some_and(|s| {
            now.duration_since(s.observed_at)
                .is_ok_and(|age| age <= self.limits.reuse)
        });
        if recent {
            return Refreshed {
                current: self.current(),
                pending: false,
            };
        }
        let since = self.request_observation(now);
        let observed = async {
            while published.changed().await.is_ok() {
                if published.borrow_and_update().is_some_and(|at| at >= since) {
                    return true;
                }
            }
            false
        };
        let answered = timeout(self.limits.refresh_wait, observed).await;
        Refreshed {
            current: self.current(),
            pending: answered != Ok(true),
        }
    }

    /// Wakes the refresh loop unless a refresh did so within the interval or still waits for its
    /// observation, which may take longer than the refresh and the interval. Returns the time from which
    /// an observation answers the shared refresh.
    fn request_observation(&self, now: SystemTime) -> SystemTime {
        {
            let mut state = self.lock();
            if let Some(wake) = &state.last_wake {
                // After a clock that went backwards the time of the wake is still to come, and no
                // observation may reach it.
                let waiting = !wake.answered && wake.since <= now;
                if waiting || wake.at.elapsed() < self.limits.wake_interval {
                    return wake.since.min(now);
                }
            }
            state.last_wake = Some(Wake {
                at: Instant::now(),
                since: now,
                answered: false,
            });
        }
        count(&self.counters.wakes_sent);
        (self.wake)();
        now
    }

    /// Cost and recent history of a run the latest observation shows. None for any other key or tag,
    /// before any file is read, and for a run that was replaced before its files were read to the end,
    /// also when no observation has seen the new run yet.
    pub fn detail(&self, key: &str, run: &str) -> Option<String> {
        let snapshot = self.showing(key, run)?;
        let feature = snapshot.features.iter().find(|f| f.key == key)?;
        count(&self.counters.details_read);
        let cost = feature_cost(&snapshot, key)?;
        // Read last, so that a run which began before the cost was read is found here.
        let record = run_record(&snapshot, key)?;
        if record.run_id != feature.state.run_id {
            return None;
        }
        self.showing(key, run)?;
        Some(detail_text(key, run, &cost, record.history.as_deref()))
    }

    /// The latest snapshot when it shows this run; a feature without a tag matches no request.
    fn showing(&self, key: &str, run: &str) -> Option<Arc<Snapshot>> {
        let snapshot = self.watch.latest()?;
        let feature = snapshot.features.iter().find(|f| f.key == key)?;
        let shown = run_tag(&snapshot, feature)? == run;
        shown.then_some(snapshot)
    }

    pub fn stats(&self) -> Stats {
        let read = |counter: &AtomicU64| counter.load(Ordering::Relaxed);
        Stats {
            lists_built: read(&self.counters.lists_built),
            lists_serialized: read(&self.counters.lists_serialized),
            events_sent: read(&self.counters.events_sent),
            details_read: read(&self.counters.details_read),
            wakes_sent: read(&self.counters.wakes_sent),
        }
    }
}

/// One open stream. Dropping it closes it; the last one to go releases the shared list.
pub struct Subscription {
    hub: Arc<Hub>,
    id: u64,
    feed: watch::Receiver<Feed>,
    /// Number of the list last returned; 0 before any.
    list: u64,
    checks: u64,
}

impl Subscription {
    /// The next message: the current list first, then each latest list not returned yet or a check.
    /// None when the hub ended the subscription.
    pub async fn next(&mut self) -> Option<Message> {
        loop {
            if let Some(message) = self.unsent()? {
                count(&self.hub.counters.events_sent);
                return Some(message);
            }
            self.feed.changed().await.ok()?;
        }
    }

    /// None when the subscription has ended, Some(None) when there is nothing to send yet.
    fn unsent(&mut self) -> Option<Option<Message>> {
        let feed = self.feed.borrow_and_update();
        if self.id < feed.first_open {
            return None;
        }
        let (Some(list), Some(seen)) = (&feed.list, feed.seen) else {
            return Some(None);
        };
        let checked = std::mem::replace(&mut self.checks, feed.checks) != feed.checks;
        if self.list != list.number {
            self.list = list.number;
            let text = list.text.clone();
            return Some(Some(Message::List { seen, text }));
        }
        Some(checked.then_some(Message::Check { seen }))
    }
}

impl Drop for Subscription {
    fn drop(&mut self) {
        self.hub.release(self.id);
    }
}
