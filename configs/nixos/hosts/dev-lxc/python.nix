{ ... }:

{
  # Cap pytest -n auto so parallel test runs fit within the 12 GB container.
  environment.sessionVariables.PYTEST_XDIST_AUTO_NUM_WORKERS = "4";

  # ZFS charges clones against refquota; hardlinks avoid that extra usage.
  environment.sessionVariables.UV_LINK_MODE = "hardlink";
}
