/// Where do the all-ins come from, and were they right?
///
///   dart run tool/_allin.dart [hands per seed]
///
/// "All-in rate" is easy to misread. Counting ACTIONS counts the bet and the
/// call that answers it as two, and most of them happen with the pot already
/// several times the stacks behind — where shoving and calling are both
/// forced and both correct. So this separates them out:
///
///   - how many HANDS contain a post-flop all-in at all;
///   - 3-bet pots from single-raised ones, because a 3-bet pot is short of
///     chips from the flop and a single-raised one is not;
///   - for each kind of all-in, the equity the bot believed, the stack-to-pot
///     ratio it was made at, and — for calls — what the price needed.
///
/// A stack that goes in at a third of the pot with 70% is not a leak. One
/// that goes in at three times the pot in a single-raised pot is where to
/// look.
library;

import 'package:allin/engine/bot_brain.dart';
import 'package:allin/engine/hand_engine.dart';
import 'package:allin/engine/prng.dart';
import 'package:allin/engine/types.dart';

class _Row {
  int n = 0;
  double equity = 0, spr = 0, potBb = 0, need = 0;
}

void main(List<String> args) {
  final hands = args.isNotEmpty ? int.parse(args[0]) : 250;
  const seeds = [11, 22, 33, 44, 55, 66, 77, 88, 99, 111, 222, 333];
  final rows = <String, _Row>{};
  var dealt = 0, handsWithAllIn = 0, threeBetPots = 0;
  var inThreeBet = 0, inSingleRaised = 0, deep = 0;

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
      dealt++;
      var guard = 0;
      var sawAllIn = false;
      var biggestPreflopBet = 0;
      while (s.phase == GamePhase.betting && s.toAct != null && guard++ < 400) {
        final seat = s.toAct!;
        final street = s.street;
        final p = s.players[seat];
        final la = legalActions(s);
        final trace = BotTrace();
        final d = decideBot(s, seat, rng: rng, trace: trace);
        final t = d.action.type;
        if (street == Street.preflop) {
          if ((t == ActionType.raise || t == ActionType.bet) &&
              d.action.amount! > biggestPreflopBet) {
            biggestPreflopBet = d.action.amount!;
          }
        } else {
          final allIn =
              d.action.amount != null &&
              d.action.amount! >= p.stack + p.committed;
          if (allIn) {
            sawAllIn = true;
            final spr = p.stack / (s.pot == 0 ? 1 : s.pot);
            if (biggestPreflopBet > 4.5 * s.bigBlind) {
              inThreeBet++;
            } else {
              inSingleRaised++;
            }
            if (spr > 1) deep++;
            final kind = t == ActionType.call ? 'call' : 'bet or raise';
            final r = rows.putIfAbsent(
              '${street.label.padRight(5)} $kind',
              _Row.new,
            );
            r.n++;
            r.equity += trace.equity ?? 0;
            r.spr += spr;
            r.potBb += s.pot / s.bigBlind;
            r.need +=
                t == ActionType.call
                    ? la.callAmount / (s.pot + la.callAmount)
                    : 0;
          }
        }
        s = applyAction(s, seat, d.action);
        if (d.range != null) s.botRanges[seat] = d.range!;
      }
      if (biggestPreflopBet > 4.5 * s.bigBlind) threeBetPots++;
      if (sawAllIn) handsWithAllIn++;
    }
  }

  var actions = 0;
  // ignore: avoid_print
  print('POST-FLOP ALL-INS over $dealt hands\n');
  // ignore: avoid_print
  print('  ${"".padRight(20)}    n   believed   needed   stack/pot   pot');
  for (final k in rows.keys.toList()..sort()) {
    final r = rows[k]!;
    actions += r.n;
    final isCall = k.endsWith('call');
    // ignore: avoid_print
    print(
      '  ${k.padRight(20)} ${r.n.toString().padLeft(4)}     '
      '${(r.equity / r.n).toStringAsFixed(2)}     '
      '${isCall ? (r.need / r.n).toStringAsFixed(2) : "   -"}       '
      '${(r.spr / r.n).toStringAsFixed(2)}    '
      '${(r.potBb / r.n).toStringAsFixed(0).padLeft(3)}bb',
    );
  }
  String pc(int a, int b) => '${(100 * a / b).toStringAsFixed(1)}%';
  // ignore: avoid_print
  print('''

  hands containing one        $handsWithAllIn  (${pc(handsWithAllIn, dealt)})
  all-in actions              $actions  (${pc(actions, dealt)} of hands — counts bet and call separately)
  in 3-bet pots               $inThreeBet   (3-bet pots are ${pc(threeBetPots, dealt)} of hands)
  in single-raised pots       $inSingleRaised
  made at over 1x the pot     $deep''');
}
