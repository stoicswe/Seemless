//! Which token the session agent runs with (docs/06 "Agent processes").
//!
//! The agent runs elevated (high integrity) when the signed-in user is an
//! administrator, so it can move, resize and activate windows of programs
//! started "as administrator": at medium integrity User Interface
//! Privilege Isolation (UIPI) refuses `SetWindowPos` on them. The service
//! (LocalSystem, so it holds SeTcbPrivilege) gets the user's filtered token
//! with `WTSQueryUserToken`; for a UAC-filtered administrator
//! `GetTokenInformation(TokenLinkedToken)` then returns the full token as a
//! primary token, which `CreateProcessAsUser` takes. No UAC prompt is shown
//! and nothing on the host changes: the guest stays untrusted.
//!
//! The agent falls back to the filtered token when elevation is turned off
//! (`HKLM\SOFTWARE\Seemless\Agent` `ElevateSession` = 0), when the user is
//! not an administrator, or after [`QUICK_EXITS`] elevated agents in a row
//! died within [`QUICK_EXIT`] (something about the elevated token breaks
//! it; a medium agent that works beats none).
//!
//! Sans-IO: `win::supervisor` feeds it facts and follows its answers.

use std::time::Duration;

/// `TOKEN_ELEVATION_TYPE` of the user's token from `WTSQueryUserToken`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Elevation {
    /// `TokenElevationTypeDefault` (1): not an administrator, or UAC off.
    Default,
    /// `TokenElevationTypeFull` (2): already the full token.
    Full,
    /// `TokenElevationTypeLimited` (3): a filtered administrator; the
    /// linked token is the elevated one.
    Limited,
    /// The query failed or returned something else.
    Unknown(u32),
}

impl Elevation {
    pub fn from_raw(v: i32) -> Self {
        match v {
            1 => Elevation::Default,
            2 => Elevation::Full,
            3 => Elevation::Limited,
            other => Elevation::Unknown(other as u32),
        }
    }
}

/// What to launch with.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TokenChoice {
    /// `GetTokenInformation(TokenLinkedToken)` and launch with that.
    Linked,
    /// Launch with the token as it is; the reason is logged once.
    AsIs(&'static str),
}

/// An elevated agent that dies this soon counts as a quick exit.
pub const QUICK_EXIT: Duration = Duration::from_secs(20);
/// Quick exits in a row after which the service stops elevating.
pub const QUICK_EXITS: u32 = 3;

#[derive(Debug, Clone)]
pub struct LaunchPolicy {
    elevate: bool,
    quick_exits: u32,
    gave_up: bool,
}

impl LaunchPolicy {
    /// `elevate`: the `ElevateSession` setting (default true).
    pub fn new(elevate: bool) -> Self {
        Self { elevate, quick_exits: 0, gave_up: false }
    }

    pub fn choose(&self, elevation: Elevation) -> TokenChoice {
        if !self.elevate {
            return TokenChoice::AsIs("elevation turned off (ElevateSession = 0)");
        }
        if self.gave_up {
            return TokenChoice::AsIs("elevated agents kept exiting at start; running it unelevated until the service restarts");
        }
        match elevation {
            Elevation::Limited => TokenChoice::Linked,
            Elevation::Full => TokenChoice::AsIs("the user's token is already elevated"),
            Elevation::Default => TokenChoice::AsIs("the user is not an administrator (or UAC is off): elevated programs stay out of reach"),
            Elevation::Unknown(_) => TokenChoice::AsIs("the token's elevation type is unknown"),
        }
    }

    /// The linked token could not be had: launch as-is this time.
    pub fn linked_failed(&self) -> TokenChoice {
        TokenChoice::AsIs("no linked token: running unelevated")
    }

    /// An agent exited after `ran`. Returns a line to log when the policy
    /// gives up elevating.
    pub fn exited(&mut self, elevated: bool, ran: Duration) -> Option<String> {
        if !elevated || self.gave_up {
            return None;
        }
        if ran >= QUICK_EXIT {
            self.quick_exits = 0;
            return None;
        }
        self.quick_exits += 1;
        if self.quick_exits >= QUICK_EXITS {
            self.gave_up = true;
            return Some(format!(
                "{} elevated session agents in a row exited within {} s: starting it unelevated from now on",
                self.quick_exits,
                QUICK_EXIT.as_secs()
            ));
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn filtered_administrator_gets_the_linked_token() {
        let p = LaunchPolicy::new(true);
        assert_eq!(p.choose(Elevation::from_raw(3)), TokenChoice::Linked);
    }

    #[test]
    fn standard_user_and_full_token_run_as_is() {
        let p = LaunchPolicy::new(true);
        assert!(matches!(p.choose(Elevation::from_raw(1)), TokenChoice::AsIs(r) if r.contains("not an administrator")));
        assert!(matches!(p.choose(Elevation::from_raw(2)), TokenChoice::AsIs(r) if r.contains("already elevated")));
        assert!(matches!(p.choose(Elevation::from_raw(0)), TokenChoice::AsIs(r) if r.contains("unknown")));
    }

    #[test]
    fn setting_off_never_elevates() {
        let p = LaunchPolicy::new(false);
        assert!(matches!(p.choose(Elevation::Limited), TokenChoice::AsIs(r) if r.contains("ElevateSession")));
    }

    #[test]
    fn three_quick_elevated_exits_fall_back_for_good() {
        let mut p = LaunchPolicy::new(true);
        let quick = Duration::from_secs(2);
        assert_eq!(p.exited(true, quick), None);
        assert_eq!(p.exited(true, quick), None);
        let line = p.exited(true, quick).expect("gives up on the third");
        assert!(line.contains("3 elevated session agents"), "{line}");
        assert!(matches!(p.choose(Elevation::Limited), TokenChoice::AsIs(_)));
        assert_eq!(p.exited(true, quick), None, "logged once");
    }

    #[test]
    fn a_long_run_resets_the_count_and_unelevated_exits_do_not_count() {
        let mut p = LaunchPolicy::new(true);
        let quick = Duration::from_secs(1);
        p.exited(true, quick);
        p.exited(true, quick);
        p.exited(true, Duration::from_secs(3600)); // e.g. logoff after an hour
        p.exited(true, quick);
        p.exited(false, quick);
        p.exited(false, quick);
        assert_eq!(p.choose(Elevation::Limited), TokenChoice::Linked);
    }
}
