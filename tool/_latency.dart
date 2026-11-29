// How long does a bot take to decide? Decisions run on the UI isolate.
import 'package:allin/engine/bot_brain.dart';
import 'package:allin/engine/hand_engine.dart';
import 'package:allin/engine/prng.dart';
import 'package:allin/engine/types.dart';

void main(List<String> args) {
  final hands = args.isNotEmpty ? int.parse(args[0]) : 200;
  final times = <String, List<int>>{};
  for (final seed in [11, 22]) {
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
        final la = legalActions(s);
        final key =
            s.street == Street.preflop
                ? 'preflop'
                : '${s.street.label} ${la.toCall > 0 ? "facing a bet" : "bet or check"}';
        final sw = Stopwatch()..start();
        final d = decideBot(s, seat, rng: rng);
        sw.stop();
        (times[key] ??= []).add(sw.elapsedMicroseconds);
        s = applyAction(s, seat, d.action);
        if (d.range != null) s.botRanges[seat] = d.range!;
      }
    }
  }
  // ignore: avoid_print
  print(
    '${"".padRight(22)}      n    mean     p50     p95     max   (ms, host)',
  );
  for (final k in times.keys.toList()..sort()) {
    final t = times[k]!..sort();
    String ms(num us) => (us / 1000).toStringAsFixed(1).padLeft(7);
    final mean = t.reduce((a, b) => a + b) / t.length;
    // ignore: avoid_print
    print(
      '${k.padRight(22)} ${t.length.toString().padLeft(6)} ${ms(mean)} ${ms(t[t.length ~/ 2])} ${ms(t[(t.length * .95).floor()])} ${ms(t.last)}',
    );
  }
}
