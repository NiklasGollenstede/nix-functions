/*

# `bind-nix-to-rust`

Rust library crate to access Nix values that were bound to `nix!(...)` macro uses by `functions.lib.bindNixToRust` (see `../../lib/rust.nix`).

The crate is meant for Rust projects that are built by Nix flakes (with this repo as input), and is exported as package `bind-nix-to-rust` (and thus also added by `overlays.default`), whose output is the crate's source.
Since that is a store path, it can't be referenced from the `Cargo.toml` directly. Instead, link it into the project, at a (gitignored) location such as `.nix-deps/bind-nix-to-rust`, and add it as path dependency:
```toml
[dependencies]
bind-nix-to-rust = { path = ".nix-deps/bind-nix-to-rust" }
```
Create that link in the package's `postPatch` (and for development, e.g. in the `shellHook` of the dev shell), and bind the values to the built program, e.g.:
```nix
rustPlatform.buildRustPackage {
    # ...
    postPatch = ''mkdir -p .nix-deps && ln -sfnT ${pkgs.bind-nix-to-rust} .nix-deps/bind-nix-to-rust'';
    nativeBuildInputs = [ makeWrapper ];
    postFixup = ''wrapProgram $out/bin/<name> --set NIX_BIND_JSON ${writeText "bindings.json" (builtins.toJSON (inputs.functions.lib.bindNixToRust { srcDir = ./.; context = { inherit config pkgs; }; }).values)}'';
}
```
Since the program's children inherit its environment, they also see (and, if they use this crate as well, also use) `NIX_BIND_JSON`.
Programs may therefore wan to call `bind_nix_to_rust::init_and_unset_env()` first thing in `main`.

(Cargo treats path dependencies within the project's directory as workspace members. The crate therefore does not declare a workspace of its own.)

`.passthru.tests` has the crate's own tests, and builds and runs the (separate) example (multi-call) program in `./example/`, which uses the crate in exactly that way, with different (complete and partial) bindings.
The flake of this repo exports them as `checks.*.bind-nix-to-rust-*`, so they can be run with `nix build .#checks.x86_64-linux.bind-nix-to-rust-{eval,library,example,run}`.


## Implementation

```nix
#*/# end of MarkDown, beginning of NixPkgs package (callPackage argument):
dirname: inputs: { lib, runCommandLocal, rustPlatform, runCommand, writeText, jq, }: let

    inherit (import "${dirname}/../../lib/rust.nix" "${dirname}/../../lib" inputs) bindNixToRust;

    # The crate's source (excluding the example), as package.
    library = runCommandLocal "bind-nix-to-rust-0.1.0" {
        src = builtins.path { path = dirname; name = "bind-nix-to-rust-source"; filter = path: type: !(builtins.elem (baseNameOf path) [ "example" "target" "default.nix" ]); };
        passthru = { inherit tests; };
    } "cp -r --no-preserve=mode $src $out";

    example = rustPlatform.buildRustPackage {
        pname = "bind-nix-to-rust-example"; version = "0.0.0";
        src = builtins.path { path = "${dirname}/example"; name = "bind-nix-to-rust-example-source"; filter = path: type: !(builtins.elem (baseNameOf path) [ "target" ".nix-deps" ]); };
        cargoLock.lockFile = builtins.path { path = "${dirname}/example/Cargo.lock"; name = "Cargo.lock"; };
        postPatch = ''mkdir -p .nix-deps && ln -sfnT ${library} .nix-deps/bind-nix-to-rust'';
        meta.mainProgram = "example";
    };
    exampleDir = "${dirname}/example";

    context = {
        app.name = "example";
        users = { alice = { name = "Alice"; nickname = "Ali"; }; bob = { name = "Bob"; }; };
        greetings."en-US" = "Hello";
        services = { web = { port = 8080; tls = true; }; ssh.port = 22; };
        tools.script = writeText "script" "echo hi\n";
        attrs = { "with spaces"."and \"quotes\"" = "quoted!"; null = null; };
    };
    helpers = { lib = { inherit (lib) toUpper; }; };

    bindings = rec {
        # Everything reachable from `main.rs`:
        full = bindNixToRust { srcDir = exampleDir; entryPoints = [ "src/main.rs" ]; inherit context helpers; };
        # Only what the `greet` sub command needs:
        greet = full.override { entryPoints = [ "src/cmd/greet.rs" "src/common.rs" ]; };
        # A context where an optional value is missing:
        partial = greet.override (old: { context = old.context // { users = builtins.mapAttrs (_: user: builtins.removeAttrs user [ "nickname" ]) old.context.users; }; });
    };
    jsonFiles = builtins.mapAttrs (name: bound: writeText "${name}.json" (builtins.toJSON bound.values)) bindings;

    # Tests that are performed during evaluation.
    evalTests = let
        sameKeys = a: b: lib.sort lib.lessThan a == lib.sort lib.lessThan b;
        # Binds a single (temporary) source file:
        scan = text: let file = builtins.toFile "test.rs" text; in bindNixToRust {
            srcDir = dirOf file; entryPoints = [ (baseNameOf file) ];
            context = { a.b = 1; }; helpers = { h.x = 2; };
        };
        uses = text: map (_: { inherit (_) key expr required; }) (scan text).sites;
        cases = {
            greet-keys = sameKeys bindings.greet.keys [ "app.name" "greetings.\"en-US\"" "map(user:user.name)(builtins.attrValuesusers)" "users.alice.nickname" ];
            greet-files = sameKeys bindings.greet.files [ "src/cmd/greet.rs" "src/common.rs" ];
            full-files = sameKeys bindings.full.files [ "src/main.rs" "src/cmd/mod.rs" "src/cmd/greet.rs" "src/cmd/ports.rs" "src/common.rs" "src/extra/misc_impl.rs" "src/extra/included.rs" ];
            full-omits-missing = !(bindings.full.values ? "attrs.does.not.exist") && bindings.full.values ? "attrs.null" && bindings.full.values."attrs.null" == null;
            partial-omits-missing = !(bindings.partial.values ? "users.alice.nickname");
            # `unused.rs` contains a `throw`:
            all-files-scans-unused = !(builtins.tryEval (builtins.toJSON (bindings.full.override { entryPoints = null; }).values)).success;
            generated-code = lib.hasInfix "# Generated by »bindNixToRust« (" bindings.greet.code && lib.hasInfix "/src/cmd/greet.rs\n" bindings.greet.code;
            string-and-bare = uses ''nix!(a . b) + try_nix!("a.b") + nix![r#"c."d""#] + nix!{ f "x y" [ 1 2 ] }; '' == [
                { key = "a.b"; expr = "a . b"; required = true; }
                { key = "a.b"; expr = "a.b"; required = false; }
                { key = ''c."d"''; expr = ''c."d"''; required = true; }
                { key = ''f"x y"[12]''; expr = " f \"x y\" [ 1 2 ] "; required = true; }
            ];
            escapes = (builtins.head (uses ''nix!("a\\b\"c\n")'')).key == "a\\b\"c\n";
            bad-escape = !(builtins.tryEval (builtins.head (uses ''nix!("\x41")'')).key).success;
            ignores-comments-and-strings = uses ''// nix!(a)
                /* nix!(b) */ "nix!(c)" r#"nix!(d)"# ')' not_nix!(e) nix!(f /* ) */ ")" ')') '' == [ { key = "f\")\"')'"; expr = "f   \")\" ')'"; required = true; } ];
            collision = !(builtins.tryEval (scan ''nix!("ab"); nix!(a b);'').code).success;
            omission = (scan ''nix!(a.b) nix!(a.c) nix!(a) nix!(nope.x) nix!(nope) nix!(true) nix!(h.x) nix!(h.y) nix!(builtins.null) nix!(a.b + 1)'').values == {
                "a.b" = 1; a = { b = 1; }; true = true; "h.x" = 2; "builtins.null" = null; "a.b+1" = 2;
            };
            omission-null = ((scan ''nix!(a.c) nix!(nope)'').override { onMissing = "null"; }).values == { "a.c" = null; nope = null; };
            omission-throw = let code = ((scan ''nix!(a.c) nix!(nope)'').override { onMissing = "throw"; }).code; in lib.hasInfix "= (a.c);" code && lib.hasInfix "= (nope);" code && !(lib.hasInfix "omit" code);
            trailing-comment = (scan ''nix!("a.b # comment")'').values == { "a.b # comment" = 1; };
        };
        failed = builtins.attrNames (lib.filterAttrs (_: ok: !ok) cases);
    in if failed == [ ] then writeText "eval-tests" "${builtins.toJSON (builtins.attrNames cases)}\n" else throw "bind-nix-to-rust: failed eval tests: ${builtins.toJSON failed}";

    tests = {
        eval = evalTests;
        library = rustPlatform.buildRustPackage {
            pname = "bind-nix-to-rust-tests"; version = "0.1.0";
            src = library; cargoLock.lockFile = builtins.path { path = "${dirname}/Cargo.lock"; name = "Cargo.lock"; };
            installPhase = "touch $out";
        };
        inherit example;
        run = runCommand "bind-nix-to-rust-run" { nativeBuildInputs = [ example jq ]; passthru = { inherit bindings jsonFiles; }; } ''
            set -eu -o pipefail; set -x

            # The keys derived by Nix and by Rust must match.
            diff <(example keys | jq -S 'sort') <(jq -S 'sort' <<<${lib.escapeShellArg (builtins.toJSON bindings.full.keys)})

            export NIX_BIND_JSON=${jsonFiles.full}
            diff <(example greet) - <<'EOS'
            [example] Hello Alice and Bob!
            nickname: Ali
            EOS
            diff <(example ports) - <<'EOS'
            [example] web: 8080
            ssh: 22
            web: 8080 (tls)
            echo hi
            EOS
            diff <(example misc) - <<'EOS'
            [example] sum=10 nested=[1, 2, 4] null=None float=3 missing=true
            quoted=quoted! same=true
            multi_line=a-b-c included=INCLUDED
            EOS

            # Partial bindings only work for the parts of the program they were generated for:
            export NIX_BIND_JSON=${jsonFiles.greet}
            example greet >/dev/null
            code=0; example ports 2>err || code=$?
            [[ $code == 3 ]]
            grep -qF 'nix!(services.web.port)' err
            grep -qF 'nix!(tools.script)' err
            ! grep -qF 'app.name' err

            # Missing optional values:
            export NIX_BIND_JSON=${jsonFiles.partial}
            diff <(example greet) - <<'EOS'
            [example] Hello Alice and Bob!
            nickname: (no nickname)
            EOS

            # Missing JSON:
            unset NIX_BIND_JSON
            code=0; example greet 2>err || code=$?
            [[ $code == 3 ]]
            grep -qF 'NIX_BIND_JSON is not set' err

            set +x; touch $out
        '';
    };

in library
