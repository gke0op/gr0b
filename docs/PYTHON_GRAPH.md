# gr0b-code: the Python graph

`gr0b-code index` sends `.py` files through `src/py_graph.zig`. Other languages keep the line-based
extractor in `src/gr0b_code.zig`.

## What gets indexed

**Symbols.** IDs are `<rel_path>::<qualified name>`:

| kind | example |
|---|---|
| `module` | `json/decoder.py::<module>` (module-level code is the caller for top-level calls) |
| `class` | `json/decoder.py::JSONDecoder` |
| `method` | `json/decoder.py::JSONDecoder.decode` |
| `fn` | `json/encoder.py::_make_iterencode._iterencode` (nested functions keep their path) |
| `test` | any function or method named `test*` |

Lookups accept any unambiguous form: `decode`, `JSONDecoder.decode`,
`decoder.py::JSONDecoder.decode`, `json.decoder.JSONDecoder.decode`.

**Edges.**

| relation | meaning |
|---|---|
| `calls` | the caller can run the callee: a call, a constructor (`Foo()` also links `__new__`/`__init__`), an instance call (`obj()` links `__call__`), a `@property` read |
| `references` | the caller names the callee without calling it: callbacks, classes used as values, decorators |
| `inherits` | class → base class |
| `imports` | file → file (other languages) |

**Confidence of a `calls` edge.**

| confidence | how it was resolved |
|---|---|
| `same-file` | name bound in the same file (nested defs, module defs, `self.method` in the same class) |
| `imported` | through an import, possibly re-exported via a package `__init__.py` or a star import |
| `typed` | through a type: `x = Foo()`, `x: Foo`, a parameter annotation, `self.x = Foo()`, a class attribute, an alias, a return type (`-> Foo`, `return Foo(...)`, `return self`), or a parameter type inferred from the arguments at resolved call sites |
| `override` | dynamic dispatch: `self.m()` / typed `x.m()` may run an override of `m` in a subclass of the receiver's class (only when ≤ 8 subclasses override it; never when the receiver was built by a constructor, since its class is exact) |
| `unique-name` | fallback: a bare name nobody binds, defined exactly once in the repo (never a builtin, never another directory's test file) |
| `unique-method` | fallback: `obj.m()` on an untyped receiver, where `m` is defined exactly once in the repo and is not a common builtin-type method |
| `hierarchy` | fallback: `obj.m()` (or a property read `obj.p`) on an untyped receiver, where every definition of `m` lives under one root class: the root's method, plus up to 8 overrides as `override` edges |

## `locate`: issue text → shortlist, in one call

```
gr0b-code locate "<issue text>" | --issue-file issue.txt [--top 10] [--code] [--include-tests] [--repo <dir>]
```

Built so a small model has less to do: it gets one ranked answer instead of searching step by step.

1. **Cues from the text:**
   - traceback frames (`File "…", line N, in f`, re-anchored on the printed source line so they
     survive version drift; decorator plumbing frames count for less)
   - `.py` paths and dotted names
   - code-like identifiers (snake_case, CamelCase, `name(`, `` `ticks` ``)
   - plain words
2. **Seeds, strongest first:**
   - the innermost function at each traceback frame
   - exact qualified names
   - rare identifiers (weight divided by how many symbols share the name)
   - files named in the issue
   - BM25 over names, signatures and docstrings
3. **Personalised PageRank** from the seeds over strong edges only, so code near several cues rises.
   Classes keep half their score, because fixes land in functions.
4. **Output:** top files, then the top symbols with qualified ID, location, signature, and why each
   one ranks (`in traceback`, `named in issue`, `text match`, `next to <id>`). `--code` prints the
   first 40 lines of the top 3.
5. **Callee lines:** under each listed symbol, up to 3 of its callees (`calls:`), or of its
   methods for a class (`methods:`), that match a cue themselves and aren't already listed.
   Same-file ids are shortened to `::qual`. Issues often name the entry point while the fix sits
   one call down. No fixed ranking rule can tell those cases from ones where the named function
   is the fix (measured: every structural bonus traded one for the other). So `locate` shows the
   step down and leaves the choice to the reader.

Tuning knobs (env, for measurement runs): `GR0B_LOCATE_CALLEES_OF` (how many listed symbols get a
callee line, default 10), `GR0B_LOCATE_CALLEES_K` (default 3), `GR0B_LOCATE_CALLEES_ANY=1` (allow
callees with no cue of their own), and `GR0B_LOCATE_DUMP=<path>`, which writes one JSON line per
candidate with its raw signals, for offline reranking studies.

Inspired by LocAgent's layered entity search, RepoGraph's ego-graphs, Aider's PageRank repo map and
Agentless's fixed pipeline. Measured on 407 unseen SWE-bench Verified issues: the target file lands
in the top 5 for 82% of issues and a fixed function lands in the top 10 for 59%. The callee lines
raise "gold function anywhere in the output" from 59% to 64% for 136 more characters. The graph
step does not move the ranking itself (no-graph is within 0.5 points).

## How resolution works

1. **Tokenizer:** strings (all prefixes, triple quotes), comments, numbers, operators. Logical lines
   end at newlines outside brackets and at `;`.
2. **Parser:** one pass over logical lines with an indentation stack of `def`/`class` scopes. It
   records:
   - definitions (signature, docstring, bases, `@property`)
   - import bindings
   - function locals (params, assignment and loop targets, `as`, `:=`)
   - module globals
   - type hints, aliases, attribute types
   - every name chain used: `a.b.c`, with `()` for call results and `super()`
3. **Resolver:**
   - **Modules:** each file's module name follows Python's rule (walk up while the directory has an
     `__init__.py`). The full-path name is a fallback.
   - **Bare names:** the enclosing function scopes (class bodies are skipped, as in Python), then
     module defs, typed module globals, import bindings, star imports.
   - **Attributes:** walk modules, packages, and classes in C3 method resolution order (Python's
     MRO). In each class, look at methods first, then attribute assignments. A class-body
     assignment shadows the bases even when its value can't be resolved. An attribute bound to a
     property holds the property's value, not the getter.
   - **Return types:** come from `-> T` (also string annotations), `return Foo(...)` and
     `return self`. They type call results (`make().run()`, `x = make(); x.run()`).
   - **Parameter types:** inferred from arguments, in two rounds. A parameter with no annotation
     gets a class when every resolved call site that passes a typed instance agrees on that class.
   - **Memoised:** module attributes, class members and override sets.

## Measured quality

Measured against runtime call traces (each traced pair is a call that actually executed during test
suites).

| held-out sets (never used for tuning) | old | now: all edges | now: strong edges only |
|---|---|---|---|
| stdlib, 12 suites: recall (excl. implicit dunders) | 57.8% (62.9%) | 66.1% (74.1%) | 60.9% (68.2%) |
| stdlib: static edges never observed | 27.8% | 10.6% | 10.1% |
| sympy, 6 test modules: recall (excl. implicit dunders) | 20.2% (29.6%) | 39.0% (59.3%) | 34.1% (51.8%) |
| sympy: static edges never observed | 43.5% | 32.8% | 23.3% |

"Never observed" is an upper bound on false edges: tests don't run every call site. Weak edges
(`unique-*`, `hierarchy`, `override`) are mostly guesses about dynamic dispatch. That is why
`blast` and `path` prefer strong edges by default.

Speed (release build): sympy, pandas and transformers (1.4k–2.2k files, up to 360k call sites)
each index in about 3–4 s with 300–560 MB peak memory.

**Strong and weak edges in the tools.**
- `blast` follows only strong edges unless `--weak` is given, and reports how many callers weak
  edges would add.
- `path` tries, in order: strong edges along call direction, any edges along call direction,
  strong edges ignoring direction, any edges ignoring direction. It names the pass that found the
  chain.
- `explain` lists strong edges first.

## Not handled

- **Dynamic dispatch:** `getattr`, registries, callables in containers, `functools.partial`.
- **Factories:** closures returned by factories; return-type inference.
- **Namespace packages** without `__init__.py`: only the full-path fallback.
- **Implicit dunder calls** (`str(x)`, `x[k]`, `a == b`).
- **Parameter-type inference** only sees resolved calls. Disagreeing call sites leave the
  parameter untyped. Non-call uses of an inferred-type parameter (e.g. a property read on it)
  are not recorded.
