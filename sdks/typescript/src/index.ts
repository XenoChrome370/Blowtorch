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
    const failure = error as {
      stdout?: string;
      stderr?: string;
      code?: number | string | null;
      killed?: boolean;
      signal?: string | null;
    };
    if (failure.code == null && (failure.killed === true || failure.signal === "SIGTERM")) {
      const payload: BlowtorchResponse = {
        ok: false,
        error: {
          code: "timeout",
          message: `bt did not answer within ${options.timeoutMs} ms`,
          hint: "raise timeoutMs or check the daemon with bt logs",
        },
      };
      throw new BlowtorchError(
        "timeout",
        String((payload.error as Record<string, unknown>).message),
        2,
        payload,
        String((payload.error as Record<string, unknown>).hint),
      );
    }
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

export interface SemanticOptions {
  role?: string;
  name?: string;
  text?: string;
  href?: string;
  fuzzy?: boolean;
  nth?: number;
  memory?: boolean;
}

function semanticFlags(options: SemanticOptions): string[] {
  const flags: string[] = [];
  if (options.role) flags.push("--role", options.role);
  if (options.name) flags.push("--name", options.name);
  if (options.text) flags.push("--text", options.text);
  if (options.href) flags.push("--href", options.href);
  if (options.fuzzy) flags.push("--fuzzy");
  if (options.nth !== undefined) flags.push("--nth", String(options.nth));
  if (options.memory) flags.push("--memory");
  return flags;
}

export function locate(
  session: string,
  options: RunOptions & SemanticOptions = {},
): Promise<BlowtorchResponse> {
  return run("locate", [session, ...semanticFlags(options)], options);
}

export interface ActOptions extends SemanticOptions {
  action?: "click" | "fill" | "select" | "press" | "upload";
  value?: string;
  key?: string;
  files?: string[];
  learn?: boolean;
  approvalId?: string;
  requiresApproval?: boolean;
  reason?: string;
}

export function act(
  session: string,
  options: RunOptions & ActOptions = {},
): Promise<BlowtorchResponse> {
  const flags = semanticFlags(options);
  flags.push("--action", options.action ?? "click");
  if (options.value !== undefined) flags.push("--value", options.value);
  if (options.key !== undefined) flags.push("--key", options.key);
  for (const file of options.files ?? []) flags.push("--file", file);
  if (options.learn) flags.push("--learn");
  if (options.approvalId) flags.push("--approval", options.approvalId);
  if (options.requiresApproval) flags.push("--require-approval");
  if (options.reason) flags.push("--reason", options.reason);
  return run("act", [session, ...flags], options);
}

export function forms(
  session: string,
  options: RunOptions & { form?: string } = {},
): Promise<BlowtorchResponse> {
  return run("forms", options.form ? [session, "--form", options.form] : [session], options);
}

export interface MonitorOptions {
  untilText?: string;
  untilGone?: string;
  untilChanged?: string;
  untilUrl?: string;
  untilTitle?: string;
  anyChange?: boolean;
  pollMs?: number;
  maxPolls?: number;
  timeoutMs?: number;
}

export function monitor(
  session: string,
  options: RunOptions & MonitorOptions = {},
): Promise<BlowtorchResponse> {
  const flags: string[] = [];
  if (options.untilText) flags.push("--until-text", options.untilText);
  if (options.untilGone) flags.push("--until-gone", options.untilGone);
  if (options.untilChanged) flags.push("--until-changed", options.untilChanged);
  if (options.untilUrl) flags.push("--until-url", options.untilUrl);
  if (options.untilTitle) flags.push("--until-title", options.untilTitle);
  if (options.anyChange) flags.push("--until-any-change");
  if (options.pollMs !== undefined) flags.push("--poll", `${options.pollMs}ms`);
  if (options.maxPolls !== undefined) flags.push("--max-polls", String(options.maxPolls));
  if (options.timeoutMs !== undefined) flags.push("--timeout", `${options.timeoutMs}ms`);
  return run("monitor", [session, ...flags], options);
}

export interface CollectOptions {
  concurrency?: number;
  maxBlocks?: number;
  maxChars?: number;
  keep?: boolean;
  nozzle?: string;
  ignoreRobots?: boolean;
}

export function collect(
  urls: string[],
  options: RunOptions & CollectOptions = {},
): Promise<BlowtorchResponse> {
  const flags: string[] = [];
  if (options.concurrency !== undefined) flags.push("--concurrency", String(options.concurrency));
  if (options.maxBlocks !== undefined) flags.push("--max-blocks", String(options.maxBlocks));
  if (options.maxChars !== undefined) flags.push("--max-chars", String(options.maxChars));
  if (options.keep) flags.push("--keep");
  if (options.nozzle) flags.push("--nozzle", options.nozzle);
  if (options.ignoreRobots) flags.push("--ignore-robots");
  return run("collect", [...urls, ...flags], options);
}

export function diagnose(session: string, options: RunOptions = {}): Promise<BlowtorchResponse> {
  return run("diagnose", [session], options);
}

export function memoryList(options: RunOptions = {}): Promise<BlowtorchResponse> {
  return run("memory", ["list"], options);
}

export function memoryLearn(session: string, options: RunOptions = {}): Promise<BlowtorchResponse> {
  return run("memory", ["learn", session], options);
}

export function memoryForget(
  host: string,
  options: RunOptions & { key?: string } = {},
): Promise<BlowtorchResponse> {
  return run("memory", options.key ? ["forget", host, "--key", options.key] : ["forget", host], options);
}

export function approvalsList(options: RunOptions = {}): Promise<BlowtorchResponse> {
  return run("approvals", ["list"], options);
}

export function approvalsDecide(
  approvalId: string,
  options: RunOptions & { approve?: boolean; note?: string } = {},
): Promise<BlowtorchResponse> {
  const action = options.approve === false ? "reject" : "approve";
  return run("approvals", options.note ? [action, approvalId, "--note", options.note] : [action, approvalId], options);
}
