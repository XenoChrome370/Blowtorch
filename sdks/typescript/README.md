# blowtorch-ts

Typed, thin wrappers over the Blowtorch `bt` CLI. The SDK adds no browser logic:
it spawns `bt --json`, parses the one NDJSON response, and returns it.

```ts
import {
  ignite, beam, locate, act, forms, diagnose, monitor, snuff, BlowtorchError,
} from "blowtorch";

try {
  const page = await ignite("https://example.com");
  const session = String(page.session);
  const text = await beam(session);
  console.log(String(text.text).slice(0, 200));

  const target = await locate(session, { role: "button", name: "Sign in" });
  if (target.ambiguous) {
    console.log("candidates", target.matches);
  } else {
    await act(session, {
      role: "textbox", name: "Email", action: "fill", value: "me@example.com",
    });
    await act(session, { role: "button", name: "Sign in", action: "click" });
  }

  console.log(await forms(session));
  console.log(await diagnose(session));
  await monitor(session, { untilText: "Order confirmed", timeoutMs: 60000 });
  await snuff(session);
} catch (error) {
  if (error instanceof BlowtorchError) {
    console.error(error.code, error.message, error.hint);
  }
}
```

More helpers: `collect(urls, { concurrency })`, `memoryList()`,
`memoryLearn(session)`, `memoryForget(host)`, `approvalsList()`, and
`approvalsDecide(approvalId, { approve, note })`. Approval decisions are for a
human-facing tool; an agent should only present an id a person already approved.

`bt` must be on `PATH`, or pass `binary: "/path/to/bt"`. `BLOWTORCH_HOME` and
`BLOWTORCH_DAEMON` are honoured the same way as the CLI. Build with
`npm install && npm run build`.
