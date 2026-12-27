import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const project = path.resolve(here, "..");
const output = path.join(project, "dist", "winshot-capture");

fs.rmSync(output, { recursive: true, force: true });
fs.mkdirSync(output, { recursive: true });

fs.copyFileSync(path.join(project, "..", "LICENSE"), path.join(output, "LICENSE"));
for (const name of ["manifest.json", "THIRD_PARTY_NOTICES.md"]) {
  fs.copyFileSync(path.join(project, name), path.join(output, name));
}
fs.cpSync(path.join(project, "src"), path.join(output, "src"), { recursive: true });
fs.cpSync(path.join(project, "icons"), path.join(output, "icons"), { recursive: true });

const manifest = JSON.parse(fs.readFileSync(path.join(output, "manifest.json"), "utf8"));
if (manifest.manifest_version !== 3 || !manifest.background?.service_worker) {
  throw new Error("Packaged extension is not a valid MV3 service-worker package.");
}
if (!manifest.options_ui?.page || !fs.existsSync(path.join(output, manifest.options_ui.page))) {
  throw new Error("Packaged extension is missing its declared options_ui page.");
}
for (const iconPath of Object.values(manifest.icons || {})) {
  if (!fs.existsSync(path.join(output, iconPath))) {
    throw new Error(`Packaged extension is missing declared icon: ${iconPath}`);
  }
}
for (const forbidden of ["docs", "README.md"]) {
  if (fs.existsSync(path.join(output, forbidden))) {
    throw new Error(`Packaged extension must not ship development file: ${forbidden}`);
  }
}
console.log(`Built ${manifest.name} ${manifest.version} at ${output}`);
