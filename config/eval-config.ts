import { pathToFileURL } from "node:url";

const targetPath = process.argv[2];
if (!targetPath) {
  console.error("Usage: bun eval-config.ts <path-to-config.ts>");
  process.exit(1);
}

const mod = await import(pathToFileURL(targetPath).href);
const resolved = mod.default ?? mod;
process.stdout.write(JSON.stringify(resolved));
