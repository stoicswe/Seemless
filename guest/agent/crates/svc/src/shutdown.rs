//! Shutdown and restart for the host (docs/06 "System", agent 0.0.22).
//!
//! Windows is asked first without forcing anything, so programs can save
//! and close. A program can hold that up indefinitely ("This app is
//! preventing shutdown"); the Mac then cut the VM off, and the owner's next
//! boot stopped before Windows (2026-12-15). So after `FORCE_AFTER` the
//! service forces programs closed, trying each way in `FORCE_STEPS` until
//! one is accepted. Pure plan here; the calls are in `win::system`.

use std::time::Duration;

/// How long programs get to close by themselves.
pub const FORCE_AFTER: Duration = Duration::from_secs(15);

/// The ways to force it, in order.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ForceStep {
    /// Cancel the polite request if Windows still lets us (it is waiting
    /// on a program), so a forced one can be made.
    Abort,
    /// `InitiateSystemShutdownExW` with programs forced closed.
    InitiateForced,
    /// `InitiateShutdownW` with `SHUTDOWN_FORCE_OTHERS | SHUTDOWN_FORCE_SELF`.
    InitiateShutdownForced,
    /// `ExitWindowsEx` with `EWX_FORCE`.
    ExitWindowsForced,
}

pub const FORCE_STEPS: [ForceStep; 4] =
    [ForceStep::Abort, ForceStep::InitiateForced, ForceStep::InitiateShutdownForced, ForceStep::ExitWindowsForced];

/// Runs the steps through `try_step` (true: accepted) until a forcing one
/// is accepted. `Abort` failing is normal (nothing to cancel). Returns the
/// step that worked, if any.
pub fn force(mut try_step: impl FnMut(ForceStep) -> bool) -> Option<ForceStep> {
    for step in FORCE_STEPS {
        let ok = try_step(step);
        if ok && step != ForceStep::Abort {
            return Some(step);
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn forcing_stops_at_the_first_accepted_way() {
        let mut tried = vec![];
        let got = force(|s| {
            tried.push(s);
            s == ForceStep::InitiateShutdownForced
        });
        assert_eq!(got, Some(ForceStep::InitiateShutdownForced));
        assert_eq!(tried, [ForceStep::Abort, ForceStep::InitiateForced, ForceStep::InitiateShutdownForced]);
        // A successful abort alone is not a forced shutdown.
        let mut n = 0;
        assert_eq!(force(|s| { n += 1; s == ForceStep::Abort }), None);
        assert_eq!(n, 4);
        assert!(FORCE_AFTER >= Duration::from_secs(5) && FORCE_AFTER <= Duration::from_secs(30));
    }
}
