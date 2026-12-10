;; A platform plugin whose `configure` accepts `{}` & rejects anything else with an `invalid-config` guest error (the
;; config as its only cause). Its async exports are never called by the tests, so they only return.
(module
  (memory (export "memory") 1)
  (global $next (mut i32) (i32.const 1024))
  (data (i32.const 16) "bad config")

  ;; A bump allocator, it never frees.
  (func $cabi_realloc (export "cabi_realloc") (param $old i32) (param $old_size i32) (param $align i32) (param $size i32) (result i32)
    (local $ret i32)
    global.get $next
    local.get $align
    i32.const 1
    i32.sub
    i32.add
    local.get $align
    i32.const 1
    i32.sub
    i32.const -1
    i32.xor
    i32.and
    local.tee $ret
    local.get $size
    i32.add
    global.set $next
    local.get $ret)

  ;; configure: func(config: string) -> result<_, guest-error>, the result in a return area:
  ;; [0] the discriminant, [4] kind, [8..16] message, [16..24] causes.
  (func (export "configure") (param $ptr i32) (param $len i32) (result i32)
    (local $ret i32) (local $causes i32)
    (local.set $ret (call $cabi_realloc (i32.const 0) (i32.const 0) (i32.const 4) (i32.const 24)))
    ;; Is the config `{}`?
    (if (i32.and
          (i32.eq (local.get $len) (i32.const 2))
          (i32.and
            (i32.eq (i32.load8_u (local.get $ptr)) (i32.const 123))
            (i32.eq (i32.load8_u offset=1 (local.get $ptr)) (i32.const 125))))
      (then
        (i32.store8 (local.get $ret) (i32.const 0))
        (return (local.get $ret))))
    (i32.store8 (local.get $ret) (i32.const 1))
    ;; kind: invalid-config
    (i32.store8 offset=4 (local.get $ret) (i32.const 0))
    (i32.store offset=8 (local.get $ret) (i32.const 16))
    (i32.store offset=12 (local.get $ret) (i32.const 10))
    ;; causes: [config]
    (local.set $causes (call $cabi_realloc (i32.const 0) (i32.const 0) (i32.const 4) (i32.const 8)))
    (i32.store (local.get $causes) (local.get $ptr))
    (i32.store offset=4 (local.get $causes) (local.get $len))
    (i32.store offset=16 (local.get $ret) (local.get $causes))
    (i32.store offset=20 (local.get $ret) (i32.const 1))
    (local.get $ret))

  (func (export "[async-lift]create-pr") (param i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32) (result i32) i32.const 0)
  (func (export "[callback][async-lift]create-pr") (param i32 i32 i32) (result i32) i32.const 0)
  (func (export "[async-lift]update-pr") (param i64 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32) (result i32) i32.const 0)
  (func (export "[callback][async-lift]update-pr") (param i32 i32 i32) (result i32) i32.const 0)
  (func (export "[async-lift]close-pr") (param i64 i32 i32 i32) (result i32) i32.const 0)
  (func (export "[callback][async-lift]close-pr") (param i32 i32 i32) (result i32) i32.const 0)
  (func (export "[async-lift]list-open-prs") (param i32 i32) (result i32) i32.const 0)
  (func (export "[callback][async-lift]list-open-prs") (param i32 i32 i32) (result i32) i32.const 0)
  (func (export "[async-lift]list-closed-prs") (param i32 i32) (result i32) i32.const 0)
  (func (export "[callback][async-lift]list-closed-prs") (param i32 i32 i32) (result i32) i32.const 0)
  (func (export "[async-lift]inspect-branches") (param i32 i32) (result i32) i32.const 0)
  (func (export "[callback][async-lift]inspect-branches") (param i32 i32 i32) (result i32) i32.const 0)
)
