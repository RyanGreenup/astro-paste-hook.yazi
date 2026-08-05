import remarkFrontmatter from "remark-frontmatter";
import remarkMdx from "remark-mdx";
import remarkParse from "remark-parse";
import { unified } from "unified";
import { visit } from "unist-util-visit";

/**
 * Decides what to do with one URL found in a document.
 *
 * Returning undefined means "leave this alone". Note that returning the URL
 * unchanged is NOT the same thing: it records a hit without altering the text,
 * which is how the read-only referrer report reuses this traversal.
 */
export type UrlRewriter = (url: string) => string | undefined;

interface PositionedNode {
  readonly type: string;
  readonly url?: string;
  readonly value?: string;
  readonly name?: string;
  readonly attributes?: readonly PositionedNode[];
  readonly position?: {
    readonly start: { readonly offset?: number };
    readonly end: { readonly offset?: number };
  };
}

export interface Edit {
  readonly start: number;
  readonly end: number;
  /** The text as written in the source. */
  readonly url: string;
  /** The replacement; equal to `url` in referrer mode. */
  readonly value: string;
}

const parser = unified().use(remarkParse).use(remarkFrontmatter).use(remarkMdx);
const YAML_LINK_VALUE_CAPTURE = 4;

function nodeRange(node: PositionedNode): [number, number] | undefined {
  const start = node.position?.start.offset;
  const end = node.position?.end.offset;
  return start === undefined || end === undefined ? undefined : [start, end];
}

interface EditContext {
  readonly source: string;
  readonly rewrite: UrlRewriter;
  readonly edits: Edit[];
}

function addLiteralEdit(context: EditContext, node: PositionedNode, literal: string): void {
  const { source, rewrite, edits } = context;
  const changed = rewrite(literal);
  const range = nodeRange(node);
  if (changed === undefined || range === undefined) {
    return;
  }
  const [start, end] = range;
  const index = source.slice(start, end).indexOf(literal);
  if (index !== -1) {
    edits.push({
      start: start + index,
      end: start + index + literal.length,
      url: literal,
      value: changed,
    });
  }
}

/**
 * Walks a Markdown/MDX document and collects an edit for every URL the rewriter
 * claims. Edits carry source offsets so callers splice the original text rather
 * than re-serialising the tree, which keeps formatting byte-identical.
 */
export function collectEdits(source: string, rewrite: UrlRewriter): Edit[] {
  const tree = parser.parse(source);
  const edits: Edit[] = [];
  const context: EditContext = { source, rewrite, edits };

  visit(tree, (rawNode) => {
    const node = rawNode as PositionedNode;
    if ((node.type === "link" || node.type === "definition") && node.url !== undefined) {
      addLiteralEdit(context, node, node.url);
      return;
    }

    if (node.type === "mdxJsxFlowElement" || node.type === "mdxJsxTextElement") {
      for (const attribute of node.attributes ?? []) {
        if (
          attribute.type === "mdxJsxAttribute" &&
          (attribute.name === "href" || attribute.name === "link") &&
          typeof attribute.value === "string"
        ) {
          addLiteralEdit(context, attribute, attribute.value);
        }
      }
      return;
    }

    if (node.type === "yaml" && node.value !== undefined) {
      const range = nodeRange(node);
      if (range === undefined) {
        return;
      }
      const [start] = range;
      const yaml = source.slice(start, range[1]);
      // Targets the Starlight `hero.actions[].link` shape. The backreference
      // keeps the quotes matched; this is deliberately narrow rather than a
      // full YAML parse, so only keys literally named `link:` are touched.
      const linkPattern = /(^|\n)(\s*link:\s*)(["']?)(\/[^\s"']+)(\3)(?=\s*(?:\n|$))/gu;
      for (const match of yaml.matchAll(linkPattern)) {
        const value = match.at(YAML_LINK_VALUE_CAPTURE);
        if (value !== undefined && match.index !== undefined) {
          const changed = rewrite(value);
          if (changed !== undefined) {
            const valueOffset = match[0].lastIndexOf(value);
            edits.push({
              start: start + match.index + valueOffset,
              end: start + match.index + valueOffset + value.length,
              url: value,
              value: changed,
            });
          }
        }
      }
    }
  });

  return edits;
}

/** Splices edits into the source, back to front so earlier offsets stay valid. */
export function applyEdits(source: string, edits: readonly Edit[]): string {
  const ordered = edits.toSorted((left, right) => right.start - left.start);

  // Each visited node contributes at most one edit, so ranges should never
  // overlap. Fail loudly if that ever stops holding: silently splicing
  // overlapping ranges would corrupt the file.
  for (let i = 1; i < ordered.length; i += 1) {
    const later = ordered[i - 1];
    const earlier = ordered[i];
    if (earlier !== undefined && later !== undefined && earlier.end > later.start) {
      throw new Error(`Overlapping edits at offsets ${String(earlier.start)} and ${String(later.start)}`);
    }
  }

  let result = source;
  for (const edit of ordered) {
    result = `${result.slice(0, edit.start)}${edit.value}${result.slice(edit.end)}`;
  }
  return result;
}

/**
 * Resolves a source offset to a 1-based line and column.
 *
 * Columns are UTF-16 code units, matching the offsets remark reports; they are
 * informational only. Only called for hits, so the linear scan does not matter.
 */
export function lineColumnAt(source: string, offset: number): { line: number; column: number } {
  let line = 1;
  let lineStart = 0;
  for (let i = 0; i < offset; i += 1) {
    if (source.charCodeAt(i) === 10) {
      line += 1;
      lineStart = i + 1;
    }
  }
  return { line, column: offset - lineStart + 1 };
}
