// Not imported anywhere, so the scanner must not find this:
fn _unused() -> String { bind_nix_to_rust::nix!(throw "scanned an unused file") }
