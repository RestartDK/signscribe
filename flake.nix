{
  description = "Signscribe web application";
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/ff8c1669a92f2e940794464130164ea73ed8c9a6";
  inputs.bun2nix.url = "github:nix-community/bun2nix/0f2a1f0b6f42cebe3b149bf62d38754c5e0e9729";
  inputs.bun2nix.inputs.nixpkgs.follows = "nixpkgs";

  outputs =
    { nixpkgs, bun2nix, ... }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      inherit (pkgs) lib;

      b2n = bun2nix.packages.${system}.default;

      frontend = pkgs.stdenvNoCC.mkDerivation {
        name = "signscribe-client";
        src = lib.fileset.toSource {
          root = ./client;
          fileset = lib.fileset.unions [
            ./client/src
            ./client/public
            ./client/index.html
            ./client/package.json
            ./client/bun.lock
            ./client/tsconfig.json
            ./client/tsconfig.app.json
            ./client/tsconfig.node.json
            ./client/vite.config.ts
          ];
        };
        nativeBuildInputs = [ b2n.hook ];
        bunDeps = b2n.fetchBunDeps { bunNix = ./client/bun.nix; };
        dontRunLifecycleScripts = true;
        bunInstallFlags = [
          "--offline"
          "--frozen-lockfile"
          "--backend=copyfile"
        ];
        buildPhase = ''
          runHook preBuild
          bun --bun run build
          runHook postBuild
        '';
        installPhase = ''
          runHook preInstall
          mv dist "$out"
          runHook postInstall
        '';
      };

      # Supply uv with just the locked CPython 3.12 Linux wheels, offline.
      lock = builtins.fromTOML (builtins.readFile ./server/uv.lock);
      wheelFor =
        package:
        let
          wheel = lib.findFirst (
            w:
            builtins.match ".*-(py3|py2.py3|cp312|cp3[789]|cp31[01])-(none|abi3|cp312)-(any|manylinux.*x86_64).whl" w.url
            != null
          ) (throw "No Linux wheel for ${package.name}") package.wheels;
        in
        {
          name = builtins.baseNameOf wheel.url;
          path = pkgs.fetchurl {
            inherit (wheel) url;
            sha256 = lib.removePrefix "sha256:" wheel.hash;
          };
        };
      wheels = pkgs.linkFarm "signscribe-wheels" (
        map wheelFor (builtins.filter (p: p ? wheels) lock.package)
      );

      server =
        pkgs.runCommand "signscribe-venv"
          {
            nativeBuildInputs = [ pkgs.uv ];
          }
          ''
            export HOME=$TMPDIR UV_OFFLINE=1 UV_PYTHON=${pkgs.python312}/bin/python
            cp ${./server/pyproject.toml} pyproject.toml
            cp ${./server/uv.lock} uv.lock
            uv export --frozen --no-dev --no-emit-project > requirements.txt
            uv venv "$out"
            uv pip sync --python "$out/bin/python" --no-index --find-links ${wheels} \
              --require-hashes --link-mode copy requirements.txt
          '';
    in
    {
      formatter.${system} = pkgs.nixfmt-tree;
      packages.${system} = {
        bun2nix = b2n;
        default =
          pkgs.runCommand "signscribe"
            {
              nativeBuildInputs = [ pkgs.makeWrapper ];
              meta.mainProgram = "signscribe";
            }
            ''
                mkdir -p $out/{bin,client,server}
                ln -s ${frontend} $out/client/dist
                cp ${./server/bot.py} $out/server/bot.py
                cp ${./server/bot_runner.py} $out/server/bot_runner.py
                cp ${./server/image_sync_processor.py} $out/server/image_sync_processor.py
                makeWrapper ${server}/bin/python $out/bin/signscribe \
                  --set-default HOST 127.0.0.1 \
              --set NLTK_DATA ${pkgs.nltk-data.punkt-tab} \
                  --prefix LD_LIBRARY_PATH : ${
                    lib.makeLibraryPath [
                      pkgs.stdenv.cc.cc.lib
                      pkgs.zlib
                    ]
                  } \
                  --run 'if [[ -n "$CREDENTIALS_DIRECTORY" && -z "$GOOGLE_APPLICATION_CREDENTIALS" ]]; then export GOOGLE_APPLICATION_CREDENTIALS="$CREDENTIALS_DIRECTORY/gpc_creds.json"; fi' \
                  --add-flags "-B $out/server/bot_runner.py"
            '';
      };
    };
}
