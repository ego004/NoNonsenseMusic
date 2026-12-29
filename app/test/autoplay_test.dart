// Autoplay's trigger (when the queue asks the radio for more) and where its songs go in the queue.
import 'package:flutter_test/flutter_test.dart';
import 'package:nononsense/core/autoplay.dart';
import 'package:nononsense/core/models.dart';
import 'package:nononsense/core/play_queue.dart';

Track song(String name, {String source = 'jiosaavn', List<Listing> others = const []}) => Track(
    Listing(source: source, id: 'id-$name', title: name, artists: const ['Kai'], duration: 200), others);

PlayQueue queueOf(int count, {int at = 0}) =>
    PlayQueue()..load([for (var i = 0; i < count; i++) song('s$i')], at, shuffled: false);

void main() {
  test('asks when two songs or fewer are left, not before', () {
    final autoplay = Autoplay();
    expect(autoplay.due(queueOf(5), enabled: true), isNull, reason: '4 left');
    expect(autoplay.due(queueOf(5, at: 1), enabled: true), isNull, reason: '3 left');
    expect(autoplay.due(queueOf(5, at: 2), enabled: true), isNotNull, reason: '2 left');
  });

  test('once per last song: the same last song is not asked about again, a new last song is', () {
    final autoplay = Autoplay();
    final q = queueOf(3, at: 1);
    expect(autoplay.due(q, enabled: true)!.lastId, 'jiosaavn:id-s2');
    expect(autoplay.due(q, enabled: true), isNull);
    q.appendAutoplay(song('radio'));
    expect(autoplay.due(q, enabled: true)!.lastId, 'jiosaavn:id-radio');
    autoplay.reset();
    expect(autoplay.due(q, enabled: true), isNotNull, reason: 'a new queue starts over');
  });

  test('every refill follows the last song the user chose, never one Autoplay added', () {
    final autoplay = Autoplay();
    final q = queueOf(2, at: 1);
    expect(autoplay.due(q, enabled: true)!.seed.id, 'id-s1');
    q
      ..appendAutoplay(song('r1'))
      ..appendAutoplay(song('r2'));
    expect(autoplay.due(q, enabled: true)!.seed.id, 'id-s1', reason: 'not r2: seeded from it, refills drifted off');
    q
      ..append(song('mine'))
      ..appendAutoplay(song('r3'))
      ..moveTo(3);
    expect(autoplay.due(q, enabled: true)!.seed.id, 'id-mine', reason: 'a song the user queues is the station from then on');
  });

  test('with one song repeating, yes: ⏭ needs somewhere to go', () {
    expect(Autoplay().due(queueOf(2)..repeat = Repeat.one, enabled: true), isNotNull);
  });

  test('a request that failed is made again', () {
    final autoplay = Autoplay();
    final q = queueOf(2);
    expect(autoplay.due(q, enabled: true), isNotNull);
    expect(autoplay.due(q, enabled: true), isNull, reason: 'being asked');
    autoplay.failed(q.tracks.last);
    expect(autoplay.due(q, enabled: true), isNotNull);
  });

  test('a late failure for a queue that is gone does not ask twice for the new one', () {
    final autoplay = Autoplay();
    final old = queueOf(2), now = queueOf(3, at: 1);
    expect(autoplay.due(old, enabled: true), isNotNull);
    expect(autoplay.due(now, enabled: true), isNotNull);
    autoplay.failed(old.tracks.last);
    expect(autoplay.due(now, enabled: true), isNull, reason: 'its own request is still out');
  });

  test('never while the queue repeats, with Autoplay off, or while a jam decides', () {
    final autoplay = Autoplay();
    final q = queueOf(2);
    q.repeat = Repeat.all;
    expect(autoplay.due(q, enabled: true), isNull);
    q.repeat = Repeat.off;
    expect(autoplay.due(q, enabled: false), isNull);
    expect(autoplay.due(q, enabled: true, blocked: true), isNull);
    expect(autoplay.due(q, enabled: true), isNotNull, reason: 'the refused calls did not use up the seed');
  });

  test('two of its songs left at once: the others it had lined up go, and it says so when it asks', () {
    final autoplay = Autoplay();
    final q = queueOf(1);
    for (var i = 0; i < 8; i++) {
      q.appendAutoplay(song('r$i'));
    }
    RadioRequest? next(double seconds) {
      autoplay.skipped(q.entries[q.index], seconds);
      q.moveTo(q.index + 1);
      return autoplay.due(q, enabled: true);
    }

    expect(next(5), isNull, reason: 's0 was yours, not one of its songs');
    expect(next(5), isNull, reason: 'one');
    expect(next(90), isNull, reason: 'heard for a while: the run is over');
    expect(next(5), isNull);
    final asked = next(5);
    expect((asked?.left, q.upcoming.length, q.current?.title), (2, 1, 'r4'));
    expect(next(5), isNull, reason: 'it starts counting again');
  });

  test('nothing in an empty queue', () {
    expect(Autoplay().due(PlayQueue(), enabled: true), isNull);
  });

  test('the seed is a video of the song: YouTube Music\'s copy, else YouTube\'s, else JioSaavn\'s (#24)', () {
    const jio = Listing(source: 'jiosaavn', id: 'j', title: 'Song', artists: ['Kai'], duration: 200);
    const video = Listing(source: 'youtube', id: 'v', title: 'Song', artists: ['Kai'], duration: 200);
    const music = Listing(source: 'ytmusic', id: 'm', title: 'Song', artists: ['Kai'], duration: 200);
    Listing seedOf(List<Listing> copies) =>
        Autoplay().due(PlayQueue()..load([Track(copies.first, copies, choosingVersion: false)], 0, shuffled: false), enabled: true)!.seed;
    expect(seedOf([jio, video, music]), music);
    expect(seedOf([jio, video]), video);
    expect(seedOf([jio]), jio);
  });

  test('every listing already in the queue is excluded, once, the newest 100 at most', () {
    final a = song('a', others: [const Listing(source: 'ytmusic', id: 'a2', title: 'a', artists: ['Kai'], duration: 200)]);
    final q = PlayQueue()..load([a, a, song('b')], 0, shuffled: false);
    final exclude = Autoplay().due(q, enabled: true)!.exclude.map((l) => l.key).toList();
    expect(exclude, ['jiosaavn:id-a', 'ytmusic:a2', 'jiosaavn:id-b']);

    final long = PlayQueue()..load([for (var i = 0; i < 150; i++) song('n$i')], 149, shuffled: false);
    final newest = Autoplay().due(long, enabled: true)!.exclude;
    expect((newest.length, newest.last.id, newest.first.id), (100, 'id-n149', 'id-n50'));
  });

  test('songs the user queues go before Autoplay\'s; Autoplay\'s stay last', () {
    final q = queueOf(2)..appendAutoplay(song('r1'))..appendAutoplay(song('r2'));
    q.append(song('mine1'));
    q.append(song('mine2'));
    expect(q.upNext.map((t) => t.title), ['s1', 'mine1', 'mine2', 'r1', 'r2']);
    expect(q.upcoming.map((e) => e.autoplay), [false, false, false, true, true]);
    q.setShuffle(true);
    q.setShuffle(false);
    expect(q.upNext.map((t) => t.title), ['s1', 'mine1', 'mine2', 'r1', 'r2'], reason: 'the order survives shuffle on and off');
  });
}
