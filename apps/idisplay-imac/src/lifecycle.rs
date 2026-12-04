//! When the daemon configures the link and when it starts, stops and
//! restarts the video worker. Policy only: the supervisor in main.rs does the
//! work and reports what happened.
//!
//! The supervisor's loop is: report events (`observe_link`, `worker_exited`,
//! `shutdown`), stop the worker if `must_stop_worker`, then take every step
//! `next` hands out, then sleep until `deadline` or the next event.

use std::time::{Duration, Instant};

/// How long a failed step, or a worker that exited by itself, waits before
/// the next attempt.
pub const RETRY_DELAY: Duration = Duration::from_secs(1);

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Link {
    pub index: i32,
    /// Both administrative UP and carrier (LOWER_UP) are required.
    pub up: bool,
}

/// Startup work that `next` found due.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Step {
    /// Bring the interface up. Report success with `configured`.
    ConfigureLink,
    /// Find the DRM device and spawn the worker. Report success with
    /// `worker_started`.
    StartWorker,
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
enum Worker {
    #[default]
    Absent,
    Running,
    StopRequested,
}

#[derive(Default)]
pub struct Lifecycle {
    link: Option<Link>,
    configured: bool,
    worker: Worker,
    shutting_down: bool,
    /// The earliest moment for the next attempt. None is "now".
    link_retry: Option<Instant>,
    worker_retry: Option<Instant>,
}

impl Lifecycle {
    /// True when the link changed. A change is configured at once, whatever
    /// retry delay was running.
    pub fn observe_link(&mut self, link: Option<Link>) -> bool {
        if self.link == link {
            return false;
        }

        // A loss of carrier, deletion, or new interface generation invalidates
        // the accepted TCP session. An UP arriving during cleanup cannot cancel
        // this request: the old child must be reaped before any new one starts.
        if let Some(previous) = self.link {
            if link.is_none_or(|next| next.index != previous.index || (previous.up && !next.up)) {
                self.request_stop();
            }
        }
        self.link = link;
        self.configured = false;
        self.link_retry = None;
        true
    }

    pub fn shutdown(&mut self) {
        self.shutting_down = true;
        self.request_stop();
    }

    pub fn finished(&self) -> bool {
        self.shutting_down && self.worker == Worker::Absent
    }

    /// The running child belongs to a session that is over. Stop and reap it,
    /// then call `worker_stopped`; `next` hands out nothing until then.
    pub fn must_stop_worker(&self) -> bool {
        self.worker == Worker::StopRequested
    }

    /// The supervisor stopped and reaped the child. A replacement may start
    /// at once.
    pub fn worker_stopped(&mut self) {
        self.worker = Worker::Absent;
        self.worker_retry = None;
    }

    /// The child exited by itself and was reaped. True when a replacement
    /// will start, RETRY_DELAY from `now`.
    pub fn worker_exited(&mut self, now: Instant) -> bool {
        self.worker = Worker::Absent;
        self.worker_retry = Some(now + RETRY_DELAY);
        self.wants_worker()
    }

    /// The next step due at `now`, or None. Handing out a step starts its
    /// retry delay, so a step that fails needs no report: `next` offers it
    /// again RETRY_DELAY later.
    pub fn next(&mut self, now: Instant) -> Option<Step> {
        if self.must_stop_worker() {
            return None;
        }
        if self.needs_configuration() && is_due(self.link_retry, now) {
            self.link_retry = Some(now + RETRY_DELAY);
            return Some(Step::ConfigureLink);
        }
        if self.wants_worker() && is_due(self.worker_retry, now) {
            self.worker_retry = Some(now + RETRY_DELAY);
            return Some(Step::StartWorker);
        }
        None
    }

    pub fn configured(&mut self) {
        self.configured = true;
    }

    pub fn worker_started(&mut self) {
        assert_eq!(self.worker, Worker::Absent);
        self.worker = Worker::Running;
    }

    /// When `next` or `must_stop_worker` has work without any new event.
    /// None while only an event can change that: a stream that runs, or a
    /// daemon that is shutting down.
    pub fn deadline(&self, now: Instant) -> Option<Instant> {
        if self.must_stop_worker() {
            return Some(now);
        }
        [
            self.needs_configuration()
                .then_some(self.link_retry.unwrap_or(now)),
            self.wants_worker()
                .then_some(self.worker_retry.unwrap_or(now)),
        ]
        .into_iter()
        .flatten()
        .min()
    }

    fn needs_configuration(&self) -> bool {
        !self.shutting_down && self.link.is_some() && !self.configured
    }

    /// A listener runs whenever the daemon does, with or without a link.
    fn wants_worker(&self) -> bool {
        !self.shutting_down && self.worker == Worker::Absent
    }

    fn request_stop(&mut self) {
        if self.worker == Worker::Running {
            self.worker = Worker::StopRequested;
        }
    }
}

fn is_due(retry: Option<Instant>, now: Instant) -> bool {
    retry.is_none_or(|at| now >= at)
}

#[cfg(test)]
mod tests {
    use super::*;

    const UP: Option<Link> = Some(Link { index: 7, up: true });
    const DOWN: Option<Link> = Some(Link {
        index: 7,
        up: false,
    });

    fn running() -> Lifecycle {
        let mut state = Lifecycle::default();
        state.observe_link(UP);
        state.configured();
        state.worker_started();
        state
    }

    /// Every step due at `now`, each one failing: nothing is reported back.
    fn steps(state: &mut Lifecycle, now: Instant) -> Vec<Step> {
        std::iter::from_fn(|| state.next(now)).collect()
    }

    #[test]
    fn disappearing_or_down_link_requests_graceful_stop() {
        for link in [None, DOWN] {
            let mut state = running();
            state.observe_link(link);
            assert!(state.must_stop_worker());
        }
    }

    #[test]
    fn replug_cannot_bypass_reaping_the_old_session() {
        let now = Instant::now();
        let mut state = running();
        state.observe_link(None);
        state.observe_link(UP);
        assert!(state.must_stop_worker());
        state.worker_stopped();
        assert!(!state.must_stop_worker());
        assert_eq!(state.next(now), Some(Step::ConfigureLink));
        state.configured();
        assert_eq!(state.next(now), Some(Step::StartWorker));
        state.worker_started();
        assert_eq!(state.next(now), None);
        assert_eq!(state.deadline(now), None);
    }

    #[test]
    fn repeated_events_never_create_multiple_workers() {
        let now = Instant::now();
        let mut state = running();
        for link in [DOWN, DOWN, UP, UP, DOWN, UP] {
            state.observe_link(link);
            assert!(state.must_stop_worker());
        }
        state.worker_stopped();
        state.configured();
        assert_eq!(state.next(now), Some(Step::StartWorker));
        state.worker_started();
        for _ in 0..3 {
            assert!(!state.observe_link(UP));
            assert!(!state.must_stop_worker());
            assert_eq!(state.next(now), None);
        }
    }

    #[test]
    fn worker_exit_with_link_up_restarts_without_reconfiguring() {
        let now = Instant::now();
        let mut state = running();
        assert!(state.worker_exited(now));
        assert_eq!(steps(&mut state, now + RETRY_DELAY), [Step::StartWorker]);
    }

    #[test]
    fn shutdown_stops_child_and_never_restarts_it() {
        let now = Instant::now();
        let mut state = running();
        state.shutdown();
        assert!(state.must_stop_worker());
        state.observe_link(None);
        state.observe_link(UP);
        state.worker_stopped();
        assert_eq!(state.next(now), None);
        assert_eq!(state.deadline(now), None);
        assert!(state.finished());
    }

    #[test]
    fn a_worker_that_exits_during_shutdown_is_not_restarted() {
        let now = Instant::now();
        let mut state = running();
        state.shutdown();
        assert!(!state.worker_exited(now));
        assert_eq!(state.next(now + RETRY_DELAY), None);
        assert!(state.finished());
    }

    #[test]
    fn boot_without_link_can_start_a_listener() {
        let now = Instant::now();
        let mut state = Lifecycle::default();
        assert_eq!(state.next(now), Some(Step::StartWorker));
        state.worker_started();
        state.observe_link(DOWN);
        assert_eq!(steps(&mut state, now), [Step::ConfigureLink]);
    }

    #[test]
    fn changed_interface_index_invalidates_session_even_without_delete() {
        let now = Instant::now();
        let mut state = running();
        state.observe_link(Some(Link { index: 9, up: true }));
        assert!(state.must_stop_worker());
        state.worker_stopped();
        assert_eq!(state.next(now), Some(Step::ConfigureLink));
    }

    #[test]
    fn a_step_that_fails_comes_back_after_the_retry_delay_and_not_before() {
        let start = Instant::now();
        let mut state = Lifecycle::default();
        state.observe_link(UP);

        // Both fail: the link cannot be configured and no DRM device exists.
        assert_eq!(
            steps(&mut state, start),
            [Step::ConfigureLink, Step::StartWorker]
        );
        assert_eq!(state.deadline(start), Some(start + RETRY_DELAY));

        let early = start + RETRY_DELAY - Duration::from_millis(1);
        assert!(steps(&mut state, early).is_empty());
        assert_eq!(state.deadline(early), Some(start + RETRY_DELAY));

        assert_eq!(
            steps(&mut state, start + RETRY_DELAY),
            [Step::ConfigureLink, Step::StartWorker]
        );
    }

    #[test]
    fn the_deadline_is_the_earlier_of_the_two_retries() {
        let start = Instant::now();
        let later = start + Duration::from_millis(400);
        let mut state = Lifecycle::default();
        assert_eq!(state.next(start), Some(Step::StartWorker));
        state.observe_link(UP);
        assert_eq!(state.next(later), Some(Step::ConfigureLink));
        assert_eq!(state.deadline(later), Some(start + RETRY_DELAY));

        state.worker_started();
        assert_eq!(state.deadline(later), Some(later + RETRY_DELAY));
        state.configured();
        assert_eq!(state.deadline(later), None);
    }

    #[test]
    fn a_link_change_makes_configuration_due_at_once() {
        let start = Instant::now();
        let mut state = running();
        state.observe_link(DOWN);
        state.worker_stopped();
        assert_eq!(state.next(start), Some(Step::ConfigureLink));
        // The attempt failed and its retry is a second away, but the cable
        // came back: try again now.
        let soon = start + Duration::from_millis(10);
        assert_eq!(state.next(soon), Some(Step::StartWorker));
        assert_eq!(state.next(soon), None);
        state.observe_link(UP);
        assert_eq!(state.next(soon), Some(Step::ConfigureLink));
        assert_eq!(state.deadline(soon), Some(soon + RETRY_DELAY));
    }

    #[test]
    fn a_worker_that_was_stopped_is_replaced_at_once_but_a_crashed_one_waits() {
        let start = Instant::now();

        let mut stopped = running();
        stopped.observe_link(DOWN);
        stopped.worker_stopped();
        stopped.configured();
        assert_eq!(stopped.next(start), Some(Step::StartWorker));

        let mut crashed = running();
        assert!(crashed.worker_exited(start));
        assert_eq!(crashed.next(start), None);
        assert_eq!(crashed.deadline(start), Some(start + RETRY_DELAY));
        let early = start + RETRY_DELAY - Duration::from_millis(1);
        assert_eq!(crashed.next(early), None);
        assert_eq!(crashed.next(start + RETRY_DELAY), Some(Step::StartWorker));
    }

    #[test]
    fn nothing_is_due_while_a_stop_is_owed() {
        let now = Instant::now();
        let mut state = running();
        state.observe_link(None);
        state.observe_link(UP);
        assert!(state.must_stop_worker());
        assert_eq!(state.next(now), None);
        assert_eq!(state.deadline(now), Some(now));
    }
}
