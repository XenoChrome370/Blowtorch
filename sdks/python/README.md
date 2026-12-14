# blowtorch-py

Typed, thin wrappers over the Blowtorch `bt` CLI. The SDK has no browser or
daemon logic of its own: it spawns `bt --json`, parses the one NDJSON response,
and returns it.

```python
from blowtorch import ignite, beam, locate, act, forms, snuff, BlowtorchError

try:
    page = ignite("https://example.com")
    session = page["session"]
    text = beam(session)
    print(text["text"][:200])

    # Describe intent instead of discovering every block id.
    target = locate(session, role="button", name="Sign in")
    if target["ambiguous"]:
        print("candidates:", target["matches"])
    else:
        act(session, role="textbox", name="Email", action="fill", value="me@example.com")
        act(session, role="button", name="Sign in", action="click")

    print(forms(session))
    snuff(session)
except BlowtorchError as error:
    print(error.code, error.message, error.hint)
```

More helpers:

- `monitor(session, until_text="Order confirmed", timeout_ms=60000)`
- `collect(["https://a.example", "https://b.example"], concurrency=2)`
- `diagnose(session)`
- `memory_list()`, `memory_learn(session)`, `memory_forget(host)`
- `approvals_list()`, `approvals_decide(approval_id, approve=True, note="...")`

Approval decisions are included for a human-facing tool. An agent should only
present an `approval_id` that a person already approved.

`bt` must be on `PATH`, or pass `binary="/path/to/bt"`. `BLOWTORCH_HOME` and
`BLOWTORCH_DAEMON` are honoured the same way as the CLI.
