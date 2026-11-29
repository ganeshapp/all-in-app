# All-In mobile — architecture

Flutter/Dart re-implementation of the desktop trainer (`../poker`, React + TypeScript +
a Rust twin). The desktop app is the behavioural reference; `docs/port/*.md` document every
subsystem precisely enough to port without reading the TypeScript, and `docs/DESIGN.md` is the
mobile UX specification. This file is the technical contract every contributor follows.

## Decisions (do not silently reverse)

- **Pure-Dart engine.** All poker math, the hand state machine, bots, drills, SRS, leaks, ICM and
  hand-history code live in `lib/engine/` with **no Flutter imports** and no I/O. They are ported
  1:1 from the desktop TypeScript and pinned by the same golden fixtures (`test/golden/*.json`,
  copied from `../poker/scripts/golden`). No Rust FFI: it would add NDK/Xcode toolchain fragility
  for no user-visible gain on a phone.
- **Charts are generated constants.** `lib/data/*.g.dart` are produced by
  `tool/convert_charts.mts` from the desktop repo's `src/data`. Never hand-edit; regenerate.
- **Offline-first, play-money only, no accounts, no network.** Everything persists on-device. The
  `INTERNET` permission is declared only in the **debug and profile** manifests (Flutter tooling
  needs it); the release manifest has none, and the app makes no HTTP calls. The only outbound
  action is `url_launcher` opening a link the user taps in About. Keep it that way — if a change
  needs the network, it needs a decision here first.
- **Same persistence schema family as desktop** (SQLite tables `user_stats`, `hand_history`,
  `range_guess`, `decisions` with `PRAGMA user_version` migrations; settings/progress as
  key-value) so a backup can round-trip between the two apps later. Mobile is at **schema v5** =
  the desktop's v4 plus the `sessions` table (`AppDatabase.desktopSchemaVersion` records which is
  which). Restore also accepts a desktop backup; the desktop cannot yet read ours.
- **Riverpod 2 without codegen** (`Notifier` / `AsyncNotifier` classes, `ProviderScope` at root).
  No `build_runner` anywhere in the project.
- **go_router** for navigation: a `StatefulShellRoute` with the bottom tabs, pushed routes for
  full-screen flows, bottom sheets for transient UI. Route names live in `lib/app/routes.dart`.
- **Heavy simulations run off the UI thread** via `compute()` (Dart isolates). The engine stays
  synchronous and pure; `lib/services/equity_service.dart` is the only place that spawns isolates.
  Bot decisions use the small synchronous sims the desktop uses: ≤ 320 trials heads-up, 400
  multiway, plus 80-trial seeded sims per label when an opponent's range has to be narrowed
  against the board. That last one is the expensive path — a bot asks it about every live
  opponent on every decision — so `bot_brain.dart` memoises the narrowed range per
  (seat, board, action, hands-seen) for the duration of a hand. Both worst cases are pinned by
  the `performance` group in `test/engine/bot_brain_test.dart`: five decisions under 400 ms with
  stored ranges, under 600 ms multiway with none.
- **Bundled fonts** (Inter, Bricolage Grotesque, JetBrains Mono under `assets/fonts`) — the app
  must look right with no network on first launch.
- **Coach voice follows `docs/TONE.md`** everywhere: plain English first, then "show me the
  math", then "expert detail". Copy is ported verbatim from the desktop unless the mobile design
  says otherwise.
- **Portrait-first phone app.** Orientation locked to portrait (see `main.dart`).
- **One rule per shared question, one provider.** When two screens answer the same question they
  read the same provider rather than each deriving an answer. The live case is "what do I read
  next?": Home's plan card (DESIGN.md §3.2 card 3) and Study's Continue card (§6.1) both read
  `studyContinueLessonProvider`, which owns §3.2's rule in full — the placement result's suggested
  lesson while nothing is completed, the first incomplete lesson in path order after that. They
  used to derive it separately and disagreed on day one;
  `test/features/home/next_lesson_agreement_test.dart` now pins the agreement.
- **No `l10n/` layer; copy lives beside its feature.** §16.3 sketched `lib/l10n/strings.dart`; what
  shipped is one `*_copy.dart` per feature (`home_copy`, `play_copy`, `coach_copy`, `drill_copy`,
  `stats_copy`, `about_copy`, `tour_copy`, …) plus the engine's own coach and leak sentences. The
  rule the l10n file existed to enforce is kept intact and is the one that matters: **no user-facing
  sentence is assembled from fragments at a call site, and none is paraphrased**. Each copy file
  marks every constant *(desktop)* — ported verbatim — or *(mobile)* — DESIGN.md's own wording,
  quoted exactly. When a real i18n layer lands these constants move into it unchanged.
- **The hero strip's price line outranks everything beside it** (§4.4). `HeroStrip` walks a
  four-rung ladder — disc · pill · stack → disc · pill → pill → nothing — and takes the first rung
  that leaves the price line its whole measured width. §4.4 names three rungs; the fourth is the
  same rule carried to its end, because "never ellipsised and never truncated" is unconditional
  and a bare "BB" is not always narrow enough (430 pt at 1.3× text). Widths are measured against
  `DefaultTextStyle.of(context).style.merge(style)`, never the bare `AllInText` style.

## Layout

```
lib/
  main.dart                 bootstrap: orientation lock, ProviderScope, DB open, runApp
  app/                      AllInApp widget, router (go_router), shell (bottom tabs), routes.dart
  theme/                    tokens.dart (colours light/dark), typography.dart, app_theme.dart,
                            motion.dart (durations/curves + reduced-motion helpers)
  engine/                   PURE DART — see "Engine modules" below
  data/                     generated chart constants (*.g.dart)
  services/                 equity_service.dart (isolates), share_service.dart (share_plus),
                            file_service.dart (file_picker), haptics.dart, clock.dart,
                            persistence/  app_database.dart (sqflite + migrations),
                                          key_value_store.dart + one *_store.dart per JSON store,
                                          *_repository.dart, serialization.dart, backup_service.dart
  features/
    home/ play/ drills/ study/ stats/ settings/ onboarding/
      providers/            Riverpod Notifiers + state classes for the feature
      screens/              one file per routed screen (18 screens, 26 routes)
      widgets/              feature-private widgets
      content/              static content (curriculum, glossary, tour and placement copy)
      *_copy.dart           the feature's string table (see "no l10n layer" above)
  widgets/                  shared component library from DESIGN.md §10, in the §16.3 folders:
                            foundations/ shell/ table/ range/ coach/ drills/ study/ charts/
test/
  engine/                   unit tests per engine module (+ golden pins, purity, lockstep,
                            parity reviews); *_ref.dart files hold desktop-captured expectations
  golden/                   fixtures copied from the desktop repo
  services/                 sqflite via sqflite_common_ffi
  widgets/                  widget tests for shared components (+ fit tests at 360/390/430 pt)
  features/                 providers and screens, one folder per feature
  app/                      the §16.1 route table, shell chrome insets
tool/
  convert_charts.mts        desktop charts → lib/data
  release.sh                per-ABI APK build + signature + ABI verification (mirrors CI)
docs/
  ARCHITECTURE.md (this)  DESIGN.md  TONE.md  port/*.md  design/proposal-*.md
```

## Engine modules (`lib/engine/`)

| File | Ports desktop | Notes |
|---|---|---|
| `cards.dart` | `engine/cards.ts` | `Card` as 2-char string + int encoding `rank*4+suit`, deck, shuffle with injectable RNG |
| `prng.dart` | `equity.ts` (hashSeed + PRNG) | deterministic seeded generator — same algorithm so verdicts reproduce |
| `evaluator.dart` | `engine/evaluator.ts` | 5–7 card evaluator; score encoding pinned by `test/golden/evaluator.json` |
| `equity.dart` | `engine/equity.ts` | MC + exact equity: vs hand, vs range, vs random, vs field; returns equity, samples, se, exact |
| `notation.dart` | `engine/notation.ts` | hand labels, combos, matrix ordering |
| `ranges.dart` | `engine/ranges.ts` | ranked hands, top-% ranges, archetype preflop ranges (golden `charts.json`) |
| `table_state.dart` | `types/poker.ts` | immutable `TableState`, `Player`, `LegalActions`, `HandSummary` … with `copyWith` |
| `hand_engine.dart` | `game/engine.ts` | `createTable`, `startHand`, `legalActions`, `applyAction` — pure functions returning new state |
| `archetypes.dart` | `game/archetypes.ts` | four archetypes + bot names |
| `bot_brain.dart` | `game/botBrain.ts` | per-archetype preflop ranges (advertised VPIP/PFR, shaped by the chart) + postflop heuristics measured against the opponent's inferred range + range narrowing |
| `profile.dart` | `game/profile.ts` | the session-scoped opponent model: what one seat reads off another from public facts only, the range that implies, and how each archetype leans on it — plus the explore rate that makes a bot occasionally ignore its own read |
| `bot_read.dart` | `game/botRead.ts` | "Explain last move": a narrative read built from the action, its size, the board and the sequence — distinct from `profile.dart`, which is the statistical model the bots themselves act on |
| `coach.dart` | `store/gameStore.ts` (`evaluateHero`, `interpretBot`, `scoreGuess`) | verdicts + 3-layer text; injectable equity runner so it can be tested synchronously and run in an isolate in the app |
| `puzzles.dart` | `engine/puzzles.ts` | drill generation + grading for every mode |
| `srs.dart`, `leaks.dart`, `icm.dart` | `lib/srs.ts`, `lib/leaks.ts`, `lib/icm.ts` | scheduler, leak rules, Malmuth-Harville |
| `hand_history.dart` | `game/handHistory.ts`, `lib/hhImport.ts` | model + PokerStars-style export + import parser/analyzer |
| `format.dart` | `lib/format.ts` | `fmtBb`, `fmtTimes`, `fmtNeed`, `fmtPct`, `fmtSigned` |

Rules: no `dart:io`, no `dart:ui`, no `package:flutter` imports in `lib/engine` (enforced by
`test/engine/purity_test.dart`). Randomness always flows through an injectable `Random`/PRNG so
tests are deterministic. Money is in chips (ints); big blind = 20, stacks 2000 by default, exactly
as desktop.

## State management conventions

- One `Notifier` per feature concern (`PlaySessionNotifier`, `DrillSessionNotifier`,
  `StudyProgressNotifier`, `StatsNotifier`, `SettingsNotifier`, `GoalsNotifier`, …), each owning
  an immutable state class. Widgets `ref.watch` narrow `select`ors to avoid rebuilding the table on
  every tick.
- Engine calls are pure; notifiers orchestrate: apply action → schedule bots (timers respect the
  pace setting) → ask `EquityService` for the coach verdict off-thread → push review → persist.
- Persistence goes through repositories in `services/`; notifiers never touch sqflite directly.
- All user-facing strings live next to their feature (no i18n layer yet), coach copy in `engine/coach.dart`.

## Testing

Current state: **1424 tests in 80 `*_test.dart` files**, all green, `flutter analyze
--no-fatal-infos` clean, `dart format` clean.

- `flutter test` must pass on macOS without a device (`sqflite_common_ffi` for DB tests).
- Every engine module has a test file; the golden fixtures pin evaluator scores, ranked hands,
  top-% ranges, archetype ranges and exact-equity counts against the desktop. `purity_test.dart`
  enforces the no-Flutter rule, `lockstep_test.dart` replays a fixed bot session against a captured
  desktop transcript, and the `parity_review*` / `persistence_parity` tests pin coach verdicts,
  hand-history strings and persisted JSON shapes.
- Widget tests cover the shared component library and each screen's main states; the hero strip and
  action row also have fit tests at 360 / 390 / 430 pt across 1.0× / 1.15× / 1.3× text scale.
- `flutter analyze --no-fatal-infos`, `dart format --set-exit-if-changed lib test`, `flutter test`
  and a debug APK build are CI gates (`.github/workflows/ci.yml`).
- **Every fix ships with a regression test.** No exceptions.

## Known gaps against the spec

Tracked here so nobody re-derives them from scratch:

- **§15.5's error boundary is not built.** There is no `ErrorWidget.builder` replacement and no
  "Something went wrong — your data is safe" + Restart screen; a build error still shows Flutter's
  default. It is the only §15 row this audit found with no code behind it.
- **§15.1's silent hardware shortcuts exist on Drills only** (1/2/3, Enter/Space in
  `drills_screen.dart`). The table has no F/C/R key handling — nothing on a phone sends them, and
  the visible overlay was cut either way.
- **`about_copy.roadmap` still lists "Import your real online hand histories for coaching"**, which
  shipped (T3, `import_provider.dart`). The line is stale copy, not a missing feature.
- **§5.1's D0 height budget does not close at 360 × 780 with 1.3× text *and* a live session.** The
  session grows the tab bar by a whole label line ("Play · +4.5" wraps at 360), which leaves the
  felt — D0's only flexible band — about 200 pt. The seat column (tucked cards + a plate whose two
  lines are text-scaled, ~72 pt at 1.3×) and the street caption + pot pill (~45 pt) are together
  taller than the felt above the board, so the top seat's plate and the caption cannot both have
  their §5.1 anchor. `DrillTableMetrics.topSeatCentreY` gets the seat as high as the box allows and
  `DrillTable` clips to its box, so nothing paints over the stats strip — but the plate and the
  caption still touch in that one corner. Closing it means re-tuning §5.1's bands (or a third,
  smaller `DrillTableMetrics` tier), not a local fix. Every other size and scale is clear:
  `drills_screen_test.dart` "no seat paints over the stats strip at 1.3x text" asserts it.

## Release

Android: `tool/release.sh` builds `--split-per-abi`, verifies each APK's signing certificate
(SHA-256 `1abea51c…07eb`, the dedicated `allin-release.jks`) and its `lib/<abi>/` contents, and
names them `allin-<version>-<abi>.apk`. CI (`.github/workflows/release.yml`) does the same on a
`v*` tag and refuses to publish anything not signed with that key. Never publish a universal or
debug-signed APK. iOS builds from source (no signed distribution).

Commits are authored as the user only — no Claude attribution trailers.

## Deliberate copy changes from the desktop

Lesson, coach and About text is ported verbatim. Every intentional wording change is in this table;
there are no others, and adding one without a row here is a defect. Four rows exist because the
desktop copy describes a mouse the phone does not have; one because it describes desktop/web
platforms; three because it names a screen, a layer-3 label or a precision that does not exist on
the phone; one is the hand log, which the desktop writes in the third person and in chips; two cover
the results card's account of a multi-pot hand; two carry the **Busted bots** setting, which was
added to both editions at once; and three carry the coach's expert layer, its outs and its bot
reads, which were rewritten on both editions together.

| Where | Desktop | Mobile | Why |
|---|---|---|---|
| Reset confirmation (Stats and Settings) | Deletes stats, decisions, reads and saved hands only | Lists every app-data category, active table and first-time setup; explains the limited backup contents | Reset now means a fresh install, including drills, study, notes, preferences and onboarding |
| Lesson `position` | "(Hover the dotted terms for a definition…)" | "(Tap the dotted terms for a definition…)" | No mouse |
| Lesson `hud-reading` | "Hover a bot's HUD in the game…" | "Tap a bot's plate at the table…" | No mouse; §4.2.2 moved the 9-max HUD into P6 |
| Lesson `cheat-sheet` glossary | "Every term below is also hoverable wherever it appears in a lesson." | "Tap any dotted term wherever it appears in a lesson to see this definition." | No mouse |
| About · "How to use it" bodies | "click the eye" · "Hover any dotted term" | "tap the eye" · "Tap any dotted term" | No mouse (the only two permitted edits to those four bodies, §9) |
| About · "Good to know", tech stack, roadmap, download tiles | "(SQLite on desktop, browser storage on the web)" · a React/Tauri stack sentence · roadmap rows for desktop auto-update and PWA install · "Play online" / "Download desktop" tiles · a GitHub release check | "(everything is stored on this phone)" · "Made with Flutter and Dart." · roadmap rows for "Hand-history import from more sites" and "Share a hand as an image" · tiles cut · a "Rate All-In" row | §15.5: the platform sentences are false on a phone and the two tiles/update check are not meaningful in a store build. The honesty bullets — play-money, heuristics not a solver — are untouched |
| Read-accuracy leak line — `stats_copy.readAccuracyLeak`, and the same sentence as Home's coach note (`home_copy.coachReadLine`) | "…practise with Guess & Peek, or try the Range-Building exercise in Study." | "…tap the eye on a seat during a hand to practise, or open the Range-Building Drill in Study." | The desktop names two things no screen here is labelled: the flow is the eye on a seat ("Read {name}'s range"), and the lesson is the "Range-Building Drill" |
| Drill feedback row 3 (§5.3, §15.2) | Row label "See the range it was graded against" | Row label "**Expert detail**"; the desktop string becomes the row's first body line, "The range it was graded against:" (`DrillCopy.rangeItWasGradedAgainst`) | Layer-3 labels are identical on every three-layer surface — that is what makes the structure learnable (Principle 3) |
| `fmtNeed` / `fmtNeedTimes` (`lib/engine/format.dart`) | rounds to the nearest **half** — "you need to win about 1 time in 3.5" | rounds to the nearest **whole** — "about 1 time in 4" | TONE.md's layer-1 rule is "chances as counts", and there is no winning one time in three and a half. The half-step reads as a precision a Monte-Carlo estimate does not have and stops the sentence being a picture a beginner can hold; the whole number stays inside the word "about". `docs/port/*.md` still record the desktop's half-step form as the behaviour being ported, and the parity tests pin the mobile rule |
| Lobby §4.1 + P2 Options — `PlayCopy.bustedBotsRow` / `bustedBotsLabels` | no such setting: busted bots always rebuy | "Busted bots [Buy back in ● ][Leave]", with a caption that follows the choice | New setting, added on both editions at the same time (the desktop's own label is "When a bot busts [They buy back in][They leave]"). The engine option is `GameConfig.botRebuy`, default `true`, so a table that does not set it plays exactly as before |
| Seat plate — `SeatPlate.bustedOut` | — | "busted out" in place of the stack line | A seat that has left a play-down table keeps its place on the felt, so it needs to say why it has no chips |
| Coach layer 3 — `evaluateHero`'s `expert` | three fixed lines: how equity was computed, the simulation's precision, and a disclaimer | four short paragraphs of reasoning — what the board did for each set of hands, what their action said, the plan for the next card, and the one thing that would change the answer | Layer 3 was layer 2 said twice, so it taught nothing. The test for layer 3 is now "could a player use this at a table with no screen and no arithmetic" — the precision line moved to the end of layer 2, where a number belongs, and the exploitative-baseline disclaimer moved to About → How the grading works. The desktop has the same change |
| Coach layers 1 and 2 — outs (`lib/engine/outs.dart`) | equity only | the named cards: "only four cards save you — the four 3s make a straight", plus the 2/4-rule line the Study tab teaches | Nobody can run 1,600 simulations at a table; outs are the human form of the same number, and the app already teaches them. The count is measured against the hands opponents would actually hold, and flags a draw to the losing end — which a raw percentage never does |
| Explainer layers — "Show me the math" / "Expert detail" | Hands: math restated the body; Your style: math restated the label; leak lines: expert printed the flag threshold; Today: math restated the body and expert described the streak ring | Hands and Today carry no math/expert layer at all; Your style shows the VPIP/PFR arithmetic and then what to change; the leak lines give real advice for that leak | The layers are optional and an empty one beats a filled one. Filling them with restatements and implementation trivia trains the reader to stop opening the ones that do have something. The desktop shows these as a single tooltip blurb and has no layers to empty, so its style tooltip gained the same advice instead |
| Hand list rows — verdict | A coloured dot | A word: "Mistake", "Thin", "Nice" | "Which of these were my great plays?" is not answerable from a colour you have to decode; the alternative was opening every hand in turn. Desktop has no equivalent list |
| Session debrief + AF blurb — "coached decisions" | "18 coached decisions, 2 flagged…"; AF measured "over coached decisions" | "18 decisions graded, 2 flagged…"; AF "over every graded decision — including sessions you played with the coach switched off" | The coach now runs with the toggle off: "off" means it does not interrupt, not that grading stops. Its verdicts still feed AF, the leak finder and the Review queue, so "coached" described a gate that no longer exists. Changed on the desktop in the same commit, so the two still match |
| "Explain last move" — `readBotAction` (`lib/engine/bot_read.dart`) | one archetype sentence, e.g. "Negreanu (LAG) calls with lots of hands… expect them to call you down with medium ones" | a read built from the street, the action, its size as a share of the pot, the board, and what the sequence proves — with the style as the LAST line, phrased as an adjustment | The old function was handed a `Player` and nothing else, so it could not mention the hand it was describing. Under fifteen hands seen it says so rather than labelling anybody |
| Results card result sentence (§4.12) — `ResultsCopy.potSentence` | "{names} wins with {hand}." for the **first** pot only | the same sentence per pot, and when a hand has more than one, each says which: "Polk wins the main pot with a pair of kings. You win the side pot with two pair." | The desktop named only `potResults[0]`'s winner, so a side pot left "You won the pot" sitting above "Polk wins with a pair of kings" with nothing to say which pot was whose. The desktop card has the same fix |
| Results card + hand log — `ResultsCopy.uncalledBack`, `HandLog` | engine: "{name} gets {n} back (uncalled bet)" | "{name} gets {n} bb back — nobody called it." | The engine string is the PokerStars term; the card and the log say what it means in the words the table just used, and in big blinds like every other number on the phone |
| Hand log — ticker (§4.2), P2 Log (§4.11), the P11 replayer's frames (§7.7) and "copy hand log" | "You raises to 58" · "You folds" · "You wins 88 (uncontested)" · "Hand #3 · blinds 10/20" | "You raise to 2.9 bb" · "You fold" · "You win 4.4 bb (uncontested)" · "Hand #3 · blinds 0.5 / 1 bb" | Below |

**The hand log deviation in full.** `lib/engine` still writes the desktop strings — they are pinned
by the parity tests and shared with the desktop — and `lib/features/play/hand_log_format.dart`
(`HandLog`) rewrites them for display only:

- the hero's verbs become second person ("You fold / check / call / bet / raise to / post SB / win"),
  because the engine's `${p.name} folds` template with a hero named "You" produces "You folds";
- bots keep the third person, and several winners take the plural ("You and Ivey win 26 bb (Pot)");
- every amount is converted to big blinds with `fmtBb` and given a " bb" unit, because every other
  surface on the phone speaks big blinds (§4.4, §4.5, §10.3). Posted stakes — the hand header's
  blinds and antes, and any "posts …" line — keep a second decimal when they need one, so the log
  says "ante 0.25 bb" like the lobby rather than `fmtBb`'s rounded "0.3";
- lines with no player and no chips (street deals, the §14 ticker overrides) pass through unchanged.

| Session summary, empty session | "No coached decisions this session — the EV Coach was off." (always) | Same sentence only when the coach really was off; with the coach on it reads "No decisions to grade yet — the EV Coach had nothing to weigh in on this session." |

The last row is a correctness fix, not a style change: DESIGN.md §4.13 pins the original string, but
it asserts a reason the user can disprove in one tap when a session ends with the coach on and no
decision yet graded.

Any further deviation from the desktop wording needs a row here.


## Replay equity and public opponent inference

The mobile bot policy now intentionally diverges from the desktop. Card encoding,
evaluation, equity enumeration, rules and hand-history formats retain their independent
regression suites. `test/fixtures/lockstep_bots.txt` now pins the **mobile policy** across
four seeded table configurations; regenerate it only for deliberate policy changes with
`ALLIN_UPDATE_BOT_FIXTURE=1 flutter test test/engine/lockstep_test.dart`.

**Facing a re-raise is priced, not looked up.** `engine/evaluate.dart` prices fold / call /
4-bet in chips and the brain picks between them; `test/engine/bot_brain_ref.dart`'s seven
`P7*`/`P8*` entries therefore come from this engine (`dart run tool/regen_bot_ref.dart`),
not from the desktop generator, and the desktop still has the old policy. The reason is a
measured leak: re-raises are looked up as `myPosition_vs_raiserPosition`, every one of
those 15 charts is "defender versus an **earlier** seat", and the brain skips charts
entirely once the bet passes 4.5bb — so there was no book for the spot and the fallback was
to fold. Across 769 logged hands the bots folded 94.5% of the time to a 7bb 3-bet, took 93%
of 3-bets uncontested, and never adjusted. The same absence of arithmetic had a bot fold for
12 chips into a pot of 534.

Four invariants hold this down, each with a test that failed once:

- **Folding is the zero.** Chips already in the pot never enter the comparison, which is
  what makes the fold-for-12-into-534 unchoosable without a rule about small bets.
- **Equity is measured against everyone still in**, not the raiser alone — using the
  raiser's range in a multiway pot had bots calling 125bb with 83o into three players.
- **The mixing band is tied to the size of the decision**, never a share of the pot: as a
  pot share it grew to hundreds of chips facing an all-in and a call worth −900 counted as
  "close enough to mix", which is how a bot called 157bb with J2o.
- **A 4-bet is a bluff and answers to the bluff bandit**, not to fold equity alone. Pricing
  it on fold equity opened an ungoverned bluff channel and pre-flop all-ins doubled.
- **The equity estimate is seeded** (`hashSeed` of the spot), never handed the caller's
  generator. This is the only pre-flop decision that runs a Monte Carlo, and the reference
  fixtures pin pre-flop decisions by holding the generator at a constant — which makes a
  sampler fed from it degenerate: it draws the same index every iteration and returns a
  number that tracks the pinned constant instead of the hand. The symptom was a *bigger*
  3-bet getting called more often than a smaller one.
- **A re-raise past 12bb needs the hand, not the read.** This same branch answers 4-bets and
  5-bets, and each priced re-raise is 2.2x the last, so three of them compound into a
  pre-flop jam. Requiring real equity (>0.72) that deep took pre-flop all-ins from 38 per
  3000 hands back to 2.
- **The pot handed to the evaluator is the pot this seat can WIN**, not the pot on the table.
  When a bot cannot cover a re-raise, `legalActions` caps `callAmount` at its stack and the
  engine returns the raiser's excess uncalled, so those chips were never winnable. Passing
  the full pot priced the call above zero in clearly negative spots and short stacks called
  off their last chips with 72o.
- **A caller matches the raise minus what the raiser already owed.** `raiseEv` counted the
  caller as putting in the full cost, but they already have the current bet in: facing a
  3-bet to 160 after owing 110, they add 192, not 302. The inflated called pot made a 4-bet
  outrank a call across a band of equities where the same arithmetic says call.
- **Nobody folds to a bluff when somebody is already all-in.** `fieldFoldProbability` returns
  0 for an all-in opponent, so the whole field product collapses. The desktop's
  `allFoldChance` lacked this and its 0.02 floor credited fold equity against a player
  contesting regardless, which had bots 4-betting 72o into a standing all-in.
- **The mixing band is denominated in the winnable pot too.** Sized off the table pot it grew
  precisely where part of that pot cannot be won, so a short stack got a *wider* licence to
  mix in a losing call than a deep one, and called off with Q3o. Everything in the comparison
  has to be denominated in the same pot.
- **A call that puts you all-in realises its full equity.** Realisation discounts future
  streets you might be outplayed on; with nothing behind there are none, so it sees all five
  cards and collects its whole share. `realisation` now blends to 1 as stack-to-pot goes to
  0. Pricing those calls at 0.72 understated every one of them by 28%, and nothing showed it
  because the band was wide enough to take the call anyway — narrowing the band exposed it
  immediately, as a shove-every-hand maniac going from losing to +1736bb.

Both engines run the heads-up equity arm at **600 iterations, deliberately equal**. The
`eq > 0.58` 4-bet gate sits inside this sampler's own noise: at 300 iterations the standard
error is about 2.9%, so a hand whose true equity is 0.574 clears or misses the gate on the
draw rather than on its merits. They were 300 and 450, which is how the same spot 4-bet on
one engine and not the other.

All-ins, counted properly. The figure quoted through v0.9.2 was all-in *actions* per hand,
which counts the bet and the call that answers it as two. By hands, 4.1% contained a
post-flop all-in then and 4.6% do now, which over 3000 hands is the same number give or
take 0.4 (`dart run tool/_allin.dart`). Looking at each one settled what they are: 237 of
242 are made with less than the pot behind, into pots already 110 to 170 big blinds deep.
3-bet pots are a tenth of hands and nearly two thirds of the all-in actions.

Were they right? Priced on the cards that were really out, over 12,000 hands
(`dart run tool/_allin.dart 1000`):

| all-in call on the | calls | the price needs | caller believes | caller has | won per call |
|---|---|---|---|---|---|
| flop | 75 | 22% | 48% | 40% | +36 big blinds |
| turn | 117 | 17% | 48% | 38% | +42 |
| river | 119 | 18% | 50% | 24% | +14 |

Every street pays — 77 big blinds per 100 hands between them — and on every street the
hands folded to a shove would have lost by calling. **The stack-off decisions are not the
leak, and how often stacks go in has not changed.** What changed is the range model in
front of them, and with it what the bots lose on thin calls. The river call is the least
sure of the three: the caller believes twice what it has, and the calls made believing 20%
to 50% won 12% of the time against a price of 17%. That is the bet-size remainder below,
showing up where the money is deepest.

This paragraph first said an all-in call "needs 15 to 23% and the caller believes about
46%", and the v0.10.0 commit message turned "believes" into "has". Believed was all the tool
measured. It also took a call to be all-in only when the caller had put nothing in on that
street yet, which missed every bet-then-call-the-shove — 17 of the 104 calls in 3000 hands.
It now reads an all-in off the stack, checks itself against the engine's own flag after
every action and stops if they disagree, and prices each call on the real cards.

A version of this work did cut all-ins in single-raised pots by half, and that was a
symptom rather than a result: its flop bluff prior was 16% when a real flop bet is no-pair
25% of the time, so bots were over-folding flops and fewer pots grew. With the prior where
the evidence puts it the flop is played accurately and those pots come back.

**The desktop is behind.** `../poker` has the priced pre-flop branch as of its v1.8.1, but
not the winnable-pot mixing band, the all-in realisation fix, or the three regression tests
added in v0.9.2 (roll-oscillation, 4-bet depth, short-stack call-off) — and it has none of
the post-flop work above, because it has no public opponent model to apply it to: it reads
ranges with `narrowRange` and the stored bot ranges. Bringing it level means porting
`opponent_model.dart` first.

The desktop at `../poker` carries the rest of the policy, measured with its own probes
(`scripts/_probe.ts`, `_table.ts`, `_threebet.ts`, `grade_bots.ts`): fold-to-3-bet
73.4% → 47.3%, 3-bets taken uncontested 49.7% → 2.8%, and the EV left behind per fold in the
"facing a re-raise" bucket 0.38bb → 0.23bb. Hand for hand at a good price the two engines now
agree exactly — TAG 16%, LAG 13%, Nit 19%, Station 5%, and 63% for every archetype on the
cold call. Getting there needed one correction the desktop needed on its own: its
`opponentRange` took the pre-flop role from `aggressorPreflop`, which the engine overwrites
on every pre-flop raise, so the 3-bettor was modelled with an OPENING range and the opener
with a re-raising one. Because only bot moves store a range, that was the live path every
time the human 3-bet — the exact spot the range cap was widened for, which the inversion had
made inert.

- `engine/replay_equity.dart` takes a frozen map of recorded hole cards, live seat IDs and
  only the selected frame's board. Known folded cards are dead; unknown folded cards are
  marginalized. It enumerates flop/turn/river runouts, samples 12,000 pre-flop runouts, and
  divides tied outcomes equally. Missing live cards or invalid/duplicate cards yield no
  percentages. One surviving player has 100% regardless of whether cards were recorded.
  These are showdown shares among remaining players, not monetary side-pot equities or
  predictions of subsequent folds.
- `ReplayBroadcast` runs through `services/equity_service.dart` off the UI isolate. At most
  one replay job runs per route; rapid scrubbing replaces the pending request, obsolete
  results never paint, and a 40-entry route-local cache avoids repeating board calculations.
  The switch hides percentages and restores player-view card visibility. Actual folded
  cards are never displayed just because they were available for dead-card removal.
- `engine/opponent_model.dart` consumes `ObservedAction` records captured before each move
  changes the pot. No opponent hole cards, internal Peek ranges, archetypes, dials, private
  bluff flags or future deck cards are inference inputs. All seats watch the same public
  evidence, including bot-versus-bot actions.
- Each `Player.memory` stores decaying successes/opportunities for folds by street, sizing
  bucket, heads-up/multiway context and aggressor. The pair-specific estimate borrows from
  other opponents' contexts without counting the same observations twice. Showdown weak
  aggression is assessed on the board **when the wager happened**, only for actual showdown
  contenders; end-of-hand learning reveals from folded seats never count as observations.
  Showdowns are a selected sample, so their influence has a strong prior and a cap.
- Pre-flop reads shrink toward neutral priors with their own opportunity counts. After the
  flop, `readRange` gives every hand a player could hold a weight, updated once per action
  in the order they happened — see "Reading a range from an action" below. Checks retain
  traps and aggression retains bluffs. These are heuristics, not GTO guarantees.
- Bluff attempts must clear a conservative expected-value gate using every remaining
  opponent's estimated fold response. All-in players cannot be bluffed out. Calls use pot
  odds (capped to the caller's eligible contributions) and future-street realization; small
  exploratory calls are confined to a two-percentage-point band near break-even. The
  existing archetypes, difficulty settings and own-bluff reward policy remain in effect.
- Memory decays by .96 at the start of each hand and resets with a new table. Snapshots
  add optional `opponentMemory`, `observations`, `aggressorPreflop` and `bluffedThisHand`
  fields; legacy snapshots default to empty memory/contexts. No SQLite migration is needed.

### Reading a range from an action

One idea, applied to every bet, call and check:

> **How often does THIS hand take that action = how often the player takes it at all × how
> much more this hand does than their average hand — capped at 1.**

The frequencies are learned from public play (`betFrequency`, `foldRate`), the bluff share
from showdowns (`weakRate`), and the shapes are fixed functions of hand strength.

- **A bet** has two parts that share no hands. Hands with something made bet for *value*,
  more readily the stronger they are and more sharply so for a bigger bet. Hands with
  nothing made — no pair of their own; a draw or air — are the *bluffs*, draws first. Each
  part is normalised over the range and they are mixed by the weak rate, so the weak rate is
  exactly the share of this player's bets made without a hand.
- **A showdown scores a bet by the same test** (`_noMadeHand`). That is what makes the
  learned rate usable: an earlier version scored "under half to beat a random hand", which
  is a different set of hands from the ones the model spent the share on, and a player
  shown bluffing 58% of their river bets was read at 22% — what an unknown player's bets
  hold anyway. The no-pair share of a modelled bet now tracks the learned rate within five
  points at every size and level.
- **A check is the bet that did not happen** — the exact complement, by the same frequency.
  Against somebody who bets most of their good hands it caps the range hard; against
  somebody who rarely bets it says almost nothing.
- **A call** is the top of the range by strength, with draws let in, reaching as far down as
  the player's own continue frequency: a call from somebody who folds two times in three is
  a hand, and a call from a station is very nearly nothing. It is read against how the
  player *plays* (`foldRate`), not against whether they could fold right now
  (`foldProbability`, zero for somebody all-in) — or the calls of a player who has since
  shoved tell you nothing, and their range comes back half missed hands.
- **The cap is the point.** A player who takes an action nearly every time cannot be doing
  it only with their best hands, so the strong end fills up and the rest of the range is
  pulled in until the frequency is met. That is how a relentless bettor gets read as wide
  without one showdown.

It replaced three unnormalised multipliers, and this is what was wrong with them:

- A bet multiplied a hand's weight by `floor + (1 - weak) * strength^k + weak * bluff`. A
  bigger bet raised `k`, which shrank the value term for every hand while the bluff term and
  the floor stood still — so **a pot-sized bet was modelled as more bluff-heavy than a
  half-pot one**. Over 3000 hands a large turn bet was read as 33% weak hands when it was 7%.
- A check multiplied by `0.9 - 0.35 * strength`, which barely moved anything: a river
  checker was modelled at 0.49 strength when real ones average 0.38.
- The list handed to the equity engine used twelve levels with a floor of one copy, so a
  hand at 2% of the heaviest weight was dealt in at 8% — and after a bet it is the many
  weak hands that sit down there.

The consequence, which no win rate showed: facing a turn or river bet, a bot that called
believed it had about 50% and had about 36%. Calls were profitable on average, because the
price was lower still, and **lost 73 big blinds per 100 hands at the margin** — the calls
where it believed it had under 20 points to spare. Those calls now make 18 instead, and
every bucket of folds is still correct to have folded (`dart run tool/_truth.dart`). After
a call or a check the model's range matches what players hold to within a few points — a
river caller has two pair or better 79% of the time and is modelled at 75%, a river checker
has no pair 20% of the time and is modelled at 19% (`dart run tool/_model.dart`). A bet
taken whole is read right as well: the hand the bettor really holds sits in the middle of
the range modelled for them on every street. Its *size* is not, and that is the first of
the known remainders below.

### How often a player folds

`foldProbability` is what a bet's price asks for, times how this player answers prices.

- **The shape is the price.** A bet of *b* into *P* needs the folds to come `b / (P + b)` of
  the time before betting any two cards shows a profit: a quarter of the time to a
  third-pot bet, half the time to a pot-sized one. A crowd is asked for more.
- **The level is the player**: the folds they have made, over the folds every price they
  have faced asked for. One number, moved by every bet they face, then the same again per
  street and held to the overall level until half a dozen bets on that street say otherwise.
- The exact street-and-size spot still refines it, as before, on top.
- **Everybody folding is each fold in turn**, each with one fewer player still in — the last
  to answer is heads-up against the bet, which is how their fold is recorded.

It replaced `0.45 + (fraction - 0.6) * 0.12`, which said 42% to 50% for everything while the
truth ran from 25% (a small flop bet) to 76% (a large turn bet). A player meets any one
street-and-size spot about once in 250 hands, so the table of contexts never learned and
**the prior was the model**. Predictions are now within seven points of what happens in
every street-and-size bucket but one: large river bets, predicted to fold 76% and folding
86%.

The level is deliberately **not** fitted per street. An earlier version was, to the rates
measured in self-play, and it was wrong within the hour: the moment the bots acted on it
they bet differently, the callers answered, and those rates were gone. What a price asks
for does not move; what a player does about it is learned.

### A value bet is priced against what calls it

"Bet when equity is over 0.6" measures a hand against everything the other player could
hold, and a bet is not played against that. With ranges read accurately, bottom pair became
60% against a range of mostly missed hands, and was bet "for value" into the only hands that
beat it. `beatsChecking` asks instead whether the bet is worth more than showing the hand
down: how often they fold, and the equity against the hands that do not
(`RangeRead.continuing`). A hand that fails it is a hand to show down — it may still take
the small flop bet; it is not turned into a bluff.

**Heads-up only**, where it is exact: both equities come from the same per-hand table.
Against several players the honest version is a sum over *who* calls, and pricing only
"everybody folds" against "everybody calls" charged a hand the equity of facing all of them
while paying it for one — a set against three players failed it and checked. Multiway
keeps the plain rule, where equity against every range at once is already the conservative
number.

That is the **only** part of the bet-or-check decision that is priced, and the reason is
recorded here because the obvious next step was tried and is a trap. A version that priced
check and three bet sizes against each other, one street at a time, was built and rolled
out (`dart run tool/_rollout.dart`):

| | rules + bandit | every bet priced |
|---|---|---|
| bets when checked to, turn | 37% | **83%** |
| bets over 85% of the pot | 23% | 68% |
| hands reaching showdown | 14.8% | 8.3% |
| all-in actions per hand | 7.5% | **11.7%** |
| a strong hand bet, against checking it | −1.6 big blinds | **−10** |

(All-in actions as `tool/_allin.dart` counted them at the time, which left out a call by a
player already invested on that street. Both columns are on that count; counted fully the
left one is 8.1%.)

Every one of those numbers is correct for a player maximising chips one street at a time
against a table that folds too much, and the table they add up to is one nobody would
recognise. Pricing a single street cannot see that opponents adapt, that later streets
exist, or that a check induces. The bluffing bandit can: it learns how often to fire from
the chips bluffs actually return, which contain all three, and it is bounded by who the
seat is. Its inputs were wrong; it was not. **Do not replace it with a one-street EV
comparison.**

### One pass per hand, not one per question

Heads-up, `equityPerCombo` works out the hero's equity against each hand the other player
can hold once, and equity against the range — or against any re-weighting of it — is a
weighted average of that. It is exact on the turn and river with the real weights, where
the replicated list rounded them and was enumerated once per duplicate. Bot decisions run on
the UI isolate, so this matters: a turn decision went from 8.9ms mean and 77ms worst case to
under 3ms and about 15ms on the development host (`dart run tool/_latency.dart`). Multiway still goes
through the replicated lists, whose length is bounded.

### What comes out of the brain is always legal

Every branch sizes a bet by clamping it between the least and the most a seat may put in,
and when the seat cannot raise at all those are the same number and the "raise" is a call.
With a stack no bigger than the amount to call, an opening raise came out as `raise 20`
facing a bet of 20; the engine took it and recorded an all-in call as a raise — the caller's
pre-flop-raise count went up, they became the aggressor everybody else read as having
opened, and the hand history said "raises to 20". It was pinned that way in the short-stack
transcript fixture.

`decideBot` now passes whatever a branch chose through `_legal`: a bet or raise that is not
allowed becomes the call it amounts to, and a size outside the limits is brought inside
them. It is fixed at the boundary rather than in the branch that did it so that no branch
can. A fuzz in `bot_brain_test.dart` holds it there — every table shape from heads-up to
nine-handed, stacks down to a blind and a half, antes on and off, with one seat making
arbitrary legal moves at arbitrary sizes — and is what found it.

### Measuring the bots

The tools that found all of the above, each of which answers a question the win rate
cannot:

| tool | question |
|---|---|
| `tool/_truth.dart` | Is the equity a bot acts on true, and what do its folds and calls win against the real cards — by how sure it was, and by the size of the bet it faced? |
| `tool/_model.dart` | Do the ranges, bet frequencies and fold frequencies the model infers match what players hold and do, and where in the modelled range does the real hand sit? |
| `tool/_rollout.dart` | What was each bet-or-check choice worth, played out to the end of the hand? |
| `tool/_exploit.dart` | Can a strategy with no card-reading in it beat the table? |
| `tool/_allin.dart` | Which hands go all-in, at what stack-to-pot ratio, and what did the calls win against the real cards? |
| `tool/_latency.dart` | How long does a decision take, by street? |

`tool/_exploit.dart` is the counterweight to the range model. Reading bets as strong makes
bots fold more, and a table that folds more can be run over by somebody who simply bets.
Ten such strategies are in it and none shows a profit over 9,600 hands each
(`dart run tool/_exploit.dart 400 24`):

| strategy | big blinds per 100 |
|---|---|
| bets every time it is checked to | −38 ± 2 |
| opens every hand and fires every street | −412 ± 31 |
| overbets every river | −275 ± 18 |
| checks its monsters twice, then bets the river for value | −104 ± 17 |
| sane opening range, then barrels turn 60% / river 50% with any two | −23 ± 7 |
| the same, barrelling a third of the time | −17 ± 10 |
| the same, betting the flop and giving up | −17 ± 8 |
| sane opening range, then barrels turn 60% / river 50% at the size of the pot | −24 ± 8 |
| the same, barrelling a third of the time | −11 ± 10 |
| bets the flop, checks the turn, pots the river a third of the time | −8 ± 9 |

The ones that pick their spots are the ones to watch, and they are close: each wins a
quarter to two fifths of single 400-hand sessions. The last two are within about one
standard error of break-even, so what this table says about them is that they have not been
shown to win — not that they lose. They are the pot-sized ones, and that is not a
coincidence: see the first remainder. Do not read the tool's default eight seeds for a
number near zero.

Against the previous model the half-the-time barreler lost 39 ± 11 and it loses 23 ± 7 now.
Those overlap, and the direction is what you would expect: a table that no longer pays off
value bets is a little kinder to a bluff. For a while it was much kinder — that barreler was
down to losing 14 — and the cause was the mismatch described above, a learned bluff rate
that could not recognise a bluffer once shown one. That number is why the mismatch was
worth finding, and why this tool is run after any change to how a bet is read.

Known remainders:

- **The size of a bet is read badly, and it is the biggest thing left.** A bet taken whole
  is read right; split by size it is not. Where the bettor's real hand sits in the range
  modelled for them — 0.50 is a true read, higher is a player stronger than the model
  thinks — over 12,000 hands (`dart run tool/_model.dart 1000`):

  | | flop | turn | river |
  |---|---|---|---|
  | a large bet, over 85% of the pot | 0.72 | 0.65 | 0.64 |
  | a medium one | 0.51 | 0.38 | 0.42 |
  | a small one, 40% of the pot or under | 0.35 | rare | rare |
  | an all-in, whatever its size | 0.63 | 0.57 | 0.64 |

  The model separates sizes less than play does: a large flop bet is two pair or better 54%
  of the time and is modelled at 27%. What that costs is in the calls. A bot calling a
  large bet believes about 54% and has 20% on the flop, 19% on the turn and 28% on the
  river, and those calls lose on every street — about 23 big blinds per 100 hands between
  them on `tool/_truth.dart`'s accounting, which is exact on the river (6 of the 23) and
  ignores the streets still to come before it. The same calls of a medium bet are within
  five points of true on every street. This is also all of the "river calls run optimistic"
  an earlier version of this list carried: a medium river bet is called believing 52% and
  having 51%, a large one 56% and 28%, a shove 50% and 24%. The margin buckets hid it by
  pooling the three.

  **The model is not the place to start.** The cause is across the table, in the bots' own
  sizing: bluffs go in at 60–70% of the pot and the pot-sized bets are nearly always
  monsters. So a big bet from a bot is a tell, the model half believes it, and the half it
  does not believe is what pays off. Teach the model to believe it fully and the bots fold
  correctly to each other — and to anybody who bets big with nothing, which the three
  pot-sized strategies in the table above say is nearly a winning play already. That last
  part is a prediction, not a measurement; those three rows are the measurement to make
  after any change here. The order that should work is the sizing first — big bets get
  their share of bluffs, sized like the hands they stand for — and then reading each size
  by how often that player makes it, which is this model's own idea applied to the size as
  well as to the bet.
- **The bet ladder is still rules, and the table has moved under it.** Rolled out, betting
  a strong hand runs about 1.6 big blinds behind checking it (it has measured between 1.6
  and 2.7 as this work went in), and a weak hand that checks would gain up to 1 by betting:
  opponents fold to bets and bet when checked to, and the ladder bets its monsters
  regardless. Making the slowplay frequency answer to how often the opponent bets when
  checked to is the next step, and it moves in the safe direction — fewer bets, not more.
- **Fewer showdowns**: 14.8% of hands, from 18.1%. Bets get more folds because they are
  believed, and bluffing rises only as fast as the bandit learns it pays.
- **The stored hand's coach notes are still taken when the hand finishes.** A verdict that
  comes back later reaches the hand's dot in the list but not the notes saved with it.

### Full reset lifecycle

`AppRuntime` owns the entire provider scope. Both Data screens call `resetAppProvider`.
Reset retires the old preferences lease, unmounts the scope (cancelling session timers and
coach work), drains outstanding preference writes, and retires the old SQLite handle.
A fresh handle clears all five data tables and resets their sequences in one transaction;
all `allin.*` preferences are removed. A new scope then reads defaults and shows onboarding.
Old database handles and preference leases reject late saves. Failures show a retry screen.
Backup restore retains its narrower stats/history semantics and is not a factory reset.

Hand-over results always open expanded; fast Next-hand taps no longer hide reveals.
Coach verdict haptics belong to `SessionNotifier._pushReview` only. The chip renders a
review without emitting feedback, so rebuilding or moving it as bots act stays quiet.


### Hand predictions versus estimated ranges (0.8.2)

P7 now saves a prediction before reveal, one per session/hand/opponent/street. Reopening
restores that immutable selection and the range estimate at submission. New hands and new
sessions cannot reuse its result. `HandReadsNotifier` resolves pending predictions only at
hand-over, using `cardsToLabel` on revealed cards. AKo includes AhKs; AKs does not. The picker
predicts hand types, not exact suits. Folded cards hidden by realistic reveal remain unscored;
unfinished sessions are abandoned, never counted as misses. Restart reconciles pending reads
with the saved session. Preference writes are ordered and use the reset-aware storage lease.

The reveal leads with “Read saved”, “Called it”, “Read hit” or “Read missed” plus selection size.
The estimated range comparison is an optional disclosure with neutral labels; its F1 score is
still persisted as a legacy `GuessRecord`, but displayed as **Range overlap**, not hand accuracy.
Home and Stats copy no longer equate low overlap with a failed actual-hand prediction.

`allin.hand_reads.v1` retains up to 500 completed predictions plus pending ones. Stats shows
revealed hits, mean selection size, single-hand outcomes and the latest 20 detailed reads. A
broad hit is never labelled “Called it”. Hidden/abandoned reads are excluded from hit counts.
All predictions are removed by full reset. They are device-local and are not included in the
existing stats/history backup format (the reset backup disclosure states this).

This supersedes DESIGN §4.9’s graded Peek headline and empty-on-reopen rule and §4.12’s
percentage badge. Existing study range drills keep their chart-based grading.
