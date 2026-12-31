AI Assistance
-------------

- Claude replaced the bundled Redis of the lite image with Valkey, and wrote
  the CI job that runs the image in every auth mode, with SQLite in full mode,
  with jobs off and on, and on both datastores. Codex isolated concurrent
  test runs and added checks for the active auth mode, queue delivery and
  unexpected worker restarts. (!5581)
