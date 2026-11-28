//! Component path resolution for Symaira Memory and Symaira Skills
//! under the shared symbrain XDG namespace with legacy fallback support.

use std::env;
use std::ffi::{OsStr, OsString};
use std::path::{Path, PathBuf};

use crate::xdg;

/// Application name namespace for Symaira Brain files.
pub const APP_NAME: &str = "symbrain";

/// Component name for Symaira Memory.
pub const COMPONENT_MEMORY: &str = "memory";

/// Component name for Symaira Skills.
pub const COMPONENT_SKILLS: &str = "skills";

/// Legacy standalone app name for Symaira Memory before being absorbed.
pub const LEGACY_MEMORY_APP: &str = "symmemory";

/// Legacy standalone app name for Symaira Skills before being absorbed.
pub const LEGACY_SKILLS_APP: &str = "symskills";

/// Resolved on-disk directory and whether it was found under a legacy standalone location.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Location {
    /// Resolved directory path.
    pub dir: PathBuf,
    /// True if resolved to a legacy standalone directory instead of the current namespace.
    pub legacy: bool,
}

/// Resolves a component location with fallback to a legacy directory if present.
///
/// `base` is `env_val` if absolute, otherwise `<home>/<fallback_rel>`.
/// Relative values for `env_val` are ignored per the XDG Base Directory Specification.
/// If `<base>/symbrain/<component>` exists as a directory, it is returned with `legacy = false`.
/// Otherwise, if `<base>/<legacy_app>` exists as a directory, it is returned with `legacy = true`.
/// If neither exists, returns `<base>/symbrain/<component>` with `legacy = false`.
/// Returns `None` if `env_val` is not absolute and `home` is missing or empty.
#[must_use]
pub fn resolve_location<F>(
    env_val: Option<&Path>,
    home: Option<&Path>,
    fallback_rel: &Path,
    component: &str,
    legacy_app: &str,
    mut dir_exists: F,
) -> Option<Location>
where
    F: FnMut(&Path) -> bool,
{
    let base: PathBuf = if let Some(env) = env_val.filter(|p| p.is_absolute()) {
        env.to_path_buf()
    } else {
        home.filter(|h| !h.as_os_str().is_empty())?
            .join(fallback_rel)
    };

    let current = base.join(crate::namespace::dir()).join(component);
    if dir_exists(&current) {
        return Some(Location {
            dir: current,
            legacy: false,
        });
    }

    let legacy = base.join(legacy_app);
    if dir_exists(&legacy) {
        return Some(Location {
            dir: legacy,
            legacy: true,
        });
    }

    Some(Location {
        dir: current,
        legacy: false,
    })
}

fn live_dir_exists(path: &Path) -> bool {
    path.is_dir()
}

fn env_path(var_name: &str) -> Option<PathBuf> {
    env::var_os(var_name)
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
}

/// Resolves Symaira Memory configuration directory (`$XDG_CONFIG_HOME/symbrain/memory`).
///
/// Falls back to legacy `$XDG_CONFIG_HOME/symmemory` (or `~/.config/symmemory`)
/// when only that exists on disk.
#[must_use]
pub fn memory_config_dir() -> Option<Location> {
    let env = env_path("XDG_CONFIG_HOME");
    let home = xdg::home_dir();
    resolve_location(
        env.as_deref(),
        home.as_deref(),
        Path::new(".config"),
        COMPONENT_MEMORY,
        LEGACY_MEMORY_APP,
        live_dir_exists,
    )
}

/// Resolves Symaira Memory data directory (`$XDG_DATA_HOME/symbrain/memory`).
///
/// Falls back to legacy `$XDG_DATA_HOME/symmemory` (or `~/.local/share/symmemory`)
/// when only that exists on disk.
#[must_use]
pub fn memory_data_dir() -> Option<Location> {
    let env = env_path("XDG_DATA_HOME");
    let home = xdg::home_dir();
    resolve_location(
        env.as_deref(),
        home.as_deref(),
        &Path::new(".local").join("share"),
        COMPONENT_MEMORY,
        LEGACY_MEMORY_APP,
        live_dir_exists,
    )
}

/// Environment variable that overrides the memory database path.
///
/// A Rust-side test hook: the shipped Go CLI has no counterpart.
pub const MEMORY_DB_PATH_ENV: &str = "SYMBRAIN_MEMORY_DB_PATH";

/// Resolves the memory database file the native commands (and embedders such
/// as Desktop) open, with the configuration read **once per process**.
///
/// Mirrors the shipped implementation, in this order:
/// 1. `override_path` (the `--db` flag), unless empty;
/// 2. the configured `database.path` (global/project TOML, `SYMMEMORY_DATABASE_PATH`),
///    from the process-wide [`crate::memory_config::snapshot`];
/// 3. [`MEMORY_DB_PATH_ENV`];
/// 4. `<data>/symbrain/memory/default.db`, or the legacy
///    `<data>/symmemory/default.db` when that installation holds the data
///    (#1017). A relative `XDG_DATA_HOME` is ignored; with neither a usable
///    XDG root nor `HOME` the result is `.memory/default.db`.
///
/// Unlike [`memory_data_dir`] this follows the frozen `internal/paths`
/// contract: both namespaces share one absolute-XDG-or-HOME base.
///
/// # Which resolver to use
/// This is the one-shot CLI behaviour (Go `configkit` caches its first load):
/// the config files, `SYMMEMORY_*` variables and the working directory are
/// read on the first call and never again, while `SYMBRAIN_MEMORY_DB_PATH`,
/// `XDG_DATA_HOME` and `HOME` are read on every call. Use it for short-lived
/// processes. A long-lived embedder (`symdesk serve`) or an in-process test
/// that varies `HOME`/cwd/environment must use
/// [`resolve_memory_db_path_uncached`], otherwise a changed config file needs a
/// restart and every test sees the first test's snapshot.
///
/// An invalid known field anywhere in the config (even one unrelated to the
/// database) discards the whole config, including a `database.path`
/// override, so the default database is used (shipped behaviour).
#[must_use]
pub fn resolve_memory_db_path(override_path: Option<&OsStr>) -> PathBuf {
    resolve_memory_db_path_from(
        override_path,
        &crate::memory_config::snapshot_database(),
        crate::env_alias::var_os,
    )
}

/// [`resolve_memory_db_path`] with the configuration loaded **fresh on every
/// call** (global and project TOML, `SYMMEMORY_*`, current directory), via
/// [`crate::memory_config::load`]. Same precedence and the same
/// "invalid field discards the config" rule; costs two small file reads per
/// call. For long-lived embedders and in-process tests; see
/// [`resolve_memory_db_path`] for when the cached variant is right.
#[must_use]
pub fn resolve_memory_db_path_uncached(override_path: Option<&OsStr>) -> PathBuf {
    let cwd = env::current_dir().ok();
    resolve_memory_db_path_uncached_in(override_path, cwd.as_deref(), |name| {
        crate::env_alias::var_os(name)
    })
}

/// The environment wiring of [`resolve_memory_db_path`]: the env test hook,
/// `XDG_DATA_HOME` and a non-empty `HOME`.
pub(crate) fn resolve_memory_db_path_from(
    override_path: Option<&OsStr>,
    configured: &OsStr,
    env: impl Fn(&str) -> Option<OsString>,
) -> PathBuf {
    resolve_memory_db_path_with(
        override_path,
        configured,
        env(MEMORY_DB_PATH_ENV),
        env("XDG_DATA_HOME").map(PathBuf::from).as_deref(),
        env("HOME")
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
            .as_deref(),
    )
}

pub(crate) fn resolve_memory_db_path_uncached_in(
    override_path: Option<&OsStr>,
    cwd: Option<&Path>,
    env: impl Fn(&str) -> Option<OsString>,
) -> PathBuf {
    let configured = crate::memory_config::database_of(
        &crate::memory_config::load_in(cwd, &env).unwrap_or_default(),
    );
    resolve_memory_db_path_from(override_path, &configured, env)
}

pub(crate) fn resolve_memory_db_path_with(
    override_path: Option<&OsStr>,
    configured: &OsStr,
    env_override: Option<OsString>,
    xdg: Option<&Path>,
    home: Option<&Path>,
) -> PathBuf {
    if let Some(path) = override_path.filter(|path| !path.is_empty()) {
        return PathBuf::from(path);
    }
    if !configured.is_empty() {
        return PathBuf::from(configured);
    }
    if let Some(path) = env_override {
        return PathBuf::from(path);
    }
    let directory = memory_db_data_directory(xdg, home).unwrap_or_else(|| PathBuf::from(".memory"));
    directory.join("default.db")
}

fn memory_db_data_directory(xdg: Option<&Path>, home: Option<&Path>) -> Option<PathBuf> {
    // Frozen internal/paths uses the same absolute-XDG-or-HOME base as the
    // general resolver; the leaf follows the process namespace so the
    // `symaira` program uses `<data>/symaira/agents/memory` while the frozen
    // `symbrain` test binary keeps `<data>/symbrain/memory`.
    let base = xdg.filter(|path| path.is_absolute()).map_or_else(
        || home.map(|home| home.join(".local/share")),
        |path| Some(path.to_path_buf()),
    )?;
    let current = base.join(crate::namespace::dir()).join("memory");
    // The pre-absorption `symmemory` store is a legacy fallback only for the
    // frozen standalone namespace; a failed `symaira` layout copy switches the
    // whole namespace back to `symbrain` instead of opening a second store.
    if crate::namespace::legacy_fallback() || !crate::namespace::unified_layout() {
        let legacy = base.join("symmemory");
        let shadowed = legacy.join("default.db").is_file() && !current.join("default.db").is_file();
        if shadowed || (!current.is_dir() && legacy.is_dir()) {
            return Some(legacy);
        }
    }
    Some(current)
}

/// Resolves Symaira Skills configuration directory (`$XDG_CONFIG_HOME/symbrain/skills`).
///
/// Falls back to legacy `$XDG_CONFIG_HOME/symskills` (or `~/.config/symskills`)
/// when only that exists on disk.
#[must_use]
pub fn skills_config_dir() -> Option<Location> {
    let env = env_path("XDG_CONFIG_HOME");
    let home = xdg::home_dir();
    resolve_location(
        env.as_deref(),
        home.as_deref(),
        Path::new(".config"),
        COMPONENT_SKILLS,
        LEGACY_SKILLS_APP,
        live_dir_exists,
    )
}

/// Resolves Symaira Skills data directory (`$XDG_DATA_HOME/symbrain/skills`).
///
/// Falls back to legacy `$XDG_DATA_HOME/symskills` (or `~/.local/share/symskills`)
/// when only that exists on disk.
#[must_use]
pub fn skills_data_dir() -> Option<Location> {
    let env = env_path("XDG_DATA_HOME");
    let home = xdg::home_dir();
    resolve_location(
        env.as_deref(),
        home.as_deref(),
        &Path::new(".local").join("share"),
        COMPONENT_SKILLS,
        LEGACY_SKILLS_APP,
        live_dir_exists,
    )
}

/// Resolves Symaira Skills cache directory (`$XDG_CACHE_HOME/symbrain/skills`).
///
/// Falls back to legacy `$XDG_CACHE_HOME/symskills` (or `~/.cache/symskills`)
/// when only that exists on disk.
#[must_use]
pub fn skills_cache_dir() -> Option<Location> {
    let env = env_path("XDG_CACHE_HOME");
    let home = xdg::home_dir();
    resolve_location(
        env.as_deref(),
        home.as_deref(),
        Path::new(".cache"),
        COMPONENT_SKILLS,
        LEGACY_SKILLS_APP,
        live_dir_exists,
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

    fn test_abs(p: &str) -> PathBuf {
        PathBuf::from(p)
    }

    #[test]
    fn resolve_location_defaults_to_current_namespace() {
        let home = test_abs("/home/user");
        let loc = resolve_location(
            None,
            Some(&home),
            Path::new(".config"),
            COMPONENT_MEMORY,
            LEGACY_MEMORY_APP,
            |_| false,
        )
        .unwrap();

        assert_eq!(
            loc.dir,
            test_abs("/home/user")
                .join(".config")
                .join("symbrain")
                .join("memory")
        );
        assert!(!loc.legacy);
    }

    #[test]
    fn resolve_location_honors_absolute_xdg_env() {
        let base = test_abs("/custom/config");
        let loc = resolve_location(
            Some(&base),
            None,
            Path::new(".config"),
            COMPONENT_MEMORY,
            LEGACY_MEMORY_APP,
            |_| false,
        )
        .unwrap();

        assert_eq!(
            loc.dir,
            test_abs("/custom/config").join("symbrain").join("memory")
        );
        assert!(!loc.legacy);
    }

    #[test]
    fn resolve_location_falls_back_to_legacy_when_only_legacy_exists() {
        let base = test_abs("/custom/config");
        let legacy_path = base.join(LEGACY_MEMORY_APP);

        let loc = resolve_location(
            Some(&base),
            None,
            Path::new(".config"),
            COMPONENT_MEMORY,
            LEGACY_MEMORY_APP,
            |p| p == legacy_path,
        )
        .unwrap();

        assert_eq!(loc.dir, legacy_path);
        assert!(loc.legacy);
    }

    #[test]
    fn resolve_location_prefers_current_when_both_exist() {
        let base = test_abs("/custom/config");
        let current_path = base.join(APP_NAME).join(COMPONENT_MEMORY);
        let legacy_path = base.join(LEGACY_MEMORY_APP);

        let mut existing = HashSet::new();
        existing.insert(current_path.clone());
        existing.insert(legacy_path);

        let loc = resolve_location(
            Some(&base),
            None,
            Path::new(".config"),
            COMPONENT_MEMORY,
            LEGACY_MEMORY_APP,
            |p| existing.contains(p),
        )
        .unwrap();

        assert_eq!(loc.dir, current_path);
        assert!(!loc.legacy);
    }

    #[test]
    fn resolve_location_ignores_relative_xdg_env() {
        let home = test_abs("/home/user");
        let rel_env = Path::new("relative/config");

        let loc = resolve_location(
            Some(rel_env),
            Some(&home),
            Path::new(".config"),
            COMPONENT_SKILLS,
            LEGACY_SKILLS_APP,
            |_| false,
        )
        .unwrap();

        assert_eq!(
            loc.dir,
            test_abs("/home/user")
                .join(".config")
                .join("symbrain")
                .join("skills")
        );
        assert!(!loc.legacy);
    }

    #[test]
    fn resolve_location_memory_data_dir() {
        let base = test_abs("/custom/data");
        let loc = resolve_location(
            Some(&base),
            None,
            &Path::new(".local").join("share"),
            COMPONENT_MEMORY,
            LEGACY_MEMORY_APP,
            |_| false,
        )
        .unwrap();

        assert_eq!(
            loc.dir,
            test_abs("/custom/data").join("symbrain").join("memory")
        );
        assert!(!loc.legacy);
    }

    #[test]
    fn resolve_location_skills_config_dir() {
        let base = test_abs("/custom/config");
        let loc = resolve_location(
            Some(&base),
            None,
            Path::new(".config"),
            COMPONENT_SKILLS,
            LEGACY_SKILLS_APP,
            |_| false,
        )
        .unwrap();

        assert_eq!(
            loc.dir,
            test_abs("/custom/config").join("symbrain").join("skills")
        );
        assert!(!loc.legacy);
    }

    #[test]
    fn resolve_location_skills_config_legacy_fallback() {
        let base = test_abs("/custom/config");
        let legacy_path = base.join(LEGACY_SKILLS_APP);

        let loc = resolve_location(
            Some(&base),
            None,
            Path::new(".config"),
            COMPONENT_SKILLS,
            LEGACY_SKILLS_APP,
            |p| p == legacy_path,
        )
        .unwrap();

        assert_eq!(loc.dir, legacy_path);
        assert!(loc.legacy);
    }

    #[test]
    fn resolve_location_skills_data_dir() {
        let base = test_abs("/custom/data");
        let loc = resolve_location(
            Some(&base),
            None,
            &Path::new(".local").join("share"),
            COMPONENT_SKILLS,
            LEGACY_SKILLS_APP,
            |_| false,
        )
        .unwrap();

        assert_eq!(
            loc.dir,
            test_abs("/custom/data").join("symbrain").join("skills")
        );
        assert!(!loc.legacy);
    }

    #[test]
    fn resolve_location_skills_cache_dir() {
        let base = test_abs("/custom/cache");
        let loc = resolve_location(
            Some(&base),
            None,
            Path::new(".cache"),
            COMPONENT_SKILLS,
            LEGACY_SKILLS_APP,
            |_| false,
        )
        .unwrap();

        assert_eq!(
            loc.dir,
            test_abs("/custom/cache").join("symbrain").join("skills")
        );
        assert!(!loc.legacy);
    }

    #[test]
    fn resolve_location_skills_cache_legacy_fallback() {
        let base = test_abs("/custom/cache");
        let legacy_path = base.join(LEGACY_SKILLS_APP);

        let loc = resolve_location(
            Some(&base),
            None,
            Path::new(".cache"),
            COMPONENT_SKILLS,
            LEGACY_SKILLS_APP,
            |p| p == legacy_path,
        )
        .unwrap();

        assert_eq!(loc.dir, legacy_path);
        assert!(loc.legacy);
    }

    #[test]
    fn resolve_location_returns_none_when_no_base_or_home() {
        assert_eq!(
            resolve_location(
                None,
                None,
                Path::new(".config"),
                COMPONENT_MEMORY,
                LEGACY_MEMORY_APP,
                |_| false,
            ),
            None
        );
        assert_eq!(
            resolve_location(
                Some(Path::new("relative")),
                None,
                Path::new(".config"),
                COMPONENT_MEMORY,
                LEGACY_MEMORY_APP,
                |_| false,
            ),
            None
        );
    }

    #[test]
    fn live_component_paths_resolve_when_home_is_present() {
        if xdg::home_dir().is_some() {
            let mem_cfg = memory_config_dir().expect("memory config dir resolves");
            assert!(!mem_cfg.dir.as_os_str().is_empty());
            assert!(mem_cfg.dir.ends_with(Path::new("symbrain").join("memory")) || mem_cfg.legacy);

            let mem_data = memory_data_dir().expect("memory data dir resolves");
            assert!(!mem_data.dir.as_os_str().is_empty());
            assert!(
                mem_data.dir.ends_with(Path::new("symbrain").join("memory")) || mem_data.legacy
            );

            let skills_cfg = skills_config_dir().expect("skills config dir resolves");
            assert!(!skills_cfg.dir.as_os_str().is_empty());
            assert!(
                skills_cfg
                    .dir
                    .ends_with(Path::new("symbrain").join("skills"))
                    || skills_cfg.legacy
            );

            let skills_data = skills_data_dir().expect("skills data dir resolves");
            assert!(!skills_data.dir.as_os_str().is_empty());
            assert!(
                skills_data
                    .dir
                    .ends_with(Path::new("symbrain").join("skills"))
                    || skills_data.legacy
            );

            let skills_cache = skills_cache_dir().expect("skills cache dir resolves");
            assert!(!skills_cache.dir.as_os_str().is_empty());
            assert!(
                skills_cache
                    .dir
                    .ends_with(Path::new("symbrain").join("skills"))
                    || skills_cache.legacy
            );
        }
    }
}
