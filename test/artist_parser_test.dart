import 'package:flutter_test/flutter_test.dart';
import 'package:sone/src/artist_parser.dart';

void main() {
  test('splits common feature formats without duplicating main artist', () {
    expect(parseTrackArtists('Artist A feat. Artist B'), [
      'Artist A',
      'Artist B',
    ]);
    expect(parseTrackArtists('Artist A ft. Artist B & Artist C'), [
      'Artist A',
      'Artist B',
      'Artist C',
    ]);
    expect(parseTrackArtists('Artist A (featuring Artist B, Artist C)'), [
      'Artist A',
      'Artist B',
      'Artist C',
    ]);
    expect(parseTrackArtists('Artist A при уч. Artist B'), [
      'Artist A',
      'Artist B',
    ]);
    expect(parseTrackArtists('Artist A with Artist B'), [
      'Artist A',
      'Artist B',
    ]);
  });

  test('splits delimiters while protecting band names and punctuation', () {
    expect(
      parseTrackArtists('Artist A, Artist B; Artist C / Artist D x Artist E'),
      ['Artist A', 'Artist B', 'Artist C', 'Artist D', 'Artist E'],
    );
    expect(parseTrackArtists('AC/DC'), ['AC/DC']);
    expect(parseTrackArtists('Tyler, The Creator'), ['Tyler, The Creator']);
    expect(parseTrackArtists('Tyler, The Creator feat. Kali Uchis'), [
      'Tyler, The Creator',
      'Kali Uchis',
    ]);
    expect(parseTrackArtists('Simon & Garfunkel'), ['Simon & Garfunkel']);
    expect(parseTrackArtists('Above & Beyond'), ['Above & Beyond']);
    expect(parseTrackArtists('Earth, Wind & Fire'), ['Earth, Wind & Fire']);
    expect(parseTrackArtists('Florence & The Machine'), [
      'Florence & The Machine',
    ]);
    expect(parseTrackArtists('Король и Шут'), ['Король и Шут']);
  });

  test(
    'extracts featured credits from track titles without misreading versions',
    () {
      expect(
        parseTrackArtists('Artist A', title: 'Midnight (feat. Artist B)'),
        ['Artist A', 'Artist B'],
      );
      expect(
        parseTrackArtists(
          'Artist A',
          title: 'Midnight [ft. Artist B, Artist C]',
        ),
        ['Artist A', 'Artist B', 'Artist C'],
      );
      expect(
        parseTrackArtists('Artist A', title: 'Midnight feat. Artist B (Live)'),
        ['Artist A', 'Artist B'],
      );
      expect(
        parseTrackArtists('Artist A', title: 'Midnight (Artist B Remix)'),
        ['Artist A'],
      );
      expect(parseTrackArtists('Artist A', title: 'Stay with Me'), [
        'Artist A',
      ]);
      expect(parseTrackArtists('Artist A', title: 'Memories (with You)'), [
        'Artist A',
      ]);
    },
  );

  test('respects explicit multi-tag lists and normalizes case duplicates', () {
    expect(
      parseTrackArtists(
        'Tyler, The Creator / Kali Uchis',
        explicitArtists: const ['Tyler, The Creator', 'Kali Uchis'],
      ),
      ['Tyler, The Creator', 'Kali Uchis'],
    );
    expect(parseTrackArtists('Artist A feat. artist a'), ['Artist A']);
    expect(preferredArtistLabel('artist a', 'Artist A'), 'Artist A');
    expect(preferredArtistLabel('Artist A', 'artist a'), 'Artist A');
  });
}
