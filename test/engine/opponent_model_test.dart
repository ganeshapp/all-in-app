import 'dart:math';
import 'package:allin/engine/engine.dart';
import 'package:allin/services/persistence/serialization.dart';
import 'package:flutter_test/flutter_test.dart';

TableState river() {
  final s = startHand(
    createTable(
      const GameConfig(
        seats: 6,
        startingStack: 2000,
        smallBlind: 10,
        bigBlind: 20,
      ),
      rng: Random(1),
    ),
    rng: Random(2),
  );
  s.street = Street.river;
  s.board = ['Kc', '8d', '3h', '2s', '9c'];
  s.pot = 400;
  s.currentBet = 100;
  s.toAct = 1;
  s.aggressor = 0;
  for (final p in s.players) {
    p.hasFolded = p.id > 1;
    p.committed = 0;
  }
  s.players[0].committed = 100;
  s.players[0].hole = ['Ah', 'Qd'];
  s.players[1].hole = ['8s', '8h'];
  return s;
}

ObservedAction bet({int seat = 0, int wager = 100}) => ObservedAction(
  seat: seat,
  street: Street.river,
  type: ActionType.bet,
  pot: 300,
  price: 0,
  wager: wager,
  opponents: 1,
  board: ['Kc', '8d', '3h', '2s', '9c'],
);

void main() {
  test('one observation shrinks to a prior; repeated evidence changes it', () {
    final m = OpponentMemory();
    m.observe('x', 1);
    expect(m.estimate('x', .2), lessThan(.3));
    for (var i = 0; i < 30; i++) {
      m.observe('x', 1);
    }
    expect(m.estimate('x', .2), greaterThan(.75));
    m.decay(.1);
    expect(m.estimate('x', .2), lessThan(.5));
  });
  test(
    'fold model conditions on opponent, street and size; all-ins never fold',
    () {
      final p = river().players[0];
      double predict(
        int bettor, {
        Street street = Street.river,
        double fraction = .3,
      }) => foldProbability(
        p,
        bettor: bettor,
        street: street,
        fraction: fraction,
        opponents: 1,
      );
      final baseline = predict(1);
      final flopBefore = predict(1, street: Street.flop);
      for (var i = 0; i < 25; i++) {
        p.memory.observe('fold:river:small:hu', 1);
        p.memory.observe('fold:river:small:hu@1', 1);
      }
      expect(predict(1), greaterThan(baseline + .3));
      expect(predict(1), greaterThan(predict(2)));
      // What was seen on the river says nothing about the flop.
      expect(predict(1, street: Street.flop), closeTo(flopBefore, 1e-12));
      expect(predict(1, fraction: 1), lessThan(predict(1)));
      p.isAllIn = true;
      expect(predict(1), 0);
    },
  );
  test(
    'every bot and hero generates public observations without mutating input',
    () {
      final s = river();
      final next = applyAction(s, 1, const Action.call());
      expect(s.observations, isEmpty);
      expect(s.players[1].memory.values, isEmpty);
      expect(next.observations.last.seat, 1);
      expect(next.players[1].memory.values['fold:river:small:hu'], [0, 1]);
    },
  );
  test(
    'only exposed contenders teach weak aggression, never learning-reveal folds',
    () {
      final s = river();
      s.observations = [bet(), bet(seat: 2)];
      s.players[2].hole = ['7h', '6h'];
      observeExposedShowdown(s, [0, 1]);
      expect(s.players[0].memory.values['weak:river:small:hu'], [1, 1]);
      expect(s.players[2].memory.values, isEmpty);
      // A set betting for value is not a bluff just because it later loses.
      s.observations = [bet(seat: 1)];
      observeExposedShowdown(s, [1]);
      expect(s.players[1].memory.values['weak:river:small:hu'], [0, 1]);
    },
  );
  test(
    'range and decisions ignore opponents private cards, ranges, deck and dials',
    () {
      final a = river();
      a.observations = [bet()];
      final b = a.clone();
      b.players[0].hole = ['Ks', 'Kh'];
      b.players[0].archetype = Archetype.station;
      b.botRanges[0] = ['KK'];
      b.deck = b.deck.reversed.toList();
      b.players[0].bluffAttempts = 100;
      b.players[0].bluffWins = 100;
      expect(
        publicOpponentCombos(a, a.players[0], a.players[1].hole!),
        publicOpponentCombos(b, b.players[0], b.players[1].hole!),
      );
      for (var seed = 0; seed < 12; seed++) {
        final x = decideBot(a.clone(), 1, rng: Random(seed));
        final y = decideBot(b.clone(), 1, rng: Random(seed));
        expect(
          (x.action.type, x.action.amount),
          (y.action.type, y.action.amount),
        );
      }
    },
  );
  test('caught bluffs increase weak combos, observed value reduces them', () {
    final s = river();
    s.observations = [bet()];
    final p = s.players[0];
    final unknown = observedWeakRate(p, bet());
    for (var i = 0; i < 25; i++) {
      p.memory.observe('weak:river:small:hu', 1);
    }
    expect(observedWeakRate(p, bet()), greaterThan(unknown));
    final bluffing = publicOpponentCombos(s, p, s.players[1].hole!);
    p.memory.values.clear();
    for (var i = 0; i < 25; i++) {
      p.memory.observe('weak:river:small:hu', 0);
    }
    final value = publicOpponentCombos(s, p, s.players[1].hole!);
    double weakShare(List<List<int>> combos) =>
        combos
            .where(
              (c) =>
                  categoryOfScore(
                    evaluateScore([...c, ...s.board.map(cardToInt)]),
                  ) ==
                  HandCategory.highCard,
            )
            .length /
        combos.length;
    expect(weakShare(bluffing), greaterThan(weakShare(value)));
  });
  test('a bluff catcher continues more against repeatedly exposed bluffs', () {
    final s = river();
    s.players[1].hole = ['8s', '7h'];
    s.players[1].archetype = Archetype.tag;
    s.players[0].vpipThisHand = true;
    s.observations = [bet(wager: 250)];
    s.pot = 550;
    s.currentBet = 250;
    s.players[0].committed = 250;
    int continues(bool bluffer) {
      s.players[0].memory.values.clear();
      for (var n = 0; n < 25; n++) {
        s.players[0].memory.observe('weak:river:medium:hu', bluffer ? 1 : 0);
      }
      var count = 0;
      for (var n = 0; n < 32; n++) {
        if (decideBot(s.clone(), 1, rng: Random(n)).action.type !=
            ActionType.fold) {
          count++;
        }
      }
      return count;
    }

    final value = continues(false);
    final bluff = continues(true);
    expect(bluff, greaterThan(value), reason: 'bluffs=$bluff, value=$value');
  });

  test(
    'multiway bluff must get through everyone; losing bluffs are rejected',
    () {
      final s = river();
      final one = fieldFoldProbability(
        [s.players[0]],
        bettor: 1,
        street: Street.flop,
        fraction: .6,
      );
      final two = fieldFoldProbability(
        [s.players[0], s.players[2]],
        bettor: 1,
        street: Street.flop,
        fraction: .6,
      );
      expect(two, lessThan(one));
      expect(
        profitableBluff(foldProbability: .1, equity: .05, pot: 100, risk: 80),
        false,
      );
      expect(
        profitableBluff(foldProbability: .8, equity: .05, pot: 100, risk: 60),
        true,
      );
    },
  );
  /* ------------------------------------------------------------------
     The range update, as frequency x relative propensity.

     Each test below is a property the old formula violated. It multiplied a
     hand's weight by `floor + (1 - weak) * strength^k + weak * bluff`, none
     of it normalised, so the bluff share was whatever fell out, a bigger bet
     read as weaker, and a check barely moved anything.
     ------------------------------------------------------------------ */
  group('reading a range from an action', () {
    const board = ['Kc', '8d', '3h', '2s', '9c'];
    ObservedAction act(
      ActionType type, {
      int wager = 0,
      int price = 0,
      int pot = 300,
      Street street = Street.river,
    }) => ObservedAction(
      seat: 0,
      street: street,
      type: type,
      pot: pot,
      price: price,
      wager: wager,
      opponents: 1,
      board: board,
      aggressor: type == ActionType.call ? 1 : 0,
    );
    int category(List<int> c) =>
        categoryOfScore(evaluateScore([...c, ...board.map(cardToInt)])).index;
    // "Air" is no pair at all; "strong" is two pair or better.
    double air(List<List<int>> combos) =>
        combos.where((c) => category(c) == 0).length / combos.length;
    double strong(List<List<int>> combos) =>
        combos.where((c) => category(c) >= 2).length / combos.length;
    List<List<int>> rangeAfter(
      List<ObservedAction> events, [
      void Function(OpponentMemory m)? teach,
    ]) {
      final s = river();
      s.observations = events;
      teach?.call(s.players[0].memory);
      return publicOpponentCombos(s, s.players[0], s.players[1].hole!);
    }

    test('a bigger bet reads as a stronger range, never a weaker one', () {
      // The inversion. A larger bet raised the exponent on strength, which
      // shrank the value term for EVERY hand while the bluff term and the
      // floor stood still — so a pot-sized bet was modelled as more
      // bluff-heavy than a half-pot one. Over 3000 hands a large turn bet was
      // read as 33% weak when it was 7%.
      final small = rangeAfter([act(ActionType.bet, wager: 90)]);
      final medium = rangeAfter([act(ActionType.bet, wager: 180)]);
      final large = rangeAfter([act(ActionType.bet, wager: 330)]);
      // Size sharpens the VALUE part: the bigger the bet, the stronger the
      // made hands behind it.
      expect(strong(large), greaterThan(strong(medium)));
      expect(strong(medium), greaterThan(strong(small)));
      // The bluff part is the weak rate whatever the size — the next test
      // holds it there — so a bigger bet is no longer the more bluff-heavy
      // one. Every size sits within three points of the same share.
      for (final r in [small, medium, large]) {
        expect(air(r), closeTo(air(medium), .03));
      }
    });

    test('the bluff share of a bet is the weak rate, at any size', () {
      // One quantity under one name. A showdown scores a bet "weak" when the
      // hand had nothing made, and the model gives exactly that share of a
      // bet to hands with nothing made — so a player shown bluffing most of
      // their river bets is read as bluffing most of them. The two used to be
      // different sets (a showdown counted "under half against a random
      // hand", the model spread the share over pairs and draws), and a player
      // shown bluffing 58% of the time was read at 22% — what an unknown
      // player's bets hold anyway.
      final p = river().players[0];
      for (final wager in [90, 180, 330]) {
        final fraction = wager / 300;
        final key =
            'weak:river:${fraction <= .4
                ? 'small'
                : fraction <= .85
                ? 'medium'
                : 'large'}:hu';
        for (final shown in [0, 12, 30, 60]) {
          List<List<int>> read() =>
              rangeAfter([act(ActionType.bet, wager: wager)], (m) {
                for (var i = 0; i < 60; i++) {
                  m.observe(key, i < shown ? 1 : 0);
                }
              });
          p.memory.values.clear();
          for (var i = 0; i < 60; i++) {
            p.memory.observe(key, i < shown ? 1 : 0);
          }
          final learned = weakRate(p, Street.river, fraction, 1);
          expect(
            air(read()),
            closeTo(learned, .05),
            reason: 'wager $wager, $shown of 60 shown weak',
          );
        }
      }
    });

    test('an honest player\'s small flop bet is not read as air', () {
      // Where the split between the two halves earns its keep. A small bet
      // has a flat value curve, and on the flop most of a range is unpaired;
      // if unpaired hands could also "bet for value" they would flood back
      // in through that half, and a player never once shown betting without
      // a hand would be read as doing it a fifth of the time.
      const flop = ['Kc', '8d', '3h'];
      List<List<int>> read(void Function(OpponentMemory m) teach) {
        final s = river();
        s.street = Street.flop;
        s.board = List.of(flop);
        s.observations = [
          ObservedAction(
            seat: 0,
            street: Street.flop,
            type: ActionType.bet,
            pot: 300,
            price: 0,
            wager: 90,
            opponents: 1,
            board: flop,
            aggressor: 0,
          ),
        ];
        teach(s.players[0].memory);
        return publicOpponentCombos(s, s.players[0], s.players[1].hole!);
      }

      double unpaired(List<List<int>> combos) =>
          combos
              .where(
                (c) =>
                    categoryOfScore(
                      evaluateScore([...c, ...flop.map(cardToInt)]),
                    ).index ==
                    0,
              )
              .length /
          combos.length;
      final p = river().players[0];
      for (var i = 0; i < 60; i++) {
        p.memory.observe('weak:flop:small:hu', 0);
      }
      final learned = weakRate(p, Street.flop, .3, 1);
      expect(learned, lessThan(.08));
      final honest = read((m) {
        for (var i = 0; i < 60; i++) {
          m.observe('weak:flop:small:hu', 0);
        }
      });
      expect(unpaired(honest), closeTo(learned, .05));
    });

    test('a weak hand at showdown is one with nothing made, draw or not', () {
      // The same test in both places, so a draw counts: betting one is a
      // semi-bluff, and the model takes its bluffs from draws first.
      ObservedAction flopBet() => ObservedAction(
        seat: 0,
        street: Street.flop,
        type: ActionType.bet,
        pot: 300,
        price: 0,
        wager: 150,
        opponents: 1,
        board: const ['Kc', '8d', '3h'],
      );
      List<double>? after(List<String> hole) {
        final s = river();
        s.players[0].hole = hole;
        s.observations = [flopBet()];
        observeExposedShowdown(s, [0]);
        return s.players[0].memory.values['weak:flop:medium:hu'];
      }

      expect(after(['7c', '6c']), [1, 1], reason: 'seven-high');
      expect(after(['Ac', 'Qc']), [1, 1], reason: 'overcards, still no pair');
      expect(after(['9h', '9s']), [0, 1], reason: 'a pair of its own');
      expect(after(['Kd', '2c']), [0, 1], reason: 'top pair');
      expect(after(['8s', '8h']), [0, 1], reason: 'a set');
    });

    test('a check caps a range by how often the player would have bet', () {
      // A check is the bet that did not happen: the complement, by the same
      // frequency. Against somebody who bets nearly every time, a check says
      // "nothing here"; against somebody who almost never bets it says
      // almost nothing — and no rule has to know which is which.
      final untouched = rangeAfter(const []);
      void bets(OpponentMemory m, int often) {
        for (var i = 0; i < 40; i++) {
          m.observe('bet:river:hu', i < often ? 1 : 0);
        }
      }

      final fromABettor = rangeAfter([
        act(ActionType.check),
      ], (m) => bets(m, 36));
      final fromAPassive = rangeAfter([
        act(ActionType.check),
      ], (m) => bets(m, 2));
      // Measured: a check keeps under half the strong hands of somebody who
      // bets nine times in ten, and about four fifths of them when the
      // player bets one time in twenty.
      expect(strong(fromABettor), lessThan(strong(untouched) * .5));
      expect(strong(fromAPassive), greaterThan(strong(untouched) * .7));
      expect(strong(fromABettor), lessThan(strong(fromAPassive)));
    });

    test('somebody who bets every time cannot have it every time', () {
      // The cap. No showdown is needed to stop believing a relentless
      // bettor: the strong end of the range fills up and the rest is pulled
      // in until the frequency is met.
      void bets(OpponentMemory m, int often) {
        for (var i = 0; i < 40; i++) {
          m.observe('bet:river:hu', i < often ? 1 : 0);
        }
      }

      final untouched = rangeAfter(const []);
      final relentless = rangeAfter([
        act(ActionType.bet, wager: 180),
      ], (m) => bets(m, 39));
      final ordinary = rangeAfter([act(ActionType.bet, wager: 180)]);
      final rare = rangeAfter([
        act(ActionType.bet, wager: 180),
      ], (m) => bets(m, 2));
      // Betting 39 times in 40, the bet has told us almost nothing: the
      // range is most of the way back to what it was before any action.
      // Measured: strong hands are 15% of the untouched range, 40% of an
      // ordinary bettor's, and 18% of the relentless one's.
      final believed = strong(ordinary) - strong(untouched);
      expect(believed, greaterThan(.1), reason: 'an ordinary bet means a hand');
      expect(
        strong(relentless) - strong(untouched),
        lessThan(believed * .25),
        reason: 'a relentless one barely does',
      );
      expect(air(relentless), greaterThan(air(ordinary) * 2));
      // And the other way: a bet from somebody who almost never bets is at
      // least as strong as an ordinary one.
      expect(strong(rare), greaterThanOrEqualTo(strong(ordinary)));
    });

    test('what the board made by itself is not a hand', () {
      // Six-high on K K 7 7 is two pair by the book and nothing at the
      // table. It was scored as two pair, so a bet with it was learned as a
      // value bet and read as one.
      List<double>? after(List<String> board, List<String> hole) {
        final s = river();
        s.players[0].hole = hole;
        s.observations = [
          ObservedAction(
            seat: 0,
            street: board.length == 4 ? Street.turn : Street.river,
            type: ActionType.bet,
            pot: 300,
            price: 0,
            wager: 150,
            opponents: 1,
            board: board,
          ),
        ];
        observeExposedShowdown(s, [0]);
        final key = 'weak:${board.length == 4 ? 'turn' : 'river'}:medium:hu';
        return s.players[0].memory.values[key];
      }

      const doublePaired = ['Kc', 'Kd', '7h', '7s'];
      expect(after(doublePaired, ['6h', '5h']), [1, 1], reason: 'six-high');
      expect(after(doublePaired, ['Ah', 'Qd']), [1, 1], reason: 'ace-high');
      expect(after(doublePaired, ['2c', '2d']), [
        1,
        1,
      ], reason: 'deuces, counterfeited');
      expect(
        after(doublePaired, ['8s', '8h']),
        [0, 1],
        reason: 'eights make a better two pair of their own',
      );
      expect(after(doublePaired, ['Ks', '2c']), [0, 1], reason: 'a full house');
      expect(
        after(const ['Kc', 'Kd', '7h', '7s', '2c'], ['4h', '3h']),
        [1, 1],
        reason: 'the river, with a kicker that plays',
      );
      const quads = ['7c', '7d', '7h', '7s'];
      expect(after(quads, ['6h', '5h']), [1, 1], reason: 'the board\'s quads');
    });

    test('a call still means a hand after the caller is all-in', () {
      // A call is read against how often the player folds. For somebody
      // all-in NOW the prediction of a fold is zero — and reading their past
      // calls through that prediction said they never fold, so the calls
      // told us nothing: after calling the flop and the turn a range was
      // 0.7% missed hands with chips behind and 48% without.
      List<List<int>> twoCalls({required bool allIn}) {
        final s = river();
        s.players[0].isAllIn = allIn;
        s.observations = [
          act(ActionType.call, price: 75, pot: 175, street: Street.flop),
          act(ActionType.call, price: 250, pot: 500, street: Street.turn),
        ];
        return publicOpponentCombos(s, s.players[0], s.players[1].hole!);
      }

      final behind = twoCalls(allIn: false);
      final shoved = twoCalls(allIn: true);
      expect(air(behind), lessThan(.1));
      expect(shoved, behind, reason: 'being all-in now changes no past call');
      // The prediction itself is still zero: nobody all-in can fold.
      final p = river().players[0]..isAllIn = true;
      expect(
        foldProbability(
          p,
          bettor: 1,
          street: Street.river,
          fraction: .66,
          opponents: 1,
        ),
        0,
      );
      expect(
        foldRate(
          p,
          bettor: 1,
          street: Street.river,
          fraction: .66,
          opponents: 1,
        ),
        greaterThan(.3),
      );
    });

    test('a short stack\'s call is filed, and read, at the price it paid', () {
      // Fifty chips into a bet of three hundred is a small price to the
      // player paying it. It was recorded that way and read as a large one.
      final s = river();
      s.pot = 600; // 300 in the middle, 300 bet
      s.currentBet = 300;
      s.players[0].committed = 300;
      s.players[1].stack = 50;
      final next = applyAction(s, 1, const Action.call());
      expect(next.observations.last.price, 50);
      expect(
        next.players[1].memory.values.containsKey('fold:river:small:hu'),
        isTrue,
      );
    });

    test('a call from a folder is a hand; from a station, very little', () {
      final call = act(ActionType.call, price: 100, pot: 400);
      void folds(OpponentMemory m, int often) {
        for (var i = 0; i < 40; i++) {
          m.observe('fold:river:small:hu', i < often ? 1 : 0);
        }
      }

      final folder = rangeAfter([call], (m) => folds(m, 36));
      final station = rangeAfter([call], (m) => folds(m, 2));
      expect(air(folder), lessThan(air(station) * .6));
      expect(strong(folder), greaterThan(strong(station)));
    });

    test('bluffing fades street by street in the prior', () {
      // Measured weak share of bets over 3000 hands: 14% / 11% / 6%. One
      // flat prior had the river as bluff-heavy as the flop.
      final p = river().players[0];
      final flop = weakRate(p, Street.flop, .6, 1);
      final turn = weakRate(p, Street.turn, .6, 1);
      final riverRate = weakRate(p, Street.river, .6, 1);
      expect(flop, greaterThan(turn));
      expect(turn, greaterThan(riverRate));
      expect(riverRate, lessThan(.1));
    });

    test('a raise shown down says nothing about this player\'s bets', () {
      // Raises are far more often weak than bets are — measured, about one
      // in five against one in ten — so one pooled rate would have read
      // every bet as bluffier than it is the moment a bluff-raise was shown.
      ObservedAction shown({required int price}) => ObservedAction(
        seat: 0,
        street: Street.river,
        type: price > 0 ? ActionType.raise : ActionType.bet,
        pot: 300,
        price: price,
        wager: 100,
        opponents: 1,
        board: board,
      );
      final s = river();
      final p = s.players[0]..hole = ['7h', '6h']; // seven-high: weak
      final bet0 = weakRate(p, Street.river, 100 / 300, 1);
      final raise0 = weakRate(p, Street.river, 100 / 300, 1, raise: true);
      for (var i = 0; i < 20; i++) {
        s.observations = [shown(price: 60)];
        observeExposedShowdown(s, [0]);
      }
      expect(
        weakRate(p, Street.river, 100 / 300, 1, raise: true),
        greaterThan(raise0 + .3),
        reason: 'twenty weak raises teach the raise',
      );
      expect(
        weakRate(p, Street.river, 100 / 300, 1),
        closeTo(bet0, 1e-12),
        reason: '…and leave the bet alone',
      );
      // And the other way round.
      p.memory.values.clear();
      for (var i = 0; i < 20; i++) {
        s.observations = [shown(price: 0)];
        observeExposedShowdown(s, [0]);
      }
      expect(weakRate(p, Street.river, 100 / 300, 1), greaterThan(bet0 + .3));
      expect(
        weakRate(p, Street.river, 100 / 300, 1, raise: true),
        closeTo(raise0, 1e-12),
      );
    });

    test('no memory, however extreme, breaks a read', () {
      // Every key the model reads, driven to never / always / noise over one
      // observation or a thousand, under up to eight arbitrary actions.
      const keys = [
        'bet:flop:hu', 'bet:turn:hu', 'bet:river:hu', //
        'fold:made', 'fold:asked', 'fold:made:river', 'fold:asked:river',
        'weak:river:small:hu', 'weak:river:medium:hu', 'weak:river:large:hu',
        'weak:raise:river:large:hu', 'fold:river:small:hu',
        'fold:river:large:hu@1',
      ];
      final r = Random(5);
      for (var trial = 0; trial < 300; trial++) {
        final s = river();
        s.currentBet = 0;
        s.players[0].committed = 0;
        final m = s.players[0].memory;
        for (final k in keys) {
          final mode = r.nextInt(4);
          if (mode == 0) continue;
          final n = const [1, 5, 1000][r.nextInt(3)];
          for (var i = 0; i < n; i++) {
            m.observe(
              k,
              mode == 1
                  ? 0
                  : mode == 2
                  ? 1
                  : r.nextDouble(),
            );
          }
        }
        s.observations = [
          for (var i = 0; i < r.nextInt(9); i++)
            () {
              final street =
                  const [Street.flop, Street.turn, Street.river][r.nextInt(3)];
              return ObservedAction(
                seat: 0,
                street: street,
                type:
                    const [
                      ActionType.bet,
                      ActionType.raise,
                      ActionType.call,
                      ActionType.check,
                    ][r.nextInt(4)],
                pot: 300,
                price: const [0, 0, 60, 300, 4000][r.nextInt(5)],
                wager: const [0, 1, 90, 180, 330, 5000][r.nextInt(6)],
                opponents: 1 + r.nextInt(3),
                board: board.sublist(
                  0,
                  street == Street.flop
                      ? 3
                      : street == Street.turn
                      ? 4
                      : 5,
                ),
                aggressor: 1,
              );
            }(),
        ];
        final read = readRange(s, s.players[0], s.players[1].hole!);
        expect(
          read.weights.every((w) => w.isFinite && w >= 0),
          isTrue,
          reason: 'trial $trial',
        );
        expect(
          read.weights.any((w) => w > 0),
          isTrue,
          reason: 'trial $trial: the range collapsed to nothing',
        );
        final combos = read.combosForEquity();
        expect(combos, isNotEmpty, reason: 'trial $trial');
        expect(combos.length, lessThan(20000), reason: 'trial $trial');
        for (final frequency in [0.0, .01, .5, .99, 1.0]) {
          final (cw, reached) = read.continuing(frequency);
          expect(reached.isFinite, isTrue, reason: 'trial $trial');
          expect(cw.every((w) => w.isFinite && w >= 0), isTrue);
          final (bw, bets) = read.betting(frequency, r.nextDouble());
          expect(bets.isFinite, isTrue, reason: 'trial $trial');
          expect(bw.every((w) => w.isFinite && w >= 0), isTrue);
        }
      }
    });

    test('how often a player bets is learned from public play alone', () {
      final s = river();
      s.currentBet = 0;
      s.players[0].committed = 0;
      s.aggressor = null;
      final before = betFrequency(s.players[1], Street.river, 1);
      var t = s;
      for (var i = 0; i < 12; i++) {
        t = applyAction(s, 1, const Action.check());
        s.players[1].memory.values.addAll(t.players[1].memory.values);
      }
      expect(s.players[1].memory.values['bet:river:hu']![1], greaterThan(0));
      expect(betFrequency(s.players[1], Street.river, 1), lessThan(before));
      // Raises and calls are not "bet when checked to" and must not count.
      final faced = river();
      final next = applyAction(faced, 1, const Action.call());
      expect(next.players[1].memory.values.containsKey('bet:river:hu'), false);
    });

    test('a light hand is not dealt in at a twelfth of the heaviest', () {
      // Replication used twelve levels with a floor of one copy, so a hand at
      // 2% of the top weight was represented at 8% — and after a bet it is
      // the many weak hands that sit down there.
      final combos = rangeAfter([act(ActionType.bet, wager: 330)], (m) {
        for (var i = 0; i < 60; i++) {
          m.observe('weak:river:large:hu', 0);
        }
      });
      final copies = <String, int>{};
      for (final c in combos) {
        copies['${c[0]}-${c[1]}'] = (copies['${c[0]}-${c[1]}'] ?? 0) + 1;
      }
      final most = copies.values.reduce(max);
      final least = copies.values.reduce(min);
      expect(most / least, greaterThan(12));
      // Bounded, because turn and river equity enumerates the list exactly.
      expect(combos.length, lessThan(5200));
    });
  });

  /* ------------------------------------------------------------------
     The fold model: what the price asks for, times how this player
     answers prices.

     It used to be `0.45 + (fraction - 0.6) * 0.12` — 42% to 50% for
     everything, while the truth ran from 25% to 76% — refined by a table of
     street-and-size contexts each met about once a session.
     ------------------------------------------------------------------ */
  group('how often a player folds', () {
    /// A river spot where seat 1 faces a bet of [bet] into a pot of [pot].
    TableState facing(int bet, {int pot = 300, Street street = Street.river}) {
      final s = river();
      s.street = street;
      s.board =
          street == Street.flop
              ? ['Kc', '8d', '3h']
              : street == Street.turn
              ? ['Kc', '8d', '3h', '2s']
              : ['Kc', '8d', '3h', '2s', '9c'];
      s.pot = pot + bet;
      s.currentBet = bet;
      s.players[0].committed = bet;
      return s;
    }

    /// Seat 1 faces [times] bets and answers each with [answer]; the public
    /// evidence accumulates on the returned player.
    Player after(int times, Action Function(int i) answer, {int bet = 100}) {
      final s = facing(bet);
      for (var i = 0; i < times; i++) {
        final next = applyAction(s, 1, answer(i));
        s.players[1].memory.values
          ..clear()
          ..addAll(next.players[1].memory.clone().values);
      }
      return s.players[1];
    }

    double predict(
      Player p, {
      Street street = Street.river,
      double fraction = .66,
      int opponents = 1,
    }) => foldProbability(
      p,
      bettor: 0,
      street: street,
      fraction: fraction,
      opponents: opponents,
    );

    test('a bet asks for b / (P + b), and a crowd for more', () {
      expect(foldAsked(1 / 3, 1), closeTo(.25, 1e-9));
      expect(foldAsked(1, 1), closeTo(.5, 1e-9));
      expect(foldAsked(2, 1), closeTo(2 / 3, 1e-9));
      expect(foldAsked(1, 3), greaterThan(foldAsked(1, 1)));
      expect(foldAsked(-1, 1), 0);
    });

    test('a bigger bet folds out far more than a small one', () {
      // The flat prior moved 8 points between a third-pot and a pot-sized
      // bet. Reality moved forty.
      final p = river().players[1];
      for (final street in [Street.flop, Street.turn, Street.river]) {
        final small = predict(p, street: street, fraction: 1 / 3);
        final medium = predict(p, street: street, fraction: 2 / 3);
        final large = predict(p, street: street, fraction: 1);
        expect(medium, greaterThan(small + .1), reason: '$street');
        expect(large, greaterThan(medium + .08), reason: '$street');
        expect(large - small, greaterThan(.25), reason: '$street');
      }
    });

    test('later streets start a little higher than the flop', () {
      final p = river().players[1];
      expect(
        predict(p, street: Street.turn),
        greaterThan(predict(p, street: Street.flop)),
      );
      expect(
        predict(p, street: Street.river),
        greaterThan(predict(p, street: Street.turn)),
      );
    });

    test('one number per player, moved by every bet they face', () {
      // The reason it is not a table. A player meets any one street-and-size
      // spot about once in 250 hands, so nothing specific to the spot can be
      // learned in a session — but how readily they fold can, from every bet
      // they face, and it carries to spots never seen. Fifteen folds to
      // third-pot river bets say something about a pot-sized turn bet.
      final fresh = river().players[1];
      final folder = after(15, (_) => const Action.fold(), bet: 100);
      final caller = after(15, (_) => const Action.call(), bet: 100);
      for (final (street, fraction) in [
        (Street.turn, 1.0),
        (Street.flop, .66),
        (Street.river, 1.0),
      ]) {
        final base = predict(fresh, street: street, fraction: fraction);
        expect(
          predict(folder, street: street, fraction: fraction),
          greaterThan(base + .08),
          reason: 'folder, $street $fraction',
        );
        expect(
          predict(caller, street: street, fraction: fraction),
          lessThan(base - .08),
          reason: 'caller, $street $fraction',
        );
      }
    });

    test('everybody folding is each fold in turn, with one fewer still in', () {
      // The chance of the next fold GIVEN the ones before it. The last player
      // to answer is heads-up against the bet, which is how their fold is
      // recorded; pricing each as facing the whole crowd credited a multiway
      // bluff with about a third more fold equity than the record holds.
      final s = river();
      final a = s.players[0];
      final b = s.players[2];
      double one(Player q, int opponents) => foldProbability(
        q,
        bettor: 1,
        street: Street.flop,
        fraction: .66,
        opponents: opponents,
      );
      final both = fieldFoldProbability(
        [a, b],
        bettor: 1,
        street: Street.flop,
        fraction: .66,
      );
      expect(both, closeTo(one(a, 2) * one(b, 1), 1e-12));
      expect(both, lessThan(one(a, 2) * one(b, 2)));
      expect(
        fieldFoldProbability(
          [a],
          bettor: 1,
          street: Street.flop,
          fraction: .66,
        ),
        closeTo(one(a, 1), 1e-12),
      );
      // Each at the price THEY face, which differs when stacks do.
      double at(Player q, double fraction, int opponents) => foldProbability(
        q,
        bettor: 1,
        street: Street.flop,
        fraction: fraction,
        opponents: opponents,
      );
      // In the order they answer, round the table from the bettor at seat 1:
      // seat 2 first, with two still in, then seat 0, heads-up.
      expect(
        fieldFoldProbability(
          [a, b],
          bettor: 1,
          street: Street.flop,
          fraction: 0,
          fractions: const [.9, .2],
        ),
        closeTo(at(b, .2, 2) * at(a, .9, 1), 1e-12),
      );
      // …so the order the list happens to be in changes nothing. Make seat 0
      // a station heads-up and it is still seat 0 who is priced that way.
      for (var i = 0; i < 30; i++) {
        a.memory.observe('fold:flop:medium:hu', 0);
        a.memory.observe('fold:flop:medium:hu@1', 0);
      }
      double inOrder(List<Player> order) => fieldFoldProbability(
        order,
        bettor: 1,
        street: Street.flop,
        fraction: .66,
      );
      expect(inOrder([a, b]), closeTo(inOrder([b, a]), 1e-12));
      expect(inOrder([a, b]), closeTo(one(b, 2) * one(a, 1), 1e-12));
      expect(one(a, 1), lessThan(one(b, 1) - .2), reason: 'the station');
    });

    test('it stays a probability whatever has been seen', () {
      final folder = after(60, (_) => const Action.fold());
      final caller = after(60, (_) => const Action.call());
      for (final p in [folder, caller]) {
        for (final fraction in [0.0, .05, .33, 1.0, 3.0, 40.0]) {
          for (final n in [1, 4]) {
            final f = predict(p, fraction: fraction, opponents: n);
            expect(f, inInclusiveRange(.04, .94), reason: '$fraction x$n');
          }
        }
      }
    });
  });

  group('asking the next question of a range', () {
    test('the part that continues is stronger, and as wide as asked', () {
      final s = river();
      final read = readRange(s, s.players[0], s.players[1].hole!);
      final board = s.board.map(cardToInt).toList();
      double strong(List<double> w) {
        var hit = 0.0;
        var mass = 0.0;
        for (var i = 0; i < read.combos.length; i++) {
          mass += w[i];
          if (categoryOfScore(
                evaluateScore([...read.combos[i], ...board]),
              ).index >=
              2) {
            hit += w[i];
          }
        }
        return hit / mass;
      }

      final whole = strong(read.weights);
      for (final frequency in [.2, .4, .7]) {
        final (weights, reached) = read.continuing(frequency);
        expect(reached, closeTo(frequency, .02), reason: 'asked $frequency');
        expect(strong(weights), greaterThan(whole), reason: 'asked $frequency');
      }
      // The tighter the continue, the stronger what is left.
      expect(
        strong(read.continuing(.2).$1),
        greaterThan(strong(read.continuing(.7).$1)),
      );
      // And so is the part that bets when checked to.
      final (betting, bets) = read.betting(.35, .1);
      expect(bets, closeTo(.35, .02));
      expect(strong(betting), greaterThan(whole));
    });

    test('before the flop there is no board to ask it on', () {
      final s = river();
      s.board = [];
      final read = readRange(s, s.players[0], s.players[1].hole!);
      final (weights, reached) = read.continuing(.3);
      expect(weights, read.weights);
      expect(reached, .3);
    });
  });

  test(
    'memory and pending action contexts survive save/resume, legacy defaults empty',
    () {
      final s = river();
      s.observations = [bet()];
      s.aggressorPreflop = 0;
      s.players[0].memory.observe('weak:river:small:hu', 1);
      s.players[1].bluffedThisHand = true;
      final restored = tableStateFromJson(tableStateToJson(s));
      expect(restored.observations.single.board, s.board);
      expect(restored.players[0].memory.toJson(), s.players[0].memory.toJson());
      expect(restored.aggressorPreflop, 0);
      expect(restored.players[1].bluffedThisHand, true);
      final old = tableStateToJson(s)..remove('observations');
      expect(tableStateFromJson(old).observations, isEmpty);
      restored.players[0].memory.observe('weak:river:small:hu', 0);
      expect(s.players[0].memory.values['weak:river:small:hu'], [1, 1]);
    },
  );
}
