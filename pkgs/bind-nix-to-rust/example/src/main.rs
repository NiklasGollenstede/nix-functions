//! Multi-call example/test program for `bind-nix-to-rust`.
//! Each sub command only requires the Nix values used in its own module (and `common`), and checks for exactly those on startup.

mod cmd;
mod common;
#[path = "extra/misc_impl.rs"]
mod misc;

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let command = args.first().map(String::as_str).unwrap_or("");

    // Print all keys linked into the program (doesn't need any values).
    if command == "keys" {
        println!("{}", serde_json::to_string(&bind_nix_to_rust::keys(|_| true)).unwrap());
        return;
    }

    let modules: &[&str] = match command {
        "greet" => &["example::cmd::greet", "example::common"],
        "ports" => &["example::cmd::ports", "example::common"],
        "misc" => &["example::misc", "example::common"],
        _ => {
            eprintln!("usage: example (greet|ports|misc|keys)");
            std::process::exit(2);
        }
    };
    if let Err(err) = bind_nix_to_rust::check_modules(modules) {
        eprintln!("{err}");
        std::process::exit(3);
    }

    match command {
        "greet" => cmd::greet::run(),
        "ports" => cmd::ports::run(),
        "misc" => misc::run(),
        _ => unreachable!(),
    }
}
