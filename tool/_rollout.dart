/// Centipawn loss by rollout: what was each bet-or-check choice really worth?
///
///   dart run tool/_rollout.dart [hands per seed]
///
/// For every post-flop decision where a bot could bet, the alternatives —
/// check, and three bet sizes — are each played out to the end of the hand,
/// with everybody following their own policy and the SAME run-out cards for
/// every alternative. The difference in the chips the seat ends with is what
/// the choice was worth, with no model of anybody in the loop.
///
/// Read the "instead" columns as regret: a positive number means a fixed
/// alternative would have done better, on average, than what the bots did in
/// that kind of spot. A balanced policy shows small numbers everywhere.
///
/// Slow by nature (it replays every decision a dozen times), which is why it
/// is a tool and not a test.
///
/// What it has shown, and why the bet-or-check ladder is still a ladder: a
/// version of the brain that priced every bet one street at a time came out
/// of this with monster bets 10bb worse than checking, bots betting 83% of
/// turns and all-ins doubled. Pricing one street cannot see that opponents
/// adapt or that a check induces; the bandit, which learns from realised
/// chips, can.
library;

import 'dart:math';

import 'package:allin/engine/bot_brain.dart';
import 'package:allin/engine/hand_engine.dart';
import 'package:allin/engine/prng.dart';
import 'package:allin/engine/types.dart';

const rollouts = 3;

double playOut(TableState base, int seat, Action action, int seed) {
  var total = 0.0;
  for (var r = 0; r < rollouts; r++) {
    final rng = Mulberry32(seed * 31 + r * 7919 + 1);
    var s = base.clone();
    // Same shuffle for every alternative: same turn and river.
    s.deck.shuffle(rng);
    final before = s.players[seat].stack;
    s = applyAction(s, seat, action);
    var guard = 0;
    while (s.phase == GamePhase.betting && s.toAct != null && guard++ < 200) {
      final t = s.toAct!;
      final d = decideBot(s, t, rng: rng);
      s = applyAction(s, t, d.action);
      if (d.range != null) s.botRanges[t] = d.range!;
    }
    total += (s.players[seat].stack - before) / s.bigBlind;
  }
  return total / rollouts;
}

class Cell {
  int n = 0;
  double vsCheck = 0; // EV(actual) - EV(check)
  final alt = <String, double>{}; // EV(alternative) - EV(actual)
}

void main(List<String> args) {
  final hands = args.isNotEmpty ? int.parse(args[0]) : 120;
  const seeds = [11, 22, 33, 44];
  final cells = <String, Cell>{};
  Cell at(String k) => cells.putIfAbsent(k, Cell.new);
  var decisionId = 0;

  for (final seed in seeds) {
    final rng = Mulberry32(seed);
    var s = createTable(
      const GameConfig(
        seats: 6,
        startingStack: 2000,
        smallBlind: 10,
        bigBlind: 20,
      ),
      rng: rng,
    );
    s.players[0].archetype = Archetype.tag;
    for (var h = 0; h < hands; h++) {
      for (final p in s.players) {
        p.stack = 2000;
      }
      s = startHand(s, rng: rng);
      var guard = 0;
      while (s.phase == GamePhase.betting && s.toAct != null && guard++ < 400) {
        final seat = s.toAct!;
        final street = s.street;
        final la = legalActions(s);
        final snapshot =
            (street != Street.preflop && la.toCall == 0 && la.canBet)
                ? s.clone()
                : null;
        final trace = BotTrace();
        final d = decideBot(s, seat, rng: rng, trace: trace);
        final equityNow = trace.equity ?? -1;
        if (snapshot != null) {
          decisionId++;
          final id = decisionId;
          final band =
              equityNow < .45
                  ? 'weak (<.45)'
                  : equityNow < .8
                  ? 'good (.45-.8)'
                  : 'strong (>.8)';
          final tag =
              '${d.action.type == ActionType.check ? "check" : "bet  "} $band';
          int size(double f) => min(
            la.maxRaiseTo,
            max(la.minRaiseTo, (snapshot.pot * f).round()),
          );
          final evCheck = playOut(snapshot, seat, const Action.check(), id);
          final evs = <String, double>{
            'check': evCheck,
            'bet 1/3': playOut(snapshot, seat, Action.bet(size(.33)), id),
            'bet 2/3': playOut(snapshot, seat, Action.bet(size(.66)), id),
            'bet pot': playOut(snapshot, seat, Action.bet(size(1.0)), id),
          };
          final evActual =
              d.action.type == ActionType.check
                  ? evCheck
                  : playOut(snapshot, seat, d.action, id);
          for (final k in ['${street.label.padRight(5)} $tag', 'ALL   $tag']) {
            final c = at(k);
            c.n++;
            c.vsCheck += evActual - evCheck;
            for (final e in evs.entries) {
              c.alt[e.key] = (c.alt[e.key] ?? 0) + (e.value - evActual);
            }
          }
        }
        s = applyAction(s, seat, d.action);
        if (d.range != null) s.botRanges[seat] = d.range!;
      }
    }
  }

  // ignore: avoid_print
  print(
    'ROLLOUTS: what each bet-or-check choice was worth, in bb per decision',
  );
  // ignore: avoid_print
  print(
    '(positive under an alternative = that alternative would have done better than what the bot did)\n',
  );
  // ignore: avoid_print
  print(
    '${"".padRight(36)}    n   did vs check |  instead: check   bet 1/3   bet 2/3   bet pot',
  );
  final ks = cells.keys.toList()..sort();
  for (final k in ks) {
    final c = cells[k]!;
    if (c.n < 12) continue;
    String f(double v) =>
        ((v / c.n) >= 0 ? '+' : '') + (v / c.n).toStringAsFixed(2);
    // ignore: avoid_print
    print(
      '${k.padRight(36)} ${c.n.toString().padLeft(4)}   ${f(c.vsCheck).padLeft(8)}     |        ${f(c.alt["check"]!).padLeft(7)}   ${f(c.alt["bet 1/3"]!).padLeft(7)}   ${f(c.alt["bet 2/3"]!).padLeft(7)}   ${f(c.alt["bet pot"]!).padLeft(7)}',
    );
  }
}
