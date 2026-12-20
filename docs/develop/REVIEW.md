# Independent review · 2026-12-12

The [case register](README.md) tracks behaviors. This ledger tracks
review findings and how they affected the proposals at
`c4d3c86188a8bc32b1056cb5e30fc30e21ac8e15`.

For the current results, see the [combined check](PASS2.md#results-and-limits).
The first comparison below covered D001–D021. Later sections use the same
IDs for follow-up findings and distinguish the initial proposal from
review changes. [D047](D047.md) requires the revised masthead group.

## Assignments

| Area | Review question | Cases |
|---|---|---|
| DNS | Can an indicator show the wrong record or provider result? What caused the unit failure? | D004, D008, D009, D012, D018, D021 |
| Session UI | Can an error, history entry or partial input leave the UI in the wrong state? | D007, D011, D015, D016, D017, D020 |
| API | Do the examples and generated clients support the recommendations? | D002, D005, D006, D010, D019 |

Use a stable ID for every finding. Verify on the relevant unmodified
baseline, then record the result, change or reason for declining, and
the final review evidence. A new behavior gets a case in the register.
Reviewers can investigate independently. Give implementation and replay
separate copies and do not stage the shared application checkout.

## Dispositions

These decisions refer to the local proposals. None has been applied to
develop. Three reviewers investigated independently, then each checked
the final changes for their area. The combined run used another copy.

| ID | Evidence | Decision and check |
|---|---|---|
| UI-R1 | Partial paste reused old digits. Pasting no digits emitted a second completion. A multi-character input also bypassed the first correction. | Fixed in [D017](D017.patch). Whole-entry replacement and empty-paste controls passed. |
| UI-R2 | Deletion left the previous complete value in the challenge and setup parents. | Fixed in [D017](D017.md). Both forms now track incomplete input. All 46 focused tests passed. |
| UI-R3 | A service error marked the recovery field invalid in D007. | Fixed in [D020](D020.patch). The reviewer withdrew a suggestion about raw HTTP 410 after comparing the existing generic error test with the parsed used-code response. Both now have explicit assertions. The final combined selection passed [131 related checks](D020.md). |
| DNS-R1 | A value mismatch still showed green beside a positive provider result. | Fixed in [D018](D018.patch). The mounted card distinguishes the two indicators and explains the mismatch. |
| DNS-R2 | A partial provider list and a domain fallback could promote an unmatched row. | Addressed for the [synthetic cases](D018.md) by matching detailed rows unambiguously. Preserved the single legacy name-only control. Live occurrence remains unknown. |
| DNS-R3 | Queued and processing jobs reused old SES results. | Fixed in [D018](D018.md). Both states are covered. The reviewer also traced the pending state through revalidation and the card fallback. All 18 GET examples passed. |
| API-R1 | A mixed request with both a wrapper and a top-level length passed the schema. | Corrected [D002](D002.md) and [D006](D006.md) to distinguish a bare option from a mixed request. No schema change. [D019](D019.md) records HTTP acceptance separately from the option actually used. |
| API-R2 | Compiler output alone could miss a reader regression. | Strengthened the [probe](checks/client-readers.ts) to require a variant and check both indexing modes. Baseline declarations deliberately failed the D006 expectation. |
| API-R3 | A string length was labeled too broadly and the request variations lacked a mounted comparison. | Corrected the label and added [24 mounted examples](checks/creation_options_spec.rb). [D019](D019.md) records the 12 schema differences on both revisions. No new input requirement inferred. |
| DNS-R4 | The watchdog failure example could hit its local deadline before attempting renewal. | Fixed in the [D021 test proposal](D021.patch). The reviewer verified the separate [delay control](checks/watchdog-delay.patch), expiry coverage and unchanged failure assertions. [D021](D021.md) records the transient Redis error and reruns. |

## First comparison

The API reviewer compared all ten revised files with the shared copies.
The session reviewer rechecked the final D017 and D020 patches, including
the two extra assertions, and the [D016 history control](D016.md). The DNS
reviewer rechecked D018 and the independent test-only D021 change.

Replaying [all 14 selected patches](REPLAY.md) in a temporary Git index at
the pinned revision produced the same 24 files as the tested copy. The
index whitespace check passed. The extra Vue and Ruby probes were compared
separately. The two superseded or experimental alternatives D002 and D005
and the diagnostic delay were excluded. The remaining scope limits and
next checks are in the [register](README.md#queue).

## Receipt review

The [D023 replay](D023.md#replay) is standalone. Two reviewers checked
the final evidence against their initial findings at `c4d3c86188`.

| ID | Finding | Disposition |
|---|---|---|
| RC-1 | A missing receipt returned 404. The initial source review predicted an error message. | Confirmed the status and corrected the predicted body. The [mounted probe](checks/receipt_responses_spec.rb) found only `error_type` and `request_id` on both routes. The API reviewer traced the omitted message to the bare exception and compact serialization. No backend or schema edit. |
| RC-2 | The view ignored the classified fetch error and could display a missing or previous receipt. A successful retry kept the earlier error. | Addressed by [D023](D023.patch). The reviewer checked the final branch order, 404/410 controls, nonterminal failures, and error clearing. |
| RC-3 | A prior generated receipt kept the reload guard active after the first proposal hid its content. | Two failing assertions reproduced this on 404 and 503. The reviewer checked the final guard and the valid generated control. All 133 selected frontend checks passed on replay. |

Neither malformed success body was observed on the mounted Ruby routes.
The UI tests supply them synthetically. The telemetry question in #4285
remains open. D025 and D026 track separate callers and navigation.

## Receipt navigation

The two original reviewers inspected [D025](D025.patch) and the
[D023 reset increment](D025-reset.patch) after the negative controls.
The [replay](D025.md) covered both standalone and combined behavior.

| ID | Finding | Disposition |
|---|---|---|
| NAV-1 | The receipt route remounts on a full path change. | Refuted the component reuse hypothesis using the real route records, view key and memory router. Both identifiers received the expected requests. |
| NAV-2 | The shared store accepted a late success and an obsolete failure could notify the next page. | Addressed in D025. The store ignores superseded results and rejections. Both GET views reset on departure. Tested with delayed successes, a late 503, a failed newer request and an independent second GET. |
| NAV-3 | Repeated reads may miss the generated value. A reset on D023 also left an idle skeleton. | Reproduced three GETs during incidental query and fragment edits. D025 keeps one pending request. The separate reset increment fixes the D023 skeleton and adds a regression test. Only the direct store reset was simulated, with no live account transition. |
| NAV-4 | A refresh after burn needs fresh receipt data. | Preserved the `ts` refresh. Tests cover different identifiers, a changed timestamp and incidental edits with and without an existing timestamp. The synthetic query case does not establish an automatic second GET during startup. |
| NAV-5 | The initial render could read a preloaded record before mounting. | [D027](D027.md) confirmed an earlier value in the DOM at mount in Chromium and WebKit. No sampled frame showed it. The skeleton change passed the two browser checks. |

The late-error check covers the store and view notification path.
Axios coordinator handling upstream of the store was outside this probe.
Reapplying D023, D025-reset and D025 in a temporary Git index reproduced
all 11 tested files. The whitespace check passed. Both reviewers found
no remaining blocker in the scope of the proposed changes.

## Generation and links

| ID | Disposition |
|---|---|
| LEN-1 | [D022](D022.md) measured the nested value winning over a conflicting top-level value. Bare length selected the default. Corrected the interpretation of successful HTTP results. |
| LEN-2 | Confirmed a numeric string and fractional length both reached the generator as integers. A boolean failed before the call. No new input coercion proposed. |
| LEN-3 | Kept [D006](D006.patch) limited to omitted wrappers. It changes four of the 20 schema differences. Independent review agreed that server tolerance alone does not define a client contract. |
| META-1, META-2 | [D024](D024.md) found the historical preview behavior absent on develop. Both the request matrix and direct view controls passed. |
| META-3, META-R1 | Added a secret-link partial control and a distinct title assertion. The reviewer checked the final patch. Asset-backed run passed all 63 examples. The changed-line lint filter now includes the last line. |
| URL-1, URL-2 | [D028](D028.md) found the enabled-domain issue absent. Added eight independent V1 reveal and burn examples. |
| URL-4 | [Valkey retries](BLOCKED.md) left two skips in the first focused run. The last focused run passed all 32. |
| URL-3 | [D037](D037.md) confirmed GET and burn replies differ after disabling the feature. Four mounted examples passed on the original application. A link choice is a proposal. |
| FB-1, FB-2 | [D030](D030.md) found no in-app submission form. Current route and anchor controls passed, including missing destinations. |
| FB-3 | Extended the source review with six passing Rack examples, including the redirect and missing route cases. No outbound request was made. |

## Receipt and history review

| ID | Disposition |
|---|---|
| BURN-1, BURN-2 | [D026](D026.md) separates failed loads from confirmed terminal states and hides previous form, status and link. Two independent reviews checked the conditional rendering. |
| BURN-3, BURN-R1 | The UI proposal requires details before offering a form. Five [additional controls](D026-controls.patch) cover terminal responses, later action errors and first render. |
| FRAME-1, FRAME-2 | [D027](D027.md) confirmed earlier markup at mount. The skeleton removes it. Neither browser showed that value in the sampled frames. No conclusion about a visible flash. |
| FRAME-3 | Both browsers reproduced the late GET replacing a newer value. [D025](D025.md) prevented the replacement with and without the D027 change. |
| ACT-1 | [D032](D032.md) confirmed late responses after navigation caused redirects, stale state and notifications. Discarded results now skip the redirect. Confirmed the actual store returns a parsed success. Adjusted an unrealistic mock. |
| ACT-2, ID-R1 | [D035](D035.md) reproduced inconsistent receipt identities only with synthetic values. Both mounted V3 paths agreed. Source review confirmed both aliases use the same value. Strict GET comparison remains an experiment. |
| HIST-1 | [D036](D036.md) confirmed the consumed banner reappears on the first Back. Both browser engines passed the D015 candidate. A second Back without another push did not repeat the failure. |

## Header and footer review

| ID | Disposition |
|---|---|
| BRAND-1 | [D029](D029.md) found the original wordmark issue absent across 30 compiled languages. Explicit labels and default product controls passed. |
| BRAND-2, BRAND-3 | Supplied the missing name to two title templates, and used the resolved header label for the custom-domain fallback. These are UI proposals. |
| BR-R1 | Independent control found a regression introduced by D029. An explicit SVG override inherited an unrelated image alt. [D029-review](D029-review.patch) ties the alt to the displayed asset. |
| BR-R2 | A whitespace-only description left a blank label. The header now prefers a nonblank description, domain, then a neutral label. The original reviewer repeated all seven controls alongside the 44 author cases. All 51 passed. |
| FOOT-1, FOOT-R1 | [D034](D034.md) supplied the missing product name for all three version tooltips. The reviewer found no new logo, visibility or override issue. |
| FOOT-2, FOOT-R2 | Empty names produced incomplete attribution in the mounted fixture. The proposed fallback passed. [Review](D034-review.md) traced normal configuration converting blanks to nil. This is defensive coverage. |
| FOOT-R3 | An invalid classification with no displayed version may still use default attribution. This behavior predated D034. The patch leaves link visibility unchanged. No policy decision inferred. |

## Recipient and action review

| ID | Disposition |
|---|---|
| SELECT-1, SELECT-2, SELECT-3 | Text selection passed [mounted controls](D031.md) and [browser checks](D039.md). No prohibited cursor style was found. WebKit returned auto. The exact OS pointer remains unknown. |
| COPY-1, COPY-2, COPY-3 | [D033](D033.md) corrected false success, the branded tooltip and a status appearing after unmount. The original nine failures passed with the proposal. |
| COPY-R1, COPY-R2 | The [review increment](D033-review.md) now directs Markdown users to Source. Both buttons report a pending write. Tests cover another click during the pending write and a retry after rejection. |
| COPY-R3 | [D038](D038.md) reproduced a timer created after disposal. The helper skips that timer and still reports success to its caller. Four timer controls passed. |
| COPY-R4 | English and German fallback were exercised with compiled messages. Rechecked the final changes with the independent reviewer. Remaining translations and actual screen-reader output are unverified. |
| COPY-B1, COPY-B2 | [D039](D039.md) reproduced the incorrect announcement in eight browser scenarios. The revised responses kept focus and preserved the original Markdown on retry. |
| POST-R1 | A late response could supersede a pending change of route. Ten delayed cases reproduced. [D032-review](D032-review.md) observes the start of navigation before async guards. The reviewer found no earlier leave guard on current receipt routes. The check is limited to attempts after submission. |
| POST-R2 | Direct store reset while mounted passed all four stale 200 and 503 tests across both forms. Kept the in-place redirect controls. All 245 checks including the 32 mounted scenarios passed. |

## V1 URL and lifetime review

| ID | Disposition |
|---|---|
| URL-R1, URL-R2 | Four disabled-domain scenarios passed on develop with the original difference. Two expected tenant changes failed before the [D037 candidate](D037-candidate.patch). The burn-only option preserves the bare field and enabled cases. No accepted host policy was found. |
| URL-R3, URL-R6 | [D041](D041.md) confirmed the separate recent-list path for new and burned synthetic receipts. Both disabled tenant cases failed the proposed result before the optional increment. |
| URL-R4 | Independently identified and reproduced an omitted double in the controller spec. [Added a forwarding assertion](D037-controller.patch). The full 22-example file and the combined 118-example selection passed. |
| URL-R5 | Kept the explicit setting. The existing URL override would require assembling the burn action's larger success payload or duplicating the URL computation. |
| URL-R7, URL-R8, URL-R9 | Independent review confirmed the three recent aliases share a controller. Enabled, empty and disabled cases now agree with the individual GET in the synthetic checks. Creation remains separate. The recent test invokes the controller with stubbed lookups. The proposal depends on a choice of origin after disabling the feature. |
| TTL-1, TTL-2 | [D040](D040.md) confirmed existing conversion before persistence and on reload, with a separate resolver check. All ten examples passed on coordinated replay. The author reconciled the exact probes. No change proposed. |
| TTL-3 | The nested TTL request schema, incoming configuration and [D022](D022.md) length option have distinct consumers. These tests do not establish V3 HTTP behavior for all TTL input types. |

## Navigation already in progress

| ID | Disposition |
|---|---|
| WAIT-1 | [D042](D042.md) confirmed that both forms can submit after the user starts leaving. [D044](D044.md) confirmed clickability in Chromium and WebKit. |
| WAIT-2 | The candidate gives the pending destination precedence. When a user cancels, the successful result remains at the current URL. This is a UX proposal. All 12 browser scenarios passed before and after against distinct expectations. |
| WAIT-3 | The observer registers once. It matches redirected attempts to the original destination and handles rejected guards and late completions. All 51 mounted cases passed. |
| WAIT-R1 | A duplicate programmatic push to the current URL during a pending guard might suppress the next refresh. No receipt control that initiates this sequence was found. Documented as a hypothetical, not a demonstrated UI defect. |
| WAIT-R2 | Kept the per-router observer because a counter alone misses WAIT-1. Independent review found no earlier asynchronous component leave guard on a current receipt route. Existing error handling remains registered. |

| D044-R1 | An independent review found that the browser probe inspected the terminal value before cancellation only. [D044](D044.md) now checks after cancellation and verifies that the action is gone. All 12 revised scenarios passed again in the combined copy. |

## Installation and route controls

| ID | Disposition |
|---|---|
| ENV-1 | Two guest branches ignored the installation navigation switch. Two of three new controls failed first. The [proposal](D045.md) passed the six-file selection with the reviewed test in a clean copy. |
| ENV-2 | The header wrapper and configured logo link now worked. Kept the related [existing fixes](D045.md#existing-fixes-and-follow-ups) separate from ENV-1. |
| ENV-3 | With the switch on, the receipt layout's false prop alone did not remove the branded links. D048 will check a styled route. The incoming layout can suppress the whole masthead. The candidate leaves this behavior unchanged. |
| ENV-4 | The architecture table omits the support address's mail consumers and the logo opt-in. D049 will compare synthetic renders. No mail was sent. |
| ENV-R1 | [The revised test](D045-review.md) changes only the operator switch. With the same false layout prop, link counts went from two to zero to two. All 107 checks passed. |
| ENV-R2 | An authenticated placeholder is unrelated. Narrowed the result to the two guest paths tested. |
| ENV-R3 | Replayed D029 and D045 together and separately. Blank hero descriptions remain a separate lead at D047. |
| ENV-R4 | Corrected the canonical header reference to [MastHead](../../src/shared/components/layout/MastHead.vue#L308). |
| FOOT-R3 follow-up | [D043](D043.md) reproduced the invalid-classification case independently. All three controls passed before and after the footer label change. The attribution decision remains open. |

## Replay and documentation review

| ID | Disposition |
|---|---|
| DOC-R1, DOC-R2 | Added the omitted apply step to [D028](D028.md) and the test-mode guard to D024, D028 and D037. |
| DOC-R3, DOC-R4 | Named the failing baseline for [D027](D027.md) and the prerequisites for replaying [D038](D038.md). |
| DOC-R5 | Distinguished the 118-example selection from the 110 full-sqlite examples in [D037 review](D037-review.md). URL-R4's forwarding assertion is part of the former. |
| DOC-R6 | Independently exported masthead and navigation diffs can conflict on context. Reproduced and replaced sequential exports with a single combined export in [the guide](PASS2.md#combined-check). An independent reader confirmed the corrected order. |
| DOC-R7, DOC-R8 | The serial rerun now has its own block. The pnpm path is set in the shell running the frontend commands. |
| REPLAY-R1 | [The manifest](series.txt) separates 13 groups. D012 and D035 are conditional. D037 and D041 are optional. D002, D005 and two timing probes are outside the series. |
| REPLAY-R2, REPLAY-R3 | [Comparison](checks/verify_series.py) checks files at combined tree paths. It rejects a different Git checkout. The clean base failed comparison as expected and the tested copy passed. The caller's staged tree was checked separately. |
| REPLAY-R4, REPLAY-R5 | Forced diff prefixes, reapplied exported bytes to an independent index and reject empty groups and the reserved name. All 13 groups and the combined diff passed application checks on the pinned checkout. The combined tree matched all 67 changed paths. |

| FINAL-API-1 | Updated the D037 review and register to link the six D041 controller examples. Individual HTTP aliases remain unexercised. The independent reader confirmed the D022, D037, D040 and D041 counts and scope. |

## Loopback test review

| ID | Disposition |
|---|---|
| TXT-1, TXT-R1 | [D046](D046.md) failed intermittently. The last loopback error does not distinguish the phase of each attempt. The same four cases passed on retry (seed 7656). |
| TXT-2, TXT-R2 | The diagnostic advances a single resolver clock after each UDP answer, with a two-second overall budget. Documented the difference from the original one-second budget. No timeout change is justified by this comparison. |
| TXT-3, TXT-R3 | A generic no-reply error can satisfy the adjacent negative control. Record the TCP query and specific error on a future test revision. Avoid a fixed number of retries. No code in the series touches this test. |

## Hero image review

| ID | Disposition |
|---|---|
| HERO-R1 | [D047](D047.md) reproduced whitespace alternative text on both image variants. The linked wrapper and bare image use the same text. There is no separate hero alt prop. |
| HERO-R2 | Ordinary spaces vanished in the in-memory [cleanup check](checks/hero_description_spec.rb). U+00A0 survived and reproduced the problem in the mounted test. Existing tenant data was outside this check. |
| HERO-R3 | Reused the D029 header name only when the hero has a logo. This requires the revised masthead group. The 178 checks passed with that group and on the combined copy with the supplemental change. |
| HERO-R4 | Kept the shared display name intact. The disabled homepage derives text and initials from it. The login image has a separate link label. |
| HERO-R5 | Tracked failed logo loading at D051, the direct incoming form at D052 and the end-to-end write and read at D053. The reviewer found no new blocker in the [supplement](D047.patch). |

## Second comparison

The 13 groups passed independently. The combined export and the tested
copy had tree `bb060b1cbd737c1aaacd56412cf97e3e159a7e61`. The separate
D047 experiment left that same tree staged and added exactly two working
file differences. Those differences matched [D047.patch](D047.patch)
byte for byte. The reviewer rechecked the three transformations against
the [Ruby probe](checks/hero_description_spec.rb). They are in-memory
results. The experiment has no evidence of persisted tenant values.
See [the register](README.md#queue) for follow-ups.

## Failed hero image

| ID | Disposition |
|---|---|
| D051-R1 | [D051](D051.md) confirmed the linked logo-only and titled cases. D047's alternative text disappears with the image. The homepage and the direct incoming form have no such link. |
| D051-R2 | [The proposal](D051.patch) keeps the existing link and adds visible translated text in the fallback slot. A synthetic non-home target got its own label. D051 applied cleanly after D029, D029-review and D047. The combined copy passed 181 checks and 18 browser scenarios. |
| D051-R3 | The working, absent, bare, dark-only failure, paired-image and URL-recovery controls passed. D054 tracks the distinct shared behavior when a working dark image disappears after the light image fails. |
| D051-R4 | The [browser fixture](checks/hero_failure_entry.ts) uses a real web-history router and anchor. Chromium reached the link via Tab. WebKit skipped working and broken links via Tab. Enter followed explicit focus in both. |
| D051-R5 | [The driver](checks/hero_failure.mjs) now records the actual intercepted 404s and waits for completed images with positive natural widths before and after a URL change. The extended checks passed on both engines. |
| D051-R6 | Checked focus on the same DOM anchor before and after a failed replacement. Added an initial 404 separately. The reviewer reconciled the final patch and driver. Recovery was in place with the component kept mounted. |

## Creation request lifetimes

| ID | Disposition |
|---|---|
| D050-R1 | [The shared field](../../src/schemas/api/v3/requests/content/base.ts#L12) accepts integers and digit strings. The [parser comparison](checks/request_lifetimes.ts) confirmed this on both guest actions. |
| D050-R2 | The form converts selector values to numbers and forwards the TTL. No evidence warranted changing the normal form path. |
| D050-R3 | Checked regular and guest V2 and V3 request descriptions in generated documents. Only the two V3 guest operations were mounted. The [proposal](D050.patch) adds whole-second guidance and tests. |
| D050-R4 | [The creation store comment](../../src/shared/stores/secretStore.ts#L127) describes validation steps absent from the method body. D055 will check the rest of the call path. Kept this separate from the lifetime comparison. |
| D050-R5 | Moved the test outside the D006 hunk, checked each schema branch and guarded the optional parsed wrapper. The D006 and D050 patches applied together. Their six-file replay passed 242 tests with two expected failures and one skip. |
| D050-R6 | Counted 16 fixture/operation pairs. JavaScript collapses 3600.0 and 3600. The [Ruby probe](checks/request_lifetimes_spec.rb#L43) checks that the HTTP body preserved the decimal notation. The same six cases lay outside the schemas in each comparison. |
| D050-R7 | Added the leading-zero and decimal-string controls. Recorded the exact two response fields and the integer argument to the model creation method. The reviewer rechecked [the typed comparison](checks/request_lifetime_descriptions.ts) after its strict-mode correction. Both pairs of hashes matched. |

## Guest header placement

| ID | Disposition |
|---|---|
| D048-R1 | Confirmed [route overrides](../../src/apps/secret/routes/receipt.ts#L63) with the real guest guards and layouts. Receipt and burn received false. Home received true in a different header. |
| D048-R2 | Reproduced both earlier test conflicts. The [integrated experiment](D048-integration.patch) explicitly shows the localized title and varies the installation switch with the prop true. The original D029 and D045 patches remain intact. |
| D048-R3 | No accepted placement rule located. Recorded the missing decision in [D048](D048.md). Neither feature discussions nor conditions for individual links determine page placement. |
| D048-R4 | Measured the query change and identifier changes in both engines. The masthead itself disappeared. D056 tracks that separate cause below. |
| D048-R5 | Compared different synthetic global and per-domain Sign In settings. The home header can show fewer links in this fixture. No assumption that it replaces the shortcuts. |
| D048-R6 | Verified entry, explicit prop override and return to route values. Same-record and no-logo cases are controls with an absent masthead. |
| D048-R7 | Limited conclusions to displayed links and hrefs. The body was inert. The differing flags do not establish server behavior. |
| D048-R8 | The [browser check](checks/guest_header.mjs) tests visibility and viewport intersection. It records attribution metadata only. No clicks or pointer coverage inferred. |
| D048-R9 | Source review found no other current guest route enabling this custom masthead with navigation. The experiment could remove the only routed appearance of both branded shortcuts. Left it outside the recommended replay. |
| D048-R10 | Added a signup-only branded control with the prop true, alongside sign-in-only, both and neither. The check also varies the operator flag under each prop. |
| D048-R11 | Clarified that the operator switch was toggled after receipt entry. The final reviewer reconciled both proposals, the full single-link matrix and 180 state checks per variant. |

### Same-record follow-up

| ID | Disposition |
|---|---|
| D056-R1 | Traced the [inline form](../../src/apps/secret/reveal/ShowReceipt.vue#L287) to a [timestamped router push](../../src/shared/composables/useReceipt.ts#L78). Only replayed the navigation. No form submission. |
| D056-R2 | A query or identifier change lost the logo. A switch from burn to receipt restored it. [D056](D056.md) compared the two transitions using a named push and a fresh load of the same final URL. |
| D056-R3 | Existing route, guard and mocked navigation checks cover different steps. No matching styled transition assertion found. Reused [the browser fixture](checks/guest_header_entry.ts) as the starting point for D056. |
| D056-R4 | With or without a logo, the receipt attribution prop went from true to false. [Footer computation](../../src/shared/composables/useFooterConfig.ts#L98) and [the browser replay](D056.md) confirm that the link disappeared. |

### Receipt layout replay

| ID | Disposition |
|---|---|
| D056-R5 | Moved the visual override to the existing per-navigation layout guard. A [typed callback](D056.patch) on both records keeps the layout choice with the routes and avoids matching two names in the shared guard. |
| D056-R6 | No new component imports, layout-wide key or changes to canonical defaults. The original gate for each route's entry is unchanged. |
| D056-R7 | Compared named refresh, identifier, fragment and query changes in both engines. Vitest checks incoming, reveal and canonical controls. |
| D056-R8 | [D048](D048.md#replay) measures older behavior and expects the header to disappear when the record stays the same. [D056](D056.md#replay) has its own baseline and candidate modes. |
| D056-R10 | Confirmed that the receipt lost its footer link, including without a logo. The burn page kept its link on all changes. Both match fresh loads after D056. |
| D056-R11 | Checked that the logo loaded and was visible, header height, top padding and the paragraph's document position. Included a disabled header separately from an absent logo. |
| D056-R12 | [D057](README.md#queue) tracks the independent home layout. Source suggests a similar transition. An in-app trigger and rendered effect remain unverified. |
| D056-R13 | Kept view keys intact. Covered a named timestamp push, cross-record return, fragments, Back and Forward. The [driver](checks/receipt_layout.mjs) asserts that the two history steps stay in the same document. |
| D056-R14 | The [entry](checks/guest_header_entry.ts) reads the synthetic appearance from an init script independent of the URL. Compared identical URLs after image and font loading. Normalized the paragraph position for scrolling. |
| D056-R15 | Reported computed footer justification only. Its flex direction changes on narrow screens. Horizontal movement was not measured. |
| D056-R16 | Narrowed the selector to the link inside the titled attribution span and checked viewport intersection after scrolling. |
| D056-R17 | The final reviewer reconciled 120 pairs per version, including both history steps, and the overlapping counts. Clarified that switching between receipt and burn changes the matched route record. |
| D056-R20 | Independently repeated the delegated regression test. The named push failed with and without a logo on the unmodified application. |
| D056-R21 | Confirmed the identifier-only difference on receipt. Burn retained attribution but lost a configured masthead. |
| D056-R22 | Both cross-record cases, the logo-less burn update and the unrelated and canonical controls passed on baseline. All ten passed with the [candidate](D056.patch). |

## Paired logo failures

| ID | Disposition |
|---|---|
| D054-R1 | Tested installation and tenant pairs separately through the [identity resolver](../../src/shared/stores/identityStore.ts#L249), using the bootstrap fields for each. No live configuration was changed. |
| D054-R2 | Mounted [MastHead](../../src/shared/components/layout/MastHead.vue#L273) without a caller URL override. Measured the named link with and without an explicit wordmark. The caller URL branch still opts out of the dark pair. |
| D054-R3 | Tested the real [disabled page dispatcher](../../src/apps/secret/views/DisabledHomepage.vue#L36). Verified keyholes on canonical and monograms on branded v1 and minimal, and no logo request on closed. |
| D054-R4 | Recorded the [existing contrary expectation](../../src/tests/shared/components/logos/BrandMark.spec.ts#L163) and revised it explicitly in the proposal. A missing primary URL still renders only the fallback. |
| D054-R5 | Replayed the original series plus D047, D051 and D056 before D054. The D051 label and tenant image alternate correctly by theme. No caller labels changed. |
| D054-R6 | D059 tracks the unchanged light URL after a store update to the mounted dispatcher. Test the getter and component boundary separately. |
| D054-R7 | D060 tracks a nested branding update that did not change the hero's dark URL. Replacing the branding object let this probe exercise image loading. |
| D054-R8 | No ordinary caller of that nested dark-URL update was established. D060 is a synthetic observation. Compare the ordinary store path before proposing a watcher change. |
| D054-R10 | Kept paired and unpaired inputs distinct and documented that the proposed behavior changes a passing baseline test. |
| D054-R11 | The fallback and dark node can coexist in the DOM. Class-based visibility guards show only the applicable content. No theme listener was added. |
| D054-R12 | Checked both error orders, pending dark responses, new URLs, removal of a paired URL, theme changes, image identity and accessible names. Retained light-only extra attributes and the shared sizing props. |
| D054-R13 | Left the D051 historical probe intact. Its old pair expectation is incompatible with D054. The [new driver](checks/paired_logo.mjs) exercises the combined text and image states. |
| D054-R14 | D058 tracks a named but empty masthead link in light mode or with both assets missing. The wordmark control retained a visible target. |
| D054-R15 | Verified the single visible image or fallback and height on the four disabled-page combinations. The two variants have no logo link. |
| D054-R16 | The first proposal hid caller content before the dark asset loaded. Reproduced with a blocked response in both engines. The final patch waits for load after a light error. |
| D054-R17 | Recorded the dispatcher update separately. Used direct source changes for later errors on its mounted images, plus actual initial URL failures. No inference of dispatcher recovery. |
| D054-R18 | Recovery checks now compare the exact replacement paths on the masthead and hero. |
| D054-R19 | Reproduced detached load and error events on the second proposal. The [final candidate](D054.patch) keys the dark image by URL and accepts results only from the current node. Both reviewers rechecked the final cases. |
| D054-R20 | Replaced the assertion dropping both assets on a light failure. Preserved the light-theme fallback and accessible dark image name. |
| D054-R21 | Verified both failure orders and replacement of an errored dark URL without requiring the broken light URL to change first. |
| D054-R22 | Null and empty primary URLs do not activate a dark image. Light recovery and dark-only failure controls passed. |
| D054-R23 | The pending-image checks require the caller fallback to remain available while the dark image is hidden. They failed on the first draft. |
| D054-R24 | Replacing a loaded or failed dark URL and removing then restoring the primary reset readiness. |
| D054-R25 | A previously loaded dark image remains the same element during a light error. Confirmed in Vitest and the browser runs. |
| D054-R26 | Both stale event tests failed on the second draft and passed on the final patch. The new image survives both events and becomes visible after its own load. |

## Failed masthead image

[D058 report](D058.md), [local candidate](D058.patch) and [browser probe](checks/masthead_link.mjs).
The review covers the native static-asset anchor. The saved patch and
combined replay were reconciled against all items below.

| Finding | Disposition |
|---|---|
| D058-R1 | Traced the canonical guest, transactional and management callers. The fallback uses the existing anchor, with no nested link. The unrelated custom branded guest header follows D051. |
| D058-R2 | Browser activation kept the configured `/welcome` href. Unit controls retained the caller override to `/dashboard` and the omitted, false and true wordmark settings. No external navigation was performed. |
| D058-R3 | The existing meaningful alt still names the anchor. Documented the choice to display it when the image has failed and there is no visible wordmark. D029 retains its own asset and alt selection checks. |
| D058-R4 | Reused the actual English labels “Return home” for `/` and “Open link” for other destinations. Browser coverage used “Open link”. The component fixture exercises the root key. |
| D058-R5 | Combined replay checks both settled themes and the pending-to-loaded dark transition. A fallback span present in the DOM but hidden by the combined stack does not count as visible text. |
| D058-R6 | A meaningful visible wordmark takes precedence over generic fallback when alt is blank. A blank wordmark cannot suppress the new fallback. |
| D058-R7 | The fallback can wrap long tokens without horizontal overflow in the 320 px fixture. The independent wide healthy image result became D061. |
| D058-R8 | The change preserves one active link and exactly one visible text label when the wordmark is enabled. `show_name` still controls the regular wordmark. |
| D058-R9 | Fallback is supplied only through BrandMark’s slot. D054 owns theme and load behavior. Older D054-only measurements of an empty masthead describe that earlier stack. |
| D058-R10 | Scoped to the static URL branch of MastHead. No change to DefaultLogo, tenant BrandedMastHead or management context controls. Browser setup mounts the masthead with nav disabled. |
| D058-R11 | Checking for meaningful alt before assigning the anchor label avoids relying on browser normalization of a whitespace-only attribute. The browser checked an ASCII space and U+00A0 input. |
| D058-R12 | The fallback has an underline and theme-specific text colors. The multiline class removed the initial candidate’s new lint warning. |
| D058-R13 | The existing tenant unit fixture omitted a display name and lacked the root translation. Added the real English key to the partial fixture and reran the tests. |
| D058-R14 | The fork rebrand runbook and the observed masthead support disagree about paired dark assets. Queued D062 to check the scope and correct the guide. |
| D058-R15 | Added two real BrandMark error tests for unset and false `show_name`. Both failed before the candidate and passed after it, including bootstrap URL recovery. |
| D058-R16 | The enabled-wordmark control passed before and after. It checks for the product wordmark as the sole visible text following an error. |
| D058-R17 | A whitespace-only description uses the neutral link action. Vitest asserts the message key and the browser uses the compiled message. |
| D058-R18 | Caller URL, alt and destination remain paired against a competing installation logo. The new test failed before the candidate and passed after it. |
| D058-R19 | Measured actual focus paint separately from link dimensions. The 0 × 0 baseline still painted a small focus mark. WebKit skipped both healthy and empty links with default Tab in this configuration, so direct focus was tested there. |
| D058-R20 | The browser uses real synthetic responses, local built styles and compiled English. It tests the accessible name, Enter activation, and retention of the focused anchor after recovery. Vitest manually dispatches the image error. |
| D058-R21 | A working 1200 × 80 asset caused a document width of 744 px in a 320 px fixture. D061 tracks the aspect ratio and real caller layouts. |

## Wide masthead images

[D061](D061.md) verifies the [standalone](D061.patch) and
[integration](D061-integration.patch) diffs. The reviewer reconciled
the sizing and slot behavior against the saved patches.

| Finding | Disposition |
|---|---|
| D061-R1 | Mounted the real TransactionalHeader and ManagementHeader. Traced the canonical BrandedHeader and actual workspace callers separately. Scope and viewport limits are in the report. |
| D061-R2 | Bounded the static lockup and both theme images. A wrapped wordmark remains inside the existing anchor. Browser checks cover both viewport edges, control bounds and overlaps. |
| D061-R3 | Preserved the regular and prominent height tiers, explicit positive prop override and ordinary-image size. Kept the fixed image box height and measured the smaller painted content. |
| D061-R4 | The synthetic slot overflowed at 650 and 690 px after the first image-only proposal. The final static min-content width lets the controls wrap. Also checked the real context bar using in-memory fixtures. |
| D061-R5 | Scoped to MastHead, leaving other BrandMark consumers and the Vue logo branch untouched. Checked mixed light/dark ratios and the D054/D058 pending dark and text fallback through the existing probe. |
| D061-R6 | The possible intrinsic-width issue in the separate tenant hero is queued as D063. No tenant-wide behavior inferred. |
| D061-R9 | Existing unit coverage keeps the height, width and explicit style assertions. The browser covers aspect ratio, wrapping and placement with rendered dimensions. |
| D061-R10 | Both actual header wrappers were tested at 320 and 375 px and with wider controls. They have a 320 px minimum width in source. |
| D061-R11 | Kept the existing wrapper mocks in unit tests. Browser probes mount the real wrappers and real UserMenu. A supplemental probe uses the real organization and domain switchers. |
| D061-R12 | Reconciled with R6. The linked/unlinked BrandedHero check is D063. |
| D061-R13 | Quoted the config template's exact same-row rationale in the report. Kept responsive wrapping as a tested proposal, with no guarantee about arbitrary logos or layouts. |
| D061-R16 | Reproduced the document overflow on the unmodified baseline with a healthy 15:1 SVG. Ordinary images and wide desktop sizing served as controls. |
| D061-R17 | The image-only proposal did not fix 650/690 px switcher overflow. Static min-content sizing passed both cases. |
| D061-R18 | Exact raster sampling measured 288 × 20 painted pixels in a 288 × 48 px box at 320 px. The intrinsic ratio matched the object-fit calculation within raster tolerance. |
| D061-R19 | Addressed the first prototype's narrow wordmark column with independent flex wrapping. Wide-image wordmark renders as one line below the image in the mobile control. The ordinary image and wordmark still fit alongside each other. |
| D061-R20 | The real switcher case used synthetic organization and domain records. The original document reached 788 px at a 650 px viewport. Both real menus opened and closed, and both triggers stayed inside 650 px without overlapping after the candidate. No request left the fixture. |

## Wide tenant hero images

[D063](D063.md) checked the suspected width issue in both engines.
The outcome is a saved [browser probe](checks/wide_tenant_hero.mjs)
and separate leads. The delegated findings reconcile without an
application patch.

| Finding | Disposition |
|---|---|
| D063-R1 | Mounted the real BrandedHeader and public BrandedHomepage. Exercised the logo-only link and unlinked span separately. The complete ShowSecret grid was traced in source. |
| D063-R2 | The existing width cap kept both image edges in the row. A page-only override reproduced overflow and restoring the cap restored the fit. Documented the relevant CSS sizing rule. |
| D063-R3 | Earlier D047, D051 and D054 changes were present in the combined tree. Healthy mixed ratios and absent cases passed in both browser runs. The earlier failure cases ran in the combined unit selection. |
| D063-R4 | Measured a 4 px overlap with the calculated painted bounds of an ordinary image. The sampled pointer hit reached signup. Queued D066 as a placement issue. |
| D063-R5 | The public create form reached x=336 with an ordinary, wide or absent image. Its separate width lead is D065. |
| D063-R9 | The report distinguishes the linked header and titleless reveal prop mode from the unlinked homepage and the disabled branch. |
| D063-R10 | Measured physical left and right edges, height tiers, fit and focus. A redundant wrapper constraint was unnecessary in the tested paths. |
| D063-R11 | Existing unit tests cover logo branches, absent assets and dark swap. The browser fixture adds geometry and activation. |
| D063-R12 | Long multiword text fit with a wide image. An arbitrary unbroken synthetic title overflowed with an ordinary image, with no matching localized input established. |
| D063-R13 | The workspace preview has a different button and flex wrapper. D064 tracks it as an unverified lead. |
| D063-R14 | Confirmed the create form’s 320 px minimum starts after a 16 px gutter. The 336 px scroll width reproduces without a logo. |
| D063-R15 | Measured 335, 336 and 375 px. Viewport fit and both gutters differ. D065 includes a comparison with the distinct incoming form. |
| D063-R16 | Both 104-observation runs confirmed the negative hero result across linked and unlinked wrappers. |
| D063-R17 | The image-only style override expanded a 256 px box to 960 px. Both engines returned to the baseline box and scroll width when it was removed. |
| D063-R18 | Confirmed separate homepage overflow and recorded the actual form wrapper geometry. |
| D063-R19 | Kept nav geometry and pointer hits distinct. A wide image box can intersect the shortcut area even when its fitted artwork is below it. |
| D063-R20 | The standalone long-token observation is deliberately a synthetic control. No product input path was inferred. |
| D063-R21 | Traced a similar minimum width in WorkspaceSecretForm as a separate caller comparison for D065. No workspace failure was established. |

## Public creation form width

[D065](D065.md) documents the [patch](D065.patch) and
[real component browser probe](checks/narrow_creation.mjs).
The application diff preserves both existing responsive breakpoints.

| Finding | Disposition |
|---|---|
| D065-R1 | Traced the real home route to TransactionalLayout and used that layout with Homepage in the browser fixture. The production route guard is outside the fixture. Compared the form edge with both content and viewport edges. |
| D065-R2 | Canonical create and custom incoming controls fit before and after. The private branch uses DisabledHomepage. DashboardBasic/Empty are source-level component callers, independent of the active workspace form. |
| D065-R3 | Removed only the fixed minimum on SecretForm’s root. Retained its maximum width, existing responsive classes and all component behavior. |
| D065-R4 | Verified privacy fields, Markdown disclosure, action menu geometry and synthetic submission. Checked English across the matrix and German at 320 px. |
| D065-R5 | Traced the active WorkspaceLayout, DashboardIndex and WorkspaceSecretForm combination. D068 tracks its separate width constraint. |
| D065-R6 | D069 tracks a long unbroken saved name reaching the private minimal and v1 headings. Existing source paths permit the fixture. Runtime behavior remains to be measured. |
| D065-R9 | Measured document scroll width and the full right gutter separately. The baseline stops scrolling at 336 px and first restores both gutters at 352 px. |
| D065-R10 | The 288 px mobile form left room for the existing controls and the 208 px menu. No masking or gutter override was needed. |
| D065-R11 | Exercised the real textarea, passphrase toggle, TTL and Markdown controls. Existing Vitest coverage remains intact. |
| D065-R12 | Confirmed that the tenant’s open action menu offers Create Link alone. D067 tracks its separate usability question. |
| D065-R13 | The workspace form keeps a different fixed minimum. Kept this candidate scoped to SecretForm and recorded the workspace lead under D068. |
| D065-R14 | Kept the TransactionalLayout 320 px floor and menu placement logic unchanged. Recorded viewport scope in the report. |
| D065-R16 | Verified x=16–336 at 320 px with and without a logo on the pristine baseline. Candidate checks require x=16–304 and fail on the baseline. |
| D065-R17 | Verified the 335/336 and 351/352 thresholds. Geometry at 375 and 768 px matched the baseline controls. |
| D065-R18 | Verified one synthetic tenant conceal and one canonical generate per browser, plus the incoming recipient control. Submission used a local in-memory API. |
| D065-R19 | Measured field and open-panel bounds with the real layout and direct tenant control. Both candidate copies restored the same gutters. |
| D065-R20 | The German mobile button grew vertically as its label wrapped. The menu, fields and mocked action fit in both candidate browsers. |

## Workspace creation form width

[D068](D068.md) records the [two-class patch](D068.patch), the
[browser replay](checks/narrow_workspace.mjs) and the separate
dropdown result. The saved diffs were reviewed against the findings.

| Finding | Disposition |
|---|---|
| D068-R1 | Verified both inner width minimums in the real layout fixture. Reversible overrides removed each one separately, then both. The patch preserves the outer 320 px floor and both sets of gutters. |
| D068-R2 | Measured the viewport and the form bounds separately. Exercised mobile privacy, editing and Generate. The source keeps existing desktop breakpoints, sidebar and stacking. Empty recents are the test control. |
| D068-R3 | Measured the real domain menu after its opening transition. Its independent right-edge overflow remains in both candidate copies and is tracked as D072. The privacy sheet and action panel fit. |
| D068-R4 | Traced a different fixed-width wrapper through the actual recent-secrets workspace route. D070 tracks that source lead. |
| D068-R5 | A short active scope fit the action layout. D071 tracks a longer legitimate hostname and its mobile caption. |
| D068-R9 | Confirmed 352 px is the baseline scroll threshold and 384 px restores both form gutters. The 320 px candidate restores the same 32 px gutters. |
| D068-R10 | Traced DashboardMain to DashboardIndex and kept the public-form dashboard views outside the patch. The browser fixture renders DashboardIndex under the real WorkspaceLayout. |
| D068-R11 | Preserved both creation modes, recipient, mobile privacy and Markdown controls. Browser tests exercise these states with no form submission. |
| D068-R12 | Kept existing unit mocks and verified actual input and overlay geometry in both engines. The focused selection passed 164 Vitest tests in each copy. |
| D068-R13 | The mobile subtitle receives its own selected-domain text. Recorded D071 without assuming clipping from source alone. |
| D068-R16 | Reproduced form bounds x=32–352 at 320 px on the unmodified canonical and custom fixtures. The saved candidate assertions fail on that baseline. |
| D068-R17 | Both page-only overrides were necessary to fit, and restoring them restored the original widths. |
| D068-R18 | Baseline textarea, recipient and action toggle reached past the viewport. Both candidate copies fit the controls and preserved menu and privacy interactions. |
| D068-R19 | Verified unchanged desktop widths with the ordinary and optional sidebar states. Combined results matched the standalone candidate. |
| D068-R20 | The candidate keeps the closed-menu page at 320 px. The separate open domain panel still reaches x=372 and x=394. Recorded physical panel bounds for D072. |

## Workspace scope menu placement

[D072](D072.md) records the [patch](D072.patch) and
[browser probe](checks/scope_popup.mjs). The review reconciled
both tested candidates with the final combined diff.

| Finding | Disposition |
|---|---|
| D072-R1 | Traced both workspace adapters to the shared Headless UI menu. The installed Vue version uses the existing absolute panel. The separate vertical placement helper remains unchanged. |
| D072-R2 | Bounded the panel width and clamped its physical horizontal position while preserving the original anchor when both insets fit. Vertical position and menu DOM are preserved. |
| D072-R3 | Exercised both anchors, 320/375/1024 px, live resize, active row retention, Escape focus return and selection in an inert adapter. Deployed RTL, native pinch zoom and vertical placement are outside the matrix. |
| D072-R4 | D074 tracks the separate right-aligned language popover in the mobile footer. Its left edge remains a source-derived lead. |
| D072-R5 | Reproduced a 62 px anchor move with unchanged size and no resize or scroll event. Scoped frame updates keep the popup contained in that case. Review verified conditional writes and cleanup by element identity. |
| D072-R9 | Actual organization and domain adapters share the candidate. The canonical organization popup fit at 320 px and kept its position. |
| D072-R10 | No selection, settings, locked or route logic changed. Existing adapter and menu tests passed. Browser selection used inert local callbacks. |
| D072-R11 | Measured the final menu and row geometry. Placement uses the panel’s unscaled width during transitions. Resize and content growth kept focus on the existing menu. |
| D072-R12 | D073 tracks the separately bottom-aligned privacy sheet at short viewport heights. No layout change made there. |
| D072-R13 | Kept UserMenu and row settings behavior outside the patch. Existing switcher tests verify independent selection and settings events. |
| D072-R16 | Reproduced the domain popup at x=152–372 and x=174–394 on the current pristine baseline, with an unchanged closed-menu width of 320 px. |
| D072-R17 | The ordinary organization and wide desktop controls stayed at their previous coordinates. The custom panel still overflowed at 375 px on develop. |
| D072-R18 | Verified actual keyboard and pointer hit points, Escape focus return and outside dismissal. Enter and click on the isolated menu each emitted the expected local row ID. |
| D072-R19 | Kept the real menu open while resizing to 320 and 375 px and back to 1024 px. Only the baseline went offscreen at 320 px. |
| D072-R20 | A live 216-character label grew the baseline popup to 320 px and document to 528 px. Both candidates used a 304 px panel at x=8–312 and retained traversal and activation. |
| D072-R21 | Real header logo reflow exposed the intermediate watcher’s stale offset. The final frame-based placement kept x=92–312 and preserved the active row in Chromium and WebKit. |

## Workspace recent layout

[D070](D070.md) records the [local patch](D070.patch) and
[browser probe](checks/narrow_recents.mjs). The final review
reconciled the wrapper and receipt-row changes against the saved runs.

| Finding | Disposition |
|---|---|
| D070-R1 | Removed the inner DashboardRecent minimum while preserving the real workspace gutters and the centered maximum width. Verified both threshold pairs in the browser. |
| D070-R2 | Checked actual pending and revealed cards, empty state, row controls and pointer hit points. Kept the cards’ existing overflow policy. Loading and error states remain outside the browser matrix. |
| D070-R3 | The wrapper-only patch partly clipped Open in the Russian previewed case. The final row lets actions wrap together, keeps the ordinary and desktop controls inline, and constrains the memo to its ellipsis box. |
| D070-R4 | Browser snapshots verified unresolved labelled-by targets for the empty outer region and populated pending section. Queued D076. |
| D070-R9 | Verified both original and candidate wrapper bounds using the actual components at 320 through 352 px, and the 375/1024 px controls. |
| D070-R10 | The active recent page uses the console receipt cards. Measured internal card widths separately and confirmed the empty Create link remains reachable. |
| D070-R11 | Used synthetic pending and revealed responses with named local routes. Verified labels, focus and hit targets without activating real or destructive actions. |
| D070-R12 | Kept fetch, refresh and route logic unchanged. All 94 selected tests passed with the same one skipped in each version. |
| D070-R13 | Long metadata wraps in its own field, and the Russian memo no longer overflows the card. D075 tracks the independent tooltip placement. |
| D070-R16 | Reproduced x=16–336 and 336 px document width at viewport 320 with and without records and on both tested hosts. Candidate geometry assertions fail against unmodified develop. |
| D070-R17 | Verified the original page stops scrolling at 336 px while its full right gutter returns at 352 px. Ordinary desktop geometry stays the same. |
| D070-R18 | Verified the localized previewed status uses valid UTF-8. Both final candidates place all three action controls inside the 320 px Russian card and preserve their names and focus behavior. |
| D070-R19 | Measured the long synthetic recipient with a DOM text range. Its full fitted text remains inside the candidate card. Added the memo’s own ellipsis box and an internal scroll-width assertion for Russian. |
| D070-R20 | Reproduced unnamed regions on the actual fixture and traced their targets. The width patch leaves this independent accessibility case for D076. |

## Workspace recents region names

[D076](D076.md) records the [local patch](D076.patch) and
[accessibility probe](checks/recents_labels.mjs). The saved
findings were reconciled against both tested trees.

| Finding | Disposition |
|---|---|
| D076-R1 | The outer section keeps the same localized name in every tested branch. A per-instance ID keeps the populated name linked to the visible heading. Removed the stale table-root reference. |
| D076-R2 | Removed the unnamed role from the live wrapper and retained its polite attribute. The existing loading status remains. Spoken announcements were outside the probe. |
| D076-R3 | Used the existing pending translation and a per-instance reference to the visible Received heading. Existing list names and visual hierarchy remain. |
| D076-R4 | D078 tracks the sibling recent-secret component’s unnamed polite region. That lead was traced in source. |
| D076-R9 | Verified the missing outer target during loading, error and empty, plus the missing pending target once records exist. Both candidate trees resolve every reference. |
| D076-R10 | Kept the existing live update element and removed its duplicate region role and table-root naming attribute. |
| D076-R11 | Verified compiled English and Russian names. Adjusted the older geometry probe to select the existing outer ID prefix and heading role, then replayed it on the baseline and combined trees. |
| D076-R12 | Used controlled held and rejected responses. Drove content transitions through the real store with passive/silent options. Verified the same outer node and steady name in the browser snapshots. |
| D076-R13 | The two-instance fixture reproduced duplicate static IDs and cross-instance references. Candidate targets are unique and contained within the intended instance. |
| D076-R14 | Verified two initial mocked reads with the real layout and one in the direct view. D077 tracks that separate request behavior. |
| D076-R16 | Both engines exposed an unnamed outer section on the unmodified loading, empty and error states. Candidate mode fails against that loading baseline. |
| D076-R17 | The candidate reports named pending and revealed regions in all populated slice combinations, including when one list is empty. |
| D076-R18 | The outer node survives held loading into empty and all four fixture refreshes. Its name stays steady with the candidate. |
| D076-R19 | Checked both displayed views in the same Vue app. Existing h2/h3 are preserved and references resolve once inside each view. |
| D076-R20 | Russian labels matched the existing localized strings in loading and populated states. No translation data changed. |

## Workspace Recents initial reads

Three agents independently traced the lifecycle, checked store and route
coverage, and produced a Chromium and WebKit fixture. The reviewers
checked the final isolated diff, including the store tests.

| ID | Disposition |
|---|---|
| D077-R1 | Both mount paths now use the entry action. Cold route and in-layout navigation with a pending request each send one active read in both candidate trees. |
| D077-R2 | Layout mount still forces the warm refresh. The view skips warm and cached same-layout reads. Real layout identity is verified while the small router remounts the view. |
| D077-R3 | The entry promise rejects to both callers and clears for the next attempt. The reset check verifies identity against an older settlement. Passive, scoped and ordinary requests are exercised separately. |
| D077-R4 | D079 tracks the dashboard’s direct store fetch. The source path is distinct from the two entry-action callers. Its overlap awaits browser evidence. |
| D077-R9 | Confirmed the two requests while the cache is cold. Direct mounting and a retry after failed entry still perform a read. |
| D077-R10 | Preserved footer initialization and unrelated layout or direct store call sites. The no-list route control issues one forced request. The real dashboard follow-up is D079. |
| D077-R11 | Used an explicit store action shared by the layout and view. The warm workspace, delayed entry and settled navigation cases verify the different cache and freshness behavior. |
| D077-R12 | A held-response browser probe fails on bare develop under candidate expectations. Five store cases cover call order, warm skip and force, independence, rejection and replacement after reset. |
| D077-R13 | Sharing is limited to active unfiltered entry reads from the two opted-in callers. The related D076 accessibility replay passed all 32 checks on the combined tree. |
| D077-R16 | Reproduced two initial non-passive client reads with WorkspaceLayout and one in the direct view in both engines. Each candidate produces one through the layout. |
| D077-R17 | Reused the same layout for held and settled navigation and cached return. The held path alone changes from two to one. A warm layout still forces its own read. |
| D077-R18 | The synthetic hidden event adds zero reads. The visible event adds one passive read and updates the list without a loading status. |
| D077-R19 | Cold failure shows ErrorDisplay on both trees. Same-layout leave and return retried once and populated the memo. Each candidate routed the layout rejection to the fixture’s Vue handler. The actual initializer supplies no notify callback. Diagnostics deduplication was outside the check. |

## Workspace dashboard initial reads

Three agents reviewed the lifecycle, wrote focused composable tests, and
reproduced the browser behavior. The reviewers checked the candidate
against their findings.

| ID | Disposition |
|---|---|
| D079-R1 | Real DashboardMain and WorkspaceLayout reproduced two reads on cold entry and two after the warm seed. Both candidate trees use one active entry read in each case. Direct entry continues to fetch fresh data. The browser fixture uses the canonical host setup. |
| D079-R2 | Reused the D077 store action through a dashboard-only mount opt-in. This covers a held account preload through navigation, while a settled account preload permits a fresh dashboard read. |
| D079-R3 | The actual **Stay on page** form submits the synthetic POST and starts an independent active GET while entry is held. The visibility probe observes one passive GET. Existing source routes scoped options and errors through their original wrappers. |
| D079-R4 | Other table callers use the default mount path. The guest unit test initializes local state with zero API calls. The account control starts one preload before navigation. |
| D079-R5 | Updated the D077 store comment to cover both workspace receipt views with the dashboard opt-in. |
| D079-R9 | Left the exposed fetch in the form’s `created` path. The intercepted browser trace verifies both the callback request and the resulting receipt. |
| D079-R10 | Actual checkbox and form mount stay on the dashboard after conceal, clear the textarea and display the new memo. Generate and navigation away were source controls. |
| D079-R11 | Confirmed the mobile footer badge appears with count 1 after creation. The warm seed is replaced and the same layout node persists across account navigation. DashboardMain uses its unconditional table. |
| D079-R12 | Authenticated mount passes force=true. New unit tests check forced entry, an independent ordinary fetch and guest fallback. The combined D077 replay also passed all 14 checks. |
| D079-R13 | Matched synthetic replies verify request independence. D080 tracks whether a delayed older snapshot can displace the created row after it appears. |
| D079-R14 | The `created` event still runs before any receipt navigation. The receipt route and SecretLayout reads were traced in source. |
| D079-R16 | Chromium and WebKit measured cold workspace 2→1 and direct 1→1. The D077-only comparison preserves baseline counts. Candidate assertions fail on bare develop. |
| D079-R17 | Both engines verified the warm and account-to-dashboard controls. Only the still-pending account preload shares with the dashboard. |
| D079-R18 | A hidden event adds zero calls. Visibility return sends one passive GET and replaces the empty snapshot with the synthetic receipt. |
| D079-R19 | The final browser fixture passed the ordinary POST and follow-up GET in each version as well as memo, editor, path and mobile badge checks. |

## Workspace dashboard response order

Three agents reproduced the browser sequence, traced store boundaries and
wrote focused tests. The reviewers reconciled the exact runtime and test
diff. The combined replay also checked the earlier entry actions.

| ID | Disposition |
|---|---|
| D080-R1 | Both browser engines reproduced the stale overwrite, including after D079 reduces entry GETs. The write guard covers all list snapshot fields. |
| D080-R2 | Ordered commits by request start after a valid reply applies. Earlier valid results remain eligible while a newer read is pending, rejected or malformed and no newer valid result has applied. Tests cover all three. |
| D080-R3 | Used one cutoff for the shared store. The passive org and ordinary domain unit control checks the two requests and metadata. The browser case is unfiltered. |
| D080-R4 | Reset advances the cutoff before clearing reactive state. The combined patch retains D077’s entry handle cleanup. The two reset regressions verify the cutoff and replacement handle separately. |
| D080-R5 | Parsing and per-call returns precede the write check. Tests assert the superseded valid payload and malformed null while observing the newer state. |
| D080-R9 | Replaced the previously untested ordering with six deterministic cases. The store tests cover records, details, count and scope metadata. |
| D080-R10 | Network failure still rejects. A current malformed result still produces the empty fallback. A stale malformed result preserves newer valid state. |
| D080-R11 | Both request shapes retain their scope parameters and passive flag. The tests use synthetic labels and avoid asserting authorization rules. |
| D080-R12 | Both candidate builds passed the focused store selection. The combined D077 and D079 browser replays each passed all 14 checks. |
| D080-R13 | D081 tracks the separate memo-write path with a held list reply. A list-order fence alone leaves an overlap with a memo PATCH possible. |
| D080-R14 | Confirmed three expected baseline failures and three passing controls before applying the app patch. The standalone test diff transferred byte-for-byte. |
| D080-R16 | Both browsers lost the created memo and mobile badge once the held empty replies completed. Both D080 builds preserve them. |
| D080-R17 | Old-first empty replies and late matching populated replies keep the new row and badge in every tree. |
| D080-R18 | Direct Dashboard reproduced the disappearance with one initial read. The candidates retain the memo on that path too. |
| D080-R19 | Captured each synthetic payload at dispatch and asserted real form, DOM and request order. D079’s reduced entry count did not eliminate the stale reply. |

## Workspace dashboard memo refresh

Three agents verified the real row editor and its request sequence,
traced the wire and cache projections, and wrote focused store tests.
Reviewers checked the final diff and replay.

| ID | Disposition |
|---|---|
| D081-R1 | Real dashboard memo editing and visibility refresh reproduced the change back to the previous memo. The candidate records the server acknowledgement for pending list reads. |
| D081-R2 | Applies memo fields to matching rows of an accepted reply. The fixture and tests confirm the incoming TTL, state, count, row membership and parsed return. D080 orders competing GETs before overlays. |
| D081-R3 | Carries the server’s memo, including empty strings and null. A rejected save never records an overlay. Matching continues to use the corresponding identifier or key. |
| D081-R4 | Reset replaces the set of pending reads. The test releases an old acknowledgement after reload of the same synthetic row and during a newer read. Fresh data stays visible. |
| D081-R5 | Records D082 for consecutive PATCH acknowledgements. The D081 fixture uses one save per scenario. |
| D081-R6 | Browser diagnostics confirmed the old pending projection immediately after the baseline save. Both candidates update matching pending and revealed rows in the shared cache. |
| D081-R9 | Verified the original editor event and route body and the caller’s raw acknowledgement return. |
| D081-R10 | Used a wire-shaped server acknowledgement with a different value from the submitted text. Empty and null cases preserve their returned value. |
| D081-R11 | Tracks memo changes in pending reads only and releases each map after settlement. The follow-up test allows a newer GET to apply, then observes the older GET’s own parsed payload without changing the list. |
| D081-R12 | Synced the two projections on save and accepted refresh. A store test moves the saved receipt from pending to revealed and keeps an unrelated row. |
| D081-R13 | Baseline tests and candidate replay cover the pending overlap, omission, future refresh, failure and reset. Two pending reads carrying the previous memo both preserve the acknowledged null. |
| D081-R14 | The projections correspond to the server’s partitions of the same receipt list. The replay checks both on the synthetic rows. |
| D081-R15 | The editor can reopen before the previous save settles. D082 will compare server write order with acknowledgement order. |
| D081-R16 | Both browsers showed `Saved memo` after the PATCH and reverted to `Before memo` after the held stale reply. Both candidate trees keep the saved value. |
| D081-R17 | Releasing the earlier response before editing preserved the new memo on develop and both candidates. |
| D081-R18 | A late matching memo did not change the displayed value in any tree. |
| D081-R19 | Every visibility case sent one passive GET. The returned TTL advanced from 3,600 to 2,400 seconds and the mobile count stayed at 1. |
| D081-R20 | The tests-only baseline exposed three failures and one passing new control. The four delegated tests replayed unchanged. A fifth test verifies the dependence on D080 when a post-save GET settles first. |

## Workspace dashboard memo save order

Three agents traced the edit and producer flow, wrote focused store
tests and reproduced the UI sequence. Reviewers reconciled the final
runtime and test diff.

| ID | Disposition |
|---|---|
| D082-R1 | Actual same-row blur saves enter before the first acknowledgement. The store now dispatches the second after settlement. |
| D082-R2 | The late first acknowledgement rolls back the display while the in-memory backend keeps the second value. A passive GET restores that value on develop. All observed writes belong to the fixture. |
| D082-R3 | Promise tails are keyed by receipt ID. Tests cover parallel work on another ID, exact per-call results and failure propagation. Cleanup checks promise identity. |
| D082-R4 | The D081 cache generation skips old unsent work and keeps old acknowledgements out of the current cache. The dispatched tail stays in place until settlement, and a new same-ID save follows it. |
| D082-R5 | The editor accepts both distinct saves. The queue handles their emitted operations in order. |
| D082-R6 | D084 records the source lead for deliberately restoring the original displayed memo before the preceding save acknowledges. |
| D082-R9 | Source and browser checks verify the existing row event, full route ID and memo body. Explicit blur isolates the pair of distinct edits in the main fixture. |
| D082-R10 | The producer writes and reloads before returning. The queue orders dispatch and uses each response with its originating call. |
| D082-R11 | The held fixture separates synthetic writes from ACK delivery. A truthful visibility GET verifies the backend value and refreshed TTL. |
| D082-R12 | Same-receipt saves wait for settlement on either outcome. The request ordering check and the failed-first test verify both branches. |
| D082-R13 | The focused cases inspect pending adapter requests, independent IDs, per-call success and rejection, and reset behavior. |
| D082-R14 | D085 tracks Enter during input method composition as a separate source lead. |
| D082-R15 | The reset control skips an unsent previous-generation save, leaves the dispatched request in order and applies the new acknowledgement to the current row. |
| D082-R16 | Both browsers on develop display Second then First on reversed reply delivery. Both candidates display the second memo after the queued pair settles. |
| D082-R17 | The settled-first control retains the second memo on all trees. |
| D082-R18 | A single passive control GET returns the synthetic backend’s second memo and TTL 2,400. The count stays at 1. |
| D082-R19 | D083 saved the adjacent Enter diagnostic. Chromium dispatches two identical requests per keypress under the held response, and WebKit and explicit blur dispatch one each. |
| D082-R20 | The tests-only baseline reproduced all three premature-dispatch failures. The frozen tests transferred unchanged and passed in both candidate trees. |
| D082-R21 | Same-ID waiting lasts until settlement. The application client has no configured timeout, and the replay covers ordinary response and rejection paths. |

## Workspace dashboard memo Enter

Three agents checked browser events, the four handler implementations
and focused regression tests. The reviewers reconciled the final
component and test diff.

| ID | Disposition |
|---|---|
| D083-R1 | All four variants bind Enter and blur to the same save handler. The browser reproduces native duplication on the default Console row and the component tests reproduce synchronous re-entry in each variant. |
| D083-R2 | Each handler checks that editing is active and closes it before comparing the draft and emitting. The re-entrant blur exits. |
| D083-R3 | Browser controls verify explicit blur, Escape, unchanged trimmed input and reopening. Each newly opened edit can save once. |
| D083-R4 | The guard uses the existing editor state. Native Chromium still records Enter and removal blur after the patch, with one PATCH. |
| D083-R5 | The changes touch the four shared-pattern handlers. D084 and D085 cover separate editor behavior. |
| D083-R9 | The same close-before-emit guard is applied to Console, Ledger, Timeline and SlotMachine. |
| D083-R10 | The dashboard browser fixture exercises the default Console path. Direct mounts exercise the other three selectable variants. |
| D083-R11 | The synchronous listener-induced blur reproduces the two emits before the change and checks the guard during emission. Existing trim and equality behavior still passes. |
| D083-R12 | All four component cases check one trimmed memo emission. Their controls cover Escape followed by blur, reopening and explicit blur. |
| D083-R13 | Added targeted memo coverage to the existing row suite and replayed the earlier copy and open controls. |
| D083-R14 | D085 retains the input method composition source lead. The browser tests exercise ordinary Enter and the usual Escape. |
| D083-R16 | Chromium with an existing memo sends two identical PATCHes on develop while the first acknowledgement is held. WebKit and both candidates send one. |
| D083-R17 | Explicit blur produces one PATCH and acknowledgement in every tested tree and browser. |
| D083-R18 | Escape sends zero PATCHes, and each subsequent changed edit saves once. |
| D083-R19 | Enter with whitespace trimmed to the original memo sends zero PATCHes. |
| D083-R20 | Starting with an empty memo also sends two PATCHes in Chromium on develop. Both candidates save the nonempty memo with one. |
| D083-R21 | All four tests-only re-entry cases failed on develop and six other tests passed. The exact transferred tests pass on both candidates. |
| D083-R22 | D082 alone queues the duplicate until the first acknowledgement. The combined red replay recorded two acknowledgements after release. With D083 it records one. |

## Workspace dashboard memo restoration

Three agents traced the editor and queue, reproduced the browser
sequence and wrote focused tests. Reviewers checked the transferred
tests and the application diff.

| ID | Disposition |
|---|---|
| D084-R1 | Both browsers suppress the explicit restoration on develop while the first PATCH is pending. Both candidates reopen on the submitted draft and send the ordered restoration. |
| D084-R2 | The editor uses the latest pending value, including empty, and remembers its opening text. It compares against both the opening and current effective memo before saving. |
| D084-R3 | The component controls exercise an acknowledgement while the editor is open. An untouched draft emits zero saves and a draft equal to the newest effective value also emits zero. |
| D084-R4 | A private reactive map publishes the latest pending memo. Tail identity protects a newer queued draft from the first settlement. Reset clears the map and keeps the dispatched tail ordered. |
| D084-R5 | Guest rows use the existing local memo. The editor still closes before emitting, and Escape sends zero PATCHes. |
| D084-R6 | D086 tracks the source lead for a row removed while its input is still active. The D084 replay exercises deliberate commits and Escape. |
| D084-R9 | The browser trace confirms the accepted label before release, the pending seed in the reopened candidate editor, and two ordered PATCHes on restoration. |
| D084-R10 | The store observes each promise settlement, including rejection. The edit hint is independent of a prop change or a row’s mount lifetime. |
| D084-R11 | The API projection exposes only presentation metadata for the editor, including a pending empty string. The accepted memo field continues to follow the server. |
| D084-R12 | Four direct component mounts cover explicit restore, untouched input through acknowledgement and a value that already matches the latest accepted memo. |
| D084-R13 | Focused cases cover queueing, another ID, empty draft projection, failure and reset. The browser checks untouched reopen and Escape. |
| D084-R14 | Updated the mocked receipt store and asserted the API projection changes independently of its accepted memo. The D079 context and tests replay in the combined tree. |
| D084-R15 | D087 tracks focus after keyboard close. D085 already tracks input method composition. |
| D084-R16 | Both pristine engines record real intermediate and restored input events, one PATCH and final First memo. Candidate modes send the restored value after the first acknowledgement and show it after a fresh GET. |
| D084-R17 | Untouched reopen sends one total PATCH while the first save is pending in each tree. |
| D084-R18 | Restoring after the first acknowledgement sends two PATCHes and shows the restored value in each browser. |
| D084-R19 | Editing a restoration then pressing Escape leaves one PATCH and the first saved memo in each browser. |
| D084-R20 | On the prerequisite tree, eight behavioral row cases, one projection case and two proposed API checks fail. All 11 transferred tests pass on each candidate. |
| D084-R21 | The D082 regression fixture now takes an explicit pending-draft expectation for D084 replays. The historical default and PATCH order assertions continue to apply. |

## Workspace memo composition

Three agents reviewed keyboard behavior, wrote focused component tests
and reproduced the event sequence on the dashboard. The reviewers
reconciled the final application and test diff.

| ID | Disposition |
|---|---|
| D085-R1 | All four real variants handle composing Enter and Escape as editor shortcuts on develop. The browser trace distinguishes the bound prior memo from the converted text shown in the input. |
| D085-R2 | Both branches now return early when the event reports composition or key code 229. The guard keeps default handling available. UI Events and MDN describe the two signals in the case report. |
| D085-R3 | Ordinary Enter saves the converted value and ordinary Escape cancels. An outside click still saves by blur after composition. The combined D083 and D084 controls pass. |
| D085-R4 | Tests distinguish the composing flag and false-flag 229. They dispatch DOM events in browser and component fixtures. Operating-system input method behavior was outside scope. |
| D085-R9 | Applied the identical two-signal guard to Console, Ledger, Timeline and SlotMachine. |
| D085-R10 | The focused spec mounts the actual lazy selector into each variant. The browser fixtures exercise the default dashboard row. |
| D085-R11 | The browser changed the visible composing value before the key. Both engines initially sent the pre-conversion text on develop. Both candidates keep the editor focused with zero PATCHes until ordinary save. |
| D085-R12 | Composing Escape keeps the draft and focus with the candidate. The normal Escape control emits zero, and a deliberate Escape after composition also cancels. |
| D085-R13 | The independent 229 check uses a false composing flag. It covers the legacy fallback by itself. |
| D085-R14 | The test dispatches cancelable keyboard events and checks the event is uncanceled, alongside editing and save assertions. |
| D085-R15 | D086 and D087 continue to track row-removal blur and focus after keyboard close. |
| D085-R16 | Composing Enter closes in both browsers on develop. Chromium sends the prior and converted values, while WebKit sends the prior value. Both candidates wait until normal save. |
| D085-R17 | Composing Escape closes in both browsers on develop and sends converted text on Chromium removal blur. Both candidates leave the input open with zero writes at that point. |
| D085-R18 | Ordinary Enter after composition saves converted text. Chromium’s raw duplicate is covered by D083, and the combined replay emits once. |
| D085-R19 | False-flag 229 Enter closes the baseline editor. The two candidates keep it open until the ordinary commit. |
| D085-R20 | False-flag 229 Escape closes the baseline editor with zero writes. The candidates preserve the editor and ordinary Escape still cancels. |
| D085-R21 | Plain Escape emits zero PATCHes in both engines and all trees. |
| D085-R22 | Explicit blur after composition saves the converted text once in every tree. |
| D085-R23 | The exact tests-only run failed all 12 new variant cases on develop. The two existing tests passed. The transferred tests pass in both candidate trees. |

## Workspace memo row removal

Three agents traced removal and forwarding, wrote a focused component
regression and recorded native browser events and requests. Reviewers
reconciled the final wrapper and test diff.

| ID | Disposition |
|---|---|
| D086-R1 | A valid passive reply removes a keyed receipt or the populated list. Both paths send the draft through the real callback to the fixture PATCH in Chromium on develop. |
| D086-R2 | The shared wrapper sets its flag before descendant DOM removal. Chromium still delivers the native blur with the candidate and sends zero PATCHes. |
| D086-R3 | The flag tracks wrapper teardown. Deliberate outside blur still forwards one save, Escape forwards zero, and a retained row keeps its focused draft. |
| D086-R4 | The browser checks targeted and full removal, including valid response and actual requests. WebKit emits zero removal PATCHes and passes the deliberate controls. |
| D086-R9 | Actual passive refresh drives the stationary dashboard. The targeted removal case leaves a second row with the new TTL and count. |
| D086-R10 | Route layout and scope behavior were traced in source. The browser case starts removal from a passive receipt-list response while focus remains on the editor. |
| D086-R11 | Focus and draft are recorded before the refresh. Separate cases exercise retaining the keyed row, deliberate outside blur and Escape. |
| D086-R12 | The shared row’s before-unmount hook covers every routed variant. Trust, connectivity and null related target also occur on deliberate blur in Chromium, so the flag follows the lifecycle. |
| D086-R13 | The attached unit fixture synthesizes one synchronous blur inside its scoped DOM removal and counts the outgoing callback. Live blur provides the accompanying control. |
| D086-R14 | Source inspection shows guest status refresh updates the existing list. The measured omission comes from the authenticated list path. |
| D086-R15 | D087 remains queued for focus after an ordinary keyboard close. D083 and D085 browser controls pass with the wrapper change. |
| D086-R16 | Chromium removes the focused keyed row and sends one unsaved PATCH on develop. Both candidates preserve the second row and send zero. |
| D086-R17 | The full-list removal also sends one on Chromium develop and zero on both candidates. The list reaches the empty state. |
| D086-R18 | A valid reply retaining the edited ID preserves its connected, focused input and draft and emits zero PATCHes. |
| D086-R19 | The deliberate outside-click blur sends exactly one PATCH on all trees in both engines. |
| D086-R20 | Escape closes the editor and sends zero PATCHes in both engines. |
| D086-R21 | The exact transferred unit suite reproduced one callback failure and passed 13 controls on develop. Both candidate trees pass the removal test and live blur control. |

## Workspace memo keyboard focus

Three agents independently reviewed the focus lifecycle, built the
attached-row regression and replayed the native dashboard. Reviewers
checked the final application and test diff, including the Enter
default-action adjustment discovered during browser replay.

| ID | Disposition |
|---|---|
| D087-R1 | Confirmed on the real dashboard and all four attached variants. Enter and Escape leave focus on the body on develop. |
| D087-R2 | Fixed in both patches. Close synchronously, then restore focus to the connected replacement button when the editor had focus and its document now focuses the body. An unmounted row supplies no connected button. |
| D087-R3 | Verified that IME exits first and blur still follows the existing save handler. Native Tab and Shift+Tab and the synchronous outside-focus controls pass. |
| D087-R4 | The attached regressions assert the exact replacement button. The native unchanged-Enter case makes no PATCH. The combined tree keeps the existing D083 duplicate-save coverage. |
| D087-R9 | Inspected all four variants. Each focuses the input on open and reintroduces the memo button when closed. Each now uses the same restoration condition. |
| D087-R10 | Chromium and WebKit exercise the actual dashboard console row. The next native Tab advances to Copy once the button regains focus. |
| D087-R11 | Only keyboard close can schedule restoration. The input must have been active and the document must have fallen back to the body. |
| D087-R12 | The browser asserts focus, Tab destination, PATCH counts and response settlement. The attached tests add deliberate outside and listener-directed focus. |
| D087-R13 | The frozen suite mounts all four lazy variants in an attached host. Enter, Escape, ordinary blur and synchronous listener focus are tested in each. |
| D087-R14 | The domain homepage selector already uses nextTick for keyboard focus restoration. The memo editor has its own replacement trigger and restores it in the first render after closing. |
| D087-R15 | Escape, deliberate blur and composition retain their existing defaults. Native findings superseded the preliminary assumption about ordinary Enter. The candidate cancels only the Enter default after the IME guard. |
| D087-R16 | Changed Enter falls to the body on develop and next Tab reselects the memo. Both candidates restore the trigger and advance to Copy. Combined sends exactly one save per browser. |
| D087-R17 | Escape from a changed memo restores the trigger and discards the draft in both browsers. Every tree sends zero PATCHes. |
| D087-R18 | Unchanged Enter follows the keyboard focus path and sends zero PATCHes in every tree. |
| D087-R19 | Tab directly from the draft focuses Copy, saves once and retains focus after acknowledgement. |
| D087-R20 | Shift+Tab directly from the draft focuses Encrypted, saves once and retains focus after acknowledgement. |
| D087-R21 | The attached suite failed eight focus checks on the D085-only tree and passed eight deliberate-focus controls. Both final trees pass all 16. |
| D087-R22 | Both browsers reopened the editor after the initial restoration patch. A trace recorded the trusted keydown, focus on the replacement button and trusted click. Enter-only cancellation suppressed the click in both engines. The D085 test separately checks ordinary versus composing keys. |
| D087-R23 | A global modified-Enter listener also exists on the dashboard creation form. D088 records the possible interaction with the editor for native verification. |

## Workspace memo and creation shortcut

Three agents traced the two listeners and their callers, recorded
native browser actions and replaced the simulated shortcut tests
with real key and form events. The adversarial reviewer reconciled
the final runtime and regression changes.

| ID | Disposition |
|---|---|
| D088-R1 | Confirmed that the memo and window shortcut both acted on modified Enter. The prior combined tree still submitted after D087 canceled the event. |
| D088-R2 | The actual workspace sibling components produced a memo PATCH and synthetic conceal POST. A valid mocked response reached the real creation success callback and cleared the separate draft. |
| D088-R3 | WorkspaceSecretForm and SecretForm are the two enabled application callers. Both display the shortcut within the form. Browser validation covered the workspace caller, and the canonical homepage sibling path was traced in source. |
| D088-R4 | The shared button now handles the bubbling keydown with the originating event's default, composition, modifier and eligibility state. It keeps the native button click path. |
| D088-R5 | The shortcut still listens on window. No new form-focus or input-type filter was added. The creation textarea and focused submit-button controls passed. |
| D088-R6 | Accepted shortcuts cancel native activation. Repeats are canceled and skipped for the programmatic click. Registration and removal use the same callback and window. |
| D088-R7 | Both modifiers, disabled creation, ordinary Enter, focused submit and workspace textarea passed in both engines. Component tests also cover modern IME, legacy 229, feature opt-out and direct click. The repeat assertion was corrected and verified in the final diff. |
| D088-R8 | Reversed order of Control after Enter is held no longer results in a shortcut. A real key-event component test records this behavior. |
| D088-R9 | The dashboard mounts the creation form beside the memo table. The form's actual submit handler chooses conceal or generate based on its selected action. The reproduced case selected conceal. |
| D088-R10 | The installed VueUse implementation defaults to the window and tracks key state without observing default prevention. The shared listener now preserves the event itself. |
| D088-R11 | The old shortcut logic tests duplicated boolean expressions. The replacement dispatches actual bubbling events to an attached form and checks the SubmitEvent submitter. |
| D088-R12 | Every native case uses synthetic content. The enabled creation draft provides the conflicting action and the disabled control isolates the memo save. |
| D088-R13 | The regression uses modifier-down and Enter-down sequences, including reverse order and repeated Enter on a focused submit button. It releases both keys. |
| D088-R14 | The final implementation kept the window scope instead of narrowing the shortcut to a form. It gates on event ownership and preserves the existing disabled action and feature opt-out behavior. |
| D088-R15 | The public and workspace forms share the button. The exact neutral/global scope beyond the measured textarea and button behavior was traced in source. |
| D088-R16 | Control+Enter from the memo triggered a conceal POST on develop in both engines. Both candidates kept the memo save and creation draft with zero POSTs. |
| D088-R17 | Meta+Enter from the memo produced the same baseline conflict and candidate outcome. |
| D088-R18 | Control+Enter in the creation textarea still dispatches one submit and one mocked conceal POST without a memo PATCH. |
| D088-R19 | Meta+Enter in the creation textarea has the same intended result. |
| D088-R20 | Control+Enter on the focused Create Link button produces one actual submit event and one mocked POST on every tested tree. |
| D088-R21 | Meta+Enter on the focused Create Link button produces one actual submit event and one mocked POST on every tested tree. |
| D088-R22 | Control+Enter with the creation button disabled saves only the changed memo. Every tree sends zero creation POSTs. |
| D088-R23 | Meta+Enter with the creation button disabled gives the same control outcome. |
| D088-R24 | Ordinary memo Enter saves the memo and makes no creation request. D083 separately accounts for duplicate PATCHes outside the combined tree. |
| D088-R25 | Ordinary Enter in the creation textarea inserts a newline and sends neither endpoint a request. |
| D088-R26 | The exact transferred tests report eight failures and 39 passes with pristine application code. All 47 pass on each final candidate. |
| D088-R27 | Both forms can hide a nonempty draft by switching to Generate, which changes the disabled prop. Success handlers clear text. D089 queues native verification with an empty-draft and mode-switch control. |

## Generate submission with a draft

Three agents traced the eligibility and submit paths, exercised both
real forms in Chromium and WebKit, and added an attached component
regression. The adversarial review reconciled the final diff.

| ID | Disposition |
|---|---|
| D089-R1 | Both forms made the Generate disabled prop depend on the selected mode. Binding the existing trimmed draft state keeps the guard active after selection. |
| D089-R2 | Native baseline replay confirmed that success clears the hidden draft in both forms. Workspace navigates to a fixture receipt, and the canonical Stay control clears in place. |
| D089-R3 | ADR-046 addresses page unload. The proposed mode behavior follows the existing shared button's documented code intent and the earlier canonical binding. Mode selection remains reversible. |
| D089-R4 | The Generate menu item remains selectable. The primary submit button becomes disabled while a nonblank draft exists. Switching back returns the original text. |
| D089-R5 | Both form handlers honor the same live draft predicate. The mounted fixture dispatches a direct submit and confirms it never invokes Generate. |
| D089-R6 | Empty and whitespace-only Generate remain eligible in real browser and attached tests. Both existing success paths still run in the corresponding controls. |
| D089-R7 | Reviewed both actual forms, native menu interaction, the direct submit blocker and the observed request and draft state. Both browser engines passed. |
| D089-R8 | Source suggests a separate duplicate-submission race while the primary action is pending. D090 records a held-response replay. The wider Generate payload contract remains outside this fix. |
| D089-R9 | Verified that both parent props switched off the guard on entering Generate. The shared primary action already accepts the guard on both branches. |
| D089-R10 | Each baseline fixture received the exact synthetic draft in the Generate JSON. These are mocked client observations. |
| D089-R11 | The initial native menu-disable suggestion was superseded by evidence of reversible selection and historical separation of menu and primary eligibility. The candidate guards submission. |
| D089-R12 | The regression mounts the real parent forms, textarea and SplitButton. The same draft makes the Generate primary button disabled and blocks a directly dispatched form submit. |
| D089-R13 | Both forms can submit Generate after clearing the field to empty or whitespace. The existing withGenerate availability remains at the shared option. |
| D089-R14 | The final regression uses the two actual parents with a scoped submit mock, covering the parent binding and handler rather than a simulated predicate. |
| D089-R15 | Native mode selection can remove the focused option and leave focus on the body. D091 tracks this distinct keyboard continuation behavior. |
| D089-R16 | The workspace baseline sends the hidden draft to the mocked authenticated Generate endpoint and clears it. The candidate sends no request for that action. |
| D089-R17 | The canonical baseline sends the hidden draft to the mocked guest Generate endpoint and clears it. The candidate sends no request for that action. |
| D089-R18 | Selection followed by switching back, without submitting, preserves the exact text and sends no request on both trees. |
| D089-R19 | Keyboard selection remains possible. A keyboard Generate attempt with a draft sends zero requests in the candidate. |
| D089-R20 | Empty Generate succeeds once in both engines with either form on both trees. |
| D089-R21 | Whitespace-only Generate succeeds once in both engines with either form on both trees. |
| D089-R22 | Browser success focus and navigation differ by form and interaction. D089 preserves existing routes and records separate focus evidence for D091. |
| D089-R23 | The exact mounted fixture distinguished two failing draft-submit cases and four passing controls on develop. All six pass with the candidate. The publishable diff contains the two form edits and the mounted regression. |

## Creation submission lifecycle

Three agents traced the shared creation callback, built a held-response
browser replay for both forms, and wrote mounted and composable
regressions. The adversarial reviewer reconciled the final diff.

| ID | Disposition |
|---|---|
| D090-R1 | Confirmed on both real forms and modes that an enabled control admits another request during the first operation. The native replay and tests cover the duplicate and early busy reset. |
| D090-R2 | The per-instance guard is at the submit entry, before the wrapper can set loading, validate or send. No global lock was introduced. |
| D090-R3 | The existing wrapper releases busy for success and failure after its awaited operation. Tests hold the success callback and exercise an ordinary rejection and retry. |
| D090-R4 | A default-off pending prop disables both native controls. The pending transition closes an open menu. The mounted test and browser control verify deliberate reopening after settlement. |
| D090-R5 | Verified the Workspace Generate mode-switch baseline and its corrected receipt behavior. Locking the mode controls preserves the original action through the existing callback in normal UI use. |
| D090-R6 | The current callback starts router navigation without awaiting it. The lock is scoped to the request and callback. D092 tracks a deliberately delayed follow-on navigation. |
| D090-R7 | Both real forms and both modes pass pointer, shortcut, error and retry probes. Composable tests also exercise a direct submit attempt and a held callback. |
| D090-R8 | The guard is per form instance. A test verifies two separate instances can submit independently. |
| D090-R9 | Both callers now pass their existing busy state to the split button. The D089 draft eligibility behavior is independent and passes in combination. |
| D090-R10 | Source and exact unit tests show that the real wrapper sets loading synchronously and retains it across the awaited success callback. |
| D090-R11 | The generic async wrapper remains shared by callers whose operations can overlap. The guard belongs to secret creation. |
| D090-R12 | The same-instance held-request tests exercise both modes, same-tick activation, one API call and absence of additional validation or notification. |
| D090-R13 | Both modes accept a deliberate retry after a rejected request. A held callback keeps the guard active after the response. |
| D090-R14 | Actual buttons, shortcut dispatch, busy state, receipt results and retry are measured before and after releasing the mocked response. Native disabled controls are checked on the candidate. |
| D090-R15 | The previously speculative mode-switch effect was confirmed on Workspace Generate in both engines and addressed by the pending mode lock. |
| D090-R16 | Repeated conceal click produces a second submit and POST on develop in both actual forms. The candidate produces one of each. |
| D090-R17 | A second Control+Enter during held conceal produces a second submit and POST on develop. The candidate produces one of each. |
| D090-R18 | Repeated Generate click produces two submits and POSTs on develop and one on the candidate. |
| D090-R19 | Repeated Generate shortcut produces two submits and POSTs on develop and one on the candidate. |
| D090-R20 | Develop clears busy after the first of two responses while the second is still held on same-page flows. The candidate continues to report busy until its only operation settles. |
| D090-R21 | Both responses produce fixture receipts on develop. Workspace Generate visits two fixture receipt destinations. The candidate completes the single expected flow. |
| D090-R22 | Rejecting a synthetic creation preserves the conceal draft and shows the error. One deliberate retry produces one successful result. |
| D090-R23 | Changing to Create Link during Workspace Generate makes develop stay in place. Both candidate engines preserve the Generate receipt route. |
| D090-R24 | A shortcut started with the menu open leaves it open on develop. The candidate closes it, disables the toggle and allows reopening after settlement. |
| D090-R25 | The exact tests-only run on develop had five failed assertions and 98 passing tests, plus two expected failures and one skip. The complete candidate selection passes. |

## Creation mode keyboard focus

Three agents traced the native options, recorded both engines on
actual forms, and added an attached regression. The independent
review verified the real toggle type and the pending-submit boundary.

| ID | Disposition |
|---|---|
| D091-R1 | The focused native option is removed when shared action selection closes the menu. Both parent forms update the action without setting focus. |
| D091-R2 | Trusted Enter and Space selection moves focus to the body on develop across both browsers. The candidate returns focus to the toggle. |
| D091-R3 | The handler uses the existing native click and snapshots whether its keyboard-style activation owned focus. It restores to the same enabled and connected toggle after rendering if the document fell back to its body. |
| D091-R4 | Pointer, different-option, and parent-directed outside focus controls pass. The candidate reacts to option selection only. |
| D091-R5 | Escape leaves the menu open on develop and in the candidate. D093 records that behavior for the keyboard coverage already tracked by #3650. |
| D091-R6 | Both action labels and ordinary Tab order remain available. Choosing a mode does not submit a form. The D090 busy close and disabled toggle still pass in the combination. |
| D091-R7 | The project policy sets the WCAG 2.1 AA target. APG focus persistence informs the local choice of toggle as the destination. |
| D091-R8 | The trigger advertises a popup while its action options are native buttons in a plain container. D094 tracks evaluating the announced role and keyboard contract separately. |
| D091-R9 | Both option buttons use the same native click handler. The source and replay trace removal of the selected option when it owned focus. |
| D091-R10 | Earlier tests covered mounting, open state and action emission. The new attached tests add active-element checks. |
| D091-R11 | Attached tests use bubbling click detail 0 with the option actually focused. Real Chromium and WebKit confirm Enter and Space activate that path. |
| D091-R12 | The stable destination is the toggle. The main action can be disabled by empty Create or nonblank Generate draft conditions. |
| D091-R13 | The tests and browser matrix cover both mode directions, pointer selection, outside focus and the branded Create-only configuration. |
| D091-R14 | D090's pending watcher still closes the open menu and disables the toggle. D091 does not run a broad close watcher, and skips a disabled toggle. |
| D091-R15 | Detail 0 is treated as keyboard-style activation on the actually focused option. The replay logs trusted native activation and distinguishes pointer detail 1. |
| D091-R16 | Enter selects Generate and moves focus to the body on develop. The candidate restores Show more actions before the next native Tab. |
| D091-R17 | Space selects Generate with the same baseline loss and candidate restoration. |
| D091-R18 | Enter selects Create Link with the same baseline loss and candidate restoration. |
| D091-R19 | Space selects Create Link with the same baseline loss and candidate restoration. |
| D091-R20 | Clicking the outside textarea closes the menu and keeps textarea focus on both trees. |
| D091-R21 | Pointer selection still uses the existing focus behavior and does not move focus to the toggle. |
| D091-R22 | Escape keeps the current option focused. The toggle can subsequently be reached and used with the keyboard. |
| D091-R23 | Native Tab can continue outside the action group. The workspace and canonical next target is Stay on page on both trees. |
| D091-R24 | The branded form exposes Create Link only. Its focused selection restores the toggle and preserves the next native Tab target in each engine. |
| D091-R25 | Three tests-only focus assertions failed on develop with 43 passes. The candidate passes and the native toggle ref type supports the enabled check in both TypeScript projects. |

## Workspace receipt navigation

[D092](D092.md) compares develop, D090 alone and the final signed
candidate. The adversarial reviewer rechecked the two-file production
and test diff. The browser replay separately checks actual route
unmount and recovery from Recent Secrets.

| ID | Disposition |
|---|---|
| D092-R1 | The Workspace success callback previously returned while the guard was pending. The candidate awaits the push so D090's submission guard stays active. |
| D092-R2 | The accepted navigation matrix selects the Workspace Generate receipt even when Stay is enabled. The candidate preserves that branch and leaves router guard behavior in effect. |
| D092-R3 | Resolved success or refusal releases busy naturally. A rejected push stays on the router error path and does not produce a creation failure for an accepted response. |
| D092-R4 | Receipt insertion, reset and the created event still precede navigation. The actual Recent Secrets row remains accessible after a refused transition and opens the same receipt with one POST. |
| D092-R5 | The existing Recent Secrets link provides verified recovery after a guard refusal. |
| D092-R6 | The existing Workspace receipt branch waits for both applicable creation actions. Workspace Create Link in Stay and canonical Stay settle without waiting for navigation. |
| D092-R7 | The mounted regression covers a held guard, refusal, thrown guard with no creation notice, and a deliberate retry following API failure. |
| D092-R8 | The candidate covers the pending navigation of this form. The browser separately observed the former form disconnect after a successful transition. |
| D092-R9 | On D090 alone, the form stays busy during HTTP and clears after acknowledgement while the guard remains held. Canonical non-Stay is tracked as D095. |
| D092-R10 | The form's routing branch still follows the accepted navigation matrix in the case report. The two Stay controls pass. |
| D092-R11 | The shared composable already awaits the complete callback. The candidate changes the Workspace call site and preserves the order of accepted creation effects. |
| D092-R12 | The actual form, production concealer and real memory router prove busy state and request counts through a held guard. |
| D092-R13 | The new regression gates every receipt transition before settling the test. API failure produces no created event and permits one later deliberate attempt. Canonical Stay passes in the browser. |
| D092-R14 | In the real-router abort test the current route stays on Workspace, busy clears, and exactly one receipt was accepted. The native replay opens it through its real row. |
| D092-R15 | The app router's preexisting route-load handler owns diagnostics. The thrown-guard test verifies that the router sees the error and the creation form shows no error notice. |
| D092-R16 | A second physical click sent another POST on develop and D090 alone. The candidate disables the primary while the route is pending. |
| D092-R17 | Control+Enter sent another POST on both baseline trees. The candidate sends no additional submit event or POST. |
| D092-R18 | Both baseline receipt rows rendered and the second route superseded the first. The candidate retains one receipt and reaches its route. |
| D092-R19 | Ordinary Workspace Generate reaches the first receipt with one POST on all three trees. |
| D092-R20 | Canonical Stay accepts a subsequent deliberate creation after the first settles on all three trees. |
| D092-R21 | A refused transition leaves the accepted Workspace receipt in Recent Secrets and clears busy. Opening its link goes to the same receipt with one total POST on all three trees. |

## Creation menu Escape dismissal

[D093](D093.md) compares the unmodified develop checkout and the final
signed candidate. The reviewer checked the exact two-file diff against
the source and the keyboard contract exercised by the tests.

| ID | Disposition |
|---|---|
| D093-R1 | The existing keyboard path never closed the action menu on Escape. Chromium and WebKit both reproduced the open state and unchanged focused control. |
| D093-R2 | The keyboard acceptance criteria in #3650 explicitly mention Escape. This case covers its creation dropdown behavior and references the broader issue. |
| D093-R3 | The !5109 diff restores focus after action selection. D093 closes through its own Escape handler. |
| D093-R4 | A local handler acts only for an open menu and an unclaimed, non-composing key. It cancels and stops that event before ancestor handlers can also react. |
| D093-R5 | Focus moves from a focused option to the toggle before the node is removed. The browser records unchanged focus on the toggle, primary or outside textarea for their respective gestures. |
| D093-R6 | The patch adds the Escape path to the group. The tests preserve existing selection, outside dismissal and shortcut behavior. |
| D093-R7 | The attached spec covers three internal key origins, outside focus and click, closed state, composition and pre-consumed events. |
| D093-R8 | The APG disclosure example informs focus behavior. D094 tracks the popup announcement and semantics. |
| D093-R11 | Escape is its own dismissal path. The original test suite and !5109 selection patch did not cover it. |
| D093-R12 | Attached tests assert menu removal, collapsed ARIA state, focus, event ownership, selected action and no submit. The native replay verifies actual route forms. |
| D093-R13 | Closed Escape and Escape outside the split button reach enclosing handlers and keep focus. Outside pointer dismissal remains available. |
| D093-R14 | The spec covers the composing flag, legacy key code 229 and a key already canceled by another handler. All leave the current popup and focus intact. |
| D093-R15 | The popup uses conditional rendering without a Vue leave transition. The candidate restores option focus synchronously and the spec observes collapse after the next Vue tick. |
| D093-R16 | Escape on the open toggle dismisses and focuses the same control on the candidate. |
| D093-R17 | Escape on the focused Create Link option dismisses and returns focus to Show more actions before removal. |
| D093-R18 | Escape on the focused Generate option follows the same dismissal and focus path. |
| D093-R19 | A focused Generate primary stays focused when the popup dismisses, with the Generate action still selected. |
| D093-R20 | Escape at the focused outside textarea keeps the menu open and reaches its own event path. |
| D093-R21 | The first Escape closes the popup and is consumed. The repeated gesture after closure is available to surrounding handlers. |
| D093-R22 | The already-closed toggle stays closed and leaves Escape unconsumed. |
| D093-R23 | An outside pointer click closes the popup and keeps focus on the textarea. |
| D093-R24 | The real branded Create-only flow also preserves selection and dismisses from its focused option. All browser checks produce zero submits and POSTs. |

## Creation action disclosure semantics

[D094](D094.md) compares develop and the signed candidate. The
independent reviewer reconciled the exact production and test diff.

| ID | Disposition |
|---|---|
| D094-R1 | WAI-ARIA 1.2 maps `aria-haspopup="true"` to `menu`. The open SplitButton panel is a plain container of native buttons, so the candidate removes the menu hint. |
| D094-R2 | The existing rendering and Tab behavior match the APG disclosure pattern. The toggle exposes an expanded state and a valid open-target relationship. |
| D094-R3 | The older audit documents the conditional controls reference. The mounted test verifies its presence only when the panel is rendered. |
| D094-R4 | The supported Workspace, canonical and branded paths each expose one controlled panel in the native replay. The source trace found mutually exclusive production mounts. |
| D094-R5 | The !5109 and !5112 diffs cover selection focus and Escape. The accessibility metadata change applies directly to develop. |
| D094-R6 | The one-line app edit removes the type mismatch. The replacement unit cases check the actual control for one and two available actions. |
| D094-R7 | Chromium verifies the accessibility protocol property directly. The WebKit evidence comes from DOM attributes, Playwright ARIA snapshots and native key input. |
| D094-R8 | The standalone native checks exercise disclosure traversal. The combined replay checks the neighboring keyboard behavior on the same component. |
| D094-R11 | Existing native options conflict with the old menu metadata. Both action counts reproduced the mismatch with the same tests on develop. |
| D094-R12 | The disclosure state and panel reference continue to describe the native button interaction. The WAI-ARIA and APG sources are recorded in the case. |
| D094-R13 | The old positive haspopup assertion is replaced by tests that exercise collapsed and expanded state and follow the actual controls reference to native choices. |
| D094-R14 | All four existing axe cases passed on develop and the candidate. The new regression covers a role mismatch that the axe cases allowed. |
| D094-R15 | The test checks native button type and absence of menu semantics. The reported observation is renderer output and keyboard behavior. |
| D094-R16 | Chromium exposes `hasPopup: menu` on the collapsed toggle on develop. The candidate leaves out that property. |
| D094-R17 | The open trigger continues to expose expanded state and its linked panel. The candidate removes the menu property in the open state as well. |
| D094-R18 | Create Link and Generate are accessible buttons with native Tab order. Each surface reached its expected next page control. |
| D094-R19 | The branded Create-only surface exposes one native option and the same disclosure behavior. |
| D094-R20 | Real LanguageToggle still exposes a menu and menuitems. Synthetic supported locales supplied items for this control in both engines. |
| D094-R21 | The WebKit snapshot distinguishes buttons and menuitems. Chromium supplies the raw `hasPopup` comparison. |

## Canonical receipt navigation

[D095](D095.md) compares unchanged develop, the exact D090 head and
the final candidate. The independent reviewer checked both files
and the router ownership boundary. Native replay checks the real
canonical and branded surfaces.

| ID | Disposition |
|---|---|
| D095-R1 | The canonical change relies on the guard and disabled controls in !5108. The Workspace-only !5111 is a sibling with separate app and test paths. |
| D095-R2 | The form records and emits the accepted receipt before navigation. Awaiting the route lets the existing shared callback timing cover the complete transition. |
| D095-R3 | Generate remains eligible after a draft reset when busy is released early. The replay separates an empty Create Link attempt from creation of a fresh, different draft. |
| D095-R4 | The native canonical guest replay recovers the accepted receipt through its real Recent Secrets link. Branded Create Link is verified through its own receipt transition. |
| D095-R5 | The accepted route matrix chooses receipt navigation when Stay is off and stays in place when it is on. The candidate uses the same branch condition. |
| D095-R6 | A refused route resolves and releases busy. A thrown guard reaches the router's error path and the accepted creation stays intact. |
| D095-R7 | The real-form spec covers guard acceptance, refusal and throw, Stay, API error retry, and ordinary Create Link. Native replay checks route replacement and unmount. |
| D095-R8 | The observed boundary is navigation settlement while a single form instance remains mounted. Receipt content loading and concurrent tabs are outside this measurement. |
| D095-R11 | On D090 alone, the guard covers HTTP and then releases before the detached route promise settles. The new await extends that same guard. |
| D095-R12 | The canonical homepage passes the stored Stay preference. Branded and smaller dashboard callers use the same navigating form branch. The focused selection includes the dashboard variants. |
| D095-R13 | The attached spec mounts the real form, concealer and memory router against an injected synthetic POST. It verifies actual busy and disabled state. |
| D095-R14 | On D090 alone, both held cases observed two POSTs after attempted direct re-entry. They each observe one on the candidate. |
| D095-R15 | The frozen D090-only spec surfaced a real unhandled guard rejection. The candidate still observes the router error, preserves one accepted receipt, and shows no creation error notice. |
| D095-R16 | A physical click after the acknowledged Generate sent a second POST on develop and D090 alone. The candidate holds the native control disabled. |
| D095-R17 | Control+Enter also started a second request on both baselines. The candidate keeps one submit and one POST. |
| D095-R18 | An empty Create Link attempt after reset sent zero additional requests on all three versions. |
| D095-R19 | The baseline accepted a new, distinct Create Link draft while the earlier receipt route was pending. The candidate textarea stays disabled through that interval. |
| D095-R20 | Ordinary Generate reaches its first receipt on all three trees. |
| D095-R21 | Canonical Stay accepts a deliberate subsequent Generate after the first settles and keeps the route in place. |
| D095-R22 | A refused transition releases busy. Choosing the real canonical recent row opens the accepted receipt with one total POST. |
| D095-R23 | Branded Create Link waits for its own receipt route to settle. It reaches that route on guard release. |

## Receipt lock label visibility

[D075](D075.md) records the unchanged develop baseline, the receipt
tooltip candidate and the combination with !5088.

| ID | Disposition |
|---|---|
| D075-R1 | First-row labels extended above the card clip. Long labels could also extend left of the card. The pending and revealed buckets both reproduced these effects. |
| D075-R2 | Temporarily clearing only the card clip restored first-row text on desktop. Later short-label rows stayed visible on unchanged develop. |
| D075-R3 | The candidate aligns the bubble to the header and wraps text within its width. All 48 focused labels were visible in both verified candidates. |
| D075-R4 | A below-only version let the mobile bar cover the label in both browsers. The final version flips above when needed and returns below after scrolling. |
| D075-R5 | The wrapped Russian row lost the pointer path in WebKit on the first combined candidate. Keeping the hover area across the header resolved it in both candidate trees. |
| D075-R6 | Escape dismisses the bubble opened by focus or hover. Its focused badge and label remain available. The component tests also cover composition-marked Escape. |
| D075-R7 | Exact !5088 changes wrapping and region labels. The combined replay preserved its wrapped header and the tooltip mouseleave handler. The standalone change targets develop. |
| D075-R8 | The probe checks rendered bounds and hit points on synthetic workspace receipts. It leaves the earlier page-width issue and other presentation variants to their respective cases. |

## Recent Secrets live markup

[D078](D078.md) compares the current develop baseline and candidate
on the canonical home and Workspace creation routes.

| ID | Disposition |
|---|---|
| D078-R1 | The inner wrapper declared a region without a name inside the named Receipts landmark. The candidate removes that explicit role. |
| D078-R2 | Browser controls checked the real heading and the relationship that names the outer section. The named region and receipt links remain in the snapshots. |
| D078-R3 | Playwright showed an unnamed entry on develop. Chromium's protocol already mapped that node to generic. Both versions expose the polite property. |
| D078-R4 | Canonical Create Link and Dismiss update the same live wrapper through the empty and populated states. |
| D078-R5 | Workspace creation adds a row alongside the seeded receipt in the same wrapper. Both routes passed in Chromium and WebKit. |
| D078-R6 | The tests-only comparison failed on the old explicit role. The candidate passed 76 focused tests, including the wrapper identity check. |
| D078-R7 | The replay measures markup, browser accessibility properties and DOM updates. Screen-reader speech remains a separate manual check. |

## Short workspace privacy sheet

[D073](D073.md) compares the actual workspace dashboard sheet on
develop and the viewport-capped candidate.

| ID | Disposition |
|---|---|
| D073-R1 | The bottom-aligned 428 px panel opened at y=−108 in the 568 × 320 viewport. The title was entirely above the viewport and the panel could not scroll. |
| D073-R2 | At 480 × 250 the lifetime label was above the viewport and the initially focused TTL field was mostly clipped. The 390 × 800 control fit on develop. |
| D073-R3 | A dynamic viewport height cap and internal scrolling keep the title and first field on-screen at both short heights. |
| D073-R4 | Wheel input moved the panel while the page stayed fixed. Keyboard traversal reached the Done button after expanded validation content in both engines. |
| D073-R5 | The tall control retained its dimensions. Done and Escape closed the panel and reopening preserved the synthetic field values. |
| D073-R6 | Both engines missed restoring focus to Privacy Options after both close paths, on develop and on the candidate. D096 tracks the distinct focus behavior. |
| D073-R7 | The Playwright measurement targets the rendered panel and waits for the slide to settle. The zero-height portal wrapper is a fixture concern. |
| D073-R8 | Production frontend builds, the app type check, lint and 60 focused tests passed. The local geometry replay covers the browser behavior. |

## Workspace privacy sheet focus

[D096](D096.md) uses the actual workspace privacy controls. The original
reviewer inspected the implementation again after the baseline and
candidate browser checks.

| ID | Disposition |
|---|---|
| D096-R1 | The bar owns the opener, so it retains the native button ref and handles restoration. |
| D096-R2 | Done, Escape and the backdrop use the same close path. The sheet emits after leave without intercepting normal dismissal. All 20 focused candidate checks passed. |
| D096-R3 | Vue removes the focus trap after the transition emits. The handler waits for the DOM update, then checks open state, connection and disabled state. The wide resize control passed in all eight configurations. |
| D096-R4 | The fallback acts when focus has fallen to the body and keeps a non-body active element. Normal and reduced motion both passed. The guard does not manufacture an outside focus target. |
| D096-R5 | The modal focus expectation comes from the W3C APG. The patch targets the existing opener and skips it after the desktop breakpoint removes it. The native comparison dialog restored focus in all eight configurations. |
| D096-R6 | The app's Need Help comparison also lost focus after Escape. D097 records a check through its actual caller, with the native modal as a positive control. |

## Need Help keyboard focus

The [D097 replay](D097.md) exercised the real canonical confirmation and
unavailable-secret callers. The original reviewer checked the final diff.

| ID | Disposition |
|---|---|
| D097-R1 | Both caller views mounted the shared Help UI and produced one real opener. D098 queues the separate question of caller-supplied trigger markup and attributes. |
| D097-R2 | Escape and both Close buttons failed in all 24 baseline keyboard checks. The root `after-leave` event and Vue DOM update cover all three paths in the candidate. |
| D097-R3 | The connected, enabled opener is used when focus has fallen to the body. Backdrop and native-dialog controls passed, and navigation away during dismissal removed the old opener without error. |
| D097-R4 | Both views kept initial focus on the header Close button. The next Tab reached the same target as before opening for each supplied viewport, browser and caller. The focused unit tests cover caller behavior, and the browser replay verifies focus. |
| D097-R5 | Ordinary and reduced-motion media preferences passed with the current transition styles. The result covers those media settings with the existing animations. |

## Footer language placement

[D074](D074.md) measured both edges, label visibility and hit targets
in the real footer adapters. The original reviewer checked the final
shared-component diff.

| ID | Disposition |
|---|---|
| D074-R1 | The 224 px right-aligned panel crossed the left edge in 26 baseline observations. The candidate clamps the start to an 8 px inset. |
| D074-R2 | Regions and Contact shift the trigger. Measuring its unshifted edge prevents feedback from the last panel offset. The width cap and right clamp kept both edges inside in all 140 observations. |
| D074-R3 | Resize, resize-back and live Contact reflow passed in both engines with the same open panel. The watcher stops the frame callback when the conditional panel closes or unmounts. |
| D074-R4 | Right alignment stayed at 768 and 1100 px. Noncompact, tab, Escape, outside-click and i18n-disabled controls passed. The checks measure the layout viewport. |
| D074-R5 | The existing ArrowDown focus error reproduced in both engines before and after the geometry fix. D099 tracks it using the real menu. |

## Footer language keyboard navigation

The reviewer inspected the [D099 diff and regression](D099.md) after
the baseline checks.

| ID | Disposition |
|---|---|
| D099-R1 | The native event targets the current popup and the handler queries mounted choices at each press. Empty lists return early. The existing Enter, Space, Tab and Escape behavior passed in both engines. |
| D099-R2 | The branch adds no positioning logic and uses a separate browser spec. Git identified a conflict where !5125 adds its ref beside the removed cache. The local combination kept the ref and watcher, removed the cache, and passed both specs. |
| D099-R3 | The committed browser regression exercises entry through Enter and Tab, both arrows, both wraps, and Space reopening. All 50 fixture presses passed on the candidate and the combination. |
