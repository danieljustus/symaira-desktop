//! Publication ordering and source provenance are persistent repair contracts.
use symbrain_managed::{SourceOrigin, install_source, read_provenance};

#[test]
fn source_publication_identifies_installed_bytes_and_retains_binary_on_sidecar_failure() {
    let root = tempfile::tempdir().unwrap();
    let bin = root.path().join("managed");
    let origin = SourceOrigin {
        receiver_commit: "receiver123",
        module_dir: "browse",
        builder: b"native <tool> & identity",
    };
    install_source(&bin, "symbrowse", b"old source payload", origin).unwrap();
    let first = read_provenance(&bin, "symbrowse").unwrap().unwrap();
    assert_eq!(first.source, "brain-source");
    assert_eq!(first.receiver_commit, "receiver123");
    let record = std::fs::read_to_string(bin.join("symbrowse.provenance.json")).unwrap();
    assert!(record.contains("\\u003ctool\\u003e \\u0026"));
    let value: serde_json::Value = serde_json::from_str(&record).unwrap();
    assert_eq!(value["version"], "");
    assert_eq!(value["builder"], "native <tool> & identity");
    assert_eq!(
        value["binary_sha256"],
        symbrain_managed::sha256_file(&bin.join("symbrowse")).unwrap()
    );
    std::fs::remove_file(bin.join("symbrowse.provenance.json")).unwrap();
    std::fs::create_dir(bin.join("symbrowse.provenance.json")).unwrap();
    let failure = install_source(&bin, "symbrowse", b"new source payload", origin).unwrap_err();
    assert!(
        failure
            .to_string()
            .contains("record provenance for symbrowse")
    );
    assert_eq!(
        std::fs::read(bin.join("symbrowse")).unwrap(),
        b"new source payload"
    );
    assert!(bin.join("symbrowse.provenance.json").is_dir());
    assert_eq!(
        std::fs::read_dir(&bin).unwrap().count(),
        2,
        "atomic temporary files must be removed on failure"
    );
}

fn source_install(bin: &std::path::Path) {
    let origin = SourceOrigin {
        receiver_commit: "receiver123",
        module_dir: "browse",
        builder: b"native identity",
    };
    install_source(bin, "symbrowse", b"#!/bin/sh\nexit 0\n", origin).unwrap();
}

/// The sidecar the real `setup --from-source` writer (`install_source`) produces
/// is accepted by the shared verifier that lookup and doctor both use.
#[test]
fn the_real_source_writer_output_is_a_verified_source_build() {
    let root = tempfile::tempdir().unwrap();
    let bin = root.path().join("managed");
    source_install(&bin);
    assert!(symbrain_managed::is_verified_source_build(
        &bin,
        "symbrowse"
    ));
    // Setup's looser check agrees on what the writer produced.
    assert!(symbrain_managed::is_brain_source_install(&bin, "symbrowse"));
    assert!(!symbrain_managed::is_verified_source_build(
        &bin, "symscope"
    ));
}

#[test]
fn a_binary_that_no_longer_matches_its_sidecar_is_not_a_verified_source_build() {
    let root = tempfile::tempdir().unwrap();
    let bin = root.path().join("managed");
    source_install(&bin);
    std::fs::write(bin.join("symbrowse"), b"#!/bin/sh\necho swapped\n").unwrap();
    assert!(!symbrain_managed::is_verified_source_build(
        &bin,
        "symbrowse"
    ));
    // Setup's Go-compatible check still sees the intent; only the verifier is strict.
    assert!(symbrain_managed::is_brain_source_install(&bin, "symbrowse"));
}

#[test]
fn a_sidecar_without_a_usable_hash_or_with_another_source_is_refused() {
    let root = tempfile::tempdir().unwrap();
    let bin = root.path().join("managed");
    source_install(&bin);
    let sidecar = bin.join("symbrowse.provenance.json");
    let good = std::fs::read_to_string(&sidecar).unwrap();
    let mut value: serde_json::Value = serde_json::from_str(&good).unwrap();
    for (key, replacement) in [
        ("binary_sha256", serde_json::json!("")),
        ("binary_sha256", serde_json::json!("not-a-hash")),
        ("source", serde_json::json!("release")),
    ] {
        let original = value[key].clone();
        value[key] = replacement;
        std::fs::write(&sidecar, value.to_string()).unwrap();
        assert!(
            !symbrain_managed::is_verified_source_build(&bin, "symbrowse"),
            "{key} {}",
            value[key]
        );
        value[key] = original;
    }
    std::fs::write(&sidecar, value.to_string()).unwrap();
    assert!(symbrain_managed::is_verified_source_build(
        &bin,
        "symbrowse"
    ));
    // Same key semantics as setup and doctor always had: keys fold case.
    std::fs::write(&sidecar, good.replace("\"source\"", "\"Source\"")).unwrap();
    assert!(symbrain_managed::is_verified_source_build(
        &bin,
        "symbrowse"
    ));
    std::fs::write(&sidecar, "x".repeat(20 * 1024)).unwrap();
    assert!(!symbrain_managed::is_verified_source_build(
        &bin,
        "symbrowse"
    ));
}

#[cfg(unix)]
#[test]
fn symlinked_sidecars_and_binaries_are_refused() {
    use std::os::unix::fs::symlink;
    let root = tempfile::tempdir().unwrap();
    let bin = root.path().join("managed");
    source_install(&bin);

    let real_sidecar = root.path().join("elsewhere.json");
    std::fs::rename(bin.join("symbrowse.provenance.json"), &real_sidecar).unwrap();
    symlink(&real_sidecar, bin.join("symbrowse.provenance.json")).unwrap();
    assert!(!symbrain_managed::is_verified_source_build(
        &bin,
        "symbrowse"
    ));
    std::fs::remove_file(bin.join("symbrowse.provenance.json")).unwrap();
    std::fs::rename(&real_sidecar, bin.join("symbrowse.provenance.json")).unwrap();
    assert!(symbrain_managed::is_verified_source_build(
        &bin,
        "symbrowse"
    ));

    let real_binary = root.path().join("elsewhere-bin");
    std::fs::rename(bin.join("symbrowse"), &real_binary).unwrap();
    symlink(&real_binary, bin.join("symbrowse")).unwrap();
    assert!(!symbrain_managed::is_verified_source_build(
        &bin,
        "symbrowse"
    ));
}
