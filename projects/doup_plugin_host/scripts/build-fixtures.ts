#!/usr/bin/env bun
import { $ } from "bun";
import { Crust } from "@crustjs/core";
import { help, schema } from "@crustjs/extensions";
import { basename, join } from "node:path";

const fixturesDir = join(import.meta.dir, "../tests/fixtures");
const witDir = join(import.meta.dir, "../../doup_wit");

// The world a fixture implements comes from its name: `platform*.wat`, `ecosystem*.wat`, anything else is a core module.
function worldOf(name: string): string | null {
  if (name.startsWith("platform")) return "platform";
  if (name.startsWith("ecosystem")) return "ecosystem";
  return null;
}

// Builds every `tests/fixtures/*.wat` into its `.wasm`, with wasm-tools: a component of the doup:plugin world its name
// says (the WIT is projects/doup_wit/plugin.wit), else a core module.
export async function buildFixtures() {
  const wasmTools = Bun.which("wasm-tools");
  if (!wasmTools) {
    throw new Error(
      "wasm-tools is not on PATH, run this through pixi (eg: `pixi run -- task build:plugin-host:fixtures`)",
    );
  }
  for await (const file of new Bun.Glob("*.wat").scan(fixturesDir)) {
    const wat = join(fixturesDir, file);
    const wasm = wat.replace(/\.wat$/, ".wasm");
    const world = worldOf(basename(file));
    if (world) {
      // The core module, with the world embedded, then lifted into a component.
      const embedded = `${wasm}.embedded`;
      await $`${wasmTools} component embed ${witDir} --world ${world} ${wat} -o ${embedded}`;
      await $`${wasmTools} component new ${embedded} -o ${wasm}`;
      await $`rm ${embedded}`;
    } else {
      await $`${wasmTools} parse ${wat} -o ${wasm}`;
    }
    console.log(`built ${basename(wasm)}`);
  }
}

if (import.meta.main) {
  await new Crust(import.meta.file, { description: "Builds the plugin host's WASM test fixtures from their WAT." })
    .extend(help(), schema())
    .action(async () => {
      await buildFixtures();
    })
    .execute();
}
