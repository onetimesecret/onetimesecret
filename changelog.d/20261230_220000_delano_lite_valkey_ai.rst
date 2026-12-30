AI Assistance
-------------

- Claude replaced the bundled Redis of the lite image with Valkey, and wrote
  the CI job that runs the image in every auth mode, with SQLite in full mode,
  with jobs off and on, and on both datastores. (!5581)
