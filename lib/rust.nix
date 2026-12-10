dirname: inputs: let
    inherit (inputs.nixpkgs.sourceInfo.unpatched or inputs.nixpkgs) lib;
    inherit (import "${dirname}/vars.nix" dirname inputs) withOverride;
in {

    ## Allows using Nix values in Rust programs, similar to what »substituteImplicit« does for bash scripts:
    #  The Rust code uses the macros »nix!(<expr>)« and »try_nix!(<expr>)« from the Rust crate in »pkgs/bind-nix-to-rust/« (of this repo).
    #  This function scans the Rust sources for those macros, evaluates each »<expr>« (as Nix code, with the attributes of »helpers« and »context« in scope), and returns the results as a JSON-compatible attrset »values«.
    #  Write that to a file (e.g. »pkgs.writeText "bindings.json" (builtins.toJSON bound.values)«), and pass its path to the Rust program in the environment variable »NIX_BIND_JSON« (or load it explicitly). At run time, the macros then return the respective values (deserialized into whatever type the Rust code needs).
    #  Since the JSON is bound at run time, the same compiled Rust program can be used with different (and partial) contexts. For multi-call programs (or crates with multiple binaries), »entryPoints« can be used to only scan (and thus evaluate) the parts of the program that are needed.
    #
    #  The macro argument can be written either as a single string literal (normal or raw: »nix!("foo.\"bar\"")«, »nix!(r#"foo."bar""#)«), or as bare tokens (»nix!(foo."bar")«).
    #  The bare form is only possible for expressions that the Rust lexer accepts (e.g., no »''strings''«, no »'« in identifiers, and no comments or »\$« in strings).
    #  The JSON keys are: for the string form, the (unescaped) string value (only the escapes »\\«, »\"«, »\'«, »\n«, »\r«, and »\t« are supported); for the bare form, the source text with all whitespace and comments outside of string literals removed. Expressions that result in the same key must be identical.
    #
    #  The Rust source files are found by starting at »entryPoints«, and (best-effort) following »mod <name>;« declarations (incl. »#[path = "..."]« attributes) and »include!("...")«s.
    #  Declarations that are disabled by »#[cfg]« attributes are followed as well (if the target file exists). Declarations inside inline modules (»mod foo { mod bar; }«) are resolved as if they were not nested.
    #  Macros (and declarations) in comments and string literals are ignored, but macros used through another name (»use ...::nix as foo;«) or inside other macro definitions are not supported.
    #  Limitations of the (regex-based) lexer: block comments can't be nested, raw strings can have at most two »#«s, and single tokens (comments and string literals) longer than some 10'000s of characters overflow the regex engine's stack.
    #
    #  If an expression is a pure attribute path (like »config.networking."hostName"«), and that path does not exist, then (by default) the value is omitted from the result (which the »try_nix!« macro reports as error, and »nix!« as panic).
    #  Other values have to be valid for »builtins.toJSON«. That means: derivations (and anything else with an ».outPath«) are serialized as their ».outPath«, »path«s are copied to the store, and functions throw. Any string contexts are retained in »values« (and thus in the JSON), so that a file written from it references all store paths it contains.
    #
    #  Returns an attrset with:
    #  * »values«: attrset mapping each key to its evaluated value (excluding omitted values).
    #  * »keys«: sorted list of all keys found in the source.
    #  * »exprs«: attrset mapping each key to the expression it was derived from.
    #  * »sites«: list of all macro uses found, as »{ key; expr; required; file; }«.
    #  * »files«: list of scanned files (relative to »srcDir«).
    #  * »code«: the Nix code that is evaluated to produce »values«.
    #  * »override«: function to call this function again with some of the arguments changed (see »withOverride«).
    bindNixToRust = withOverride (args@{
        srcDir, # The root directory of the Rust crate (or anything above it), as path.
        entryPoints ? null, # If »null«, scans all ».rs« files in »srcDir« (except in »target/« directories). Otherwise, a list of paths (relative to »srcDir«) of Rust files from which to start scanning, which can be used to skip (scanning and evaluating) the parts of the program that are not required. Files named »main.rs«, »lib.rs«, or »build.rs«, and files directly in »bin/«, »examples/«, »tests/«, or »benches/« directories are crate roots (whose sub-modules are files next to them), any other file is assumed to be a non-root module file (i.e., its sub-modules are in a directory with the file's name).
        context, # The attrset whose attributes are in scope for all expressions.
        helpers ? { }, # Attrset of additional attributes that are in scope for all expressions (with lower priority than »context«).
        onMissing ? "omit", # What to do if an expression that is a pure attribute path does not exist: »"omit"« the value, set it to »"null"«, or »"throw"«.
        mapValue ? (key: value: value), # Function that gets called with each key and evaluated value. Its result is used as value instead.
    }: override: let

        ## Utils

        dirOf' = path: let dir = dirOf path; in if dir == "." then "" else dir;
        # Normalizes a relative path (removing ».«, »..«, and empty segments).
        normalize = path: builtins.concatStringsSep "/" (builtins.foldl' (acc: seg: (
            if seg == "" || seg == "." then acc else if seg == ".." && acc != [ ] && lib.last acc != ".." then lib.init acc else acc ++ [ seg ]
        )) [ ] (lib.splitString "/" path));
        isCrateRoot = path: (builtins.elem (baseNameOf path) [ "main.rs" "lib.rs" "build.rs" ]) || (builtins.elem (baseNameOf (dirOf' path)) [ "bin" "examples" "tests" "benches" ]);
        # Directory of the sub-modules of a (non-root) module file.
        modDir = path: if baseNameOf path == "mod.rs" then dirOf' path else lib.removeSuffix ".rs" path;
        stripWhitespace = builtins.replaceStrings [ " " "\t" "\n" "\r" ] [ "" "" "" "" ];
        # Whether »name« is always in scope in Nix (and takes precedence over »with«).
        isGlobal = name: builtins.elem name [
            "builtins" "true" "false" "null" "abort" "baseNameOf" "break" "derivation" "derivationStrict" "dirOf" "fetchGit" "fetchMercurial" "fetchTarball" "fetchTree" "fromTOML" "import" "isNull" "map" "placeholder" "removeAttrs" "scopedImport" "throw" "toString"
        ] || (lib.hasPrefix "__" name && builtins ? ${lib.removePrefix "__" name});

        ## Lexing

        # Splits Rust source code into a list of strings (other code) and »{ kind; text; }« tokens of these »kind«s: "comment", "string" (incl. raw/byte strings), "char", "mod" (declaration incl. attributes), "include", "head" (of a »nix!«-like macro, incl. opening bracket), "open"/"close" (brackets).
        # Nix uses (libstdc++'s) »std::regex« (POSIX extended), which backtracks, (exhaustively) searching for the longest match at each position, with one level of recursion per repeated item. The individual token patterns are therefore written such that they are unambiguous (every input has at most one way to match each of them).
        # The cost is thus roughly linear in the length of the text times the number of alternatives (plus quadratic in the length of individual identifiers, for the »head« pattern), and the (stack) memory linear in the length of the longest token.
        lexRust = let
            regex = "(${builtins.concatStringsSep "|" [
                ''//[^${"\n"}]*'' # line comment
                ''/[*]([^*]|[*]+[^*/])*[*]+/'' # block comment
                ''b?r"[^"]*"'' ''b?r#"([^"]|"+[^"#])*"+#'' ''b?r##"([^"]|"+[^"#]|"+#[^#])*"+##'' # raw strings
                ''b?"([^"\\]|\\.)*"'' # string
                "b?'([^'\\\\]{1,4}|\\\\[^']{1,9}|\\\\')'" # char (»{1,4}« for multi-byte characters; this also matches lifetimes that are followed by a »'« within four bytes (e.g. »<'a,'b>«), which only hides those bytes from the lexer, and is irrelevant in valid Rust)
                ''(#[[][^]]*[]][[:space:]]*)*(pub([(][^)]*[)])?[[:space:]]+)?mod[[:space:]]+(r#)?[A-Za-z_][A-Za-z0-9_]*[[:space:]]*;'' # mod declaration
                ''include![[:space:]]*[(][[:space:]]*"[^"]*"[[:space:]]*[)]'' # include
                ''(try_)?nix![[:space:]]*[[({]'' # macro head (or the end of a longer identifier, see »classify«)
                ''[][(){}]'' # bracket
            ]})";
            classify = prev: text: let
                first = builtins.substring 0 1 text; last = builtins.substring (builtins.stringLength text - 1) 1 text;
            in if builtins.stringLength text == 1 then (
                if builtins.elem text [ "(" "[" "{" ] then "open" else "close"
            ) else if first == "/" then "comment"
            else if builtins.elem last [ "(" "[" "{" ] then (
                # If the macro head pattern matched the end of a longer identifier (e.g. »not_nix!(«), then this is just an opening bracket:
                if prev != "" && builtins.match "[A-Za-z0-9_]" (builtins.substring (builtins.stringLength prev - 1) 1 prev) != null then "open" else "head"
            )
            else if last == ";" then "mod"
            else if last == ")" then "include"
            else if first == "'" || builtins.substring 0 2 text == "b'" then "char"
            else "string";
        in text: let parts = builtins.split regex text; in builtins.genList (i: let part = builtins.elemAt parts i; in (
            if builtins.isString part then part else let text = builtins.head part; in { kind = classify (builtins.elemAt parts (i - 1)) text; inherit text; }
        )) (builtins.length parts); # (»builtins.split« always alternates strings and matches)

        ## Parsing

        # Finds all »nix!« and »try_nix!« macro uses in the lexed »parts« of a file, and returns them as »{ key; expr; required; }«.
        findMacroUses = parts: (builtins.foldl' (state: part: (
            if builtins.isString part then (
                if state.depth > 0 then state // { buf = state.buf ++ [ part ]; } else state
            ) else if part.kind == "comment" then (
                if state.depth > 0 then state // { buf = state.buf ++ [ " " ]; } else state
            ) else if state.depth == 0 then (
                if part.kind != "head" then state else (
                    state // { depth = 1; buf = [ ]; required = !(lib.hasPrefix "try_" part.text); }
                )
            ) else if part.kind == "head" || part.kind == "open" then ( # (a (nested) macro head is only relevant as opening bracket here)
                state // { depth = state.depth + 1; buf = state.buf ++ [ part ]; }
            ) else if part.kind == "close" then (
                if state.depth == 1 then (
                    state // { depth = 0; uses = state.uses ++ [ ((parseMacroArg state.buf) // { inherit (state) required; }) ]; }
                ) else (
                    state // { depth = state.depth - 1; buf = state.buf ++ [ part ]; }
                )
            ) else (
                state // { buf = state.buf ++ [ part ]; }
            )
        )) { depth = 0; buf = [ ]; required = true; uses = [ ]; } parts).uses;

        # Turns the (lexed) argument of a »nix!« macro into »{ key; expr; }«, see above.
        parseMacroArg = parts: let
            significant = builtins.filter (part: !(builtins.isString part) || stripWhitespace part != "") parts;
            single = let part = builtins.head significant; in if builtins.length significant == 1 && part.kind or null == "string" then part.text else null;
            first = builtins.substring 0 1 single; length = builtins.stringLength single;
            hashes = builtins.stringLength (builtins.head (builtins.match ''r(#*)".*'' single));
            value = if first == "r" then (
                builtins.substring (hashes + 2) (length - 2 * hashes - 3) single
            ) else unescapeRustString (builtins.substring 1 (length - 2) single);
            textOf = part: if builtins.isString part then part else part.text;
            key = lib.concatMapStrings (part: if builtins.elem (part.kind or null) [ "string" "char" ] then part.text else stripWhitespace (textOf part)) parts;
        in if single != null && (first == "r" || first == "\"") then { key = value; expr = value; } else { inherit key; expr = lib.concatMapStrings textOf parts; };

        unescapeRustString = string: lib.concatMapStrings (part: if builtins.isString part then part else let c = builtins.head part; in {
            "\\" = "\\"; "\"" = "\""; "'" = "'"; n = "\n"; r = "\r"; t = "\t";
        }.${c} or (throw "bindNixToRust: unsupported escape sequence »\\${c}« in Rust string literal ${builtins.toJSON string}")) (builtins.split ''\\(.)'' string);

        # If »expr« is a (non-empty) attribute path, returns »{ root = "<first name>"; hasRest = bool; }«.
        parseAttrPath = expr: let
            name = ''[A-Za-z_][A-Za-z0-9_'-]*'';
            attr = ''(${name}|"([^"\\$]|\\[^$])*")'';
            match = builtins.match ''[[:space:]]*(${name})[[:space:]]*(([.][[:space:]]*${attr}[[:space:]]*)*)'' expr;
        in if match == null then null else { root = builtins.head match; hasRest = builtins.elemAt match 1 != ""; };

        # Returns the Rust source files that »file« (»{ key = <path relative to srcDir>; childDir; parts; }«) references via »mod« declarations or »include!«s, in the same format.
        rustFileRefs = file: builtins.filter (ref: builtins.pathExists (srcDir + "/${ref.key}")) (builtins.concatMap (part: (
            if builtins.isString part then [ ] else if part.kind == "mod" then (let
                pathAttr = builtins.match ''.*#[[][[:space:]]*path[[:space:]]*=[[:space:]]*"([^"]*)"[[:space:]]*[]].*'' part.text;
                modName = builtins.elemAt (builtins.match ''.*mod[[:space:]]+(r#)?([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*;'' part.text) 1;
            in if pathAttr != null then (let key = normalize "${dirOf' file.key}/${builtins.head pathAttr}"; in [
                (mkFile key (dirOf' key)) # (»#[path]« modules are treated like »mod.rs« files)
            ]) else [
                (mkFile (normalize "${file.childDir}/${modName}.rs") (normalize "${file.childDir}/${modName}"))
                (mkFile (normalize "${file.childDir}/${modName}/mod.rs") (normalize "${file.childDir}/${modName}"))
            ]) else if part.kind == "include" then [
                (mkFile (normalize "${dirOf' file.key}/${builtins.head (builtins.match ''include![[:space:]]*[(][[:space:]]*"([^"]*)"[[:space:]]*[)]'' part.text)}") file.childDir)
            ] else [ ]
        )) file.parts);

        ## Intermediates

        # (»parts« is evaluated lazily, i.e., only for files that exist and are not duplicates.)
        mkFile = key: childDir: { inherit key childDir; parts = lexRust (builtins.readFile (srcDir + "/${key}")); };
        scanned = if entryPoints == null then (
            map (path: mkFile (lib.removePrefix "${toString srcDir}/" (toString path)) null) (builtins.filter (path: (
                (lib.hasSuffix ".rs" (toString path)) && !(lib.hasInfix "/target/" (lib.removePrefix (toString srcDir) (toString path)))
            )) (lib.filesystem.listFilesRecursive srcDir))
        ) else builtins.genericClosure {
            startSet = map (path: let key = normalize path; in mkFile key (if isCrateRoot key then dirOf' key else modDir key)) entryPoints;
            operator = rustFileRefs;
        };
        files = map (_: _.key) scanned;

        sites = builtins.concatMap (file: map (use: use // { file = file.key; }) (findMacroUses file.parts)) scanned;
        sitesByKey = builtins.groupBy (_: _.key) sites;
        exprs = builtins.mapAttrs (key: sites: let
            exprs = lib.unique (map (_: _.expr) sites);
        in if builtins.length exprs == 1 then builtins.head exprs else throw "bindNixToRust: these different expressions result in the same key ${builtins.toJSON key}:\n${builtins.concatStringsSep "\n" (map (site: "${site.file}: ${site.expr}") sites)}") sitesByKey;
        keys = builtins.attrNames exprs;

        # Wraps pure attribute paths such that they evaluate to »omit« if they don't exist. Whether the root name exists can be decided statically. For the rest of the path, »or« does the job.
        wrapExpr = expr: let path = parseAttrPath expr; in (
            if onMissing == "throw" || path == null then expr
            else if !(isGlobal path.root || context ? ${path.root} || helpers ? ${path.root}) then "__bindNixToRust.omit"
            else if path.hasRest then "${expr} or __bindNixToRust.omit" else expr
        );
        code = builtins.unsafeDiscardStringContext (''
            # Generated by »bindNixToRust« (${__curPos.file}:${toString __curPos.line}), from the Rust sources in ${toString srcDir}
            __bindNixToRust: with __bindNixToRust.helpers; with __bindNixToRust.context; {
        '' + (lib.concatMapStrings (key: ''

            # ${builtins.concatStringsSep ", " (lib.unique (map (site: "${toString srcDir}/${site.file}") sitesByKey.${key}))}
            ${lib.strings.escapeNixString key} = (${wrapExpr exprs.${key}}${lib.optionalString (lib.hasInfix "#" exprs.${key}) "\n"});
        '') keys) + "}\n"); # (the newline before the closing paren is in case the expression ends with a comment)
        omit = if onMissing == "null" then null else { __bindNixToRustOmit = true; };
        evaluated = import (builtins.toFile "bind-nix-to-rust.nix" code) { inherit context helpers omit; };
        values = builtins.mapAttrs mapValue (if onMissing == "omit" then lib.filterAttrs (key: value: value != omit) evaluated else evaluated); # (»==« (and thus »!=«) is cheap here: it is true if both sides are the same value, and otherwise (for anything but an attrset with exactly one attribute »__bindNixToRustOmit«) false without forcing any nested values)

    in {
        inherit values keys exprs sites files code override;
    });
}
