# Opt-in native host contract

Use an existing LegionIO development bundle that resolves this Growth checkout
and compatible Codegen/Eval companions. No dependency or Gemfile is added by this
check. The supplied host may be a local working tree; execution records its real
loaded source hashes and does not claim its Git HEAD describes uncommitted code.

From that host checkout:

```sh
LEGION_NATIVE_HOST="$PWD" bundle exec ruby /path/to/lex-mind-growth/spec/support/native_growth/run.rb
```

This launches the stock `legionio start` executable in the full process role,
with a private temporary HOME, settings, SQLite, cache, logs and loopback port.
Only transport uses the supported Lite mode. It leaves the user's daemon, data,
credentials and settings alone. Only the test-owned process is signalled at exit.

The intentionally incomplete public mechanics fixture is actually executed by
the scheduled Growth actor, normal Runner, native behavioral evaluator and its
trusted RSpec child. Three checks produce one genuine failure and two passing
requirements. A second scheduled tick must reuse the immutable evaluation without
rerunning the child. Missing native dependencies, unavailable actor/evaluator,
pending/zero checks, wrong source, a model call, or a changed replay fails the
command; there are no skip or fabricated-approval paths.

This is an engine/custody regression check, not a repair-performance, approval,
adoption, C comparison, or autonomous-growth demonstration. The standard Growth
RSpec suite only checks the pure evidence guards; it does not require a local
daemon, model, private checkpoint, workstation path or credentials. A successful
host check prints actual IDs, digests, counts and PIDs and removes its disposable
workspace. On failure, its error identifies the private workspace for inspection.
