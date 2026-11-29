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
///   - for each kind of all-in, the equity the bot believed, the equity it
///     really had against the cards that were out, the stack-to-pot ratio it
///     was made at, and — for calls — what the price needed and what the call
///     really won.
///
/// A stack that goes in at a third of the pot with 70% is not a leak. One
/// that goes in at three times the pot in a single-raised pot is where to
/// look.
///
/// An all-in is read off the stack, not off the action: a call is all-in when
/// it takes the caller's last chip, whatever they had already put in on the
/// street. The first version compared a call's amount with stack PLUS chips
/// already in, which only a caller with nothing in yet can meet, and so missed
/// every bet-then-call-the-shove. The tool now checks itself against the
/// engine after each action and refuses to print if they disagree.
library;

import 'dart:math';

import 'package:allin/engine/bot_brain.dart';
import 'package:allin/engine/cards.dart';
import 'package:allin/engine/equity.dart';
import 'package:allin/engine/hand_engine.dart';
import 'package:allin/engine/prng.dart';
import 'package:allin/engine/types.dart';

class _Row {
  int n = 0, traced = 0;
  double believed = 0, real = 0, spr = 0, potBb = 0, need = 0, ev = 0;
}

void main(List<String> args) {
  final hands = args.isNotEmpty ? int.parse(args[0]) : 250;
  const seeds = [11, 22, 33, 44, 55, 66, 77, 88, 99, 111, 222, 333];
  final rows = <String, _Row>{};
  var dealt = 0, handsWithAllIn = 0, threeBetPots = 0;
  var inThreeBet = 0, inSingleRaised = 0, deep = 0;
  var callEv = 0.0, calls = 0, investedCalls = 0;

  for (final seed in seeds) {
    final rng = Mulberry32(seed);
    // Run-outs for the real equity come from their own generator, so asking
    // the question does not change the hands that are dealt.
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
        final stackBefore = p.stack;
        final allIn = switch (t) {
          ActionType.bet ||
          ActionType.raise => d.action.amount! >= p.stack + p.committed,
          ActionType.call => la.callAmount >= p.stack,
          _ => false,
        };
        if (street == Street.preflop) {
          if ((t == ActionType.raise || t == ActionType.bet) &&
              d.action.amount! > biggestPreflopBet) {
            biggestPreflopBet = d.action.amount!;
          }
        } else if (allIn) {
          sawAllIn = true;
          final spr = p.stack / (s.pot == 0 ? 1 : s.pot);
          if (biggestPreflopBet > 4.5 * s.bigBlind) {
            inThreeBet++;
          } else {
            inSingleRaised++;
          }
          if (spr > 1) deep++;
          final isCall = t == ActionType.call;
          final r = rows.putIfAbsent(
            '${street.label.padRight(5)} ${isCall ? "call" : "bet or raise"}',
            _Row.new,
          );
          r.n++;
          if (trace.equity != null) {
            r.traced++;
            r.believed += trace.equity!;
          }
          r.spr += spr;
          r.potBb += s.pot / s.bigBlind;

          final live = [
            for (final q in s.players)
              if (!q.hasFolded &&
                  !q.sittingOut &&
                  q.id != seat &&
                  q.hole != null)
                q,
          ];
          final real =
              equityVsRanges(
                comboToInts((p.hole![0], p.hole![1])),
                s.board.map(cardToInt).toList(),
                [
                  for (final q in live) [comboToInts((q.hole![0], q.hole![1]))],
                ],
                iters: 400,
                rng: truth,
              ).equity;
          r.real += real;

          if (isCall) {
            // The pot this seat can actually win, and so the price it is
            // really being offered.
            final cap = p.committedTotal + la.callAmount;
            final winnable = s.players.fold<int>(
              0,
              (n, q) => n + min(q.committedTotal, cap),
            );
            final ev =
                (real * (winnable + la.callAmount) - la.callAmount) /
                s.bigBlind;
            r.need += la.callAmount / max(1, winnable + la.callAmount);
            r.ev += ev;
            callEv += ev;
            calls++;
            if (p.committed > 0) investedCalls++;
          }
        }
        s = applyAction(s, seat, d.action);
        if (d.range != null) s.botRanges[seat] = d.range!;

        // The engine's word on it — its own flag, because a call that ends
        // the hand has been paid by the time control comes back and the stack
        // says nothing. If this ever disagrees with the reading above, every
        // number below is wrong and none should be printed.
        final wentAllIn = s.players[seat].isAllIn;
        if (wentAllIn != allIn) {
          throw StateError(
            'all-in misread: seat $seat ${t.label} ${d.action.amount} '
            'with $stackBefore behind — read $allIn, engine says $wentAllIn',
          );
        }
      }
      if (biggestPreflopBet > 4.5 * s.bigBlind) threeBetPots++;
      if (sawAllIn) handsWithAllIn++;
    }
  }

  var actions = 0;
  // ignore: avoid_print
  print('POST-FLOP ALL-INS over $dealt hands\n');
  // ignore: avoid_print
  print(
    '  ${"".padRight(20)}    n   believed   real   needed   won per call   '
    'stack/pot   pot',
  );
  for (final k in rows.keys.toList()..sort()) {
    final r = rows[k]!;
    actions += r.n;
    final isCall = k.endsWith('call');
    final wonPerCall = '${(r.ev / r.n).toStringAsFixed(1)}bb'.padLeft(8);
    // ignore: avoid_print
    print(
      '  ${k.padRight(20)} ${r.n.toString().padLeft(4)}     '
      '${r.traced == 0 ? "   -" : (r.believed / r.traced).toStringAsFixed(2)}   '
      '${(r.real / r.n).toStringAsFixed(2)}     '
      '${isCall ? (r.need / r.n).toStringAsFixed(2) : "   -"}     '
      '${isCall ? wonPerCall : "       -"}        '
      '${(r.spr / r.n).toStringAsFixed(2)}    '
      '${(r.potBb / r.n).toStringAsFixed(0).padLeft(3)}bb',
    );
  }
  String pc(int a, int b) => '${(100 * a / b).toStringAsFixed(1)}%';
  // ignore: avoid_print
  print(
    '''

  hands containing one        $handsWithAllIn  (${pc(handsWithAllIn, dealt)})
  all-in actions              $actions  (${pc(actions, dealt)} of hands — counts bet and call separately)
  in 3-bet pots               $inThreeBet   (3-bet pots are ${pc(threeBetPots, dealt)} of hands)
  in single-raised pots       $inSingleRaised
  made at over 1x the pot     $deep
  all-in calls                $calls  ($investedCalls by a player with chips already in on that street)
  what those calls won        ${callEv.toStringAsFixed(0)}bb against the real cards  (${(100 * callEv / dealt).toStringAsFixed(1)}bb per 100 hands)''',
  );
}
