CHANGELOG
=========

All notable changes to Onetime Secret are documented here.

The format is based on `Keep a Changelog <https://keepachangelog.com/en/1.1.0/>`__, and
this project adheres to `Semantic Versioning <https://semver.org/spec/v2.0.0.html>`__.

AI assistance and attribution
-----------------------------

GPT-6.1-Sol assisted with revising the 0.26.0–0.26.19 release notes,
fact-checking the 0.26.14–0.26.19 notes, moving detailed domain upgrade
guidance into the operator reference, and reconstructing recorded
AI-assistance credits for
0.26.15–0.26.19 from commit history. These credits reflect available
records, not a complete inventory of AI use. Release-specific credits below
distinguish implementation and testing assistance from review feedback;
linked release histories provide the underlying contribution records.

.. raw:: html

   <!--scriv-insert-here-->

.. _changelog-0.27.2:

0.27.2 — 2026-12-31
===================

Changed
-------

- The ``onetimesecret-lite`` image now runs its processes under s6-overlay,
  which starts them in order, restarts one that crashes and stops them
  cleanly. With the bundled Redis it is still ephemeral, and Redis no longer
  writes snapshots to disk or listens outside the container. The container
  runs as the non-root user ``appuser`` (uid 1001) instead of root, and a
  ``SECRET`` you set is no longer replaced at startup. Do not combine the
  image with ``docker run --init`` or Compose's ``init: true``, which stop it
  from starting. (!5354)
- Set ``REDIS_URL`` or ``VALKEY_URL`` to run the ``onetimesecret-lite`` image
  with your own datastore. The bundled Redis then stays off and the scheduler
  runs. Any value other than ``redis://localhost:6379/0`` counts as your own,
  so remove the variable if you copied ``redis://127.0.0.1:6379/0`` from
  ``.env.example`` and use the bundled Redis. ``JOBS_ENABLED=true`` with
  ``RABBITMQ_URL`` also starts the job worker. (!5354)

- Incoming Secrets automatically selects the only configured recipient
  and shows their name as plain text. Senders still choose from a dropdown
  when more than one recipient is available. (#2525)

- ``bin/ots customers sync-auth-accounts`` leaves an account that names a
  customer who is gone for review, and prints it. An operator who has looked at
  it links it with ``--link-account ID --run``. (!5428)

- The SQL log of the auth database (``Sequel`` at trace level) has ``?`` in place
  of each value. (!5440)

- Help, password reset and magic link confirmations now explain how to find
  your original region and link directly to other regional sites. (!5457)

- The sign-in page lets you choose a different region and suggests checking
  the region when the email or password is rejected. (!5458)

Removed
-------

- The ``onetimesecret-s6`` image is no longer built. Published tags stay
  available, but ``latest``, ``next`` and ``nightly`` no longer move. Use
  ``onetimesecret-lite`` with the same settings: keep ``SECRET`` and
  ``REDIS_URL`` or ``VALKEY_URL`` in the container's environment, and set
  ``JOBS_ENABLED=true`` there if you run the job worker, which previously
  started without it. (!5354)

Fixed
-----

- Reveal notification settings now show the saved choice even when a
  follow-up account check would fail. Keyboard users can retry a failed
  change without losing focus. (#3650)

- Incoming settings now flag invalid maximum lifetimes and keep them
  visible for correction. Saving can no longer apply an earlier value
  or clear the limit while an invalid value is shown. (#3650)

- Create Link keeps the domain you picked while the domain list loads or
  when you switch to another workspace that offers it. (#3650)

- Pressing Enter again while saving a billing email no longer sends a
  second update. The field stays read-only during the save and shows the
  confirmed address without waiting for a page refresh. If billing details
  fail to load, you can retry without losing your email draft. (!5318)

- When a receipt memo changes in another tab and the list refreshes,
  leaving the editor no longer overwrites the newer memo. Choose Save
  to replace it or Cancel to keep it. Quick edits in the same tab still
  save when focus moves away. (!5319)

- Recent receipts now show Burned and remove Copy and Open when a burn
  succeeds, even if you went back before it finished. (#957)

- If the workspace you save as default disappears from the refreshed list,
  the switcher and Domains now use an available workspace. (#4565)

- Retrying Copy on the dashboard or in Recent Secrets clears the earlier
  result. If the browser refuses the new copy, the row no longer says
  “Copied” alongside the error. (#817)

- You can save your previous default workspace again if the confirmation
  for a change never arrives. (#4565)

- Copy and Open in receipt lists now work on HTTP-only localhost sites.
  When custom domains are off, both actions use the site host. (#2685)

- Workspace owners can reload missing domain details before removal. The
  confirmation names the domain, and a pending removal no longer allows a
  second submission or redirects owners who have left the page. (#3650)

- Organization settings now help admins find the owner to ask for removal.
  Opening Members keeps an unfinished name change and moves keyboard focus
  to the member list. (#3650)

- After you switch link domains quickly, reloading the workspace now uses
  your last saved choice even if the first save was slow. (#4063)

- When you switch workspaces and return to save another name or sharing
  setting, a slow first save no longer replaces the newer change. (#3650)

- Account settings now link to Notification Settings and Privacy Settings
  from Profile, and to Available Regions and Why Data Sovereignty Matters
  from Region. The links wrap on narrow screens and work by keyboard. (#3650)

- Selecting the current region in Available Regions opens Your Region.
  The link uses the same translated label as the Current badge. (#3650)

- With Stay on page, the dashboard puts the link you just created first
  and identifies its Copy button, even when another tab creates a link
  at the same time. (#3650)

- Recent Secrets now checks for new and expired links when opened from
  the dashboard. If the list cannot load, senders can try again without
  reloading the page. (#3650)

- Returning to Notification Settings now shows the latest reveal notification
  choice when a reply from an earlier save arrives after a change in another
  tab. If the replies disagree and the setting cannot be checked, use Reload
  to see the current choice. (#6)

- On narrow screens, opening or reloading an account settings page now
  brings its selected tab into view without scrolling the page. (#3650)

- Dashboard and Recent Secrets now use the same short receipt reference in
  links and their accessible names, even when rows move between groups. (#3650)

- On narrow screens with enlarged text, the Markdown view buttons now wrap
  so recipients can reach Source to copy the original text manually.
  (#3650)

- Incoming now asks before leaving a domain's settings with an unfinished
  recipient name or email address. Cancel keeps both fields intact. (#2525)

- When you return to Notification Settings during a save, the reveal
  notification switch waits for the update and checks the saved choice
  before accepting another change. (#6)

- Brand and Delivery now keep edits made while an update is saving. A message
  reminds you to select Update again to save the newer edits. (#816)

- Dashboard and Recent Secrets now show receipts created in another tab
  when you return before the first list finishes loading. (#4455)

- Reopening Incoming settings during a save or deletion now waits for that
  change before loading the domain again. This keeps an earlier request
  from undoing the next edit in the same tab. (#2525)

- Profile no longer shows Email Not Verified while account details load or
  when the check fails. You can retry in place with the keyboard and keep
  your place when the result appears. (#3650)

- A delayed workspace switch after a reload no longer moves a dashboard
  draft to another workspace, clears its recipient or shortens its
  lifetime. (#4565)

- When a page of organization Activity comes back empty despite recorded
  events, it now retries once. You can try again or go back to the previous
  page if it stays empty. (#3978)

- Dashboard and Recent Secrets now show receipts created in another tab
  when you return during a background refresh, even if that refresh
  fails. (#4455)

- A delayed reply from Clear Form no longer replaces a newer Incoming
  draft, clears its recipient or shows the wrong lifetime after you
  return to the form. (#2525)

- Reopening Manage Brand during a save now waits for that save to finish
  before loading the form. An earlier update could undo changes to the
  delivery instructions made after returning. (#3550)

- Senders can now read full recipient names in the Incoming list and
  after selection, even when only the endings differ on a narrow
  screen. (#2525)

- Saving a new default workspace no longer moves a draft started while the
  save is pending to another workspace, clears its recipient or shortens
  its lifetime. (#4676)

- If a language change takes effect but fails to save, Profile now
  shows the warning beside Language. Press Tab from the picker to
  reach Retry, even on a small screen. (#3650)

- Leaving a receipt memo or pressing Enter while Recent Secrets refreshes
  now waits for the latest memo. If it changed or the refresh failed, your
  draft stays open so you can choose Save or Cancel. Leaving the page
  asks before discarding a draft that still needs a decision. (#3650)

- After you clear an Incoming form on a custom domain, the form waits
  for the latest settings before you can type again. This prevents a
  new draft from disappearing if Incoming has been turned off. (#2525)

- Lite now uses the effective ``redis.uri`` from a mounted configuration
  and requires a stable secret for external storage. Disabling authentication
  skips unverified account expiry without stopping other scheduled jobs.
  The web entrypoint reports whether datastore URLs are set without printing
  them in debug logs. (!5354)

- Delivery instructions with emoji now keep all 500 characters. If either
  instruction is longer, Update takes you to the field so you can shorten it
  without losing the end of your text. (#3550)

- Create Link keeps your saved shared link domain while a workspace loads,
  even if its domain list fails to load. (#3650)

- When a guest returns to Recent Secrets and a status check fails,
  affected links show Unknown. Use Try again to check them without
  reloading the page. Keyboard focus returns to the list heading
  when the check succeeds. (#3650)

- On phones, the dashboard’s Privacy Options button now shows the selected
  link lifetime. You can read or hear it without reopening the options,
  including when you return to the dashboard. (#3650)

- If Incoming becomes unavailable after a missing reference stops your
  submission, you can copy or discard your unsent text on the page. (#2525)

- Changing Secret Reveal Notifications no longer undoes a default workspace
  or language change saved in another tab at the same time. (#6)

- When Billing History fails to load, workspace owners can now reload it
  without leaving the page. The page no longer says there are no invoices
  or suggests upgrading after a failed request. (#3650)

- If the connection drops while saving Secret Reveal Notifications,
  Settings checks the saved choice. If the check fails, use Reload to
  see the current setting without sending the change again. (#6)

- Signing up from an invitation gets one answer when the account cannot
  be created for a reason other than the password: the general
  ``signup_unavailable`` message, with the option to sign in. This is
  the answer for an address that the sign-up policy (for example
  ``ALLOWED_SIGNUP_DOMAIN``) or the email validation refuses, whether
  or not the address has an account. Before, such a refusal for an
  address without an account got a ``validation_error`` on the email or
  login field, which the invitee does not fill in. (!5368)
- A password over 1024 bytes, or with a null character, gets the same
  answer from an invitation sign-up whether or not the invited address
  has an account, and the answer names the rule. Before, it was
  reported as too short, and only for an address without an account.
  (!5368)

- A burn request for a secret that was already revealed, burned or
  expired now answers ``success: false`` with the receipt, on API v2
  and v3. Before, it answered ``success: true`` with no receipt, as if
  the request burned it. The receipt of an expired secret is marked
  expired by the request, as the receipt view marks it. The
  ``details.title`` of a burn answer is "Secret not burned" when the
  request burned nothing. This includes a secret that another request
  reveals or burns while the burn runs. A guest gets this answer only
  while the guest receipt route is on; with that route off the answer
  is the 403 that the receipt view gives. (!5370)
- A receipt memo can be edited only while its creator is an active
  member with API access in the organization where the receipt is
  filed. Before, API access in any other organization of the creator
  was sufficient, also after removal from that organization. (!5370)

- The colonel system settings response (``GET /api/colonel/config``)
  masks the credentials in its ``features`` section: the Approximated
  API key shows its last four characters only, and the incoming default
  passphrase is hidden whole. Feature flags, hosts, strategies and
  limits stay readable. A credential that the configuration reads as a
  number, a date or a symbol is masked too, in the ``emailer`` and
  ``mail`` sections also. (!5372)

- A plan preview applies only while the account of the session is a
  mailbox-verified colonel. After an account loses the colonel role,
  its next request gets the actual plan and the preview is removed
  from the session. (!5372)

- Visitors are no longer refused (403) or shown an empty error (500) on
  every page because another site on the same parent domain set a cookie
  with commas in its value. A repeated session cookie is still refused
  and cleared, also when the two arrive in separate ``Cookie`` header
  lines. (!5371)
- A multipart request with a part header that the parser cannot read,
  such as a text part labelled ``charset=utf-16``, now gets the same 400
  answer as other malformed multipart bodies instead of an empty 500.
  Its log line shows the path with secret identifiers redacted, and
  the class and the place of the parser error. (!5371)

- Recipients who navigate by landmark now find one main area on the secret
  viewing page, both before and after revealing a message. (#3650)

- Canceling an invitation in Members clears the email address and resets the
  role to Team Member. A failed send keeps both fields ready to retry. (#2227)

- After a workspace is renamed, refreshing the workspace list now shows its
  new name on the dashboard even if another workspace took the old name. (#4676)

- Billing History now shows a ¥500 invoice as ¥500 instead of ¥5 and
  preserves fractional amounts such as 10.45 HUF. (#2036)

- If Manage Workspaces fails to load, owners can now reload the list
  by keyboard. Outdated workspace names and Make default buttons stay
  hidden until the list loads successfully. (#3650)

- After a successful Create Link retry, senders who chose Stay on page
  see their receipt without the earlier prompt to try again. (#3650)

- When an invitation sign-up cannot be completed, the invitation page now
  says so above the sign-in form and gives a way back to the sign-up form
  without a page reload. Before, the page changed to the sign-in form with
  only "Please sign in to accept this invitation", and the sign-up form came
  back only after a reload. The notice is the same for every cause and does
  not say if the invited address has an account. (!5379)

- Copying a second link on the dashboard or in Recent Secrets clears the
  first row’s “Copied” message. A delayed refusal of the first copy no
  longer shows an error for the second link. (#3650)

- If a link becomes unavailable while the reveal page is open, the page
  now explains what happened and moves keyboard focus to the heading.
  Recipients can still retry after a connection error. (#3650)

- If you switch workspaces while a deletion finishes, you can keep editing
  an invitation in the new workspace without being sent to Dashboard. (#2227)

- Update now points to an empty or invalid brand color instead of saving
  an earlier color, even from the Delivery tab. (#3550)

- Create Workspace keeps the submitted name read-only until the request
  finishes. If creation fails, you can edit the name and try again. (#3650)

- Members keeps edits to the email address or role when an earlier invitation
  finishes sending. It shows which invitation was sent and leaves the new
  draft ready to send. (#2227)

- Screen reader users can distinguish the copy buttons for each DNS
  record by type, host and value during domain setup and in the admin
  console. The field name stays available after copying. (#3650)

- ``API_ENABLED=false`` no longer takes the web UI down, as it did in 0.27.1.
  Visitors and signed-in users can create and open secrets again, and account
  settings and the colonel console work. The setting now turns off API access
  only: ``/api/v1`` and ``/api/v2`` answer 404, API keys and bearer tokens are
  refused, and no new ones are issued. The web UI uses ``/api/v3``, so its guest
  and session routes answer, also for a script that calls them the way a browser
  does. **If you run 0.27.1 with** ``API_ENABLED=false``, **upgrading opens
  those routes again:** callers without an account can create and open secrets.
  To refuse that, set ``API_GUEST_ROUTES_ENABLED=false`` before you upgrade. It
  applies to the web UI too, so a recipient has to sign in to open a link. The
  Incoming Secrets form also works again where it is on, and has its own
  settings. Point an uptime monitor at ``/api/v3/status``. (!5421)

- Workspaces with the same name now have a short identifying code in the switcher,
  workspace list and default workspace choices. (#4564)

- If domain information fails to load during DNS setup or verification,
  you can now use Reload to try again without leaving the page. (#3650)

- Guests now see a warning if the browser cannot save recent receipts
  or memo edits. They can retry with the keyboard without creating
  another link. (#3650)

- Guest receipt links keep their numbers when older receipts expire or
  leave the list, including after a page reload. (#3650)

- If you switch tabs while an invitation sends, the next invitation now starts
  with a blank address and the Team Member role once the send succeeds.
  Edits made while waiting stay in the form. (#2227)

- When you cancel a plan change and choose a different billing interval,
  a late reply can no longer replace the new price or enable Confirm
  before the new price appears. (#2314)

- The Plans page opens on the subscribed billing interval. Current and
  Reactivate appear on the matching price. The other interval shows
  your current price for comparison. (#3824)

- After you successfully reload DNS setup or domain verification, the
  earlier warning to try again disappears. (#3650)

- If Plans cannot load your subscription, you can reload billing details
  before changing plans. After a successful reactivation, a failed refresh
  no longer shows the old cancellation date. (#3824, #3650)

- After you refresh Organizations, the dashboard shows and sends the workspace's
  updated lifetime limit. A shorter lifetime you chose stays selected. (#3)

- Workspace owners can disable recipient email even after starting a
  domain entry. Switching back before saving brings the draft back.
  Saving with the list hidden keeps the previously saved domains. (#3650)

- Escape closes the User menu and returns focus to its button. Tabbing
  out also closes the menu so it no longer covers your draft. (#3650)

- Sharing now marks unsaved changes beside the Save button. Editing a
  workspace setting clears the previous save confirmation or error. (#3650)

- A late 404 from Brand or Email Sending no longer takes you away from
  the Dashboard and clears the draft you just started. (#3550)

- Repeated clicks or key presses on Resend or Revoke now send only one request
  while a workspace invitation is updating. Other invitations remain available. (#3650)

- Starting checkout from Complete Migration or Upgrade prevents a second
  click or keypress from opening a competing checkout for a different
  billing interval. (#3650)

- After a plan change, opening Workspaces updates the lifetimes you can
  choose on the Dashboard. You no longer need to reopen Sharing first. (#3)

- Email Sending now waits for you to confirm or cancel removal before
  allowing an update, so a pending update cannot undo removal. (#3550)

- If another admin has already removed a member, a delayed reply no longer
  takes you away from your Dashboard draft. Members refreshes the list
  after a missing member error. (#3650)

- Leaving Plans while Upgrade or Complete Migration is loading no longer
  opens checkout over a new Dashboard draft or a later plan choice. (#3650)

- Opening a workspace's settings after a reload now keeps the workspace
  switcher and Domains on that workspace, even if an earlier switch
  finishes in the background. (#4565)

- When a member removal reply is lost, Members checks the current list
  before offering to remove the same person again. If the check fails,
  Retry reloads the list. (#4568)

- When you reopen the language menu, a delayed response to your previous
  choice no longer closes the menu or moves focus away from the language
  you highlighted. (#3650)

- After a duplicate domain warning, editing the address or trying again
  keeps the earlier redirect from interrupting the correction. (#3650)

- Plans now checks whether cancellation is still scheduled after an interrupted reactivation and offers Reload if the status is unavailable. (#3824)

- After you leave Billing, a delayed response no longer removes the
  recipient from your Dashboard draft or changes its lifetime. (#3650)

- A late settings response no longer replaces edits to Signup Validation
  or Email Sending when a domain opens. A second update keeps the
  previously saved signup domains or Reply-To address. (#3383, #3550)

- Add Domain now asks you to choose a subdomain or the whole domain
  before continuing with a root address ending in .com.pl or .co.at. (#3542)

- Returning to a dashboard draft after visiting a workspace with stricter
  sharing settings restores the recipient and lifetime when the original
  workspace still allows them. (#4565)

- When a role change reply is lost, Members checks the current role
  before suggesting a retry. If that check fails, Retry reloads the
  member list. (#4568)

- A delayed sender check no longer brings back a removed sender or replaces a new Reply-To address when you edit the From Name. (#3550)

- Incoming now shows the last confirmed recipients alongside unconfirmed
  edits, even after you turn Incoming on or off. (#2525)

- Signup Validation now asks you to review the latest list before saving
  if another tab has already added or removed a domain. (#3383)

- If you change your language in two tabs, reloading the first tab
  while its save is pending no longer undoes your choice in the
  second tab. (#177)

- On narrow screens, Incoming settings show the full recipient address
  and its Remove button without sideways scrolling. Each Remove
  button now includes the address in its accessible name. (#2525)

- Members shows who each role change or removal affected. If a later
  change fails, the error replaces the earlier confirmation and stays
  visible until dismissed or another change starts. (#4568)

- Guests can retry saving new receipts after a temporary browser storage
  failure without replacing earlier receipts and their memos. (#3650)

- A delayed workspace rename or billing email save could clear the recipient
  or shorten the expiry on a new Dashboard draft. Create Link now keeps the
  choices allowed by the refreshed workspace settings. (#3650)

- The Dashboard now uses your saved link domain when tab storage is full.
  Switching domains still sends your new choice to the server. (#4063)

- If another tab changes a receipt memo while an earlier save is in
  progress, a refresh now shows the new memo alongside your queued edit.
  Choose Save to replace it or Cancel to keep it. (#3650)

- Pressing Escape in the footer region picker returns focus to its
  button. Space reopens the list without switching regions. (#3650)

- Organization Activity now counts events before looking up who performed
  each action. New events during that lookup no longer cause Next to open
  an empty page. (#3978)

- A JSON request body with a number out of the range of a double precision
  float (about 1.8e308) now gets a client error. Before, such a number could
  give a 500, or keep a request busy for a long time. (!5436)

- Billing Overview now asks before you leave or switch workspaces with
  an unsaved billing email, including after a failed save. (#4465)

- Guests can retry dismissing receipts with the keyboard when the browser cannot clear the list. A warning explains that receipts and memos may return on reload. (#3650)

- Billing Overview shows when the current period ends without predicting
  another charge. The countdown updates while the page is open. If a paid
  workspace reports a canceled or past-due subscription, the badge shows
  that status. Workspace owners can open Manage Subscription to check or
  undo a scheduled cancellation. (!5454)

- Pressing Enter on the theme button now switches between light and dark
  mode once. Previously it switched back immediately and announced both
  modes. (#3650)

- ``bin/logship`` in ``json`` mode keeps a request log line valid JSON when it
  cuts an identifier at the end of a path. (!5447)

- Refreshing a favicon during a Brand update could let an earlier save
  replace newer Delivery instructions. The editor now waits for the save
  to finish before accepting another update. (#3550)

- Dismissing guest receipts now leaves earlier receipts and memos intact if the browser could not load them. Guests can retry loading the list by keyboard. (#3650)

- Pasting a full From address in Email Sending no longer adds the domain
  twice. If the domain does not match, the address stays visible for
  correction. (#3550)

- If you switch workspaces or leave Billing Overview while the billing
  portal is opening, a late reply no longer redirects you away from
  your new page or interrupts a billing email edit. (#3650)

- When you return to Members after someone accepts an invitation,
  you can see them in the workspace member list without reloading
  the page. (#2888)

- If another editor changes or replaces a domain’s Incoming Secrets
  settings, an old deletion prompt now asks the owner to reload and
  review the current settings before deleting. (#2525)

- If an Email Sending save reply is lost, Update and Discard now use
  the saved sender settings. You can check again without resubmitting
  your edits. (#3550)

- If you switch to Password or Passkey while waiting for a Magic Link,
  the confirmation now appears below the form. Your selected tab, email
  address and keyboard focus stay in place. (#3885)

- You can correct a digit in a long receipt memo without losing it when
  you leave the field. If a memo is too long, the editor keeps the full
  text and tells you how many characters you can save. (#3650)

- Browsers that support reload warnings now ask before discarding unsaved
  Email Sending changes when you reload or close the tab. If the settings fail to
  load, you can retry before editing. (#4465)

- Switching between light and dark mode now updates the page and the
  keyboard toggle together, even when the browser cannot save the
  setting. The page follows the device theme until you choose one. (#3650)

- Email Sending now pauses editing while a custom sender is being
  removed so the removal reply cannot clear new edits. (#3550)

- Signed-out invitees get feedback while declining an invitation and can check an uncertain result without submitting twice. (#3885)

- When your current price is no longer listed, the plan change dialog
  compares the recurring prices in the preview. A price increase no
  longer asks you to confirm a downgrade. (#3824)

- Workspace owners can go back and select a plan again when the currency change
  details are unavailable. Plans without a current subscription offer immediate
  checkout without a blank billing date. (#4025)

- If you leave sign-up and start a draft, a delayed signup reply no longer
  takes you away from it. If you start over with a corrected email address,
  Resend uses the corrected address. (#3547)

- Markdown previews and revealed secrets now show which checklist items
  are checked and which are still open. (#596)

- Pricing keeps your monthly or yearly choice when you return from
  signup or reload the page. The same plan still opens signup with
  the interval you chose. (#4305)

- You can keep typing in a receipt memo when the list refreshes. A change
  in row order no longer interrupts the edit or saves unfinished text. (#3650)

- A default workspace save waiting for a switch now keeps a newer choice
  saved in another tab. You can review it and save again. (#4676)

- When you change billing currency, the confirmation now shows the full plan
  price in yen, won and other zero-decimal currencies. A ¥5,000 plan used to
  appear as ¥50. The currency migration API also returns the correct formatted
  refund amount. (#4048)

- If a Markdown preview fails to load after you create a link, the page
  now keeps the recipient and message for your next link. (#596)

- In full mode, a password sign-up on a custom domain now records which
  domain it was made on, as simple mode does. Accounts created that way
  before stay without it, because the domain cannot be worked out later.
  Sign-ups on the main site and with an invitation do not record a domain.
  ``bin/ots sso backfill-issuer`` and ``bin/ots sso audit-email-domains``
  took a recorded domain as a sign that the domain's SSO created the account.
  They now leave the SSO identities of accounts from a password sign-up
  unchanged and report them as "ambiguous origin" for manual review. This
  includes accounts created in simple mode before a move to full mode. Older
  SSO accounts with no recorded origin are handled as before. (#4980)

- ``bin/ots customers show`` now prints how an account was created
  (``provisioning_origin``) and the custom domain it was created on
  (``signup_domain_id``, with its hostname), also with ``--json``. The runbook
  for a changed SSO provider needs both. (#4980)

- If a draft's link domain becomes unavailable, the dashboard asks you to
  choose a replacement before you can send or retry. (#4063)

- If your browser cannot copy a generated password, the receipt now
  shows how to copy it manually. It selects the password unless you
  have moved focus elsewhere. (#817)

- Choosing the current region now closes the menu without leaving the
  page. If a one-time value is loading or visible, switching to another
  region asks for confirmation. (#3650)

- Subscriptions on the complimentary price and on the paid price of one
  interval now both resolve to their plan. Before, events for one of them
  failed because the catalog did not have its price. (!5498)

- A price that is added to a Stripe product now reaches the plan catalog if the
  plan has no price for that interval and the price is active and in the
  plan's currency. Before, it was skipped until the product itself changed or
  the catalog was cleared. (!5498)

- When you start another Incoming secret, a late reply for the earlier one
  no longer replaces the error on your current draft. (#2018)

- Workspace owners can see when a Sharing change is waiting for an earlier
  save. Reloading with unsaved changes now asks for confirmation in browsers
  that support the prompt. (#4465)

- A change to an organization's settings no longer undoes a plan change that
  arrives at the same time. Before, a new name, description or billing email
  wrote back the whole organization as it was when the request started. If
  Stripe reported a cancellation in that moment, the organization kept its paid
  plan. The same correction applies to an owner transfer, an email change, a
  change of billing currency, a billing email that comes from Stripe, and the
  related operator commands. This affects installations with billing enabled.
  (!5516)

- A browser that opens a page with a query string that cannot be parsed,
  for example a link with a stray ``%`` at the end, now gets the ``400``
  answer as a short HTML page. Before, it got a line of JSON. The page
  tells the person to copy the full link and try again. It shows no part
  of the request, and it tells the browser to send no referrer. A request
  under ``/api/`` gets the JSON answer as before. So does each client whose
  ``Accept`` header does not name ``text/html``, or does not prefer it to
  ``application/json``. (!5518)

- When a plan preview ends because the account of the session is not a
  mailbox-verified colonel any more, the audit log now records it as
  ``entitlement_preview.end``, with the account, the plan of the preview and
  the reason (``role_removed``, ``mailbox_unverified`` or
  ``account_missing``). Before, only a log line recorded it. The event is in
  the operator trail of the audit log, with the set and clear events, and the
  ``entitlement_preview`` filter of the admin console shows the three
  together. (!5521)

- Incoming skips configured addresses that do not name a single mailbox
  and refuses to create a secret for a stale invalid recipient. The email
  CLI reports these addresses as invalid before testing delivery, and the
  scheduled worker skips replay of raw mail to invalid recipients. (!5550)

- A sign-up no longer fails when the plan selection or the page to return to
  cannot be stored, or when the plan lookup fails. Before, the person got an
  error, and the address could not sign up again until the leftover record
  expired or an operator removed it. In simple authentication mode, a sign-up
  with an unreadable invitation token now completes, and a password that cannot
  be hashed no longer leaves a record. (!5556)

- A change to a plan, back, and to the same plan again within a few minutes is
  now applied to the Stripe subscription each time. Before, the last change
  could show in the organization while the subscription stayed on the earlier
  price. (!5558)

Security
--------

- Unlocking an account after too many failed sign-ins no longer signs the
  person in. The emailed unlock key lifts the lockout, and the person then
  signs in with their own method. Before, the key alone opened a session:
  without the passkey on an account that has no password, and on a custom
  domain restricted to a single sign-in method. Concerns installs with
  ``AUTHENTICATION_MODE=full``, where the lockout is on by default. (!5360)

- Linking an SSO sign-in to an existing account by entering the account's
  password now has to be finished in the browser that made the SSO sign-in.
  Before, the linking page worked in any browser that had its address, so a
  person who signed in with an identity that has somebody else's email
  address could pass the page on, and the account's owner would link that
  identity by entering their own password. Concerns installs with
  ``AUTHENTICATION_MODE=full`` and install-wide SSO. A linking page opened in
  another browser, or opened before the upgrade and submitted after it,
  reports the request as expired. Starting the SSO sign-in again in that
  browser works. (!5364)

- A sign-in that is still waiting for its second factor now ends once its
  challenge has expired (15 minutes after the session's last request), on
  every account. Before, on an account whose only sign-in method is a
  passkey (no password, no linked SSO identity, no magic links and no
  recovery codes), the unfinished sign-in stayed open. The account's own
  settings routes then accepted it without the passkey, up to removing the
  passkey, adding another one and closing the account. Concerns installs
  with ``AUTHENTICATION_MODE=full`` that have SSO together with passkeys
  (``AUTH_WEBAUTHN_ENABLED``) or authenticator apps (``AUTH_MFA_ENABLED``).
  (!5366)

- A request whose query string cannot be parsed, for example a link with
  a stray ``%`` at the end, now gets a ``400`` answer on every route.
  Before, only ``/api/v2``, ``/api/v3`` and ``/api/incoming`` answered
  that way. On the other routes the request failed with an empty ``500``
  and the web server wrote the full request line to its error log. That
  line could contain a password reset or verification key, or API v1
  parameters sent in the query string. A ``POST`` with no
  ``Content-Type`` and a body that cannot be parsed as form data failed
  in the same way, and now gets a ``400`` on every route too. On
  ``/api/v2``, ``/api/v3`` and ``/api/incoming``, some form bodies with
  a ``Content-Type`` also gave a ``500``, and now get a ``400``. (!5410)

- A custom domain can no longer be registered under a spelling that DNS
  reads as one of the install's own hosts, or as a name under the base
  domain of ``site.host`` or ``features.domains.default``. The check on a
  new domain compared the name as typed. A name spelled with fullwidth
  letters or an invisible character passed it and was registered under
  the host's own name, so a lookup of that host found the domain, with
  its sign-in and SSO settings. The Unicode and A-label spellings of an
  internationalised host are compared the same way. Concerns installs
  with custom domains enabled (``DOMAINS_ENABLED``). A domain registered
  that way before the upgrade is not removed, and it answers for the
  host's name until an operator removes it. ``bin/ots domains doctor
  --all`` reports it as an ``ascii_index_conflict``, and the operator
  commands no longer adopt one that has no organization or enter it into
  the ASCII name index. The same goes for a domain stored under the plain
  name of such a host, or as the ``www`` name of the base domain of
  ``site.host`` or ``features.domains.default``. (!5374)

- Changing or resetting a password now removes the account's API key, as it
  already ends the account's other sessions and its API bearer tokens.
  Before, a key that was read or made while someone else had access to the
  account kept working after the password was changed. An account that uses
  the API makes a new key in the account settings after a password change or
  reset (``bin/ots apitoken`` on a self-hosted install). Requests with the old
  key are refused like any unknown key: ``401``, or ``404`` from API v1. An
  organization deletion now writes only the default workspace pointer of its
  members, so it cannot write the old key back when it began before the
  password changed. (!5376)

- Removing a custom mail sender, or the custom domain it belongs to, no
  longer deletes the mail provider identity that the installation's own
  mail is sent with. A provider has one identity per sender domain. Before,
  when a custom mail sender's address was on the domain of the
  installation's sender address (``emailer.from``), removing the sender
  deleted the identity for the installation as well. The same went for a
  sender on a parent of that domain where the installation's mail depends on
  the parent's identity (SES lets a verified domain cover its subdomains).
  Removing a sender on the installation's sender domain, or on any parent of
  it, now leaves the identity at the provider and reports ``kept``. Concerns
  installs with custom mail senders
  (``features.organizations.custom_mail_enabled``) on SES, SendGrid,
  Lettermint or SMTP2GO. (!5381)

- SSO on a custom domain uses a pending invitation only when the address is
  not in doubt. When the identity provider reports the address as unverified
  and nobody has proven it since, the person joins the organization with the
  ``member`` role, as without an invitation, and the invitation stays
  pending. They used to get the role and the scope of the invitation. An
  organization owner can change the role in the member list. The access stays
  limited to that domain unless its SSO settings grant organization-wide
  access. (!5414)

- A first SSO sign-in through a custom domain's provider now always gets an
  identity row of its own. Before, when it created an account, it could
  attach itself to a row that was stored without an issuer (before v0.26.2)
  and belongs to another account, if that row had the same provider name and
  user id. Later sign-ins of that person then opened the other account.
  Concerns installs in full mode with SSO on custom domains and with rows
  from before v0.26.2 that still have no issuer. ``bin/ots sso`` prints how
  many rows have no issuer; its count includes GitHub, GitLab and Google
  rows, which never have one. The upgrade does not change a row that got an
  issuer this way before: sign-ins with it keep opening the other account
  until an operator sets the row's ``account_id`` to the account of the
  person who signs in with it. Sign-ins through the install's own provider
  still add the issuer to an old row. (!5417)

- A request in a language the app ships only in regional variants, such as
  French, now gets one of those variants from the server. Before, the server
  could use a language code that has no translations. A request that needed a
  translated message or mail could then end with an error, or its mail was not
  sent. In simple mode a sign-up ended with an error. So did a password reset
  request without background jobs, but only for an address that has an
  account. The app's own forms send a full language code and were not
  affected. Concerns installs with ``I18N_ENABLED=true`` and Catalan, Danish,
  French, Greek, Italian, Māori, Portuguese, Slovenian or Swedish among their
  locales. (!5426)

- An account stays with the customer record it names. When that record is gone
  and another customer has the address, a sign-in no longer connects the two. It
  is refused with a message to contact an administrator, also for the customer
  who has the address now, until an operator has looked at the account. In the
  same way, the password from simple mode is accepted only from the customer the
  account names. Concerns installs in full mode that ran in simple mode for a
  time after they had accounts in full mode. (!5428)

- With ``AUTH_ENABLED=false``, a session from before accounts were turned off
  now counts as signed out everywhere. Before, an administrator who was
  already signed in kept access to the admin API until the session expired,
  and secrets created through the v3 guest routes still belonged to the
  signed-in customer. An administrator who was impersonating a customer could
  not create or open secrets for up to 30 minutes. Concerns installs that
  turned accounts off while people were signed in. The sessions are not ended:
  they work again, within their normal lifetime, if accounts are turned back
  on. To end them for good, run ``bin/ots session revoke-all EMAIL --force``
  for each account or set a new ``SESSION_SECRET``. (!5430)

- A request body sent as ``application/json`` now gets a 400 when it nests
  deeper than 32 levels, the limit that form and query parameters already had.
  Malformed JSON gets the same answer. Before, a small body that nested very
  deep could keep a web process busy for seconds, also without a session.
  Concerns every install. An API client is affected only if it sends JSON that
  nests deeper than 32 levels. (!5431)

- A domain name longer than the 253 characters that DNS allows is now refused
  before it is parsed. This covers the share domain of a new secret, a custom
  domain that is added, the signup and SSO allowlists of a custom domain, and
  the domain of an email address that is masked for a log line. Before, a very
  long name could keep a web process busy for seconds, also without a session.
  Concerns every install. (!5438)

- A statement that fails on the auth database is now logged without its values,
  which can be credentials such as recovery codes, or email addresses. The
  database's error message no longer repeats the statement, the conflicting key
  or the row. Concerns installs in full authentication mode. After the upgrade,
  check the application logs that you keep or forward, and Sentry if you use it,
  for older auth database errors and SQL statements, and delete them.
  PostgreSQL's own server log is not affected by this change: by default it
  still records failed statements with their values. (!5440)

- Full authentication mode on PostgreSQL: when the database server is in UTC, the
  pause between two password reset, unlock or sign-in link emails, and the end of
  an account lockout, no longer depend on the time zone of the application's
  host. On a host in another zone, the pause was skipped or lasted for hours, and
  a lockout ended early or late. On such a host, stop the old version before you
  start the new one, and keep the host's zone the same. A database server that is
  not in UTC is not changed: the application logs a warning when its zone differs
  from the host's. To end that difference, stop the application, run ``UPDATE
  account_otp_keys SET last_use = LOCALTIMESTAMP`` on the auth database as the
  application's user, and start the application with the server's zone in ``TZ``.
  (!5443)

- A slow mail server no longer keeps other people from signing in while it
  answers requests for a sign-up, password reset, unlock, sign-in or repeated
  verification link. Concerns installs in full authentication mode that send
  email without the job queue. With SQLite as the auth database, one slow answer
  was enough. (!5445)

- The identifier in a link is now cut from logged paths in more cases: on the
  admin pages for a single secret, and when the route name in the path is in
  upper case or percent-encoded. This applies to the request log, to
  ``bin/logship`` and to the example Caddyfile. In the example, a logged path
  now also ends at its first percent sign or backslash. Installs with a
  Caddyfile of their own that is based on the example keep the earlier filter
  until it is copied over. (!5447)

- The log lines for admin requests that the host or network allowlist refuses no
  longer contain the identifier of a secret. (!5447)

- An account whose password is still stored from simple mode is now asked for
  it before its password is changed, a passkey is added or removed or the
  account is closed, also when MFA is off. Before, an install in full mode
  with MFA off, the default, did not ask such an account for its password, so
  a session was enough for these changes. The account settings now treat such
  an account as one that has a password. Concerns installs that moved from
  simple to full mode, for people who have not signed in with their password
  since and are signed in by an emailed link, SSO or a passkey. An account
  without any password is not asked, as before. (!5450)

- The admin pages for failed emails and failed session clean-ups no longer
  show a value that is enough to act as somebody. The list and the details of
  failed emails showed the sign-in, reset, verification, invitation and secret
  links or the tokens they are made from. A rule that hides the body of a
  sign-in or reset email in the details existed, but it had no effect on the
  messages that the application queues. Failed session clean-ups showed the
  id of a live session. All of these are now replaced by a note. Recipient,
  sender, template and subject are still shown, and a replay still sends the
  original message. ``bin/ots queue dlq list`` shows the same shortened text;
  ``bin/ots queue dlq show`` still prints the whole message. (!5451)

- The admin page for a session no longer shows a value that is enough to act
  as the person the session belongs to. The raw data listed the value of every
  entry but the CSRF token. That included stored key names that contain the
  session id, the state of an SSO sign-in that is under way, and return paths
  that can contain a token.
  Only the values that support work needs are shown now, and every other one is
  replaced by ``[redacted]``. The name of each entry is still shown. The same
  applies to ``details.data`` in ``GET /api/colonel/sessions/:session_handle``.
  ``bin/ots session inspect`` still prints the values, with long ones
  shortened. (!5453)

- The admin allowlists now also decide where the colonel role counts. A colonel
  can act in any organization without being a member, and that worked on the
  organization and domain APIs from any hostname and network, also where
  ``ADMIN_ALLOWED_HOSTS`` or ``ADMIN_ALLOWED_CIDRS`` refused the admin pages.
  On such a request a colonel now reaches only the organizations they are a
  member of, with their role there, and an impersonation ends. Nobody is
  signed out, and ``bin/ots`` is not affected.
  The host list is active without configuration on an install with a public
  hostname, so a colonel who works in other people's organizations on a custom
  domain has to do that on the main hostname. With
  ``ADMIN_ALLOWED_HOSTS=*`` and no network list nothing changes. (!5455)

- Updated nokogiri to 1.19.8, which fixes GHSA-gqcm-cgjr-rj43,
  GHSA-6hw9-9f4r-6qjx and GHSA-m2m9-x8hc-cr69. (!5462)
- Updated omniauth_openid_connect to 0.8.2, which fixes GHSA-f933-58j6-h68w
  and GHSA-v3c3-mm3g-r46r. (!5462)
- Updated axios to 1.22.0, which fixes GHSA-26pv-57r2-4g6r, and the build and
  test tools that have open advisories. (!5462)

- A colonel now has to confirm the password (step-up) for the same actions on
  the organization and domain APIs as in the Admin area: changing or removing a
  member, inviting one or resending the invitation, deleting an organization,
  removing a domain and deleting a domain config. The colonel role permits these in any organization, and those
  routes did not ask. Open the step-up window in the Admin area first. A colonel
  whose own role there permits the action is not asked, and customers see no
  change. A colonel's API token can no longer delete another organization's
  domain config. (!5460)
- Adding a member to an organization in the Admin area now asks for step-up, as
  changing a role does. A script that calls
  ``POST /api/colonel/organizations/:org_id/members`` needs a live window from
  ``POST /api/colonel/elevation`` first. With
  ``COLONEL_ELEVATION_ENABLED=false`` nothing asks for step-up. (!5460)

- The network lists of a custom domain's homepage are checked for size before
  they are parsed. A list with more than 1,000 entries, repeats included, or an
  entry longer than 100 characters is refused right away. The limit of 100
  distinct ranges per list has not changed. (!5461)

- The server no longer waits for a pass phrase when it reads an encrypted
  certificate or key. OpenSSL asked for one on the terminal, and the server
  process stopped answering until somebody typed it. Such a value now gets the
  error of an unreadable one. This applies to SAML and passkeys, on installs
  where the application runs with a terminal or an open stdin, as in the Docker
  Compose files. A private key in the configuration has to be stored without a
  pass phrase: starting the server on a terminal and typing it no longer works.
  (!5464)
- A SAML IdP certificate longer than 16 KB is refused before it is read. An RSA
  certificate is 1 to 3 KB. (!5464)

- The Microsoft Entra ID tenant ID of a custom domain has to be a UUID, the
  directory ID that the Entra admin center shows. Saving SSO settings accepted
  any text, although the connection test did not. A saved config with another
  value, such as ``common``, can no longer be used to sign in: visitors return
  to the sign-in page with a message, and the domain's owner has to save the
  directory ID instead. Sign-in then works for the accounts of that one
  directory. Install-wide Entra sign-in (``ENTRA_TENANT_ID``) has not
  changed. (!5467)

- Before HTML parsing, the plain-text sanitizer keeps the first 4,096
  characters and the email sanitizer rejects input over 512 characters.
  If the parser raises ``ArgumentError``, both sanitizers return empty text
  by default. Secret sharing rejects an oversized or unparseable recipient
  without selecting a later address. A failed memo parse leaves the saved
  memo unchanged. An explicit empty memo still clears it. (!5468)

- With frontend diagnostics on, the browser sends a sample of page loads and
  navigations to Sentry as performance events. Two parts of such an event had
  the address of the page as it was: the route and query parameters attached to
  it, and the names of the page load steps. They are now redacted like the
  event's URL. Route parameters always show ``[REDACTED]``, so a Sentry search
  on ``params.*`` or ``url.path.parameter.*`` finds no values. Events that
  Sentry already stored do not change; delete them there if you do not want to
  wait for the retention period. (!5471)

- The full Docker Compose stack now tells the app that the bundled Caddy is in
  front of it. Before, the app saw Caddy's address for every visitor, so each
  limit per IP address was one limit for the whole site and one visitor could
  use it up for everyone. ``TRUSTED_PROXY_ENABLED`` now defaults to ``true`` in
  that stack. A ``false`` in ``.env`` still wins, so remove that line. Visitors
  on private addresses do not change: the app still sees Caddy's
  address for all of them. (!5473)
- Network lists such as ``ADMIN_ALLOWED_CIDRS`` in the full Docker Compose stack
  are now compared with the visitor's own address, except for visitors on
  private addresses, who still appear as Caddy. Tailscale IPv4 addresses
  (``100.64.0.0/10``) are compared as they are: list that range if you use it.
  An entry for the Docker network admits every visitor on a private address, and
  also outside visitors whom Docker shows as its gateway (see
  ``docker/README.md``). Do you need the Admin area from a LAN or VPN with
  private addresses? Then keep that entry. Otherwise replace it with the ranges
  you do use. Do not leave the list empty: an empty list turns the network check
  off. (!5473)
- The rate limits in ``etc/examples/Caddyfile-example`` now count per client.
  Their key was not a placeholder that Caddy knows, so all clients shared one
  limit. If you copied that file, change ``key {remote_ip}`` to
  ``key {client_ip}``. (!5473)
- ``etc/examples/Caddyfile-example`` no longer lets a client on a private
  address choose its own IP address. Only loopback may name the client by
  default. If a load balancer, CDN or tunnel is in front of Caddy, set
  ``CADDY_TRUSTED_PROXIES`` to its address ranges; without that, Caddy reports
  that proxy as the client. The proxy has to send ``X-Forwarded-For``, because
  ``X-Real-IP`` is no longer read. Country headers are accepted from those proxies
  only, and request headers with an underscore in the name are dropped. (!5473)
- ``/health`` through ``etc/examples/Caddyfile-example`` answers 403 to clients on
  private addresses. Point a load balancer or monitor that used it at the app
  directly, or at ``/api/v2/status``. (!5473)

- A custom domain with characters that no domain name has (quotes, spaces,
  slashes, colons, ``@``) is refused, with the reason. A share domain with such
  characters is ignored, and the link is made on the domain the visitor is on.
  Before, such a name could become part of a secret link and of the email that
  carries the link. Letters of any script, digits, hyphens, underscores and
  dots work as before. (!5476)

- HTML emails escape every link address and the product name. (!5476)

- A member who is removed from an organization stays removed when a role
  change or a plan change runs at the same moment. Before, that change could
  store the membership again, and the person kept access without being in the
  member list. A plan change can also no longer undo a role change that is
  made while it runs. (!5480)

- The request path in log lines no longer shows the key of a secret, receipt
  or invitation link, or the token of a link that connects an SSO identity to
  an account. These lines still wrote the path as it came in: the ``Auth``
  logger, unhandled errors on web pages, and debug lines of the identity check
  and API v1. They now show ``[REDACTED]`` in place of the key. (!5481)

- When error reporting is on, debug lines name a reported error by its event
  id. Before, they printed the whole report, with the request in it. (!5481)

- The incoming secrets rate limit counts per recipient only for a configured
  recipient. Before, any recipient value in a request, of any length, got its
  own counter in the datastore. Submissions with an unknown recipient still
  count against the client address. (!5483)

- In simple authentication mode, the sign-in rate limit uses at most the first
  320 characters of the submitted login for its counters and log lines. Before,
  there was no limit on the length. (!5483)

- An invitation that is accepted and revoked at the same moment is now
  either accepted or revoked. Before, the person could stay in the
  organization as a member that the member list did not show and nobody
  could remove. An administrator who revokes too late is told so. (!5485)

- With diagnostics on, errors and performance events go to Sentry with the
  tokens in links redacted. This missed an address that has another path in its
  query with encoded slashes, as in the sign-in link on the invitation page. It
  also missed the pages that connect an SSO identity to an account. The browser
  and the server now redact both. Events that Sentry already stored do not
  change; delete them there if you do not want to wait for the retention
  period. (!5487)

- A sign-in link sent by email now signs a person in directly only in the
  browser that requested it. In any other browser the page shows the address
  of the account and waits for the person to confirm. A link that was
  requested on a custom domain and opens on the main site asks for this
  confirmation too. Before, the link signed
  in every browser that opened it, so a person who followed someone else's
  link could be signed in to an account that is not theirs without notice.
  The sign-in request also needs the CSRF token now. Concerns installs with
  ``AUTH_EMAIL_AUTH_ENABLED=true``. (!5492)

- Signing up from an invitation now follows the sign-in setting of the site it
  is opened on. Before, a custom domain with sign-in off refused password
  sign-in but still created a password account and signed the person in when
  they signed up from an invitation there. Sign-in is off on a custom domain
  until its owner turns it on. The invitation stays valid, and the invitation
  page offers SSO if the domain has it, or says that sign-in is not available.
  With ``AUTH_SIGNIN=false``, the main site also refuses sign-up from an
  invitation, and the page offers the platform's SSO if it is set up and the
  site's method restriction permits it. The sign-up setting does not affect
  invitations. (!5491)

- Only an organization's owners and admins can invite a person as an admin,
  or resend such an invitation. A member with an individual
  ``manage_members`` grant could do both, although the invite form did not
  offer the role. That member can still invite members. (!5495)

- Checkout no longer sells a plan at its complimentary $0 price. When a Stripe
  product had a $0 price and a paid price for the same interval, the plan
  catalog kept only one of them, and it could be the $0 one. Checkout and the
  plans page now use only the paid price, and plan changes and currency
  migrations refuse the $0 price. An operator can still put it on a
  subscription in the Stripe Dashboard. A price is complimentary when its
  amount is zero or its metadata has ``complimentary`` set to ``true``.
  (!5498)

- In full authentication mode, requests for an account unlock email are limited
  to 10 per hour for each client network and 30 per hour for each submitted
  address. Before, there was a limit only on the emails to one account, so one
  client could have unlock emails sent to many accounts. A request over the
  limit gets a 429 response for one hour. The new
  ``UNLOCK_ACCOUNT_REQUEST_RATE_LIMIT_*`` variables change the limits or turn
  them off. (!5500)

- One address now receives at most 10 notices of each kind per hour about a
  password change, a new sign-in, two-factor authentication, a role change or a
  removal from an organization. It receives at most 30 per hour about revealed
  secrets, and 30 about secrets that are about to expire. Before, these notices
  had no limit, so a person could fill the inbox of an address that is not
  theirs. The action itself is never refused, but the owner of many secrets gets
  no notice for those above the limit. The new ``NOTICE_EMAIL_LIMIT_*`` variables
  change the limits or turn them off. (!5502)

- When a session gets a new ID, it now also gets a new CSRF token. This applies
  to a password change, two-factor sign-in and setup, re-authentication, the
  admin step-up and sign-up from an invitation. Before, a token from the earlier
  session ID continued to work. If another tab is open, or another request is
  in progress, at that moment, the next change can fail one time with a "403"
  error. The second attempt works. (!5505)

- The ``participation_gc`` maintenance job no longer removes live invitations
  from an organization's list. Before, with ``auto_repair`` on, the owner could
  not see or revoke such an invitation, but its link continued to work until it
  expired. The job now also finds expired invitations and, with ``auto_repair``
  on, deletes them. It and the ``phantom_cleanup`` job also no longer remove
  live members, domains and receipts that an earlier version stored in a
  different form. These jobs are off by default. (!5508)

- When the server fetches an SSO discovery document, SAML identity provider
  metadata or a custom domain's icon, the status line and headers of the
  response now have a size limit (64 KiB). Before, only the body had a limit, so
  a remote server could make the application use much memory with a header that
  did not end. The body limit now also applies to data after the end of a gzip
  stream and to the body of a redirect. These requests now ask for an
  uncompressed response. (!5511)

- An email address must now be one single mailbox. Before, sign-up and other
  forms accepted some addresses that mail software reads as several addresses
  or as a different one, so the server could send mail to an address that it
  had not checked. This affects installations and custom domains that limit
  sign-up to certain email domains. Such an address is now refused, and no
  mail is sent to one that is already stored. (!5513)

- Added defensive request-size limits. The V2 and V3 secret API now bounds the
  number of recipient entries it examines (up to 10) when creating a secret; a request
  whose only usable address falls beyond the bound is rejected with a recipient
  validation error rather than creating a secret with no recipient. A new
  app-wide maximum request body size is enforced with a 413
  (``site.middleware.max_request_bytes``, a positive byte count that defaults to
  a value derived from the configured secret size). The bundled Caddyfile
  example also raises its request header limit to 64 KiB for SSO. Ordinary
  requests are unaffected. (!5520)

- Two request forms let a caller without credentials (a guest) pass a guest
  route setting (``site.interface.api.guest_routes``) that was off. ``GET
  .../secret/:identifier`` with ``continue=true`` revealed a secret while
  ``reveal`` was off, and ``POST .../secret/:identifier/reveal`` without
  ``continue`` showed the secret view while ``show`` was off. On the V2 and
  V3 routes, these requests now need the two settings, and get ``403`` with
  the ``GUEST_..._DISABLED`` code of the setting that is off. ``PATCH
  /api/v2/receipt/:identifier`` gives a guest the same ``403`` while
  ``receipt`` is off; a guest could not update a receipt before, and cannot
  now. A request with credentials that the route reads does not change, and
  nothing changes while the settings are on, which is the default. (!5574)

- The secret status routes (``GET .../secret/:identifier/status`` and ``POST
  .../secret/status``, V2 and V3) answered a guest while ``show`` or all
  guest routes were off. A status answer is the secret view without the
  value, so these routes now need ``show`` and give a guest the same ``403``
  while it is off. The V3 status routes read a session only: with ``show``
  or all guest routes off, a request with an API key or with a bearer token
  is refused there too. With a bearer token, read ``GET
  /api/v3/secret/:identifier``. With an API key, use the V2 status routes.
  (!5574)

- An SSO sign-in now limits the length of the email address and the identity
  that it stores. A new account needs an address of at most 255 bytes, which is
  the limit that a password sign-up already has. A longer one gets the message
  about an invalid email address. A new SSO identity needs a user identifier of
  at most 1024 bytes and an issuer of at most 1280 bytes. A longer one is
  refused, also when a signed-in user connects it in the account settings.
  Before, one sign-in could write megabytes to the auth database, and on SQLite
  other sign-ins waited for that write. Concerns installs with
  ``AUTHENTICATION_MODE=full`` and SSO, mainly those where organizations
  configure their own provider. Identities that are already connected keep
  working, whatever their length. One exception: a domain with a list of allowed
  email domains also refuses an address of more than 255 bytes from an identity
  that is already connected. (!5540)

- The request that starts an SSO sign-in no longer leaves its parameters or the
  address of the previous page in the session. Before, the session stored them
  whatever their length, so a visitor without an account could make a stored
  session very large. With Google, the ``state`` value that protects the sign-in
  is now always random; before, a ``state`` parameter in the request replaced
  it. Concerns installs with ``AUTHENTICATION_MODE=full`` and SSO. The sign-in
  works as before. (!5545)

- The refusal of a request that carries the session cookie more than once now
  has a limit on its size. The refusal tells the browser to delete the repeated
  cookies, for each cookie name, domain and path in the request. Before, one
  request with many names and a long path could make a response large enough to
  use up the memory of a web worker, without an account. Each such request is
  still refused, and one refusal still clears the repeated cookies of an ordinary
  browser. Concerns installs where ``site.middleware.cookie_tossing`` is on,
  which is the default. (!5547)

- The single sign-on and incoming secrets settings of a custom domain now have
  length limits. An organization administrator could save very long values, and
  the server loaded them for each visitor of that domain. A request to save
  or test SSO settings is refused when a value is too long: 100 characters for
  the display name, 255 bytes for the tenant ID, 1024 for the client ID, 4096
  for the client secret, 1280 for the OIDC issuer, 1024 for the SAML EntityID,
  2048 for the SAML sign-in and metadata URLs, 32 KB for the list of allowed
  email domains and 8 KB for the list of callback origins. The display name of
  an incoming secrets recipient is cut at 100 characters, also on the page when
  it was saved before. Saved SSO settings with a longer value keep working and
  can be switched off. Any other change to them, and switching them on again,
  needs a shorter value. (!5555)

- The plan selection that a sign-up in full authentication mode keeps until the
  first sign-in now has a limit on its size. A plan or billing interval of more
  than 1,024 bytes is ignored, and the query string of the request is not
  stored. (!5556)

- A session that ended by a logout or a revoke now stays ended when another
  request of the same session is still in progress. Before, a copy of the old
  session cookie could be accepted for a short time after the logout, and a
  request that changes the session ID, such as a password change, could continue
  the ended session under a new ID. (!5561)

- ``bin/ots customers sync-auth-accounts`` now gives an account in full mode the
  current address of its customer. Before, an address that was changed while the
  install ran in simple mode stayed the old one in the auth database, and whoever
  has the old mailbox could still reset the password of the account. Emailed
  links that were sent to the old address stop working. Concerns installs that
  ran in full mode, then in simple mode, and then in full mode again: run the
  command once more after the upgrade. (!5562)

- When the email address of an account changes, the links that were emailed to
  the old address now stop working: password reset and account verification,
  and in full mode also sign-in and unlock. Before, a link that was still open
  could be used after the change. This is so when the owner changes the address,
  when an operator does it with ``bin/ots customers change-email`` or in the
  admin console, and when ``bin/ots customers doctor --repair`` corrects the
  address in the auth database. Ask for a new link at the new address. (!5564)
- In simple mode, a verification link that was emailed before the site ``SECRET``
  was changed no longer verifies the account. Signing in, or signing up again
  with the same address, sends a new link. (!5564)

- A change of email address, and an invitation to an organization, now refuse an
  address that would be stored as a different one. This is the case for a few
  letters outside ASCII, such as ``ß``, which is stored as ``ss``, and the Greek
  ``ς``, which is stored as ``σ``. Before, the link was mailed to the address as
  it was typed, and the account got the other address. A confirmation link for
  such an address that is still open no longer works. An invitation that was
  sent before the upgrade still works until it expires: revoke it if it went to
  such an address. ``bin/ots customers change-email`` refuses these addresses
  too. (!5576)

- In full authentication mode, a completed password reset now also ends the lock
  that follows too many wrong passwords, and starts their count again. Before,
  the new password was refused until the lock ended, up to a day later, or was
  removed with the emailed unlock link. The length of the lock and the number of
  wrong passwords that start it are the same as before. (!5580)

Documentation
-------------

- The generated OpenAPI documents now list the ``429`` answer of the V2 and
  V3 burn routes. A burn with a passphrase counts wrong attempts, as a
  reveal does, and answers ``429`` when the limit is reached. (!5574)

AI Assistance
-------------

- Claude and Codex helped implement, test and review much of this release.
  Claude assisted with the ``onetimesecret-lite`` image, the API and guest
  route settings, sign-in, sign-up, sessions and SSO, invitations and member
  roles, account address changes, custom domain and sender checks, the admin
  area, plan changes and prices, request and rate limits, and what logs and
  error reports show, and prepared these notes. Codex assisted with
  the dashboard, receipt lists and memos, workspaces and their settings,
  Incoming Secrets, billing pages, regional sign-in, and keyboard and small
  screen use. The contributing commits record the details.

`Contribution records <https://gitlab.com/onetimesecret/onetimesecret/-/compare/v0.27.1...v0.27.2>`__.

.. _changelog-0.27.1:

0.27.1 — 2026-12-25
===================

Added
-----

- ``DEMO_MODE=true`` runs an install for testing and demos. New shares and
  receipts are purged every 20 minutes by default (``DEMO_PURGE_INTERVAL``)
  and no form offers a longer lifetime, billing is off, and mail goes only to
  recipient domains listed in ``MAIL_ALLOWED_DOMAINS``. Every process logs a
  warning at boot, and the Colonel overview and ``bin/ots demo status``
  report an overdue purge. See ``docs/operations/demo-mode.md``. (!5177,
  !5214, !5221)
- ``OAUTH_PASETO_CLIENT_IDS`` gives the OAuth clients it lists PASETO access
  tokens. Other clients keep JWT access tokens, and OpenID Connect ID tokens
  remain JWTs. (!5181)
- Custom domain owners can label the Incoming Secrets memo, show senders an
  example and require a reference such as a ticket number. The memo stays
  optional by default. (!5182)
- ``bin/ots customers expire-unverified`` runs the expiry of unverified
  accounts once, for an install without a ``bin/ots scheduler`` process. It
  lists what is due; ``--confirm`` removes it. From cron, export
  ``AUTHENTICATION_MODE``. (!5236)
- ``bin/ots customers prune-unverified-accounts`` (full auth mode) lists the
  accounts 0.27.0 left without a customer record, and deletes them with
  ``--confirm`` so that their addresses can sign up again. (!5236)
- ``bin/ots customers unproven-passwords`` (full auth mode) lists verified
  accounts whose password may not come from the owner of the address, because
  something other than the emailed link opened them: SSO, an invitation, an
  operator or a sign-up without verification. It changes nothing, and its help
  says what the list cannot tell. (!5306)
- ``bin/ots domains inspect-vhost EVENT_ID`` checks an Approximated host after
  a domain verification lost its lock, also when the local domain was removed.
  It changes nothing at the provider. (#4974)
- ``bin/ots domains doctor`` reports ``removal_unfinished`` for a custom
  domain whose removal stopped halfway, with the command that finishes it.
  (!5219)
- Domain verification says whether the result was saved (``persisted``) and
  whether the certificate check was left out, and until when
  (``tls_probe_skipped``, ``tls_probe_retry_at``). ``bin/ots domains remove``
  says when the virtual host stays for another record of the same name
  (``vhost_kept``). (!5229)
- With the receipt page off (``UI_CAPABILITIES_RECEIPT=false``), a generated
  password is shown once below the form, with a copy button. Before, its
  creator never saw it. ``GENERATED_VALUE_DISPLAY_TTL`` applies, and a password
  with a passphrase is not shown. (!5250)

Changed
-------

- **Look for** ``API_ENABLED=false`` **in your settings before upgrading.** It
  now turns the API off: the server answers 404 to every request under
  ``/api``, with any credential. The web UI uses the same API, so nobody can
  create or open a secret in the browser, and account settings and the colonel
  console are off too; those pages show an unavailable notice. Before, the
  setting only marked the API as disabled in the web UI. To keep the web UI in
  use, remove it. Sign-in and sign-out, static pages, ``/health``, billing
  webhooks and the internal ACME endpoint stay available. An uptime monitor on
  ``/api/v2/status`` gets 404. (!5310)
- **Pending accounts now choose their password when they verify their email**
  (full auth mode). A password stored by a 0.27.0 sign-up is replaced then, or
  removed when a passkey, an SSO sign-in or an operator verifies the account.
  After an operator verifies it, the owner chooses one through the password
  reset, which passkey-only and SSO-only installs do not serve. Upgrading keeps
  the stored passwords. To delete those of all sign-ups still pending, stop the
  last 0.27.0 process and run ``bin/ots customers clear-pending-passwords``, as
  a dry run first. That can't be undone. (!5188, !5302)
- **Before rolling back, take the auth schema down** (full auth mode). The
  upgrade records auth schema version 16, and earlier releases refuse to start
  against it. With the 0.27.1 files, run ``bundle exec sequel -m
  apps/web/auth/migrations -M 15 "$AUTH_DATABASE_URL_MIGRATIONS"`` before
  0.27.0 starts, or with ``$AUTH_DATABASE_URL`` when the first is not set. That
  step changes no data. Use ``-M 11`` before 0.26.21, which also drops the
  OAuth tables and the ``accounts`` columns that 0.27.0 added. (!5302)
- **Set** ``SSO_REQUIRE_VERIFIED_EMAIL_DOMAIN=true`` **before upgrading to
  keep the 0.27.0 tenant SSO rule.** In 0.27.0 a new tenant SSO account needed
  an address in a domain the organization had proven. That is now opt-in, for
  the install or for one domain ("Require proven email domains",
  ``require_verified_email_domain``). With both off, a tenant's identity
  provider can create an account for any address the domain's allowlist
  admits, including one the organization does not control; those outside its
  proven domains are logged as ``omniauth_tenant_email_domain_unverified``
  with ``outcome: allowed``. ``bin/ots sso audit-email-domains DOMAIN`` prints
  the rule in effect. See ``docs/authentication/per-domain-sso.md``. (#4734,
  !5225)
- **Check** ``HOST`` **as well as** ``DEFAULT_DOMAIN`` **before upgrading from
  0.26 with custom domains on.** Since 0.27.0 the app refuses to start when
  either is not a usable host. 0.26 skipped an unusable ``HOST``, such as
  ``app:3000``, ``ots.lan:3000`` or ``localhost.localdomain:3000``, beside a
  good ``DEFAULT_DOMAIN``. The boot error names the setting. See ADR-054.
  (!5216)
- **Run a scheduler, or a cron job, to expire unverified accounts.** A
  scheduled job (``jobs.unverified_expiry``: hourly, up to 100 accounts per
  run) replaces the 0.27.0 key TTL. It needs ``bin/ots scheduler`` with
  ``AUTHENTICATION_MODE`` set; otherwise run ``bin/ots customers
  expire-unverified --confirm`` from cron. With neither, unverified accounts
  are kept. Accounts created on 0.27.0 keep their remaining time. (!5196,
  !5236)
- **Clean up sign-ups that expired on 0.27.0.** The job does not find an
  account whose customer record expired before the scheduler's first run. With
  the default period there is none if you upgrade and start the scheduler
  within seven days of deploying 0.27.0. Otherwise, in full auth mode, run
  ``bin/ots customers prune-unverified-accounts`` once, as a dry run first.
  ``bin/ots organizations doctor --all`` lists the leftover default
  workspaces, which this release does not remove; a new account with the same
  address gets no default workspace while one exists. (!5196, !5236)
- **Run** ``AUTHENTICATION_MODE=full bin/ots customers sync-auth-accounts
  --run`` **if the install moved from simple to full mode and has not run it
  since.** SSO now refuses a customer record that has no account in the auth
  database (see Security). The command leaves a row alone when it has an SSO
  identity or names another customer, and counts it as ``Skipped (review)``.
  Look at such a row with ``bin/ots customers diagnose``, then link it with
  ``--link-account ID --run``. ``bin/ots customers backfill-logins`` leaves
  rows with an SSO identity alone too; run it again after linking them. See
  ``docs/authentication/switching-to-full-mode.md``. (!5260)
- **Rotate pending invitations once 0.27.1 serves every request.**
  ``bin/ots migrations rotate-pending-invitations --run`` replaces the links
  of pending invitations and emails new ones. After a failure it prints the
  failed ids; rerun only those with ``--only ID[,ID]``, since a full run mails
  every pending invitation again. Invitations are now resent and revoked by
  membership ID, and API responses no longer include invitation tokens.
  (!5188, !5203)
- With OAuth clients in use, ``/auth/userinfo`` answers 401 to a JWT access
  token issued by 0.27.0, which has no ``grant_id``. This ends within an hour
  of the upgrade. (!5181)
- In full auth mode, a verification link older than its deadline (see
  Security) stops working after the upgrade, and the page offers a resend. A
  resend replaces the previous link once the new email is queued or sent, and
  does not extend the account's lifetime. (!5228)
- **Update log alerts on verification mail.** In full auth mode,
  ``verify_account_key_expired`` is now ``verify_account_key_refused``, and a
  resend without the job queue that fails logs
  ``verify_account_resend_delivery_failed`` (logger ``Auth``). In simple mode,
  a failed email is logged by the job worker or as ``Fallback email delivery
  failed`` (logger ``Jobs``), and ``[signup] Verification email failed``
  appears only when the email could not be handed over. (!5228)
- In simple auth mode, verification emails go through the job queue, so an
  install with ``JOBS_ENABLED=true`` needs its job worker running for them.
  (!5228)
- **Review scripts that read these exit statuses.** ``bin/ots domains
  verify``, also with ``--all``, exits 1 when a check raised an error; an
  unverified domain still exits 0. ``bin/ots domains backfill-ascii-index``
  stops with status 1 while the index is under its former key, and
  ``bin/ots domains doctor --repair`` exits 2 while it reports that key or
  could not check for it. (!5200, !5210)
- List options given more than once add up: ``--only`` of
  ``rotate-pending-invitations``, ``bin/ots worker --queues``, and
  ``--entitlements`` and ``--marketing-features`` of ``bin/ots billing
  products``. A script that repeats one to override an earlier value now gets
  both. (!5227)
- The admin API call that sets a domain's validation strategy requires the
  ``strategy`` parameter. Leaving it out used to clear the strategy; a null or
  blank value still does. (!5200)
- Admin pages (``/colonel``) answer 403 for a colonel account without mailbox
  proof, as the admin API already did, and its menu hides the Admin and
  Preview plan mode items. The answer names the fix, ``bin/ots customers
  verify EMAIL``. Accounts created before 0.27 often need it. (!5160, !5201,
  !5224)
- A verified sender address stays verified and in use while its domain is
  rechecked, and is demoted only when a DNS record is missing or wrong or the
  provider says so. API clients should wait for ``dns_check_completed_at`` and
  ``provider_check_completed_at``, not for the status to change.
  ``last_check_inconclusive`` reports a recheck that got no answer. (!5230)
- Incoming Secrets on a custom domain answers a memo over 50 characters with a
  validation error instead of shortening it. (!5182)
- Verification emails in all languages ask recipients to confirm their address
  and tell anyone who didn't sign up that no action is needed. (!5172, #4975)
- API answers carry a ``reason`` for a verification key that matches no
  pending account (``invalid_verify_account_key``) and for a locked-out
  authenticator code (``otp_locked_out``). The colonel API answer to verifying
  a customer adds ``details.no_sign_in_method``. (!5194, !5201, !5203)
- The Incoming Secrets confirmation on the main site says "Secret submitted",
  as custom domains do, not that the message was delivered. The new text is in
  English until translated. (!5202)
- With "Stay on page" turned on, Generate Password on the homepage opens the
  receipt, where the password is shown. (!5204)
- The domain verification page checks less often the longer setup stays
  pending: from every 10 seconds down to once a minute. (!5217)
- Secret links load less JavaScript before the reveal button appears, and no
  longer download the sender forms and dashboard views. (#4288)

Fixed
-----

*Accounts and sign-in*

- An account that is never verified is removed whole when its period
  (``AUTH_UNVERIFIED_ACCOUNT_TTL``) ends: the customer record, default
  workspace, email index entries and, in full auth mode, the SQL account row
  and verification key. 0.27.0 removed only the customer record, so the
  address could not sign up again without an error. (!5196, !5236)
- A sign-up whose customer record could not be written is undone and answered
  with "Unable to create account". It used to look successful. (!5228)
- In simple auth mode, ``POST /api/account/resend-verification-email`` sends
  the email. It answered ``{"sent": true}`` and sent nothing. (!5228)
- An SSO sign-in that verifies an account also marks the customer record as
  verified, so its owner gets reveal notices and expiration warnings. This
  gives no admin role. Customers verified this way before the upgrade stay
  unverified until an operator confirms the address and runs ``bin/ots
  customers verify EMAIL``. (!5241)
- A first SSO sign-in that fails while the account is being written leaves no
  account or customer record behind, so trying again works. An invitation it
  used is put back unless it was withdrawn, declined, resent or replaced in
  the meantime. If the record cannot be removed, the auth log has
  ``omniauth_created_customer_not_removed`` with the commands to run. (!5260)
- People can approve an OAuth client on the consent page and return to that
  client. Before, the page failed with a server error, and its form was
  refused with a 403, also behind a proxy that sends ``Referrer-Policy:
  no-referrer``. The code returns by redirect unless the client asks for
  ``form_post``. (!5276, !5301)
- A signed-out person who comes from an OAuth client goes to the sign-in page
  and then to the consent page, not to a 404. When the client asks for
  ``openid``, consent always includes it. The consent and error pages match the
  sign-in page. (!5301)
- ``bin/ots customers verify`` and the admin console say when the verified
  account has no sign-in method the install accepts. The admin API names it in
  ``missing_sign_in_method``. (!5203, !5228)
- In full auth mode, un-verifying an account works when only its auth account
  was verified, and un-verifying it or changing its address cancels the
  sign-up deadline, so an account in use is not removed. (!5236)
- An invitation revoked, accepted or declined while it is being resent or
  rotated stays that way, and nobody is mailed. An older link opens nothing.
  (!5203, !5236)
- UserInfo checks the OAuth grant and scopes that issued each bearer token.
  (!5181)
- A verification email held back by ``AUTH_VERIFICATION_EMAIL_WINDOW`` is no
  longer logged as a mail configuration failure. (!5196)
- The verification page offers a new link or sign-in when the link is invalid
  or used, shows which password rule failed, has a show/hide toggle and sends
  one request on a double click. The sign-up form says when the browser lacks
  the passkey support an install needs. (!5194)
- A quoted or empty passkey verification setting no longer makes the browser
  reject the authentication settings. (!5203)
- The two-factor page keeps an accepted factor when the session check fails,
  tells a lockout from a wrong code, and suggests a recovery code only when
  one is left. The code boxes accept browser autofill, arrow keys and typing
  over a digit, and start empty after a rejected code. (!5092, !5201, !5224)
- When linking an SSO sign-in to an account, a wrong password ends the request
  and says how to start over, and only a rejected password marks the password
  field. A connection error offers "Try again". (!5083, !5201)
- After a failed password reset request or password sign-in, focus returns to
  the email field for a correction. (!5290, !5299)
- A sign-in notice or error no longer returns with Back or Forward, and an
  unknown ``auth_error`` name shows the generic error. (!5096, !5201)

*Custom domains and certificates*

- ``bin/ots domains info`` and ``bin/ots domains verify`` show a current
  certificate issuance failure with its reason. (#4969)
- With Caddy on-demand TLS, verifying a domain whose first certificate failed
  leaves out the TLS handshake for 12 minutes after the last failure, since
  each one starts an ACME order that counts toward the CA's limit. The DNS
  checks still run. ``bin/ots domains verify --probe-tls`` runs the handshake
  anyway. (#4969, !5200, !5229)
- Certificate failure counts leave out CertMagic's retries against the Let's
  Encrypt staging CA. (#4969)
- The ACME permission endpoint logs each refused name with its reason, with a
  limit on lines per minute. (#4969)
- When two checks of a domain overlap, the latest TXT lookup decides whether
  ownership is verified, and a check no longer undoes an operator's override
  or a newer result. A check that could not save its result no longer reports
  the domain as verified. (!5193, !5229, !5235)
- Removing a custom domain no longer deletes one given to another organization
  while the removal was stalled, nor a virtual host another record of the same
  name uses. A domain whose removal has started cannot be transferred or
  adopted. (!5219, !5229)
- A failed domain transfer restores the original organization's listing.
  Transfers write only the new owner, so they no longer undo a verification
  result. (#4974, !5210)
- Brand, image and per-domain settings requests that finish after the domain
  was removed or moved write nothing, and saving brand settings no longer
  replaces a verification result. (#4974, !5210)
- Custom domain records with a blank, over-long or missing name can be removed
  and transferred. A datastore error is reported as such, not as a missing
  domain. (!5193)
- ``bin/ots domains verify --all --json`` prints JSON when no domain matches,
  and no longer lists skipped domains under ``ssl_failed``.
  ``vhost_check_skipped`` marks a check that did not read the virtual host.
  (!5193, !5200)
- ``bin/ots domains resolve-collisions --apply`` skips a group with an
  unfinished removal, and ``bin/ots domains doctor --repair`` no longer stops
  with an error when a domain moves during the run. (!5219, !5235)
- The domain verification page shows its first automatic check inline and no
  longer shows an old result or notice beside a new one. (!5217)
- A custom domain whose brand description is blank shows its domain name on
  the sign-in page. (!5220)

*Admin console*

- Changing a domain's verification status, repairing, transferring, removing
  it or setting its strategy asks the operator to type the domain name. Some
  forms asked for the public ID, or for nothing. The override form closes when
  the domain is read again and writes only the flags it names. (!5200, !5217,
  !5223, !5233, !5234, !5235)
- The certificate step follows the last stored certificate result, and
  verifying a domain without an organization says that it was not checked.
  (!5200, !5229)
- Drawers close with Escape or an outside click after a step-up password, and
  focus returns to the button that opened a dialog. (!5234)
- In 29 languages, three domain prompts and the SSO link page's
  wrong-password message gave wrong instructions. They show in English until
  translated again. (!5239)
- ``bin/ots organizations doctor --repair`` replaces an anonymous owner with
  another member recorded as owner, or names the command to run. (!5196)

*Mail*

- SMTP on port 465 works without ``SMTP_SSL``. Before, ``SMTP_TLS=true`` tried
  STARTTLS there and every send timed out. A server that offers STARTTLS on
  port 465 now needs ``SMTP_SSL=false``. (#4977)
- Test emails and ``bin/ots email send`` no longer report a message as sent
  when delivery is off, the recipient is suppressed or the transport only
  writes to the log. One sent through the queue is reported as queued. (!5221,
  !5227)
- A sender DNS lookup that gets no answer, including SERVFAIL and REFUSED, is
  tried again and reported as a timeout, not as a missing record. A provider
  error, or an Amazon SES temporary failure, no longer demotes a verified
  sender. (!5211, !5218, !5230)
- Sender checks end when they are interrupted, over the hourly limit or
  rejected by the queue, instead of staying pending. Results of an earlier
  check, address or organization no longer count, and a SendGrid domain that
  SendGrid calls invalid no longer passes. (!5211, !5218, !5230)
- Email rejected after repeated unfinished deliveries stays in the email
  dead-letter queue, counted as ``lease_refused``, until an operator replays
  or discards it. (!5211)

*Secrets, receipts and Incoming Secrets*

- A secret is created once: a second click or shortcut is ignored while the
  request runs and until the receipt opens. Cmd/Ctrl+Enter works in the
  passphrase box and no longer fires from elsewhere on the page. (!5099,
  !5108, !5111, !5114, !5204)
- Leaving the page while a secret is created no longer pulls you back, and a
  message says that it was created. A failed request returns the focus.
  (!5204, !5224, !5233)
- With the receipt page off (``UI_CAPABILITIES_RECEIPT=false``), the creator
  stays on the page and finds the link in the recent secrets list. Before, the
  form went to a "not found" page. (!5234)
- Switching to Generate Password keeps a Create Link draft and says why the
  button is off. A homepage that offers only Create Link shows one button.
  (!5107, !5204)
- Receipt and burn pages offer "Try again" when they fail to load, never show
  the previous receipt, and report a burn that fails after you leave. A
  receipt opened directly offers a way home, also when it fails to load.
  (!5102, !5195, !5220, #4285)
- Recent secrets lists keep their rows and newer results through a slow or
  unreadable refresh, are requested once, and leave out links and buttons that
  cannot work. (!5087, !5089, !5195, !5207)
- With "Stay on page" on, a guest's recent secrets count down and lose Copy and
  Open when the link expires. (!5258)
- When the dashboard cannot load receipts, it offers a retry that keeps the
  draft, and no longer reports an empty list. (!5292)
- Signed-in lists show expired links as expired without Copy or Open, and show
  when a secret was revealed, burned or expired. (!5264, !5265)
- An open receipt checks the outcome when its countdown ends, and an expired
  one loses its share link, Copy link and Burn. A generated value already on
  screen stays. (#3829)
- A pasted secret over the size limit stays whole in the editor with the limit
  shown, so it can be shortened before sending. This covers Incoming Secrets
  too. (#3632)
- The passphrase error on the home page and dashboard clears as soon as the
  passphrase is corrected or an optional one is removed. (#1706)
- After a rejected passphrase, recipients see the error with focus back in the
  passphrase field. (!5309)
- Arabic and Hebrew messages show punctuation at the correct end of the line
  while a secret is typed and in its plain text and Markdown source. (!5274)
- Memo edits save once, show the new text while saving and keep it after a
  failure. A reference such as ``<CASE-246>``, which would be removed on
  saving, stays in the editor with a note on how to correct it. When the reply
  to a save does not confirm the new text, Enter tries again. (!5097, !5199,
  !5279, !5286)
- Copy buttons confirm only a copy that succeeded, and the manual copy
  instructions scroll into view on short screens. Screen readers find those
  instructions again on return to a revealed secret. (!5101, !5199, !5246,
  !5284)
- Incoming Secrets asks for plain text when a memo contains HTML, reads
  ``"memo": null`` on a custom domain as no memo, and picks up changed memo
  settings. Its form says that the secret was submitted when the confirmation
  page does not open, so it is not sent twice. When the chosen recipient is no
  longer listed, it asks for another and keeps the draft. The reference ID can
  be selected by keyboard when copying fails. (!5202, !5224, !5233, !5234,
  !5289, !5304)
- Create Link and Generate Password accept a listed recipient domain in its
  Unicode spelling, such as ``bücher.example``. (!5303)
- With ``AUTH_ENABLED=false``, guests can create, show, reveal and burn secrets
  through the normal API v2 routes, such as ``POST /api/v2/secret/conceal``.
  Before, these answered 401. A request with an ``Authorization`` header still
  gets 401, even with a valid key, so a proxy must not pass on its own Basic
  header. A session from before accounts were turned off counts as a guest.
  Routes that need an account still answer 401. (#4971)

*Interface and accessibility*

- Receipt times and Help follow the selected language, and the short passphrase
  error is translated into French. Arabic uses the correct unit forms for 30
  minutes and 12 hours. (!5261, !5262, !5282)
- Profile shows the saved default workspace while a change is pending or after
  a failed save, and keeps a workspace selected during a save. Its controls
  fit narrow screens. (!5252, !5285)
- Copying the organization ID no longer saves the settings form. (!5250)
- Workspace settings ask before leaving with an unsaved organization name, and
  keep a name typed while an earlier save finishes. (!5294, #4465)
- Switching workspaces clears the previous member list, and a list that fails
  to load can be retried from the Members tab. (!5307)
- Fields of the secret form point screen readers to their own error message,
  and signed-in receipt lists are no longer described as created in the current
  session. (!5263, #4564)
- Creation forms, recent secrets, long hostnames, the scope selector, the
  language menu, Privacy Options and lock explanations fit narrow and short
  screens. (!5082, !5088, !5100, !5115, !5117, !5125, !5132, !5199)
- The language menu and the creation menu work with the keyboard and close on
  an outside click or Escape. Closing a menu or dialog returns focus to its
  button. (!5109, !5119, !5122, !5127, !5204, !5220)
- Workspace and domain settings can be opened from the switcher with the arrow
  keys and Enter, and each settings action names its workspace or domain.
  (#4564)
- On short screens, tabbing back to correct a passphrase keeps the focused
  controls visible below the error message, and so does Create Link when a
  validation message moves the form. (!5271, !5287)
- Keyboard users can choose an Incoming Secrets recipient with the arrow keys
  and Enter. (!5288)
- After a refused invitation, custom domain or workspace name, focus returns to
  the field to correct, in view on short screens. A failed DNS check, logo
  upload or default workspace change can be retried from the same button.
  (!5291, !5293, !5295, !5296, !5297, !5305)
- Screen readers get correct names and roles for menus, dialogs, sections,
  copy buttons and the memo field, and hear changes to a list without its
  whole contents. (!5088, !5113, !5116, !5130, !5199, !5202, !5204, !5220,
  !5238)
- Custom domains show the same branded receipt however it is opened, keep a
  named home link when a logo fails to load, hide account links when
  navigation is off, and no longer start with an empty band. (!5084, !5090,
  !5098, !5220)
- Logo upload instructions recommend PNG or JPG and no longer mention SVG.
  Footer version links name the product. (!5103, !5104, !5220, !5238)

*Operations*

- The optional feedback cleanup migration removes feedback only from the
  configured Valkey database and counts messages once. (!5186, !5189)
- A placeholder Stripe API key (``nostripekey``, ``CHANGEME``) is treated as
  no key everywhere and is no longer sent to Stripe. (!5216)
- A release tag with any suffix, such as ``v1.2.3-beta1``, moves the ``next``
  image tag and not ``latest``. (!5215)
- The README quick start and the compose files install v0.27.1. In v0.27.0
  they still installed v0.26.14, which ignores ``SMTP_SSL``.

Security
--------

- Viewing the app as a customer from the admin console no longer returns the
  customer's API key, secret links or newly generated secret values. Affects
  v0.26.11 and later. (!5207)
- The OAuth authorize page checks the client and its redirect address before
  anything else. Before, some invalid requests, such as one with
  ``prompt=none``, sent the browser to an address that no client had
  registered. This affects only servers with ``AUTH_OAUTH_ENABLED=true``.
  The server now uses the published ``rodauth-oauth`` 1.7.4 instead of a fork.
  (!5281)
- The OAuth consent page asks for offline access with its own checkbox, which
  starts unchecked. People can sign in to an app without giving it continuing
  access to their data. (!5280)
- Passphrase attempts on a secret are counted before the passphrase is
  checked, so simultaneous guesses cannot exceed the limit. (!5208)
- In full auth mode, a verification link works for
  ``AUTH_UNVERIFIED_ACCOUNT_TTL`` after it was sent, or seven days when that
  is ``0``, and not after the account's unverified period ends. On an install
  without a scheduler, verify or remove an account past its period with
  ``bin/ots customers``. (!5203, !5228)
- A verification link no longer verifies an account that has no customer
  record, such as those 0.27.0 left behind. "Resend verification email" gives
  the account a new record and a link that works. (!5228)
- When an emailed link or an SSO sign-in verifies an account, an API key it
  already had stops working, with the bearer tokens made from it. After an SSO
  sign-in, so does its password, and its other sessions end. This applies
  after the upgrade to every account still unverified. The owner makes a new
  key in the account settings and can reset the password; verification by an
  operator keeps both. (!5228)
- An SSO sign-in verifies an unverified account only when the provider sends
  that account's own address and does not say it is unverified
  (``email_verified: false``, an empty GitLab ``confirmed_at``, Entra ID
  ``xms_edov: false``). Otherwise it is refused, and an operator verifies the
  account with ``bin/ots customers verify``. The same applies to accounts with
  a ``verification_hold``. Verified accounts are not affected. (!5228)
- In full auth mode, SSO treats a customer record without an account in the
  auth database as an existing account, and no longer connects an account to a
  customer record by address. SSO on a custom domain refuses the sign-in.
  Install-wide SSO does too, unless the provider is trusted for email linking,
  does not report the address as unverified, and the record has the address of
  the sign-in. Refused people are told to contact their administrator, and the
  auth log has ``omniauth_blocked_customer_without_account``. Password, passkey
  and emailed-link sign-ins still repair the connection. (!5260)
- When a trusted provider is linked to such a record and the record is not
  verified, its password and API key stop working and its other sessions end.
  The person sets a new password with a password reset. (!5260)
- A provider that is trusted for email linking is not linked to an account
  whose address an SSO sign-in reported as unverified and nobody has proven
  since. The person signs in to the account first, resets the password by
  email, or an operator runs ``bin/ots customers verify``. The auth log has
  ``omniauth_trusted_link_held`` with a ``recorded_hold``. This matters most
  after a change of the install-wide provider. (!5260)
- Confirming an emailed SSO link no longer signs in to, or links, an account
  whose address is not verified. (!5260)
- In both auth modes, resetting or changing a password cancels a pending email
  change, including a request still being processed with the old password. So
  does verifying the account with the emailed link or an SSO sign-in. Request
  the change again afterwards. (!5260)
- Requests for a new verification email are limited to 10 an hour per client
  IP and 30 per address (``VERIFICATION_RESEND_RATE_LIMIT_*``). Behind a
  reverse proxy, set ``TRUSTED_PROXY_ENABLED=true``; without it, all visitors
  share one allowance. (!5228)
- In simple auth mode a sign-up no longer waits for the mail server, which
  told whether an address was registered. (!5228)
- With custom domains on and a local or special-use ``HOST`` or
  ``DEFAULT_DOMAIN``, a request whose ``X-Forwarded-Host`` was refused is no
  longer served as the canonical host. (!5216)
- An open domain verification page no longer keeps an idle session alive.
  (!5217)
- The verification key is removed from the address bar and browser history
  once the page has read it. (!5194, !5201)
- Updated ``jwt`` to 3.3.2 (GHSA-gp6v-qjfx-hrxc), ``omniauth`` to 2.4.3
  (GHSA-hrv3-7rwv-g99h), ``psych`` to 5.5.5 (GHSA-cc8r-2g8f-7gh9,
  GHSA-g66p-mmhj-j648, GHSA-jq8v-72r3-49jr), and ``crass``, ``oj``,
  ``rdoc`` and ``sanitize`` to patched versions. (!5175, !5178, !5179, !5244,
  !5254)
- Updated ``puma`` to 7.2.5, which fixes advisories in request parsing, logging
  and TLS options, and the test-only ``simplecov`` to 1.3.3. (!5312)

Documentation
-------------

- The v2 and v3 OpenAPI descriptions for password generation show that ``{}``
  and ``"secret": null`` request the defaults, and give v3 lifetimes in whole
  seconds. (!5085, !5224)
- The 0.27.0 notes on ``AUTH_UNVERIFIED_ACCOUNT_TTL`` say that the SQL account
  row and the email index entry have to be cleaned up together. (#4970)
- The invitation documents name the ``:id`` management routes. The colonel
  admin guide says that un-verifying an account does not keep a person out,
  and that suspending it does. (!5203, !5228)

AI Assistance
-------------

- Claude and Codex helped implement, test and review much of this release.
  Claude assisted with account verification and expiry, invitations, SSO
  sign-in rules, custom domain checks and removal, sender checks, the admin
  console, demo mode follow-ups, the impersonation and passphrase fixes, and
  the secret, receipt and Incoming Secrets pages, and prepared these notes.
  Codex assisted with demo mode, OAuth access tokens, Incoming Secrets memos,
  virtual host inspection, the feedback migration, the verification email
  translations in 29 languages, dependency updates and the December interface
  fixes. The contributing commits record the details.

`Contribution records <https://gitlab.com/onetimesecret/onetimesecret/-/compare/v0.27.0...v0.27.1>`__.

.. _changelog-0.27.0:

0.27.0 — 2026-12-18
===================

Added
-----

- The v3 API can issue short-lived PASETO bearer tokens when
  ``PASETO_ENABLED=true``. See ``docs/authentication/api-bearer-tokens.md``.
  (#2427, #4871, #4875)
- Organization owners can restrict recipient email, require a passphrase and
  set a maximum lifetime for new secrets. Incoming Secrets supports a
  passphrase requirement and a maximum lifetime too.
- Organization owners with a Stripe customer can open the Stripe Customer
  Portal from the billing overview. Set ``STRIPE_CHECKOUT_HOST`` when using a
  Stripe custom domain. (#4872)
- Secret Activity keeps guest events on an organization's custom domain in
  their own partition (``SECRET_ACTIVITY_MAX_GUEST_EVENTS``, default 10,000),
  stores repeated identical fetches as one row with a count
  (``SECRET_ACTIVITY_COALESCE_WINDOW``, default 3600 seconds, 0 to turn off),
  and also records shares on another organization's custom domain in that
  domain owner's trail.
- A custom domain can have its own validation strategy (ADR-015), set with
  ``bin/ots domains strategy DOMAIN... --set approximated|caddy_on_demand``
  or ``--clear`` (a dry run unless ``--apply``), to move an install off
  ``approximated`` a few domains at a time. ``bin/ots domains doctor`` and the
  domain API report the strategy in effect.
- ``DOMAINS_DNS_TARGET_HOST`` and ``DOMAINS_DNS_TARGET_IP`` set the DNS target
  that the domain setup pages show, for an install behind a CDN or after a
  move off ``approximated``.
- ``APPROXIMATED_VHOST_CLEANUP_TAKEN_OVER`` lets the
  ``remove_orphaned_approximated_vhosts`` chore clean up vhosts for addresses
  this install's own edge has taken over. It deletes only after DNS lookups
  and a recent provider check confirm the takeover.
- Certificate issuance failures appear on the domain page, with a reason and
  a hint, and in the Colonel console. Caddy's ``ots_cert_report`` events
  handler forwards ``cert_failed`` and ``cert_obtained`` to the new internal
  endpoint ``POST /api/internal/acme/events``. See
  ``etc/examples/Caddyfile-example``.
- ``bin/acme-pebble`` and the ``acme-pebble`` CI job test certificate
  issuance end to end against Pebble, with the endpoint mounted and with the
  standalone runner. (!5070)
- Mailkube email delivery: set ``EMAILER_MODE=mailkube`` and
  ``MAILKUBE_API_KEY``.
- ``bin/logship`` sends logs to LogTide, Papertrail, Loki/Grafana Cloud or
  Datadog. Browser error reports and the example Caddy configuration carry
  request IDs. (#4874)
- New rate limits, on by default: failed full-mode sign-ins per client IP
  (``LOGIN_SOURCE_RATE_LIMIT_*``), domain verification
  (``DOMAIN_VERIFY_RATE_LIMIT_*``), invitations
  (``INVITATION_CREATE_RATE_LIMIT_*``) and organization deletion
  (``ORGANIZATION_DELETE_RATE_LIMIT_*``).
- Contact links replace the feedback control when ``CONTACT_URL`` is set, and
  ``GET /feedback`` redirects there on the canonical domain.
  ``PRICING_CONTACT_URL`` sets the pricing page's "need something custom?"
  link.
- Auth database migration 015 adds a ``login`` column and three email
  verification columns to ``accounts``, unused by this release (ADR-051,
  first step). After upgrading, run ``bin/ots customers backfill-logins``
  (a dry run; ``--confirm`` to write). ``bin/ots customers doctor`` reports
  rows it has not reached. An earlier release refuses to start in full mode
  against a database with 015 applied, so migrate the auth schema down with
  this release's files before rolling back past it, including when startup
  fails after migration 015 runs. (#4744)
- ``bin/ots customers list --suspended`` lists suspended accounts with their
  suspension time, oldest first.
- The colonel domain page shows validation steps and the effective strategy.
  Colonels can preview, set or clear a domain's own strategy there. (!5164)

Changed
-------

- **Check** ``etc/billing.yaml`` **before upgrading when billing is on.**
  Install the plan catalog on every web host, or sync every plan in use with
  ``bin/ots billing catalog pull``. Missing plans can block organization
  requests. See ``apps/web/billing/docs/plan-definitions.md``.
- SMTP delivery now honors its configured authentication mechanism. Check
  ``SMTP_AUTH`` before upgrading: ``login`` selects AUTH LOGIN, while
  ``plain`` selects AUTH PLAIN. The default is ``plain``; see
  ``.env.reference`` for supported values. (#4889, #4890)
- Development moved to GitLab:
  https://gitlab.com/onetimesecret/onetimesecret. Issue and merge request
  numbers carry over up to #4956, and GitHub is a read-only mirror. Images
  are published under the same names and tags.
- A v2 or v3 burn request without ``"continue": true`` now fails with 422
  instead of answering 200 and leaving the secret intact. (#4878)
- Secret and receipt identifiers come from the URL path only. Query, form and
  JSON values no longer override them. (delano/otto#285, #4871, #4875)
- ``HEAD`` on v2 and v3 read routes no longer consumes one-time secrets, and
  ``OPTIONS`` on creation routes no longer creates them. (#4866, #4871)
- Organization actions check the acting member's capabilities, not only the
  plan. Missing permissions return 403 ``CapabilityRequired``, and listing
  pending invitations needs organization-wide scope.
  ``bin/ots migrations backfill-capabilities`` previews how existing grants
  map to the new fields. (#3491)
- With ``approximated`` validation, vhosts are created after verification:
  run ``bin/ots domains verify`` after adding the TXT record.
  ``domains create`` no longer accepts ``--cert`` or ``--no-cert``. (#4780,
  #4800)
- Mail with invalid backend configuration stays queued for retry instead of
  going to the dead-letter queue. (#4908)
- Config keys are read as Strings on every load path. Two keys with the same
  String form (``:host:`` and ``host:``) stop boot with a ``ConfigError``,
  and a required setting missing from the loaded config raises an error that
  names it. ``GET /api/colonel/config`` no longer returns the empty
  ``logging`` section. (#3991)
- **Set** ``CONTACT_URL`` **before upgrading if users need a Contact link.**
  It now defaults to empty, and the old ``/feedback`` value is treated as
  unset. The signed-in footer also needs ``WORKSPACE_LINKS=true``. Security
  emails use ``CONTACT_URL`` or ``BRAND_SUPPORT_EMAIL`` for support.
- The README Docker command and the simple Compose stack publish port 3000 on
  loopback only. Use the full stack or a TLS proxy for remote access.
- ``etc/examples/Caddyfile-example`` blocks ``/api/internal/acme`` from public
  routing, and the ACME README recommends the standalone
  ``apps/internal/acme/config.ru`` on loopback. If you mount the endpoint in
  the main process, add the same block to your Caddyfile.
- Existing Secret Activity history moves to the new storage on first access
  and counts toward ``SECRET_ACTIVITY_MAX_EVENTS``. ``bin/ots migrate
  migrations/2026-11-27/20261127_01_migrate_secret_activity_legacy.rb --run``
  moves every organization at once.
- "Remember me" sessions last 30 days, as the sign-in form says, instead of
  14. ``SESSION_ABSOLUTE_TIMEOUT`` still caps them.
- Sharing and password generation enforce a custom domain's saved
  passphrase requirements.
- Secret lifetimes are shown exactly ("1 hour, 2 seconds"), and the secret
  form names the first passphrase rule broken.
- Ruby integrations that partially update a stored ``CustomDomain`` inside a
  surrounding Familia transaction or pipeline now get
  ``Familia::OperationModeError``. Run the partial write separately, or group
  changes in that domain's own ``atomic_write`` block.
- With the custom domains feature on, the app refuses to start when
  ``DEFAULT_DOMAIN`` or ``HOST`` is not a usable host, such as the typo
  ``go.acme.cmo``, and the error names the setting. Before, an unusable
  primary host (``DEFAULT_DOMAIN``, or ``HOST`` when ``DEFAULT_DOMAIN`` is
  not set) let the app start and then refuse sign-in and sign-up on every
  host. An unusable ``HOST`` beside a good ``DEFAULT_DOMAIN`` was skipped
  with an error in the log, and the app kept serving the ``DEFAULT_DOMAIN``
  host; that configuration now stops the boot too. A usable host is a public
  domain, ``localhost``, an IP address, or a name under ``.localhost``,
  ``.test``, ``.example``, ``.local``, ``.home.arpa`` or ``.internal``. See
  ADR-054.
- ``bin/ots billing catalog validate`` warns when a local plan omits the
  ``custom_domains`` entitlement, including legacy plans. With ``--strict``
  the warning fails validation. The check grants no entitlements.
- The English account verification email now reads as a one-time confirmation
  and tells recipients who did not sign up to ignore it. Other locales retain
  their existing translation. (!5165)

Deprecated
----------

- ``Customer#verified?`` and ``Customer#email_verified?`` are now
  ``account_verified?`` and ``verified_by_email_link?``. The old names remain
  as aliases. (!5009)

Removed
-------

- The end-user feedback feature: ``POST /api/v3/feedback``, the
  ``/feedback`` page, form and modal, stored messages, the staff email and the
  Colonel feedback lists. ``FEEDBACK_TO_EMAIL``,
  ``VALKEY_DBS_FEEDBACK``/``REDIS_DBS_FEEDBACK``, ``WORKSPACE_FEEDBACK_URL``
  and ``WORKSPACE_FEEDBACK_ENABLED`` have no effect and log a
  ``CONFIG DEPRECATION`` line until removed. The optional migration
  ``20261129_01_remove_feedback_data`` deletes stored feedback; export
  ``feedback:instances`` first to keep the messages.

Fixed
-----

- Custom domain verification distinguishes confirmed ownership from pending
  routing or certificate setup, and shows the domain as live only after SSL is
  confirmed. (!5161, !5162)
- Confirming TXT ownership clears old DNS warnings. A temporary permissions
  lookup failure no longer prevents a verified domain from reaching the link
  picker. (!5162)
- Escape closes the secret creation action menu. (!5112)
- Secret creation no longer leaves a partial secret and receipt after a
  failed write, and reveal and burn update the receipt atomically. Malformed
  input returns a client error. (#4866, #4867, #4869, #4871, #4873)
- Reveal notices go out for every reveal through any API version, and only
  to verified owners. They and the expiration warning use the custom domain's
  sender where the organization created the secret on its domain, and the
  warning is sent in the owner's language. (!5006)
- The expiration warning skips revealed and burned secrets, no longer misses
  secrets queued behind ones already warned, and never goes to a blank
  address. (!5006, !5009)
- The frontend Sentry client honors ``SENTRY_SAMPLE_RATE`` and related
  settings. It used to send every error event; set
  ``SENTRY_SAMPLE_RATE=1.0`` to keep that.
- ``FAMILIA_SAMPLE_RATE`` now applies to the database command log. (#3991)
- V1 receipt, secret and burn responses build links on the secret's custom
  domain when custom domains are on. (#3991)
- Secrets created through the v1 API, and by guests on a custom domain,
  appear in the organization's Secret Activity.
- Email changes no longer report a reset verification while leaving the
  account verified. (#4935)
- Incoming secrets keep their metadata from the first save. (#4931)
- Customer records recreated at sign-in record where their verification came
  from. ``docs/runbooks/sso-accounts-unverified.md`` covers records that need
  review. (#4892)
- Organization members with invitation access can reach the invitation
  screen, and tenant SSO settings show controls for every domain a member can
  manage. (#3491)
- Mailkube rate-limit cooldowns no longer delay other mail.
- An email, billing event, notification or other background job whose
  worker is killed mid-job (SIGKILL, out of memory) is processed when
  RabbitMQ redelivers it. Before, the redelivery was acknowledged as a
  duplicate, so a password reset email or a billing event, for example, was
  lost. A message whose worker loses its connection mid-job can now be
  processed more than once, so an email can be sent again. Mailkube skips
  the repeat only within 24 hours of the first send, and only if the email
  renders the same. A message whose worker dies on four deliveries in a row
  goes to the dead letter queue: replay it rather than discard it. If it is
  an email, it may already have been sent; a replay sends it again unless
  the backend is Mailkube and the replay renders the same within 24 hours
  of that send.
- A custom domain removed or moved to another organization while a brand
  update, image removal, favicon fetch or verification for it was running is
  no longer written back. It stays removed or with its new organization, and
  a brand update or image removal still running for it answers 404.
  Verification no longer creates a virtual host at the certificate provider
  for a domain already removed, and deletes one it created for a domain
  removed meanwhile. ``bin/ots domains verify --dry-run`` only reads from the
  provider.
- Changes made through ``multi_field_update`` or ``multi_field_fast_write``
  inside a custom domain's ``atomic_write`` block are no longer undone by the
  final save.
- Entitlement changes apply to memberships never materialized.
- The public secret-status batch accepts at most 50 identifiers.
- ``HEAD`` requests to Otto-routed apps return the ``GET`` route's status and
  headers. (delano/otto#294)
- The ACME endpoint admits Caddy over IPv6 loopback. The standalone runner
  boots again and serves ``/api/internal/acme/ask`` and
  ``/api/internal/acme/events``; pass ``-o 127.0.0.1 -p 12020`` to rackup.
  (!5070)
- The Compose quick start restricts an existing ``.env`` before adding
  credentials, and direct Compose commands load it.
- Secret form, dialog and menu fixes: passphrase rules shown and applied
  consistently, banners no longer covering menus, dialogs closing the same
  way, and the Burn link and "Remember me" hidden when turned off.
- The receipt offers manual copying when the browser cannot copy a link.
  (!5072)
- In simple authentication mode, a closed sign-in or sign-up no longer
  answers 500. The forms explain that the action is unavailable, and HTML
  submissions redirect to the home page. This covers custom domains that
  have not opted in.
- With the custom domains feature on, an install whose own host is
  ``localhost``, an IP address or a special-use name such as
  ``onetime.test`` treats that host as its own, so sign-in and sign-up
  follow the install's settings there instead of being closed. Hosts nobody
  configured are still refused. See ADR-054.
- Organization creation, transfers and membership changes reject new grants
  of ownership to anonymous customers. The organization doctor skips
  anonymous candidates and flags existing anonymous owners for manual
  review. (#3927)
- Sender DNS checks explain timeouts and duplicate SPF or DMARC records on
  the affected row. Amazon SES shows DKIM and MAIL FROM results separately,
  including MX and SPF at the same hostname. (#4052)
- Domain doctor reports a legacy ASCII index or its backup and points to the
  rename migration. (#4894)
- An address receives at most one account verification email per hour across
  sign-up and resend paths. Set ``AUTH_VERIFICATION_EMAIL_WINDOW`` to change
  the window (default 3600 seconds). (!5166)
- Unverified new accounts expire from Redis/Valkey after seven days by
  default (``AUTH_UNVERIFIED_ACCOUNT_TTL``; 0 disables expiry). In full auth
  mode, sign-up or resend for an expired address can keep failing until the
  SQL account row and the Redis/Valkey email index entry are cleaned up
  together. (!5166, #4970)

Security
--------

- **Check the webhook signing secret before upgrading when Stripe is
  configured.** Billing webhooks now reject blank or placeholder signing
  secrets. Verify that ``webhook_signing_secret`` in the effective
  ``billing.yaml`` resolves to the endpoint's ``whsec_`` value. An environment
  variable alone is insufficient unless the YAML references it; see
  ``etc/examples/billing.example.yaml``. A missing secret prevents startup,
  but the auth migrations may already have run (see Added).
- **Check your proxies before upgrading.** otto 2.13 reads the client IP
  from ``X-Forwarded-For`` from the right, so a client can no longer steer
  rate limits, bans and the admin gate with a forged header. Every proxy in
  front of the app must be trusted: list a CDN or load balancer with a public
  address in ``TRUSTED_PROXY_CIDRS``. Where clients have private addresses,
  the edge must overwrite the header. A request with no client IP is denied
  by the admin gate and shares one ``no-client-ip`` rate-limit bucket. See
  ``docs/deployment/trusted-proxies.md``. (delano/otto#292)
- **Check** ``FEDERATION_SECRET`` **before upgrading.** Billing federation
  now matches a workspace by its sole active owner's verified account email,
  and no stored hash matches. Follow "Roll out verified-mailbox federation"
  in ``docs/development/data-migrations.md`` in every region. Its backfill
  moves federated workspaces that cannot be matched to the free plan, and
  does not restore them. (!5017)
- **Plan tenant SSO domain proof before upgrading.** New tenant SSO accounts
  require a proven email domain. See
  ``docs/authentication/per-domain-sso.md``. (#4734, #4755)
- **Expect one more sign-in on installs that switched from simple to full
  mode.** Full mode now refuses a signed-in session without a Rodauth
  account. Only the simple-mode sign-in writes such a session, so users still
  signed in from before the switch sign in again once. Sessions that Rodauth
  signed in are not affected.
- **Suspend suspended accounts again if you run the OAuth provider.**
  Suspending an account now revokes the OAuth grants it gave, but accounts
  suspended before this release keep theirs until they are suspended once
  more. ``bin/ots customers list --suspended`` lists them. Run
  ``bin/ots customers suspend EXTID --yes`` for each in the server's
  environment, with its ``AUTHENTICATION_MODE`` and ``AUTH_DATABASE_URL``.
  With the shipped compose files::

      for extid in $(docker compose exec -T app bin/ots customers list --suspended | awk '$1 ~ /^ur[0-9a-z]+$/ { print $1 }'); do
        docker compose exec -T app bin/ots customers suspend "$extid" --yes
      done

  The command refuses to run when simple mode is in force only because
  ``AUTHENTICATION_MODE`` is not set. It exits non-zero when the revocation
  fails, and when it could not check the grants: the auth database has no
  ``oauth_grants`` table (``bin/ots`` does not run the auth migrations, so
  another database is usually empty), or no auth account matches the
  customer. A customer with no auth account has no grants. The console has
  no suspend action for a suspended account.
- **Review custom-domain SSO settings after upgrading.** Changing a domain's
  SSO settings now needs an organization-wide membership, but settings a
  domain-scoped member saved before the upgrade stay in effect, and the
  identity provider they name decides sign-in for the whole organization.
  Domain-scoped memberships come from tenant SSO sign-ins on a domain with
  ``grant_org_scope`` off. Have an org-wide owner check every custom domain
  that has SSO settings: the provider and its issuer (for SAML, the IdP
  entity ID, SSO URL and certificate) and ``grant_org_scope``, and change or
  delete what they did not intend. The server log records each change as a
  ``[DOMAIN_SSO_CHANGE]`` line naming the domain, the organization and the
  actor. ``bin/ots sso audit-email-domains DOMAIN`` lists the domain's SSO
  identities outside the organization's proven email domains. See
  ``docs/authentication/per-domain-sso.md``.
- **Run** ``bin/ots memberships doctor --all`` **without** ``--repair``
  **first.** ``--repair`` now removes a membership whose domain scope points
  to a deleted domain, and records the removal in the audit trail, where it
  used to clear the scope and so made the member org-wide. An organization's
  last owner is reported for manual repair instead. If automation runs
  ``--repair``, run the doctor once without it and read the report.
- **Check colonel, admin and staff accounts after upgrading.** System roles
  now require mailbox proof. Use ``bin/ots customers doctor --all`` to find
  accounts lacking proof; confirm each address with its owner, then run
  ``bin/ots customers verify EMAIL``. See
  ``docs/authentication/per-install-sso.md``. (#4735, #4754, #4914)
- The OpenID Connect provider asserts ``email_verified: true`` only for
  accounts with mailbox proof, and no longer takes claim values from the
  ``claims`` request parameter. ``bin/ots customers verify`` gives an
  account mailbox proof; for an invited account, run ``unverify`` first.
  (#4735)
- A full-mode sign-up for a registered address gets the same response as a
  new one and changes nothing. The server log event
  ``registration_blocked_redis_conflict`` is now
  ``registration_duplicate_customer_record``.
  ``bin/ots customers diagnose EXTERNAL_ID``, run with
  ``AUTHENTICATION_MODE=full``, names the cause.
- ``Referrer-Policy`` is ``strict-origin`` on every response and document.
  Secret paths never leave in a ``Referer``, and SSO sign-in no longer fails
  with 403. (#4542)
- The README Docker quick start no longer publishes Redis without a password.
  Installs made from the old recipe should restart Redis with
  ``--requirepass`` and without ``-p 6379:6379``, and treat data held while
  the port was open as possibly read.
- V1 ``HEAD`` on receipt routes returns 405, so a link preview cannot use up
  the creator's one view. (#4871)
- The internal ACME permission endpoint answers only a direct call from the
  local Caddy, with no forwarding header. ``/health`` refuses forwarded
  requests from untrusted proxies.
- Rotating ``SECRET`` retires bearer tokens signed with the old key, and
  encrypted writes stop when the stored key verifier differs from the running
  ``SECRET``. No PASETO key is derived from a ``SECRET`` under 32 characters.
- Passwordless passkey sign-in requires user verification, passkey
  re-authentication checks the origin exactly, and an expired MFA challenge
  ends the session.
- Logs redact reset keys, invitation tokens, SSO link handles and
  email-change tokens. The Colonel DLQ view hides auth mail bodies. Support
  bundles drop log excerpts and are readable only by their creator.
- The v1 API refuses Basic auth from a suspended account, with the response
  a wrong token gets; unsuspending restores access with the same token. The
  development-only ``dev_`` Basic auth strategy refuses one too.
  (GHSA-7266-mq6v-gjjm)
- In full mode, a suspended account can no longer use a session that Rodauth
  signed in without the app's own sign-in step: one started by an email
  verification link, or one waiting for its second factor.
  (GHSA-7266-mq6v-gjjm)
- Suspending an account revokes the tokens it granted through the OAuth/OIDC
  provider, and suspending it again reruns the revocation. Unsuspending does
  not restore them: the relying party asks for consent again. The CLI, the
  colonel suspend action and the audit event report how many grants were
  revoked, or that the revocation failed, which makes ``bin/ots customers
  suspend`` exit non-zero and the console show a warning.
  ``bin/ots customers suspend`` refuses to run when simple mode is in force
  only because ``AUTHENTICATION_MODE`` is not set (on a simple-mode install,
  export ``AUTHENTICATION_MODE=simple``), and exits non-zero when it could
  not check the grants. The grant revocation and the Rodauth session check
  above find an account without an ``external_id`` by its email, as sign-in
  does. (GHSA-7266-mq6v-gjjm)
- In full mode, the simple-mode sign-in, sign-up and password reset handlers
  under ``/auth`` answer 404 and the simple-mode reset logic refuses. A path
  that reached them only after decoding skipped full mode's second factor,
  lockout and session revocation. A signed-in session without a Rodauth
  account is refused (see the upgrade note above).
  (GHSA-75xm-v358-9rw4)
- A request whose decoded path (``%2f``, ``%2e``, backslashes, ``..``
  segments) belongs to a different mounted application than the path as sent
  gets 400, as does a path over 4096 bytes or one whose decoded forms keep
  changing or grow far beyond its own size. (GHSA-75xm-v358-9rw4)
- CSRF exemptions, the ``/health`` private-address check, the colonel host
  and network allowlists and the read-only guard on an impersonating session
  apply to every decoded form of the path. (GHSA-75xm-v358-9rw4)
- A member scoped to one custom domain sees and can choose only that domain
  as the domain context, in the bootstrap data and through
  ``update-domain-context``. The DNS widget token gives such a member the
  install's answer for a sibling domain, and adding a domain needs an
  org-wide membership (403). Domains of archived organizations are no longer
  listed or accepted as the domain context. (GHSA-76f4-cqvj-7mvh)
- A domain's SSO settings list only the verified email domains the member
  can access. Creating, changing or deleting them needs an organization-wide
  membership (403); reading them, testing the connection and running
  diagnostics stay available, and diagnostics report activation as
  ``not_permitted`` for a domain-scoped member. A site operator acting
  without a membership is not refused. Settings saved before the upgrade
  stay in effect (see the upgrade note above). (GHSA-76f4-cqvj-7mvh)
- SSO token exchanges now reject cross-origin redirects after the ``oauth2``
  2.1.0 update (GHSA-h4fh-g8xf-8255). ``webauthn`` 3.4.5 fixes passkey origin
  validation and unsafe CBOR decoding (GHSA-97v8-p42x-qfhv,
  GHSA-g35w-vq7x-8qcv).
- Simple authentication performs the same password-hashing work for new and
  duplicate signups. (#4967)

Documentation
-------------

- ``docs/runbooks/sso-accounts-unverified.md`` covers verification holds that
  customer diagnostics report but don't repair. (#4892)
- The Caddy examples use ``permission http <url>`` instead of the deprecated
  ``ask <url>``.
- Plaintext Redis transport is recorded as an accepted risk
  (RISK-2026-08-14-L07). Use ``rediss://`` with ``REDIS_REQUIRE_TLS=true``
  for a remote Redis.

AI Assistance
-------------

- Claude and Codex helped implement, test and review much of this release,
  including the capability checks, sharing controls, feedback removal,
  notification fixes, Mailkube cooldowns, redelivered background jobs,
  custom domains removed or moved mid-request and the security fixes, and
  helped prepare these notes. Claude fixed and tested the reported v1 suspended
  account, full-mode core sign-in and domain-context gaps, found and fixed
  the related gaps in suspension, path normalization and domain scope, and
  reviewed the changes with independent review agents. Claude also traced the
  simple-mode sign-in and sign-up 500, matched configured hosts by name
  (ADR-054) and drafted the billing catalog warning; Codex reviewed those
  and helped with the organization ownership checks, sender DNS hints,
  domain doctor check, signup hashing change and Stripe test fixtures. The
  contributing commits record the details.
- Codex helped with custom domain verification in !5162. Claude helped with
  the domain notices, colonel validation controls and verification emails.

`Contribution records <https://gitlab.com/onetimesecret/onetimesecret/-/compare/v0.26.21...v0.27.0>`__.

.. _changelog-0.26.21:

0.26.21 — 2026-11-23
====================

Fixed
-----

- Organization owners can open the selected organization's billing portal.
  (!4998)
- Organization members no longer see the owner-only Invoices tab. (!4998)

Security
--------

- Updated Ruby dependencies: ``rack`` 3.2.8 for GHSA-5v64-555j-wjxm, and
  Loofah, Nokogiri, Puma, Sanitize, rack-protection, OmniAuth and the
  Rodauth fork, among others. (!4998)

AI Assistance
-------------

- AI assistance helped review security updates and billing paths.

`Contribution records <https://github.com/onetimesecret/onetimesecret/compare/v0.26.20...v0.26.21>`__.

.. _changelog-0.26.20:

0.26.20 — 2026-11-22
====================

Security
--------

- Updated the bundled Ruby runtime to 3.4.13 for
  `GHSA-34m4-m9fh-gqp5 <https://github.com/ruby/ruby/security/advisories/GHSA-34m4-m9fh-gqp5>`__.
  Source installations should install Ruby 3.4.13 before setup. (!4990)

AI Assistance
-------------

- Codex assisted with updating and validating the Ruby pins and preparing
  the release.

`Contribution records <https://github.com/onetimesecret/onetimesecret/compare/v0.26.19...v0.26.20>`__.

.. _changelog-0.26.19:

0.26.19 — 2026-10-24
====================

Added
-----

- Custom domain homepages support IPv4/IPv6 allow and deny lists for
  anonymous secret creation, not whole-domain access control. Workspace
  editing is opt-in and requires an entitlement. See
  ``docs/operations/custom-domain-policies.md`` for setup, scope and proxy
  requirements. (#4757, #4834)

- Custom domain signup allowlists can automatically admit the domain's
  base domain: ``secrets.acme.com`` can admit ``@acme.com``. This is opt-in
  and requires an entitlement; see
  ``docs/operations/custom-domain-policies.md`` for setup. (#4756)

- Custom domain SAML settings can import IdP settings from a metadata
  URL, with a preview before saving. This does not enable automatic
  certificate refresh. See ``docs/authentication/per-domain-sso.md``.
  (#4850)

- Added cleanup commands for closed accounts and interrupted closures.
  After upgrading, follow ``docs/development/data-migrations.md`` to run
  ``customers prune-closed-accounts`` before ``customers finish-closures``.
  Both preview by default. Export required audit records before deleting;
  set ``AUTHENTICATION_MODE`` explicitly before confirming closure cleanup.
  (#4819, #4830)

- Administrators can set a member's default organization with
  ``bin/ots customers set-default-org`` or ``bin/ots memberships add --default``
  (both require ``--apply``), or through Colonel. See command help and
  ``docs/operations/colonel-admin-guide.md``. (#4858)

Changed
-------

- Account closure and administrative purges now delete authentication
  accounts and their authentication audit history. Signing up again creates
  a new account. Existing closed accounts need the cleanup procedure in
  ``docs/development/data-migrations.md``. (#4819)

- Interrupted account closures are reported by customer diagnostics and
  completed before a subsequent signup. See
  ``docs/development/data-migrations.md`` for repair and cleanup. (#4830)

- Organization CLI commands replace ``--list``, ``--show`` and ``--check``
  with ``list``, ``show ORG`` and ``doctor --all``. Replace ``add-member``
  with ``bin/ots memberships add``. The ``org`` and ``organization`` aliases
  remain supported; see command help for arguments and options. (#4858)

- **Update CLI automation:** selected write commands now preview unless
  given ``--apply`` and no longer prompt. Piped confirmations do not apply
  changes; ``customers change-email`` requires explicit ``--apply`` even
  with ``--yes``. Filtered organization listings require ``--run`` for
  results. Check command help for execution flags; this change does not
  apply to every mutating command. (#4858, #4861)

- Colonel supports password elevation, expired admin-session renewal and
  organization membership management. See
  ``docs/operations/colonel-admin-guide.md``. (#4858)

- Updated Rodauth from 2.45 to 2.48. Signed-in users now receive 403 on
  login, signup and account-verification routes rather than switching
  accounts. Sign out before using a verification or magic link for another
  account. Password reset is unaffected. (#4822, #4840)

- Frontend routes load on demand, with automatic reloads after failed loads
  suppressed while one-time values are displayed. Custom asset integrations
  must replace ``.vite/manifest-admin.json`` with ``.vite/manifest.json``.
  See ``docs/adr/adr-046-bootstrap-state-ordering-contract.md``. (#4846)

- Translations load on demand, with a fallback notice if loading fails.
  ``?locale=`` now also changes signed-in pages for the browser session
  without changing the account preference. Page titles and language tags
  follow language switches. (#4846)

- Receipt and burn responses omit share links for consumed or unavailable
  secrets. Clients must handle nullable ``share_path`` and ``share_url``,
  absent v2/v3 ``secret_identifier``, and empty or absent v1 ``secret_key``.
  A burn may return 404 after destroying the secret if its receipt
  disappears during the request. (#4835)

- SAML configuration rejects unresolved EntityID placeholders such as
  ``{tenantid}``. Replace them with the actual tenant EntityID before
  saving or enabling SAML. See ``docs/authentication/per-domain-sso.md``
  and ``docs/authentication/per-install-sso.md``. (#4850)

- The domain signup-config API reports ``uses_allowlist``;
  ``requires_allowlist`` remains as a deprecated alias. (#4756)

Removed
-------

- Removed the deprecated model-level ``secret_key`` field; no data
  migration is required. The v1 API response field is unchanged. (#4835)

- Retired the ``email.message.schedule`` queue and its publisher. Delete
  the queue once no running process publishes to it; see
  ``lib/onetime/jobs/queues/maintenance.md``. (#4844)

Fixed
-----

- Fixed expiration-warning delivery when jobs are enabled and replaced
  broken warning links with links to recent secrets. Previously queued
  warning payloads are no longer accepted. (#4844)

- Signed-out visitors return to the requested internal page after signing
  in. POST requests are excluded as return destinations. (#4844)

- Simple-mode email verification works without an existing session, and
  v1 API verification no longer returns a server error after success.
  (#4831, #4832)

- Secret confirmation forms display errors without a passphrase and keep
  their submitting state during requests. (#4842)

- Passkey signup now completes required email verification and pending
  subscription activation when ordinary account verification is disabled.
  Fixed verification with MFA enabled, including recovery-code creation.
  (#4829, #4837, #4840; onetimesecret/rodauth#3)

- Burn responses return the updated receipt state across v1, v2 and v3.
  V1 receipt reads return complete ``metadata_url`` and ``receipt_url``
  values. (#4835)

- Domain signup settings accept unrelated PATCH updates without rejecting
  the stored allowlist. Colonel validates changes while permitting invalid
  configurations to be disabled or repaired. (#4756)

- Regional language fallbacks, including ``de-AT``, ``fr-CA`` and
  ``pt-BR``, work in the browser. (#4846)

- Server-rendered pages preload fewer fonts, and custom-domain canonical
  and social URLs use the served host and public port. (#4859)

- Secret, receipt and incoming-confirmation pages discourage search
  indexing and use neutral social previews. (#4859)

- Purging or closing an account no longer refuses, with
  ``default_workspace_mismatch``, a member who joined an organization through
  SSO on its custom domain. Removing a member clears their default
  organization when it names the organization they left; values left by
  earlier removals are cleared by ``bin/ots customers doctor --all --repair``.
  (#4860, #4862)

Security
--------

- The v1 receipt API and burn previews no longer expose incoming secret
  keys or share links to receipt holders, including submitting guests.
  (#4835)

AI Assistance
-------------

- Claude Fable 5.1 — homepage network rules, base-domain signup, account
  closure, authentication upgrades, expiration warnings, sign-in return
  paths, frontend code splitting and route-load recovery.
- Claude Opus 5.5 — interrupted closure recovery, receipt and burn responses,
  verification and passkey recovery codes, domain rule validation,
  configuration controls and local frontend builds.

`Contribution records <https://github.com/onetimesecret/onetimesecret/compare/v0.26.18...v0.26.19>`__.

.. _changelog-0.26.18:

0.26.18 — 2026-10-17
====================

Added
-----

- Added ``bin/ots domains resolve-collisions`` to plan duplicate-domain
  cleanup. Applying deletes duplicate settings and branding without merging
  them. Stop domain writers and snapshot the datastore first; follow
  ``docs/runbooks/custom-domain-ascii-index-backfill.md``. (#4807)

- Production builds print a self-XSS warning in the browser console.
  (#4804)

Changed
-------

- **Before starting this release**, migrate the renamed custom-domain
  ASCII index with web, workers and scheduler stopped. Follow
  ``docs/runbooks/custom-domain-ascii-index-backfill.md`` for the migration
  command and validation. Update scripts from ``backfill-canonical-index``
  to ``backfill-ascii-index`` and regenerate older collision plans. (#4807)

- Customer purge commands are renamed: ``purge-one`` becomes ``purge``
  for one account; the former bulk ``purge`` becomes ``purge-inactive``.
  Update scripts: ``purge --older-than`` is rejected; use
  ``purge-inactive --older-than DURATION`` to preview and add ``--purge``
  to delete. (#4806)

- Domain-removal JSON and Colonel API responses replace
  ``reasserts_survivor`` with ``sender_cleanup``; update response consumers.
  Failed sender cleanup does not undo domain deletion and needs manual
  provider cleanup. See ``docs/development/domain-sender-lifecycle.md``.
  (#4798, #4814)

- Lettermint sender cleanup distinguishes missing domains from other
  provider errors and includes API error codes in logs. (#4814)

Fixed
-----

- Custom-domain lookups no longer serve records indexed under a different
  name. Check existing drift with ``bin/ots domains doctor --all``. (#4798)

- Deleting a custom domain no longer removes another record's name-index
  entries or permits a concurrent save to recreate the deleted domain.
  (#4798)

- Reduced datastore work during preflight for single-account customer
  purges. (#4806)

- SendGrid domain listings are read to the last page, and sender domains
  match case-insensitively. (#4814)

- Cancelling an organization switch at the unsaved-changes prompt keeps the
  current organization, edits and domain list. (#4802, #4809)

AI Assistance
-------------

- Claude Opus 5.5 assisted with the production browser-console self-XSS
  warning and multi-architecture container build configuration.

`Contribution records <https://github.com/onetimesecret/onetimesecret/compare/v0.26.17...v0.26.18>`__.

.. _changelog-0.26.17:

0.26.17 — 2026-10-15
====================

Added
-----

- Opt-in Markdown secrets with live preview, syntax highlighting and a raw
  source view. Enable ``MARKDOWN_ENABLED=true``; the API accepts
  ``display_type: markdown``. Rendering strips remote-loading content and
  shows links as non-clickable text. With Markdown disabled, new Markdown
  secrets are rejected with 422 and existing ones display as plain text;
  re-enabling restores their rendered view. Generated passwords stay plain
  text.

- Generic OIDC supports ``client_secret_basic`` (default) and
  ``client_secret_post`` through the domain SSO form or platform
  ``OIDC_CLIENT_AUTH_METHOD``. Test Connection warns about methods the IdP
  does not advertise. Existing configurations are unchanged; see
  ``docs/authentication/per-domain-sso.md``. (#4764)

- "Check saved configuration" diagnoses domain SSO settings, provider
  discovery, SAML certificates and Entra client secrets. Entra credential-probe
  results omit secrets, tokens and Microsoft error text; audit records omit
  provider messages. Checks default to 10 per customer per hour
  (``SSO_DIAGNOSTICS_RATE_LIMIT_*``). The Entra secret field also warns about
  entering a Secret ID instead of its Value. A passing check does not confirm
  sign-in works; complete a real sign-in after setup or credential rotation.
  See ``docs/runbooks/sso-credential-health.md``.

- Domain SSO settings show the latest sign-in outcome and failure step,
  retaining the last success alongside later failures. Records expire after
  90 days without a sign-in. Diagnostics and outcomes support all 29 locales.

- ``bin/ots domains backfill-canonical-index`` repairs missing domain-name
  index entries; ``bin/ots domains doctor --all`` reports missing entries
  and duplicate names. For pre-v0.26.14 domains, preview the backfill, then
  stop all domain-writing application processes and snapshot the datastore
  before applying it. Follow the
  `v0.26.17 backfill runbook <https://github.com/onetimesecret/onetimesecret/blob/v0.26.17/docs/runbooks/custom-domain-canonical-index-backfill.md>`__.
  (#4780)

Changed
-------

- Tenant SSO failure logs include the domain id for troubleshooting.

- Orphaned domain records require explicit operator adoption through
  ``bin/ots domains create``, ``repair --org-id``, ``transfer`` or the
  Colonel API. Adoption preserves settings, branding and receipts but
  resets ownership verification and issues a new TXT challenge.

- Under ``approximated`` and ``caddy_on_demand``, unverified custom domains
  now return 404 and cannot be used for new links. Keep TXT verification
  records published; losing verification also stops serving unless a
  Colonel override keeps it verified. ``passthrough`` still requires only
  registration to an organization; orphaned records are never served.

  **Before upgrading**, run ``bin/ots domains verify --all`` and
  ``bin/ots domains orphaned``; resolve unverified or orphaned domains still
  in use. After changing ``validation_strategy``, re-run verification before
  accepting traffic. ``DOMAINS_SERVE_UNVERIFIED=true`` temporarily restores
  prior serving behavior for organization-owned domains and warns at boot.
  See ``features.domains`` in ``etc/defaults/config.defaults.yaml``.

- Domain SSO configuration moves from a dialog to a dedicated settings page.
  Existing ``?modal=sso`` links redirect there, and navigation warns before
  discarding unsaved changes.

Fixed
-----

- Leaving domain DNS setup stops widget background activity and ignores
  late responses instead of raising errors.

- Platform and custom-domain Entra sign-in no longer corrupt client secrets
  containing ``+`` or ``%`` during token exchange. No configuration change
  is needed; generic OIDC and SAML are unchanged. (#4764)

- Unicode subdomains can be registered and verified using A-label TXT
  records. Excessively deep names or oversized TXT record names return a
  validation error instead of a server error. (#4780)

- Concurrent domain-configuration edits preserve unrelated changes,
  validate against current settings and produce accurate audit records.
  Conflicting updates return ``conflict`` rather than overwriting newer
  settings. (#4764)

- Email sender checks no longer apply stale results after an address change
  or recreate deleted settings. Provisioning and deletion are coordinated
  to avoid orphaned sender domains at the mail provider; overlapping
  removals return ``conflict``. (#4764)

- The optional ``jobs.maintenance.index_rebuild`` job no longer reports
  false mismatches or damages indexes when ``auto_repair`` is enabled. If
  earlier repair runs affected indexes, run the corrected repair and review
  its report; conflicting entries require manual resolution. The job remains
  off by default. See ``jobs.maintenance.index_rebuild`` in
  ``etc/defaults/config.defaults.yaml``.

- Domain and membership doctor commands correctly detect and remove stale
  collection entries; ``--repair`` reports actual removals. Customer purge
  reports recognize Stripe billing through organization membership.

- Switching domains warns before discarding unsaved settings. Domain-page
  headers fit their content and mobile screens, and localized SSO dates no
  longer produce doubled punctuation.

- Customer purges resume after organization deletion left legacy membership
  references, without a separate doctor repair. Organization deletion also
  cleans up those references; remaining dependent data still blocks purging.

Security
--------

- Removed CSP nonces from bootstrap payloads to reduce exposure through
  HTML injection. (RISK-2026-08-14-M08)

- Container builds pin ``yq`` to v4.52.4 and verify architecture-specific
  SHA-256 digests before installation. (RISK-2026-08-14-M12)

- DNS setup sanitizes remote provider instructions, removing executable
  markup and automatic remote loads. If sanitization is unavailable,
  instructions display as plain text. (RISK-2026-08-14-M09)

- Guest recent-secret lists no longer persist direct secret-link identifiers
  in browser tab storage; older cached identifiers are removed on load. After
  reloading, guests copy links from the receipt page instead. Receipt links
  remain stored and can still retrieve share links. (RISK-2026-08-14-M10)

- Magic-link and verification-resend requests no longer reveal missing,
  ineligible or recently mailed accounts through distinct response errors.
  **API clients:** ``POST /auth/email-login-request`` and
  ``POST /auth/verify-account-resend`` no longer return ``no_matching_login``
  or "recently sent" errors; success does not confirm delivery. Eligibility
  and resend windows still apply, and invalid or throttled requests can
  still fail. Unsupported email locales fall back, and invalidly encoded
  parameters on available Rodauth routes return 400 before account lookup.
  (RISK-2026-08-14-M03)

- Magic-link requests are rate limited by default: 30 per masked client-IP
  bucket and 90 per submitted address per hour, with a one-hour lockout.
  Passwordless ``POST /auth/login`` shares these limits; verification resend
  still has no per-source limit. Configure
  ``site.authentication.email_login_request_rate_limit`` using
  ``EMAIL_LOGIN_REQUEST_RATE_LIMIT_*``; follow the limit constraints in
  ``etc/defaults/config.defaults.yaml``.
  (RISK-2026-08-14-M04)

  **Before upgrading behind a reverse proxy**, configure trusted client-IP
  resolution or visitors share the proxy's rate-limit bucket. Enabling
  ``TRUSTED_PROXY_ENABLED=true`` also requires safe forwarding-header
  handling: default filter mode requires the edge to overwrite
  ``X-Forwarded-For``. See ``site.network.trusted_proxy`` in
  ``etc/defaults/config.defaults.yaml`` and ``etc/examples/Caddyfile-example``.
  Opt out with ``EMAIL_LOGIN_REQUEST_RATE_LIMIT_ENABLED=false``.

- Opt-in datastore TLS enforcement with ``VALKEY_REQUIRE_TLS=true`` or
  ``REDIS_REQUIRE_TLS=true``. Boot then requires ``rediss://`` or
  ``valkeys://`` with no ``ssl`` query parameter. Plaintext remains allowed
  by default, with boot notices graded by host. See ``redis.require_tls``
  in ``etc/defaults/config.defaults.yaml``. (RISK-2026-08-14-L07)

- Customer self-service email-change confirmations, workspace deletions and
  domain test emails use the Colonel security audit sub-trail (newest 1,000,
  seven days) rather than crowding out operator entries. Colonel-initiated
  workspace deletions and test emails remain in the operator trail. Events
  are also emitted to the ``ColonelAudit`` log stream; longer retention
  requires external collection. Test recipients are obscured. See
  ``docs/architecture/audit-logging.md``.

- Domain sender test emails default to 10 per customer per hour across all
  their domains, including colonels, followed by a one-hour lockout. The form
  reports the wait after a 429. Configure ``SENDER_TEST_EMAIL_RATE_LIMIT_*``
  in ``etc/defaults/config.defaults.yaml``.

AI Assistance
-------------

- Claude, including Opus 5.5 and Fable 5.1, assisted with Markdown secret
  creation, previews, rendering and link presentation.

- Claude Opus 5.5 assisted with email sign-in and verification, magic-link
  request limits, guest receipt storage, DNS widget handling, datastore
  transport configuration, container builds and console logging.

- GPT-6-Astra was credited in the commit for Entra token-exchange
  diagnostics and guidance.

- Greptile feedback informed mobile SSO settings layout and coordination
  of custom sender deletion and provisioning.

`Contribution records <https://github.com/onetimesecret/onetimesecret/compare/v0.26.16...v0.26.17>`__.

.. _changelog-0.26.16:

0.26.16 — 2026-10-11
====================

Added
-----

- GitLab (gitlab.com) as a platform SSO provider. Configure
  ``GITLAB_CLIENT_ID`` and ``GITLAB_CLIENT_SECRET``; custom-domain SSO does
  not support this provider. Use generic OIDC for self-managed GitLab.
  (#4727, #4733)

- Default-workspace selection on the Organizations page and in account
  preferences. Members of multiple organizations can choose where a new
  session starts, including members who own no organization. Saving also
  switches the current workspace. The account-preferences setting is hidden
  on custom domains. (#4701, #4709)

- ``bin/ots org unarchive ORG [--run]`` previews or restores an archived
  organization and records the applied change in the audit log. Previously
  archived organizations are not restored automatically. For tenant
  organizations that archived themselves, deploy this release before following
  the `0.26.16 repair procedure <https://github.com/onetimesecret/onetimesecret/blob/v0.26.16/docs/runbooks/sso-self-archived-organization.md>`__;
  it excludes personal workspaces archived in favor of another organization.
  (#4717, #4723)

- Scheduler liveness, next-run times and latest job results on the Colonel
  Jobs page and through ``bin/ots scheduler status``. (#4729)

- Individual dead-letter message inspection, replay and discard in the
  Colonel Jobs page and CLI. CLI replay and discard accept ``--id``;
  ``--max-scan`` searches beyond the default 500-message bound. (#4729)

- Selected housekeeping chores and billing entitlement materialization can
  run from the Colonel Jobs page, with record limits, confirmation and audit
  records. Entitlement materialization also supports preview. (#4729)

- A Colonel Schemas page for checking JSON payloads against the
  application's API schemas. (#4700)

Changed
-------

- Tenant SSO no longer archives a customer's previous personal workspace
  when making the domain's organization their default. The previous
  workspace remains available; an explicit default pointing to another
  joined organization or an owned non-default workspace is preserved.
  (#4717, #4724)

- Simple-mode password sign-in, Colonel step-up, re-authentication and first
  second-factor setup now renew the session id before granting access. If
  the old session cannot be ended, the operation does not complete. Simple
  sign-in starts a fresh session and returns a new CSRF token; the web app
  adopts renewed sessions without a page reload. (#4466, #4708)

- Homepage ``matching_cidrs`` now supports full IPv4 and IPv6 precision,
  including /32 and /128. Review configured ranges narrower than /24 or /48
  before upgrading: previously ignored entries now take effect.
  ``mode: external`` hides the homepage secret-creation form for matching
  visitors; it does not restrict API access. IP privacy still masks the
  client address seen by the application. See
  ``etc/defaults/config.defaults.yaml``. (#4056, #4704)

- Authenticated requests share one read of organization memberships,
  reducing datastore calls without caching memberships between requests.
  (#4711)

- Email-delivery test messages now explain their purpose to the recipient
  without exposing the provider or sending machine's name. Feedback emails
  link to the user's organizations, and Colonel customer, organization and
  domain links consistently use public ids. (#4700)

Removed
-------

- ``bin/ots domains migrate-sso`` and its bulk SSO migration operation.
  Customers still join a domain's organization through tenant SSO sign-in;
  the default-workspace behavior is described above. (#4717, #4725)

Fixed
-----

- Members of multiple organizations now get the workspace switcher.
  Accepting an invitation switches to the joined organization, and the
  default label and sign-in fallback no longer mistake another owner's
  default workspace for the customer's own. (#4701)

- Billing, entitlement grants, organization-creation quotas and Colonel
  plan displays now resolve the workspace the customer owns, rather than
  another owner's default workspace they joined. The quota counts owned
  organizations, not every membership. Explicit checkout or portal requests
  for an organization the caller does not own remain refused. (#4710)

- Tenant SSO sign-in no longer archives the organization being joined when
  its owner also uses it as their default workspace. (#4717, #4723)

- First SSO sign-in now succeeds when the provider sends a mixed-case email
  address, including Entra guest addresses containing ``#EXT#``. New SSO
  accounts store lowercase addresses, and sign-in uses the account's stored
  customer link before falling back to email lookup. First-time provisioning
  rejects addresses whose canonical lowercase form would be changed by
  Unicode case folding. (#4726, #4730)

- Existing mixed-case SSO account emails can be repaired with
  ``bin/ots customers normalize-emails``. Review the preview before applying
  with ``--confirm``; skipped and errored rows require review. For a
  ``:partial`` result, run ``bin/ots customers doctor <extid>`` before
  retrying. See ``docs/development/data-migrations.md`` for batching and
  unresolved repairs. (#4726, #4731)

- Tenant SSO email-domain allowlists now match Unicode and A-label forms
  of internationalized domains interchangeably. Entries without an exact
  A-label form are rejected when saving the configuration. (#4736, #4751)

- SSO errors now distinguish a missing email claim (``missing_email``) from
  a malformed address (``invalid_email``). First-time provisioning requires
  a usable email; an already-linked platform identity can still sign in
  without a callback email. (#4728, #4738)

- Newly issued magic sign-in links on PostgreSQL and SQLite expire after
  15 minutes instead of the database's 24-hour default. Resending within
  that window does not extend the original deadline; existing key rows are
  not rewritten. (#4703)

- Re-authentication that cannot save its proof after renewing the session
  returns ``503 reauth_not_recorded`` with ``session_rotated: true``. The
  app adopts the renewed session instead of reloading at its next refresh.
  (#4708)

- Customer purge accepts eligible accounts with completed migration
  metadata, supported legacy creator identifiers or non-live billing
  history. Live subscriptions, unresolved migration state and ambiguous
  ownership still block deletion. In full authentication mode, a retained
  closed account no longer blocks signing up again with the same email
  after customer cleanup. (#4700)

- Customer field-reserialization and organization creator-backfill chores
  no longer overwrite unrelated fields changed since the record was loaded.
  (#4729)

- Colonel account diagnostics stop the per-IP lockout scan after five
  seconds and report an incomplete check rather than timing out on large
  databases. (#4700)

- Signing in after a Colonel session expires returns to the admin
  application instead of a customer-app not-found page. (#4712)

- Confirmation dialogs in Colonel customer, domain and session drawers no
  longer close the drawer and clear the selected record when clicked.
  (#4753)

Security
--------

- Domain-scoped members can no longer use ``scope=domain`` to list another
  domain's receipts, or access the organization-wide receipt list and secret
  activity trail through the ``audit_logs`` entitlement. (#4712)

- Opt-in trusted-provider SSO email linking no longer links an existing
  account when the provider explicitly reports an unverified email or its
  verification claim cannot be read. For GitLab, missing email confirmation
  also prevents automatic linking. See
  ``docs/authentication/per-install-sso.md``. (#4702)

- Full-page navigation validates destinations after URL normalization,
  rejecting paths that normalize into an external-authority form. (#4719)

Documentation
-------------

- Added an operator-approved Entra claim-checking runbook at
  ``docs/runbooks/sso-entra-claim-smoke-test.md``. It distinguishes missing
  email claims from missing mailboxes and records only sanitized claim
  presence and type. (#3499, #4738)

AI Assistance
-------------

- Claude Opus 5.5 assisted with magic-link expiration, trusted-provider
  email linking and homepage CIDR matching.

- Claude Fable 5.1 assisted with rejected-host organization-scope
  diagnostics and operator documentation.

- Copilot feedback informed organization archive and restoration fixes,
  repair guidance, and re-authentication session handling.

`Contribution records <https://github.com/onetimesecret/onetimesecret/compare/v0.26.15...v0.26.16>`__.

.. _changelog-0.26.15:

0.26.15 — 2026-10-07
====================

Added
-----

- Opt-in ``PUBLIC_HOST_REWRITE`` (``site.network.public_host_rewrite``) for
  proxies that rewrite ``Host`` to the origin target. Mounted applications
  then see the classified public hostname from ``X-Forwarded-Host``.
  It is off by default; see ``docs/operations/proxy-authority-header.md``.
  (#4223, #4623)

- Delivery events for outbound email and webhook notifications, with queue
  hand-off tracked separately from worker results. ``bin/ots notifications
  deliveries`` filters the bounded event feed and shows daily totals with
  ``--counts``. Provider bounces, complaints and suppressions remain on the
  email deliverability pages. (#4479, #4633)

- Implicit TLS/SMTPS delivery with ``SMTP_SSL=true``. This disables STARTTLS
  but does not change the configured port; set the provider's implicit-TLS
  port explicitly, usually ``SMTP_PORT=465``. (#4662)

- Optional file logging alongside the console through the logging config's
  ``destinations`` block, with separate destination levels and formatters.
  File logging is off by default; an unopenable file stops boot. (#4683)

Changed
-------

- Proxies must send one ``X-Forwarded-Host`` value or preserve ``Host``.
  ``Apx-Incoming-Host`` and ``X-Original-Host`` no longer select the public
  hostname; comma-separated ``X-Forwarded-Host`` falls back to ``Host``.
  **Before upgrading**, update proxies that rely on those headers or append
  forwarded hosts. The Colonel host gate still checks conflicting headers.
  See ``docs/operations/proxy-authority-header.md`` and
  ``etc/examples/Caddyfile-example``. (#4384, #4622)

- Forwarded port and scheme headers are now accepted only from trusted
  proxies. **Before upgrading**, configure ``site.network.trusted_proxy``
  for a TLS-terminating proxy connecting from a public address, or set
  ``ASSUME_HTTPS=true``; otherwise requests can appear as HTTP, preventing
  Secure session cookies and producing HTTP authentication URLs.
  ``X-Forwarded-Port`` must contain one port from 1 through 65535.
  Forwarded ``ws`` and ``wss`` schemes normalize to HTTP and HTTPS.
  (#4223, #4623)

- Custom-domain ownership verification is stored in ``ownership_verified``;
  existing ``verified`` values remain readable and the API retains
  ``verified`` as an alias. Rolling back requires copying current values
  back after stopping this version's processes; follow the
  `v0.26.15 rollback procedure <https://docs.onetimesecret.com/en/self-hosting/upgrading-v0-26-15#rollback>`__.
  (#4654)

- Pending tenant SSO sign-ins expire after ten minutes. Sign-ins already
  in progress when this release is deployed must also be restarted.
  (#4610, #4617)

- Canonical-host workspace loading no longer fails when the custom-domain
  index is unavailable. Failed custom-domain lookups are not retried within
  the same request. (#4220, #4620, #4670)

- Authentication routes consistently return a domain-unavailable ``503``
  when the custom-domain record cannot be read. Starting SSO returns to
  sign-in with that message instead of redirecting to an identity provider.
  (#4668, #4675)

- Archived organizations are no longer selected through
  ``O-Organization-ID``, remembered workspace selection or a custom domain;
  organization loading falls back to the default workspace. (#4565, #4661)

- Failed email deliveries can be retried through the dead-letter queue
  instead of being skipped as duplicates. **Duplicate emails are possible**
  if a provider accepted a message before reporting an error, or automatic
  replay cannot confirm publication or complete acknowledgement. (#4479)

- Invalid email payloads and queue messages with invalid JSON, a non-object
  body or an unsupported schema version go to the dead-letter queue rather
  than being dropped or left unacknowledged. The automatic auth-email DLQ
  job still discards malformed messages that cannot identify an original
  queue. (#4479)

- Region and jurisdiction icons now depict the selected region rather than
  its continent. Explicitly configured jurisdiction icons are unchanged.
  (#4626)

Removed
-------

- The development-only ``DOMAIN_CONTEXT_ENABLED`` and ``DOMAIN_CONTEXT``
  variables, ``development.domain_context_enabled`` config key and
  ``O-Domain-Context`` header. Remove them from local setups and use the
  custom domain as the request host instead. (#4220, #4621)

Fixed
-----

- Workspace selection survives page reloads, direct URL navigation and a
  reload overtaking the selection request. The switcher stays available
  after selecting a workspace the user does not own, and settings links
  appear only for owners and admins. (#4565, #4661)

- Organization invitations send admins to settings and members to the
  dashboard. Role-guard redirects now explain the required access or that
  access could not be confirmed, without replacing an existing notice.
  (#4566, #4659, #4667)

- Pages whose application bundle never starts show a reload/support notice
  after 30 seconds instead of spinning indefinitely. Bundle download or
  startup failures show the failure notice immediately. (#4596, #4666)

- Email delivery events distinguish skipped or log-only delivery from sent
  mail. Email-change delivery status also reports ``skipped`` when no message
  was dispatched. Mail modes with surrounding whitespace select the intended
  transport. (#4479, #4643, #4644)

- Rejected queue messages no longer remain unacknowledged, and concurrent
  processing no longer mixes message identifiers or schema checks. Invalid
  email templates are not retried; favicon timeouts can be retried once.
  (#4479, #4644)

- Manual CLI and Colonel DLQ replay no longer skips messages as duplicates.
  Failed messages stay queued; an unconfirmed commit stops replay and
  reports an unknown outcome. See ``lib/onetime/jobs/README.md`` for retry
  behavior and duplicate-delivery risks. (#4479, #4644)

- Automatic auth-email DLQ replay retains messages when replay fails or the
  destination queue is missing, and progresses past deferred messages
  instead of blocking each batch. Messages marked replayed by the previous
  version wait at most an hour before retry. See
  ``lib/onetime/jobs/README.md`` for recovery behavior and duplicate-delivery
  risks. (#4652, #4653, #4656)

- DLQ listing and lookup visit messages beyond the first without repeating
  it. Inspection retains messages but may change their order. (#4650, #4651)

- Organization entitlement changes propagate to existing memberships;
  partial updates report affected memberships and reconciliation guidance.
  (#4655)

- Unlimited plan limits no longer become zero when imported or read from
  cached ``Infinity`` values. (#4655)

- Blank mail settings no longer prevent provider-specific environment
  credentials from being used. Amazon SES falls back to ``AWS_REGION``
  rather than treating the default transport placeholder as a region.
  Synchronous email delivery preserves the recipient's locale. (#4655)

- With background jobs disabled, sender-domain verification performs the
  provider check and settles its status. An empty DNS-record list no longer
  counts as successful verification. (#4655)

- Account language changes persist across authenticated page navigation.
  (#4655)

- Revealed and burned receipts retain those statuses after the secret's
  expiry instead of appearing expired or expiring soon. (#4655)

- Email addresses accepted by the server, such as
  ``first&last@company.com``, no longer prevent app initialization or
  organization member and invitation lists from loading. (#4655)

- The legacy ``/account/billing_portal`` URL forwards to the
  organization-aware billing portal. (#4655)

- ``ASSUME_HTTPS=true`` remains effective after removing untrusted scheme
  headers. Forwarded hosts containing userinfo are refused instead of
  being misread or falling back to another host. (#4223, #4623)

- Production console backtraces are limited to 20 lines by default.
  ``BACKTRACE_LINES`` changes the limit; ``0`` keeps full backtraces.
  Exception objects, file logs and Sentry reports retain full backtraces.
  Configured logger-category levels, including ``Chores`` and ``CLI``, now
  take effect. (#4683)

Security
--------

- Custom-domain images are validated by content rather than declared MIME
  type. SVG uploads are refused and existing SVG images are no longer
  served; replace affected logos and icons with supported raster images.
  (#4649)

- Authentication emails use tenant links and branding only when the
  recipient's active membership authorizes that domain; otherwise they use
  the canonical host. Raw request hosts are no longer a fallback when no
  verified tenant or configured canonical origin exists. Configure
  ``site.host`` for canonical links; see
  ``docs/operations/proxy-authority-header.md``. (#4648, #4223)

- Domain-limited organization memberships are enforced for every workspace
  selection path, including behind Host-rewriting proxies. Unregistered
  public hosts receive no organization context, and a failed tenant-domain
  lookup does not bypass the scope check. (#4225, #4670, #4672)

- Behind Host-rewriting proxies, origins matching an unclassified public
  host are refused before the application runs. (#4669, #4673)

- Duplicate session cookies are refused before session loading, and cookie
  clears target the public host even behind Host-rewriting proxies. A
  signed-in browser's ``/api/`` requests still require CSRF tokens when an
  ``Authorization: Basic`` header is also present; API-key-only clients are
  unaffected. (#4223)

- Custom-domain sign-up restricted to a domain allowlist refuses sign-ups
  when that list is empty or unreadable instead of allowing every domain.
  (#4655)

- Application request logs redact secret and receipt capability paths,
  including debug traces; lifecycle and receipt-list error logs expose
  fewer identifiers and exception details. External proxy access logs still
  need their own redaction configuration. (#4647)

AI Assistance
-------------

- Claude Fable 5.1 assisted with custom-domain availability, workspace and
  invitation handling, proxy Origin handling, and account-lockout tests.

- Claude assisted with public-host rewriting, entitlement retries,
  sender-domain verification and account language preferences.

- Claude Opus 5.5 assisted with regional jurisdiction icons and names.

- Copilot and Greptile feedback informed host and workspace fixes.
  Greptile feedback also informed entitlement retries and API
  authentication documentation.

`Contribution records <https://github.com/onetimesecret/onetimesecret/compare/v0.26.14...v0.26.15>`__.

.. _changelog-0.26.14:

0.26.14 — 2026-09-30
====================

Added
-----

- SAML 2.0 single sign-on for the platform and custom domains, off by
  default. Existing SAML installations must set ``SAML_ENABLED=true``
  before upgrading or SAML sign-in stops. SAML requires a host-only,
  Secure session cookie with ``SameSite=Lax`` or ``None``; IdP-initiated
  sign-in and single logout are not supported. See
  ``docs/authentication/per-install-sso.md``,
  ``docs/authentication/per-domain-sso.md`` and
  ``docs/authentication/saml-policy.md`` for setup and supported options.
  (#4450, #4604)

- Domain refresh can use spare batch capacity to recheck recently added,
  edited or checked domains that remain unverified or unresolved.
  ``jobs.domain_refresh.dns_propagation_window`` defaults to ``24h``;
  set it to ``'0'`` to disable.

- Added a dry-run-first housekeeping chore to remove orphaned Approximated
  virtual hosts after changing validation strategy. Switching strategies
  does not remove these billable hosts. See
  ``lib/onetime/domain_validation/README.md`` for cutover prerequisites,
  cleanup commands and deletion safeguards.

- Successful ``POST /auth/create-account`` responses now include
  ``next_action``: ``verify_email`` when email verification is required,
  or ``sign_in`` when the account can sign in immediately. #4576

- Credential rejection responses now include ``code`` and ``code_scope``
  fields, with ``code_scope`` set to ``credential``. These distinguish
  invalid or suspended credentials, invalid API keys, and locked or
  unverified accounts. #4469

Changed
-------

- Unusable platform SAML settings no longer prevent per-domain SAML routes
  from registering when organization SSO is enabled. The misconfigured
  platform provider stays hidden. (#4450)

- An SSO ``email_verified`` claim containing any ``false`` value now leaves
  the account unverified, including array-valued SAML attributes. (#4450)

- Domain refresh now checks all custom domains in pages of ``batch_size``
  instead of repeatedly checking only the newest batch. See
  ``lib/onetime/domain_validation/README.md`` for refresh timing,
  scheduler requirements and capacity tuning.

- Custom-domain verification feedback, API responses, CLI output and logs
  now distinguish failed, indeterminate, expired and overridden checks
  from successful verification.

- ``caddy_on_demand`` now requires a matching TXT challenge to verify
  custom-domain ownership. Existing domains without that record lose
  verification when checked, preventing new certificate authorization and
  features that require verification, including SSO. Publish the TXT record
  shown on the domain verification page or configure a Colonel override
  before upgrading. Without scheduled refresh, run
  ``bin/ots domains verify --all`` after upgrading and periodically
  thereafter. See ``lib/onetime/domain_validation/README.md`` for upgrade
  and strategy-cutover guidance.

- ``caddy_on_demand`` now reports DNS resolution and TLS certificate status.
  The application host needs outbound DNS and TCP 443 access to custom
  domains. See ``lib/onetime/domain_validation/README.md`` for probe
  limitations and network troubleshooting.

- Verified domains with indeterminate TXT checks now lose verification if
  another check is still indeterminate after a seven-day confirmation
  window. The window starts with the first indeterminate check; Colonel
  overrides are exempt. Never-confirmed domains under ``caddy_on_demand``
  can lose verification on their first check. See
  ``lib/onetime/domain_validation/README.md`` for confirmation rules.

- Bulk domain verification now uses strategy-specific pacing: 0.5 seconds
  for ``approximated``, no pause for ``caddy_on_demand`` or ``passthrough``.
  Explicit ``jobs.domain_refresh.rate_limit`` or CLI ``--rate-limit`` values
  still override this, including an existing ``rate_limit: 0.5`` setting.

- Install-wide OIDC sign-in now reports ``sso_issuer_mismatch`` when
  ``OIDC_ISSUER`` does not exactly match the discovery document's issuer.
  Per-domain Test Connection reports the configured and discovered issuers
  and rejects discovery documents larger than 256 KiB. See
  ``docs/authentication/per-install-sso.md`` for troubleshooting. #4513

- Full authentication mode requires auth-database migration 011 for
  remembered sessions. It runs automatically at web-process boot; installs
  applying auth migrations manually must apply it before starting this
  version or session verification fails.

- Familia migration execution now checks dependencies and records successful
  single-migration runs as well as batch runs. Failed or partial runs exit
  non-zero without being marked applied. Applying or rolling back requires
  ``--run``; use ``--dry-run`` to preview pending migrations. See
  ``docs/development/data-migrations.md`` for commands and boot-time
  migration caveats.

- Duplicate session cookies are rejected with ``403`` and cleared by
  default, requiring a fresh session. Set
  ``MIDDLEWARE_COOKIE_TOSSING=false`` to disable this protection.

- Session-verification outages now return ``503`` with ``Retry-After: 5``
  instead of ``401``, without ending the session. Coded ``401`` responses
  now include a ``WWW-Authenticate`` challenge. Update outage alerts that
  count ``401`` responses and ensure intermediaries preserve origin ``503``
  bodies. See ``docs/authentication/session-consistency-rollout.md``.
  (#4469)

- Signed-in sessions now have a default 30-day absolute lifetime in both
  authentication modes, regardless of activity. Remembered sessions expire
  sooner, after 14 days. Configure ``SESSION_ABSOLUTE_TIMEOUT`` in seconds;
  ``0`` disables the absolute bound.

Removed
-------

- Removed the response-header isolation middleware in favor of Otto 2.11's
  per-request error responses, preserving protection against session-cookie
  leaks. The ``otto`` dependency now requires ``~> 2.11``. (#4547)

- Removed ``had_valid_session`` from ``GET /bootstrap/me`` and page
  hydration. Clients must use ``auth_status`` instead; session-verification
  outages are reported as ``auth_status: "unavailable"``. (#4468)

Fixed
-----

- Approximated DNS lookup failures no longer immediately revoke custom-domain
  verification. The application falls back to its own DNS resolver, retaining
  existing verification within the confirmation window when the result
  remains indeterminate. An unknown Approximated status also no longer
  clears stored resolving status. See
  ``lib/onetime/domain_validation/README.md`` for fallback rules.

- Colonel verification overrides now survive subsequent failed checks until
  removed by an operator or replaced by successful TXT verification.

- Custom-domain pages under ``caddy_on_demand`` now show TXT setup,
  verification controls and DNS targets for this installation rather than
  Approximated proxy targets. Status badges distinguish pending verification,
  pending certificates and unknown SSL status.

- Newly added custom domains now receive their first check when the
  verification page opens under ``approximated`` and ``caddy_on_demand``.

- Unicode and equivalent punycode names now identify the same registered
  custom domain for incoming requests and certificate authorization. The
  alternate spelling can no longer be registered as a separate domain.

- Domain validation strategy aliases and mixed-case settings now produce
  canonical strategy names in frontend payloads, so domain pages show the
  correct setup and verification controls.

- "Remember me" now gives sign-ins a fixed 14-day session lifetime in both
  authentication modes, subject to shorter configured session limits.
  Remembered sessions appear on the sessions page and remain revocable.
  ``AUTH_REMEMBER_ME_ENABLED=false`` disables the feature.

- Fixed SSO and transactional email URLs behind proxies that send a doubled
  ``Host`` header. URLs now use the verified custom domain or a configured
  canonical host, including its configured non-default port. (#4517, #4499)

- Custom-domain SSO is now available only while ownership is verified,
  including callbacks for sign-ins started before verification expired.
  SSO settings still show callback URLs and SAML identifiers so the provider
  can be configured before verification. #4579

- In full mode with ``AUTH_VERIFY_ACCOUNT_ENABLED=false``, web signup no
  longer fails with "logins do not match" and sends new accounts to sign-in.
  #4572, #4576

- In simple mode, signup with automatic email verification now sends new
  accounts to sign-in instead of prompting for an email that is never sent.
  #4576

- Selected plans and internal redirects now carry through sign-in after
  signup. #4576

- Completing second-factor authentication in full mode now rotates the
  session ID. Sign-in is refused if the old session cannot be ended.

- SQLite URL redaction now preserves file paths containing ``:`` or ``@``
  and displays ``sqlite::memory:`` correctly. (#4450)

Security
--------

- Platform SAML is restricted to its configured platform host, even when
  platform SSO fallback is enabled. Custom domains must configure their own
  SAML provider; remove their ACS registrations from the platform IdP. See
  ``docs/authentication/per-install-sso.md``. (#4450)

- The example Caddy configuration removes query strings and redirect locations
  from logs. Apply equivalent filtering to deployed ingress logs when enabling
  SAML; see ``docs/authentication/saml-callback-transport.md``. (#4450)

- Pinned ``ruby-saml`` to an exact version and added dependency-advisory
  checks to pull requests. (#4450)

- SSO failure diagnostics are limited to bounded, single-line messages,
  preventing identity-provider response text from forging or flooding
  authentication log lines. (#4450)

- Semantic Logger now redacts URI credentials and whole query strings from
  supported log-event fields across all appenders. Ordinary query parameters
  are also removed; email addresses remain unchanged. See
  ``lib/onetime/log_scrubber.rb`` for coverage and limits. Direct
  stdout/stderr output and Sentry reports use separate paths.

- ``bin/ots status`` now masks query strings in SQLite
  ``AUTH_DATABASE_URL`` values instead of printing them in full. (#4450)

Documentation
-------------

- Added platform and per-domain SAML setup guides and provider-registration
  guidance. See ``docs/authentication/per-install-sso.md`` and
  ``docs/authentication/per-domain-sso.md``. (#4450)

- Corrected ``apps/internal/acme/README.md`` to remove the unsupported
  ``check_verification=false`` parameter.

- Added ``docs/development/data-migrations.md`` to explain migration and
  maintenance mechanisms, migration state and record-write behavior.

AI Assistance
-------------

- AI-assisted implementation and regression testing of SAML review fixes. (#4450)

`Contribution records <https://github.com/onetimesecret/onetimesecret/compare/v0.26.13...v0.26.14>`__.

.. _changelog-0.26.13:

0.26.13 — 2026-09-22
====================

Added
-----

- Signed-in organization members can connect an existing account to their
  custom domain's SSO provider from Connected Identities after re-authenticating
  on that domain. No operator configuration is required. (#3849, #4427)

- JSON ``401`` responses for refused sessions now include stable ``code`` and
  ``code_scope`` fields. #4462
- Clients can mark timer-driven ``GET`` and ``HEAD`` requests with
  ``X-Session-Activity: passive`` so they do not extend the inactivity deadline.
  #4455

- Full authentication mode now supports Sign in with Apple for platform
  accounts, but not custom-domain SSO. See the Apple setup and session-cookie
  requirements in ``docs/authentication/per-install-sso.md``. #4447

Changed
-------

- Idle dashboard tabs now sign out at the configured inactivity deadline;
  background refreshes and refused requests no longer keep sessions active.
  #4455
- Tabs reload once and show a message when a session ends, is revoked, or is
  replaced elsewhere. Unsaved secrets receive a navigation warning. #4464, #4465
- Session logs now use ``session_handle`` instead of ``session_id`` and omit
  ``redis_key``. Update affected log queries, alerts, and dashboards. #4461
- Authentication and otherwise uncached API responses now send
  ``Cache-Control: private, no-store``. #4461, #4470
- Deploy this release's backend and frontend together. Mixed versions can
  temporarily degrade session handling. See
  ``docs/authentication/session-consistency-rollout.md``. #4463

- Colonel now rejects malformed related passkey origins and origins owned by
  another organization with a field-specific validation error. Enter complete
  origins such as ``https://host``, not bare domains. #4421

- Ordinary duplicate sign-ups now log
  ``registration_blocked_existing_account`` at info; alerts on
  ``registration_blocked_auth_db_conflict`` now indicate an auth database and
  customer datastore mismatch.

- Diagnostics remain disabled under ``RACK_ENV=test`` unless
  ``DIAGNOSTICS_ENABLED_IN_TEST=true``. Playwright-managed servers also disable
  diagnostics unless ``E2E_DIAGNOSTICS_ENABLED=true``.
- ``bin/ots diagnostics sentry doctor`` now accounts for
  ``DIAGNOSTICS_ENABLED_IN_TEST`` under ``RACK_ENV=test``.

- PostgreSQL deployments whose runtime role cannot alter the auth schema must
  configure ``AUTH_DATABASE_URL_MIGRATIONS`` or apply the passkey migrations
  before upgrading. See ``docs/authentication/per-install-sso.md``. #4414

- Account purges now stop before deletion when an owned workspace retains
  resources or has inconsistent ownership, membership, migration, or contact
  indexes. Resolve reported blockers or run ``ots customers doctor`` before
  retrying. #4440, #4443
- Default-workspace provisioning conflicts now return ``409`` and stop retrying
  on each sign-in. Use ``ots customers diagnose`` to inspect conflicts;
  ``ots customers doctor --repair`` repairs only eligible index conflicts.
  See ``docs/runbooks/ownerless-workspace-email-index-collision.md`` for
  resolution steps. #4443

- Auth0 installations now use the generic OpenID Connect provider. Configure
  the ``OIDC_*`` settings using ``docs/authentication/per-install-sso.md``;
  keep the trailing slash in ``OIDC_ISSUER``. #4512

Deprecated
----------

- The bootstrap field ``had_valid_session`` is deprecated and scheduled for
  removal in #4468. Use ``auth_status`` instead; see
  ``docs/authentication/customer-session-failure-matrix.md``.

Fixed
-----

- ``bin/ots customers doctor --repair`` now preserves deliberately unverified
  SSO customers and reports them for manual verification. #3973

- Colonel organization and billing views now handle numeric subscription period
  end values; missing or malformed values no longer render as invalid dates.

- Logout and session revocation now prevent in-flight requests from restoring
  an ended session or its cookie.
- Repeated session-verification failures no longer sign the user out.
- Colonel now reports ``allowed_signup_domains`` validation errors against the
  correct field.

- The first save of a domain's sign-in configuration now retains its related
  passkey origins. #4421

- A logging failure during an ordinary SSO callback no longer causes the
  sign-in to be rejected as an invalid Connect attempt. #4431

- Concurrent sign-ups using SQLite no longer fail with ``database is locked``.
- ``ots status`` and auth database migrations now accept multi-host PostgreSQL
  URLs.
- ``/auth`` now returns retryable ``503`` responses when the auth database is
  busy or its connection pool is exhausted, instead of a generic ``500``.

- Concurrent and ordinary duplicate sign-ups now return the same response on
  SQLite and PostgreSQL. Responses no longer disclose whether an existing
  account is verified.

- ``pnpm run dev`` now regenerates hydration schemas before starting, preventing
  stale schemas from causing development responses to fail. ``pnpm run
  schemas:rhales:generate`` works again.

- Validation errors in Colonel's domain configuration editor no longer disrupt
  form spacing.

- Opening ``/recent`` directly now loads receipts, and dashboard status refreshes
  now send their scheduled requests.
- Custom-domain lists now reload after signing out or switching accounts in the
  same tab.

- Tabs no longer reload because of unrelated session-snapshot anomalies
  separated by a network failure or a long interval.

Security
--------

- SSO customers remain unverified when their provider rejects email verification
  or the ``email_verified`` claim cannot be read.

- Raw session IDs have been removed from logs because they could be replayed as
  session cookies. Use ``session_handle`` for correlation instead. #4461
- Sessions awaiting a second factor can access only MFA challenge and status
  routes and logout; other protected routes return ``401``. #4453

Documentation
-------------

- Added ``docs/runbooks/sso-accounts-unverified.md`` for detecting and repairing
  unverified SSO customer records after an upgrade.

- Added ``docs/authentication/customer-session-failure-matrix.md`` for session
  refusal behavior and troubleshooting. #4452
- Added ``docs/authentication/session-consistency-rollout.md`` for deployment
  and staging guidance. #4463

- Documented purge preflight behavior in
  ``docs/architecture/deleting-an-account.md`` and added the
  ``ownerless-workspace-email-index-collision`` runbook. #4443

AI Assistance
-------------

- Claude assisted with planning, implementation, review, and browser testing
  for the auth session consistency work in #4451.
- GPT-6.1-Sol for trimming changelog entries


.. _changelog-0.26.12:

0.26.12 — 2026-09-10
====================

Added
-----

- Colonel can link customer and session views to a standalone Rodauth
  Admin instance in full authentication mode. Set ``RODAUTH_ADMIN_URL``
  (``site.admin.rodauth_admin_url``) to its credential-free base URL;
  leaving it unset shows plain text. See
  ``docs/specs/rodauth-admin/README.md`` for integration details.

- The admin sidebar shows the running application version and links to
  its release notes.

Changed
-------

- In full authentication mode, Colonel session views now identify their
  listings as partial and Rodauth as the session authority.

- In ``full`` authentication mode, authenticated requests now require the
  authentication database. During an authdb outage, existing browser sessions
  are refused rather than continuing from Redis alone; they work again once
  the authdb recovers.

- Tenant SSO refusals now use distinct error codes for an existing-account
  link that is unavailable on that domain and for a connection started on the
  wrong domain.

- Audit events produced by operations with ``dry_run: true`` now use the same
  envelope as applied operations.

- The active-session inactivity deadline is temporarily extended from 24 to 72
  hours.

Removed
-------

- The development-only ``GET /auth/admin/stats`` stub. Its numbers are served
  by the standalone Rodauth Admin behind real authentication.

- The Organizations list's server-side roster cache and its ``refresh=1``
  bypass. The parameter is still accepted and ignored; the ``details.cache``
  block is no longer sent.

Fixed
-----

- Admin Organization searches and filters no longer load every organization
  and owner. ``pagination.capped`` indicates that a bounded result may be
  incomplete.

- Admin console searches now run only when submitted, rather than while an
  operator types.

- Improved admin sessions, customer, and domain search performance.

- Account deletion from Account Settings now completes reliably.

- Customer search now matches email addresses case-insensitively, including
  legacy mixed-case index entries.

- The Active Sessions card and ``/account/settings/security/sessions`` are
  available when ``AUTH_ACTIVE_SESSIONS_ENABLED`` is set.

Security
--------

- In ``full`` authentication mode, revoking an active session or signing out
  everywhere now blocks the affected browser on its next request.

- Session deadlines in ``full`` mode are now enforced on every request:
  sessions inactive for 72 hours or older than 30 days require sign-in again.

- Accounts created by accepting an invitation now have a visible, revocable
  active session.

- After a revoked session, sign-up and sign-in flows, including SSO, proceed
  as signed-out requests.

- Router fallback ``404`` and ``500`` responses no longer return stale
  response headers.

.. _changelog-0.26.11:

0.26.11 — 2026-09-06
====================

Added
-----

- Colonel now provides a confirmed, reason-required **Impersonate** action on
  the customer detail page. It creates a 30-minute, read-only customer view
  with a persistent banner and a **Stop impersonating** control.

- Impersonation blocks actions that could change data or create customer-facing
  artifacts, including secret, account, billing, and Colonel operations.

- Impersonation starts and normal in-process ends, including expiry, are
  recorded in the operator audit trail.

- Operator audit events are now emitted to the dedicated ``ColonelAudit`` log
  category before storage. Route this category to persistent log collection when
  retention beyond the console's configured caps is required (#4334).

- Added optional syslog delivery for the audit category. Set
  ``LOG_AUDIT_SYSLOG=true`` and configure ``LOG_AUDIT_SYSLOG_URL`` to enable it
  (#4334).

- The Colonel Audit Log can now export its retained, filtered results as CSV or
  NDJSON. ``ots audit list`` provides the same formats for shell workflows
  (#4334).

- Destructive operator actions now accept an optional **reason** for the
  operator audit trail, through the Colonel console, API, and supported CLI
  commands (#4338).

- Added ``ots sessions revoke-all <customer>`` for incident response. It
  revokes tracked customer sessions and Rodauth active-session records, and
  performs a capped best-effort sweep for legacy untracked sessions. A warning
  is shown if that sweep reaches its safety cap (#4354).

Changed
-------

- Operator reasons are visible to audit-log readers and in exports.
  Blank reasons are omitted; nonblank reasons are limited to 255
  characters. (#4338)

- Failed Colonel sign-ins use a separate 7-day telemetry stream, so attempt
  volume cannot evict destructive-action records from the operator trail
  (#4339).

- With trusted-proxy protection enabled, ``header: Forwarded`` or ``Both`` now
  requires ``mode: depth`` and fails boot in filter mode instead of being
  ignored (#4378).

- In filter mode, ``X-Forwarded-Proto`` from a proxy outside the configured
  trusted CIDRs is ignored. Add the proxy's address range to ``cidrs`` to retain
  forwarded TLS scheme detection (#4378).

- Customer purge now revokes tracked sessions and Rodauth active-session
  records first, with a capped best-effort sweep for legacy untracked sessions
  (#4352).

Removed
-------

- Removed the ineffective ``ots session clean`` command. Use
  ``ots sessions revoke-all`` or ``ots session delete`` instead (#4354).

- Removed the nonfunctional Colonel configuration editor write controls. The
  console configuration view is read-only (#4355).

Fixed
-----

- Simple-mode ``Login failed`` events now identify the attempted account rather
  than the account associated with the request session (#4361).

Security
--------

- Destructive operator actions now report an audit-write failure instead of a
  successful response when their audit event cannot be stored (#4333).
  Because most actions write their audit event after the mutation, operators
  must reconcile the target after such a failure; it may have completed.

- Audit retention trimming can no longer empty the operator trail through the
  audit API (#4334).

- Failed sign-ins against existing Colonel accounts are now recorded as
  ``colonel.signin_failed`` in both authentication modes. The audit event uses
  an obscured account email and coarse failure details (#4339).

- Simple-mode sign-in now authenticates only the account named in the login
  field, including on requests that already carry a session.

- Rack now uses the proxy-configured forwarding header family when resolving
  request authority and scheme, preventing an unmanaged RFC 7239
  ``Forwarded`` header from overriding proxy-managed ``X-Forwarded-*`` values
  (#4377).

- Deployments whose edge sends only ``Forwarded`` must also send
  ``X-Forwarded-*`` headers for TLS scheme detection (#4377).

- With ``site.network.trusted_proxy.enabled: true``, upgraded otto now removes
  forwarded authority headers supplied by an untrusted peer before Rack resolves
  the request host, scheme, or port. Configure trusted proxy CIDRs narrowly
  (#4378).

- RFC 7239 ``Forwarded: host=`` is no longer used to determine the application
  host. Deployments that depend on it must rewrite ``Host`` or provide
  ``X-Forwarded-Host``, ``Apx-Incoming-Host``, or ``X-Original-Host`` through a
  configured trusted proxy (#4121).

AI Assistance
-------------

- AI assistance was used to design the session overlay and its request-path
  restrictions, implement the console action, banner, and audit events, and
  write the accompanying tests.

.. _changelog-0.26.10:

0.26.10 — 2026-08-30
====================

Changed
-------

- v1 API form errors now group by endpoint and are reported at warning level.

- Errors from in-app browsers whose injected bridge did not load are ignored.

Fixed
-----

- Verified signups now retain a validated ``?redirect=`` destination across
  email confirmation, including when the confirmation link opens in another
  browser. A valid pending paid-plan selection still takes precedence (#4305).

- Paid-plan selections made before signup now reach the web-app checkout
  handoff instead of being consumed during email verification (#4305).

- Passkey sign-in now applies the same post-authentication destination rules as
  password sign-in: a valid pending plan selection, then a validated
  ``?redirect=`` destination (#4305).

- Frontend diagnostics now apply configured filtering and grouping to manually
  captured errors.

- Password confirmation flows no longer record a login or run login-session
  side effects.

- Invalid UTF-8 session-cookie values are rejected instead of causing a server
  error.

- Custom-domain lists accept proxy ``vhost.keep_host`` values provided as
  booleans.

- Paid-plan selections made before signup now survive MFA and are consumed only
  after the signed-in user reaches the billing plans flow. A failed handoff can
  be retried during its 24-hour window (#4306).

- ``/billing`` and ``/billing/plans`` now preserve plan-selector query
  parameters when resolving to organization-scoped billing pages (#4306).

Security
--------

- Redirect destinations now accept internal paths only, preventing malformed
  or external targets from crossing the authentication boundary (#4305).

- Authentication logs and diagnostic payloads no longer include redirect-borne
  invitation or email-confirmation credentials (#4305).

- Diagnostic reports no longer include secret or receipt identifiers in event
  grouping keys or request-context paths.

AI Assistance
-------------

- AI assistance was used to trace the redirect drop points across the
  signup, verification, and passwordless sign-in flows, implement the
  server-side persistence with parity validators, and build the
  end-to-end browser coverage.

.. _changelog-0.26.9:

0.26.9 — 2026-08-26
====================

Changed
-------

- Frontend Sentry reports now include nested schema-validation details
  instead of replacing them with ``"[Array]"``.

Fixed
-----

- The API Key settings page now works for accounts promoted to ``admin``
  or ``staff`` with ``bin/ots customers role``. Unknown or missing roles
  no longer prevent the account page from loading. (#4298)

AI Assistance
-------------

- AI assistance was used to trace the Sentry signatures to the role
  vocabulary mismatch, sync the enums, and add the drift-guard contract
  test.

.. _changelog-0.26.8:

0.26.8 — 2026-08-26
====================

Added
-----

- Legal links can be configured through ``site.legal`` or ``TERMS_URL``,
  ``PRIVACY_URL``, ``DPA_URL``, ``COOKIE_URL``, ``AUP_URL`` and
  ``SECURITY_URL``. All default to unset: consent text then uses plain
  document names, and footers omit the links. Existing explicit
  ``footer_links`` URLs continue to work and take precedence. See
  ``etc/config.yaml`` for configuration. (#4281)

Removed
-------

- Retired Stripe Payment Link provisioning and
  ``bin/ots billing payment-links``. ``/welcome`` now redirects to the
  homepage. Existing subscriptions continue billing in Stripe but no
  longer trigger automatic workspace creation. Customers who paid without
  receiving a workspace should contact support. Audit or archive remaining
  Payment Links in the Stripe Dashboard. (#4212)

Fixed
-----

- Guest-created secrets on branded custom domains now use the domain owner
  organization's lifetime limit (normally 14 or 30 days). The 7-day anonymous
  default remains specific to guest creation on canonical hosts. (#4279)

- Malformed ``multipart/form-data`` requests now return ``400 Bad
  Request`` with a JSON explanation instead of a server error or a
  misleading empty-secret error. (#4283)

- Browser language tags such as ``zh-Hant-TW`` and ``es-419`` no longer
  cause locale-validation errors. Malformed visitor locales fall back to
  supported-language matching and the default locale without reporting an
  application error. (#4284)

Documentation
-------------

- Documented the canonical-host and custom-domain guest TTL boundaries in the
  API and TTL-policy references.

AI Assistance
-------------

- AI assistance was used to trace the Sentry error signatures to their root
  causes (the custom-domain guest TTL regression, the middleware-level
  multipart parse, and the locale schema length cap), implement the fixes,
  and add regression coverage.

.. _changelog-0.26.7:

0.26.7 — 2026-08-23
====================

Added
-----

- Added integer and float field declarations for Familia models, normalizing
  numeric inputs and legacy scalar values. (#4248)

- Authenticated browser diagnostics and selected backend error reports
  now include a pseudonymous account reference for issue correlation.
  Treat it as potentially personal data. Existing diagnostic references
  change on upgrade, breaking correlation with earlier reports. See
  ``docs/development/frontend-diagnostics.md`` and
  ``docs/development/backend-diagnostics.md`` for attribution and keying
  details.

Changed
-------

- Custom-domain favicon backoff counters now use native numeric storage.
  (#4248)

Fixed
-----

- Frontend Sentry reports now group named schema-validation errors by
  schema and supported request errors by method, scrubbed path and outcome,
  rather than minified stack frames. See
  ``docs/development/frontend-diagnostics.md`` for grouping rules.

Security
--------

- Metadata-only requests (``continue`` absent or ``false``) to v2 secret
  show, reveal and burn endpoints no longer test passphrase guesses,
  disclose whether a guess was correct, or change passphrase rate-limit
  state. Passphrase checks require ``continue=true``. API clients must
  replace the removed ``details.correct_passphrase`` field with
  ``details.show_secret``, which indicates a correct passphrase and a
  committed reveal. The v1 API was not exposed to this metadata-only
  guessing issue.

.. _changelog-0.26.6:

0.26.6 — 2026-08-20
====================

Added
-----

- Added an opt-in nightly entitlement re-materialization job. Enable
  ``jobs.maintenance.enabled`` and
  ``jobs.maintenance.entitlement_materialize.enabled`` to repair entitlement
  drift from verified Stripe plan data. See
  ``docs/runbooks/entitlement-rematerialization.md``. (#4203)

- Added operator organization deletion through ``bin/ots org delete ORG`` and
  Colonel, with a deletion preview and safeguards for domains, default
  workspaces, subscriptions, and sole-owner organizations.

- Added organization unique-index diagnostics and safe repairs to
  ``bin/ots org doctor``. Use ``--repair`` for missing and stale entries;
  duplicate live values are reported for operator resolution.

- ``SENTRY_FRONTEND_PROJECT`` is an optional repository secret for selecting
  the Sentry project that receives frontend source maps. Set it when that
  project is not ``frontend``; its value must also be included in
  ``SENTRY_PROJECTS``.

- Added the Colonel proxy-header diagnostic at
  ``/api/colonel/system/proxy-headers``. Configure explicit
  ``ADMIN_ALLOWED_HOSTS`` and ``ADMIN_ALLOWED_CIDRS`` before use; see
  ``docs/operations/proxy-header-diagnostic.md``. (#4233)

Changed
-------

- Customer organization deletion now requires cancellation of subscriptions
  that can still bill.

- ``SSO_FORM_ACTION_ORIGINS`` is now only needed for split-endpoint OIDC
  configurations; tenant IdP origins on custom domains are allowed
  automatically.

- Billing-enabled deployments must grant ``audit_logs`` to plans that need
  shared receipt listings, then run ``bin/ots billing catalog sync``.

Fixed
-----

- Organization-doctor output now redacts indexed email addresses.

- Fixed tenant SSO on custom domains being blocked by Content-Security-Policy
  in Chromium.

- Organization deletion now detects custom-domain drift before teardown and
  refuses deletion until attached domains are removed. Repair unrecoverable
  drift with ``bin/ots domains doctor --all --repair``.

- Fixed stale custom-domain ownership after organization transfers. Use
  ``bin/ots domains doctor --all --repair`` to repair existing drift.

- Fixed domain-scoped receipt listings being unavailable to authorized users.

- Fixed Stripe checkout webhooks failing when they race organization creation.

- Fixed Colonel organization-deletion previews reporting domain drift.

- Fixed tenant SSO on custom domains behind proxies that rewrite ``Host``.

- Magic-link, password-reset, account-verification and SSO link-confirmation
  emails now point at the domain the recipient signed in from, instead of the
  canonical host, on deployments behind a proxy that rewrites ``Host``.

- WebAuthn assertions on custom domains are now verified against the domain the
  browser is on.

- CI now extracts frontend build assets from the published image and uploads
  their source maps to Sentry, with preflight and post-upload delivery checks.

- Fixed federated deployments where newly created Stripe subscriptions could
  leave organizations in another region on the free tier until a later
  subscription event. (#4231)

Security
--------

- Customer organization deletion now refuses to delete a default workspace.

- The example Caddyfile now strips client-supplied ``X-Forwarded-Host`` before
  proxying requests.

- ``/api/v2/version`` and ``/api/v3/version`` now require session or Basic Auth.
  Update unauthenticated version probes; anonymous pages and API responses no
  longer expose application or Ruby version details. (#4195)

Documentation
-------------

- Corrected Entra sovereign-cloud SSO guidance. Use an ``oidc`` provider with
  the sovereign v2.0 issuer.

- Documented host handling for deployments with a Host-rewriting proxy in the
  example Caddyfile.

AI Assistance
-------------

- Claude assisted with entitlement re-materialization, configuration, tests,
  and its operator runbook.

- Claude assisted with organization-deletion tooling and coverage.

- Claude assisted with organization-index diagnostics, repair support, and
  coverage.

- Claude assisted with tenant SSO CSP handling and coverage.

- Claude assisted with organization-deletion drift handling and coverage.

- Claude assisted with domain-drift and entitlement fixes.

- Claude assisted with tenant SSO host handling and coverage.

- Claude assisted with public-host resolution for Rodauth-generated URLs and
  regression coverage.

.. _changelog-0.26.5:

0.26.5 — 2026-08-17
====================

Added
-----

- Added configurable link-domain selection through ``LINK_DOMAINS``
  (``features.domains.link_domains``). (#4063)
- Added passkey authentication and credential management behind
  ``AUTH_WEBAUTHN_ENABLED``.
- Social cards can now be disabled with ``BRAND_OG_IMAGE_URL=none``. (#4150)
- Sign-in surfaces can show the country a session came from. Country display on
  the Secret Activity trail is opt-in through
  ``SECRET_ACTIVITY_GEO_COUNTRY_ENABLED``. (#3989)
- Added ``bin/ots customers role reconcile`` to repair customer role-index
  drift. It runs as a dry-run by default; use ``--apply`` to write repairs.
  (#3974)
- Added SMTP2GO as a mail provider (``MAIL_PROVIDER=smtp2go``), including
  sender-domain verification.

Changed
-------

- ``TRUSTED_PROXY_MODE=depth`` now requires an explicit trust-at-edge decision.
  Ensure the origin is reachable only through the proxy tier. (#4024, #4040)
- Colonel now defaults to the canonical ``DEFAULT_DOMAIN``/``HOST``. Configure
  ``ADMIN_ALLOWED_HOSTS`` before upgrading when Colonel uses another host; ``*``
  disables this restriction. (#4062, #4127)
- ``ADMIN_ALLOWED_CIDRS`` allowlists with no valid entries now fail closed.
  (#4062)
- ``GEO_HEADER`` is used only with ``TRUSTED_PROXY_MODE=filter``. Depth-mode
  deployments should use ``GEO_DB_PATH``. (#4024, #4068)
- Renamed ``WEBAUTHN_VERIFY_ACCOUNT`` and ``WEBAUTHN_AUTOFILL`` to
  ``AUTH_WEBAUTHN_VERIFY_ACCOUNT`` and ``AUTH_WEBAUTHN_AUTOFILL``. Update these
  settings before upgrading; the old names are deprecated.
- Custom domains cannot be restricted to passkey-only sign-in.
- Invalid ``TRUSTED_PROXY_MODE`` values now use ``filter`` mode with a warning.
  (#4087)
- Session country API values now contain an ISO 3166-1 alpha-2 code or null.
- Custom-domain sign-in and sign-up are now served only when enabled for that
  domain. Platform SSO is withheld from non-operator hosts when
  ``allow_platform_fallback_for_tenants`` is off. (#4157)
- ``BILLING_ENABLED``, ``STRIPE_AUTOMATIC_TAX`` and ``RABBITMQ_VERIFY_PEER`` now
  accept ``1/true/yes/on/y/t`` and ``0/false/no/off/n/f`` (case-insensitive).
  Invalid values prevent boot; other ``*_ENABLED`` variables are unchanged.

Fixed
-----

- Corrected client-IP selection in ``TRUSTED_PROXY_MODE=depth``. Deployments
  that worked around this issue should restore their actual
  ``TRUSTED_PROXY_DEPTH``. (#4024)
- Fixed forwarded-host parsing and link-domain validation. (#4040, #4063)
- Social cards now use available brand assets, and custom domains no longer
  inherit the install's social image. (#4150)
- Fixed custom-domain ``HttpOrigin`` 403s. (#4170, #4181)
- Fixed full-mode custom-domain sign-in and sign-up routes ignoring per-domain
  opt-in settings; unavailable policy data now returns ``503``. (#4169, #4184,
  #4157)
- Fixed SSO routes returning ``404`` when tenant SSO is available but platform
  SSO prerequisites are unmet. (#4165)
- Fixed SSO-only hosts accepting password and email sign-in requests when their
  per-domain configuration expressed no sign-in preference. (#4167)
- Customers provisioned through SSO are now verified at creation. Use
  ``bin/ots customers doctor --repair`` to repair existing unverified records.
  (#3973)
- The account active-sessions list now shows IP address, browser, and country.
  Existing sessions populate as users re-authenticate. (#3989)
- Fixed custom-domain verification status in workspace and Colonel UIs.
- Improved session-list loading performance in Colonel and customer views.

Security
--------

- V1 API secret creation now enforces the configured anonymous TTL ceiling
  (default 7 days), matching V2. (#4172)
- ``RABBITMQ_VERIFY_PEER`` no longer fails open for values such as ``1``,
  ``yes``, or ``TRUE``. Invalid values now prevent boot.

.. _changelog-0.26.4:

0.26.4 — 2026-08-05
====================

Added
-----

- Added organization Secret Activity, including retention controls and an audit
  events interface. Enable or disable with ``ORGS_AUDIT_LOGS_ENABLED``.
  (#3642, #3975, #3976, #3985, #3992)

Fixed
-----

- Domain configuration is now sanitized and constrained. (#3998)
- Improved sidebar text contrast. (#3994)

Security
--------

- Updated PostCSS to 8.5.23. (#4004)

.. _changelog-0.26.3:

0.26.3 — 2026-08-01
====================

Added
-----

- Added account diagnostics for support and operator tools.

Changed
-------

- Renamed ``PLAN_TTL_ANONYMOUS`` to ``TTL_MAX_ANONYMOUS``; the former remains an
  alias.
- API v3 receipts now return ``recipients`` as ``null`` or an array, and no
  longer include ``custid``.

Fixed
-----

- Restored support for Free plans without a configured price.
- Corrected tenant SSO settings and secret-duration selection.

Security
--------

- Added password-reset rate limits and hardened password reset, invite signup,
  API v2 Basic authentication, and anonymous secret TTL handling. (#3856, #3872)

.. _changelog-0.26.2:

0.26.2 — 2026-07-26
====================

Added
-----

- Added opt-in trusted-email SSO linking for single-tenant deployments.
  (#3836, #3840)
- Expanded operator tools for domains, customers, organizations, and
  entitlements.

Changed
-------

- ``AUTH_ENABLED`` now applies to tenant SSO. (#3672)
- Improved domain repair, organization reconciliation, and email-change
  operations.

Removed
-------

- Removed ``bin/ots domains bulk-repair``; use
  ``domains doctor --all --repair`` instead.

Fixed
-----

- Restored SSO user linking and Chromium SSO redirects. (#3836, #3840, #3848)
- Hardened admin email changes and entitlement-override validation.
  (#3907, #3916)

Security
--------

- Made password-reset requests enumeration-safe and prevented verification
  updates to closed accounts. (#3857, #3916)

.. _changelog-0.26.1:

0.26.1 — 2026-07-21
====================

Added
-----

- Added configurable checkout-host allowlisting for custom domains. (#3821)
- Added brand-pack diagnostics and receipt access telemetry. (#3822, #3825,
  #3829, #3832)

Fixed
-----

- Password changes now invalidate stale sessions. (#3810, #3830)
- Corrected current-plan indicators on the pricing page. (#3824, #3827)

.. _changelog-0.26.0:

0.26.0 — 2026-07-20
====================

Added
-----

- Added a complete favicon and social-sharing icon set, with custom-domain
  overrides and reusable branding presets. (#3048, #3049)
- Added ``BRAND_LOGO_ALT`` for accessible operator-supplied logo text. (#3612)
- Custom domains can use the Incoming Secrets form as their homepage.
- Added receipt access telemetry and organization audit events for secret
  activity. (#3633)

Changed
-------

- Unbranded installs now use the neutral ``Secure Links`` identity and keyhole
  mark; configured branding is unchanged. (#3048, #3049, #3612)
- Centralized brand settings under ``brand:``. ``BRAND_LOGO_URL`` also
  controls the masthead; ``BRAND_TOTP_ISSUER`` labels MFA entries, defaulting
  to the product name. See ``docs/architecture/branding.md`` for migration
  and masthead layout settings. (#3612)
- Secret reads no longer change lifecycle state or extend expiration. Receipt
  access is reported through access telemetry instead. (#3633)
- Custom-domain authentication links are hidden by default. Existing domains
  require the following migration to adopt the new setting::

      bin/ots migrate --run 20260703_01_disable_homepage_auth_links

  (#3618)
- Job configuration is now managed through the ``jobs:`` block in
  ``etc/config.yaml``. Per-job ``JOBS_*`` environment variables no longer take
  effect; the deployment-wide switches ``JOBS_ENABLED``, ``JOBS_FALLBACK_SYNC``,
  and ``JOBS_SCHEDULER_ENABLED`` remain env-overridable. (#3775)

Deprecated
----------

- ``SITE_NAME``, ``LOGO_URL``, and ``LOGO_ALT`` (the
  ``site.interface.ui.header.branding`` path) are deprecated in favor of
  ``BRAND_PRODUCT_NAME``, ``BRAND_LOGO_URL``, and ``BRAND_LOGO_ALT``. (#3612)

Removed
-------

- Legacy API v1 responses are JSON-only.

Fixed
-----

- The global authentication kill switch (``AUTH_ENABLED`` / ``AUTH_SIGNIN`` /
  ``AUTH_SIGNUP``) can no longer be bypassed by per-domain configuration.
  (#3453)
- Web responses now include Content-Security-Policy by default.
  Set ``CSP_ENABLED=false`` to opt out.
- The API v1 receipt endpoint no longer reveals a concealed (user-supplied)
  secret's plaintext to the creator, matching v2/v3.
- Email delivery failures during synchronous fallback no longer return
  HTTP 500 after the record was persisted; auth and invitation emails stay
  resendable. (#3486)
- Incoming secrets submitted on a custom domain now use that domain for links
  and email delivery.
- Prevented duplicate checkout sessions and subscriptions. (#2605)

Security
--------

- Password-reset responses no longer disclose whether an account exists.
  (#3486)
- Prevented concurrent requests from revealing a burn-after-reading secret more
  than once. (CWE-362)
- Federated subscription benefits are now claimed only after email verification.

.. _changelog-v0.25.11:

v0.25.11 — 2026-06-20
=====================

Fixed
-----

- Normalized secret and receipt lifespans to prevent failures caused by invalid
  stored numeric values. (#3424, #3299)
- SSO sign-in now shows an error when the identity provider does not supply a
  usable email address. (#3478)

.. _changelog-v0.25.10:

v0.25.10 — 2026-06-13
=====================

Added
-----

- Added one-click SSO from disabled homepages when a single SSO provider is the
  only sign-in method. (#3433)

Changed
-------

- Renamed the disabled-homepage ``legacy`` variant to ``closed``. The new name
  is the default; update pinned configuration accordingly. (#3433)

Fixed
-----

- Restored API and dashboard access for records with string-typed numeric
  fields. (#3424, #3268)
- Fixed MFA enrollment QR codes and setup errors. (#3431, #3455)
- Corrected client-IP masking behind trusted proxies. (#3427)
- Burn endpoints now honor ``continue=false``.

Security
--------

- Secret generation now uses cryptographically secure randomness throughout.
  (#3452)

.. _changelog-v0.25.9:

v0.25.9 — 2026-06-09
====================

Added
-----

- Added opt-in ``SIGUSR2``-triggered heap dumps (``HEAP_DUMP_ENABLED``) for
  diagnosing memory growth. Dumps can contain plaintext secrets and must be
  handled as sensitive data. (#3366)

.. _changelog-v0.25.8:

v0.25.8 — 2026-06-06
====================

Added
-----

- Legacy domain-SSO users now automatically adopt their domain organization as
  their default workspace. (#3336)
- Added organization archival and recovery support. (#3336)

Changed
-------

- Updated Familia storage indexes. Existing deployments with legacy indexes
  should run migration ``20260606_01_unique_index_json_to_raw``; boot logs a
  warning with the exact command while any remain. (#3336, #3347)

.. _changelog-v0.25.6:

v0.25.6 — 2026-06-01
====================

Changed
-------

- Consolidated custom-domain incoming-recipient configuration. Missing public
  homepage or API configuration now fails closed. (#3026, #3095)

Removed
-------

- Removed legacy custom-domain recipient endpoints and branding-based public
  homepage/API settings. (#3026, #3095)

Fixed
-----

- Saving domain recipients no longer overwrites existing entries. (#3095)

Deployment
----------

- **Action Required**: migrate existing recipient configuration before resuming
  traffic::

      bin/ots housekeeping run Onetime::CustomDomain migrate_incoming_secrets_to_config

  (#3095)

.. _changelog-v0.25.0:

v0.25.0 — 2026-04-29
====================

Changed
-------

- Invitation acceptance and custom-domain configuration are now atomic,
  improving reliability under concurrent requests. (#2897, #3023)

Fixed
-----

- Added a migration to preserve public homepage settings for existing custom
  domains. (#3023)
- Improved custom-domain deletion, organization lookup, and concurrent domain
  verification. (#3023, #3025)

.. _changelog-v0.24.2:

v0.24.2 — 2026-03-14
====================

Added
-----

- Added configurable locale fallback support via ``fallback_locale`` chains.

Changed
-------

- Expanded locale coverage and promoted all bundled locales to supported status.

Fixed
-----

- Browser language detection now recognizes regional locales. (#2668)

.. _changelog-v0.24.1:

v0.24.1 — 2026-03-12
====================

Changed
-------

- API v1 is frozen for backward compatibility. New functionality targets API
  v2 and v3. (#2615)

Fixed
-----

- Restored API v1 secret and receipt compatibility after the Familia v2 update.

.. _changelog-v0.24.0:

v0.24.0 — 2026-03-05
====================

Added
-----

- Added a unified session and authentication architecture, including migration,
  rollback, and configuration guidance. (#1619, #1673)
- Added CSRF protection, secret-reveal notifications, and dashboard onboarding
  improvements.
- Added dead-letter email replay for authentication-critical messages. Enabled
  by default; set ``JOBS_DLQ_CONSUMER_ENABLED=false`` to disable. (#2530)

Changed
-------

- Unified session management on Redis-backed sessions and modernized API v2
  authentication. (#1619)
- Updated RabbitMQ fallback and dead-letter queue handling.

  Existing installs with pre-existing dead-letter queues must stop workers,
  drain any messages that must be preserved, then run::

      bin/ots queue reset --force
      bin/ots queue init


Removed
-------

- Removed deprecated custom session-management code.

Documentation
-------------

- Added authentication migration and configuration guidance.
