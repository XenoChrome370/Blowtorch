import { execFile } from "node:child_process";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);

/** One response object from the `bt` CLI. `ok` gates every field. */
export type BlowtorchResponse = { ok: boolean } & Record<string, unknown>;

export class BlowtorchError extends Error {
  readonly code: string;
  readonly hint?: string;
  readonly exitCode: number;
  readonly payload: BlowtorchResponse;

  constructor(code: string, message: string, exitCode: number, payload: BlowtorchResponse, hint?: string) {
    super(message);
    this.name = "BlowtorchError";
    this.code = code;
    this.hint = hint;
    this.exitCode = exitCode;
    this.payload = payload;
  }
}

export interface RunOptions {
  binary?: string;
  env?: NodeJS.ProcessEnv;
  timeoutMs?: number;
}

/** Run one verb and return its NDJSON response. Throws on `ok: false`. */
export async function run(
  verb: string,
  args: string[] = [],
  options: RunOptions = {},
): Promise<BlowtorchResponse> {
  const binary = options.binary ?? "bt";
  try {
    const { stdout } = await execFileAsync(
      binary,
      ["--json", verb, ...args],
      {
        env: { ...process.env, ...options.env },
        timeout: options.timeoutMs,
        maxBuffer: 64 * 1024 * 1024,
      },
    );
    const payload = parseResponse(stdout);
    if (!payload.ok) {
      const error = (payload.error as Record<string, unknown> | undefined) ?? {};
      throw new BlowtorchError(
        String(error.code ?? "internal_error"),
        String(error.message ?? "command failed"),
        0,
        payload,
        error.hint ? String(error.hint) : undefined,
      );
    }
    return payload;
  } catch (error) {
    if (error instanceof BlowtorchError) throw error;
    const failure = error as { stdout?: string; stderr?: string; code?: number };
    const payload = parseResponse(failure.stdout ?? "") as BlowtorchResponse;
    const detail = (payload.error as Record<string, unknown> | undefined) ?? {};
    throw new BlowtorchError(
      String(detail.code ?? "daemon_unavailable"),
      String(detail.message ?? failure.stderr ?? "bt failed"),
      typeof failure.code === "number" ? failure.code : 6,
      payload,
      detail.hint ? String(detail.hint) : undefined,
    );
  }
}

function parseResponse(stdout: string): BlowtorchResponse {
  const line = stdout.trim().split("\n").filter(Boolean).pop();
  if (!line) return { ok: false, error: { code: "daemon_unavailable", message: "bt returned no output" } };
  try {
    return JSON.parse(line) as BlowtorchResponse;
  } catch {
    return { ok: false, error: { code: "internal_error", message: line } };
  }
}

export function ignite(url: string, options: RunOptions & { nozzle?: string } = {}): Promise<BlowtorchResponse> {
  const args = options.nozzle ? [url, "--nozzle", options.nozzle] : [url];
  return run("ignite", args, options);
}

export function beam(session: string, options: RunOptions = {}): Promise<BlowtorchResponse> {
  return run("read", [session], options);
}

export function click(session: string, block: string, options: RunOptions = {}): Promise<BlowtorchResponse> {
  return run("click", [session, block], options);
}

export function flicker(
  session: string,
  options: RunOptions & { since?: string } = {},
): Promise<BlowtorchResponse> {
  return run("flicker", options.since ? [session, "--since", options.since] : [session], options);
}

export function snuff(session: string, options: RunOptions = {}): Promise<BlowtorchResponse> {
  return run("snuff", [session], options);
}

export function gauge(options: RunOptions = {}): Promise<BlowtorchResponse> {
  return run("gauge", [], options);
}

export function ashStats(options: RunOptions = {}): Promise<BlowtorchResponse> {
  return run("ash", ["stats"], options);
}
