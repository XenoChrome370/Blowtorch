# blowtorch-ts

Typed, thin wrappers over the Blowtorch `bt` CLI. The SDK adds no browser logic:
it spawns `bt --json`, parses the one NDJSON response, and returns it.

```ts
import { ignite, beam, click, snuff, flicker, BlowtorchError } from "blowtorch";

try {
  const page = await ignite("https://example.com");
  const session = String(page.session);
  const text = await beam(session);
  console.log(String(text.text).slice(0, 200));
  const change = await flicker(session, { since: String(text.content_hash) });
  console.log(change.changed);
  await snuff(session);
} catch (error) {
  if (error instanceof BlowtorchError) {
    console.error(error.code, error.message, error.hint);
  }
}
```

`bt` must be on `PATH`, or pass `binary: "/path/to/bt"`. `BLOWTORCH_HOME` and
`BLOWTORCH_DAEMON` are honoured the same way as the CLI. Build with
`npm install && npm run build`.
