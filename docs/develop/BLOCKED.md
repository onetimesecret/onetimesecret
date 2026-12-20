# D028 · URL-4

All three runs reported pending examples because the local Valkey availability check intermittently failed. The last run (seed 27620) passed all eight added examples and 22 original checks, with two original rows pending (S02 and S08 with rewrite enabled). The check at `apps/web/auth/spec/spec_helper.rb` lines 477–485 and 750–753 catches errors on the test-port ping and skips. The error message does not establish the underlying cause. No services or test controls were changed.

**Resolved for the focused group.** The final `tests/lanes/run full-sqlite --only apps/web/auth/spec/integration/full/host_proxy_link_emitters_spec.rb:208` covered all 32 examples, including the `:aggregate_failures` metadata (seed 45591). This does not establish the cause of the intermittent skips.

## D037 · Intermittent test service

Three full-sqlite runs of the formatted candidate selected 110 examples
each. Local Valkey checks skipped 1, 15 and 18 examples respectively.
No example failed. All ran successfully across the first two runs.
The [D037 review](D037-review.md) includes seeds and replay steps.

**Resolved for this selection.** In the combined copy the first run
skipped two checks (seed 24955). The rerun exercised all 110 in one
pass with no failures or pending cases (seed 20907). No service settings
or test deadlines were changed. The underlying intermittent timeout
remains unexplained.
