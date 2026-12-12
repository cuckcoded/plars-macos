//! Typst packages: fetching them into the package cache and creating a
//! project from a template, as `typst init` does.

use std::path::{Path, PathBuf};

use typst::syntax::package::{PackageSpec, VersionlessPackageSpec};
use typst_kit::downloader::SystemDownloader;
use typst_kit::packages::{FsPackages, SystemPackages};

use crate::USER_AGENT;

fn system() -> SystemPackages {
    SystemPackages::new(SystemDownloader::new(USER_AGENT))
}

/// `spec` with a version, the newest one if it has none.
fn resolve(packages: &SystemPackages, spec: &str) -> Result<PackageSpec, String> {
    match spec.parse::<PackageSpec>() {
        Ok(s) => Ok(s),
        Err(_) => {
            let v = spec.parse::<VersionlessPackageSpec>().map_err(|e| e.to_string())?;
            let version = packages.latest_version(&v).map_err(|e| e.to_string())?;
            Ok(v.at(version))
        }
    }
}

/// Fetches `spec` into the package cache (or finds it among the local
/// packages) and returns its folder.
pub fn obtain(spec: &str) -> Result<PathBuf, String> {
    let packages = system();
    let spec = resolve(&packages, spec)?;
    let root = packages.obtain(&spec).map_err(|e| e.to_string())?;
    Ok(root.path().to_path_buf())
}

/// What `typst init` does: fetch the package and copy its template folder to `dest`.
pub fn init_template(spec: &str, dest: &Path) -> Result<(), String> {
    let packages = system();
    let spec = resolve(&packages, spec)?;
    let root = packages.obtain(&spec).map_err(|e| e.to_string())?;
    let manifest = std::fs::read_to_string(root.path().join("typst.toml")).map_err(|e| e.to_string())?;
    let manifest: toml::Table = manifest.parse().map_err(|e: toml::de::Error| e.to_string())?;
    let dir = manifest.get("template").and_then(|t| t.get("path")).and_then(|p| p.as_str())
        .ok_or_else(|| format!("{spec} is not a template"))?;
    copy_all(&root.path().join(dir), dest).map_err(|e| e.to_string())
}

/// Typst's package cache (`@preview`, downloaded) and data folder (`@local` and other namespaces).
pub fn dirs() -> (Option<PathBuf>, Option<PathBuf>) {
    (
        FsPackages::system_cache().map(|p| p.path().to_path_buf()),
        FsPackages::system_data().map(|p| p.path().to_path_buf()),
    )
}

/// Copies `from` into `to` recursively: symlinks as links, never overwriting.
pub fn copy_all(from: &Path, to: &Path) -> std::io::Result<()> {
    let meta = std::fs::symlink_metadata(from)?;
    if meta.file_type().is_symlink() {
        if to.symlink_metadata().is_ok() {
            return Err(std::io::Error::new(std::io::ErrorKind::AlreadyExists, format!("{} exists", to.display())));
        }
        #[cfg(unix)]
        return std::os::unix::fs::symlink(std::fs::read_link(from)?, to);
        #[cfg(not(unix))]
        return std::fs::copy(from, to).map(|_| ());
    }
    if meta.is_dir() {
        std::fs::create_dir_all(to)?;
        for entry in std::fs::read_dir(from)? {
            let entry = entry?;
            copy_all(&entry.path(), &to.join(entry.file_name()))?;
        }
        return Ok(());
    }
    if to.symlink_metadata().is_ok() {
        return Err(std::io::Error::new(std::io::ErrorKind::AlreadyExists, format!("{} exists", to.display())));
    }
    std::fs::copy(from, to).map(|_| ())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn copy_all_copies_and_never_overwrites() {
        let base = std::env::temp_dir().join(format!("plars-core-copy-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        std::fs::create_dir_all(base.join("a/sub")).unwrap();
        std::fs::write(base.join("a/main.typ"), "x").unwrap();
        std::fs::write(base.join("a/sub/b.typ"), "y").unwrap();
        copy_all(&base.join("a"), &base.join("b")).unwrap();
        assert_eq!(std::fs::read_to_string(base.join("b/sub/b.typ")).unwrap(), "y");
        assert!(copy_all(&base.join("a"), &base.join("b")).is_err());
    }

    #[test]
    fn bad_specs_are_rejected() {
        assert!(obtain("not a spec").is_err());
    }
}
