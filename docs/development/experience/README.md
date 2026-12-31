# UI and UX decisions

These reviews document choices for specific interactions. Each entry links
the design rationale to the relevant implementation and external guidance.
Open the HTML file from a checkout to use its interactive examples offline.

## Receipt memos

[When a receipt memo fails to save](./receipt-memo/review.html)
· [!5598](https://gitlab.com/onetimesecret/onetimesecret/-/merge_requests/5598)
· 31 December 2026

Use the full row for the editor. Keep **Save** and **Cancel** for a single
field and explain the risk of replacing a newer memo beside it. Compare the
original editor with the proposal or the implementation at nine combinations
of viewport width, theme and receipt actions.
