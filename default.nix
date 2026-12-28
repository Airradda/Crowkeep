{
  lib,
  stdenvNoCC,
  makeWrapper,
  nushell,
  coreutils,
  procps,
  util-linux,
  flatpak,
  sqlite,
  python3,
}:
let
  mkTool =
    {
      name,
      script,
      description,
      runtimeInputs,
      extraInstall ? "",
      tests,
    }:
    stdenvNoCC.mkDerivation {
      inherit name;
      dontUnpack = true;
      dontConfigure = true;
      dontBuild = true;
      nativeBuildInputs = [ makeWrapper ];
      installPhase = ''
        runHook preInstall
        # Keep the script basename for Nushell help and the manager's flock re-exec.
        install -Dm755 ${script} "$out/libexec/${name}"
        substituteInPlace "$out/libexec/${name}" \
          --replace-fail '#!/usr/bin/env -S nu' '#!${lib.getExe nushell}'
        makeWrapper "$out/libexec/${name}" "$out/bin/${name}" \
          --suffix PATH : "${lib.makeBinPath ([ coreutils ] ++ runtimeInputs)}"
        ${extraInstall}
        runHook postInstall
      '';
      doInstallCheck = true;
      installCheckPhase = ''
        runHook preInstallCheck
        export HOME="$TMPDIR/home"
        mkdir -p "$HOME"
        ${tests}
        runHook postInstallCheck
      '';
      meta = {
        inherit description;
        mainProgram = name;
        platforms = lib.platforms.linux;
      };
    };
in
{
  grayjay-mgr = mkTool {
    name = "grayjay-mgr";
    script = ./manager/grayjay-mgr.nu;
    description = "Manage Grayjay Desktop subscriptions and browse archived history";
    runtimeInputs = [
      python3
      flatpak
      procps
      util-linux
      sqlite
    ];
    extraInstall = ''
      install -Dm644 ${./manager/pause.py} "$out/libexec/pause.py"
      install -Dm644 ${./manager/grayjay-paths.nu} "$out/libexec/grayjay-paths.nu"
      install -Dm644 ${./manager/grayjay-paths.nu} "$out/share/nushell/vendor/autoload/grayjay-paths.nu"
      install -Dm644 ${./manager/grayjay-mgr-completions.nu} \
        "$out/share/nushell/vendor/autoload/grayjay-mgr-completions.nu"
    '';
    tests = ''
      export GRAYJAY_MGR="$out/bin/grayjay-mgr"
      export COLUMNS=120
      export PATH="${lib.makeBinPath [ util-linux ]}:$PATH"
      PYTHONPATH="$out/libexec" ${lib.getExe python3} ${./manager/test-pause.py}
      ${lib.getExe nushell} -n ${./manager/test.nu}
      cp ${./manager/grayjay-paths.nu} grayjay-paths.nu
      cp ${./manager/test-completions.nu} test-completions.nu
      cp "$out/share/nushell/vendor/autoload/grayjay-mgr-completions.nu" .
      ${lib.getExe nushell} -n test-completions.nu
    '';
  };

  grayjay-history-collector = mkTool {
    name = "grayjay-history-collector";
    script = ./collector.nu;
    description = "Archive Grayjay Desktop history in an append-only SQLite database";
    runtimeInputs = [ ];
    tests = ''
      export PATH="${lib.makeBinPath [ nushell ]}:$PATH"
      cp ${./test.nu} test.nu
      cp ${./collector.nu} collector.nu
      mkdir manager
      cp ${./manager/grayjay-mgr.nu} manager/grayjay-mgr.nu
      cp ${./manager/grayjay-paths.nu} manager/grayjay-paths.nu
      nu -n test.nu
      collector="$out/bin/grayjay-history-collector"
      sourceDb="$HOME/.local/share/Grayjay/database.db"
      archive="$HOME/.local/state/grayjay-history/grayjay-history.sqlite"
      mkdir -p "$(dirname "$sourceDb")"
      ${lib.getExe sqlite} "$sourceDb" <<'SQL'
      CREATE TABLE history (URL, DateTime, Position, Name, Serialized);
      INSERT INTO history VALUES ('https://example.org/test', 123, 4, 'Episode', '{"Video":{"Author":{"Name":"Tester"}}}');
      SQL
      sha256sum "$sourceDb" > before
      "$collector" collect
      "$collector" collect
      sha256sum -c before
      test "$(${lib.getExe sqlite} "$archive" 'SELECT count(*), author_name FROM history_observation')" = '1|Tester'
      ${lib.getExe sqlite} "$sourceDb" 'UPDATE history SET Position=5'
      "$collector" collect
      test "$(${lib.getExe sqlite} "$archive" 'SELECT count(*) FROM history_observation')" = 2
      if "$collector" collect --archive "$sourceDb" 2>same-source.log; then exit 1; fi
      grep -q "Source and archive paths must differ" same-source.log
    '';
  };
}
