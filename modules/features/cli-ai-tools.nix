# AI-agent CLI tools — Home Manager package list.
#
# Both agents here are universal rather than project-specific: you want them
# whether you are in a Rust repo, a Python repo, or this one. They were
# previously reachable only inside this repo's dev shell, which made them
# unavailable for every other project on the same machine.
_: {
  my.modules.home-manager.cli-ai-tools =
    {
      lib,
      pkgs,
      config,
      ...
    }:
    {
      config = lib.mkIf config.my.cliAiTools {
        home.packages = with pkgs; [
          claude-code
          llmfit
          opencode
          # claude-code, opencode and pi-coding-agent are numtide's llm-agents
          # builds wherever lib/overlays/llm-agents.nix is applied — every host
          # and the dev shell. Do not `pi update` / `claude update`; the
          # binaries are in the store and move via `just update-llm-agents`
          # plus a rebuild.
          pi-coding-agent
        ];
      };
    };
}
