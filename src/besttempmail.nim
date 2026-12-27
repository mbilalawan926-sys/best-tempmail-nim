## Disposable email inboxes for automated tests. Standard library only;
## compile with `-d:ssl` for the real (https) API.
##
## .. code-block:: nim
##   let client = newTempMailClient(getEnv("BTM_API_KEY"))
##   let inbox = client.createInbox()
##   signUp(inbox.address)
##   let code = client.waitForCode(inbox.address, filters = {"subject": "verify"})
##   client.deleteInbox(inbox.address)

import std/[httpclient, json, strutils, times, os, math, monotimes, options, base64, tables]
from std/net import nil

const
  Version* = "1.0.0"
  DefaultBaseUrl* = "https://api.best-tempmail.com/v1"
  MaxServerWait = 50
  PollIntervalMs = 2000
  DefaultBackoff = 5   ## seconds, when a 429 inside a wait gives no Retry-After
  MaxBackoff = 30      ## a longer Retry-After is a real limit: raise it
  Filters* = ["from", "subject", "q", "to", "body", "exclude_from", "exclude_subject",
              "attachment_name", "attachment_type", "has_attachments", "has_code", "has_link",
              "since", "until"]
  Paging* = ["limit", "offset", "order"]

type
  TempMailError* = object of CatchableError
  ApiError* = object of TempMailError
    status*: int
    serverMessage*: string
    requestId*: string       ## empty when unknown
    upgrade*: string
    retryAfter*: int         ## seconds, -1 when not given
  NoMessageError* = object of TempMailError
  ExtractionError* = object of TempMailError
    messageId*: string
    confidence*: string
  InvalidSignatureError* = object of TempMailError

  TempMailClient* = ref object
    apiKey: string
    baseUrl*: string
    timeoutMs: int

  Inbox* = object
    address*: string
    createdAt*: string     ## "2026-11-17 14:03:38", UTC
    expiresAt*: string
    raw*: JsonNode

  MessageSummary* = object
    id*, sender*, subject*, to*, date*: string  ## sender is the From header
    hasAttachments*: bool
    raw*: JsonNode

proc isNotFound*(e: ref ApiError): bool = e.status == 404
proc isRateLimited*(e: ref ApiError): bool = e.status == 429

proc newTempMailClient*(apiKey = "", baseUrl = DefaultBaseUrl, timeoutSeconds = 90): TempMailClient =
  ## timeoutSeconds is one HTTP request; keep it above 55, the longest a
  ## long poll holds the connection.
  TempMailClient(apiKey: apiKey, baseUrl: baseUrl.strip(leading = false, chars = {'/'}),
                 timeoutMs: timeoutSeconds * 1000)

proc `$`*(c: TempMailClient): string =
  ## Never contains the key: test output and CI logs are not private.
  "TempMailClient(" & c.baseUrl & ", key=" & (if c.apiKey.len > 0: "set" else: "none") & ")"

proc esc*(value: string): string =
  ## Percent-encodes all but unreserved characters, so @ and + survive a path.
  for ch in value:
    if ch.isAlphaNumeric or ch in {'-', '.', '_', '~'}: result.add ch
    else: result.add '%' & toHex(ord(ch), 2)

proc sval(j: JsonNode, k: string): string =
  if j != nil and j.kind == JObject and j.hasKey(k) and j[k].kind == JString: j[k].getStr else: ""

proc toSummary(m: JsonNode): MessageSummary =
  MessageSummary(id: m.sval("id"), sender: m.sval("from"), subject: m.sval("subject"), to: m.sval("to"),
                 date: m.sval("date"),
                 hasAttachments: m.hasKey("has_attachments") and m["has_attachments"].kind == JBool and
                                 m["has_attachments"].getBool, raw: m)

proc request*(c: TempMailClient, httpMethod: HttpMethod, path: string,
              query: seq[(string, string)] = @[], body: JsonNode = nil): Response =
  ## The plain HTTP layer. Raises ApiError for any non-2xx answer.
  var url = c.baseUrl & path
  for i, (k, v) in query:
    url.add (if i == 0: "?" else: "&") & esc(k) & "=" & esc(v)
  let headers = newHttpHeaders({"Accept": "application/json"})
  if c.apiKey.len > 0: headers["x-api-key"] = c.apiKey
  var payload = ""
  if body != nil:
    headers["Content-Type"] = "application/json"
    payload = $body
  let http = newHttpClient(userAgent = "best-tempmail-nim/" & Version, timeout = c.timeoutMs, headers = headers)
  defer: http.close()
  try:
    result = http.request(url, httpMethod = httpMethod, body = payload)
  except net.TimeoutError, OSError, IOError, ProtocolError:
    raise newException(TempMailError, "best-tempmail: " & $httpMethod & " " & path & ": " & getCurrentExceptionMsg())
  let code = result.code.int
  if code < 200 or code > 299:
    let raw = result.body
    var p: JsonNode = nil
    try:
      p = parseJson(raw)
      if p.kind != JObject: p = nil
    except CatchableError: discard
    var msg = p.sval("error")
    if msg.len == 0: msg = p.sval("message")
    if msg.len == 0:
      msg = raw.strip
      if msg.len > 200: msg = msg[0 ..< 200] & "..."
    var rid = p.sval("request_id")
    if rid.len == 0 and result.headers.hasKey("x-request-id"): rid = result.headers["x-request-id"]
    var ra = -1
    if result.headers.hasKey("retry-after"):
      try: ra = parseInt($result.headers["retry-after"])
      except ValueError: discard
    var text = "best-tempmail: " & $code
    if msg.len > 0: text.add ": " & msg
    if ra >= 0: text.add " (retry after " & $ra & "s)"
    if p.sval("upgrade").len > 0: text.add " (see " & p.sval("upgrade") & ")"
    if rid.len > 0: text.add " [request " & rid & "]"
    let e = newException(ApiError, text)
    e.status = code
    e.serverMessage = msg
    e.requestId = rid
    e.upgrade = p.sval("upgrade")
    e.retryAfter = ra
    raise e

proc call(c: TempMailClient, m: HttpMethod, path: string, query: seq[(string, string)] = @[],
          body: JsonNode = nil): JsonNode =
  let res = c.request(m, path, query, body)
  if res.body.strip.len == 0: return newJObject()
  try: parseJson(res.body)
  except JsonParsingError:
    raise newException(TempMailError, "best-tempmail: " & $m & " " & path & " returned something that is not JSON")

# ------------------------------------------------------------------ inboxes

proc createInbox*(c: TempMailClient, username = "", domain = "", lifetimeMinutes = 0): Inbox =
  var body = newJObject()
  if username.len > 0: body["username"] = %username
  if domain.len > 0: body["domain"] = %domain
  if lifetimeMinutes > 0: body["lifetime_minutes"] = %lifetimeMinutes
  let j = c.call(HttpPost, "/inboxes", body = if body.len == 0: nil else: body)
  result = Inbox(address: j.sval("address"), createdAt: j.sval("created_at"), expiresAt: j.sval("expires_at"), raw: j)
  if result.address.len == 0:
    raise newException(TempMailError, "best-tempmail: inbox created but the response carried no address")

proc createInboxes*(c: TempMailClient, count: int, domain = ""): JsonNode =
  if count < 1 or count > 50: raise newException(ValueError, "count must be between 1 and 50")
  var body = %*{"count": count}
  if domain.len > 0: body["domain"] = %domain
  c.call(HttpPost, "/inboxes/bulk", body = body)

proc getInbox*(c: TempMailClient, address: string): JsonNode = c.call(HttpGet, "/inboxes/" & esc(address))

proc deleteInbox*(c: TempMailClient, address: string) =
  ## Deleting an inbox that is already gone is not an error.
  try: discard c.call(HttpDelete, "/inboxes/" & esc(address))
  except ApiError as e:
    if e.status != 404: raise

proc getDomains*(c: TempMailClient): seq[string] =
  let j = c.call(HttpGet, "/domains")
  if j.hasKey("domains"):
    for d in j["domains"]: result.add d.getStr

# ----------------------------------------------------------------- messages

proc buildQuery(opts: openArray[(string, string)], allowed: openArray[string]): seq[(string, string)] =
  var given = initTable[string, string]()
  for (k, v) in opts:
    if k notin allowed: raise newException(ValueError, "unknown option: " & k)
    given[k] = v
  for k in allowed:
    if not given.hasKey(k): continue
    let v = given[k]
    if v.len == 0: continue
    case k
    of "limit":
      if (try: parseInt(v) except ValueError: 0) notin 1..200: raise newException(ValueError, "limit must be between 1 and 200")
    of "offset":
      if (try: parseInt(v) except ValueError: -1) notin 0..5000: raise newException(ValueError, "offset must be between 0 and 5000")
    of "order":
      if v notin ["newest", "oldest"]: raise newException(ValueError, "order must be newest or oldest")
    of "has_attachments", "has_code", "has_link":
      if v notin ["true", "false"]: raise newException(ValueError, k & " must be true or false")
    else: discard
    if v.len > 200: raise newException(ValueError, k & " is longer than 200 characters")
    result.add (k, v)

proc listMessages*(c: TempMailClient, address: string, options: openArray[(string, string)] = []): JsonNode =
  ## options: limit offset order from subject q to body exclude_from
  ## exclude_subject attachment_name attachment_type has_attachments has_code
  ## has_link since until, e.g. {"from": "github", "has_code": "true"}.
  c.call(HttpGet, "/inboxes/" & esc(address) & "/messages", buildQuery(options, @Paging & @Filters))

proc getMessage*(c: TempMailClient, address, id: string): JsonNode =
  c.call(HttpGet, "/inboxes/" & esc(address) & "/messages/" & esc(id))["message"]

proc getOtp*(c: TempMailClient, address, id: string): JsonNode =
  c.call(HttpGet, "/inboxes/" & esc(address) & "/messages/" & esc(id) & "/otp")

proc getLinks*(c: TempMailClient, address, id: string): JsonNode =
  c.call(HttpGet, "/inboxes/" & esc(address) & "/messages/" & esc(id) & "/links")

proc downloadAttachment*(c: TempMailClient, address, id: string, index: int): string =
  if index < 0: raise newException(ValueError, "attachment index must not be negative")
  c.request(HttpGet, "/inboxes/" & esc(address) & "/messages/" & esc(id) & "/attachments/" & $index).body

# -------------------------------------------------------------------- waits

proc waitForMessage*(c: TempMailClient, address: string, timeoutSeconds = 60.0,
                     filters: openArray[(string, string)] = []): MessageSummary =
  ## Looks at mail that ALREADY arrived before waiting: the long poll signals
  ## mail arriving and cannot see a message that landed before the call.
  ## With a filter it polls the listing, because the long poll cannot filter.
  ## The timeout is the caller's, across as many requests as it takes.
  var q = buildQuery(filters, Filters)
  let filtered = q.len > 0
  q.add ("limit", "1")
  let path = "/inboxes/" & esc(address)
  let start = getMonoTime()
  let deadline = start + initDuration(milliseconds = int(timeoutSeconds * 1000))

  # A short 429 inside a wait (for example too many waits open on one key)
  # means "try again in a moment", not "give up". Longer limits still raise.
  # Returns nil after pausing when the server said it is busy.
  proc attempt(p: string, query: seq[(string, string)]): JsonNode =
    try:
      result = c.call(HttpGet, p, query)
    except ApiError as e:
      let pause = if e.retryAfter >= 0: e.retryAfter else: DefaultBackoff
      if e.status != 429 or pause > MaxBackoff: raise
      let leftMs = (deadline - getMonoTime()).inMilliseconds
      if leftMs > 0: sleep(int(min(leftMs, pause * 1000)))
      result = nil

  let first = attempt(path & "/messages", q)
  if first != nil and first.hasKey("messages") and first["messages"].len > 0:
    return toSummary(first["messages"][0])

  while getMonoTime() < deadline:
    let leftMs = (deadline - getMonoTime()).inMilliseconds
    if filtered:
      sleep(int(min(leftMs, PollIntervalMs)))
      let page = attempt(path & "/messages", q)
      if page != nil and page.hasKey("messages") and page["messages"].len > 0:
        return toSummary(page["messages"][0])
    else:
      let secs = clamp(int(ceil(leftMs.float / 1000.0)), 1, MaxServerWait)
      let w = attempt(path & "/wait", @[("timeout", $secs)])
      if w == nil: continue
      let timedOut = w.hasKey("timed_out") and w["timed_out"].kind == JBool and w["timed_out"].getBool
      if not timedOut and w.hasKey("message") and w["message"].kind == JObject: return toSummary(w["message"])
  let waited = (getMonoTime() - start).inMilliseconds.float / 1000.0
  raise newException(NoMessageError, "best-tempmail: no matching message arrived at " & address &
                     " within " & formatFloat(waited, ffDecimal, 1) & "s")

proc waitForOtp*(c: TempMailClient, address: string, timeoutSeconds = 60.0,
                 filters: openArray[(string, string)] = []): JsonNode =
  c.getOtp(address, c.waitForMessage(address, timeoutSeconds, filters).id)

proc waitForCode*(c: TempMailClient, address: string, timeoutSeconds = 60.0,
                  filters: openArray[(string, string)] = []): string =
  ## Raises ExtractionError rather than returning an empty code.
  let r = c.waitForOtp(address, timeoutSeconds, filters)
  if r.sval("code").len > 0: return r.sval("code")
  let e = newException(ExtractionError, "best-tempmail: message " & r.sval("message_id") &
                       " arrived but no verification code could be extracted from it")
  e.messageId = r.sval("message_id")
  e.confidence = r.sval("confidence")
  raise e

proc waitForActionUrl*(c: TempMailClient, address: string, timeoutSeconds = 60.0,
                       filters: openArray[(string, string)] = []): string =
  let l = c.getLinks(address, c.waitForMessage(address, timeoutSeconds, filters).id)
  if l.sval("action_url").len > 0: return l.sval("action_url")
  let e = newException(ExtractionError, "best-tempmail: message " & l.sval("message_id") &
                       " arrived but no clear call-to-action link was found in it")
  e.messageId = l.sval("message_id")
  e.confidence = l.sval("confidence")
  raise e

proc getUsage*(c: TempMailClient): JsonNode = c.call(HttpGet, "/usage")
proc getHealth*(c: TempMailClient): JsonNode = c.call(HttpGet, "/health")

# ------------------------------------------------------------------ webhooks

# SHA-256 and HMAC written out (FIPS 180-4, RFC 2104), so webhook checks need
# no crypto library and no linker flags on any platform.
const K256: array[64, uint32] = [
  0x428a2f98'u32, 0x71374491'u32, 0xb5c0fbcf'u32, 0xe9b5dba5'u32, 0x3956c25b'u32, 0x59f111f1'u32, 0x923f82a4'u32, 0xab1c5ed5'u32,
  0xd807aa98'u32, 0x12835b01'u32, 0x243185be'u32, 0x550c7dc3'u32, 0x72be5d74'u32, 0x80deb1fe'u32, 0x9bdc06a7'u32, 0xc19bf174'u32,
  0xe49b69c1'u32, 0xefbe4786'u32, 0x0fc19dc6'u32, 0x240ca1cc'u32, 0x2de92c6f'u32, 0x4a7484aa'u32, 0x5cb0a9dc'u32, 0x76f988da'u32,
  0x983e5152'u32, 0xa831c66d'u32, 0xb00327c8'u32, 0xbf597fc7'u32, 0xc6e00bf3'u32, 0xd5a79147'u32, 0x06ca6351'u32, 0x14292967'u32,
  0x27b70a85'u32, 0x2e1b2138'u32, 0x4d2c6dfc'u32, 0x53380d13'u32, 0x650a7354'u32, 0x766a0abb'u32, 0x81c2c92e'u32, 0x92722c85'u32,
  0xa2bfe8a1'u32, 0xa81a664b'u32, 0xc24b8b70'u32, 0xc76c51a3'u32, 0xd192e819'u32, 0xd6990624'u32, 0xf40e3585'u32, 0x106aa070'u32,
  0x19a4c116'u32, 0x1e376c08'u32, 0x2748774c'u32, 0x34b0bcb5'u32, 0x391c0cb3'u32, 0x4ed8aa4a'u32, 0x5b9cca4f'u32, 0x682e6ff3'u32,
  0x748f82ee'u32, 0x78a5636f'u32, 0x84c87814'u32, 0x8cc70208'u32, 0x90befffa'u32, 0xa4506ceb'u32, 0xbef9a3f7'u32, 0xc67178f2'u32]

proc rotr(x: uint32, n: int): uint32 {.inline.} = (x shr n) or (x shl (32 - n))

proc sha256(data: string): string =
  var h = [0x6a09e667'u32, 0xbb67ae85'u32, 0x3c6ef372'u32, 0xa54ff53a'u32,
           0x510e527f'u32, 0x9b05688c'u32, 0x1f83d9ab'u32, 0x5be0cd19'u32]
  var msg = data
  let bitLen = uint64(data.len) * 8
  msg.add '\x80'
  while msg.len mod 64 != 56: msg.add '\x00'
  for i in countdown(7, 0): msg.add char((bitLen shr (i * 8)) and 0xff)
  var w: array[64, uint32]
  for chunk in 0 ..< msg.len div 64:
    for i in 0 ..< 16:
      let o = chunk * 64 + i * 4
      w[i] = (uint32(ord(msg[o])) shl 24) or (uint32(ord(msg[o+1])) shl 16) or
             (uint32(ord(msg[o+2])) shl 8) or uint32(ord(msg[o+3]))
    for i in 16 ..< 64:
      let s0 = rotr(w[i-15], 7) xor rotr(w[i-15], 18) xor (w[i-15] shr 3)
      let s1 = rotr(w[i-2], 17) xor rotr(w[i-2], 19) xor (w[i-2] shr 10)
      w[i] = w[i-16] + s0 + w[i-7] + s1
    var (a, b, c, d, e, f, g, hh) = (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7])
    for i in 0 ..< 64:
      let S1 = rotr(e, 6) xor rotr(e, 11) xor rotr(e, 25)
      let ch = (e and f) xor ((not e) and g)
      let t1 = hh + S1 + ch + K256[i] + w[i]
      let S0 = rotr(a, 2) xor rotr(a, 13) xor rotr(a, 22)
      let maj = (a and b) xor (a and c) xor (b and c)
      let t2 = S0 + maj
      hh = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2
    h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e; h[5] += f; h[6] += g; h[7] += hh
  for v in h:
    for i in countdown(3, 0): result.add char((v shr (i * 8)) and 0xff)

proc hmacSha256*(key, data: string): string =
  var k = if key.len > 64: sha256(key) else: key
  while k.len < 64: k.add '\x00'
  var ipad, opad = newString(64)
  for i in 0 ..< 64:
    ipad[i] = char(ord(k[i]) xor 0x36)
    opad[i] = char(ord(k[i]) xor 0x5c)
  sha256(opad & sha256(ipad & data))

proc verifyWebhook*(secret, timestamp, signature, body: string, toleranceSeconds = 300): JsonNode =
  ## Verifies a webhook delivery. body MUST be the raw bytes as received.
  ## toleranceSeconds = 0 skips the replay check (tests only).
  if secret.len == 0: raise newException(ValueError, "a signing secret is required")
  if timestamp.len == 0 or signature.len == 0:
    raise newException(InvalidSignatureError, "best-tempmail: missing timestamp or signature")
  let comma = signature.find(',')
  let provided = (if comma >= 0: signature[comma + 1 .. ^1] else: signature).strip
  let expected = encode(hmacSha256(secret, timestamp & "." & body))
  # Constant time once the lengths match.
  var diff = if expected.len == provided.len: 0 else: 1
  if diff == 0:
    for i in 0 ..< expected.len: diff = diff or (ord(expected[i]) xor ord(provided[i]))
  if diff != 0: raise newException(InvalidSignatureError, "best-tempmail: webhook signature does not match")
  if toleranceSeconds > 0:
    let ts = try: parseBiggestInt(timestamp)
             except ValueError: raise newException(InvalidSignatureError, "best-tempmail: timestamp is not a unix time")
    if abs(getTime().toUnix - ts) > toleranceSeconds:
      raise newException(InvalidSignatureError, "best-tempmail: timestamp outside the tolerance")
  parseJson(body)
