//! Access Nix values from Rust.
//!
//! In Rust, write Nix expressions as arguments to the [`nix!`] (or [`try_nix!`]) macros:
//! ```ignore
//! let host: String = bind_nix_to_rust::nix!(config.networking.hostName);
//! let device: &str = bind_nix_to_rust::nix!(r#"config.fileSystems."/".device"#);
//! let port: Option<u16> = bind_nix_to_rust::try_nix!(config.services.foo.port or null).ok().flatten();
//! ```
//! In Nix, `functions.lib.bindNixToRust { srcDir; entryPoints; context; }` scans the Rust sources for those macros, and evaluates the expressions against `context`. Its `.values` are then written to a JSON file (e.g. with `pkgs.writeText "bindings.json" (builtins.toJSON bound.values)`).
//! At run time, the program loads that JSON file (by default from the path in the environment variable [`ENV_VAR`]), and the macros return the respective values (deserialized via [`serde`]).
//!
//! Since the JSON file is only bound at run time, the same binary can be used with different contexts, and with partial JSON files that contain only the values needed by a specific entry point or sub command.
//! [`check`] (and its variants) can verify at startup that all values that are required by (a part of) the program are present.

use serde::Deserialize;
use serde_json::{Map, Value};
use std::{fmt, path::Path, sync::OnceLock};

/// Environment variable from which the path of the JSON file is read, if it was not [`load`]ed explicitly before first use.
pub const ENV_VAR: &str = "NIX_BIND_JSON";

/// Evaluates to the value of the Nix expression passed as argument, deserialized into the type required by the context (any `T: Deserialize<'static>`, including `&'static str`, `Option<T>`, `serde_json::Value`, ...).
///
/// The expression can be written either as bare tokens (`nix!(config.networking.hostName)`) or as a single string literal (`nix!(r#"config.fileSystems."/".device"#)`).
/// Panics if the bound values could not be loaded, the expression's value is missing (i.e., was omitted because it was a missing attribute path, or the JSON file was generated for a different part of the program), or if it can't be deserialized into the required type.
#[macro_export]
macro_rules! nix {
    ($($expr:tt)+) => {{
        #[$crate::__private::linkme::distributed_slice($crate::__private::SITES)]
        #[linkme(crate = $crate::__private::linkme)]
        static SITE: $crate::Site = $crate::__site!(true, $($expr)+);
        $crate::__private::expect(&SITE)
    }};
}

/// Like [`nix!`], but returns a `Result<T, bind_nix_to_rust::Error>` instead of panicking.
/// Values accessed via `try_nix!` are not considered as required by [`check`].
#[macro_export]
macro_rules! try_nix {
    ($($expr:tt)+) => {{
        #[$crate::__private::linkme::distributed_slice($crate::__private::SITES)]
        #[linkme(crate = $crate::__private::linkme)]
        static SITE: $crate::Site = $crate::__site!(false, $($expr)+);
        $crate::__private::get(&SITE)
    }};
}

#[doc(hidden)]
#[macro_export]
macro_rules! __site {
    ($required:literal, $($expr:tt)+) => {
        $crate::Site {
            key: $crate::__private::key!($($expr)+),
            required: $required,
            module: ::core::module_path!(),
            file: ::core::file!(),
            line: ::core::line!(),
            column: ::core::column!(),
        }
    };
}

/// A use of [`nix!`] or [`try_nix!`] in the program.
#[derive(Debug)]
pub struct Site {
    /// The key of the expression, as used in the JSON file.
    pub key: &'static str,
    /// Whether this is a [`nix!`] (rather than [`try_nix!`]) use.
    pub required: bool,
    /// `module_path!()` of the use.
    pub module: &'static str,
    /// `file!()` of the use.
    pub file: &'static str,
    /// `line!()` of the use.
    pub line: u32,
    /// `column!()` of the use.
    pub column: u32,
}

impl fmt::Display for Site {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}!({}) at {}:{}:{}", if self.required { "nix" } else { "try_nix" }, self.key, self.file, self.line, self.column)
    }
}

/// Errors returned by this crate.
#[derive(Debug)]
pub enum Error {
    /// The bound values could not be loaded (or were already loaded when trying to load them again).
    Load(String),
    /// The value for the expression at the site is not present.
    Missing(&'static Site),
    /// The value for the expression at the site could not be deserialized into the requested type.
    Type(&'static Site, serde_json::Error),
    /// [`check`] found these (deduplicated by key) required sites to be missing.
    MissingKeys(Vec<&'static Site>),
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Load(message) => write!(f, "failed to load bound Nix values: {message}"),
            Error::Missing(site) => write!(f, "bound Nix value missing for {site}"),
            Error::Type(site, err) => write!(f, "bound Nix value for {site} has unexpected type: {err}"),
            Error::MissingKeys(sites) => {
                write!(f, "bound Nix values missing for {} expression(s):", sites.len())?;
                for site in sites {
                    write!(f, "\n    {site}")?;
                }
                Ok(())
            }
        }
    }
}

impl std::error::Error for Error {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Error::Type(_, err) => Some(err),
            _ => None,
        }
    }
}

static VALUES: OnceLock<Result<Map<String, Value>, String>> = OnceLock::new();

fn set(values: Result<Map<String, Value>, String>) -> Result<(), Error> {
    let mut values = Some(values);
    VALUES.get_or_init(|| values.take().unwrap());
    match values {
        None => VALUES.get().unwrap().as_ref().map(|_| ()).map_err(|err| Error::Load(err.clone())),
        Some(_) => Err(Error::Load("values were already loaded".into())),
    }
}

fn parse(json: &str) -> Result<Map<String, Value>, String> {
    match serde_json::from_str(json) {
        Ok(Value::Object(map)) => Ok(map),
        Ok(_) => Err("JSON root is not an object".into()),
        Err(err) => Err(err.to_string()),
    }
}

fn read(path: &Path) -> Result<Map<String, Value>, String> {
    let json = std::fs::read_to_string(path).map_err(|err| format!("reading {path:?}: {err}"))?;
    parse(&json).map_err(|err| format!("parsing {path:?}: {err}"))
}

fn from_env() -> Result<Map<String, Value>, String> {
    match std::env::var_os(ENV_VAR) {
        Some(path) => read(Path::new(&path)),
        None => Err(format!("${ENV_VAR} is not set")),
    }
}

/// Loads the bound values from the JSON file at `path`. Must be called before the first access to any value.
pub fn load(path: impl AsRef<Path>) -> Result<(), Error> {
    set(read(path.as_ref()))
}

/// Loads the bound values from a JSON string. Must be called before the first access to any value.
pub fn load_str(json: &str) -> Result<(), Error> {
    set(parse(json))
}

/// Sets the bound values directly. Must be called before the first access to any value.
pub fn load_map(values: Map<String, Value>) -> Result<(), Error> {
    set(Ok(values))
}

/// Returns all bound values, loading them from the path in [`ENV_VAR`] if they were not loaded explicitly.
pub fn values() -> Result<&'static Map<String, Value>, Error> {
    VALUES.get_or_init(from_env).as_ref().map_err(|err| Error::Load(err.clone()))
}

/// Ensures that the bound values are loaded (from the path in [`ENV_VAR`], if they were not loaded explicitly).
pub fn init() -> Result<(), Error> {
    values().map(|_| ())
}

/// Like [`init`], but then also removes [`ENV_VAR`] from the process' environment, so that child processes don't inherit it (they may be other programs that use this crate, but with different bindings, or the same program with a different context).
/// Call this at the very beginning of `main`, before any other threads exist (modifying the environment is not thread-safe).
pub fn init_and_unset_env() -> Result<(), Error> {
    let result = init();
    std::env::remove_var(ENV_VAR);
    result
}

/// All [`nix!`]/[`try_nix!`] uses that were linked into the program, in no particular order.
pub fn sites() -> &'static [Site] {
    &__private::SITES
}

/// The (sorted, deduplicated) keys of all [`sites`] that match `filter`.
pub fn keys(filter: impl Fn(&Site) -> bool) -> Vec<&'static str> {
    let mut keys: Vec<_> = sites().iter().filter(|site| filter(site)).map(|site| site.key).collect();
    keys.sort_unstable();
    keys.dedup();
    keys
}

/// Checks that values are present for all [`nix!`] (but not [`try_nix!`]) uses that match `filter`, loading the values first if necessary.
pub fn check(filter: impl Fn(&Site) -> bool) -> Result<(), Error> {
    let values = values()?;
    let mut missing: Vec<&'static Site> = sites().iter().filter(|site| site.required && filter(site) && !values.contains_key(site.key)).collect();
    if missing.is_empty() {
        return Ok(());
    }
    missing.sort_by(|a, b| (a.key, a.file, a.line, a.column).cmp(&(b.key, b.file, b.line, b.column)));
    missing.dedup_by_key(|site| site.key);
    Err(Error::MissingKeys(missing))
}

/// [`check`]s all [`nix!`] uses in the program.
pub fn check_all() -> Result<(), Error> {
    check(|_| true)
}

/// [`check`]s all [`nix!`] uses in the given modules (and their sub-modules), where each module is specified by its full path (`module_path!()`), e.g. `"my_crate::cmd::foo"`.
pub fn check_modules(modules: &[&str]) -> Result<(), Error> {
    check(|site| modules.iter().any(|module| in_module(site.module, module)))
}

fn in_module(path: &str, module: &str) -> bool {
    path.strip_prefix(module).is_some_and(|rest| rest.is_empty() || rest.starts_with("::"))
}

#[doc(hidden)]
pub mod __private {
    use super::*;
    pub use bind_nix_to_rust_macros::key;
    pub use linkme;

    #[linkme::distributed_slice]
    pub static SITES: [Site];

    pub fn get<T: Deserialize<'static>>(site: &'static Site) -> Result<T, Error> {
        let value = values()?.get(site.key).ok_or(Error::Missing(site))?;
        T::deserialize(value).map_err(|err| Error::Type(site, err))
    }

    #[track_caller]
    pub fn expect<T: Deserialize<'static>>(site: &'static Site) -> T {
        match get(site) {
            Ok(value) => value,
            Err(err) => panic!("{err}"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn module_matching() {
        assert!(in_module("a::b", "a::b"));
        assert!(in_module("a::b::c", "a::b"));
        assert!(!in_module("a::bc", "a::b"));
        assert!(!in_module("a", "a::b"));
    }
}
