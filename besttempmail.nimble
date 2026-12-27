version       = "1.0.0"
author        = "best-tempmail.com"
description   = "Disposable email inboxes for automated tests: wait for the signup email, get the code or the link."
license       = "MIT"
srcDir        = "src"

requires "nim >= 1.6.0"

task test, "Run the tests (needs tests/mock_server.py running)":
  exec "nim c -r --hints:off -d:ssl tests/test_client.nim"
