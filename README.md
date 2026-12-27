# best-tempmail for Nim

Disposable email inboxes for automated tests. Create a throwaway address, wait for the
email, and get the verification code or the link to click. Standard library only.

```sh
nimble install https://github.com/mbilalawan926-sys/best-tempmail-nim
```

```nim
import std/os, besttempmail   # compile with -d:ssl

let client = newTempMailClient(getEnv("BTM_API_KEY"))
let inbox = client.createInbox()
try:
  signUp(inbox.address)
  let code = client.waitForCode(inbox.address, 60.0, {"subject": "verify"})
finally:
  client.deleteInbox(inbox.address)
```

Get a key at [best-tempmail.com/api](https://best-tempmail.com/api). Without one the free
tier applies.

## What the wait does right

- It looks at mail that **already arrived** before long-polling, so a fast email is never missed.
- With a filter it polls the listing instead, because the long poll cannot filter.
- The timeout is yours: it keeps waiting across as many 50-second polls as it takes.
- `waitForCode` raises `ExtractionError` if the mail held no code, rather than returning "".

## Search

```nim
discard client.listMessages(address, {"from": "github", "subject": "verify", "to": "+signup",
  "body": "click", "exclude_from": "newsletter", "attachment_type": "pdf", "has_code": "true",
  "order": "oldest", "limit": "50"})
```

An unknown option raises `ValueError`, so a typo never quietly matches everything.

## Errors

`ApiError` carries `status`, `serverMessage`, `requestId` and `retryAfter` (seconds, -1 when not
given). `NoMessageError` means nothing matched in time. Deleting an inbox that is already gone
is not an error. `$client` never shows your key.

## Webhooks

```nim
# timestamp and signature come from the delivery's headers
let event = verifyWebhook(secret, timestamp, signature, rawBody)
```

Pass the raw body exactly as received. It raises `InvalidSignatureError` on a bad signature or a
timestamp more than 5 minutes off.

## Tests

```sh
python3 tests/mock_server.py 8765 &
nimble test
```

MIT licensed.
