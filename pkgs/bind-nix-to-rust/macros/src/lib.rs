//! Implementation detail of `bind-nix-to-rust`: turns the arguments of a `nix!(...)`/`try_nix!(...)` invocation into the key under which `bindNixToRust` (in Nix) stores the evaluated value.
//!
//! The key derivation has to match `lib/rust.nix` exactly:
//! * **String form**: if the argument is exactly one (normal or raw) string literal, then the key is the string's (unescaped) value. Only the escapes `\\`, `\"`, `\'`, `\n`, `\r`, and `\t` are allowed.
//! * **Bare form**: otherwise, the key is the concatenation of the textual representations of all tokens (recursively, including group delimiters), i.e., the source text with all whitespace outside of string literals removed.

use proc_macro::{Delimiter, Literal, TokenStream, TokenTree};

/// Expands to the key (as `&'static str` literal) for the Nix expression passed as argument.
#[proc_macro]
pub fn key(input: TokenStream) -> TokenStream {
    let tokens: Vec<TokenTree> = flatten_invisible(input);
    if tokens.is_empty() {
        return compile_error("`nix!(...)` requires a Nix expression as argument");
    }
    let key = if tokens.len() == 1 {
        match &tokens[0] {
            TokenTree::Literal(lit) => match string_literal_value(&lit.to_string()) {
                Some(Ok(value)) => value,
                Some(Err(err)) => return compile_error(&err),
                None => concat(&tokens),
            },
            _ => concat(&tokens),
        }
    } else {
        concat(&tokens)
    };
    TokenStream::from(TokenTree::Literal(Literal::string(&key)))
}

/// Removes invisible (`Delimiter::None`) groups, which `macro_rules!` may introduce when forwarding captured fragments.
fn flatten_invisible(input: TokenStream) -> Vec<TokenTree> {
    let mut out = Vec::new();
    for tt in input {
        match tt {
            TokenTree::Group(group) if group.delimiter() == Delimiter::None => {
                out.extend(flatten_invisible(group.stream()))
            }
            tt => out.push(tt),
        }
    }
    out
}

fn concat(tokens: &[TokenTree]) -> String {
    let mut out = String::new();
    for tt in tokens {
        push_token(&mut out, tt);
    }
    out
}

fn push_token(out: &mut String, tt: &TokenTree) {
    match tt {
        TokenTree::Group(group) => {
            let (open, close) = match group.delimiter() {
                Delimiter::Parenthesis => ("(", ")"),
                Delimiter::Brace => ("{", "}"),
                Delimiter::Bracket => ("[", "]"),
                Delimiter::None => ("", ""),
            };
            out.push_str(open);
            for tt in group.stream() {
                push_token(out, &tt);
            }
            out.push_str(close);
        }
        TokenTree::Punct(punct) => out.push(punct.as_char()),
        TokenTree::Ident(ident) => out.push_str(&ident.to_string()),
        TokenTree::Literal(lit) => out.push_str(&lit.to_string()),
    }
}

/// If `repr` is the source representation of a (non-byte, non-C) string literal, returns its value (or an error for unsupported escapes).
fn string_literal_value(repr: &str) -> Option<Result<String, String>> {
    if let Some(rest) = repr.strip_prefix('r') {
        let hashes = rest.len() - rest.trim_start_matches('#').len();
        let inner = rest[hashes..].strip_prefix('"')?;
        let inner = inner.strip_suffix(&"#".repeat(hashes))?.strip_suffix('"')?;
        return Some(Ok(inner.to_owned()));
    }
    let inner = repr.strip_prefix('"')?.strip_suffix('"')?;
    let mut out = String::with_capacity(inner.len());
    let mut chars = inner.chars();
    while let Some(c) = chars.next() {
        if c != '\\' {
            out.push(c);
            continue;
        }
        match chars.next() {
            Some('\\') => out.push('\\'),
            Some('"') => out.push('"'),
            Some('\'') => out.push('\''),
            Some('n') => out.push('\n'),
            Some('r') => out.push('\r'),
            Some('t') => out.push('\t'),
            other => {
                return Some(Err(format!(
                    "unsupported escape sequence `\\{}` in `nix!(\"...\")` (only `\\\\`, `\\\"`, `\\'`, `\\n`, `\\r`, and `\\t` are supported; consider using a raw string literal `r#\"...\"#`)",
                    other.map(String::from).unwrap_or_default()
                )))
            }
        }
    }
    Some(Ok(out))
}

fn compile_error(message: &str) -> TokenStream {
    format!("::core::compile_error!({:?})", message).parse().unwrap()
}
