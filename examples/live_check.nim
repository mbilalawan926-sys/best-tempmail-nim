# Checks this package against the real API. Needs BTM_API_KEY. Exits 1 on any failure.
#   nim c -r -d:ssl examples/live_check.nim
import std/[os, monotimes, times, strutils, json]
import ../src/besttempmail

let key = getEnv("BTM_API_KEY")
if key.len == 0:
  quit("BTM_API_KEY is not set; refusing to run a live check that would test nothing.", 1)
let c = newTempMailClient(key)
var fails = 0
template check(name: string, body: untyped) =
  try:
    let d: string = body
    echo "PASS  ", name, (if d.len > 0: "  (" & d & ")" else: "")
  except CatchableError:
    inc fails
    echo "FAIL  ", name, ": ", getCurrentExceptionMsg()

check "usage": "plan " & c.getUsage(){"plan"}.getStr
check "key not printable": (if key in $c: raise newException(ValueError, "leaked") else: "")
let a = c.createInbox().address
check "create inbox": a
check "domains": (if c.getDomains().len == 0: raise newException(ValueError, "empty") else: "")
check "every filter accepted": (discard c.listMessages(a, {"from": "a", "to": "+x", "has_code": "true", "order": "oldest", "limit": "5"}); "")
proc filteredTimesOut(): string =
  try:
    discard c.waitForMessage(a, 3.0, {"subject": "never"})
  except NoMessageError:
    return ""
  raise newException(ValueError, "no timeout")

proc honours60(): string =
  let t = getMonoTime()
  try: discard c.waitForMessage(a, 60.0)
  except NoMessageError: discard
  let s = (getMonoTime() - t).inSeconds
  if s < 59: raise newException(ValueError, "gave up early")
  "waited " & $s & "s"

check "filtered wait times out": filteredTimesOut()
check "unfiltered wait honours 60s": honours60()
check "delete": (c.deleteInbox(a); "")
check "delete again": (c.deleteInbox(a); "")
echo(if fails > 0: "\n" & $fails & " FAILED" else: "\nALL PASSED")
quit(if fails > 0: 1 else: 0)
