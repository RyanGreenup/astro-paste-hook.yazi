import { afterEach, describe, expect, it } from "bun:test";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import path from "node:path";
import { findAstroDocReferrers } from "../src/links";

const roots: string[] = [];

async function fixture(files: Record<string, string>): Promise<string> {
  const root = await mkdtemp(path.join(tmpdir(), "astro-links-refs-"));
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

describe("findAstroDocReferrers", () => {
  afterEach(async () => {
    await Promise.all(roots.splice(0).map((root) => rm(root, { recursive: true, force: true })));
  });

  it("finds all four link forms with their line numbers", async () => {
    const root = await fixture({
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

    const result = await findAstroDocReferrers({ root, targets: ["/guides/old"] });

    expect(result.referrers).toHaveLength(4);
    expect(result.referrers.map((ref) => ref.line)).toEqual([5, 7, 9, 11]);
    // Referrer mode reports the URL untouched.
    for (const ref of result.referrers) {
      expect(ref.value).toBe(ref.url);
    }
  });

  it("never modifies the files it scans", async () => {
    const contents = "[old](/old)\n";
    const root = await fixture({ "links.md": contents });

    await findAstroDocReferrers({ root, targets: ["/old"] });

    expect(await readFile(path.join(root, "links.md"), "utf8")).toBe(contents);
  });

  it("ignores code, images, external URLs, and dynamic attributes", async () => {
    const root = await fixture({
      "links.mdx": `[fragment](#old) [external](https://example.com/old) ![image](/old/image.png)

<LinkCard href={dynamicLink} />

\`[inline code](/old/)\`

\`\`\`md
[fenced](/old/)
\`\`\`
`,
    });

    const result = await findAstroDocReferrers({ root, targets: ["/old"] });

    expect(result.referrers).toHaveLength(0);
  });

  it("reports descendants of a directory target", async () => {
    const root = await fixture({
      "old/index.md": "# old\n",
      "links.md": "[dir](/old) [child](/old/child) [similar](/older)\n",
    });

    const result = await findAstroDocReferrers({ root, targets: ["old"] });

    expect(result.referrers.map((ref) => ref.url)).toEqual(["/old", "/old/child"]);
  });

  it("probes both exact and prefix for a target that no longer exists", async () => {
    // A deleted page leaves nothing to stat, so the read-only report over-reports.
    const root = await fixture({ "links.md": "[a](/gone) [child](/gone/child)\n" });

    const result = await findAstroDocReferrers({ root, targets: ["/gone"] });

    expect(result.referrers.map((ref) => ref.url)).toEqual(["/gone", "/gone/child"]);
  });

  // Regression: absolute paths were classified as routes, so the delete/trash
  // path reported nothing. The plugin only ever passes absolute paths.
  it("accepts an absolute path to a file that has already been removed", async () => {
    const root = await fixture({ "links.md": "[gone](/start/gone)\n" });

    const result = await findAstroDocReferrers({
      root,
      targets: [path.join(root, "start/gone.md")],
    });

    expect(result.routes).toEqual(["/start/gone"]);
    expect(result.referrers).toHaveLength(1);
  });

  it("accepts a path relative to the content root as well as a route", async () => {
    const root = await fixture({ "guides/old.md": "# old\n", "links.md": "[old](/guides/old)\n" });

    const byPath = await findAstroDocReferrers({ root, targets: ["guides/old.md"] });
    const byRoute = await findAstroDocReferrers({ root, targets: ["/guides/old"] });

    expect(byPath.referrers).toHaveLength(1);
    expect(byRoute.referrers).toHaveLength(1);
  });
});
