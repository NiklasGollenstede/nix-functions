use bind_nix_to_rust::nix;

/// Borrows the string from the loaded values.
pub fn app_name() -> &'static str {
    nix!(app.name)
}
