# D034 · Independent source review

* **FOOT-R1** · No new conflict with the header fix found. The proposed
  release title includes the product only when the
  [identity store](../../src/shared/stores/identityStore.ts#L237) permits
  platform branding. The patch leaves link visibility and images alone.
* **FOOT-R2** · The empty-string attribution case is a defensive frontend
  control. [Configuration normalization](../../lib/onetime/config.rb#L950)
  converts blank environment or YAML settings to nil before
  [bootstrap serialization](../../apps/web/core/views/helpers/initialize_view_vars.rb#L215).
  The synthetic input does not establish a current deployment failure.
* **FOOT-R3** · The [visibility check](../../src/shared/composables/useFooterConfig.ts#L85)
  excludes custom domains from implicit attribution. An invalid classification
  still takes the implicit attribution branch when no version is shown.
  This predates D034. Its invalid-domain test exercises a visible version,
  so it gives no evidence for that other branch.
