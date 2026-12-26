# direnvis — live progress and a one-line summary for `direnv` loads (BOX-472).
#
# A drop-in front for direnv: upstream's module rewrites
# `programs.direnv.package` so that the `direnv hook <shell>` line becomes
# `direnvis hook <shell>`, and bakes `DIRENVIS_DIRENV` to the real direnv so
# direnvis invokes that rather than its own shim. Every `.envrc` — `use flake`,
# `layout`, `dotenv_if_exists` — passes through unchanged; this module adds
# nothing to any project.
#
# NIXOS SCOPE ONLY, AND GATED AT THE IMPORT SITE. Upstream's module defaults
# `programs.direnvis.package` to `self.packages.${system}.default`, and the
# flake builds for x86_64-linux and aarch64-linux only, so importing it on a
# Darwin host would force a package that does not exist there. A `mkIf` would
# not save us: `mkIf` guards the module's *config*, while the import itself
# makes the module's options and their `apply` functions part of the
# evaluation. The module is therefore registered in the `my.modules.nixos`
# container, which only the NixOS builder consumes — macOS hosts (bergamot,
# miraclemax) keep the stock `direnv hook` by construction.
#
# The capability flag is never set in a host's capabilities.nix (that file is
# imported into BOTH scopes, and Home Manager must not see this module either);
# it belongs in hosts/<host>/configuration.nix beside my.zmx.
#
# `inputs` is closed over at file level: a feature module is evaluated by
# flake-parts, whose arguments do not include the flake's inputs. Only the
# NixOS module *inside* gets them as specialArgs (modules/infra/nixos-builder.nix).
{ inputs, ... }: {
  my.modules.nixos.direnvis =
    {
      lib,
      config,
      ...
    }:
    {
      # Imported unconditionally on NixOS hosts, then gated. Nothing here is
      # built or forced until the module's config is evaluated, and that config
      # is guarded by the flag below.
      imports = [ inputs.direnvis.nixosModules.default ];

      config = lib.mkIf config.my.direnvis {
        programs.direnvis = {
          enable = true;
          # Upstream's own example style (docs/settings.md): "plain" is the
          # default, "devenv" draws the fuller live view. Any key or value
          # direnvis does not know fails the build — upstream's module runs
          # `direnvis config check` — so a settings typo cannot reach a host.
          settings.style = "devenv";
        };
      };
    };
}
