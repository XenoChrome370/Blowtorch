# blowtorch-py

Typed, thin wrappers over the Blowtorch `bt` CLI. The SDK has no browser or
daemon logic of its own: it spawns `bt --json`, parses the one NDJSON response,
and returns it.

```python
from blowtorch import ignite, beam, click, snuff, BlowtorchError

try:
    page = ignite("https://example.com")
    session = page["session"]
    text = beam(session)
    print(text["text"][:200])
    snuff(session)
except BlowtorchError as error:
    print(error.code, error.message, error.hint)
```

`bt` must be on `PATH`, or pass `binary="/path/to/bt"`. `BLOWTORCH_HOME` and
`BLOWTORCH_DAEMON` are honoured the same way as the CLI.
