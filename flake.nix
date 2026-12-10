{ description = ''
    A collection of Nix (language) functions.
''; inputs = {

    nixpkgs = { url = "github:NixOS/nixpkgs/nixos-unstable"; }; # The functions in `./lib/` use only `.lib` from `nixpkgs`, the packages in `./pkgs/` (and their tests) need the full `nixpkgs`.

}; outputs = inputs: let patches = {

    nixpkgs = [ ]; # (patches would automatically be applied to `inputs.nixpkgs`, but accessing/exporting `.lib` bypasses the patching (mostly for performance reasons, and because patching is not usually useful for `.lib`))

}; in (
    let dirname = builtins.path { path = ./.; name = "source"; }; in import "${dirname}/lib/flakes.nix" "${dirname}/lib" inputs # in any other flake, this would simply be `inputs.functions.lib`
).patchFlakeInputsAndImportRepo inputs patches ./. (inputs: repo: [

    repo # exports `./lib` as `.lib`, and `./pkgs/` as `.overlays` and `.packages`

    { templates.default = { path = "${inputs.self}/example/template"; description = "Automatically imported/exported Nix flake repository"; }; }

    { checks = builtins.mapAttrs (system: packages: inputs.nixpkgs.lib.mapAttrs' (name: value: {
        name = "bind-nix-to-rust-${name}"; inherit value;
    }) packages.bind-nix-to-rust.tests) repo.packages; }

]); }
