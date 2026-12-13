//! Reads the Typst version from Cargo.lock, so `plars_typst_version` can't
//! drift from the compiler that is actually linked in.

fn main() {
    println!("cargo:rerun-if-changed=Cargo.lock");
    let lock = std::fs::read_to_string("Cargo.lock").unwrap_or_default();
    let mut version = None;
    let mut in_typst = false;
    for line in lock.lines() {
        let line = line.trim();
        if line == "[[package]]" {
            in_typst = false;
        } else if line == "name = \"typst\"" {
            in_typst = true;
        } else if in_typst {
            if let Some(v) = line.strip_prefix("version = ") {
                version = Some(v.trim_matches('"').to_string());
                break;
            }
        }
    }
    println!("cargo:rustc-env=PLARS_TYPST_VERSION={}", version.unwrap_or_else(|| "unknown".into()));
}
