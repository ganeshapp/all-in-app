/// Lightweight opponent inference from public actions and exposed showdowns.
/// It never reads an opponent's hole cards, dials, archetype, or Peek range.
library;

import 'dart:math';

import 'cards.dart';
import 'equity.dart';
import 'evaluator.dart';
import 'notation.dart';
import 'profile.dart';
import 'types.dart';

String actionContext(Street street, double fraction, int opponents) =>
    '${street.name}:${fraction <= .4
        ? 'small'
        : fraction <= .85
        ? 'medium'
        : 'large'}:'
    '${opponents > 1 ? 'multi' : 'hu'}';

String betContext(Street street, int opponents) =>
    'bet:${street.name}:${opponents > 1 ? 'multi' : 'hu'}';

/// How often [p] bets when checked to, on [street], against this many
/// opponents. Public evidence over a prior taken from measured play.
double betFrequency(Player p, Street street, int opponents) {
  final multi = opponents > 1;
  final prior = switch (street) {
    Street.flop => multi ? .20 : .50,
    Street.turn => multi ? .15 : .36,
    _ => multi ? .18 : .34,
  };
  return p.memory
      .estimate(betContext(street, opponents), prior)
      .clamp(.03, .97);
}

void observePublicAction(TableState s, Player p, Action action, int toCall) {
  if (action.type == ActionType.post) return;
  final aggressive =
      action.type == ActionType.bet || action.type == ActionType.raise;
  final event = ObservedAction(
    seat: p.id,
    street: s.street,
    type: action.type,
    pot: s.pot,
    // What it cost THIS player, which for a short stack is less than the bet:
    // the same price the fold below is filed under.
    price: max(0, min(toCall, p.stack)),
    wager:
        aggressive
            ? ((action.amount ?? (s.currentBet + s.lastRaiseSize)) -
                    p.committed)
                .clamp(0, p.stack)
            : 0,
    opponents:
        s.players
            .where((q) => q.id != p.id && !q.hasFolded && !q.sittingOut)
            .length,
    board: s.board,
    aggressor: s.aggressor,
  );
  s.observations.add(event);
  if (s.observations.length > 200) s.observations.removeAt(0);
  // How often this player bets when the action is checked to them. It is the
  // one fact about a bet that needs no showdown: somebody who bets every time
  // cannot have a hand every time, and somebody who almost never bets has
  // said a great deal by betting. [publicOpponentCombos] reads a bet and a
  // check against this frequency.
  if (toCall <= 0 &&
      s.street != Street.preflop &&
      (action.type == ActionType.bet || action.type == ActionType.check)) {
    p.memory.observe(
      betContext(s.street, event.opponents),
      action.type == ActionType.bet ? 1 : 0,
    );
  }
  if (toCall <= 0 || s.street == Street.preflop || s.aggressor == null) return;
  // Price relative to the pot before the outstanding wager. This is the
  // decision actually faced (a short all-in call uses its actual price).
  final price = min(toCall, p.stack);
  final context = actionContext(
    s.street,
    price / max(1, s.pot - price),
    event.opponents,
  );
  final folded = action.type == ActionType.fold ? 1.0 : 0.0;
  p.memory.observe('fold:$context', folded);
  p.memory.observe('fold:$context@${s.aggressor}', folded);
  // And the level: folds made, against the folds the prices asked for.
  final asked = foldAsked(price / max(1, s.pot - price), event.opponents);
  p.memory.observe(_kFoldsMade, folded);
  p.memory.observe(_kFoldsAsked, asked);
  p.memory.observe('$_kFoldsMade:${s.street.name}', folded);
  p.memory.observe('$_kFoldsAsked:${s.street.name}', asked);
}

/// Called only for real showdown contenders. Folded learning-reveal cards
/// must never be fed here. A loss is not evidence that an earlier bet bluffed.
void observeExposedShowdown(TableState s, List<int> exposedSeats) {
  for (final seat in exposedSeats) {
    final p = s.players[seat];
    if (p.hole == null) continue;
    final seen = <String>{};
    for (final a in s.observations) {
      if (a.seat != seat ||
          a.board.length < 3 ||
          (a.type != ActionType.bet && a.type != ActionType.raise)) {
        continue;
      }
      final context = weakContext(
        a.street,
        a.wager / max(1, a.pot),
        a.opponents,
        raise: a.price > 0,
      );
      // One sample per context/hand, not one per re-raise in a raising war.
      if (!seen.add(context)) continue;
      // Weak aggression includes semi-bluffs. Evaluate on THAT street's board;
      // a draw hitting on the river cannot rewrite what the flop bet meant.
      //
      // Scored with the same test [_betLikelihood] uses to decide which hands
      // a bluff comes from. It used to be "under half to beat a random hand",
      // which is a different set — it lets most pairs and draws out — so the
      // rate learned here and the share spent there were two quantities under
      // one name, and a player shown bluffing 58% of their river bets was read
      // as bluffing 22%, which is what an unknown player's bets hold anyway.
      final (strength, _) = _featuresOf(
        comboToInts((p.hole![0], p.hole![1])),
        a.board.map(cardToInt).toList(),
      );
      p.memory.observe(context, _noMadeHand(strength) ? 1 : 0);
    }
  }
}

double foldProbability(
  Player opponent, {
  required int bettor,
  required Street street,
  required double fraction,
  required int opponents,
}) {
  if (opponent.isAllIn) return 0;
  return foldRate(
    opponent,
    bettor: bettor,
    street: street,
    fraction: fraction,
    opponents: opponents,
  );
}

/// How often [opponent] folds to such a bet, as a fact about how they play —
/// whether or not they have chips to fold with right now.
///
/// [foldProbability] is the prediction, and is zero for somebody all-in. This
/// is the description, and it is what a PAST call has to be read against: a
/// player who called the flop and the turn and is all-in now made those calls
/// with chips behind. Reading them through the prediction said "this player
/// never folds", so the calls told us nothing, and a hand facing their shove
/// saw a range that was half missed hands when it was under one in a hundred.
double foldRate(
  Player opponent, {
  required int bettor,
  required Street street,
  required double fraction,
  required int opponents,
}) {
  final context = actionContext(street, fraction, opponents);
  return opponent.memory
      .against(
        'fold:$context',
        bettor,
        foldPrior(opponent, street, fraction, opponents),
      )
      .clamp(.04, .94);
}

/// What a bet of [fraction] of the pot asks for: the folds have to come
/// b / (P + b) of the time before betting any two cards shows a profit. A
/// crowd is asked for more, since each of them needs a better hand.
double foldAsked(double fraction, int opponents) {
  final f = max(0.0, fraction);
  return f / (1 + f) * (opponents > 1 ? 1.3 : 1.0);
}

/// How often [opponent] folds to a bet of [fraction] of the pot, before
/// anything is known about this exact spot.
///
/// Two parts. The shape is the price ([foldAsked]): a quarter of the time to
/// a third-pot bet, half the time to a pot-sized one. The level is this
/// player — the folds they have actually made, over the folds every price
/// they have faced asked for. One number per player, moved by every bet they
/// face, which is the only way it can be learned in a session: a player
/// meets any one street-and-size spot about once in 250 hands.
///
/// It replaced `0.45 + (fraction - 0.6) * 0.12`, which said 42% to 50% for
/// everything while the truth ran from 25% (a small flop bet) to 76% (a large
/// turn bet). Being flat made big bluffs look worse than they are, and made
/// the range that calls a big bet look wider and weaker than it is — which
/// is what had value bets priced above checking when, rolled out, they ran
/// behind it.
///
/// The level is deliberately NOT fitted per street. An earlier version was,
/// to the rates measured in self-play; the moment the bots priced their bets
/// on it they bet differently, the callers answered, and those rates were
/// gone. What a price asks for does not move; what a player does about it is
/// learned.
double foldPrior(
  Player opponent,
  Street street,
  double fraction,
  int opponents,
) {
  double sum(String key) => opponent.memory.values[key]?[0] ?? 0.0;
  // A dozen ordinary bets' worth of prior: a little over what the price asks,
  // which is where players who are not being run over tend to sit.
  const weight = 12 * .4;
  final overall =
      (sum(_kFoldsMade) + weight * 1.15) / (sum(_kFoldsAsked) + weight);
  // …and the same again for this street alone, held to the overall level
  // until half a dozen bets on it say otherwise. Later streets do fold more
  // than the price asks; how much more is this player's business and moves
  // with what the bettors are doing, so it is learned rather than assumed.
  //
  // It starts a little above the overall level on the turn and river. That
  // much has held however the table was playing — by 1.14x and 1.26x with
  // priced betting, by far more when a big bet always meant the nuts — and a
  // river bet is faced too rarely, about four times a session, for learning
  // alone to find it.
  final later = switch (street) {
    Street.turn => 1.15,
    Street.river => 1.25,
    _ => 1.0,
  };
  final here =
      (sum('$_kFoldsMade:${street.name}') + weight / 2 * overall * later) /
      (sum('$_kFoldsAsked:${street.name}') + weight / 2);
  return (foldAsked(fraction, opponents) * here).clamp(.06, .92);
}

const String _kFoldsMade = 'fold:made';
const String _kFoldsAsked = 'fold:asked';

/// The chance EVERYBODY folds.
///
/// Each player's own chance, taken in turn — and each in turn has one fewer
/// player still in against them, because this is the chance of the next fold
/// GIVEN the ones before it. The last one to answer is heads-up against the
/// bettor, and that is how their folds are recorded; pricing every one of
/// them as facing the whole crowd credited a multiway bluff with about a
/// third more fold equity than the record supports.
///
/// [fractions], when given, is the price each opponent faces in turn — they
/// differ when stacks or chips already in differ — and takes the place of the
/// one [fraction] for all of them.
double fieldFoldProbability(
  List<Player> opponents, {
  required int bettor,
  required Street street,
  required double fraction,
  List<double>? fractions,
}) {
  assert(fractions == null || fractions.length == opponents.length);
  // In the order they answer: round the table from the bettor. Who is LAST
  // matters, because the last is the one priced heads-up, and the order a
  // list happens to be in says nothing about that once the button has moved.
  int turn(int i) {
    final seat = opponents[i].id;
    return seat > bettor ? seat - bettor : seat - bettor + 1000;
  }

  final order = [for (var i = 0; i < opponents.length; i++) i]
    ..sort((x, y) => turn(x).compareTo(turn(y)));
  var probability = 1.0;
  var stillIn = opponents.length;
  for (final i in order) {
    probability *= foldProbability(
      opponents[i],
      bettor: bettor,
      street: street,
      fraction: fractions?[i] ?? fraction,
      opponents: stillIn,
    );
    stillIn--;
  }
  return opponents.isEmpty ? 0 : probability;
}

double observedWeakRate(Player p, ObservedAction a) => weakRate(
  p,
  a.street,
  a.wager / max(1, a.pot),
  a.opponents,
  raise: a.price > 0,
);

String weakContext(
  Street street,
  double fraction,
  int opponents, {
  bool raise = false,
}) =>
    'weak:${raise ? 'raise:' : ''}${actionContext(street, fraction, opponents)}';

/// The share of [p]'s bets of this kind made WITHOUT a made hand: no pair of
/// their own, a draw or nothing at all. That is what a showdown scores
/// ([observeExposedShowdown]) and it is the share [publicOpponentCombos] gives
/// to such hands, by the same test ([_noMadeHand]) in both places.
double weakRate(
  Player p,
  Street street,
  double fraction,
  int opponents, {
  bool raise = false,
}) {
  final r = p.recent;
  final aggression = (r.postAggro + 4 * .4) / (r.postAction + 4);
  // Betting without a hand fades street by street. A flop bet is often a
  // continuation with nothing; by the river the money is large, the draws
  // have missed or come in, and far fewer players fire with air. Measured
  // over 3000 hands the share of bets with no pair ran 28% / 12% / 2%, and
  // the bots' own barrels fade the same way; the prior sits a little above
  // that on the later streets, since players who bluff more than these bots
  // are exactly who it has to be ready for. One flat prior had the river
  // modelled as bluff-heavy as the flop, which is how a river bluff-catcher
  // came to think it had 53% when it had 38%.
  final fade = switch (street) {
    Street.flop => 1.0,
    Street.turn => .5,
    _ => .2,
  };
  final prior = ((.30 + (aggression - .4) * .5) * fade).clamp(.03, .5);
  // Showdowns are a selected sample. Twelve virtual observations and bounded
  // influence prevent one exposed bluff from turning every hand into a call.
  return p.memory
      .estimate(
        weakContext(street, fraction, opponents, raise: raise),
        prior,
        strength: 12,
      )
      .clamp(.02, .7);
}

/// No pair of its own: high card, a pair or trips that are entirely the
/// board's, or five cards that play the board. With a draw that is a
/// semi-bluff; without one it is air. Either way a bet with it is not for
/// value, and this is the line between the two halves of [_betLikelihood].
bool _noMadeHand(double strength) => strength < .3;

/// Board-relative strength proxy for likelihood weighting, not a solver EV.
/// Exact suit blockers and draw potential are evaluated for EACH combo.
(double, double) _featuresOf(List<int> hole, List<int> board) {
  final score = evaluateScore([...hole, ...board]);
  final category = score ~/ kCat;
  var strength = switch (category) {
    0 => .12,
    1 => .38,
    2 => .74,
    3 => .86,
    4 => .93,
    5 => .96,
    _ => .99,
  };
  final ranks = board.map(rankOf).toList()..sort();
  final holeRanks = hole.map(rankOf).toSet();
  if (category == 1) {
    final pair = (score >> 16) & 15;
    strength =
        pair >= ranks.last
            ? .66
            : pair >= ranks[ranks.length ~/ 2]
            ? .48
            : .32;
  }
  if (category == 1) {
    final pair = (score >> 16) & 15;
    if (!holeRanks.contains(pair)) strength = .18;
  }
  if (category == 3) {
    final trips = (score >> 16) & 15;
    if (!holeRanks.contains(trips)) strength = .25;
  }
  // …and the same for the rest of what a board can make by itself. Two pair
  // that are both the board's are nothing — six-high on K K 7 7 scored as
  // two pair, so a bet with it was learned and read as a value bet — and so
  // are pocket deuces there, counterfeited. Quads that are all the board's
  // leave only a kicker.
  if (category == 2) {
    final high = (score >> 16) & 15;
    final low = (score >> 12) & 15;
    if (!holeRanks.contains(high) && !holeRanks.contains(low)) strength = .18;
  }
  if (category == 7) {
    final quads = (score >> 16) & 15;
    if (!holeRanks.contains(quads)) strength = .25;
  }
  if (category == 0) {
    strength += hole.where((c) => rankOf(c) > ranks.last).length * .07;
  }
  if (board.length == 5 && evaluateScore(board) == score) strength = .12;
  var draw = 0.0;
  if (board.length < 5) {
    for (var suit = 0; suit < 4; suit++) {
      if (hole.any((c) => suitOf(c) == suit) &&
          [...hole, ...board].where((c) => suitOf(c) == suit).length == 4) {
        draw = .8;
      }
    }
    final unique = {...hole.map(rankOf), ...board.map(rankOf)};
    if (unique.contains(14)) unique.add(1);
    for (var low = 1; low <= 10; low++) {
      if (List.generate(5, (i) => low + i).where(unique.contains).length == 4) {
        draw = max(draw, .55);
      }
    }
  }
  return (strength, draw);
}

/// Weighted combos (integer replication) for the existing range-equity engine.
/// Sequential action likelihoods retain bluffs and slowplays instead of
/// discarding whole slices of a range after every check or bet.
List<IntCombo> publicOpponentCombos(
  TableState s,
  Player q,
  List<Card> ownHole,
) => readRange(s, q, ownHole).combosForEquity();

/// What the public evidence says a player holds: every hand they could have,
/// and how much weight each carries after everything they have done.
///
/// Kept as weights rather than a finished list so a decision can ask the next
/// question of the same range — what do they continue with against THIS bet,
/// what do they bet if I check — without reading the hand history again.
class RangeRead {
  RangeRead(this.combos, this.weights, this._board);

  final List<IntCombo> combos;
  final List<double> weights;
  final List<int> _board;
  List<double>? _strength;
  List<double>? _draw;

  bool get isEmpty => combos.isEmpty;

  void _features() {
    if (_strength != null) return;
    final n = combos.length;
    final strength = List<double>.filled(n, 0);
    final draw = List<double>.filled(n, 0);
    for (var i = 0; i < n; i++) {
      final (st, dr) = _featuresOf(combos[i], _board);
      strength[i] = st;
      draw[i] = dr;
    }
    _strength = strength;
    _draw = draw;
  }

  /// The range as the equity engine wants it.
  List<IntCombo> combosForEquity([List<double>? reweighted]) =>
      _replicate(combos, reweighted ?? weights);

  /// The hands this player continues with against a bet they continue
  /// against [frequency] of the time, and the frequency actually reached.
  (List<double>, double) continuing(double frequency) {
    if (_board.length < 3 || combos.isEmpty) return (weights, frequency);
    _features();
    final n = combos.length;
    final shape = List<double>.filled(n, 0);
    _continueShape(shape, _strength!, _draw!);
    return _apply(_propensity(shape, weights, frequency));
  }

  /// The hands this player bets when checked to, given how often they bet
  /// and how much of that is weak, and the frequency actually reached.
  (List<double>, double) betting(double frequency, double weak) {
    if (_board.length < 3 || combos.isEmpty) return (weights, frequency);
    _features();
    final n = combos.length;
    final shape = List<double>.filled(n, 0);
    _betLikelihood(shape, _strength!, _draw!, weights, sharp: 2.5, weak: weak);
    return _apply(_propensity(shape, weights, frequency));
  }

  (List<double>, double) _apply(List<double> takes) {
    final out = List<double>.filled(weights.length, 0);
    var mass = 0.0;
    var taken = 0.0;
    for (var i = 0; i < weights.length; i++) {
      out[i] = weights[i] * takes[i];
      mass += weights[i];
      taken += out[i];
    }
    return (out, mass <= 0 ? 0 : taken / mass);
  }
}

RangeRead readRange(TableState s, Player q, List<Card> ownHole) {
  final blocked = {...s.board, ...ownHole};
  final actions = s.observations.where((a) => a.seat == q.id).toList();
  final pre = actions.where((a) => a.street == Street.preflop).toList();
  final raised = pre.any(
    (a) => a.type == ActionType.raise || a.type == ActionType.bet,
  );
  final preRaises =
      s.observations
          .where(
            (a) =>
                a.street == Street.preflop &&
                (a.type == ActionType.raise || a.type == ActionType.bet),
          )
          .toList();
  final threebet = preRaises.skip(1).any((a) => a.seat == q.id);
  final labels =
      !q.vpipThisHand && !raised && q.position == Position.bb
          ? allLabels()
          : inferredPreflopRange(
            q,
            q.position,
            threebet
                ? PreflopAction.threebet
                : raised || q.pfrThisHand
                ? PreflopAction.open
                : PreflopAction.defend,
          );
  final candidates = {...labels, 'AA', 'KK', 'QQ', 'AKs'};
  final post = actions.where((a) => a.board.length >= 3).toList();
  // Legacy snapshots contain no action contexts. Use only a same-street move;
  // yesterday's flop bet is not a fresh turn bet.
  if (post.isEmpty && q.lastAction?.street == s.street && s.board.isNotEmpty) {
    final label = q.lastAction!.label;
    final type =
        label == 'Bet' || label == 'Raise'
            ? ActionType.bet
            : label == 'Call'
            ? ActionType.call
            : ActionType.check;
    post.add(
      ObservedAction(
        seat: q.id,
        street: s.street,
        type: type,
        pot: max(1, s.pot - s.currentBet),
        price: 0,
        wager: s.currentBet,
        opponents:
            s.players
                .where((p) => !p.hasFolded && !p.sittingOut && p.id != q.id)
                .length,
        board: s.board,
      ),
    );
  }
  final combos = <IntCombo>[];
  final weights = <double>[];
  for (final label in candidates) {
    final base = labels.contains(label) ? 1.0 : .12;
    for (final (a, b) in labelToCombos(label)) {
      if (blocked.contains(a) || blocked.contains(b)) continue;
      combos.add([cardToInt(a), cardToInt(b)]);
      weights.add(base);
    }
  }
  final n = combos.length;
  final here = s.board.map(cardToInt).toList();
  if (n == 0) return RangeRead(combos, weights, here);

  // One Bayesian update per action, in the order they happened. Each one asks
  // the same question: how often does THIS hand take that action, given how
  // often the player takes it overall and how much more this hand does than
  // their average hand?
  final strength = List<double>.filled(n, 0);
  final draw = List<double>.filled(n, 0);
  final shape = List<double>.filled(n, 0);
  for (final event in post) {
    final board = event.board.map(cardToInt).toList();
    for (var i = 0; i < n; i++) {
      final (st, dr) = _featuresOf(combos[i], board);
      strength[i] = st;
      draw[i] = dr;
    }
    if (event.type == ActionType.bet || event.type == ActionType.raise) {
      final size = event.wager / max(1, event.pot);
      _betLikelihood(
        shape,
        strength,
        draw,
        weights,
        sharp:
            size > .85
                ? 4
                : size > .4
                ? 2.5
                : 1.5,
        weak: observedWeakRate(q, event),
      );
      final took = _propensity(
        shape,
        weights,
        event.price > 0
            ? _kRaiseFrequency
            : betFrequency(q, event.street, event.opponents),
      );
      for (var i = 0; i < n; i++) {
        weights[i] *= max(_kAnything, took[i]);
      }
    } else if (event.type == ActionType.call) {
      // Continuing is the top of a range by strength, with draws let in. How
      // far down it reaches is the player's own continue frequency: a call
      // from somebody who folds two times in three is a hand, and a call from
      // a station is very nearly nothing.
      _continueShape(shape, strength, draw);
      final continues =
          1 -
          foldRate(
            q,
            bettor: event.aggressor ?? -1,
            street: event.street,
            fraction: event.price / max(1, event.pot - event.price),
            opponents: event.opponents,
          );
      final took = _propensity(shape, weights, continues);
      for (var i = 0; i < n; i++) {
        weights[i] *= max(_kAnything, took[i]);
      }
    } else if (event.type == ActionType.check) {
      // A check is the bet that did not happen: exactly the complement, by
      // the same frequency. Against somebody who bets most of their good
      // hands it caps the range hard; against somebody who rarely bets it
      // says almost nothing — and no rule has to know which is which.
      _betLikelihood(
        shape,
        strength,
        draw,
        weights,
        sharp: 2.5,
        weak: weakRate(q, event.street, .6, event.opponents),
      );
      final bets = _propensity(
        shape,
        weights,
        betFrequency(q, event.street, event.opponents),
      );
      // Traps stay possible, less so on the river where nothing is left to
      // trap for.
      final trap = event.street == Street.river ? .05 : .15;
      for (var i = 0; i < n; i++) {
        weights[i] *= max(trap, 1 - bets[i]);
      }
    }
  }

  return RangeRead(combos, weights, here);
}

/// Continuing is the top of a range by strength, with draws let in.
void _continueShape(
  List<double> out,
  List<double> strength,
  List<double> draw,
) {
  for (var i = 0; i < out.length; i++) {
    final v = strength[i] + .5 * draw[i];
    out[i] = v * v;
  }
}

/// Integer replication for the range-equity engine. The number of levels
/// adapts to how peaked the range is, and a hand too light to earn a copy
/// gets none. The old fixed twelve levels with a floor of one copy handed
/// every surviving hand at least a twelfth of the heaviest one's weight — a
/// hand at 2% was dealt in at 8% — and after a bet it is the many weak hands
/// that sit down there. The list stays bounded because turn and river equity
/// enumerates it exactly.
List<IntCombo> _replicate(List<IntCombo> combos, List<double> weights) {
  var maximum = 0.0;
  var mass = 0.0;
  for (final w in weights) {
    if (w > maximum) maximum = w;
    mass += w;
  }
  if (maximum <= 0) return const [];
  final levels = (1500 * maximum / mass).clamp(12.0, 96.0);
  return [
    for (var i = 0; i < combos.length; i++)
      for (var c = 0; c < (levels * weights[i] / maximum).round(); c++)
        combos[i],
  ];
}

/// Anything is possible: no hand is ever ruled out by one action.
const double _kAnything = .01;

/// Raises are rare enough that the frequency never binds; what matters is
/// which hands they come from.
const double _kRaiseFrequency = .07;

/// How much more a hand bets than the player's average hand does, written
/// into [out] with a mean of 1 under [weights].
///
/// Two parts that share no hands. Hands with something made bet for VALUE,
/// more readily the stronger they are and more sharply so for a bigger bet.
/// Hands with nothing made ([_noMadeHand]) are the BLUFFS, draws first. Each
/// part is normalised over the range and they are mixed [weak] to one minus
/// [weak] — so [weak] is the share of this player's bets that come from the
/// second kind, which is precisely what a showdown counts.
///
/// It used to be `floor + (1 - weak) * strength^k + weak * bluff`,
/// unnormalised, and that got bet size backwards: a bigger bet raised `k`,
/// which shrank the value term for every hand while the bluff term and the
/// floor stood still, so a pot-sized bet was modelled as MORE bluff-heavy
/// than a half-pot one. Over 3000 hands a large turn bet was read as 33%
/// weak hands when it was 7%.
void _betLikelihood(
  List<double> out,
  List<double> strength,
  List<double> draw,
  List<double> weights, {
  required double sharp,
  required double weak,
}) {
  final n = out.length;
  double value(int i) =>
      _noMadeHand(strength[i]) ? 0 : pow(strength[i], sharp).toDouble();
  double bluff(int i) =>
      _noMadeHand(strength[i])
          ? (1 - strength[i]) * (draw[i] > 0 ? .65 + draw[i] : .6)
          : 0;
  var valueMean = 0.0;
  var bluffMean = 0.0;
  var mass = 0.0;
  for (var i = 0; i < n; i++) {
    final w = weights[i];
    valueMean += w * value(i);
    bluffMean += w * bluff(i);
    mass += w;
  }
  if (mass <= 0 || (valueMean <= 0 && bluffMean <= 0)) {
    out.fillRange(0, n, 1);
    return;
  }
  valueMean /= mass;
  bluffMean /= mass;
  // A range with nothing made in it cannot bet for value, and one with
  // nothing but made hands cannot bluff: the other part takes all of it.
  final share =
      valueMean <= 0
          ? 1.0
          : bluffMean <= 0
          ? 0.0
          : weak.clamp(0.0, 1.0);
  for (var i = 0; i < n; i++) {
    out[i] =
        (valueMean > 0 ? (1 - share) * value(i) / valueMean : 0) +
        (bluffMean > 0 ? share * bluff(i) / bluffMean : 0);
  }
}

/// The probability each hand takes an action: [shape] scaled so that its mean
/// under [weights] is [frequency], with no hand above 1.
///
/// The cap is the point. A player who takes an action nearly every time
/// cannot be doing it only with their best hands, so the strong end fills up
/// and the rest of the range is pulled in until the frequency is met — which
/// is how a relentless bettor gets read as wide without one showdown, and why
/// a call from a station says so much less than a call from a rock.
List<double> _propensity(
  List<double> shape,
  List<double> weights,
  double frequency,
) {
  final n = shape.length;
  final out = List<double>.filled(n, 0);
  var mass = 0.0;
  var mean = 0.0;
  for (var i = 0; i < n; i++) {
    mass += weights[i];
    mean += weights[i] * shape[i];
  }
  final f = frequency.clamp(0.0, 1.0);
  if (mass <= 0 || mean <= 0) {
    out.fillRange(0, n, f);
    return out;
  }
  mean /= mass;
  double capped(double scale) {
    var m = 0.0;
    for (var i = 0; i < n; i++) {
      m += weights[i] * min(1.0, scale * shape[i]);
    }
    return m / mass;
  }

  // Uncapped, the scale is frequency / mean; capping can only ask for more.
  var lo = f / mean;
  var hi = lo;
  for (var grow = 0; grow < 40 && capped(hi) < f; grow++) {
    hi *= 2;
  }
  for (var step = 0; step < 24; step++) {
    final mid = (lo + hi) / 2;
    if (capped(mid) < f) {
      lo = mid;
    } else {
      hi = mid;
    }
  }
  for (var i = 0; i < n; i++) {
    out[i] = min(1.0, hi * shape[i]);
  }
  return out;
}

/// Conservative one-street EV gate; folding everyone and getting called are
/// separate outcomes. Deep future streets are deliberately not solved.
bool profitableBluff({
  required double foldProbability,
  required double equity,
  required int pot,
  required int risk,
  int callPrice = 0,
}) =>
    risk > 0 &&
    foldProbability * pot +
            (1 - foldProbability) *
                (equity * .75 * (pot + risk + max(0, risk - callPrice)) -
                    risk) >
        0;
