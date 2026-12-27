# Needs tests/mock_server.py running: python3 tests/mock_server.py 8765 &
import std/[unittest, httpclient, json, os, monotimes, times, strutils]
import ../src/besttempmail

let mock = getEnv("BTM_MOCK_URL", "http://127.0.0.1:8765")
const Addr = "nepu+signup@linsal.site"
const Key = "test-key-0000"

proc reset(routes: JsonNode) =
  let h = newHttpClient()
  defer: h.close()
  discard h.request(mock & "/__mock/reset", httpMethod = HttpPost, body = $(%*{"routes": routes}))

proc requests(): JsonNode =
  let h = newHttpClient()
  defer: h.close()
  parseJson(h.getContent(mock & "/__mock/requests"))

proc waited(): int =
  for r in requests():
    if r["path"].getStr.endsWith("/wait"): inc result

proc route(m, suffix: string, responses: varargs[JsonNode]): JsonNode =
  %*{"method": m, "path_suffix": suffix, "responses": @responses}

proc js(status: int, body: JsonNode, headers = newJObject()): JsonNode =
  result = %*{"status": status, "json": body}
  if headers.len > 0: result["headers"] = headers

proc txt(status: int, t: string, headers = newJObject()): JsonNode =
  result = %*{"status": status, "text": t}
  if headers.len > 0: result["headers"] = headers

let summary = %*{"id": "m1", "from": "Shop <no@shop.com>", "subject": "Your code",
                 "date": "2026-12-27T10:00:00.000Z", "has_attachments": false, "to": Addr}

proc listing(msgs: varargs[JsonNode]): JsonNode =
  js(200, %*{"messages": @msgs, "has_more": false, "scanned": msgs.len, "scan_limit_reached": false})

let c = newTempMailClient(Key, mock & "/v1")

suite "best-tempmail":
  test "createInbox sends no body when nothing is set, only set fields otherwise":
    reset(%*[route("POST", "/inboxes", js(201, %*{"address": "a@b.site"}))])
    check c.createInbox().address == "a@b.site"
    discard c.createInbox(domain = "linsal.site", lifetimeMinutes = 60)
    let r = requests()
    check r[0]["body"].getStr == ""
    check parseJson(r[1]["body"].getStr) == %*{"domain": "linsal.site", "lifetime_minutes": 60}

  test "plus-addressed address survives the path":
    reset(%*[route("GET", "", js(200, %*{"address": Addr}))])
    discard c.getInbox(Addr)
    check requests()[0]["raw_path"].getStr == "/v1/inboxes/nepu%2Bsignup%40linsal.site"

  test "delete: 404 is success, 500 is not":
    reset(%*[route("DELETE", "", js(404, %*{"error": "gone"}))])
    c.deleteInbox(Addr)
    reset(%*[route("DELETE", "", js(500, %*{"error": "boom"}))])
    expect ApiError: c.deleteInbox(Addr)

  test "list sends every filter and nothing else":
    reset(%*[route("GET", "/messages", listing())])
    discard c.listMessages(Addr, {"limit": "20", "offset": "40", "order": "oldest", "from": "github",
      "subject": "verify", "q": "confirm", "to": "+signup", "body": "click", "exclude_from": "news",
      "exclude_subject": "welcome", "attachment_name": "invoice", "attachment_type": "pdf",
      "has_attachments": "false", "has_code": "true", "has_link": "false",
      "since": "2026-12-27T10:00:00Z", "until": "2026-12-28T00:00:00Z"})
    check requests()[0]["query"] == %*{"limit": "20", "offset": "40", "order": "oldest", "from": "github",
      "subject": "verify", "q": "confirm", "to": "+signup", "body": "click", "exclude_from": "news",
      "exclude_subject": "welcome", "attachment_name": "invoice", "attachment_type": "pdf",
      "has_attachments": "false", "has_code": "true", "has_link": "false",
      "since": "2026-12-27T10:00:00Z", "until": "2026-12-28T00:00:00Z"}
    expect ValueError: discard c.listMessages(Addr, {"frmo": "typo"})
    expect ValueError: discard c.listMessages(Addr, {"limit": "0"})
    expect ValueError: discard c.listMessages(Addr, {"has_code": "yes"})

  test "getMessage reads the nested message and attachment shape":
    reset(%*[route("GET", "/m1", js(200, %*{"success": true, "message": {"id": "m1", "text": "hi",
      "attachments": [{"index": 0, "filename": "a.pdf", "mime": "application/pdf", "size": 1234,
                       "downloadable": false, "requires_plan": "pro"}]}}))])
    let m = c.getMessage(Addr, "m1")
    check m["text"].getStr == "hi"
    check m["attachments"][0]["mime"].getStr == "application/pdf"

  proc refuse(msgs: varargs[JsonNode]) =
    reset(%*[route("GET", "/wait", txt(500, "this mock refuses the long poll")),
             route("GET", "/otp", js(200, %*{"message_id": "m1", "code": "482913", "confidence": "high"})),
             route("GET", "/messages", listing(msgs))])

  test "guard: the mock really refuses the long poll":
    refuse()
    expect ApiError: discard c.waitForMessage(Addr, 1.0)

  test "waitForMessage finds mail that had already arrived":
    refuse(summary)
    check c.waitForMessage(Addr, 5.0).id == "m1"
    check waited() == 0

  test "waitForCode finds mail that had already arrived":
    refuse(summary)
    check c.waitForCode(Addr, 5.0) == "482913"
    check waited() == 0

  test "unfiltered wait long-polls when the inbox is empty":
    reset(%*[route("GET", "/wait", js(200, %*{"message": summary})), route("GET", "/messages", listing())])
    check c.waitForMessage(Addr, 5.0).id == "m1"
    for r in requests():
      if r["path"].getStr.endsWith("/wait"): check r["query"]["timeout"].getStr == "5"

  test "filtered wait never long-polls":
    reset(%*[route("GET", "/wait", txt(500, "no")), route("GET", "/messages", listing(), listing(summary))])
    check c.waitForMessage(Addr, 10.0, {"subject": "code", "has_code": "true"}).id == "m1"
    let last = requests()[^1]
    check last["query"]["subject"].getStr == "code"
    check last["query"]["has_code"].getStr == "true"
    check last["query"]["limit"].getStr == "1"
    check waited() == 0

  test "honours the timeout across several long polls":
    reset(%*[route("GET", "/wait", js(200, %*{"message": nil, "timed_out": true})), route("GET", "/messages", listing())])
    let t = getMonoTime()
    expect NoMessageError: discard c.waitForMessage(Addr, 2.5)
    check (getMonoTime() - t).inMilliseconds >= 2400
    check waited() > 1

  test "a short 429 during a wait pauses and keeps waiting; a long one raises":
    reset(%*[route("GET", "/wait",
                   js(429, %*{"error": "Too many concurrent wait requests."}, %*{"Retry-After": "1"}),
                   js(200, %*{"message": summary})),
             route("GET", "/messages", listing())])
    var t = getMonoTime()
    check c.waitForMessage(Addr, 10.0).id == "m1"
    check (getMonoTime() - t).inMilliseconds >= 900
    check waited() == 2
    reset(%*[route("GET", "/wait", js(429, %*{"error": "Daily limit reached."}, %*{"Retry-After": "3600"})),
             route("GET", "/messages", listing())])
    t = getMonoTime()
    try:
      discard c.waitForMessage(Addr, 10.0)
      fail()
    except ApiError as e:
      check e.status == 429
    check (getMonoTime() - t).inMilliseconds < 2000

  test "waitForCode raises when no code could be extracted":
    reset(%*[route("GET", "/otp", js(200, %*{"message_id": "m1", "code": nil, "confidence": "none"})),
             route("GET", "/messages", listing(summary))])
    try:
      discard c.waitForCode(Addr, 2.0)
      fail()
    except ExtractionError as e:
      check e.messageId == "m1"

  test "API error carries status, message, request id and retry-after":
    reset(%*[route("GET", "/usage", js(429, %*{"error": "Slow down.", "request_id": "req_1"}, %*{"Retry-After": "30"}))])
    try:
      discard c.getUsage()
      fail()
    except ApiError as e:
      check e.status == 429
      check e.retryAfter == 30
      check e.requestId == "req_1"
      check "429: Slow down." in e.msg
    reset(%*[route("GET", "/health", txt(502, "<html>Bad Gateway</html>", %*{"X-Request-ID": "edge-9"}))])
    try:
      discard c.getHealth()
      fail()
    except ApiError as e:
      check "Bad Gateway" in e.msg
      check e.requestId == "edge-9"

  test "sends the key, keyless sends none, the key is never printable":
    reset(%*[route("GET", "/usage", js(200, %*{"plan": "free"}))])
    discard c.getUsage()
    discard newTempMailClient(baseUrl = mock & "/v1").getUsage()
    let r = requests()
    check r[0]["headers"]["x-api-key"].getStr == Key
    check not r[1]["headers"].hasKey("x-api-key")
    check r[0]["headers"]["user-agent"].getStr.startsWith("best-tempmail-nim/")
    check Key notin $c

  test "verifies webhook signatures":
    let body = """{"event":"message.received","timestamp":1766829600,"address":"a@b.site","message":{"id":"m1","subject":"Hi"}}"""
    let sig = "v1,EQb7/NtzC0YwoxYyuSJqowVb4/YJYDvErWCVykNThJM="
    check verifyWebhook("whsec_test", "1766829600", sig, body, 0)["message"]["subject"].getStr == "Hi"
    expect InvalidSignatureError: discard verifyWebhook("whsec_test", "1766829600", sig, body.replace("Hi", "Ho"), 0)
    expect InvalidSignatureError: discard verifyWebhook("whsec_test", "1766829600", sig, body)
    expect InvalidSignatureError: discard verifyWebhook("other", "1766829600", sig, body, 0)
