//! Shared single-thread, generation-keyed deadline watchdog.
//!
//! Inspired by Obscura's `cdp_watchdog`: one long-lived background thread bounds
//! concurrent in-flight operations without spawning a thread per command. Each
//! armed slot gets a monotonic generation ID so concurrent callers never
//! overwrite each other's deadlines.

use std::collections::HashMap;
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

struct Slot {
    deadline: Instant,
    on_timeout: Arc<dyn Fn() + Send + Sync>,
}

struct Inner {
    next_id: u64,
    slots: HashMap<u64, Slot>,
}

/// Manages concurrent operation deadlines on a single background thread.
pub struct Watchdog {
    state: Arc<(Mutex<Inner>, Condvar)>,
}

impl Watchdog {
    /// Creates a watchdog backed by a single named daemon thread.
    pub fn new(thread_name: &'static str) -> Self {
        let state = Arc::new((
            Mutex::new(Inner {
                next_id: 0,
                slots: HashMap::new(),
            }),
            Condvar::new(),
        ));
        let worker_state = Arc::clone(&state);
        let _ = thread::Builder::new()
            .name(thread_name.into())
            .spawn(move || run_worker(worker_state));
        Self { state }
    }

    /// Arms a deadline and returns a RAII guard that disarms automatically on drop.
    pub fn arm_guard<F>(&self, timeout: Duration, on_timeout: F) -> WatchdogGuard<'_>
    where
        F: Fn() + Send + Sync + 'static,
    {
        let id = self.arm(timeout, Arc::new(on_timeout));
        WatchdogGuard { watchdog: self, id }
    }

    /// Arms a deadline callback and returns its unique generation ID.
    pub fn arm(&self, timeout: Duration, on_timeout: Arc<dyn Fn() + Send + Sync>) -> u64 {
        let deadline = Instant::now() + timeout;
        let (lock, cvar) = &*self.state;
        let mut inner = lock.lock().unwrap_or_else(|e| e.into_inner());
        inner.next_id = inner.next_id.wrapping_add(1).max(1);
        let id = inner.next_id;
        let wake = inner
            .slots
            .values()
            .map(|s| s.deadline)
            .min()
            .is_none_or(|earliest| deadline < earliest);
        inner.slots.insert(id, Slot { deadline, on_timeout });
        if wake {
            cvar.notify_one();
        }
        id
    }

    /// Cancels an armed slot if it has not yet fired.
    pub fn disarm(&self, id: u64) {
        let (lock, _) = &*self.state;
        let mut inner = lock.lock().unwrap_or_else(|e| e.into_inner());
        inner.slots.remove(&id);
    }

    /// Returns the number of currently armed slots.
    #[cfg(test)]
    pub fn active_count(&self) -> usize {
        let (lock, _) = &*self.state;
        lock.lock().unwrap_or_else(|e| e.into_inner()).slots.len()
    }
}

/// Disarms its watchdog slot when dropped.
pub struct WatchdogGuard<'a> {
    watchdog: &'a Watchdog,
    id: u64,
}

impl Drop for WatchdogGuard<'_> {
    fn drop(&mut self) {
        self.watchdog.disarm(self.id);
    }
}

/// Shared process-wide watchdog instance for zero-paint workers and sidecar I/O.
pub fn global() -> &'static Watchdog {
    static GLOBAL: OnceLock<Watchdog> = OnceLock::new();
    GLOBAL.get_or_init(|| Watchdog::new("kestrel-watchdog"))
}

fn run_worker(state: Arc<(Mutex<Inner>, Condvar)>) {
    let (lock, cvar) = &*state;
    loop {
        let expired: Vec<Arc<dyn Fn() + Send + Sync>> = {
            let mut inner = lock.lock().unwrap_or_else(|e| e.into_inner());
            loop {
                let now = Instant::now();
                let mut due_ids = Vec::new();
                let mut next_deadline: Option<Instant> = None;

                for (&id, slot) in &inner.slots {
                    if slot.deadline <= now {
                        due_ids.push(id);
                    } else if next_deadline.is_none_or(|d| slot.deadline < d) {
                        next_deadline = Some(slot.deadline);
                    }
                }

                if !due_ids.is_empty() {
                    break due_ids
                        .into_iter()
                        .filter_map(|id| inner.slots.remove(&id).map(|s| s.on_timeout))
                        .collect();
                }

                inner = match next_deadline {
                    Some(deadline) => {
                        let wait = deadline.saturating_duration_since(now);
                        cvar.wait_timeout(inner, wait)
                            .unwrap_or_else(|e| e.into_inner())
                            .0
                    }
                    None => cvar.wait(inner).unwrap_or_else(|e| e.into_inner()),
                };
            }
        };

        // Run callbacks outside the mutex so a callback cannot deadlock `arm`/`disarm`.
        for cb in expired {
            let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| cb()));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};

    #[test]
    fn fires_on_timeout_and_skips_disarmed_slot() {
        let wd = Watchdog::new("kestrel-watchdog-test");
        let fired_slow = Arc::new(AtomicBool::new(false));
        let fired_cancelled = Arc::new(AtomicBool::new(false));

        let slow_flag = Arc::clone(&fired_slow);
        let _slow = wd.arm_guard(Duration::from_millis(60), move || {
            slow_flag.store(true, Ordering::SeqCst);
        });

        let cancel_flag = Arc::clone(&fired_cancelled);
        let cancelled = wd.arm_guard(Duration::from_millis(20), move || {
            cancel_flag.store(true, Ordering::SeqCst);
        });
        drop(cancelled);

        thread::sleep(Duration::from_millis(140));
        assert!(fired_slow.load(Ordering::SeqCst), "armed slot must fire");
        assert!(!fired_cancelled.load(Ordering::SeqCst), "disarmed slot must not fire");
        assert_eq!(wd.active_count(), 0);
    }

    #[test]
    fn concurrent_slots_do_not_clobber_each_other() {
        let wd = Watchdog::new("kestrel-watchdog-concurrent-test");
        let count = Arc::new(AtomicUsize::new(0));
        let mut guards = Vec::new();
        for ms in [30u64, 50, 70] {
            let c = Arc::clone(&count);
            guards.push(wd.arm_guard(Duration::from_millis(ms), move || {
                c.fetch_add(1, Ordering::SeqCst);
            }));
        }
        assert_eq!(wd.active_count(), 3);
        thread::sleep(Duration::from_millis(180));
        drop(guards);
        assert_eq!(count.load(Ordering::SeqCst), 3);
        assert_eq!(wd.active_count(), 0);
    }

    #[test]
    fn panicking_callback_does_not_kill_watchdog_thread() {
        let wd = Watchdog::new("kestrel-watchdog-panic-test");
        let survived = Arc::new(AtomicBool::new(false));
        let _g1 = wd.arm_guard(Duration::from_millis(15), || panic!("callback panic"));
        let flag = Arc::clone(&survived);
        let _g2 = wd.arm_guard(Duration::from_millis(50), move || {
            flag.store(true, Ordering::SeqCst);
        });
        thread::sleep(Duration::from_millis(140));
        assert!(survived.load(Ordering::SeqCst));
    }
}
