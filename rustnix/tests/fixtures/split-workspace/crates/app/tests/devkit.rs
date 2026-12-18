#[test]
fn devkit_is_available_to_tests() {
    assert_eq!(split_devkit::marker(), "split-devkit");
}
