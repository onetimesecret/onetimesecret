# Develop investigation delivery

These draft merge requests organize the tested changes from the
develop investigation at [c4d3c86188](https://gitlab.com/onetimesecret/onetimesecret/-/commit/c4d3c86188a8bc32b1056cb5e30fc30e21ac8e15).
Each draft has its own commits and validation notes. The target column
shows which drafts to review in order.

| Cases | Delivery | Draft MR | Target |
| --- | --- | --- | --- |
| D002, D006, D019, D022, D050 | Document the optional generate request wrapper | [!5085](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5085) | `develop` |
| D003 | Show SSO linking errors on the correct control | [!5083](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5083) | `develop` |
| D007, D011, D017, D020 | Keep MFA retry and error states in sync | [!5092](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5092) | `develop` |
| D004, D008, D009 | Preserve sender DNS result errors and grouping | [!5091](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5091) | `develop` |
| D021 | Keep the sender lease test isolated | [!5094](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5094) | `develop` |
| D013 | Correct the logo upload format guidance | [!5104](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5104) | `develop` |
| D015, D016, D036 | Clear consumed sign-in messages from browser history | [!5096](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5096) | `develop` |
| D023, D025, D026, D027, D032, D042, D044 | Keep receipt views synchronized with navigation | [!5102](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5102) | `develop` |
| D024 | Cover existing tenant share-preview behavior | [!5093](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5093) | `develop` |
| D028 | Cover enabled custom-domain links in V1 responses | [!5095](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5095) | `develop` |
| D034 | Name products in footer version links | [!5103](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5103) | `develop` |
| D033, D038, D039 | Report clipboard outcomes correctly in recipient views | [!5101](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5101) | `develop` |
| D065, D068 | Keep tenant and workspace creation forms within mobile gutters | [!5082](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5082) | `develop` |
| D045 | Honor the installation navigation switch on guest headers | [!5084](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5084) | `develop` |
| D029, D047, D051, D054, D058, D061 | Make tenant masthead logos usable across image and viewport states | [!5090](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5090) | `develop` |
| D056 | Use the same branded receipt layout after navigation | [!5098](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5098) | `develop` |
| D072 | Fit the workspace scope popup within the viewport | [!5100](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5100) | `develop` |
| D070, D076 | Fit and name recent-secret regions in the workspace | [!5088](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5088) | `develop` |
| D077, D079 | Share receipt reads during workspace entry | [!5087](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5087) | [!5088](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5088) |
| D080, D081, D082 | Preserve the newest receipt snapshot and memo changes | [!5089](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5089) | [!5087](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5087) |
| D083, D084, D085, D086, D087 | Keep memo edits consistent across keyboard and row updates | [!5097](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5097) | [!5089](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5089) |
| D088 | Prevent memo edits from submitting the separate creation form | [!5099](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5099) | [!5097](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5097) |

## Cases without a separate changeset

- D001, D010, D031, D040 and D063 were verification cases. The investigation retained their outcomes locally.
- D005, D012, D018, D035, D037, D041 and D048 are conditional proposals or alternatives. They need separate evidence or a product decision before delivery.
- D014 is remaining translation work. D030 covers a retired flow. D043 needs an attribution decision. D046 records intermittent test timing.
- Queued for investigation · D049, D052, D053, D055, D057, D059, D060, D062, D064, D066, D067, D069, D071, D073, D074, D075, D078, D089.

The detailed investigation archive and replay inputs are retained in
the originating workspace. The draft branches carry the changes and
the reviewable regression coverage for this delivery.
