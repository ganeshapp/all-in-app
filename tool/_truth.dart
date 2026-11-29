/// Centipawn loss against ground truth: is the equity a bot acts on TRUE, and
/// what do its folds and calls really win?
///
///   dart run tool/_truth.dart [hands per seed]
///
/// Self-play knows every hole card, so a decision can be priced on the cards
/// actually out rather than on anybody's model of them. Two tables:
///
///   - CALIBRATION. For each kind of action, the equity the bot believed it
///     had next to the equity it really had. Calls are the one to watch: a
///     bot that calls thinking 53% and has 38% is being paid off by nobody.
///   - CHIPS. Every fold and call facing a bet, bucketed by the margin the
///     bot BELIEVED it had over the price, with the real EV of calling. The
///     thin buckets are where a miscalibrated estimate loses money, and where
///     a calibrated one sits at about zero.
///
///   - BY THE BET FACED. The same folds and calls, split by the size of the
///     bet and by whether the bettor is all-in. A bot can be right on average
///     and far out on one kind of bet: calls of a river shove believed 50%
///     and had 24% while calls of a medium river bet were spot on.
///
/// River and all-in calls are exact. Flop and turn calls with money behind
/// ignore the streets still to come.
///
/// This is the tool that found the turn/river call leak (-73bb per 100 hands)
/// the win rate never showed: calls were profitable on average, and losing
/// badly at the margin.
library;

import 'dart:math';

import 'package:allin/engine/bot_brain.dart';
import 'package:allin/engine/cards.dart';
import 'package:allin/engine/equity.dart';
import 'package:allin/engine/hand_engine.dart';
import 'package:allin/engine/prng.dart';
import 'package:allin/engine/types.dart';

class _Bias {
  int n = 0;
  double believed = 0, real = 0;
}

class _Bucket {
  int n = 0;
  double believed = 0, real = 0, ev = 0;
}

String _margin(double m) {
  if (m < -.10) return 'a) below -10';
  if (m < -.05) return 'b) -10..-5';
  if (m < 0) return 'c) -5..0';
  if (m < .05) return 'd) 0..+5';
  if (m < .10) return 'e) +5..+10';
  if (m < .20) return 'f) +10..+20';
  if (m < .35) return 'g) +20..+35';
  return 'h) above +35';
}

void main(List<String> args) {
  final hands = args.isNotEmpty ? int.parse(args[0]) : 250;
  const seeds = [11, 22, 33, 44, 55, 66, 77, 88, 99, 111, 222, 333];
  final bias = <String, _Bias>{};
  final calls = <String, _Bucket>{};
  final folds = <String, _Bucket>{};
  final faced = <String, _Bucket>{};
  var dealt = 0;

  for (final seed in seeds) {
    final rng = Mulberry32(seed);
    final truth = Random(seed * 7919);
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
      dealt++;
      var guard = 0;
      while (s.phase == GamePhase.betting && s.toAct != null && guard++ < 400) {
        final seat = s.toAct!;
        final street = s.street;
        final p = s.players[seat];
        final la = legalActions(s);
        final trace = BotTrace();
        final d = decideBot(s, seat, rng: rng, trace: trace);
        final believed = trace.equity;
        if (street != Street.preflop && believed != null && p.hole != null) {
          final live =
              s.players
                  .where(
                    (q) =>
                        !q.hasFolded &&
                        !q.sittingOut &&
                        q.id != seat &&
                        q.hole != null,
                  )
                  .toList();
          if (live.isNotEmpty) {
            final real =
                equityVsRanges(
                  comboToInts((p.hole![0], p.hole![1])),
                  s.board.map(cardToInt).toList(),
                  [
                    for (final q in live)
                      [comboToInts((q.hole![0], q.hole![1]))],
                  ],
                  iters: 400,
                  rng: truth,
                ).equity;
            final t = d.action.type;
            final kind =
                t == ActionType.bet || t == ActionType.raise
                    ? 'bets and raises'
                    : t.label;
            final b = bias.putIfAbsent(
              '${street.label.padRight(6)} $kind',
              _Bias.new,
            );
            b.n++;
            b.believed += believed;
            b.real += real;

            if (la.toCall > 0 &&
                (t == ActionType.fold || t == ActionType.call)) {
              // The pot this seat can actually win.
              final cap = p.committedTotal + la.callAmount;
              final winnable = s.players.fold<int>(
                0,
                (n, q) => n + min(q.committedTotal, cap),
              );
              final need = la.callAmount / max(1, winnable + la.callAmount);
              final ev =
                  (real * (winnable + la.callAmount) - la.callAmount) /
                  s.bigBlind;
              final key =
                  '${street == Street.flop ? "flop      " : "turn/river"} '
                  '${_margin(believed - need)}';
              final c = (t == ActionType.call ? calls : folds).putIfAbsent(
                key,
                _Bucket.new,
              );
              c.n++;
              c.believed += believed;
              c.real += real;
              c.ev += ev;

              // The size of the bet as this seat meets it: its price against
              // the pot before the bet. An all-in is its own row, because how
              // much it is says how much was left, not what was meant.
              final fraction = la.callAmount / max(1, s.pot - la.callAmount);
              final bettor =
                  s.aggressor == null ? null : s.players[s.aggressor!];
              final size =
                  bettor != null && bettor.isAllIn
                      ? 'all-in'
                      : fraction <= .4
                      ? 'small'
                      : fraction <= .85
                      ? 'medium'
                      : 'large';
              final f = faced.putIfAbsent(
                '${street.label.padRight(6)} ${t.label.padRight(5)} ${size.padRight(6)}',
                _Bucket.new,
              );
              f.n++;
              f.believed += believed;
              f.real += real;
              f.ev += ev;
            }
          }
        }
        s = applyAction(s, seat, d.action);
        if (d.range != null) s.botRanges[seat] = d.range!;
      }
    }
  }

  // ignore: avoid_print
  print('GROUND TRUTH over $dealt hands\n');
  // ignore: avoid_print
  print('CALIBRATION — equity believed vs equity against the real cards');
  // ignore: avoid_print
  print('  ${"".padRight(24)}     n   believed    real     gap');
  for (final k in bias.keys.toList()..sort()) {
    final b = bias[k]!;
    if (b.n < 20) continue;
    final e = b.believed / b.n, a = b.real / b.n;
    // ignore: avoid_print
    print(
      '  ${k.padRight(24)} ${b.n.toString().padLeft(5)}     '
      '${e.toStringAsFixed(2)}    ${a.toStringAsFixed(2)}   '
      '${e - a >= 0 ? "+" : ""}${(e - a).toStringAsFixed(3)}',
    );
  }

  void dump(String title, Map<String, _Bucket> m) {
    // ignore: avoid_print
    print('\n$title');
    // ignore: avoid_print
    print(
      '  ${"street / believed margin over price".padRight(34)}    n  '
      'believed   real    net EV   per decision',
    );
    var thin = 0.0;
    for (final k in m.keys.toList()..sort()) {
      final c = m[k]!;
      if (c.n < 5) continue;
      if (k.startsWith('turn/river') &&
          (k.contains(' d)') || k.contains(' e)') || k.contains(' f)'))) {
        thin += c.ev;
      }
      // ignore: avoid_print
      print(
        '  ${k.padRight(34)} ${c.n.toString().padLeft(4)}    '
        '${(c.believed / c.n).toStringAsFixed(2)}    '
        '${(c.real / c.n).toStringAsFixed(2)}  '
        '${c.ev.toStringAsFixed(0).padLeft(7)}bb   '
        '${(c.ev / c.n).toStringAsFixed(2).padLeft(7)}bb',
      );
    }
    if (identical(m, calls)) {
      // ignore: avoid_print
      print(
        '\n  thin turn/river calls (believed margin under 20 points): '
        '${(100 * thin / dealt).toStringAsFixed(1)}bb per 100 hands',
      );
    }
  }

  dump('CALLS — what calling really won', calls);
  dump('FOLDS — what calling WOULD have won (negative = right to fold)', folds);

  // ignore: avoid_print
  print('\nBY THE BET FACED — the same decisions by what was bet');
  // ignore: avoid_print
  print(
    '  ${"street / decision / bet".padRight(34)}    n  '
    'believed   real    net EV   per decision',
  );
  for (final k in faced.keys.toList()..sort()) {
    final c = faced[k]!;
    if (c.n < 5) continue;
    // ignore: avoid_print
    print(
      '  ${k.padRight(34)} ${c.n.toString().padLeft(4)}    '
      '${(c.believed / c.n).toStringAsFixed(2)}    '
      '${(c.real / c.n).toStringAsFixed(2)}  '
      '${c.ev.toStringAsFixed(0).padLeft(7)}bb   '
      '${(c.ev / c.n).toStringAsFixed(2).padLeft(7)}bb',
    );
  }
}
