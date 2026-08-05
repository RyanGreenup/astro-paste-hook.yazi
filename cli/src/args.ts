/**
 * A very small argv parser.
 *
 * Hand-rolled rather than pulled from a library because the commands need
 * variadic positionals (an even-length list of move pairs), and because every
 * dependency here is paid for on each invocation by the Yazi plugin.
 */

export interface ParsedArgs {
  readonly command: string | undefined;
  readonly positionals: readonly string[];
  readonly flags: ReadonlyMap<string, string | true>;
}

/** Options that take a value; everything else is treated as a boolean flag. */
const VALUE_FLAGS = new Set(["root", "project", "concurrency"]);

export function parseArgs(argv: readonly string[]): ParsedArgs {
  const positionals: string[] = [];
  const flags = new Map<string, string | true>();
  let command: string | undefined;
  let onlyPositionals = false;

  for (let i = 0; i < argv.length; i += 1) {
    const token = argv[i];
    if (token === undefined) {
      continue;
    }

    if (onlyPositionals || !token.startsWith("-")) {
      if (command === undefined && !onlyPositionals) {
        command = token;
      } else {
        positionals.push(token);
      }
      continue;
    }

    if (token === "--") {
      onlyPositionals = true;
      continue;
    }

    const body = token.replace(/^--?/u, "");
    const equals = body.indexOf("=");
    if (equals !== -1) {
      flags.set(body.slice(0, equals), body.slice(equals + 1));
      continue;
    }

    if (VALUE_FLAGS.has(body)) {
      const next = argv[i + 1];
      if (next === undefined) {
        throw new Error(`Missing value for --${body}`);
      }
      flags.set(body, next);
      i += 1;
      continue;
    }

    flags.set(body, true);
  }

  return { command, positionals, flags };
}

export function flagString(args: ParsedArgs, name: string): string | undefined {
  const value = args.flags.get(name);
  return typeof value === "string" ? value : undefined;
}

export function flagBool(args: ParsedArgs, name: string): boolean {
  return args.flags.get(name) === true;
}
