import { afterEach, describe, expect, it } from "bun:test";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { moveAstroDocs } from "../src/links";

const roots: string[] = [];

async function fixture(files: Record<string, string>): Promise<string> {
  const root = await mkdtemp(path.join(tmpdir(), "astro-links-move-"));
  roots.push(root);
  await Promise.all(
    Object.entries(files).map(async ([name, contents]) => {
      const filePath = path.join(root, name);
      await mkdir(path.dirname(filePath), { recursive: true });
      await writeFile(filePath, contents);
    }),
  );
  return root;
}

// Ported unchanged from the original vitest suite, so the vendored behaviour is
// pinned exactly as it was before the refactor.
describe("moveAstroDocs", () => {
  afterEach(async () => {
    await Promise.all(roots.splice(0).map((root) => rm(root, { recursive: true, force: true })));
  });

  it("moves a page and updates Markdown, reference, LinkCard, and hero links", async () => {
    const root = await fixture({
      "guides/old.mdx": "# Old\n",
      "index.mdx": `---
hero:
  actions:
    - text: Start
      link: /guides/old/#intro
---
[inline](/guides/old/) and [reference][old]

[old]: /guides/old?view=full

<LinkCard title="Old" href="/guides/old" />
`,
    });

    const result = await moveAstroDocs({ root, from: "guides/old.mdx", to: "start/new.mdx" });

    expect(await readFile(path.join(root, "start/new.mdx"), "utf8")).toBe("# Old\n");
    expect(await readFile(path.join(root, "index.mdx"), "utf8")).toBe(`---
hero:
  actions:
    - text: Start
      link: /start/new/#intro
---
[inline](/start/new/) and [reference][old]

[old]: /start/new?view=full

<LinkCard title="Old" href="/start/new" />
`);
    expect(result).toMatchObject({ filesScanned: 2, filesUpdated: 1, linksUpdated: 4 });
  });

  it("moves a directory and only rewrites its route boundary", async () => {
    const root = await fixture({
      "old/index.md": "[child](/old/child/)\n",
      "old/child.md": "[home](/old/)\n",
      "other.md": "[old](/old) [child](/old/child#part) [similar](/older/)\n",
    });

    await moveAstroDocs({ root, from: "old", to: "new/nested" });

    expect(await readFile(path.join(root, "new/nested/index.md"), "utf8")).toBe(
      "[child](/new/nested/child/)\n",
    );
    expect(await readFile(path.join(root, "other.md"), "utf8")).toBe(
      "[old](/new/nested) [child](/new/nested/child#part) [similar](/older/)\n",
    );
  });

  it("ignores fragments, external URLs, images, dynamic attributes, and code", async () => {
    const content = `[fragment](#old) [external](https://example.com/old) ![image](/old/image.png)

<LinkCard href={dynamicLink} />

\`[inline code](/old/)\`

\`\`\`md
[fenced](/old/)
\`\`\`
`;
    const root = await fixture({ "old.md": "# Old\n", "links.mdx": content });

    await moveAstroDocs({ root, from: "old.md", to: "new.md" });

    expect(await readFile(path.join(root, "links.mdx"), "utf8")).toBe(content);
  });

  it("supports dry runs without changing files", async () => {
    const root = await fixture({ "old.md": "# Old\n", "links.md": "[old](/old/)\n" });

    const result = await moveAstroDocs({ root, from: "old.md", to: "new.md", dryRun: true });

    expect(await readFile(path.join(root, "old.md"), "utf8")).toBe("# Old\n");
    expect(readFile(path.join(root, "new.md"), "utf8")).rejects.toThrow("ENOENT");
    expect(await readFile(path.join(root, "links.md"), "utf8")).toBe("[old](/old/)\n");
    expect(result).toMatchObject({ dryRun: true, filesUpdated: 1, linksUpdated: 1 });
  });

  it("rejects destinations outside the content root and existing destinations", async () => {
    const root = await fixture({ "old.md": "# Old\n", "taken.md": "# Taken\n" });

    expect(moveAstroDocs({ root, from: "old.md", to: "../escaped.md" })).rejects.toThrow(
      "inside the content root",
    );
    expect(moveAstroDocs({ root, from: "old.md", to: "taken.md" })).rejects.toThrow(
      "Destination already exists",
    );
  });

  it("reports the located links alongside the counts", async () => {
    const root = await fixture({ "old.md": "# Old\n", "links.md": "intro\n\n[old](/old)\n" });

    const result = await moveAstroDocs({ root, from: "old.md", to: "new.md" });

    expect(result.changes).toHaveLength(1);
    expect(result.changes[0]).toMatchObject({ line: 3, url: "/old", value: "/new" });
  });
});
