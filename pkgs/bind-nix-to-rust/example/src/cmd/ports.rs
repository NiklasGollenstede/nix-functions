use bind_nix_to_rust::nix;
use std::collections::BTreeMap;

#[derive(serde::Deserialize)]
struct Service {
    port: u16,
    #[serde(default)]
    tls: bool,
}

pub fn run() {
    let services: BTreeMap<String, Service> = nix!(services);
    let web_port: u16 = nix! [ services.web.port ];
    println!("[{}] web: {web_port}", crate::common::app_name());
    for (name, service) in services {
        println!("{name}: {}{}", service.port, if service.tls { " (tls)" } else { "" });
    }
    // A derivation is bound as its `outPath`:
    let script: &str = nix! { tools.script };
    print!("{}", std::fs::read_to_string(script).unwrap());
}
