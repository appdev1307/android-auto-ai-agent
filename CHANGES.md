# Changes — PoC hardening pass

Fixes applied to make the agent (a) not crash mid-demo and (b) actually
demonstrate the customer/OEM-first retrieval it was built around.

## P0 — correctness / demo-blockers

1. **chunker.py `chunk_file`** — overlap was never applied
   (`start = max(end - overlap, end)` always returned `end`). Now steps back
   by `overlap` with guaranteed forward progress. `chunk_overlap` config now
   has effect. *Verified: consecutive chunks share the overlap tail.*

2. **nodes.py `agent_reason` / `finalize`** — removed the hand-sliced
   `[-12:]` / `[-16:]` message windows and the per-turn task reconstruction.
   The task is now framed **once** (main.py `_framed_task`) and the graph
   carries the conversation intact. This eliminates the orphan-tool-call 400
   (`'tool' message must follow a message with 'tool_calls'`) that triggered
   once the ReAct loop grew past ~12 messages — i.e. exactly on the complex
   bugs worth demoing.

3. **nodes.py `finalize`** — `needs_human_review` no longer depends on the
   model self-reporting an exact string. Review is **forced** whenever the
   answer touches VHAL / VSS / AIDL / SELinux / power / `hardware/interfaces`.
   Also handles markdown (`**false**`, backticks).

4. **main.py `run`** — `GraphRecursionError` is caught (was uncaught → crash).
   Added `agent.max_tool_iters` (config, default 8) so `should_continue`
   routes to `finalize` before the recursion limit is ever hit.

## P1 — ranking (the core PoC value)

5. **hybrid.py `retrieve` / `_normalize_base` / `_cross_encoder_rerank`** —
   the cross-encoder used raw logits (~[-11,+11]) blended against RRF+prior
   (~0.13), so the customer prior was ~0.5% of the final score = wiped.
   Now: RRF → min-max to [0,1] → priors added on that scale → CE squashed
   with sigmoid to [0,1] → `ce_blend` mixes two comparable [0,1] terms.
   *Verified: customer prior moves ranking (~4% of final, gap 0.22 in the
   worst-case A/B sim) instead of 0.5%.*

6. **hybrid.py** — dense similarity clamped to [0,1] (cosine distance can
   exceed 1). Unified layer tagging: removed the divergent `_layer` and use
   one canonical `guess_layer` (chunker.py) across index + all channels.

7. **hybrid.py `find_aidl` / `lookup_vss`** — now actually filter to their
   layer (`.aidl` / vss+yaml) with graceful fallback, instead of returning
   whatever `retrieve` gave.

## PoC trust / ops

8. **tools_def.py `hybrid_search`** — output now shows the ranking breakdown
   (`score`, `prior=+`, `ce=`) so you can *show* stakeholders why a `vendor/`
   file ranked first — the visible proof that customer-first is working.

9. **nodes.py** — retriever is cached per `aosp_root` (`_RETRIEVER_CACHE`)
   instead of rebuilt every graph run. No more reloading embedder +
   cross-encoder + re-fitting BM25 on each bug — keeps interactive mode warm.

10. **nodes.py `finalize`** — candidate file paths the model emits are
    verified against the tree; nonexistent ones get flagged
    (`⚠ Unverified paths`). Populates the previously-dead
    `state["candidate_files"]`.

11. **hybrid.py `read_file`** — confined to `aosp_root` (the LLM controls the
    path; `/etc/passwd` etc. is refused).

12. **requirements.txt** — dropped unused deps (typer, aiofiles, loguru).
    *(Historical note: tree-sitter was still commented here; enabled later in Updates 12–14.)*

## Later superseded / still open

The following were listed as out of scope in the first pass; status as of Update 29:

- ~~Real tree-sitter AST chunking~~ → **done** (Updates 12–14: Java/Kotlin/C++ AST + parse oracle).
- ~~`git apply --check`~~ → replaced by in-memory apply + tree-sitter parse (Updates 7–8, 14).
- Structured machine-readable `patches[]` / `unit_tests[]` extraction → still open (finalize emits prose/sections).
- Labeled eval harness exists (`eval/`); open-source gold labels can now be mined from AOSP
  fix commits (`eval/mine_labels.py`, Update 29). Gold labels from **real OEM bugs** are still on the user.
- Requirement → code workflow nodes exist in `agent/nodes.py` but are **not wired** into
  `agent/graph.py` / `AgentState` yet.
- Repoint `index_roots` / scopes at the real OEM tree before production indexing.

---

# Update 2 — HIDL filter + multi-tenant knowledge (option B)

## HIDL filter in RAG (mục 4)
- `chunker.py` — added `is_hidl()` + `HIDL_PATH_MARKERS`. HIDL excluded at
  **index time** by PATH (not content/filename — those false-positive on shared
  identifiers). Extra safe signals for vendor trees: `.hal` ext + `hidl_interface`
  in `Android.bp`. Verified: catches `/vehicle/2.0/*.hal`, does NOT drop `*.aidl`.
- `guess_layer()` tags HIDL as `layer="hidl_legacy"`.
- `hybrid.py:_apply_code_priors` — *(historical)* originally applied
  `prior_hidl_penalty` (0.30) unless the query was about HIDL/migration.
  **Superseded by Update 26** (Stage 2 hard drop; config key removed).

## Multi-tenant knowledge store — option B, physical isolation (mục 5 + 6)
New module `retrieval/store.py` — 5 design patterns, each killing one risk:
- **Repository** `VectorStore` (Protocol) — retriever depends on interface, not chromadb.
- **Adapter** `ChromaVectorStore` — all chroma code in one class + embed-model guard.
- **Factory** `StoreProvider` — the ONE place tenant→path resolves (audit here) + path-escape guard.
- **Composite** `CompositeStore` — base ⊕ customer behind one interface; retriever is
  tenant-blind → cannot query another customer. Guard: at most ONE customer layer.
- **Facade** `KnowledgeSession` — tenant pinned at open().

Isolation is **by construction**: a session's composite only holds [base, <one customer>];
other customers aren't in the object graph. Provable at audit, not "trust the filter".

Disk layout:
    <stores_root>/_base/<ver>/{chroma, bm25_corpus.pkl, manifest.json}
    <stores_root>/<customer>/<project>/<ver>/{...}

Wiring:
- `hybrid.py:HybridRetriever` — now takes `tenant`/`store`; builds base∪customer via
  `StoreProvider` when tenant+`stores_root` set, else wraps the legacy flat index
  (`_LegacyChromaStore`) → **backward compatible**. Channels route through the store.
  Added `prior_customer_store` boost for hits from the customer store.
- `indexer.py` — tenant-aware: `--base` or `--customer/--project/--aosp-version`,
  writes `manifest.json` (embed_model + git_sha) for the guard + incremental re-index.
- `main.py` — `--customer/--project/--aosp-version` (explicit, never auto-picked).
- `state.py`/`nodes.py` — `tenant` in state; retriever cache keyed by root+tenant.
- `config.yaml` — `stores_root`, `default_tenant`, `prior_customer_store`
  (and originally `prior_hidl_penalty`, **removed in Update 26**).

Guards verified (unit-tested): frozen Tenant, refuse 2 customer layers, refuse path escape,
embed-model mismatch raises.

## NOT applied (belongs to the OTHER repo, not this PoC)
- VSS `flatten_vss` children-unwrap fix — that bug lives in `code-codegen-aosp-llm-based`,
  not in this localization agent. See design doc mục 3.

---

# Update 3 — Aggressive index filter + incremental re-index

## Aggressive AOSP filter (chunker.py: should_index)
Full AOSP ~500GB / ~1M files but >90% is not worth vectorizing. One decisive
filter (cheapest checks first, file I/O last):
- EXCLUDE_DIR_SEGMENTS: out, prebuilts, external, test(s), cts/vts/gts, docs,
  samples, third_party, toolchain, generated, build, .git/.repo, ...
- EXCLUDE_PATH_SUBSTR: /generated/, /aidl_api/ (frozen dupes), mockito/gtest, .pb.
- EXCLUDE_NAME_SUFFIX: *test.java, *_pb2.py, .pb.h/.pb.cc, ...
- MAX_INDEX_FILE_BYTES = 400KB (skip generated tables / minified blobs)
- plus existing HIDL + CODE_EXTS gates
Effect: a ~500GB tree collapses to a few GB of real source → 1 GPU indexes in
hours, no Spark needed. Verified on synthetic tree (source kept, every noise
category dropped).

## Incremental re-index by git SHA (indexer.py)
`--incremental`: instead of rebuilding, diff the tree's current HEAD against the
SHA recorded in manifest.json and touch only what changed.
- `_git_changed(root, old, new)` → (changed_or_added, deleted) via `git diff --name-status`.
- Deletes old chunks of touched files from BOTH Chroma (delete where path=…) and
  the BM25 corpus pickle, then re-chunks + upserts changed files, appends BM25.
- Re-applies `should_index` to changed files (a file may have become excluded).
- Falls back to full rebuild if git can't answer (shallow clone missing old SHA)
  or on --reset. Verified: A(modified)+C(added) re-indexed, B(deleted) removed;
  missing-SHA → None → full rebuild.

Usage:
    # first time (full)
    python -m retrieval.indexer --aosp-root /aosp --base
    # after `repo sync` / git pull — only changed files:
    python -m retrieval.indexer --aosp-root /aosp --base --incremental

Cuts day-to-day re-index from ~1M files to the few thousand that actually changed.

---

# Update 4 — Two-tier filter + OEM-patch capture (fix: filter dropped OEM patches)

Problem: the aggressive base filter dropped OEM patches that live in test/,
external/, generated/ — and any OEM edit straight into frameworks/base can't be
caught by directory-name rules at all.

## Two-tier should_index(path, mode)
- `mode="base"` (AOSP upstream): aggressive filter, unchanged.
- `mode="customer"` (customer overlay): permissive — keeps test/external/generated,
  drops only hard junk (out/, .git, node_modules, binaries, oversized, HIDL).
- `indexer.py` picks mode automatically: `--customer` → customer, `--base` → base.
- `iter_files(..., mode=...)` threads it through.
Verified: customer files in tests/external/generated → dropped by base, KEPT by customer;
build junk + HIDL → dropped by both.

(Note: an earlier `--since-upstream` flag was also added here, then removed in
Update 5 — it blurred the tool/fetch boundary. `--customer` mode already keeps
these files. See Update 5.)

---

# Update 5 — Clarify boundary: the tool never fetches source

Removed `--since-upstream` (and its `oem_patched_files` helper). It assumed an
upstream ref / git history to diff against, which blurred the boundary: source
fetching is entirely the user's job. You clone/sync/export any tree (fresh AOSP
or a customer tree) however your workflow does it and point `--aosp-root` at it;
the indexer only reads + indexes, the agent only uses the store. No network,
no remotes.

Kept: `--base` / `--customer` tier filter and `--incremental` (a pure LOCAL
`git diff` between two SHAs already in the tree you provided — not a fetch).
README + indexer docstring updated to state the boundary explicitly.

---

# Update 6 — Prompt correctness (not complexity)

Prompt is intentionally simple — the signal lives in retrieval, not phrasing (same
ceiling the thesis hit with DSPy/MIPROv2). Fixed 4 correctness bugs, no added complexity:

- **Few-shot no longer teaches path fabrication.** `fewshot_localize.md` used `.../` in
  paths, implicitly training the model that abbreviated/invented paths are OK. Replaced
  with full real AOSP paths + an explicit "illustrative format only" disclaimer.
- **Grounding clause** in `system.md`: "You have NO prior knowledge of this tree; every
  path/symbol MUST come verbatim from a tool result; never invent/abbreviate a path."
  Directly targets the #1 localization failure (hallucinated paths).
- **Strict output contract**: ranked files as `N. <full/path> [layer]`, one per line, so
  finalize's path extraction + verification is reliable.
- **Honest-diff clause**: only emit a diff after read_source and only if it would apply
  cleanly; otherwise describe the change in words instead of fabricating a diff. Plus an
  explicit `needs_human_review: true|false` line forced true for VHAL/VSS/AIDL/power/SELinux.

Not changed: the real levers for patch quality (full-file context + `git apply --check`
validation loop + labeled eval) are architecture, not prompt.

---

# Update 7 — Diff validation against the downloaded folder (no git)

The agent only READS the downloaded source folder and never applies patches, so git is
not needed. What's needed is confirming the model's diff actually matches the real files
— to catch fabricated diffs (invented line content / wrong version).

`validate_diffs(text, read_file)` in `nodes.py` (pure Python):
- parses each unified-diff hunk, takes its "before" side (context + removed lines),
- reads the target file from `aosp_root` and checks that block actually exists there,
- flags: missing target file, or hunk context that doesn't match the real file.

`finalize` runs it whenever the output contains a diff; on any problem it appends a
warning and forces `needs_human_review = True` (a non-applying diff must not be trusted).
Verified: a real diff passes; a fabricated hunk and a missing-file diff are both flagged.

Replaces the earlier "git apply --check" idea — same goal (catch bad diffs), but works on
a plain read-only folder with no VCS dependency.

---

# Update 8 — Full-file context for patch generation (#1)

The first finalize pass drafts a diff from ~1200-char chunks, so its context lines are
usually wrong and the diff won't apply. Added a second pass that grounds the patch in the
REAL file:

- After localization, if the draft output contains a diff and the top candidate exists,
  read that file's FULL content from `aosp_root` (bounded to one file / ~24k chars so it
  fits the 16k model context) and ask the model to output a unified diff that applies
  cleanly against it. The grounded diff is appended as `## Patch (grounded in full file)`.
- `validate_diffs` (Update 7) then runs on the grounded diff.
- **Index-only mode** (source not mounted): the full-file pass is skipped and the draft is
  flagged "not grounded — verify manually", forcing human review.

Chain now: retrieve → localize → **full-file-grounded diff** → **diff validated vs folder**
→ human review. Prompt updated: first-pass diff is explicitly a "draft".

---

# Update 9 — Labeled eval harness (#3) + README

New `eval/` module — you supply labels, it scores the agent:
- `eval/run_eval.py` — runs the agent on each labeled bug and computes recall@k, MRR,
  diff_validated_rate, and (with gold_diff_files) patch_file_hit_rate. Writes results.json.
- `eval/labels.example.jsonl` — label schema: {id, bug, logcat?, gold_files, gold_diff_files?}.
- Scoring uses suffix path-matching so short vs full paths still match; localization
  ranks parsed from the agent's `N. <path> [layer]` output.
- Labels are the user's to provide — gold_files come cheapest from real fix commits.
README gains an Evaluation section.

This is the ground truth every later improvement (prompt / model / LoRA / DSPy) is measured
against — without it, "better" is a guess.

---

# Update 10 — Diagnostic playbook + custom-hints mechanism

## Diagnostic playbook (`skills/android_automotive.md` → later `skills/10-android_automotive.md`)
Prompt told the model WHAT to output but not HOW to diagnose. Added a 5-step playbook:
symptom→layer map (logcat signatures), trace-the-data-path strategy, symptom→common-suspect
table, boundary-bug guidance (VSS↔VHAL/AIDL seams), and AOSP-vs-customer decision. Loaded
via SYSTEM like the other skills.

## Custom hints — no code edit (nodes.py load_hints + hints/)
User can add their own knowledge by dropping `*.md` into `hints/`:
- `load_hints()` globs `hints/*.md` (sorted) + optional `prompt.hint_files` from config,
  appends them to SYSTEM under an "Operator hints (custom)" header.
- `data/config.yaml` gains a `prompt:` block (`hints_dir`, `hint_files`).
- `hints/HOWTO.txt` (ignored — not .md) + `hints/example-hint.md.example` template.
Verified: `*.md` auto-load in filename order; `.txt`/`.example` ignored. Restart to apply.
README documents both.

---

# Update 11 — Related work section (README)

Documented surveyed papers: agentic RAG localization (BLAgent, Reformulate-Retrieve-
Localize, BugCerberus, RepairAgent, CoSIL, SWE-bench) and LLM+automotive/VSS/VHAL
(Automotive hallucination case study, Secure Multifaceted-RAG, ADAS event-chain codegen,
RAG for vehicle design). Stated the gap: agentic hybrid-RAG localization on full-stack
AAOS + OEM-first + per-customer IP isolation is underexplored. Natural baselines: BLAgent,
BugCerberus (localization); Secure Multifaceted-RAG (isolation design).

---

# Update 12 — AST-based chunking (tree-sitter)

Replaced the primary chunker for code files with tree-sitter AST chunking (the weakness
vs. BLAgent): cut at whole methods/functions instead of text boundaries, and prefix each
chunk with its structural path (`// File.java :: Class.method`) so both dense and BM25 see
where the code lives.

- `retrieval/chunker.py`: `_ast_chunks()` for Java + C/C++ (`method_declaration`,
  `constructor_declaration`, `function_definition`), with correct C++ name extraction
  (follows the declarator chain, ignores parameters). Large units split with overlap,
  header preserved on each piece.
- Everything else (`.aidl`, `.bp`, `.yaml`, `.json`, `.xml`) and any parse failure fall
  back to the existing regex chunker. Degrades silently if grammars aren't installed.
- `requirements.txt`: tree-sitter + tree-sitter-java + tree-sitter-cpp enabled.

Verified on real Java/C++: method-level chunks with `Class.method` headers; C++ names
correct (getValues/setValues), no parameter leakage; yaml falls back to regex.

Note: benefit is not yet quantified — needs the labeled eval (recall@k) to confirm the
gain over regex. That's the next dependency.

---

# Update 13 — AST coverage: + Kotlin, + VSS signal-tree chunking

Extended chunking to more of the full stack:
- **Kotlin** (HMI apps): tree-sitter-kotlin added; `.kt/.kts` chunk at
  function/class/object level with `File.kt :: Class.fun` headers.
- **VSS (yaml/json)**: `_vss_chunks()` parses the catalog and emits ONE chunk per leaf
  signal, keyed by the full dotted path (`Vehicle.Cabin.Seat.Row1.Position`), unwrapping
  the `children` wrapper so paths are clean (the labelling bug from the thesis). Non-VSS
  yaml/json falls back to regex.
- Java + C/C++ unchanged.

Coverage now: Java, Kotlin, C/C++ → AST; VSS yaml/json → signal-tree; `.aidl/.bp/.te/.xml`
and any failure → regex fallback. `requirements.txt`: + tree-sitter-kotlin.

Verified: Kotlin method-level chunks; VSS per-signal chunks with clean dotted paths (no
CHILDREN); Java/C++ intact.

---

# Update 14 — Syntax oracle: tree-sitter parse-check + generate→regenerate loop

C4-done-right: validate generated patches with a REAL parser, not regex/LLM guessing.

`retrieval/chunker.py`:
- `parse_ok(text, suffix)` — parses with tree-sitter, returns (valid, [errors]) by
  detecting ERROR / MISSING nodes. Unknown languages → (True,[]) (don't block; the real
  build catches the rest).
- `apply_unified_diff(original, diff)` — applies a diff in memory (no git/disk), validating
  both removed AND context lines; returns None on any context mismatch.

`agent/nodes.py`:
- `_grounded_patch_loop()` — generate a diff → apply it to the real full file in memory →
  parse-check the result → on a syntax error or apply-failure, feed the CONCRETE problem
  back and regenerate (up to `agent.patch_max_tries`, default 2). Returns the best patch +
  a note (forces human review) if it still fails after retries.
- Wired into finalize's full-file patch pass, replacing the single-shot generation.

Difference from thesis C4: the oracle is tree-sitter (a real parser) with concrete
line-level feedback, so the loop actually converges instead of regenerating blindly.
Verified: a broken diff (`int y = ;`) is caught by parse-check, fed back, and the retry
produces a clean, parsing diff.

Intended use: produce the syntactically cleanest diff possible before a full build; final
compile/link validation still happens on the real Android source tree (e.g. on GCP).

---

# Update 15 — Code-aware embeddings (Qwen3-Embedding-0.6B)

Swapped the embed model from all-MiniLM (NLP-only, doesn't understand code) to
`Qwen/Qwen3-Embedding-0.6B`:
- Code-aware, covers the full stack (Java/Kotlin/C++/AIDL) AND requirement text — one model
  for both, which the next-phase requirement-conformance work needs.
- Small (0.6B): fine on CPU at query time (while vLLM holds the GPU); indexing runs before
  vLLM so it can use the GPU. Configurable output dims.
- Same sentence-transformers interface → no code change beyond `embed_model`.
- `requirements.txt`: transformers>=4.51.0 (Qwen3-Embedding support).

**Re-index required**: new embeddings live in a different vector space; existing indexes are
invalid. Rebuild with `--reset`. The store manifest embed-model guard will refuse a
mismatched index, so this can't silently mis-rank.

Not benchmarked yet — candidate chosen by coverage/fit; measure with the eval harness after
phase 1 runs (per the roadmap).

---

# Update 16 — Per-layer specialists (multi-agent) via dedicated system prompts

The single generic prompt gave no per-layer / per-artifact guidance. Added a multi-agent
layer: after the ReAct agent gathers evidence, a specialist is consulted for each layer the
evidence touches, each with its OWN system prompt tuned to that layer's artifacts and
failure modes.

- `prompts/specialists/{vhal,carservice,aidl,hmi,vss}.md` — 5 specialist system prompts.
  Each: role + artifacts it owns + what to check + layer boundary (don't judge other layers)
  + output contract (is the root cause here? which file? why, grounded in a snippet).
- `agent/specialists.py` — `make_specialists_node(llm, get_retriever)`: groups retrieved
  evidence by layer, runs the matching specialist per layer (capped at MAX_SPECIALISTS=3 to
  bound cost; **raised to 5 in Update 27b**), returns per-layer assessments. `format_specialist_notes` renders them.
- Graph: `agent →(should_continue)→ tools | specialists`, `specialists → finalize`. Finalize
  folds the specialist assessments into its context before ranking/patching.
- `tools_def.get_retriever()` added; `state.specialist_notes` added; main seeds it.

Multi-agent = a router-free fan-out: the ReAct generalist finds evidence, layer specialists
(distinct system prompts) judge their own layer, finalize aggregates. Still pure LLM + RAG.
Verified: graph wiring, 5 prompts (role/artifacts/boundary/output), cap, factory/formatter.

---

# Update 17 — HMI (Car UI libs) + VSS (COVESA .vspec) coverage

Notebook cell 3 now also clones:
- **HMI**: `packages/apps/Car/libs` (Car UI Library) — the HMI framework core, not just Settings.
- **VSS**: COVESA `vehicle_signal_specification` → dropped under `vendor/vss` so the customer
  priors + VSS signal-tree chunker pick it up (automotive scope already indexes `vendor/`).

chunker.py: COVESA files use the `.vspec` extension with a flat dotted-key format
(`Vehicle.Speed:` -> {type/datatype/unit/...}) and `#include` directives.
- `.vspec` added to CODE_EXTS (was skipped entirely) + _VSS_EXTS.
- `_vspec_flat_leaves()` emits one chunk per signal from the flat dotted-key form;
  `#include` lines are YAML comments so they're ignored. Nested-tree VSS (JSON/OEM catalog)
  still handled by the existing walker.
Verified: a COVESA .vspec is indexable and chunked per-signal (Vehicle.Speed, Seat.Row1.Pos).

---

# Update 18 — Fix: VSS chunker crashed on non-string YAML keys

`_looks_like_vss` / `_vspec_flat_leaves` did `"." in k` assuming string keys, but YAML
parses bare `true/false/on/off/yes/no`, numbers, and `null` as bool/int/None keys →
`TypeError: argument of type 'bool' is not iterable`, which killed a full index run at a
random config file. Guarded both with `isinstance(key, str)`.
Stress-tested against bool/number/None/list keys, empty dict, nested — no crash; VSS
(json tree + COVESA .vspec) still chunks per-signal.

---

# Update 19 — Operator hint for power/resume subscription drops

Added `hints/10-power-resume-subscription.md`.

This is the exact class of bug demonstrated by the sample:
"Android 15: VSS Vehicle.Speed not updating in HMI after ignition ON".

The agent correctly ranked the VSS mapping + CarPropertyService and identified that
the mapping is present but the subscription is not re-established after the A15 power
path. The new hint makes the diagnostic order and preferred fix locations (client
re-registration on power policy / onResume) explicit so future runs are more likely
to propose a grounded patch instead of N/A, while still forcing human review on
VHAL/VSS/power paths.

---

# Update 20 — Correct hint vs skill separation

Removed `hints/10-power-resume-subscription.md`.

Reason: that content is **framework / AOSP 15 compliance knowledge**, not customer-
specific. Per project design (and operator feedback), `hints/` is reserved for:
- customer-specific requirements
- customer patches / naming
- chipset-specific quirks
- project-local known-good mappings or handlers (e.g. OemPowerPolicyHandler)

General diagnostic patterns (subscription drops after ignition/resume, diagnostic
order, preferred fix locations) were moved into `skills/android_automotive.md`
where framework knowledge belongs (now `skills/10-android_automotive.md`).

`hints/` stays clean for true OEM overlays only.

---

# Update 22 — Align finalize / few-shot / system with patch_and_ut

- agent/nodes.py finalize prompt now references skills/patch_and_ut.md (now `skills/20-patch_and_ut.md`) and
  asks for concrete UT ideas (AAOS patterns only) + forced human-review wording.
- prompts/fewshot_localize.md: added Example 3 (localization + minimal patch
  description + named UT ideas) for the ignition/resume speed case.
- prompts/system.md and skills/AGENTS.md aligned with patch_and_ut compliance
  and customer-first fix location rules.

---

# Update 23 — Correctness / hardening pass (6 fixes)

Post-review bugfix batch. Three shipped first (patch-oracle / finalize retriever /
exact-scope), three follow (incremental scope / index-only paths / read guard).

## 1. Patch oracle no longer false-fails on large files
`read_file` gained `add_marker`; `finalize` reads the grounding file WITHOUT the
`... [truncated] ...` marker so it never reaches `apply_unified_diff` / `parse_ok`.
Files >24k chars used to guarantee a fake syntax error → 2 dead retries → forced
review. Now: file fits → oracle runs as before; file truncated → diff applied to the
visible portion, parse-check skipped, honest "verify on a real build" note.
(`hybrid.py:read_file`, `nodes.py:_grounded_patch_loop`/`finalize`)

## 2. finalize uses the ACTIVE retriever, not an arbitrary cached one
`finalize` picked `next(iter(_RETRIEVER_CACHE.values()))` — in a multi-tenant process
that could grab another tenant's retriever and read the wrong customer's tree. Now
uses `get_retriever()` (the one set in `init_retriever`), matching `specialists`.
Closes an agent-layer hole in the option-B isolation. (`nodes.py:finalize`)

## 3. Exact/ripgrep channel greps the indexed scope
`StoreManifest` now records `index_roots` + `scope` at build time; the retriever's
`_index_roots()` reads them so ripgrep greps exactly what was vectorized instead of
the legacy flat `index_roots`. Fallback: config scope preset → legacy list.
(`store.py`, `indexer.py` manifest write, `hybrid.py:_exact_search`)

## 4. Incremental index respects scope
Incremental only re-applied `should_index` (tier filter), not the scope roots, so a
change outside scope leaked into the store and full vs incremental diverged. Now
filters changed files with `_under_roots()` against the manifest's scope roots.
(`indexer.py`)

## 5. No false "hallucinated path" in index-only mode
`finalize` flagged EVERY candidate as "possible hallucination" when the source tree
wasn't mounted (`read_file` can't confirm existence). Now: when `source_present` is
False, paths aren't flagged (they came from tool results), just a light "not checked
against a tree" note. (`nodes.py:finalize`)

## 6. read_file path guard closed when aosp_root is "."
The escape guard was disabled entirely when `aosp_root` defaulted to "." (unset),
letting an LLM-supplied absolute path (e.g. /etc/passwd) be read. Now an unset root
confines reads to the working directory and refuses absolute / parent-escaping paths.
(`hybrid.py:read_file`)

Verified: all touched files compile; truncation + manifest round-trip + scope-root
resolution checked in isolation. Not run end-to-end (no GPU / AOSP tree / heavy deps
in the review env).

---

# Update 24 — Base-only loads the _base store without a flag (main.py default_tenant)

Base-only runs (`--customer` omitted) previously returned ZERO hits: `main.py` set
`tenant=None`, so `_init_store` fell back to the legacy flat `index_dir`
(`indexes/chroma_aaos`, different collection name) instead of the multi-tenant `_base`
store built by `--base`. The `default_tenant` in `config.yaml` was never read.

`agent/main.py` now resolves the tenant (`_load_cfg` + `_resolve_tenant`):
- `--customer <X>` → that tenant (unchanged; a customer overlay is still explicit).
- `--customer` omitted → fall back to config `default_tenant` (customer `base`) and load
  `<stores_root>/_base/<ver>` — but ONLY when that store exists on disk; otherwise return
  `None` and keep the legacy flat index (backward-compat, no crash for pre-multitenant setups).

Supersedes the Update 2 note "main.py — explicit, never auto-picked": a **customer** overlay is
still never auto-picked, but base-only now auto-resolves to `default_tenant` so the index you
built is actually used — `python -m agent.main --bug "..."` (no `--customer`) works out of the box.
README (§5 Run, Multi-tenant, Config) updated to match.

Verified: tenant-resolution branches (customer given / omit+_base exists / omit+no _base /
omit+no stores_root) checked in isolation; `main.py` compiles.

---

# Update 25 — No fake diffs; AAOS-native UT frameworks

- skills/20-patch_and_ut.md (was patch_and_ut.md): hard anti-hallucination (§0); unified diff only if
  read_source succeeded; SELinux rule; unit tests must name Framework
  (JUnit4+Robolectric/instrumentation | GoogleTest+gmock | VTS) + TestName +
  setup/action/assert.
- prompts/system.md + skills/00-AGENTS.md + finalize summary_prompt: same rules.
- fewshot Example 3: UT section uses Framework / Target / setup-action-assert form.
- Model must not emit fabricated ---/+++/@@ when the file was not read.
---

# Update 26 — Stage 2 HIDL: hard drop (align with thesis)

Stage 2 at retrieval was a soft penalty (`prior_hidl_penalty`). Changed to a
**hard drop**, matching thesis `rag/aosp_retriever.py` (`_parse_results` + BM25
corpus filter).

`retrieval/hybrid.py` → `_apply_code_priors`:
- Removed soft penalty on `hidl_legacy`.
- After priors, any hit whose path matches HIDL markers / `.hal` / `layer==hidl_legacy`
  is **dropped** unless the query is explicitly about HIDL / migration.

`data/config.yaml`: removed unused `prior_hidl_penalty`.

Result: two hard gates only
1. Index time (`chunker.is_hidl` → `should_index` = False)
2. Retrieval time (hard drop in `_apply_code_priors`)

Note: Update 2 above still documents the original soft-penalty design; this update
supersedes that Stage-2 behavior.

# Update 27 — Vertical specialists + horizontal skill packs + agent contract

## Vertical specialists (graph nodes; cap was 3 here, **5 since Update 27b**)
Extended set: vhal | aidl | binder | carservice | hmi | vss | startup_power |
frameworks (+ native, selinux when tagged).

New prompts: `prompts/specialists/{binder,startup_power,frameworks}.md`

## Router (`agent/specialists.py`)
`route_specialist_layers(diagnosis, bug, evidence_paths)`:
1. committed layer + candidate layers
2. path-prefix hints
3. bug keywords
→ unique list, max 3

## Horizontal skill packs (no extra LLM call)
Auto-loaded from `skills/*.md` (sorted). Injected into specialist system prompts
when layer/keywords/paths match (initial set; **Update 28** adds binder/services/AACP):
- `30-aaos_app.md` — Car UI / CarPropertyManager / HMI lifecycle
- `40-sdv_vss.md` — COVESA VSS / signal mapping
- `50-native_hal.md` — native HAL / C++ services

## Contract (consistency among agents)
`skills/CONTRACT.md` — single source of truth rules: validate don't re-diagnose,
evidence grounding, layer boundaries, output discipline, safety.
Prepended to every specialist system prompt; also in global SYSTEM via auto-load.

## Wiring
- `nodes.py`: `load_skills()` auto-discovers `skills/*.md` (CONTRACT first);
  removed hardcoded per-file skill includes.
- `config.yaml`: `prompt.skills_dir`, `prompt.skill_files`; stack.layers extended.
- `chunker.guess_layer`: binder, startup_power, frameworks tags.
- `ALWAYS_REVIEW_LAYERS` / `SENSITIVE` include new layers.

Drop a new `skills/60-foo.md` to extend horizontal knowledge without code changes.

## Update 27b — MAX_SPECIALISTS=5 + consensus protocol

- Cap raised from 3 → **5** (`agent.max_specialists` in config, overridable).
- **Priority keyword pass**: ignition/resume/power → `startup_power`; binder death →
  `binder`; avc/selinux → `selinux` forced into the pool before path candidates fill slots.
- **Structured verdict**: specialists must start with `VERDICT: AGREE|DISAGREE|PARTIAL`.
- **Deterministic consensus** (`build_consensus`, no extra LLM):
  - majority AGREE → agree
  - DISAGREE on committed layer or DISAGREE ≥ AGREE → conflict → `force_human_review`
  - AGREE with minority DISAGREE → agree_with_dissent → human review
  - only PARTIAL → weak
- `specialist_consensus` stored on agent state; finalize surfaces summary and honours
  force_human_review.
- CONTRACT §7 documents consensus rules for all roles.

# Update 28 — Binder / services / AACP (Android Auto + CarPlay) skills

AACP = **Android Auto + Apple CarPlay** (phone projection), distinct from native AAOS apps.

- New skills (auto-loaded):
  - `skills/32-binder_ipc.md` — Binder parcel limits, death recipients, threads, oneway
  - `skills/33-android_services.md` — CarService / bind lifecycle / FGS
  - `skills/34-aacp_projection.md` — Android Auto + CarPlay session/transport vs VHAL path
- Strengthened: `30-aaos_app.md`, `10-android_automotive.md` (symptom rows), `00-AGENTS.md`
- `agent/specialists.py` — horizontal packs + keywords (`android auto`, `carplay`, …)
- `prompts/specialists/binder.md`, `hmi.md` — aligned (projection ≠ property mapping)
- Removed legacy unnumbered duplicates: `skills/AGENTS.md`, `android_automotive.md`,
  `patch_and_ut.md` (content lives in `00-` / `10-` / `20-` files only)

# Update 29 — Run blockers + retrieval/index correctness + AOSP gold-label mining

P0 (agent could not start):
- `retrieval/chunker.py` — added `read_enclosing_node(path, symbol, text, max_chars, root)`
  (imported by `agent/nodes.py`, missing → `ImportError` on import). Returns the complete
  method/function that defines (else mentions) the symbol via tree-sitter, or None
  (no grammar / too large / no match → `symbol_window` fallback).
- `agent/diagnosis.py` — `render_diagnosis(dx, rejected=False)`; `finalize` passed
  `rejected=` → `TypeError` on every run. Rejected root cause is labelled as such.

P1 (ran, but wrong results):
- `agent/main.py`, `eval/run_eval.py` — initial `needs_human_review` is False (was True →
  flag always True). Review is raised only by real triggers.
- `eval/run_eval.py` — tenant resolved via `agent.main._resolve_tenant` (no `--customer` →
  `_base` store, was the empty legacy index).
- `agent/nodes.py` — `OPENAI_API_BASE` env overrides `model.api_base`.
- `agent/nodes.py` — patch on an AST node: `parse_ok(..., fragment=True)` (a bare
  Java/Kotlin method is wrapped in a dummy class before parsing); hunk headers shifted to
  real file line numbers (`_offset_hunks`) for both node and symbol-window patches.
- `retrieval/chunker.py` — `should_index(path, mode, root)` / `iter_files(..., filter_root)`
  judge path segments relative to the AOSP root (absolute path containing `external`,
  `build`, `test`, … dropped every file).
- `retrieval/indexer.py` — per-project git SHAs (`manifest.git_shas`) so `--incremental`
  works on `repo sync` trees (root is not a git repo → was a silent full rebuild every time);
  projects leaving scope are purged; a full build starts from an empty collection (stale
  Chroma chunks no longer survive next to a fresh BM25 corpus).
- `retrieval/hybrid.py` — hits from all channels canonicalized to aosp_root-relative paths
  (ripgrep vs indexer paths never fused); file-level RRF (best rank per channel instead of a
  sum over chunks — large files were inflated); dense hits sorted by similarity before
  ranking; ripgrep globs + `.cc/.hpp/.kts/.vspec`.
- `retrieval/store.py` — `CompositeStore.keyword` interleaves per-layer BM25 rankings,
  customer first (customer hits were always ranked after base); `StoreManifest.git_shas`.
- `scripts/start_vllm.sh` / `data/config.yaml` — default model Qwen2.5-Coder-32B-Instruct,
  `MAX_LEN=32768`, `QUANT=none` (prompt ~10k tokens + `max_tokens` 8192 exceeded 8192;
  `awq` on non-AWQ weights failed).
- `AAOS_Agent_Colab.ipynb` — `OLLAMA_CONTEXT_LENGTH=32768`, `OLLAMA_NUM_PARALLEL=1` (4 since Update 31)
  (default context silently truncated the prompt).

P2:
- `agent/graph.py` / `nodes.after_relocalize` — relocalize with no new candidates goes
  straight to finalize (was another commit + specialist round on the same target).
- `finalize` — rejected target no longer listed among the re-localization leads.
- `.gitignore` — `indexes/`, `stores/`, `.env`, eval outputs.

New:
- `eval/mine_labels.py` — gold labels from AOSP open-source fix commits (see README
  *Mining gold labels*). `fixed_in_index` is null (unknown) when the indexed checkout is
  shallow and lacks the fix commit.

# Update 30 — Colab notebook aligned with Update 29

`AAOS_Agent_Colab.ipynb`:
- Step 1: resets `data/config.yaml` before `git pull` (step 2 edits it, so a later pull
  refused to update); prints the checked-out commit. Removed the second `git pull` cell.
- Step 2: also sets `OPENAI_API_BASE` (env now overrides config); prints `max_tokens`/stores.
- Step 3: `AOSP_BRANCH` / `AOSP_VERSION` variables; clones are `--depth 1 --no-tags
  --single-branch`, print the SHA, and show the git error when skipped. Notes that `main`
  is not the `android-15.0.0_r1` release despite the `aosp15` store name.
- Index cell: rebuilds with `--reset` when no index, `REBUILD=True`, a pre-Update-29
  manifest (no `git_shas`), or a different `SCOPE`; otherwise reuses it.
- Step 4: `OLLAMA_CONTEXT_LENGTH=32768`, `OLLAMA_NUM_PARALLEL=1`; new preflight + warm-up
  cell (config, index, AOSP tree, one tiny chat call, `ollama ps`).
- Step 5: agent cells drop `--customer base` (default tenant resolves `_base`), use
  `{AOSP}` / `{AOSP_VERSION}`; markdown describes relocalize and expected call count.
- Step 6 (new): `eval/mine_labels.py` + `eval/run_eval.py`, outputs to Drive, with the
  caveat that a `--depth 1` index of `main` already contains most mined fixes.
- Outputs cleared.

# Update 31 — Colab model aligned with code-codegen-aosp-llm-based

- Colab stays on **Ollama `qwen2.5-coder:32b`**, the same model and context (`num_ctx`
  32768) as `llm_client.py` in `code-codegen-aosp-llm-based`, so both thesis pipelines run
  on identical weights.
- `OLLAMA_NUM_PARALLEL=4` as in that repo (fits 80 GB: ~20 GB model + 4 × ~9 GB KV at 32k);
  `OLLAMA_CONTEXT_LENGTH=32768` stays, because the agent uses Ollama's OpenAI-compatible
  `/v1`, which does not accept a per-request `num_ctx`.
- Step 2 no longer exports `OPENAI_API_BASE`; it removes any stale value so
  `data/config.yaml` is the single source of the endpoint.

# Update 32 — Skills rewritten from sources

All `skills/*.md` rewritten (same file names, so the loader and the horizontal-pack
routing in `agent/specialists.py` are unchanged). Every rule is tagged `[S#]` and resolved
in the file's **Sources** section: source.android.com (VHAL property configuration,
native client, reference implementation, special properties, debug, power policy, car
watchdog, Car UI library, SELinux implement / customize / compatibility, AIDL HALs and
stable-AIDL API guidelines, Java code style), developer.android.com (CarPropertyManager,
CarPropertyEventCallback, Car.CarServiceLifecycleListener, IBinder / DeathRecipient,
TransactionTooLargeException, FGS types in Android 14, Android for Cars), COVESA VSS docs,
and AOSP sources / commits (StatusCode.aidl, PERF_VEHICLE_SPEED, packages/services/Car tests).
Authoring follows Anthropic's skill best practices (concise, consistent terms, checklists,
one level of references, no invented examples).

Fixes against the previous skills:
- CONTRACT §4/§7 described `VERDICT: AGREE|DISAGREE|PARTIAL` and "specialists do not
  negotiate"; the code uses a JSON verdict (AGREE/DISAGREE/ABSTAIN + owns_layer, confidence,
  target, reason) and debate rounds. CONTRACT now mirrors the code, including the exact
  human-review gate.
- `20-patch_and_ut.md` imposed MISRA C++ / AUTOSAR C++14 on AOSP patches (not an AOSP
  requirement) and contained C++ test skeletons with invented APIs (`IVehicleClient`,
  `PowerState::ON`, `isSubscribed()`) — the same kind of symbol the UT consistency check
  flags. Replaced with the AOSP code-style rules, the stable-AIDL rules and real test
  locations (`carservice_unit_test`, `atest CarServiceUnitTest`,
  `VtsHalAutomotiveVehicle_TargetTest`). MISRA/AUTOSAR now only via `hints/`.
- New facts with sources: `subscribePropertyEvents` (registerCallback deprecated),
  `CarServiceLifecycleListener` re-init, full StatusCode set incl. NOT_AVAILABLE_*,
  `supportVariableUpdateRate` (A15), vendor-property permission, power-policy daemon as
  single source of truth, PROJECTION power component, watchdog timeouts, `vendor_` type
  prefix, VSS km/h vs VHAL m/s for speed.
- Skill text loaded into the system prompt: ~36.5k → ~30.5k chars (system prompt
  ~42.7k → ~36.6k chars).
- `prompts/system.md` pointed to `skills/patch_and_ut.md`, which no longer exists →
  `skills/20-patch_and_ut.md`.


# Update 33 — start_vllm.sh: tool calling + served name

- `--enable-auto-tool-choice --tool-call-parser hermes`: the agent binds tools; without
  them vLLM rejects tool requests or returns tool calls as plain text.
- Default checkpoint `Qwen/Qwen2.5-Coder-32B-Instruct-AWQ`, served as
  `Qwen/Qwen2.5-Coder-32B-Instruct` (= `model.name` in config): bf16 32B leaves too little
  KV cache for a 32k context on 80 GB. Quantization auto-detected (`QUANT` optional).
- Binds `127.0.0.1` by default (`HOST` to override); `--gpu-memory-utilization` exposed;
  `VLLM_USE_FLASHINFER_SAMPLER=0`; uses the `vllm serve` CLI; dropped `--trust-remote-code`
  (Qwen2.5 is native in transformers).

# Update 34 — Full-repo check fixes

- `agent/main.py` — `--logcat` drops `#` comment lines (`_read_logcat`). The
  `test_data/*.logcat` fixtures start with `# BUG:` / `# LAYER:` headers that state the
  root cause; they went straight into seed retrieval and the prompt, so demo runs were
  told the answer.
- `retrieval/chunker.py` `guess_layer` — VHAL implementation under
  `hardware/interfaces/automotive/vehicle/aidl/impl/` is `vhal` (was `aidl`, so the vhal
  specialist never owned DefaultVehicleHal / FakeVehicleHardware); `.aidl` files stay
  `aidl`. `signal` alone no longer means `vss` (telephony `SignalStrength.java` was vss).
  Layers are stored at index time → re-index with `--reset`.
- `data/config.yaml` — `customer_path_boost` drops `vss` / `signal` (they gave the
  customer prior to any path containing them).
- `prompts/specialists/*.md` — every prompt asked for `VERDICT: AGREE|DISAGREE|PARTIAL`
  or free text, contradicting the JSON contract appended by code. All now point to
  CONTRACT §3. hmi: `subscribePropertyEvents` (registerCallback deprecated); aidl/vhal:
  ownership of `vehicle/aidl/impl/`; vss: `.vspec`.
- `prompts/fewshot_localize.md` — called fictional `vendor/oem/...` paths "real AOSP
  paths", showed `needs_human_review` / draft-patch output that code decides, and used the
  deprecated `registerCallback`. Rewritten as format-only examples, plus a unit-mismatch
  example (km/h vs m/s).
- `requirements.txt` — dropped unused `langchain`, `langchain-community`.
- README: forced-review list matches code (no "projection"), Colab backend named.
- Unused imports removed (`agent/specialists.py`, `agent/tools_def.py`).

Still open: the requirement → code workflow in `agent/nodes.py` is not wired into the
graph; `CompositeStore.manifest()` returns only the base manifest, so ripgrep uses base
scope roots for customer tenants.

# Update 35 — One schema for demo input, labels and eval

The demo input, the example labels and the eval did not match:
- `eval/labels.example.jsonl` held two "labels" whose gold files (`vendor/oem/...`) do not
  exist in any indexed tree (AOSP + COVESA under `vendor/vss`), so they could never be hit;
  bug-002 was also literally few-shot Example 2 (answer in the prompt). Now a single
  placeholder line documenting the schema.
- `data/sample_bug.json` used a different schema (`bug_report`, `stack`) and nothing read
  it. Now the label schema (`bug`, `logcat_file`) and runnable with
  `python -m agent.main --bug-file data/sample_bug.json`; dropped the unused `stack` and the
  claim "Customer mapping present under vendor/" (not true for the Colab tree).
- `eval/run_eval.py` passed `logcat` as raw text only, while demos pass a logcat file. Both
  now go through `agent.main.resolve_logcat`: `logcat` (inline) or `logcat_file` (relative
  to the label file, then the repo root), `#` lines dropped.
- `run_eval` checks every gold file against `--aosp-root`, warns per item, stores
  `gold_missing_in_tree` per row and `n_gold_missing_in_tree` in the summary.
- `agent/main.py` gains `--bug-file` (JSON or one-line JSONL record, label schema; accepts
  legacy `bug_report`).


# Update 36 — Human gate with acceptance criteria [XK-n] + checkpoint / resume

Ideas taken from a skill-based Claude Code workflow (STOP gate after analysis, `[XK-n]`
criteria fixed before any code, run folder with verbatim inputs + `--resume`), rebuilt
here as LangGraph mechanics instead of prompt text.

Flow: `… → specialists → (relocalize) → criteria → [HUMAN GATE] → finalize → END`.

- New node `criteria` (`agent/nodes.py propose_criteria`, logic in `agent/criteria.py`):
  the LLM proposes 2–5 checkable criteria (`log|property|screen|unit|manual`) for the
  committed diagnosis. Deterministic cleanup: vague items ("works", "fixed") dropped, ids
  renumbered `XK-1..n`, identifiers not seen in the run's evidence flagged
  (`⚠ not seen in this run's evidence`). No fallback invention; skipped on a refuted target.
- Gate = `compile(interrupt_before=["finalize"])` + `SqliteSaver` at
  `runs/<id>/checkpoint.sqlite`. **On by default for a single CLI run**; `--no-gate`,
  `--interactive` and `eval/run_eval.py` run straight through.
- At the gate the CLI writes `runs/<id>/analysis.md` (committed diagnosis, consensus,
  `[XK-n]`, Source map ≤ 10 lines, `Next:`) and `runs/<id>/inputs.md` (bug, files, tenant
  — verbatim), prints the resume commands and exits.
- `python -m agent.main --resume <id>` with exactly one of
  `--approve` · `--criteria-file FILE` (one per line, optional `kind:` prefix — replaces the
  proposed set, user wording kept) · `--reject "reason"`; optional `--note "…"`.
  Every gate input is appended verbatim to `inputs.md`. The retriever is rebuilt from the
  stored `aosp_root` / `tenant` before finalize (it is process memory, not checkpointed).
- `finalize`: on reject → no patch, no unit test, `status=rejected_by_user`,
  `needs_human_review=True`. Otherwise renders `## Acceptance criteria (approved at the
  gate | proposed — NOT reviewed: gate off)` and passes the criteria + note into the
  patch and unit-test prompts; the UT prompt maps each `unit` criterion to a test citing
  its id and may not add / drop / reword criteria. Result also saved to `runs/<id>/result.md`.
- Same `--run-id` again starts over (old run files replaced). Resuming a finished run or
  an unknown id exits with a message.
- `recursion_limit` 25 → 40 (main + eval): 2 + 2×`max_tool_iters` + re-localize passes +
  criteria + finalize could already exceed 25.
- `_UT_PROMPT` pointed to `skills/patch_and_ut.md`; the file is `skills/20-patch_and_ut.md`.
- `requirements.txt`: `langgraph-checkpoint-sqlite>=2.0`. `.gitignore`: `runs/` (inputs.md
  holds user text / possibly customer details).
- Notebook: bug 01 runs gated with `--runs-dir {DRIVE}/runs --run-id bug01` (survives a
  runtime restart) + new cell 5b to resume; bugs 02–05 `--no-gate`.

Tested with the fake-LLM smoke harness: gate stop → analysis/inputs written; resume
approve (criteria + note reach patch and UT prompts); `--criteria-file`; `--reject`
(0 LLM calls, no patch); resume of a finished run refused; same run id restarts;
refuted target → no criteria; `--no-gate` unchanged output plus the criteria block.
Not tested on a real model / GPU.

# Update 37 — AIDL-only enforcement + AOSP rule oracle for patch and unit test

Checked against the VHAL codegen repo (`appdev1307/code-codegen-aosp-llm-based`):
`rag/aosp_indexer.py` / `rag/aosp_retriever.py` (path-only HIDL gate, content keywords
disabled because they dropped AIDL), `agents/rag_dspy_mixin.py` (`_HIDL_CONTAMINATION_PATTERNS`),
`dspy_opt/validators.py` (cpp / selinux / bp hard fails), `agents/rag_dspy_cpp_agent.py` and
`dspy_opt/hal_signatures.py` (FORBIDDEN lists), `multi_main_c5.py` (C5 VTS: `IVhalClient`,
`-V<N>-ndk` must match the device).

Retrieval (HIDL out of RAG)
- `retrieval/chunker.py`: `HIDL_CONTENT_TOKENS` — only tokens that cannot occur in AIDL code
  (`hidl_vec<`, `hidl_string`, `HIDL_FETCH_`, `::V2_0::`, `@2.0::`, `<hidl/`, `…vehicle/2.0/`,
  `…vehicle.V2_0`, `libhidlbase`, `libhwbinder`, `hidl_interface {`, `*_hwservice` macros). Not
  the thesis' old keyword list (`ivehicle`, bare `v2_0`) that dropped the AIDL reference impl.
  `is_hidl(path, content)` uses them; `chunk_file` drops content-HIDL files at index time
  (vendor HIDL HAL outside the versioned dirs). Rebuild the index to apply.
- `retrieval/hybrid.py:398`: the HIDL bypass opened on `"2.0"`, `"legacy"`, `"migrat"` in the
  query — bug text / logcat carry those, so seed retrieval let HIDL through. Now only `hidl`,
  `.hal`, `v2_0`, `@2.0`. Stage 2 also drops hits whose content has a HIDL token (old index).
- `agent/tools_def.py read_source`: HIDL file → content prefixed with a LEGACY HIDL warning.
- `agent/nodes.py _flag_hidl_target` (in commit): committed file is HIDL (path or content) and
  the bug / logcat do not mention HIDL → layer `hidl_legacy`, grounding problem (review),
  `finalize` does not patch it and says to re-localize to the AIDL impl.

Rule oracle (`agent/aosp_rules.py`, new)
- Patch: runs after "applies" in `_grounded_patch_loop` on the added / removed lines; `error`
  → fed back + regenerate (also for windowed / large files, where parse is skipped);
  `AIDL-FROZEN` stops retries. Rules: HIDL-NEW, AIDL-FROZEN, AIDL-STABLE-CHANGE (removed /
  retyped declaration, changed or removed enum value — multi-line VehicleProperty constants
  compared by name), AIDL-STABLE-APPEND, VHAL-PROPID (sum / literal must decode to valid
  group|area|type; comment `VehiclePropertyType.X` must match the bits), VHAL-RAWVALUES,
  VHAL-STUB, VHAL-SEAM, NDK-INCLUDES, VHAL-NDK-BACKEND, VHAL-NDK-VERSION (vs the module's
  existing `<N>` and the tree's `aidl_api/…/<N>` dirs), SEPOLICY-PERMISSIVE, `hwservice_contexts`
  edits; warn: CPP-EXCEPTIONS, CAR-API-CHANGE.
- A patch still failing after retries is not rendered as a patch: `## Patch — rejected by
  AOSP rules` + the report; review forced. A passing patch shows `## AOSP rules (n checked)`.
- Unit test: UT-HIDL, UT-FRAMEWORK (GoogleTest for C++ targets, JUnit4 for Java/Kotlin),
  UT-VHAL-CLIENT (warn: `AServiceManager_getService`, raw `IVehicle::getValues` without a
  callback — use `waitForService` + `IVhalClient`, as C5 / AOSP VTS), RawPropValues fields,
  UT-CRITERIA (warn: `unit` `[XK-n]` not cited). One regeneration with the errors.
- `prompt_rules(path)` puts the same rules (per file kind / VHAL path) into the patch and
  unit-test prompts.

Prompts / skills
- `prompts/system.md`: rule 4a (AIDL only, frozen / stable AIDL); removed "MISRA C++ /
  AUTOSAR C++14" for native code (contradicted `skills/20-patch_and_ut.md`: customer standards
  only via `hints/`).
- `prompts/specialists/vhal.md` (AIDL impl seam, HIDL target → DISAGREE, RawPropValues),
  `native.md` (`libbinder_ndk` + `-V<N>-ndk` for vendor AIDL HALs, no HIDL libs; was
  "e.g. `libbinder`"), `selinux.md` (no hwservice / permissive for AIDL HALs).
- `skills/20-patch_and_ut.md`: table of enforced rules with sources [S5]–[S9].

Tests: `tests/test_aosp_rules.py` (14 cases, all pass); smoke: HIDL patch → feedback →
clean patch; HIDL patch every time → "rejected by AOSP rules"; wrong UT framework →
regenerated; content-HIDL vendor file dropped at index, kept AIDL; `"v2.0 legacy"` query
no longer bypasses; gate / resume / indexer unchanged. Not run on a real model or build.
Known limits: rules see the diff, not the whole build (no Soong / aidl tool / checkpolicy);
VHAL-PROPID needs the ID written as a literal or `+` sum; value-field vs property-type of
existing properties (e.g. FLOAT filled via int32Values) is left to the vhal specialist.

# Update 38 — repo hygiene

- `.gitignore` added (was never on main): `indexes/`, `stores/`, eval outputs, `runs/`
  (gated runs hold verbatim user input), `.env`, Python caches, `.DS_Store`.
- `.DS_Store` files removed from the repo (root, `prompts/`, `retrieval/`, `skills/`).
- `scripts/build_index.sh`: called `retrieval.indexer` with neither `--base` nor `--customer`
  (indexer exits "Need --base OR --customer") and printed the legacy `indexes/chroma_aaos`
  path. Now `build_index.sh <root>` → base store, `build_index.sh <root> <customer> [project]`
  → overlay; extra `--flags` pass through.

# Update 39 — Colab notebook back on vLLM

Update 31 moved the Colab notebook to Ollama; the requirement is vLLM. Model unchanged:
Qwen2.5-Coder-32B-Instruct (same as `code-codegen-aosp-llm-based`).
- Step 2: served as `Qwen/Qwen2.5-Coder-32B-Instruct` (= config `model.name`),
  `api_base http://127.0.0.1:8000/v1`; checkpoint chosen by GPU memory (below).
- Step 4 (replaces the Ollama install / start / pull cells): vLLM in an isolated `uv` venv
  (Python 3.12) as in the Gemma notebook that runs cleanly on Colab; `hf download` to local
  `/content/models`; `vllm serve --max-model-len 32768 --gpu-memory-utilization 0.90
  --enable-auto-tool-choice --tool-call-parser hermes`, `VLLM_USE_FLASHINFER_SAMPLER=0`;
  real tool-call smoke test; error body printed instead of a bare HTTP status.
- Checkpoint by GPU memory (`PRECISION='auto'`, override `'int8'` / `'awq'`): A100 80 GB →
  official `Qwen/Qwen2.5-Coder-32B-Instruct-GPTQ-Int8` (~34 GB, 8-bit ≈ bf16 quality);
  A100 40 GB → `…-AWQ` (~19 GB). bf16 (~65.5 GB) is not used: at 0.90 utilization of 80 GB
  it leaves ~5 GB, under the ~8 GB KV one 32k sequence needs. vLLM loads GPTQ 8-bit
  symmetric (`auto_gptq.py` TYPE_MAP (8, True) → uint8b128). Guard: int8 needs ≥ 75 GB,
  AWQ ≥ 39 GB; below that the serve cell stops before starting vLLM.
- Preflight: vLLM up, config = served name, index + AOSP present. Notes and README updated
  (Colab = vLLM, A100; rebuild the index once after Update 37).
- `scripts/start_vllm.sh` unchanged (same checkpoint, served name and flags).

Found while checking the notebook against vLLM (source `vllm-project/vllm` main, 2026-12-13):
- **Context overflow → HTTP 400 on vLLM.** vLLM rejects a request when prompt + `max_tokens`
  exceeds `--max-model-len` (`vllm/renderers/params.py`: "This model's maximum context length
  is …"); Ollama silently truncated instead. The system prompt alone is ~38.7k chars
  (~11–13k tokens) and the ReAct trail keeps every tool result (`read_source` up to 14k
  chars): 6 reads ≈ 41k est. tokens vs a 24k input budget (32768 − 8192 − 512).
  `agent/nodes.py _fit_context`: before each LLM call, shortens OLD tool results (oldest
  first, 2000 → 800 → 300 chars, newest kept) until it fits; never drops a message, so every
  ToolMessage keeps its AIMessage(tool_calls) parent. Only the copy sent to the LLM is cut —
  `state["messages"]` (evidence / grounding) stays complete. Applied to ReAct, commit,
  patch and UT calls. New `model.context_window: 32768` in `data/config.yaml` (= vLLM
  `--max-model-len` / `MAX_LEN`).
- Verified in vLLM source: `--served-model-name`, `--max-model-len`, `--gpu-memory-utilization`
  (`engine/arg_utils.py`), `--enable-auto-tool-choice` (`entrypoints/common/cli_args.py`),
  `hermes` → `Hermes2ProToolParser`, also used for Qwen2.5 JSON tool calls
  (`tool_parsers/__init__.py`), `VLLM_USE_FLASHINFER_SAMPLER` (`envs.py`).
