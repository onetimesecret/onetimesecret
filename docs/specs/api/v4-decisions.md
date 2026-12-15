# API v4 decision discussion

Discussion record. The recommendations are reproduced verbatim. Study references identify the local research artifacts used in the discussion.

## Decision 1 of 5 · When is a secret pair committed?

**I recommend returning `201 Created` once the secret, its linked receipt, their expiration deadlines, and the registrations required for that caller are committed.** Return both handles in one response for concealment and generation. Creation itself returns no plaintext. Creator display and delivery each have their own outcome. (API study, V4 design brief in `v4.md`)

### Options and tradeoffs

| Option | What the caller gets | Tradeoff |
|---|---|---|
| **Commit the pair synchronously** | `201` with both handles and the accepted deadlines. | One request yields everything the caller needs to proceed. The server has to define which registrations are required and handle uncertainty when the storage acknowledgement is lost. |
| **Return `202 Accepted` and finish in the background** | An operation handle to poll for the completed pair. | Useful if creation must wait on a slow dependency. Every caller pays for polling, and the server has to store and authorize access to the eventual result. |
| **Split creation into prepare and finalize** | A draft or reservation followed by a separate commit request. | Gives the caller a chance to review or approve before activation. It also creates abandoned drafts, an extra authorization step, and two requests with independent failure modes. |
| **Wait for the whole workflow** | A response that bundles creation with creator display or notification. | Convenient when everything succeeds. If a follow-up fails after the pair commits, the caller can see a failure even though another create would duplicate the pair. |

### What v1–v3 tell us

- **There’s already a pair-level boundary to build on.** V2 and v3 write the secret and receipt through a shared commit path with the applicable registrations. The v3 tests exercise failures after commit and still expect success. In v1, a delivery exception can escape after persistence. That difference makes the choice concrete: the status of a downstream task can obscure the status of the pair. (API study, Lifecycle evidence, L-02 through L-08 in `lifecycle.md`)
- **Clients need to retain a confirmed pair when display fails.** In the v2 SDK replay, JavaScript and Python fetched the generated value after creation. When the first display response was lost, both retried and returned the pair without a value or a claim error. A v4 SDK can surface a validated creation and a separate display outcome. (API study, SDK replay in `generation.md`)

### The contract I’d adopt

- **Confirmed commit.** Return `201` with both handles and the resolved deadlines. Include required owner, organization or domain registrations in the boundary when they govern access or promised history. Keep metrics and notification delivery outside it.
- **Definite refusal before a write.** Give the caller an actionable error. A caller can correct the input and submit again.
- **Unconfirmed commit or unusable response.** Tell the caller that creation could not be confirmed. A complete pair may already exist. The first release should require a deliberate retry and explain that it could create a duplicate.

I would defer automatic creation retries until we have a **caller-scoped idempotency contract**. If retry becomes a launch requirement, the same key and equivalent request should return the original pair with its original deadlines. Reusing the key for a different request should fail. That gives us a clear choice for D1: ship synchronous pair creation with explicit uncertainty, or include idempotent creation if safe automatic retry is essential on day one.

## Decision 2 of 5 · Who can receive plaintext, and when?

**I recommend one explicit recipient reveal for every pair, plus one optional, time-limited creator display for generated values.** For concealed content, the sender already has the original. For generated content, the sender can have a legitimate reason to see it without taking away the recipient’s chance to reveal it.

### Options and tradeoffs

| Option | Who can receive plaintext | Tradeoff |
|---|---|---|
| **Recipient only** | The authorized recipient can reveal once. | The smallest disclosure surface. Senders who need to record or configure a generated credential first would have to generate it locally and submit it as concealed content. |
| **One opportunity shared by sender and recipient** | The first authorized caller to request the value wins. | One server-side disclosure in total. A sender checking a generated credential can leave the recipient with an unusable link. |
| **Separate, single-use opportunities** | The recipient can reveal once. An authorized creator can explicitly display a generated value once while the pair is active and the display window is open. | Supports both workflows. It permits up to two server-side disclosures for a generated pair and requires clear rules for authorization, timing, and races. |
| **Return generated plaintext at creation** | The creator gets it in the creation response. The recipient can still reveal once. | Saves a request. Every generation exposes plaintext to the creation caller, including callers that only need the handles. A lost response now obscures both creation and display. |

### What v1–v3 tell us

- **Clients already use the two opportunities separately.** In three local cross-version sequences, the first eligible receipt read returned the generated value and spent creator display across mounts. The recipient could still reveal the same value. V1 also returned that value at generation, so one tested value appeared at creation, on the first receipt read, and on recipient reveal. (API study, Cross-version sequences in `sequences.md`)
- **Enforce the passphrase requirement before returning plaintext.**
- **The opportunities can expire independently.** In local tests across all three versions, the creator’s 60-second window closed while the recipient could still reveal. The measured interval shows the distinction. The v4 duration remains a policy choice. (API study, Expiry experiment in `timing.md`)

### The contract I’d adopt

- **Recipient.** An explicit reveal POST can return plaintext once, before secret expiry, to a caller authorized for that secret. Protected pairs require the correct passphrase. A metadata GET, HEAD, or status check spends neither opportunity.
- **Creator.** A separate display POST can return a generated value once, with creator authority and the correct passphrase for a protected pair. It requires an active pair and an open display window at commitment. SDKs should request display only when the caller explicitly asks for it. The grants that establish creator authority, including for guests, belong in Decision 3.
- **Ordering and loss.** Burn and recipient reveal compete for one terminal outcome. Either closes any unused creator display. If display commits first, the recipient can still reveal, and a later burn cannot retract the display response already in flight. Commit each disclosure before returning plaintext. If the response is lost after commitment, the opportunity stays spent. A timeout alone leaves the caller uncertain about the outcome. This follows ADR-019’s rule that “a lost response forfeits the reveal rather than risking a second.” [ADR-019](../../adr/adr-019-at-most-once-secret-reveal.md#decision)

The product choice is whether **server-side generation should support senders who need to see the credential before sharing it**. The observed SDK workflows make a case for keeping that capability. Making it explicit and single-use preserves those workflows while keeping routine reads and creation free of plaintext.
