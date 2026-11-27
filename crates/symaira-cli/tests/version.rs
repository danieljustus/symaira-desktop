//! N2a acceptance: one version for the product, under the new tool name.
#![deny(unsafe_code)]

mod support;
use support::{run, scratch, unified};

#[test]
fn version_text_and_json_name_the_product() {
    let root = scratch("version");
    let text = run(&root, &unified(), &["version"]);
    assert!(text.status.success());
    assert_eq!(text.stdout, b"symaira devel\n");
    assert!(text.stderr.is_empty());

    let flag = run(&root, &unified(), &["--version"]);
    assert!(flag.status.success());
    assert_eq!(flag.stdout, b"symaira version devel\n");

    for args in [
        vec!["version", "--json"],
        vec!["version", "--output", "json"],
    ] {
        let json = run(&root, &unified(), &args);
        assert!(json.status.success(), "{args:?}");
        assert_eq!(
            json.stdout, b"{\"tool\":\"symaira\",\"version\":\"devel\",\"schema_version\":1}\n",
            "{args:?}"
        );
        assert!(json.stderr.is_empty());
    }
}
