# One-time replies

**Design proposal · Open for discussion**

Share a secret. Keep the receipt. Receive a reply.

A reveal tells the creator that someone opened the secret. Did the temporary
login work? Did the recipient need the staging login too? Let the person who
revealed the secret answer once, without exchanging email addresses or
starting a conversation thread.

## Try the mockup

Open [one-time-reply.html](one-time-reply.html) locally in a browser.
The example runs offline. Use sample text only. Reloading resets the example.

1. **Signed-in creator** — Start on the revealed secret. Choose **Reply to
   link creator**, use the sample reply and send it. Switch to **Receipt**.
   Visit the recipient view and come back. The reply should still be waiting.
   Choose **Reveal reply once**. Select **Receipt** again while the reply is
   open. It should stay visible. Close it and revisit the receipt to confirm
   you cannot open it again.
2. **Anonymous creator** — Choose **Create link**, **Anonymous** and **One
   message**. Create the example link. Compare the link to share with the
   receipt to keep. Choose **View as recipient**, reveal the secret and
   send a reply. Switch to **Receipt** to retrieve it.
3. **Alternatives** — Choose **Create link** again. **Allow a reply** should
   start at **Off** for each new link. Try **Quick answer** or leave replies
   **Off**. Close the secret without replying, or simulate expiry before and
   after sending. Example settings let you vary the two time limits.

The view switcher plays both people in one browser. The links are examples.
The controls simulate time passing. The mockup implements no account checks,
server storage, delivery or access controls.

## Proposed exchange

```text
Creator                                            Recipient
  │                                                    │
  ├──── Share the one-time secret link ────────────────►│
  │                                                    ├─ Reveal secret
  │ Keep the receipt                                   ├─ Copy the secret
  │                                                    │
  │◄── One optional reply, separate from the secret ────┤
  │
  ├─ Check the receipt as often as needed
  └─ Reveal the reply once
```

The creator opts in per link. New links start with replies off. The
recipient needs no account. Only a successful reveal starts the opportunity
to reply. A preview, failed reveal, burn or unused link that expires would
never start it.

Only the successful reveal response would return a single-use reply
credential, and sending a reply would require it. The secret identifier would
never be enough. Everyone who received the link knows it, so in a forwarded
thread anyone could use up the one reply, and the receipt would present it as
coming from the person who revealed the secret. The page would keep the
credential in memory only, never in a URL or browser storage.

| Option | Recipient experience | When it helps |
| --- | --- | --- |
| One message | Write a short reply. The mockup allows 280 characters. | Ask a follow-up question or explain what went wrong. |
| Quick answer | Answer **Did it work?** with **It worked** or **I need help**, then send. | Acknowledge a handoff with minimal effort. |
| Return secret | Respond to an explicit request for sensitive information. | Explore a connection with [Incoming Secrets](../incoming-secrets/memo-design.md). This option is outside the mockup. |

Start with one message. Treat it as a separate one-time secret with its own
expiry. Send only what the recipient enters. Leave out automatic quotations,
conversation history and reply chains. If the creator needs to respond again,
they can share a new link through their original channel.

### Recipient view

Keep **Copy** next to the secret. Place **Reply to link creator** immediately
below it, before the page looks complete. Expand the composer in place only
when requested. This keeps the first decision simple and leaves the original
task visible. Make **Send one reply** the primary action inside the composer.

Name the destination before sending. Someone may have forwarded the link.
The person who shared it most recently may be different from the creator.
For an anonymous creator, tell the recipient that anyone with the private
receipt link could open the reply. On the receipt, describe the author as
the person who revealed the secret. The reply credential ties the reply to
that reveal. It says nothing about who the person is, so their identity is
unverified.

## One receipt page, two ways to retrieve a reply

**Signed-in creator.** Require the creator's account to reveal the reply
from the receipt. Account history could make the receipt easy to find.
Optional notifications could announce a waiting reply without including
its contents.

Revealing a reply uses it up. To follow the
read-only rule in [ADR-041](../../adr/adr-041-colonel-impersonation-session-overlay.md),
an administrator impersonating the creator must not be able to reveal a
reply. Allowing that would require a change to the decision.

**Anonymous creator.** Let the creator return from another browser using
one saved private receipt link. No account, email address or original browser
session would be needed. Show two clearly separated actions at creation.

| Link | Instruction | Proposed use |
| --- | --- | --- |
| Secret link | **Share this link** | Reveal the original secret and optionally send one reply. |
| Private receipt link | **Keep this receipt private** | Check status, share or burn a secret that is still unopened, and explicitly open one reply. |

Place this proposed warning beside the private receipt link.

> **Keep your receipt private.** Anyone with this link can open or burn a
> secret that is still unopened, and the first person to open a reply uses it
> up. If you lose the link, we cannot recover your reply.

The warning about an unopened secret applies to receipts today, with or
without replies. At `79d7acdc62`, [the receipt response](../../../apps/api/v2/logic/secrets/show_receipt.rb#L335)
includes the link to share until the reveal, and the [guest routes](../../../apps/api/v3/routes.txt#L51-L52)
let an anonymous caller read the receipt and burn the secret. If the secret
has a passphrase, opening or burning it still requires that. Receipts for
[Incoming Secrets](../../../lib/onetime/models/receipt.rb#L97-L100) leave the
link out.

### Should the existing receipt identifier be enough?

The preferred design would issue a separate reply-reading credential when
an anonymous creator enables replies. Include it in the private receipt URL
so the creator still saves one link. A plain receipt identifier would confer
no new permission to read replies. Never give the recipient the private
receipt link or include the credential in a routine status response.

This is a proposed use of [capability URLs](https://www.w3.org/2001/tag/doc/capability-urls/).
Anyone who obtains the full link could read the reply first. That trade-off
is why the copy distinguishes **share** from **keep**. The example URL in
the mockup illustrates the distinction. Its format is undecided.

For context, the [v2 receipt view attribution code](../../../apps/api/v2/logic/secrets/show_receipt.rb#L283-L288)
at `ad4f35a583` reads `return { 'actor' => 'anonymous' } if anonymous_user?`.
That line describes event attribution only. It establishes no rule for
access to future replies. The proposal would need an explicit access
decision before implementation.

## Independent lifetimes

| Object | Proposed lifetime |
| --- | --- |
| Original secret | The creator's chosen expiry, ending earlier on reveal or burn. |
| Opportunity to reply | Up to 10 minutes after reveal. Sending uses up the reply credential. Leaving the page loses it. |
| Unread reply | Up to 24 hours from sending, ending earlier on explicit reveal. |
| Receipt | Available through the reply window and any unread reply's lifetime. |

These are illustrative durations. If someone reveals the secret a minute
before its original expiry and replies five minutes later, the creator
should still have the full 24 hours to open the reply. Keeping that path
available should never require retaining the original message.

### What the creator sees

| Original secret | Reply status | Available action |
| --- | --- | --- |
| Unopened | Awaiting reveal | Copy the link to share or burn the original secret |
| Revealed | No reply yet | Check again |
| Revealed | Reply window closed | None |
| Revealed | One reply waiting | Reveal reply once |
| Revealed | Reply opened | None |
| Revealed | Reply expired | None |
| Burned or expired before reveal | No reply possible | None |

Opening, refreshing or previewing the receipt would leave the reply
unread. Only **Reveal reply once** would consume it. The creator need
not learn whether someone started typing, cancelled or left early.
Likewise, the recipient would see **Reply sent** without a read indicator.

## Questions before implementation

- Should anonymous creators be able to require a separate passphrase
  in case someone forwards the receipt link?
- How should a creator revoke a lost private receipt, decline a pending reply
  or discard it unread? What could an anonymous creator recover without
  introducing another credential?
- How should sending and revealing behave after a dropped connection or
  simultaneous attempts in two tabs? The intended outcome is at most one
  accepted reply and one successful reveal.
- How long should the receipt display a terminal status after the reply is
  opened or expires? Which status details should a plain receipt expose?
- Can people reliably distinguish the two links and predict who can read
  their message? Test that with a forwarded link before settling the copy.
- Should the reply-reading credential travel in the URL fragment, as the
  mockup shows? A browser leaves the fragment out of the request. In the path
  or query, the credential could reach access logs and error reports.
- What limits a reply? Someone without an account would send free text to the
  creator. Decide on a rate limit, a length limit that the server enforces,
  and whether to show replies as plain text without clickable links.
- In a workspace, should only the creator be able to open a reply, or should
  other workspace members also be able to open it?
- How long should a receipt with replies enabled live? Today a receipt lives
  for [twice the lifetime of the secret](../../../lib/onetime/models/receipt.rb#L246-L252).
  The receipt of a five-minute secret would expire long before a 24-hour
  reply does.
