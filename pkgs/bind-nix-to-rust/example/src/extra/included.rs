fn included() -> String {
    bind_nix_to_rust::nix!(lib.toUpper "included")
}
