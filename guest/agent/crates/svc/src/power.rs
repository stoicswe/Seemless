//! The guest never sleeps (owner, 2026-12-14): power is the host's job.
//!
//! The service reads every setting in [`PLAN`] from the active power scheme
//! at start (AC and DC), writes the ones that are not at their target, and
//! turns hibernation off. Windows updates and the Settings app can reset
//! them, so this runs at every service start, not only at install
//! (`image/winpe/firstboot.cmd` also sets them for new VMs).
//!
//! This module is the plan and the decisions, with no I/O (tested on the
//! Mac); `win::power` reads and writes the scheme with powrprof.

/// A GUID as the four fields `powrprof` takes.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct Guid(pub u32, pub u16, pub u16, pub [u8; 8]);

impl Guid {
    /// Parses `xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx` (const, so the plan is
    /// written in the form `powercfg /q` prints).
    pub const fn parse(s: &str) -> Guid {
        let b = s.as_bytes();
        assert!(b.len() == 36 && b[8] == b'-' && b[13] == b'-' && b[18] == b'-' && b[23] == b'-');
        const fn hex(c: u8) -> u64 {
            match c {
                b'0'..=b'9' => (c - b'0') as u64,
                b'a'..=b'f' => (c - b'a' + 10) as u64,
                b'A'..=b'F' => (c - b'A' + 10) as u64,
                _ => panic!("not a hex digit"),
            }
        }
        const fn field(b: &[u8], start: usize, len: usize) -> u64 {
            let mut v = 0u64;
            let mut i = 0;
            while i < len {
                v = (v << 4) | hex(b[start + i]);
                i += 1;
            }
            v
        }
        let tail_hi = field(b, 19, 4);
        let tail_lo = field(b, 24, 12);
        let mut d4 = [0u8; 8];
        d4[0] = (tail_hi >> 8) as u8;
        d4[1] = tail_hi as u8;
        let mut i = 0;
        while i < 6 {
            d4[2 + i] = (tail_lo >> (8 * (5 - i))) as u8;
            i += 1;
        }
        Guid(field(b, 0, 8) as u32, field(b, 9, 4) as u16, field(b, 14, 4) as u16, d4)
    }
}

impl std::fmt::Display for Guid {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let d = self.3;
        write!(
            f,
            "{:08x}-{:04x}-{:04x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
            self.0, self.1, self.2, d[0], d[1], d[2], d[3], d[4], d[5], d[6], d[7]
        )
    }
}

/// One power setting and the value it must have on AC and DC.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Setting {
    /// powercfg's alias (or a short name where there is none), for logs.
    pub name: &'static str,
    pub subgroup: Guid,
    pub setting: Guid,
    pub target: u32,
}

const SUB_SLEEP: Guid = Guid::parse("238c9fa8-0aad-41ed-83f4-97be242c8f20");
const SUB_VIDEO: Guid = Guid::parse("7516b95f-f776-4464-8c53-06167f40cc99");
const SUB_DISK: Guid = Guid::parse("0012ee47-9041-4b5d-9b77-535fba8b1442");
const SUB_PCIEXPRESS: Guid = Guid::parse("501a4d13-42af-4429-9fd1-a8218c268e20");
const SUB_USB: Guid = Guid::parse("2a737441-1930-4402-8d77-b2bebba308a3");

/// Everything that can put the guest to sleep, blank its display or
/// power down a device it needs. Timeouts are seconds (0 = never); the
/// others are indexes (0 = off / disabled).
pub const PLAN: &[Setting] = &[
    // Sleep after.
    Setting { name: "STANDBYIDLE", subgroup: SUB_SLEEP, setting: Guid::parse("29f6c1db-86da-48c5-9fdb-f2b67b1f44da"), target: 0 },
    // Hibernate after.
    Setting { name: "HIBERNATEIDLE", subgroup: SUB_SLEEP, setting: Guid::parse("9d7815a6-7ee4-497e-8888-515a05f02364"), target: 0 },
    // Allow hybrid sleep: off.
    Setting { name: "HYBRIDSLEEP", subgroup: SUB_SLEEP, setting: Guid::parse("94ac6d29-73ce-41a6-809f-6363ba21b47e"), target: 0 },
    // System unattended sleep timeout (sleep after a wake nobody touched).
    Setting { name: "UNATTENDSLEEP", subgroup: SUB_SLEEP, setting: Guid::parse("7bc4a2f9-d8fc-4469-b07b-33eb785aaca0"), target: 0 },
    // Turn off display after.
    Setting { name: "VIDEOIDLE", subgroup: SUB_VIDEO, setting: Guid::parse("3c0bc021-c8a8-4e07-a973-6b14cbcb2b7e"), target: 0 },
    // Dim display after.
    Setting { name: "VIDEODIM", subgroup: SUB_VIDEO, setting: Guid::parse("17aaa29b-8b43-4b94-aafe-35f64daaf1ee"), target: 0 },
    // Console lock display off timeout (display off on the lock screen).
    Setting { name: "VIDEOCONLOCK", subgroup: SUB_VIDEO, setting: Guid::parse("8ec4b3a5-6868-48c2-be75-4f3044be88a7"), target: 0 },
    // Turn off hard disk after.
    Setting { name: "DISKIDLE", subgroup: SUB_DISK, setting: Guid::parse("6738e2c4-e8a5-4a42-b16a-e040e769756e"), target: 0 },
    // PCI Express link state power management: off (virtio devices are PCI).
    Setting { name: "ASPM", subgroup: SUB_PCIEXPRESS, setting: Guid::parse("ee12f906-d277-404b-b6da-e5fa1a576df5"), target: 0 },
    // USB selective suspend: disabled (the keyboard and tablet are USB).
    Setting { name: "USBSELECTIVESUSPEND", subgroup: SUB_USB, setting: Guid::parse("48e6b7a6-50f5-4782-a5d4-53bb8f07e226"), target: 0 },
];

/// Power source column of a scheme.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Source {
    Ac,
    Dc,
}

/// What reading one value from the active scheme gave.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Reading {
    Value(u32),
    /// The read failed (setting not on this Windows, e.g. no USB subgroup).
    Missing(u32),
}

/// One value to write.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Write {
    pub setting: Setting,
    pub source: Source,
    pub from: u32,
}

/// The decisions for one pass: what to write, what to skip, whether to
/// turn hibernation off.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Pass {
    pub writes: Vec<Write>,
    pub missing: Vec<(&'static str, Source, u32)>,
    pub hibernate_off: bool,
}

/// `read(setting, source)` gives the current value; `hibernate_available`
/// is `HiberFilePresent` from `GetPwrCapabilities` (hibernation on).
pub fn plan(mut read: impl FnMut(&Setting, Source) -> Reading, hibernate_available: bool) -> Pass {
    let mut pass = Pass { hibernate_off: hibernate_available, ..Pass::default() };
    for s in PLAN {
        for source in [Source::Ac, Source::Dc] {
            match read(s, source) {
                Reading::Value(v) if v == s.target => {}
                Reading::Value(v) => pass.writes.push(Write { setting: *s, source, from: v }),
                Reading::Missing(err) => pass.missing.push((s.name, source, err)),
            }
        }
    }
    pass
}

impl Pass {
    /// One log line, e.g. `power: set VIDEOIDLE ac 600->0, ...; hibernate off`
    /// or `power: all 10 settings already never/off; hibernate already off`.
    pub fn summary(&self) -> String {
        let mut parts = Vec::new();
        if self.writes.is_empty() {
            parts.push(format!("all {} settings already at target (AC and DC)", PLAN.len()));
        } else {
            let w: Vec<String> = self
                .writes
                .iter()
                .map(|w| format!("{} {} {}->{}", w.setting.name, source_name(w.source), w.from, w.setting.target))
                .collect();
            parts.push(format!("set {}", w.join(", ")));
        }
        if !self.missing.is_empty() {
            let m: Vec<String> = self.missing.iter().map(|(n, s, e)| format!("{n} {} (error {e})", source_name(*s))).collect();
            parts.push(format!("not on this Windows: {}", m.join(", ")));
        }
        parts.push(if self.hibernate_off { "turning hibernation off".into() } else { "hibernation already off".into() });
        format!("power: {}", parts.join("; "))
    }
}

pub fn source_name(s: Source) -> &'static str {
    match s {
        Source::Ac => "ac",
        Source::Dc => "dc",
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    #[test]
    fn guid_parses_and_prints_like_powercfg() {
        let g = Guid::parse("238c9fa8-0aad-41ed-83f4-97be242c8f20");
        assert_eq!(g, Guid(0x238c9fa8, 0x0aad, 0x41ed, [0x83, 0xf4, 0x97, 0xbe, 0x24, 0x2c, 0x8f, 0x20]));
        assert_eq!(g.to_string(), "238c9fa8-0aad-41ed-83f4-97be242c8f20");
        for s in PLAN {
            assert_eq!(Guid::parse(&s.setting.to_string()), s.setting);
        }
    }

    #[test]
    fn plan_covers_sleep_hibernate_display_and_disk_with_zero_targets() {
        for name in ["STANDBYIDLE", "HIBERNATEIDLE", "HYBRIDSLEEP", "UNATTENDSLEEP", "VIDEOIDLE", "VIDEOCONLOCK", "DISKIDLE"] {
            let s = PLAN.iter().find(|s| s.name == name).unwrap_or_else(|| panic!("{name} missing"));
            assert_eq!(s.target, 0, "{name}");
        }
        let mut seen = std::collections::HashSet::new();
        for s in PLAN {
            assert!(seen.insert(s.setting), "{} twice", s.name);
        }
    }

    #[test]
    fn windows_defaults_are_all_rewritten_and_hibernate_turned_off() {
        // Windows 11 Balanced defaults (seconds): sleep 30 min AC / 15 DC,
        // display 10 / 5 min, disk 20 / 10 min, hibernate 3 h DC.
        let defaults: HashMap<&str, (u32, u32)> = [
            ("STANDBYIDLE", (1800, 900)),
            ("HIBERNATEIDLE", (0, 10800)),
            ("HYBRIDSLEEP", (0, 0)),
            ("UNATTENDSLEEP", (120, 120)),
            ("VIDEOIDLE", (600, 300)),
            ("VIDEODIM", (0, 0)),
            ("VIDEOCONLOCK", (60, 60)),
            ("DISKIDLE", (1200, 600)),
            ("ASPM", (0, 2)),
            ("USBSELECTIVESUSPEND", (1, 1)),
        ]
        .into();
        let pass = plan(
            |s, src| {
                let (ac, dc) = defaults[s.name];
                Reading::Value(if src == Source::Ac { ac } else { dc })
            },
            true,
        );
        let names: Vec<(&str, Source, u32)> = pass.writes.iter().map(|w| (w.setting.name, w.source, w.from)).collect();
        assert!(names.contains(&("STANDBYIDLE", Source::Ac, 1800)));
        assert!(names.contains(&("HIBERNATEIDLE", Source::Dc, 10800)));
        assert!(names.contains(&("VIDEOIDLE", Source::Dc, 300)));
        assert!(names.contains(&("USBSELECTIVESUSPEND", Source::Ac, 1)));
        assert!(!names.iter().any(|(n, s, _)| *n == "HIBERNATEIDLE" && *s == Source::Ac), "already 0: not rewritten");
        assert_eq!(pass.writes.len(), 14);
        assert!(pass.hibernate_off);
        assert!(pass.summary().contains("STANDBYIDLE ac 1800->0"), "{}", pass.summary());
    }

    #[test]
    fn second_pass_after_writing_changes_nothing() {
        let pass = plan(|s, _| Reading::Value(s.target), false);
        assert!(pass.writes.is_empty() && !pass.hibernate_off && pass.missing.is_empty());
        assert_eq!(pass.summary(), format!("power: all {} settings already at target (AC and DC); hibernation already off", PLAN.len()));
    }

    #[test]
    fn missing_settings_are_reported_not_written() {
        let pass = plan(|s, _| if s.name == "USBSELECTIVESUSPEND" { Reading::Missing(2) } else { Reading::Value(s.target) }, false);
        assert!(pass.writes.is_empty());
        assert_eq!(pass.missing, vec![("USBSELECTIVESUSPEND", Source::Ac, 2), ("USBSELECTIVESUSPEND", Source::Dc, 2)]);
        assert!(pass.summary().contains("not on this Windows: USBSELECTIVESUSPEND ac (error 2)"));
    }
}
