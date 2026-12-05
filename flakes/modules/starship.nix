# Starship's settings, for every shell that starts it (fish, nushell and bash start it themselves; see shell/). Measured
# 2026-12-05 on whitey: with no settings every module ran, and docker_context, pulumi and netns cost time on every prompt
# while showing nothing here. Turned off; everything the prompt shows is unchanged.
{ pkgs, ... }:

let
  settings = {
    # A module that hangs gives way, never the prompt.
    command_timeout = 200;
    docker_context.disabled = true;
    pulumi.disabled = true;
    netns.disabled = true;
    git_status.ignore_submodules = true;
  };
in
{
  environment.etc."starship.toml".source = (pkgs.formats.toml { }).generate "starship.toml" settings;
  environment.variables.STARSHIP_CONFIG = "/etc/starship.toml";
}
