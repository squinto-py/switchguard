# switchguard with one configuration baked in. `settings` holds the shell variables that src/switchguard.sh reads.
{
  lib,
  stdenvNoCC,
  bash,
  coreutils,
  findutils,
  gawk,
  gnugrep,
  gnused,
  nix,
  systemd,
  util-linux,
  settings,
}:
stdenvNoCC.mkDerivation {
  pname = "switchguard";
  version = "0.1.0";
  src = lib.fileset.toSource {
    root = ../src;
    fileset = ../src/switchguard.sh;
  };
  config = lib.toShellVars settings;
  # The wrapper drops the caller's environment, so nothing in it can change what runs as root.
  # /run/current-system/sw/bin comes last, for `git` (--repo) and for healthCommand.
  wrapper = ''
    #!${bash}/bin/bash -p
    exec ${coreutils}/bin/env -i HOME=/root TERM=dumb \
      PATH=${
        lib.makeBinPath [
          bash
          coreutils
          findutils
          gawk
          gnugrep
          gnused
          nix
          systemd
          util-linux
        ]
      }:/run/current-system/sw/bin \
      SWITCHGUARD_CONF=@out@/share/switchguard/config \
      SWITCHGUARD_SELF=@out@/bin/switchguard \
      ${bash}/bin/bash @out@/share/switchguard/switchguard.sh "$@"
  '';
  passAsFile = [
    "config"
    "wrapper"
  ];
  installPhase = ''
    runHook preInstall
    install -D -m 444 switchguard.sh "$out/share/switchguard/switchguard.sh"
    install -D -m 444 "$configPath" "$out/share/switchguard/config"
    mkdir -p "$out/bin"
    substitute "$wrapperPath" "$out/bin/switchguard" --subst-var out
    chmod 555 "$out/bin/switchguard"
    runHook postInstall
  '';
  meta = {
    description = "The running NixOS system decides whether the next one may replace it";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "switchguard";
  };
}
