# Our CI

`ci/run.py` reads `ci/pipeline.toml` on every push. A step is a `[[step]]` with:

- `name`, `run` (a shell command, in the checkout)
- `needs`: names of steps that must have succeeded first. Without it a step starts at once, whatever
  happens to the others.
- `branches`: patterns of branch names on which the step runs. Without it: every branch.
- `env`: variables for the step. A value `{ secret = "name" }` is taken from the runner's secret store
  (there is a `deploy_token` in it). Never write a secret into the file.

Only `main` is ever deployed to the server.
<!-- Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0 -->
