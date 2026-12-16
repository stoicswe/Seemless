//! One registry change as the sans-IO planners (`sounds`, `gamedvr`) give
//! it; `win::sounds` writes it.

/// One registry change, relative to the hive being planned for.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Write {
    /// `name` "" is the key's default value; the key is created if missing.
    String { key: String, name: &'static str, value: String },
    Dword { key: String, name: &'static str, value: u32 },
    DeleteValue { key: String, name: &'static str },
}

impl Write {
    pub fn describe(&self) -> String {
        let shown = |n: &str| if n.is_empty() { "(default)".to_string() } else { n.to_string() };
        match self {
            Write::String { key, name, value } => format!(r"{key}\{} = {value:?}", shown(name)),
            Write::Dword { key, name, value } => format!(r"{key}\{} = {value}", shown(name)),
            Write::DeleteValue { key, name } => format!(r"{key}\{} deleted", shown(name)),
        }
    }
}
