// This file is imported via `#[path]`. It tests some syntactic edge cases.
use bind_nix_to_rust::{nix, try_nix};

// The scanner must ignore uses in comments: nix!(throw "scanned a comment")
/* and in block comments: nix!(throw "scanned a block comment") */

include!("included.rs");

pub fn run() {
    let _ignored = "the scanner must ignore uses in strings: nix!(throw \"scanned a string\")";
    let _ignored = r#"and raw strings: nix!(throw "scanned a raw string")"#;
    let _char = ')'; // must not confuse the bracket matching
    let sum: i64 = nix!("builtins.foldl' (a: b: a + b) 0 [ 1 2 3 (4) ]"); // (`'` can only be used in the string form)
    let nested: Vec<i64> = nix!({ a = [ 1 (2) ]; b = { c = 3; }; }.a ++ [ ({ d = 4; }).d ]);
    let quoted: String = nix!(r#"attrs."with spaces"."and \"quotes\"""#);
    let same_quoted: String = nix!(attrs."with spaces"."and \"quotes\"");
    let null: Option<String> = nix!(attrs.null);
    let float: f64 = nix!(1.5 * 2);
    let missing = try_nix!(attrs.does.not.exist).map(|()| ()).is_err();
    let multi_line: String = nix!(
        builtins.concatStringsSep "-" [
            "a"   "b"
            "c"
        ]
    );
    println!("[{}] sum={sum} nested={nested:?} null={null:?} float={float} missing={missing}", crate::common::app_name());
    println!("quoted={quoted} same={}", quoted == same_quoted);
    println!("multi_line={multi_line} included={}", included());
}
