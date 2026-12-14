{ ... }:

{
  # Cap pytest -n auto so parallel test runs fit within the 12 GB container.
  environment.sessionVariables.PYTEST_XDIST_AUTO_NUM_WORKERS = "4";
}
