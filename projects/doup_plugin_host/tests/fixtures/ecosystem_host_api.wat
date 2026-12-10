;; An ecosystem plugin that imports `doup:plugin/host-api`, which zwasm has no way for an embedder to provide yet. Its
;; `configure` calls `host-version` (so the import is used) & accepts any config. Its async exports only return.
(module
  (import "doup:plugin/host-api@0.1.0" "host-version" (func $host_version (param i32)))
  (memory (export "memory") 1)
  (global $next (mut i32) (i32.const 1024))

  (func $cabi_realloc (export "cabi_realloc") (param i32 i32 i32 i32) (result i32)
    (local $ret i32)
    (local.set $ret (global.get $next))
    (global.set $next (i32.add (global.get $next) (local.get 3)))
    (local.get $ret))

  (func (export "configure") (param i32 i32) (result i32)
    (call $host_version (i32.const 64))
    (i32.store8 (i32.const 128) (i32.const 0))
    (i32.const 128))

  (func (export "[async-lift]discover-deps") (result i32) i32.const 0)
  (func (export "[callback][async-lift]discover-deps") (param i32 i32 i32) (result i32) i32.const 0)
  (func (export "[async-lift]lookup-versions") (param i32 i32 i32 i32 i32 i32 i32 i32 i32) (result i32) i32.const 0)
  (func (export "[callback][async-lift]lookup-versions") (param i32 i32 i32) (result i32) i32.const 0)
  (func (export "[async-lift]fetch-release-notes") (param i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32) (result i32) i32.const 0)
  (func (export "[callback][async-lift]fetch-release-notes") (param i32 i32 i32) (result i32) i32.const 0)
  (func (export "[async-lift]apply-updates") (param i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32) (result i32) i32.const 0)
  (func (export "[callback][async-lift]apply-updates") (param i32 i32 i32) (result i32) i32.const 0)
)
