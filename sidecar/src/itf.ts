/// Test support: reads the traces that `quint run --mbt --out-itf` writes, in
/// the Informal Trace Format (ITF), for the trace-replay tests
/// (`*.trace.test.ts`). `quint/generate-traces.sh` writes the traces into
/// `sidecar/test/traces/<Spec>/`. See quint/README.md.

import fs from "node:fs";
import { dirname, isAbsolute, relative, resolve, sep } from "node:path";
import { pathToFileURL } from "node:url";

/// One state of a trace.
export class ItfState {
  constructor(
    private readonly json: Record<string, unknown>,
    readonly index: number
  ) {}

  /// The name of the action that made this state (`init` for state 0).
  get action(): string {
    return itf.str(this.json["mbt::actionTaken"]);
  }

  /// The value of a spec variable, by its name without the module path.
  variable(name: string): unknown {
    const key = Object.keys(this.json).find((k) => k === name || k.endsWith(`::${name}`));
    if (key === undefined) throw new Error(`state ${this.index}: no variable ${name}`);
    return this.json[key];
  }

  /// The value that the action picked for the `nondet` binding `name`.
  pick(name: string): unknown {
    const picks = this.json["mbt::nondetPicks"] as Record<string, unknown> | undefined;
    const option = picks?.[name];
    const { tag, value } = itf.variant(option);
    if (tag !== "Some") throw new Error(`state ${this.index}: no pick for ${name}`);
    return value;
  }
}

export interface Trace {
  file: string;
  states: ItfState[];
  recordReplay(): void;
}

function recordReplay(url: URL): void {
  const receipts = process.env.QUINT_RECEIPTS;
  if (!receipts) return;
  const root = process.env.QUINT_REPLAY_ROOT;
  const file = fs.realpathSync(url);
  const id = root ? relative(root, file) : "";
  if (!id || id === ".." || id.startsWith(`..${sep}`) || isAbsolute(id)) {
    throw new Error(`${file}: trace is outside the replay manifest folder`);
  }
  const receipt = resolve(receipts, id);
  fs.mkdirSync(dirname(receipt), { recursive: true });
  fs.writeFileSync(receipt, "");
}

/// The traces in `folder`, named `trace_0.itf.json`, `trace_1.itf.json` and
/// so on, in number order.
export function loadTraces(folder: URL): Trace[] {
  const traces: Trace[] = [];
  for (let i = 0; ; i++) {
    const file = `trace_${i}.itf.json`;
    const url = new URL(file, folder);
    if (!fs.existsSync(url)) break;
    const json = JSON.parse(fs.readFileSync(url, "utf8")) as { states: Record<string, unknown>[] };
    traces.push({ file, states: json.states.map((s, index) => new ItfState(s, index)), recordReplay: () => recordReplay(url) });
  }
  return traces;
}

/// The folder of the traces of `spec`, from the compiled test in `dist/`.
export function traceFolder(spec: string): URL {
  const root = process.env.QUINT_TRACES;
  if (root) return pathToFileURL(resolve(root, "sidecar", spec) + sep);
  return new URL(`../test/traces/${spec}/`, import.meta.url);
}

/// The message of a test that finds no traces. Git ignores the traces, so a
/// new checkout has none until the script writes them.
export const NO_TRACES = "no traces: run `bash quint/generate-traces.sh` first";

function fail(what: string, value: unknown): never {
  throw new Error(`ITF: expected ${what}, got ${JSON.stringify(value)}`);
}

/// Decoders for ITF values.
export const itf = {
  /// `{"#bigint": "7"}`
  int(v: unknown): number {
    const s = (v as { "#bigint"?: unknown } | null)?.["#bigint"];
    if (typeof s !== "string") fail("an int", v);
    return Number(s);
  },
  bool(v: unknown): boolean {
    if (typeof v !== "boolean") fail("a bool", v);
    return v;
  },
  str(v: unknown): string {
    if (typeof v !== "string") fail("a string", v);
    return v;
  },
  list(v: unknown): unknown[] {
    if (!Array.isArray(v)) fail("a list", v);
    return v;
  },
  /// A record field.
  field(v: unknown, name: string): unknown {
    if (v === null || typeof v !== "object" || !(name in v)) fail(`a record with ${name}`, v);
    return (v as Record<string, unknown>)[name];
  },
  /// `{"tag": "Full", "value": ...}`
  variant(v: unknown): { tag: string; value: unknown } {
    const tag = (v as { tag?: unknown } | null)?.tag;
    if (typeof tag !== "string") fail("a variant", v);
    return { tag, value: (v as { value: unknown }).value };
  },
  /// `{"#set": [...]}`
  set(v: unknown): unknown[] {
    const items = (v as { "#set"?: unknown } | null)?.["#set"];
    if (!Array.isArray(items)) fail("a set", v);
    return items;
  },
  /// `{"#map": [[key, value], ...]}`
  map(v: unknown): [unknown, unknown][] {
    const entries = (v as { "#map"?: unknown } | null)?.["#map"];
    if (!Array.isArray(entries)) fail("a map", v);
    return entries as [unknown, unknown][];
  },
};
