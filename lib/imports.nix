dirname: inputs@{ ...}: let
    inherit (inputs.nixpkgs.sourceInfo.unpatched or inputs.nixpkgs) lib;
    inherit (import "${dirname}/vars.nix" dirname inputs) mapMerge mapMergeUnique mergeAttrsUnique mergeAttrsRecursive endsWith onlyExtraArgs;
    inherit (import "${dirname}/scripts.nix" dirname inputs) substituteImplicit;
    inherit (import "${dirname}/vendored.nix" dirname inputs) unifyModuleSyntax;
    #inherit (import "${dirname}/misc.nix" dirname inputs) trace;
    bash = import "${dirname}/bash" "${dirname}/bash" inputs;
    defaultSystems = [ "aarch64-linux" "aarch64-darwin" "x86_64-linux" ]; # 26.05 deprecated x86_64-darwin
in rec {

    # Builds an attrset that, for each file (regular or other) with extension »ext« in »dir«, maps the the base name of that file, to its full path.
    getFilesExt = ext: dir: builtins.listToAttrs (builtins.filter (_:_.name != null) (map (name: let
        match = builtins.match ''^(.*)[.]${builtins.replaceStrings [ "." ] [ "[.]" ] ext}$'' name;
    in {
        name = if match == null then null else builtins.head match; value = "${dir}/${name}";
    }) (builtins.attrNames (builtins.readDir dir))));

    # Builds an attrset that, for each folder that contains a »default.nix«, and for each ».nix« or ».nix.md« file, in »dir«, maps the the name of that folder, or the name of the file without extension(s), to its full path.
    getNixFiles = dir: mapMergeUnique (name: type: if (type == "directory") then (
        if (builtins.pathExists "${dir}/${name}/default.nix") then { ${name} = "${dir}/${name}/default.nix"; } else { }
    ) else (
        let
            match = builtins.match ''^(.*)[.]nix([.]md)?$'' name;
        in if (match != null) then {
            ${builtins.head match} = "${dir}/${name}";
        } else { }
    )) (builtins.readDir dir);
    # Builds an attrset that, for each folder that contains a »default.nix« in »dir«, maps the the name of that folder to its full path.
    getNixDirs = dir: mapMergeUnique (name: type: if (type == "directory") then (
        if (builtins.pathExists "${dir}/${name}/default.nix") then { ${name} = "${dir}/${name}/default.nix"; } else { }
    ) else { }) (builtins.readDir dir);

    getNixFilesRecursive = dir: let
        list = prefix: dir: mapMergeUnique (name: type: if (type == "directory") then (
            list "${prefix}${name}/" "${dir}/${name}"
        ) else (let
            match = builtins.match ''^(.*)[.]nix([.]md)?$'' name;
        in if (match != null) then {
            "${prefix}${builtins.head match}" = "${dir}/${name}";
        } else { })) (builtins.readDir dir);
    in list "" dir;

    # Returns an attrset where the values are the paths to all ».patch« files in this directory, and the names the respective »basename -s .patch«s.
    getPatchFiles = dir: builtins.mapAttrs (name: path: builtins.path { inherit path; name = "${name}.patch"; }) (getFilesExt "patch" dir);
    # »builtins.path« puts the file in a separate, content-addressed store path, ensuring it's path only changes when the content changes, thus avoiding unnecessary rebuilds.

    ## Decides whether a thing is probably a NixOS configuration module or not.
    #  Probably because almost everything could be a module declaration (any attribute set or function returning one is potentially a module).
    #  Per convention, modules (at least those declared stand-alone in a file) are declared as functions taking at least the named arguments »config« and »pkgs«. Once entered into the module system, to remember where they came from, modules get wrapped in an attrset »{ _file = "<path>"; imports = [ <actual_module> ]; }«.
    isProbablyModule = thing: let args = lib.functionArgs thing; in (
        (lib.isFunction thing) && (builtins.isAttrs (thing args)) && (builtins.isBool (args.config or null)) && (builtins.isBool (args.pkgs or null))
    ) || (
        (builtins.isAttrs thing) && ((builtins.attrNames thing) == [ "_file" "imports" ]) && ((builtins.isString thing._file) || (builtins.isPath thing._file)) && (builtins.isList thing.imports)
    );

    ## Decides whether a thing could be a NixPkgs overlay.
    #  Any function with two (usually unnamed) arguments returning an attrset could be an overlay, so that's rather vague.
    couldBeOverlay = thing: let result1 = thing (lib.functionArgs thing); result2 = result1 (lib.functionArgs result1); in lib.isFunction thing && lib.isFunction result1 && builtins.isAttrs result2;

    # Builds an attrset that, for each folder (containing a »default.nix«) or ».nix« or ».nix.md« file (other than »./default.nix«) in this folder, as the name of that folder or the name of the file without extension(s), exports the result of importing that file/folder.
    importAll = inputs: dir: builtins.mapAttrs (name: path: import path (if endsWith "/default.nix" path then "${dir}/${name}" else dir) inputs) (builtins.removeAttrs (getNixFiles dir) [ "default" ]);

    # Import a Nix file that expects the standard `dirname: inputs: ` arguments, providing some additional information and error handling.
    importWrapped = inputs: path': let path = "${path'}"; in rec {
        # Whether the file is imported by an explicit full path (or one omitting ».nix« or »/default.nix«):
        isExplicit = (builtins.match ''^(.*)[.]nix([.]md)?$'' path) != null;
        # Whether the import path _implicitly_ refers to the »/default.nix« in a directory:
        isImplicitDir = !isExplicit && builtins.pathExists "${path}/default.nix";
        # The resolved path that will be imported:
        fullPath = if isImplicitDir then "${path}/default.nix" else if isExplicit then path else "${path}.nix";
        # The imported nix value:
        result = import fullPath (if isImplicitDir then path else builtins.dirOf path) inputs;
        # Whether the import path points to an existing nix file that accepts the wrapping arguments:
        exists = (isImplicitDir || (builtins.pathExists (if isExplicit then path else "${path}.nix"))) && (let imported = import fullPath; in builtins.isFunction imported && lib.functionArgs imported == { } && lib.isFunction (imported ""));
        # Return »null« if not ».exists«:
        optional = if exists then result else null;
        # Throw if not ».exists«:
        required = if exists then result else throw (if isExplicit then "File ${path} can not be imported as wrapped nix file" else "Neither ${path}/default.nix nor ${path}.nix can be imported as wrapped nix file");
        # ».result« interpreted as NixOS module, wrapped to preserve the import path:
        module = { _file = fullPath; imports = [ required ]; }; # == lib.setDefaultModuleLocation fullPath required
    };

    ## Returns an attrset that, for each file in »dir« (except ...), imports that file and exposes only if the result passes »filter«. If provided, the imported value is »wrapped« after filtering.
    #  If a file/folder' import that is rejected by »filter« is an attrset (for example because it results from a call to this function), then all attributes whose values pass »filter« are prefixed with the file/folders name plus a slash and merged into the overall attrset.
    #  Example: Given a file tree like this, where each »default.nix« contains only a call to this function with the containing directory as »dir«, and every other file contains a definition of something accepted by the »filter«:
    #     ├── default.nix
    #     ├── a.nix.md
    #     ├── b.nix
    #     └── c
    #         ├── default.nix
    #         ├── d.nix
    #         └── e.nix.md
    # The top level »default.nix« returns:
    # { "a" = <wrapped>; "b" = <wrapped>; "c/d" = <wrapped>; "c/e" = <wrapped>; }
    importFilteredFlattened = dir: inputs: { except ? [ ], filter ? (thing: true), default ? null, wrap ? (path: thing: thing), merge ? null, }: let
        dirs = builtins.mapAttrs (__: _: null) (lib.filterAttrs (__: _:_ == "directory") (builtins.readDir dir));
        files = getNixFiles dir;
    in mapMergeUnique (name: path: let
        thing = if path == null then if default == null then null else default "${dir}/${name}" else (importWrapped inputs path).optional;
        merge' = thing.__mergeMode or merge;
    in if thing != null && filter thing then (
        { ${name} = wrap path thing; }
    ) else (if (builtins.isAttrs thing) && merge' == "splice" then (
        builtins.removeAttrs (lib.filterAttrs (_: filter) thing) [ "__mergeMode" ] # (TODO: filtering is not recursive)
    ) else if (builtins.isAttrs thing) then (
        mapMerge (name': thing': if (filter thing') then (
            { "${name}/${name'}" = thing'; }
        ) else { }) thing
    ) else { })) (builtins.removeAttrs (dirs // files) except);

    # Used in »lib/default.nix«, this imports library local library functions and bundles them for exporting as »lib« flake output and local use. Additionally, it imports the ».lib«s defined by input flakes and prepares those and the local library functions for consumption by the local flake.
    # Each nix file/dir in »lib/« (not listed in »except«) will be imported and added as »lib.${name}« (w/o extension). Additionally, if the imported value is an attribute set and »name« is not in »noSpread«, then the values attributes will be added directly to lib.
    # Internally, the calling flake can use »lib = inputs.self.lib.__internal__«, which is »inputs.nixpkgs.lib« (i.e, the nix standard library), with the ».lib« output of all »inputs« (including the own lib as »self«) added.
    # By passing e.g. »rename.too-long = "foo"«, inputs.too-long.lib« will (internally) become »lib.foo«.
    importLib = inputs: dir: { except ? [ ], noSpread ? [ ], rename ? { }, preferUnpatched ? false, ... }: let
        categories = builtins.removeAttrs (importAll inputs dir) except;
        self = (mergeAttrsUnique (builtins.filter (it: builtins.isAttrs it && !it?__functor) (builtins.attrValues (builtins.removeAttrs categories noSpread)))) // categories;
        inputs' = builtins.removeAttrs inputs [ "self" "nixpkgs" "nixpkgs-lib" ]; # self would be recursive; nixpkgs(-lib) would be redundant, and asking wether it has a lib may unnecessarily force patches to be applied
        reexports = builtins.listToAttrs (builtins.filter (_:_.name != null) (map (name: { name = if !inputs.${name}?lib then null else rename.${name} or name; value = inputs.${name}.lib; }) (builtins.attrNames inputs')));
        # If »inputs.nixpkgs(-lib)« is patched, import its unpatched version. This has the advantages that dependent flakes that import this flake's lib do not need to realize the patched nixpkgs of this flake. »inputs.nixpkgs.lib« should not require patches.
        nixpkgs' = inputs.nixpkgs-lib or inputs.nixpkgs; nixpkgs = if preferUnpatched then nixpkgs' else nixpkgs'.sourceInfo.unpatched or nixpkgs';
    in self // { __internal__ = nixpkgs.lib // reexports // { ${rename.self or "self"} = self; }; };

    # Used in a »default.nix« and called with the »dir« it is in, imports all modules in that directory as an attribute set. Importing automatically recurses into directories without explicit »default.nix«. See »importFilteredFlattened« and »isProbablyModule« for details.
    importModules = inputs: dir: opts: importFilteredFlattened dir inputs ({
        except = [ "default" ]; default = dir: importModules inputs dir opts;
    } // opts // { filter = isProbablyModule; wrap = path: module: { _file = path; imports = [ module ]; }; });

    # Used in a »default.nix« and called with the »dir« it is in, imports all overlays in that directory as an attribute set. Importing automatically recurses into directories without explicit »default.nix«. See »importFilteredFlattened« and »couldBeOverlay« for details.
    importOverlays = inputs: dir: opts: importFilteredFlattened dir inputs ({
        except = [ "default" ]; default = dir: importOverlays inputs dir opts;
    } // opts // { filter = couldBeOverlay; });

    # Used in a »default.nix« and called with the »dir« it is in, this returns an attribute set of all patch files in that directory as (see »getPatchFiles«). Importing automatically recurses into directories without explicit »default.nix«. Any explicit »*/default.nix« found in »dir« will be imported and added to the result as well, so this function can be used in nested »default.nix«es recursively.
    importPatches = inputs: dir: opts: ( # (recurse implicitly)
        builtins.mapAttrs (name: _: importPatches inputs "${dir}/${name}" opts) (lib.filterAttrs (__: _:_ == "directory") (builtins.removeAttrs (builtins.readDir dir) (opts.except or [ ])))
    ) // ( # (recurse explicitly)
        builtins.mapAttrs (name: path: import path "${dir}/${name}" inputs) (builtins.removeAttrs (getNixDirs dir) (opts.except or [ ]))
    ) // (getPatchFiles dir); # (actual import)

    # Used in a »default.nix« and called with the »dir« it is in, imports all package definitions in that directory as an attribute set. Importing automatically recurses into directories without explicit »default.nix«. Any nix file that returns a function is considered a package definition. See »importFilteredFlattened«.
    importPkgsDefs = inputs: dir: opts: importFilteredFlattened dir inputs ({
        except = [ "default" ]; default = dir: importPkgsDefs inputs dir opts;
    } // opts // { filter = lib.isFunction; });

    # Tests: a »NAME.test.sh« next to »NAME.sh« (and those next to the »common« scripts) become the script package's »passthru.test«, a program that runs each of them (with its arguments) in a separate bash, after the »testCommon« scripts (e.g. a test library). They are processed like the scripts, with the tested package as additional context »package« (e.g. »@{package}«). Example: »nix run .#NAME.test«.
    importScripts = inputs: dir: opts@{
        except ? [ ], common ? [ ], testCommon ? [ ],
    ... }: let
        files = builtins.removeAttrs (getFilesExt "sh(.md)?" dir) (opts.exclude or [ ]);
        toStore = path: if lib.isString path && (builtins.substring 0 1 path != "/") then builtins.path { path = "${dir}/${path}"; } else path;
        testOf = path: let test = lib.removeSuffix ".sh" (if lib.isString path && (builtins.substring 0 1 path != "/") then "${dir}/${path}" else toString path) + ".test.sh"; in if builtins.pathExists test then [ (builtins.path { path = test; }) ] else [ ];
    in ( # (recurse implicitly)
        builtins.mapAttrs (name: _: importScripts inputs "${dir}/${name}" opts) (lib.filterAttrs (__: _:_ == "directory") (builtins.removeAttrs (builtins.readDir dir) (opts.except or [ ])))
    ) // ( # (recurse explicitly)
        builtins.mapAttrs (name: path: import path "${dir}/${name}" inputs) (builtins.removeAttrs (getNixDirs dir) (opts.except or [ ]))
        # (actual import:)
    ) // (lib.mapAttrs (name: path: ({
        __functor = _: { # (this will be called by callPackage and is thus the target of .override)
            writeShellScriptBin, pkgs, lib, helpers ? { },
            context ? { }, preScript ? "", postScript ? "",
        }: let
            path' = builtins.path { path = path; }; # (don't rebuild the script on every change to the repo)
            common' = map toStore common; context' = {
                dirname = dir; inherit inputs pkgs lib; outputs = inputs.self;
            } // (opts.context or { }) // context;
            scripts = substituteImplicit { inherit helpers pkgs; scripts = common' ++ [ path' ]; context = context'; };
            mkTestScripts = package: test: (substituteImplicit { inherit helpers pkgs; scripts = (map toStore testCommon) ++ [ test ]; context = context' // { inherit package; }; });
            tests = (lib.concatMap testOf common) ++ (testOf path);
            mkTest = package: writeShellScriptBin "${name}-test" ''
                failed=0 ; for test in ${lib.concatMapStringsSep " " (test: (mkTestScripts package test).scriptsDir) tests} ; do
                    name=$( echo "$test"/*.test.sh ) ; name=''${name##*/} ; echo "=== ''${name#*-}"
                    "$BASH" "$test"/__main__ "$@" || failed=1
                done ; exit $failed
            '';
        in (
            (writeShellScriptBin name ''
                source ${bash.generic-arg-parse}
                source ${bash.generic-arg-verify}
                source ${bash.generic-arg-help}
                ${preScript}${"\n"}${scripts}${"\n"}${postScript}
            '').overrideAttrs (final: old: { passthru = {
                inherit scripts; src = path'; common = common';
                test = if tests == [ ] then null else mkTest final.finalPackage;
            }; })
        );
        inherit name; script = path;
    })) (lib.filterAttrs (name: _: !(lib.hasSuffix ".test" name)) files));

    # Imports »inputs.nixpkgs« and instantiates it with all default ».overlay(s)« provided by »inputs.*«.
    importPkgs = inputs: args: import inputs.nixpkgs ({
        overlays = getOverlaysFromInputs inputs;
    } // args);

    # Given an attrset of nix flake »inputs«, returns the list of all default overlays defined by those other flakes (non-recursive).
    getOverlaysFromInputs = inputs: (lib.remove null (map (input: if input?overlays.default then input.overlays.default else if input?overlay then input.overlay else null) (builtins.attrValues inputs)));

    # Given an attrset of nix flake »inputs«, returns the list of all default NixOS modules defined by those other flakes (non-recursive).
    getModulesFromInputs = inputs: (lib.remove null (map (input: if input?nixosModules.default then input.nixosModules.default else if input?nixosModule then input.nixosModule else null) (builtins.attrValues inputs)));

    # Given a list of »overlays« and »pkgs« with them applied, returns the subset (of derivations and things that contain derivations) of »pkgs« that was directly modified (returned) by the overlays.
    # (But this only works for top-level / non-scoped packages.)
    getModifiedPackages = pkgs: overlays: {
        onlyPackages ? true,
        onlyCompatible ? true,
        recurseForDerivations ? true,
    }: let
        getNames = overlay: builtins.attrNames (overlay pkgs pkgs);
        names = if overlays?default then getNames overlays.default else builtins.concatLists (map getNames (builtins.attrValues overlays));
        isCompatible = lib.meta.availableOn pkgs.stdenv.hostPlatform;
    in mapMergeUnique (name: if !onlyPackages || (
        (recurseForDerivations && (pkgs.${name}.recurseForDerivations or false)) || ((lib.isDerivation pkgs.${name}) && (!onlyCompatible || (isCompatible pkgs.${name})))
    ) then { ${name} = pkgs.${name}; } else { }) names;

    # Automatically builds a flake's »outputs.packages« based on its »(inputs.self == outputs).overlays.default/.*« (and »inputs.nixpkgs«).
    packagesFromOverlay = args@{
        inputs,
        systems ? if inputs?systems then import inputs.systems else defaultSystems, # list of strings or attrset of args to »import <nixpkgs>«
        default ? null, # name or pkgs -> package
        extra ? pkgs: { }, # list of names or pkgs -> packages
        exclude ? [ ], # list of names
        apply ? pkgs: packages: packages,
        onlyPackages ? true, onlyCompatible ? true, recurseForDerivations ? true,
    ... }: let
        systems' = if lib.isAttrs systems then systems else lib.genAttrs systems  (localSystem: { inherit localSystem; });
    in lib.flip lib.mapAttrs systems' (localSystem: systemArgs: let
        pkgs = importPkgs inputs ((onlyExtraArgs packagesFromOverlay args) // systemArgs);
        modifiedPackages = getModifiedPackages pkgs (inputs.self.overlays or { default = inputs.self.overlay; }) { inherit onlyPackages onlyCompatible recurseForDerivations; };
        withExtras = (builtins.removeAttrs modifiedPackages exclude)
        // (if lib.isList extra then builtins.listToAttrs (map (name: { inherit name; value = pkgs.${name}; }) extra) else extra pkgs)
        // (if default != null then { default = if builtins.isString default then pkgs.${default} else default pkgs; } else { });
    in apply pkgs withExtras);

    # Automatically instantiates »input.nixpkgs« for all »systems« (see »importPkgs inputs args«), and returns a subset of it (as listed in or returned by »what«, plus »default«) for exporting as »programs« or (wrapped) as »apps« flake output.
    exportFromPkgs = args@{
        inputs,
        systems ? if inputs?systems then import inputs.systems else defaultSystems, # list of strings or attrset of args to »import <nixpkgs>«
        default ? null, # name or pkgs -> package
        what ? [ ], # list of names or pkgs -> attrset
        asApps ? false, # bool
    ... }: let
        systems' = if lib.isAttrs systems then systems else lib.genAttrs systems  (localSystem: { inherit localSystem; });
    in lib.flip lib.mapAttrs systems' (localSystem: systemArgs: let
        pkgs = importPkgs inputs ((onlyExtraArgs exportFromPkgs args) // systemArgs);
        packages = (if builtins.isList what then builtins.listToAttrs (map (name: { inherit name; value = pkgs.${name}; }) what) else what pkgs)
        // (if default != null then { default = if builtins.isString default then pkgs.${default} else default pkgs; } else { });
    in if asApps then builtins.mapAttrs (_: pkg: let bin = pkg.bin or pkg.out or pkg; in {
        type = "app"; meta = { derivation = pkg; } // (lib.optionalAttrs (pkg?meta.description) { description = pkg.meta.description; });
        program = if pkg?meta.mainProgram then "${bin}/bin/${pkg.meta.mainProgram}" else "${bin}";
    }) packages else packages);

    ## Imports the module at »modulePath«, but makes its effects -- i.e., its »config« -- (and the effects of its imports) conditional on an added »mkEnableOption« at »optionPath«.
    #  The result is an importable module. The caller may want to add the »modulePath« to »disabledModules« if it was imported before.
    mkOptionalModule = optionPath: modulePath: ({ config, ... }: {
        options = lib.foldr (name: opt: { ${name} = opt; }) (lib.mkEnableOption "the module ${modulePath}") optionPath;
        imports = [ (enableModuleIf (lib.getAttrFromPath optionPath config) modulePath modulePath ("#${lib.concatStringsSep "." optionPath}")) ];
        #disabledModules = [ modulePath ];
    });
    ## Recursively imports the module »spec« (which may be anything that is importable as a module), but makes any »config« declared by the modules conditional on »enable«. »path« should be the file-system location of the module; »suffix« will be appended to the wrapped modules' declared file system locations (so that they can be distinguished from the original module, for example to be targeted by »disabledModules«).
    enableModuleIf = enable: spec: path: suffix: let
        imported = if lib.isString spec || lib.isPath spec then import spec else spec;
        function = if lib.isFunction imported then imported else _: imported;
    in rec { _file = "${path}${suffix}"; imports = [ (lib.setFunctionArgs (args: let
        attrs = unifyModuleSyntax path path (function args);
    in attrs // {
        config = lib.mkIf enable (attrs.config or { });
        imports = if attrs?imports then lib.imap1 (i: spec: enableModuleIf enable spec (if lib.isString spec || lib.isPath spec then spec else "${path}:anon-${toString i}") suffix) attrs.imports else [ ];
        _file = _file; key = _file;
    }) (lib.functionArgs function)) ]; };

    #  Deprecated: Use »mkOptionalModule« + »disabledModules« instead.
    ## Given a path to a module in »nixpkgs/nixos/modules/«, when placed in another module's »imports«, this adds an option »disableModule.${modulePath}« that defaults to being false, but when explicitly set to »true«, disables all »config« values set by the module.
    #  Every module should, but not all modules do, provide such an option themselves.
    #  This is similar to adding the path to »disabledModules«, but:
    #  * leaves the module's other definitions (options, imports) untouched, preventing further breakage due to missing options
    #  * makes the disabling an option, i.e. it can be changed dynamically based on other config values
    # NOTE: This can only be used once per module import graph (~= NixOS configuration) and »modulePath«!
    makeNixpkgsModuleConfigOptional = modulePath: extraOriginalModuleArgs: args@{ config, pkgs, lib, modulesPath, utils, ... }: let
        fullPath = "${modulesPath}/${modulePath}";
        module = import fullPath (args // extraOriginalModuleArgs);
    in { _file = fullPath; imports = [
        { options.disableModule.${modulePath} = lib.mkOption { description = "Disable the nixpkgs module ${modulePath}"; type = lib.types.bool; default = false; }; }
        (if module?config then (
            module // { config = lib.mkIf (!config.disableModule.${modulePath}) module.config; }
        ) else (
            { config = lib.mkIf (!config.disableModule.${modulePath}) module; }
        ))
        { disabledModules = [ modulePath ]; }
    ]; };

    ## Given a path to a module, and a function that takes the instantiation of the original module and returns a partial module as override, this recursively merges that override onto the original module definition.
    #  Used as an »imports« entry, this allows for much more fine-grained overriding of the configuration (or even other parts) of a module than »makeNixpkgsModuleConfigOptional«, but the override function needs to be tailored to internal implementation details of the original module.
    #  Esp., it is important to know that »mkIf« both existing in the original module and in the return from the override results in an attrset »{ _type="if"; condition; content; }«. Accessing content of an existing »mkIf« thus requires adding ».content« to the lookup path, and the »content« of returned »mkIf«s will get merged with any existing attribute of that name.
    # Also, only use this on modules that are imported by default; otherwise, it gets really confusing if something somewhere imports the module and that has no effect.
    overrideNixpkgsModule = modulePath: extraOriginalModuleArgs: override: args@{ config, pkgs, lib, modulesPath, utils, ... }: let
        fullPath = "${modulesPath}/${modulePath}";
        module = import fullPath (args // extraOriginalModuleArgs);
        overrides = lib.toList (override module);
        _file = if (builtins.head overrides)?config then let pos = builtins.unsafeGetAttrPos "config" (builtins.head overrides); in "${pos.file}:${toString pos.line}(override)" else "${fullPath}#override";
    in { inherit _file; imports = [
        (mergeAttrsRecursive ([ { imports = module.imports or [ ]; options = module.options or { }; config = module.config or { }; } ] ++ overrides))
        { disabledModules = [ modulePath ]; }
    ]; };

    ## Evaluates a NixOS module (plus a bit of (input) config for it) in isolation, with the goal that the (output) config created by that module may be retrieved.
    #  The exact semantics and API of this are still subject to change.
    evalNixpkgsModule = specialArgs: module: config: lib.evalModules {
        modules = [
            { config._module.args = { inherit lib; } // specialArgs; }
            #{ config._module.freeformType = lib.types.attrsOf lib.types.anything; } # infinite recursion
            { options = lib.genAttrs [ "appstream" "assertions" "boot" "console" "containers" "docker-containers" "documentation" "dysnomia" "ec2" "environment" "fileSystems" "fonts" "gtk" "hardware" "home-manager" "i18n" "ids" "jobs" "krb5" "lib" "location" "meta" "nesting" "networking" "nix" "nixops" "nixpkgs" "oci" "openstack" "passthru" "power" "powerManagement" "preface" "profiles" "programs" "qt" "qt5" "security" "services" "snapraid" "sound" "specialisation" "stubby" "swapDevices" "system" "systemd" "time" "users" "virtualisation" "warnings" "xdg" "zramSwap" ] (root: lib.mkOption { type = lib.types.anything; }); } # only things in this list may be set in »config« but they then can't be defined as »options« # TODO: can lib.mergeModules be used to help with this?
            module { inherit config; }
        ];
    };

    ## Create a package that is pinned to a different version than the one currently supplied by nixpkgs.
    #  For simple packages or minor version changes, it is usually sufficient to modify a `base` package by setting the `version` and `overrideSrc`.
    #  For more complex changes, one may want to fetch a different packaging expression with `path` or `url` (and `sha256`).
    #  Unless `downgrade` is set, this tries to compare `base` and `version` and returns `base` if it is already newer.
    pinPackage = params@{
        pkgs ? throw "The `pkgs` argument to `pinPackage` is required when using `path` or `url`.",
        # Optionally pass an existing variant of the package as `base`:
        base ? throw "The `base` argument to `pinPackage` is required when not using `path` or `url`.",
        # Optionally specify a nix package definition to (fetch and) import (instead of using »base«):
        url ? "https://raw.githubusercontent.com/NixOS/nixpkgs/${path}", # explicit url to a nix file (the target file can not reference other files via relative paths)
        path ? null, # or a path, as suffix wo the default `url`, or within `nixpkgs`, if that is specified
        nixpkgs ? null, # either a string interpreted as commit hash, or something path-y
        sha256 ? null, # when fetching `path`/`url` or `nixpkgs`, its content hash
        args ? { }, # optional arguments to `callPackage`
        # Optionally specify a version to set on the new package. Unless `downgrade` is set, return `base` if provided and its version is already newer than this version:
        version ? new.version, downgrade ? false,
        # Optionally replace the source of the new package (takes old and returns new source) and pass the new package through a finalizer function:
        overrideSrc ? null, finalize ? pkg: pkg,

        new ? (let
            l1 = if params?url || (params?path && ! params?nixpkgs) then (
                pkgs.callPackage (builtins.fetchurl { inherit url sha256; }) args
            ) else if params?path then if params?sha256 && builtins.isString nixpkgs then (
                pkgs.callPackage (fetchTarball { name = "source"; inherit sha256; url = "https://github.com/nixos/nixpkgs/archive/${nixpkgs}.tar.gz"; }) args
            ) else (
                pkgs.callPackage "${nixpkgs}/${path}" args
            ) else base;
            l2 = if params?version then l1.overrideAttrs (old: { version = version; __intentionallyOverridingVersion = true; }) else l1;
            l3 = if params?overrideSrc then l2.overrideAttrs (old: { src = overrideSrc old.src; }) else l2;
        in finalize l3),

    }: if downgrade then new else if params?base && lib.versionOlder version base.version then base else new;

    ## Creates an overlay that **modifies existing** (but does not add new) VS Code extensions in `pkgs.vscode-extensions` and (if its overlay is applied before this one) in all sets from `github:nix-community/nix-vscode-extensions`.
    #  `overrides` is a (function to a) two-level attrset `{ ${publisher}.${name} = ...; }`.
    #  Each leaf is either a function that receives the existing extension package and returns its replacement, or directly the replacement package.
    #  Overrides for extensions that don't exist (in the set prior to overriding) in a set are ignored (for that set).
    #  Example:
    #    nixpkgs.overlays = lib.mkAfter [ (lib.fun.mkVSCodeExtensionsOverlay { foo.bar = ext: ext.overrideAttrs (old: { ... }); }) ];
    mkVSCodeExtensionsOverlay = overrides: let
        patchSet = oldSets: let
            overrides' = if lib.isFunction overrides then overrides oldSets else overrides;
        in lib.mapAttrs (publisherName: oldExts: let
            newExts = overrides'.${publisherName} or { };
        in if newExts != { } && (lib.isAttrs oldExts) && !(lib.isDerivation oldExts) then lib.mapAttrs (extName: oldExt: if newExts?${extName} then (
            let newExt = newExts.${extName}; in if lib.isFunction newExt then newExt oldExt else newExt
        ) else oldExt) oldExts else oldExts) oldSets;
        patchSets = attrs: lib.mapAttrs (name: value: (
            if lib.isFunction value then (arg: patchSets (value arg)) # .forVSCodeVersion, .usingFixesFrom
            else if lib.isAttrs value && !(lib.isDerivation value) then patchSet value
            else value
        )) attrs;
    in final: prev: (lib.optionalAttrs (prev?nix-vscode-extensions) (let
        patched = patchSets prev.nix-vscode-extensions;
    in patched // { nix-vscode-extensions = patched; })) // {
        vscode-extensions = patchSet prev.vscode-extensions;
    };

}
