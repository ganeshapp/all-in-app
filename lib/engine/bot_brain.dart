/// Bot decision policy — ported 1:1 from the desktop `src/game/botBrain.ts`.
///
/// Preflop: the real 100bb baseline charts (`lib/data/preflop_charts.g.dart`)
/// drive open / 3-bet / call / fold, with each archetype applying principled
/// deviations (Nit continues tighter, Station calls wide but rarely raises,
/// LAG adds bluffs) — bots are exploitable BY DESIGN, never absurd: premiums
/// never fold preflop, junk never stacks off cold.
/// Postflop: Monte-Carlo hand strength (small synchronous sims) combined with
/// the archetype's aggression and "stickiness" knobs. Also returns the
/// perceived range it is representing, which the store records for the Peek
/// feature.
///
/// Randomness is injected: every `Math.random()` draw of the desktop becomes
/// `rng.nextDouble()` on the [Random] passed to [decideBot] (and the same
/// generator feeds the unseeded equity samples), so tests are deterministic.
library;

import 'dart:math';

import '../data/preflop_charts.g.dart';
import 'archetypes.dart';
import 'cards.dart';
import 'equity.dart';
import 'evaluator.dart';
import 'format.dart';
import 'hand_engine.dart';
import 'notation.dart';
import 'prng.dart';
import 'evaluate.dart';
import 'profile.dart';
import 'opponent_model.dart';
import 'ranges.dart';
import 'types.dart';

/// Preflop multipliers per archetype (desktop `PreflopDials` / `DIALS`).
class PreflopDials {
  const PreflopDials({
    required this.open,
    required this.threebet,
    required this.call,
    required this.limpWide,
  });

  /// Multiplier on RFI frequencies (only actually applied for LAG).
  final double open;

  /// Multiplier on 3-bet frequencies.
  final double threebet;

  /// Multiplier on calling frequencies.
  final double call;

  /// Limps playable-but-not-opened hands when cheap.
  final bool limpWide;
}

const Map<Archetype, PreflopDials> kDials = {
  Archetype.tag: PreflopDials(
    open: 1.0,
    threebet: 1.0,
    call: 1.0,
    limpWide: false,
  ),
  Archetype.lag: PreflopDials(
    open: 1.3,
    threebet: 1.6,
    call: 1.15,
    limpWide: true,
  ),
  Archetype.nit: PreflopDials(
    open: 0.7,
    threebet: 0.55,
    call: 0.8,
    limpWide: false,
  ),
  Archetype.station: PreflopDials(
    open: 0.45,
    threebet: 0.3,
    call: 1.6,
    limpWide: true,
  ),
};

/// The share of hands each archetype designates as bluffing hands.
///
/// Scaled at the table by how foldable the field actually is, so these are the
/// rate against an ordinary opponent, not a floor. The spread is the point: if
/// a Nit bets, you should believe it, and if a LAG bets you should not.
const Map<Archetype, double> kBluffHands = {
  Archetype.tag: 0.3,
  Archetype.lag: 0.45,
  Archetype.nit: 0.12,
  Archetype.station: 0.06,
};

/// Hands that never fold preflop, whatever the price.
const Set<HandLabel> kPremium = {'AA', 'KK', 'QQ', 'AKs', 'AKo'};
const List<HandLabel> kPremiumList = ['AA', 'KK', 'QQ', 'AKs', 'AKo'];

/// Labels a chart plays at least [min] of the time (perceived-range lists),
/// in chart key order.
List<HandLabel> chartLabels(Map<String, num> chart, double min) {
  final out = <HandLabel>[];
  for (final e in chart.entries) {
    if (e.value >= min) out.add(e.key);
  }
  return out;
}

class BotDecision {
  const BotDecision({required this.action, required this.range});

  final Action action;

  /// Perceived holding range (grid labels). null = leave stored range unchanged.
  final List<HandLabel>? range;

  @override
  String toString() => 'BotDecision($action, range: $range)';
}

/// How a postflop action narrows the stored range (desktop `"aggro" | "call" | "check"`).
enum NarrowKind { aggro, call, check }

final List<HandLabel> _allLabels = allLabels();

/// `Math.round(Math.max(lo, Math.min(hi, x)))` with JS rounding.
int _clampInt(num x, int lo, int hi) =>
    jsRound(max(lo, min(hi, x)).toDouble()).toInt();

List<HandLabel> _setDiff(Iterable<HandLabel> a, Set<HandLabel> b) {
  final out = <HandLabel>[];
  for (final x in a) {
    if (!b.contains(x)) out.add(x);
  }
  return out;
}

Action _betOrRaise(TableState s, int to) =>
    s.currentBet == 0 ? Action.bet(to) : Action.raise(to);

const Map<String, num> _emptyChart = {};

Map<String, double> _bbVsSbThreebet() => kVsRfi100['BB_vs_SB']!['threebet']!;

/// Bot decision plus the range it's representing. The stored range is
/// guaranteed to contain the bot's actual hand whenever it continues —
/// mixed-frequency actions would otherwise "prove" impossible holdings
/// and corrupt Peek grading and the coach.
/// The hands an archetype actually plays from a seat.
///
/// The archetype table advertises a VPIP and a PFR. Those numbers used to be
/// decorative: play came from multipliers on the baseline chart, which
/// compressed all four archetypes into roughly the same tight player — a
/// "calling station" that folded 79% of its hands, and a table where only a
/// quarter of hands saw a flop. That is the real reason a loose player could
/// farm this table: three hands in four were being handed over before the flop.
///
/// So the advertised numbers are the contract now. The chart still decides the
/// SHAPE — which hands are worth playing, in what order — and the archetype
/// decides the WIDTH. A Nit and a Station playing from the cutoff want the same
/// hands at the top; they disagree about where to stop.
final Map<String, _OwnRange> _rangeCache = {};

class _OwnRange {
  const _OwnRange(this.open, this.play);
  final Set<HandLabel> open;
  final Set<HandLabel> play;
}

int _combosFor(HandLabel label) =>
    label.length == 2 ? 6 : (label.endsWith('s') ? 4 : 12);

const List<Position> _kAllPositions = [
  Position.utg,
  Position.mp,
  Position.co,
  Position.btn,
  Position.sb,
  Position.bb,
];

final double _kMeanPosMult =
    _kAllPositions.fold<double>(0, (a, p) => a + positionMultiplier(p)) /
    _kAllPositions.length;

_OwnRange _rangesFor(Archetype archetype, Position pos) {
  final key = '${archetype.name}|${pos.name}';
  final hit = _rangeCache[key];
  if (hit != null) return hit;

  final cfg = kArchetypes[archetype]!;
  // The positional multipliers average 0.86, not 1, so using them raw shaves
  // a seventh off every advertised number. Normalise so the advertised VPIP is
  // what the archetype plays ACROSS the orbit, with position spreading it.
  final mult = positionMultiplier(pos) / _kMeanPosMult;
  final chart = kRfi100[pos.label] ?? kRfi100['SB']!;
  // chartWidth is a fraction of all 1326 combos, not a percentage.
  //
  // The chart is a RAISE-FIRST-IN range — conditional on nobody having opened
  // yet — while the archetype's advertised PFR is over every hand dealt. They
  // are not the same quantity and must not be compared: capping the chart by
  // `pfr * mult` was doing exactly that, and it quietly tightened the TAG
  // below its own baseline chart. So the chart sets the opening width and the
  // archetype only scales it by how much more or less it likes to raise.
  var openPct =
      chartWidth(chart) * 100 * (cfg.pfr / kArchetypes[Archetype.tag]!.pfr);
  if (openPct < 2) openPct = 2;
  if (openPct > 70) openPct = 70;
  var playPct = cfg.vpip * mult;
  if (playPct < openPct) playPct = openPct;
  if (playPct > 85) playPct = 85;

  // Candidates: chart hands first, strongest-and-most-often-opened first,
  // then everything else by raw strength once the chart runs out.
  final strength = strengthRankMap();
  int rank(HandLabel l) => strength[l] ?? 999;
  final inChart =
      chart.entries.where((e) => e.value > 0).toList()..sort((a, b) {
        final byFreq = b.value.compareTo(a.value);
        return byFreq != 0 ? byFreq : rank(a.key).compareTo(rank(b.key));
      });
  final seen = inChart.map((e) => e.key).toSet();
  final rest =
      strength.keys.where((l) => !seen.contains(l)).toList()
        ..sort((a, b) => rank(a).compareTo(rank(b)));
  final order = <HandLabel>[...inChart.map((e) => e.key), ...rest];

  final open = <HandLabel>{};
  final play = <HandLabel>{};
  var acc = 0;
  for (final l in order) {
    final pct = acc / 1326 * 100;
    if (pct >= playPct) break;
    if (pct < openPct) open.add(l);
    play.add(l);
    acc += _combosFor(l);
  }
  open.addAll(kPremium);
  play.addAll(kPremium);

  final out = _OwnRange(open, play);
  _rangeCache[key] = out;
  return out;
}

/// How wide to defend once the chart has run out of hands.
///
/// A standard defend is roughly the top fifth of hands; against somebody
/// opening most of theirs it has to stretch a long way past that, and the
/// blinds stretch furthest because they are the ones being robbed.
final Map<int, Set<HandLabel>> _defendCache = {};

Set<HandLabel> _defendRangeFor(double defendMult, Position pos) {
  final seat =
      pos == Position.bb
          ? 1.35
          : pos == Position.sb
          ? 1.1
          : pos == Position.btn
          ? 1.15
          : 0.85;
  var pct = 18 * defendMult * seat;
  if (pct < 12) pct = 12;
  if (pct > 62) pct = 62;
  final key = pct.round();
  return _defendCache[key] ??= topPercentRange(key);
}

/// What a decision was based on, for the tools that grade one.
///
/// Hand one to [decideBot] and read it afterwards. Nothing in the app does;
/// `tool/_truth.dart` and `tool/_rollout.dart` do, because the question they
/// ask — was the equity a bot acted on TRUE — cannot be asked from outside
/// without knowing what it believed.
class BotTrace {
  /// The equity the bot believed it had against everybody still in, or null
  /// before the flop.
  double? equity;
}

BotDecision decideBot(TableState s, int seat, {Random? rng, BotTrace? trace}) {
  final inner = _decideBotInner(s, seat, rng ?? Random(), trace);
  final action = _legal(inner.action, legalActions(s));
  final d =
      identical(action, inner.action)
          ? inner
          : BotDecision(action: action, range: inner.range);
  final p = s.players[seat];
  final range = d.range;
  final hole = p.hole;
  if (range != null && d.action.type != ActionType.fold && hole != null) {
    final label = cardsToLabel(hole[0], hole[1]);
    if (!range.contains(label)) {
      return BotDecision(action: d.action, range: [...range, label]);
    }
  }
  return d;
}

/// The action the brain chose, as something the engine's own [legalActions]
/// allows.
///
/// Every branch above sizes a bet by clamping it between the least and the
/// most the seat may put in — and when the seat cannot raise at all, those
/// two are the same number and the "raise" is a call. With a stack no bigger
/// than the amount to call, an opening raise came out as `raise 20` facing a
/// bet of 20. The engine took it, and recorded an all-in CALL as a raise:
/// the caller's pre-flop-raise count went up, they became the aggressor
/// everybody else read as having opened, and the hand history said "raises
/// to 20".
///
/// Fixed here rather than in the branch that did it, so that no branch can:
/// what comes out of [decideBot] is always legal. A bet or raise that is not
/// allowed becomes the call it amounts to, and a size outside the limits is
/// brought inside them.
Action _legal(Action a, LegalActions la) {
  // Putting no more chips in: check if that is free, otherwise give up.
  Action still() => la.canCheck ? const Action.check() : const Action.fold();
  switch (a.type) {
    case ActionType.bet:
    case ActionType.raise:
      // It wanted chips in. Where it cannot raise, the call is what is left
      // of that; a bet where only a raise is possible (or the reverse) is the
      // same intent under the other name.
      if (!la.canBet && !la.canRaise) {
        return la.canCall ? Action.call(amount: la.callAmount) : still();
      }
      final to = _clampInt(
        a.amount ?? la.minRaiseTo,
        la.minRaiseTo,
        la.maxRaiseTo,
      );
      final type = la.canBet ? ActionType.bet : ActionType.raise;
      if (type == a.type && to == a.amount) return a;
      return type == ActionType.bet ? Action.bet(to) : Action.raise(to);
    case ActionType.call:
      if (!la.canCall) return still();
      return a.amount == la.callAmount ? a : Action.call(amount: la.callAmount);
    case ActionType.check:
      return la.canCheck ? a : still();
    default:
      return a;
  }
}

BotDecision _decideBotInner(
  TableState s,
  int seat,
  Random rng,
  BotTrace? trace,
) {
  final p = s.players[seat];
  final archetype = p.archetype;
  final hole = p.hole;
  if (archetype == null || hole == null) {
    return const BotDecision(action: Action.fold(), range: []);
  }
  // Per-session jittered dials keep the archetype label from being a
  // full spoiler: two Nits won't play identically.
  final base = kArchetypes[archetype]!;
  final baseAggression = p.dials?.aggression ?? base.aggression;
  final baseStickiness = p.dials?.stickiness ?? base.stickiness;
  final cbetFlop = p.dials?.cbetFlop ?? base.cbetFlop;

  // …and on top of that, what this bot has made of whoever it is up against.
  // Each archetype leans in its own direction; none of them becomes the same
  // player, and none of them remembers any of it next session.
  Player? villain;
  if (s.aggressor != null &&
      s.aggressor != seat &&
      !s.players[s.aggressor!].hasFolded &&
      !s.players[s.aggressor!].sittingOut) {
    villain = s.players[s.aggressor!];
  } else {
    for (final q in s.players) {
      if (!q.hasFolded && !q.sittingOut && q.id != seat) {
        villain = q;
        break;
      }
    }
  }
  final difficulty = s.config.difficulty;
  var adj =
      villain == null
          ? kNoAdjustment
          : adjustmentFor(archetype, villain, difficulty);
  // …and every so often it throws the read away for one hand and plays
  // straight, to find out whether the read is still true. Acting on a read
  // 100% of the time makes a bot's behaviour a function of yours, which is
  // its own kind of tell — and it means a stale read never gets corrected.
  // The draw happens here, before any other, to match the desktop stream.
  if (villain != null &&
      rng.nextDouble() < exploreRate(readPlayer(villain), difficulty)) {
    adj = Adjustment(note: adj.note);
  }

  final aggression = min(0.98, baseAggression * adj.aggression);
  final stickiness = min(0.95, baseStickiness * adj.stickiness);
  final la = legalActions(s);
  final label = cardsToLabel(hole[0], hole[1]);
  final bb = s.bigBlind;
  final rnd = rng.nextDouble();

  if (s.street == Street.preflop) {
    final dial = kDials[archetype]!;
    final facingRaise = s.currentBet > bb;

    if (!facingRaise) {
      if (la.canCheck) {
        // BB with the option: raise premiums over limps, otherwise check.
        final f = min(1.0, (_bbVsSbThreebet()[label] ?? 0) * dial.threebet);
        if (rnd < f && la.canRaise) {
          final limpers = _limpers(s, bb);
          final to = _clampInt(
            (3 + limpers) * bb,
            la.minRaiseTo,
            la.maxRaiseTo,
          );
          return BotDecision(
            action: _betOrRaise(s, to),
            range: chartLabels(_bbVsSbThreebet(), 0.25),
          );
        }
        return BotDecision(
          action: const Action.check(),
          range: _setDiff(
            _allLabels,
            chartLabels(_bbVsSbThreebet(), 0.5).toSet(),
          ),
        );
      }

      final chart = kRfi100[p.position.label] ?? kRfi100['SB']!;
      final own = _rangesFor(archetype, p.position);
      // Open the hands this archetype opens. A mixed-frequency hand in the
      // chart stays mixed, so two Nits in the same seat still differ.
      if (own.open.contains(label)) {
        final mixed = chart[label];
        final openFreq =
            kPremium.contains(label)
                ? 1.0
                : (mixed != null && mixed < 1 ? max(0.5, mixed) : 1.0);
        if (rnd < openFreq) {
          final limpers = _limpers(s, bb);
          final to = _clampInt(
            (2.5 + limpers) * bb,
            la.minRaiseTo,
            la.maxRaiseTo,
          );
          return BotDecision(
            action: _betOrRaise(s, to),
            range: own.open.toList(),
          );
        }
      }
      // Everything between the opening range and the playing range: the
      // passive types limp it, the aggressive ones throw it away. This gap is
      // what makes a Station a station — it is in the hand, cheaply, with
      // something it should not have.
      if (own.play.contains(label) &&
          la.canCall &&
          la.callAmount <= bb &&
          dial.limpWide) {
        return BotDecision(
          action: Action.call(amount: la.callAmount),
          range: own.play.toList(),
        );
      }
      return const BotDecision(action: Action.fold(), range: []);
    }

    // ---- Facing a raise ----
    final aggSeat = s.aggressor;
    final raiserPos =
        aggSeat != null && aggSeat != seat
            ? s.players[aggSeat].position
            : Position.co;
    final facing3bet = s.currentBet > 4.5 * bb; // beyond a standard single open
    final charts = kVsRfi100['${p.position.label}_vs_${raiserPos.label}'];

    if (!facing3bet && charts != null) {
      final threebetChart = charts['threebet']!;
      final callChart = charts['call']!;
      double f3 = threebetChart[label] ?? 0;
      double fc = callChart[label] ?? 0;
      if (archetype == Archetype.station) {
        // Stations flat their whole continue range and only raise monsters.
        fc = min(1, (f3 + fc) * dial.call);
        f3 = label == 'AA' || label == 'KK' ? 0.5 : 0;
      } else {
        if (archetype == Archetype.nit && f3 < 0.9) {
          f3 *= 0.3; // drop bluff 3-bets
        }
        f3 = min(1, f3 * dial.threebet);
        fc = min(1 - f3, fc * dial.call);
      }
      // A chart that has never heard of this hand is no reason to fold it when
      // the archetype plays it anyway. This is where most of a loose player's
      // VPIP actually comes from: not opening pots, but refusing to pass on
      // one somebody else opened.
      final ownPre = _rangesFor(archetype, p.position);
      if (ownPre.play.contains(label) && la.callAmount <= 4.5 * bb) {
        fc = max(fc, baseStickiness * 0.9);
      }
      // The chart is written for somebody opening a sane range. Against a
      // player who has been raising every other hand, folding to it is the
      // mistake — so defend and play back harder the more they do it.
      f3 = min(1, f3 * adj.threebet);
      fc = min(1 - f3, fc * adj.defend);
      if (kPremium.contains(label)) {
        f3 = max(f3, 0.85); // premiums stay aggressive
      }
      if (rnd < f3 && la.canRaise) {
        final to = _clampInt(s.currentBet * 3.2, la.minRaiseTo, la.maxRaiseTo);
        return BotDecision(
          action: _betOrRaise(s, to),
          range: chartLabels(threebetChart, 0.25),
        );
      }
      if (rnd < f3 + fc && la.canCall) {
        return BotDecision(
          action: Action.call(amount: la.callAmount),
          range: chartLabels(callChart, 0.25),
        );
      }
      if (kPremium.contains(label) && la.canCall) {
        // Safety net: a premium may never fold preflop.
        return BotDecision(
          action: Action.call(amount: la.callAmount),
          range: kPremiumList,
        );
      }
      // Defending wider cannot be done by scaling the chart: most hands sit
      // at zero there, and zero times anything is still zero. Against an
      // opener this loose, bring in hands the chart never contemplated —
      // the top of what is playable, sized by how wide they actually are.
      if (adj.defend > 1.2 && la.canCall && la.callAmount <= 6 * bb) {
        final widened = _defendRangeFor(adj.defend, p.position);
        if (widened.contains(label) && rnd < 0.55) {
          return BotDecision(
            action: Action.call(amount: la.callAmount),
            range: widened.toList(),
          );
        }
      }
      return const BotDecision(action: Action.fold(), range: []);
    }

    // ---- Facing a 3-bet or bigger (or an uncharted spot) ----
    // Half the position pairs have no chart, because they cannot arise in a
    // pot nobody limped. Now that the loose archetypes limp properly, they
    // arise all the time — so a single raise in an uncharted spot is played
    // from the archetype's own range rather than falling through to the
    // fold-everything-but-aces branch below.
    // Premiums are deliberately excluded: they have their own ladder below,
    // which 4-bets them. Letting this branch answer for them turns AA facing
    // a raise into a flat call.
    if (!facing3bet && charts == null && !kPremium.contains(label)) {
      final own = _rangesFor(archetype, p.position);
      if (own.open.contains(label) &&
          la.canRaise &&
          rnd < 0.35 * (0.5 + aggression)) {
        final to = _clampInt(s.currentBet * 3.2, la.minRaiseTo, la.maxRaiseTo);
        return BotDecision(
          action: _betOrRaise(s, to),
          range: own.open.toList(),
        );
      }
      if (own.play.contains(label) &&
          la.canCall &&
          la.callAmount <= 4.5 * bb &&
          rnd < 0.35 + baseStickiness * 0.6) {
        return BotDecision(
          action: Action.call(amount: la.callAmount),
          range: own.play.toList(),
        );
      }
      return const BotDecision(action: Action.fold(), range: []);
    }
    if (label == 'AA' || label == 'KK') {
      if (la.canRaise && rnd < 0.8) {
        final to = _clampInt(s.currentBet * 2.6, la.minRaiseTo, la.maxRaiseTo);
        return BotDecision(action: _betOrRaise(s, to), range: kPremiumList);
      }
      if (la.canCall) {
        return BotDecision(
          action: Action.call(amount: la.callAmount),
          range: kPremiumList,
        );
      }
      if (la.canRaise) {
        return BotDecision(
          action: _betOrRaise(s, la.maxRaiseTo),
          range: kPremiumList,
        );
      }
    }
    final Map<String, num> threebetVs = charts?['threebet'] ?? _emptyChart;
    final double f3vs =
        (charts?['threebet']?[label] ?? (kPremium.contains(label) ? 1 : 0))
            .toDouble();
    if (f3vs >= 0.9) {
      // QQ / AK class: continue — occasionally 4-bet, mostly call.
      if (la.canRaise && rnd < 0.1 + 0.35 * aggression) {
        final to = _clampInt(s.currentBet * 2.6, la.minRaiseTo, la.maxRaiseTo);
        return BotDecision(action: _betOrRaise(s, to), range: kPremiumList);
      }
      if (la.canCall) {
        return BotDecision(
          action: Action.call(amount: la.callAmount),
          range: kPremiumList,
        );
      }
    }
    // Price it.
    //
    // Everything above this line is the book. Below it there is no chart to
    // consult: `charts` is keyed `myPosition_vs_raiserPosition`, and every
    // one of those is "defender versus an EARLIER seat", so a re-raise from
    // a LATER seat — which is what a 3-bet is — misses the lookup every
    // time. The old code multiplied the missing value by the adaptation
    // terms and got zero, folded everything but AA/KK/QQ/AK, and did that
    // 94.5% of the time across 769 real hands without ever adjusting. The
    // read was correct the whole time; it had nowhere to go.
    //
    // So out of book now falls through to arithmetic instead of to folding.
    final villain = s.aggressor != null ? s.players[s.aggressor!] : null;
    if (villain != null && la.canCall) {
      final live =
          s.players.where((q) => !q.hasFolded && q.id != seat).toList();
      // Against EVERYONE still in, not just the raiser: equity against one
      // opponent's range is the wrong number in a multiway pot, and using it
      // had bots calling 125bb with 83o into three live players.
      final blocked = <int>{...comboToInts((hole[0], hole[1]))};
      List<IntCombo> toCombos(List<HandLabel> labels) {
        final out = <IntCombo>[];
        for (final l in labels) {
          for (final (a, b) in labelToCombos(l)) {
            final ai = cardToInt(a);
            final bi = cardToInt(b);
            if (!blocked.contains(ai) && !blocked.contains(bi)) {
              out.add([ai, bi]);
            }
          }
        }
        return out;
      }

      final oppCombos = <List<IntCombo>>[];
      for (final q in live) {
        final act =
            q.id == s.aggressor
                ? (facing3bet ? PreflopAction.threebet : PreflopAction.open)
                : q.pfrThisHand
                ? PreflopAction.open
                : PreflopAction.call;
        final c = toCombos(inferredPreflopRange(q, q.position, act));
        if (c.isNotEmpty) oppCombos.add(c);
      }
      // SEEDED, not handed the shared `rng`. This is the only pre-flop
      // decision that runs a Monte Carlo, and the reference fixtures pin
      // pre-flop decisions by holding the generator at a constant — which
      // makes a sampler fed from it degenerate: it draws the same index every
      // iteration and returns a number that moves with the pinned constant
      // instead of with the hand. A seed derived from the spot keeps the
      // estimate deterministic, reproducible in a replay, and independent of
      // however the caller's generator is behaving.
      final eqSeed = hashSeed(
        '3bet|${s.handNumber}|$seat|${hole[0]}${hole[1]}'
        '|${s.currentBet}|${live.length}',
      );
      final eq =
          oppCombos.length == live.length && oppCombos.length == 1
              ? equityVsRange(
                comboToInts((hole[0], hole[1])),
                const [],
                oppCombos[0],
                // 600, matching the desktop. The `eq > 0.58` gate below sits
                // inside this sampler's own noise: at 300 iterations the
                // standard error is ~2.9%, so a hand whose true equity is
                // 0.574 clears or misses the gate on the draw rather than on
                // its merits. 600 halves the variance; the two engines must
                // also agree, or the same spot 4-bets on one and not the other.
                iters: 600,
                seed: eqSeed,
              ).equity
              : oppCombos.length == live.length && oppCombos.length > 1
              ? equityVsRanges(
                comboToInts((hole[0], hole[1])),
                const [],
                oppCombos,
                iters: 450,
                seed: eqSeed,
              ).equity
              : equityVsRandom(
                comboToInts((hole[0], hole[1])),
                const [],
                iters: 300,
                seed: eqSeed,
              ).equity;

      final potAfter = s.pot + la.callAmount;
      final behind = max(0, p.stack - la.callAmount);
      final realise = realisation(
        live.length,
        p.position == Position.btn,
        potAfter > 0 ? behind / potAfter : 2,
      );
      // 2.2x, and never more than the pot. A 4-bet sized off the current
      // bet alone becomes an effective jam once the bet is already large,
      // and a table that 4-bet-jams is a table that stacks off: all-in
      // actions ran at twice the rate with 2.4x and no pot cap.
      final fourBetTo = _clampInt(
        min(s.currentBet * 2.2, s.currentBet + s.pot),
        la.minRaiseTo,
        la.maxRaiseTo,
      );
      // Re-raising a weak hand IS a bluff, so it answers to the same
      // governor the post-flop bluffs do rather than to fold equity alone.
      // Pricing the raise on fold equity by itself opened a brand new bluff
      // channel with nothing watching it: pre-flop all-ins went from about
      // 3% of hands to 6.6%.
      final viablePre = bluffViability(live, difficulty);
      final policyPre = bluffPolicy(p);
      final bluffingPre = bluffsThisHand(
        s.handNumber,
        seat,
        kBluffHands[archetype]! * policyPre.frequency * viablePre,
      );
      // How deep the raise war already is. An open is ~2.5bb and a 3-bet
      // ~7bb, so past 12bb this is a 4-bet or worse. Re-raising on fold
      // equity down there is how a table gets all-in before the flop: every
      // priced re-raise is 2.2x the last, and this same branch answers each
      // one, so three of them compound into a jam. Deep in the war a raise
      // needs the hand, not the read.
      final deep = s.currentBet > 12 * bb;
      final mayRaise =
          la.canRaise &&
          fourBetTo > s.currentBet &&
          (deep ? eq > 0.72 : (eq > 0.58 || bluffingPre));
      // The pot this bot can actually WIN, not the pot on the table. When it
      // cannot cover the re-raise, `legalActions` caps `callAmount` at its
      // stack and the engine returns the raiser's excess uncalled — so those
      // chips were never winnable. Handing the full `s.pot` to the evaluator
      // priced a call above zero in spots that were clearly negative, and
      // short stacks called off their last chips with 72o.
      final uncallable = max(0, la.toCall - la.callAmount);
      final winnable = max(0, s.pot - uncallable);
      final priced = priceActions(
        equity: eq,
        pot: winnable,
        callCost: la.callAmount,
        canCall: la.canCall,
        canRaise: mayRaise,
        raiseTo: fourBetTo,
        raiseCost: fourBetTo - p.committed,
        // The learned, per-opponent fold model, not a fresh guess.
        foldsEverybody: fieldFoldProbability(
          live,
          bettor: seat,
          street: Street.preflop,
          fraction: s.pot > 0 ? (fourBetTo - s.currentBet) / s.pot : .6,
        ),
        realise: realise,
        toCall: la.toCall,
      );
      // How much -EV this player will wear to stay in the hand — the same
      // expression the post-flop call uses, so one knob explains both. A nit
      // gets essentially none and needs a clear edge; a station wears most
      // of a big blind and calls the marginal ones. Without it nothing
      // archetype-dependent reached the priced branch at all and all four
      // archetypes answered a 3-bet identically, which is neither human nor
      // hard to learn.
      final slack = bb * max(0.0, stickiness * 1.2 - 0.2);
      final ranked = [
        for (final a in priced)
          a.kind == PricedKind.fold
              ? a
              : PricedAction(a.kind, a.ev + slack, a.to),
      ]..sort((a, b) => b.ev.compareTo(a.ev));
      // The band has to be tied to the SIZE OF THE DECISION, not the pot: a
      // share of the pot alone grew to hundreds of chips facing an all-in,
      // and a call worth -900 counted as "close enough to mix".
      // `winnable`, not `s.pot`: the band has to be denominated in the same
      // pot the EVs were. Sized off the table pot it grew precisely where
      // part of that pot cannot be won, so a short stack got a WIDER licence
      // to mix in a losing call than a deep one — and called off its last
      // chips with Q3o.
      final band =
          min(winnable * 0.05, max(bb, la.callAmount * 0.2)) *
          (0.6 + stickiness);
      final pick = chooseByEv(ranked, rnd, band.toDouble());
      // The range a bot SAYS it has must never come back empty: an empty
      // stored range sends `villainRangeFor` to the archetype's whole
      // playing range, 46% wide for a Station, and leaves Peek blank.
      final own = _rangesFor(archetype, p.position);
      if (pick.kind == PricedKind.raise && pick.to != null) {
        if (eq < 0.5) p.bluffedThisHand = true;
        final shown = chartLabels(threebetVs, 0.25);
        return BotDecision(
          action: _betOrRaise(s, pick.to!.toInt()),
          range: shown.isNotEmpty ? shown : kPremiumList,
        );
      }
      if (pick.kind == PricedKind.call) {
        final shown = chartLabels(threebetVs, 0.25);
        return BotDecision(
          action: Action.call(amount: la.callAmount),
          range: shown.isNotEmpty ? shown : own.play.toList(),
        );
      }
    }
    return const BotDecision(action: Action.fold(), range: []);
  }

  // ---- Postflop ----
  final holeInts = comboToInts((hole[0], hole[1]));
  final boardInts = s.board.map(cardToInt).toList();
  final facingBet = la.toCall > 0;
  // Perceived-range bookkeeping: whatever this bot does, its stored
  // range narrows consistently with the policy that produced the
  // action (and is guaranteed to contain its actual hand).
  final stored = s.botRanges[p.id] ?? <HandLabel>[];
  List<HandLabel> narrowed(NarrowKind kind) =>
      narrowRange(stored, s.board, kind, label);

  // Equity against the hands these people are actually likely to hold. Every
  // opponent now has a range inferred from public actions and observed
  // showdowns. The private Peek ranges are never decision inputs.
  final liveOpps =
      s.players
          .where((q) => !q.hasFolded && !q.sittingOut && q.id != seat)
          .toList();
  final reads = [for (final q in liveOpps) readRange(s, q, hole)];
  // Heads-up, the hero's equity against EACH hand the other player can hold is
  // worked out once, and equity against the range is the weighted average.
  // That is exact on the turn and river with the real weights — the
  // replicated list the equity engine otherwise takes rounds them, and is
  // enumerated once per duplicate — and it answers a second question below
  // (what about the part of this range that CALLS?) without a second pass.
  final headsUp = liveOpps.length == 1 && !reads[0].isEmpty;
  final perCombo =
      headsUp
          ? equityPerCombo(
            holeInts,
            boardInts,
            reads[0].combos,
            samples: (30000 ~/ reads[0].combos.length).clamp(24, 96),
            seed: hashSeed('eq|${s.handNumber}|$seat|${s.board.join()}'),
          )
          : null;
  double? weighted(List<double> weights) {
    var sum = 0.0;
    var mass = 0.0;
    for (var i = 0; i < weights.length; i++) {
      if (perCombo![i] < 0) continue;
      sum += weights[i] * perCombo[i];
      mass += weights[i];
    }
    return mass > 0 ? sum / mass : null;
  }

  final oppCombos =
      headsUp
          ? const <List<IntCombo>>[]
          : [for (final r in reads) r.combosForEquity()];
  double e;
  final exact = headsUp ? weighted(reads[0].weights) : null;
  if (exact != null) {
    e = exact;
  } else if (oppCombos.isNotEmpty && oppCombos.every((c) => c.isNotEmpty)) {
    e =
        equityVsRanges(
          holeInts,
          boardInts,
          oppCombos,
          iters: 400,
          rng: rng,
        ).equity;
  } else {
    // Somebody's range came back empty (fully blocked) — fall back rather
    // than pretend to know.
    e =
        equityVsField(
          holeInts,
          boardInts,
          max(1, liveOpps.length),
          iters: 320,
          rng: rng,
        ).equity;
  }
  trace?.equity = e;

  final tex = boardTexture(boardInts);
  final draw = drawStrength(holeInts, boardInts);
  final multiDamp = 1 / max(1, liveOpps.length); // bluff less multiway

  // Whether this is one of the hands this bot is running a bluff on, and how
  // hard it is leaning on bluffs generally. Decided once for the hand and
  // shared by both branches below, so a bot that would have bet as a bluff
  // also raises as one — otherwise a raise always means a hand, which is the
  // easiest read at the table.
  final viable = bluffViability(liveOpps, difficulty);
  final policy = bluffPolicy(p);
  final bluffRate = kBluffHands[archetype]! * policy.frequency * viable;
  final committed = bluffsThisHand(s.handNumber, seat, bluffRate);
  // No fold equity against an all-in player. Against a field, everyone must
  // fold; the product replaces the old "stickiest opponent" approximation.
  bool canBluffTo(int to) {
    if (liveOpps.any((q) => q.isAllIn)) return false;
    final risk = to - p.committed;
    // Everybody has to fold, each at the price THEY face. The model owns how
    // that is put together — one fewer still in for each in turn — so the
    // brain does not keep a second copy of it.
    final folds = fieldFoldProbability(
      liveOpps,
      bettor: seat,
      street: s.street,
      fraction: 0,
      fractions: [
        for (final q in liveOpps)
          () {
            final price = min(max(0, to - q.committed), q.stack);
            return price / max(1, s.pot + risk - price);
          }(),
      ],
    );
    return profitableBluff(
      foldProbability: folds,
      equity: e,
      pot: s.pot,
      risk: risk,
      callPrice: la.callAmount,
    );
  }

  // Is a bet to [to] worth more than showing the hand down?
  //
  // "Bet when equity is over 0.6" measures the hand against EVERYTHING the
  // other player could hold, and a bet is not played against that — it is
  // played against the part that calls. Bottom pair can be 60% against a
  // range of mostly missed hands and still be a bad bet: everything it beats
  // folds and everything that calls beats it. So a value bet is priced
  // against the calling range: how often they fold, and the equity against
  // the hands that do not. Folding out hands that had equity counts for the
  // bet, which is what still makes betting a good-but-vulnerable hand right
  // on an early street.
  //
  // Heads-up only, where it is exact: both equities come from the same
  // per-hand table, so the test reduces to "equity folded out, plus the bet
  // times how far ahead of the callers we are". Against several players the
  // honest version is a sum over WHO calls — fold, fold, call is a different
  // pot and a different opponent from call, call, call — and pricing only
  // "everybody folds" against "everybody calls" charged a hand the equity of
  // facing all of them while paying it for one. A set against three players
  // failed that and checked. Multiway keeps the plain rule, where equity
  // against every range at once is already the conservative number.
  bool beatsChecking(int to) {
    if (!headsUp) return true;
    final q = liveOpps[0];
    final risk = to - p.committed;
    // What this opponent can actually put in, which is also all the bet can
    // win or lose when it is called: a short stack calls for less.
    final price = min(max(0, to - q.committed), q.stack);
    final (continuing, continues) = reads[0].continuing(
      1 -
          foldProbability(
            q,
            bettor: seat,
            street: s.street,
            fraction: price / max(1, s.pot + risk - price),
            opponents: 1,
          ),
    );
    return betBeatsShowdown(
      folds: 1 - continues,
      equityWhenCalled: weighted(continuing) ?? e,
      equity: e,
      pot: s.pot,
      risk: risk,
      theirPrice: price,
    );
  }

  if (!facingBet) {
    if (la.canBet) {
      // Ahead of the range, but not of what calls: a hand to show down, not
      // to bet. It may still take the small flop bet below; it is not turned
      // into a bluff.
      var catcher = false;
      if (e > 0.8) {
        // Monster: usually bet big, but slowplay dry boards sometimes.
        final slowplayP = tex.wet ? 0.08 : 0.28;
        if (rnd < slowplayP && s.street != Street.river) {
          return BotDecision(
            action: const Action.check(),
            range: narrowed(NarrowKind.check),
          );
        }
        final frac =
            tex.wet ? 1.0 : const [0.66, 0.75, 1.25][_clampInt(rnd * 3, 0, 2)];
        final to = _clampInt(s.pot * frac, la.minRaiseTo, la.maxRaiseTo);
        if (beatsChecking(to)) {
          return BotDecision(
            action: Action.bet(to),
            range: narrowed(NarrowKind.aggro),
          );
        }
        // Not at that size. The smaller one below is called by more.
      }
      if (e > 0.6) {
        // Solid value: size up on wet boards to charge draws.
        final to = _clampInt(
          s.pot * (tex.wet ? 0.75 : 0.55),
          la.minRaiseTo,
          la.maxRaiseTo,
        );
        if (beatsChecking(to)) {
          return BotDecision(
            action: Action.bet(to),
            range: narrowed(NarrowKind.aggro),
          );
        }
        catcher = true;
      }
      if (e > 0.4 &&
          s.street == Street.flop &&
          rnd < (cbetFlop / 100) * (tex.wet ? 0.7 : 1) * multiDamp) {
        // Small range-style c-bet on favorable, drier flops.
        final to = _clampInt(s.pot * 0.33, la.minRaiseTo, la.maxRaiseTo);
        return BotDecision(
          action: Action.bet(to),
          range: narrowed(NarrowKind.aggro),
        );
      }
      // Bluffs.
      //
      // A draw is the best reason to bet without a hand, but it cannot be the
      // only one: a bot that bets air exactly never is a bot you can read off
      // a single street. So some share of hands are bluffing hands outright,
      // picked once per hand and held for the whole hand — which is what
      // turns a one-off stab into a barrel, and what stops "bet, check, bet"
      // from being a tell.
      //
      // How often is a read, not a constant. Firing at somebody who folds to
      // most c-bets is free money; firing at a station is setting money on
      // fire. The field decides it, not one nominated villain, because the
      // bluff has to get through all of them.
      // The range it is willing to bluff with. Getting caught raises this, so
      // the bot stops firing with pure air and goes back to hands that have
      // something behind them.
      final inRange = e >= policy.minEquity;
      // A bluff gets cheaper to start than to finish. Firing every street of
      // a hand marked for bluffing turns a small loss into a big one against
      // anybody who only continues with a real hand — the showdown column
      // went to 114 bb/100 against a player who folds nothing good. So the
      // barrel fades. Still a barrel, because the turn rate is high enough
      // that giving up is not a reliable read either, but one that stops
      // piling in on the river.
      final barrel =
          s.street == Street.flop
              ? 1.0
              : s.street == Street.turn
              ? 0.55
              : 0.28;
      final bluffP =
          draw == 2
              ? aggression * 0.55
              : draw == 1
              ? aggression * 0.28
              : committed && inRange
              // Air, but this is one of its bluffing hands and the hand is
              // inside the range it currently trusts: fire more readily on a
              // board it can credibly have hit.
              ? aggression *
                  barrel *
                  (tex.paired
                      ? 0.4
                      : tex.highCard >= 12
                      ? 0.72
                      : 0.6)
              : tex.highCard >= 12 && s.street != Street.flop
              ? aggression * 0.12
              : 0.0;
      final bluffTo = _clampInt(
        s.pot * (tex.wet ? .7 : .6),
        la.minRaiseTo,
        la.maxRaiseTo,
      );
      if (!catcher &&
          canBluffTo(bluffTo) &&
          rng.nextDouble() < bluffP * viable) {
        // Remember that this was a bluff, so the hand's outcome can score it.
        if (e < 0.45) p.bluffedThisHand = true;
        // Size a pure bluff like a value bet — the point is to be the same
        // shape as the hand it is pretending to be.
        final to = _clampInt(
          s.pot * (tex.wet ? 0.7 : 0.6),
          la.minRaiseTo,
          la.maxRaiseTo,
        );
        return BotDecision(
          action: Action.bet(to),
          range: narrowed(NarrowKind.aggro),
        );
      }
    }
    return BotDecision(
      action: const Action.check(),
      range: narrowed(NarrowKind.check),
    );
  }

  // ---- Facing a bet ----
  // A short stack cannot win the unmatched part of another player's wager.
  final contributions = s.players.fold<int>(0, (n, q) => n + q.committedTotal);
  final cap = p.committedTotal + la.callAmount;
  final eligiblePot =
      contributions == s.pot
          ? s.players.fold<int>(0, (n, q) => n + min(q.committedTotal, cap))
          : s.pot; // legacy/manual snapshots can lack total contributions
  final needed = la.callAmount / max(1, eligiblePot + la.callAmount);
  // Value raises from 0.72 (non-nutted included), sized up on wet boards.
  if (e > 0.72 &&
      la.canRaise &&
      rng.nextDouble() < aggression * (e > 0.85 ? 1 : 0.6)) {
    final frac = tex.wet ? 1.0 : 0.8;
    final to = _clampInt(
      s.currentBet + s.pot * frac,
      la.minRaiseTo,
      la.maxRaiseTo,
    );
    return BotDecision(
      action: Action.raise(to),
      range: narrowed(NarrowKind.aggro),
    );
  }
  final raiseOdds = policy.frequency * viable;
  // Semi-bluff (check-)raise with strong draws.
  if (draw == 2 &&
      s.street != Street.river &&
      la.canRaise &&
      canBluffTo(
        _clampInt(s.currentBet + s.pot * .9, la.minRaiseTo, la.maxRaiseTo),
      ) &&
      rng.nextDouble() < aggression * 0.3 * raiseOdds) {
    final to = _clampInt(
      s.currentBet + s.pot * 0.9,
      la.minRaiseTo,
      la.maxRaiseTo,
    );
    return BotDecision(
      action: Action.raise(to),
      range: narrowed(NarrowKind.aggro),
    );
  }
  // Thin value. Raising only the very top of the range is a range somebody
  // can read: if a raise always means two pair or better, folding to it is
  // free. A good hand that is probably best is worth a raise too, just less
  // often.
  if (e > 0.62 &&
      e <= 0.72 &&
      la.canRaise &&
      rng.nextDouble() < aggression * 0.24) {
    final to = _clampInt(
      s.currentBet + s.pot * 0.7,
      la.minRaiseTo,
      la.maxRaiseTo,
    );
    return BotDecision(
      action: Action.raise(to),
      range: narrowed(NarrowKind.aggro),
    );
  }
  // Bluff-raise — the most unreadable action in poker, and the bots had none
  // of it. Facing a bet they folded or called, so a raise from a bot always
  // meant a hand, every time. Now it sometimes means nothing at all, on the
  // hands this bot had already decided to run a bluff on, and the bandit
  // scores the result like any other bluff.
  if (e < 0.45 &&
      committed &&
      e >= policy.minEquity &&
      la.canRaise &&
      la.callAmount <= s.pot * 0.8 &&
      canBluffTo(
        _clampInt(s.currentBet + s.pot * .75, la.minRaiseTo, la.maxRaiseTo),
      ) &&
      rng.nextDouble() < aggression * 0.2 * raiseOdds) {
    p.bluffedThisHand = true;
    final to = _clampInt(
      s.currentBet + s.pot * 0.75,
      la.minRaiseTo,
      la.maxRaiseTo,
    );
    return BotDecision(
      action: Action.raise(to),
      range: narrowed(NarrowKind.aggro),
    );
  }
  // Price-aware bluff catching. The inferred range already incorporates
  // exposed bluffs; a personality cannot discount the price by half or pay
  // any amount simply to "find out". Small probes only happen near break-even.
  final hasFuture =
      s.street != Street.river &&
      !p.isAllIn &&
      p.stack > la.callAmount &&
      liveOpps.any((q) => !q.isAllIn);
  final realization = hasFuture ? (liveOpps.length > 1 ? .86 : .94) : 1.0;
  final effE = e * realization;
  final margin = (0.5 - stickiness) * .025;
  final exploration =
      villain == null ? .08 : exploreRate(readPlayer(villain), difficulty);
  final closeProbe =
      effE >= needed - .02 &&
      la.callAmount <= s.pot * .5 &&
      rng.nextDouble() < exploration;
  if (la.canCall && (effE >= needed + margin || closeProbe)) {
    return BotDecision(
      action: Action.call(amount: la.callAmount),
      range: narrowed(NarrowKind.call),
    );
  }
  return const BotDecision(action: Action.fold(), range: []);
}

/// Players still in who have exactly a big blind in front of them and are
/// not the BB — i.e. limpers.
int _limpers(TableState s, int bb) =>
    s.players
        .where(
          (q) => !q.hasFolded && q.committed == bb && q.position != Position.bb,
        )
        .length;

/* ---- Board texture + draw detection (cheap bitmask heuristics) ---- */

class BoardTexture {
  const BoardTexture({
    required this.wet,
    required this.paired,
    required this.highCard,
  });

  /// Flushy (3+ of a suit, or monotone flop) or connected.
  final bool wet;

  /// Any rank appears twice or more (computed but unused by the policy).
  final bool paired;

  /// Highest board rank as a value 2..14 (0 on an empty board).
  final int highCard;

  @override
  String toString() =>
      'BoardTexture(wet: $wet, paired: $paired, highCard: $highCard)';
}

BoardTexture boardTexture(List<int> boardInts) {
  final suits = [0, 0, 0, 0];
  final rankCounts = <int, int>{};
  int rankMask = 0;
  int highCard = 0;
  for (final c in boardInts) {
    suits[c & 3]++;
    final r = (c >> 2) + 2;
    rankCounts[r] = (rankCounts[r] ?? 0) + 1;
    rankMask |= 1 << r;
    if (r > highCard) highCard = r;
  }
  final flushy = suits.reduce(max) >= min(3, boardInts.length);
  // Connected: any 5-rank window holding 3+ board ranks.
  bool straighty = false;
  final m = rankMask | ((rankMask & (1 << 14)) != 0 ? 1 << 1 : 0);
  for (int lo = 1; lo <= 10; lo++) {
    int n = 0;
    for (int r = lo; r < lo + 5; r++) {
      if ((m & (1 << r)) != 0) n++;
    }
    if (n >= 3) straighty = true;
  }
  final paired = rankCounts.values.any((n) => n >= 2);
  return BoardTexture(
    wet: flushy || straighty,
    paired: paired,
    highCard: highCard,
  );
}

/// 0 = none, 1 = weak (gutshot / flop 3-flush), 2 = strong (flush draw / OESD).
int drawStrength(List<int> holeInts, List<int> boardInts) {
  if (boardInts.length >= 5) return 0;
  final suits = [0, 0, 0, 0];
  int mask = 0;
  void add(int c) {
    suits[c & 3]++;
    mask |= 1 << ((c >> 2) + 2);
  }

  for (final c in holeInts) {
    add(c);
  }
  for (final c in boardInts) {
    add(c);
  }
  final holeSuit0 = holeInts[0] & 3;
  final holeSuit1 = holeInts[1] & 3;
  bool holdsSuit(int si) => si == holeSuit0 || si == holeSuit1;
  bool flushDraw = false;
  for (int si = 0; si < 4; si++) {
    if (suits[si] == 4 && holdsSuit(si)) flushDraw = true;
  }
  if ((mask & (1 << 14)) != 0) mask |= 1 << 1;
  bool fourToStraight = false;
  for (int lo = 1; lo <= 10; lo++) {
    int n = 0;
    for (int r = lo; r < lo + 5; r++) {
      if ((mask & (1 << r)) != 0) n++;
    }
    if (n >= 4) fourToStraight = true;
  }
  int run = 0;
  int bestRun = 0;
  for (int r = 1; r <= 14; r++) {
    run = (mask & (1 << r)) != 0 ? run + 1 : 0;
    bestRun = max(bestRun, run);
  }
  final oesd = bestRun >= 4;
  final gutshot = fourToStraight && !oesd;
  bool threeFlush = false;
  if (boardInts.length == 3) {
    for (int si = 0; si < 4; si++) {
      if (suits[si] == 3 && holdsSuit(si)) threeFlush = true;
    }
  }
  if (flushDraw || oesd) return 2;
  if (gutshot || threeFlush) return 1;
  return 0;
}

/* ==================================================================
   Street-by-street range narrowing.

   Ranks every label in the stored range by its strength on the board
   (exact made-hand score on the river; a short seeded equity sample —
   which sees draws — on the flop/turn) and keeps the slice consistent
   with the action: aggression keeps the strong part plus a bluff tail,
   calling keeps the middle-and-up, checking sheds the very top. The
   bot's actual label is always retained.
   ================================================================== */

IntCombo? _representativeCombo(HandLabel label, Set<int> blocked) {
  for (final (a, b) in labelToCombos(label)) {
    final ai = cardToInt(a);
    final bi = cardToInt(b);
    if (!blocked.contains(ai) && !blocked.contains(bi)) return [ai, bi];
  }
  return null;
}

class _Scored {
  _Scored(this.label, this.v, this.idx);
  final HandLabel label;
  final double v;
  final int idx;
}

/// Narrow [stored] on [board] consistently with the action [kind]. Returns
/// [stored] itself (same list) when it holds 8 labels or fewer and already
/// contains [actualLabel], like the desktop.
List<HandLabel> narrowRange(
  List<HandLabel> stored,
  List<Card> board,
  NarrowKind kind,

  /// The holder's real hand, so a bot's own range always contains it. Pass
  /// null for somebody else's range — we are not allowed to know theirs.
  HandLabel? actualLabel,
) {
  if (stored.length <= 8) {
    if (actualLabel == null) return stored;
    return stored.contains(actualLabel) ? stored : [...stored, actualLabel];
  }
  final boardInts = board.map(cardToInt).toList();
  final blocked = boardInts.toSet();
  final isRiver = board.length == 5;

  final scored = <_Scored>[];
  for (final l in stored) {
    final combo = _representativeCombo(l, blocked);
    if (combo == null) continue; // fully blocked by the board
    final v =
        isRiver
            ? evaluateInts([combo[0], combo[1], ...boardInts]).score.toDouble()
            : equityVsRandom(
              combo,
              boardInts,
              iters: 80,
              seed: hashSeed('$l|${board.join()}'),
            ).equity;
    scored.add(_Scored(l, v, scored.length));
  }
  // Descending by strength; ties keep stored order (JS sort is stable).
  scored.sort((a, b) {
    if (a.v != b.v) return a.v > b.v ? -1 : 1;
    return a.idx - b.idx;
  });

  final n = scored.length;
  List<HandLabel> slice(int start, int end) => [
    for (int i = max(0, min(start, n)); i < min(end, n); i++) scored[i].label,
  ];
  List<HandLabel> kept;
  if (kind == NarrowKind.aggro) {
    // Value region + a thin bluff tail from the bottom (bots do bluff).
    final top = slice(0, max(5, jsRound(n * 0.45).toInt()));
    final tail = slice(jsRound(n * 0.85).toInt(), n);
    kept = [...top, ...tail];
  } else if (kind == NarrowKind.call) {
    kept = slice(0, max(6, jsRound(n * 0.65).toInt()));
  } else {
    // Checking sheds the very strongest slice, keeps the rest.
    kept = slice(jsRound(n * 0.12).toInt(), n);
  }
  if (actualLabel != null &&
      !kept.contains(actualLabel) &&
      stored.contains(actualLabel)) {
    kept.add(actualLabel);
  }
  return kept;
}
