//! `pr-peek tern install`: install the Tern plugin bundled in this binary.
//!
//! The plugin's files are compiled in, so the installed copy always matches
//! the binary that installed it. `pr-peek update` re-runs the install from
//! the new binary whenever a copy is installed, keeping the two in step.

use anyhow::{Context, Result, bail};
use std::{
    env,
    path::{Path, PathBuf},
    process::{Command, Output},
};

use crate::update::TempDir;

/// The manifest `id`; Tern installs the package as `<plugins>/<id>`.
const PLUGIN_ID: &str = "pr-peek";
const MANIFEST: &str = include_str!("../tern/plugin.toml");
/// The manifest's `host` entry, relative to the package root.
const HOST_ENTRY: &str = "plugin/host.luau";
const HOST: &str = include_str!("../tern/plugin/host.luau");

/// Run `tern` with `args`, capturing its output.
fn tern(args: &[&str]) -> Result<Output> {
    Command::new("tern").args(args).output().map_err(|err| {
        if err.kind() == std::io::ErrorKind::NotFound {
            anyhow::anyhow!("the `tern` command is not on PATH; is Tern installed?")
        } else {
            anyhow::Error::new(err).context("failed to run `tern`")
        }
    })
}

/// Tern's plugins folder, as `tern plugin dir` reports it.
fn plugins_dir() -> Result<PathBuf> {
    let out = tern(&["plugin", "dir"])?;
    if !out.status.success() {
        bail!(
            "`tern plugin dir` failed: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        );
    }
    let dir = String::from_utf8(out.stdout).context("`tern plugin dir` printed non-UTF-8")?;
    Ok(PathBuf::from(dir.trim_end_matches(['\r', '\n'])))
}

/// True when the plugin is installed as a copy (not linked). Any failure to
/// ask Tern, including Tern not being installed, counts as not installed.
pub fn is_installed() -> bool {
    plugins_dir().is_ok_and(|dir| dir.join(PLUGIN_ID).join("plugin.toml").is_file())
}

/// The manifest with its top-level `version` replaced by `version`, so
/// `tern plugin list` shows which pr-peek release installed the plugin.
fn stamp_version(manifest: &str, version: &str) -> String {
    let mut stamped = false;
    let mut out = String::with_capacity(manifest.len());
    for line in manifest.lines() {
        let is_version = !stamped
            && line
                .split_once('=')
                .is_some_and(|(key, _)| key.trim() == "version");
        if is_version {
            out.push_str(&format!("version = \"{version}\""));
            stamped = true;
        } else {
            out.push_str(line);
        }
        out.push('\n');
    }
    out
}

/// Write the bundled package into `root`.
fn write_package(root: &Path) -> Result<()> {
    let host = root.join(HOST_ENTRY);
    std::fs::create_dir_all(host.parent().expect("HOST_ENTRY has a directory"))?;
    std::fs::write(
        root.join("plugin.toml"),
        stamp_version(MANIFEST, env!("CARGO_PKG_VERSION")),
    )?;
    std::fs::write(host, HOST)?;
    Ok(())
}

pub fn install() -> Result<()> {
    // A linked checkout blocks `install --force`; replace the link with the
    // bundled copy. Unlink fails harmlessly when the plugin isn't linked.
    if tern(&["plugin", "unlink", PLUGIN_ID])?.status.success() {
        println!("Unlinked the {PLUGIN_ID} plugin checkout; installing the bundled copy instead.");
    }

    let staging = TempDir {
        path: env::temp_dir().join(format!("pr-peek-tern-{}", std::process::id())),
    };
    write_package(&staging.path).context("failed to stage the Tern plugin")?;

    // Inherit stdio so Tern's own report (installed version, reload
    // problems) reaches the user.
    let status = Command::new("tern")
        .args(["plugin", "install", "--force"])
        .arg(&staging.path)
        .status()
        .context("failed to run `tern plugin install`")?;
    if !status.success() {
        bail!("`tern plugin install` failed");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stamp_version_replaces_only_the_top_level_version() {
        let manifest =
            "schema = 1\nid = \"x\"\nversion = \"0.1.0\"\n\n[[lenses]]\nversion = \"keep\"\n";
        assert_eq!(
            stamp_version(manifest, "9.8.7"),
            "schema = 1\nid = \"x\"\nversion = \"9.8.7\"\n\n[[lenses]]\nversion = \"keep\"\n"
        );
    }

    #[test]
    fn bundled_manifest_names_the_bundled_host_entry() {
        assert!(
            MANIFEST
                .lines()
                .any(|line| line == format!("host = \"{HOST_ENTRY}\"")),
            "tern/plugin.toml's host entry must match HOST_ENTRY"
        );
    }

    #[test]
    fn write_package_lays_out_the_stamped_plugin() {
        let staging = TempDir {
            path: env::temp_dir().join(format!("pr-peek-tern-test-{}", std::process::id())),
        };
        write_package(&staging.path).unwrap();

        let manifest = std::fs::read_to_string(staging.path.join("plugin.toml")).unwrap();
        assert!(manifest.contains(&format!("version = \"{}\"", env!("CARGO_PKG_VERSION"))));
        assert_eq!(
            std::fs::read_to_string(staging.path.join(HOST_ENTRY)).unwrap(),
            HOST
        );
    }
}
