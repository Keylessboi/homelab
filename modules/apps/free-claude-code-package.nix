# The upstream project as a virtualenv built from its own uv.lock (every wheel hash-checked by Nix).
{ lib, pkgs, inputs }:
let
  src = inputs.fcc-src;
  workspace = inputs.uv2nix.lib.workspace.loadWorkspace { workspaceRoot = src; };
  python = pkgs.python314;
  pythonSet = (pkgs.callPackage inputs.pyproject-nix.build.packages { inherit python; }).overrideScope (lib.composeManyExtensions [
    inputs.pyproject-build-systems.overlays.wheel
    # upstream pins an exact patch release; keep a nixpkgs 3.14.x bump from breaking evaluation (and the nightly update)
    (workspace.mkPyprojectOverlay { sourcePreference = "wheel"; pythonVersion = "3.14.10"; })
    (final: prev: {
      # hatch-vcs has no git history in a flake input.
      free-claude-code = prev.free-claude-code.overrideAttrs (_: {
        env.SETUPTOOLS_SCM_PRETEND_VERSION = "0.0.0+${src.shortRev}";
      });
    })
  ]);
in
pythonSet.mkVirtualEnv "free-claude-code-env" workspace.deps.default
