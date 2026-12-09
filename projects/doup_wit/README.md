# doup_wit

The [WIT](https://component-model.bytecodealliance.org/design/wit.html) contract between doup (the host) and its WASM
plugins (the guests), ported from
[brad-jones/doup](https://github.com/brad-jones/doup/tree/master/projects/plugins/wit).

[plugin.wit](./plugin.wit) defines the `doup:plugin` package:

- `types` - types shared by every world, eg: `guest-error`.
- `host-api` - functions the host provides to every plugin, eg: running a container.
- `shared` - a host only world, used to generate the host bindings shared by every plugin.
- `platform` - the world implemented by repository platform plugins (eg: GitHub), which manage pull requests.
- `ecosystem` - the world implemented by package ecosystem plugins (eg: cargo), which discover & update dependencies.

The package is versioned with doup, so a plugin built against a given version of the contract is compatible with the
same version of the doup CLI.

## Building

```bash
task build:wit
```

Uses [wkg](https://github.com/bytecodealliance/wasm-pkg-tools) to package the contract into `zig-out/doup-plugin.wasm`.
Registries are configured by [wasm-pkg.toml](../../wasm-pkg.toml) at the root of the repo.
