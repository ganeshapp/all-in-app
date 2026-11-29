/// Is the opponent model true?
///
///   dart run tool/_model.dart [hands per seed]
///
/// Three checks of what the bots believe about each other, against what really
/// happened, using nothing but the public model API and the hole cards
/// self-play can see.
///
///   - RANGES. After every bet, call and check: the hands the model infers
///     the player holds, next to the hand they really hold — the share with
///     no pair, the share with two pair or better, and where the real hand
///     sits in the modelled range (0 = the bottom of it, 1 = the top). A true
///     read averages .50 there whatever the board; over .50 means the player
///     is stronger than the model thinks. An all-in gets a row of its own as
///     well as its size, because its size is what was left, not what was
///     meant.
///   - BETS. How often the model expects a player to bet when checked to,
///     next to how often they did.
///   - FOLDS. The probability the model gave a fold, next to how often the
///     player folded, by street and bet size.
///
/// Both were badly off before the range update became frequency x relative
/// propensity: a large turn bet read as a third no-pair hands when it was 7%,
/// a river check kept strong hands a real checker never has, and the fold
/// model said 43% to 54% for everything while the truth ran 25% to 76%.
library;

import 'package:allin/engine/bot_brain.dart';
import 'package:allin/engine/cards.dart';
import 'package:allin/engine/evaluator.dart';
import 'package:allin/engine/hand_engine.dart';
import 'package:allin/engine/opponent_model.dart';
import 'package:allin/engine/prng.dart';
import 'package:allin/engine/types.dart';

class _Range {
  int n = 0;
  double realAir = 0, modelAir = 0, realStrong = 0, modelStrong = 0, rank = 0;
}

class _Fold {
  int n = 0, folded = 0;
  double predicted = 0;
}

class _Bets {
  int n = 0, bet = 0, large = 0;
  double predicted = 0;
}

void main(List<String> args) {
  final hands = args.isNotEmpty ? int.parse(args[0]) : 250;
  const seeds = [11, 22, 33, 44, 55, 66, 77, 88, 99, 111, 222, 333];
  final ranges = <String, _Range>{};
  final folds = <String, _Fold>{};
  final bets = <String, _Bets>{};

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
        final p = s.players[seat];
        final hole = p.hole;
        final board = List<String>.of(s.board);
        final la = legalActions(s);
        final potBefore = s.pot;
        final committedBefore = p.committed;

        // The fold model's prediction, taken BEFORE the decision.
        double? predicted;
        String? faced;
        if (street != Street.preflop && la.toCall > 0 && s.aggressor != null) {
          final price = la.toCall < p.stack ? la.toCall : p.stack;
          final fraction = price / (s.pot - price <= 0 ? 1 : s.pot - price);
          final opps =
              s.players
                  .where((q) => q.id != seat && !q.hasFolded && !q.sittingOut)
                  .length;
          predicted = foldProbability(
            p,
            bettor: s.aggressor!,
            street: street,
            fraction: fraction,
            opponents: opps,
          );
          faced =
              fraction <= .4
                  ? 'small'
                  : fraction <= .85
                  ? 'medium'
                  : 'large';
        }

        // And its guess at how often this player bets when checked to.
        double? betGuess;
        String? betKey;
        if (street != Street.preflop && la.toCall == 0 && la.canBet) {
          final opps =
              s.players
                  .where((q) => q.id != seat && !q.hasFolded && !q.sittingOut)
                  .length;
          betGuess = betFrequency(p, street, opps);
          betKey = '${street.label} ${opps > 1 ? "multiway" : "heads-up"}';
        }

        final d = decideBot(s, seat, rng: rng);
        final t = d.action.type;
        if (betGuess != null) {
          final b = bets.putIfAbsent(betKey!, _Bets.new);
          b.n++;
          b.predicted += betGuess;
          if (t == ActionType.bet) {
            b.bet++;
            if ((d.action.amount ?? 0) > .85 * potBefore) b.large++;
          }
        }
        if (predicted != null) {
          for (final k in [street.label, '${street.label} $faced']) {
            final f = folds.putIfAbsent(k, _Fold.new);
            f.n++;
            f.predicted += predicted;
            if (t == ActionType.fold) f.folded++;
          }
        }
        s = applyAction(s, seat, d.action);
        if (d.range != null) s.botRanges[seat] = d.range!;

        final aggro = t == ActionType.bet || t == ActionType.raise;
        final kind =
            aggro
                ? 'BET'
                : t == ActionType.call
                ? 'CALL'
                : t == ActionType.check
                ? 'CHECK'
                : null;
        // A call usually ENDS the street, so it is measured either way; a
        // bet or check only while the street is still the same one.
        final measurable =
            kind == 'CALL'
                ? s.players.where((q) => !q.hasFolded).length > 1
                : s.phase == GamePhase.betting && s.street == street;
        if (kind == null ||
            street == Street.preflop ||
            hole == null ||
            !measurable) {
          continue;
        }
        final b = board.map(cardToInt).toList();
        final combos = publicOpponentCombos(s, s.players[seat], const []);
        if (combos.isEmpty) continue;
        final realScore = evaluateScore([
          cardToInt(hole[0]),
          cardToInt(hole[1]),
          ...b,
        ]);
        final real = categoryOfScore(realScore).index;
        var air = 0, strong = 0, below = 0, level = 0;
        for (final c in combos) {
          final score = evaluateScore([...c, ...b]);
          final cat = categoryOfScore(score).index;
          if (cat == 0) air++;
          if (cat >= 2) strong++;
          if (score < realScore) {
            below++;
          } else if (score == realScore) {
            level++;
          }
        }
        final rank = (below + level / 2) / combos.length;
        final frac =
            ((d.action.amount ?? 0) - committedBefore) /
            (potBefore == 0 ? 1 : potBefore);
        final size =
            frac <= .4
                ? 'small'
                : frac <= .85
                ? 'medium'
                : 'large';
        for (final k in [
          '$kind ${street.label}',
          if (aggro) '$kind ${street.label}:$size',
          if (aggro && s.players[seat].isAllIn) '$kind ${street.label}:all-in',
        ]) {
          final r = ranges.putIfAbsent(k, _Range.new);
          r.n++;
          r.rank += rank;
          if (real == 0) r.realAir++;
          if (real >= 2) r.realStrong++;
          r.modelAir += air / combos.length;
          r.modelStrong += strong / combos.length;
        }
      }
    }
  }

  // ignore: avoid_print
  print('RANGES — after an action, what the player really holds vs the model');
  // ignore: avoid_print
  print(
    '  ${"".padRight(18)}    n | no pair: real  model | '
    'two pair+: real  model | real hand sits at (true read = .50)',
  );
  for (final k in ranges.keys.toList()..sort()) {
    final r = ranges[k]!;
    if (r.n < 15) continue;
    String pc(double v) => '${(100 * v / r.n).toStringAsFixed(0)}%'.padLeft(5);
    // ignore: avoid_print
    print(
      '  ${k.padRight(18)} ${r.n.toString().padLeft(5)} |         '
      '${pc(r.realAir)}  ${pc(r.modelAir)} |            '
      '${pc(r.realStrong)}  ${pc(r.modelStrong)} |   '
      '${(r.rank / r.n).toStringAsFixed(2)}',
    );
  }

  // ignore: avoid_print
  print('\nBETS — predicted vs actual, when checked to');
  // ignore: avoid_print
  print('  ${"".padRight(18)}    n   predicted   bet    of which over 85% pot');
  for (final k in bets.keys.toList()..sort()) {
    final b = bets[k]!;
    if (b.n < 15) continue;
    // ignore: avoid_print
    print(
      '  ${k.padRight(18)} ${b.n.toString().padLeft(4)}       '
      '${(100 * b.predicted / b.n).toStringAsFixed(0).padLeft(3)}%    '
      '${(100 * b.bet / b.n).toStringAsFixed(0).padLeft(3)}%      '
      '${b.bet == 0 ? "-" : "${(100 * b.large / b.bet).toStringAsFixed(0)}%"}',
    );
  }

  // ignore: avoid_print
  print('\nFOLDS — predicted vs actual, facing a bet');
  // ignore: avoid_print
  print('  ${"".padRight(18)}    n   predicted   folded   gap');
  for (final k in folds.keys.toList()..sort()) {
    final f = folds[k]!;
    if (f.n < 15) continue;
    final p = f.predicted / f.n, a = f.folded / f.n;
    // ignore: avoid_print
    print(
      '  ${k.padRight(18)} ${f.n.toString().padLeft(4)}       '
      '${(100 * p).toStringAsFixed(0).padLeft(3)}%     '
      '${(100 * a).toStringAsFixed(0).padLeft(3)}%   '
      '${(100 * (p - a)).toStringAsFixed(0).padLeft(4)}',
    );
  }
}
