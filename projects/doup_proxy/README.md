# doup_proxy

doup's network proxy, through which every request a plugin makes, & every container it runs, goes. It is a port of the
Rust [`doup-proxy`](https://github.com/brad-jones/doup/tree/master/projects/proxy) crate.

**So far only what [doup_config](../doup_config/README.md) needs has been ported**: the network `rules` & the `spec`
types shared with the config. The proxy itself (sessions, secret swapping, OIDC, the cache, the sidecar) is still to
come.

| File            | Is                                                                                                    |
| --------------- | ----------------------------------------------------------------------------------------------------- |
| `src/root.zig`  | The public surface: `rules`, `spec` & `placeholder_prefix` (`doup_`).                                 |
| `src/rules.zig` | `Rule`: parsing & matching the entries of an allow or deny list, & `isNonPublicIp`.                   |
| `src/spec.zig`  | `OidcCredential`, `SecretSource`, `SessionSecret`, `CacheOptions`, with their JSON (de)serialization. |

## Rules

`network.allow`, `network.deny` & a secret's `hosts` are lists of rules, see `rules.Rule`:

| Rule                     | Matches                                                  |
| ------------------------ | -------------------------------------------------------- |
| `example.com`            | exactly that host                                        |
| `*.example.com`          | any subdomain of example.com, but not example.com itself |
| `1.2.3.4`, `::1`         | exactly that IP address                                  |
| `10.0.0.0/8`, `fd00::/8` | any IP address in that range                             |
| `example.com:8443`       | a host or IP address, on that port only                  |
| `[::1]:8080`             | an IPv6 address, on that port only                       |

```zig
var reason: []const u8 = "";
const rule = doup_proxy.rules.Rule.parse(entry, &reason) catch |err| {
    std.log.err("{s}: {s}", .{ entry, reason }); // eg: "a b: is not a host, IP address or CIDR range"
    return err;
};
const allowed = rule.matches(.{ .host = "api.example.com", .port = 443 });
```

`deny` always wins. An empty `allow` allows every destination, a non-empty one only those it matches. The bot config's
`network.allow` (`bot_allow`) works the same way but is a ceiling on top of a plugin's `allow`: when it isn't empty a
destination must match both, so a repo's config can't widen it. Addresses that are not on the internet (loopback,
private, link-local like cloud metadata, reserved, ..., see `isNonPublicIp`) are refused even when allowed, unless an
IP/CIDR rule or a host rule without a wildcard (in either list) explicitly allows them.

A `Rule` borrows the text it was parsed from. Hosts are compared ignoring case & IPv4-mapped IPv6 addresses
(`::ffff:10.0.0.1`) as the IPv4 address they map.

## Testing

```sh
task test:unit
```
