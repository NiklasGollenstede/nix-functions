use bind_nix_to_rust::{nix, try_nix};

pub fn run() {
    let names: Vec<String> = nix!(map (user: user.name) (builtins.attrValues users));
    let greeting: String = nix!("greetings.\"en-US\"");
    let nickname: String = try_nix!(users.alice.nickname).unwrap_or_else(|_| "(no nickname)".into());
    println!("[{}] {greeting} {}!", crate::common::app_name(), names.join(" and "));
    println!("nickname: {nickname}");
}
