# Open WebUI's OPENAI_API_CONFIGS value as data (modules/features/openwebui.nix
# renders it as JSON; lib/tests/quadlet-stack-contract.nix checks the rendering
# round-trips to exactly this).
#
# Curated model list for connection 0. bifrost's /v1/models
# enumerates only its native providers, never the local qwen custom
# provider, so model_ids names every model explicitly; the remote
# entries match what bifrost-config.json actually serves (no
# minimax — BOX-156 dropped it).
#
# These vars seed a FRESH database only: Open WebUI persists
# connections in its `config` table (ENABLE_PERSISTENT_CONFIG=true),
# so an existing install keeps whatever the UI saved. Changing this
# list for a live instance means editing the connection in the UI
# or clearing the `openai.*` config rows.
{
  "0" = {
    enable = true;
    prefix_id = "";
    tags = [ ];
    model_ids = [
      "qwen-latest"
      "deepseek/deepseek-v4-pro"
      "deepseek/deepseek-v4-flash"
      "deepseek/deepseek-flash"
      "anthropic/claude-sonnet-5"
      "anthropic/claude-opus-5"
      "anthropic/claude-fable-5-1"
      "anthropic/claude-mythos-5"
      "anthropic/claude-mythos-5-1"
      "anthropic/claude-haiku-5-5"
      "anthropic/claude-sonnet-5-5"
      "anthropic/claude-opus-5-5"
      "gemini/gemini-3.8-flash"
      "gemini/gemini-3.7-flash"
      "gemini/gemini-3.6-flash"
      "gemini/gemini-3.5-flash-lite"
      "gemini/gemini-nano-banana-2.1"
      "gemini/gemini-3-pro-image"
    ];
  };
}
