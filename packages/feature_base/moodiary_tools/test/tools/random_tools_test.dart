import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:moodiary_data/moodiary_data.dart';
import 'package:moodiary_models/moodiary_models.dart';
import 'package:moodiary_storage/moodiary_storage.dart';
import 'package:moodiary_storage/testing.dart';
import 'package:moodiary_tools/moodiary_tools.dart';

import '../support.dart';

void main() {
  late MoodiaryDatabase db;
  late TagRepository tagRepo;
  late DiaryRepository diaries;
  late CategoryRepository categories;
  late TestToolClient client;

  setUp(() {
    KVStore.installForTesting(MemoryKVStorage());
    addTearDown(KVStore.resetForTesting);
    db = openTestDatabase();
    addTearDown(db.close);
    tagRepo = TagRepository(db);
    diaries = DiaryRepository(db);
    categories = CategoryRepository(db);
    client = TestToolClient(
      ToolContext(
        tags: tagRepo,
        diaries: diaries,
        categories: categories,
        insights: MoodInsightsRepository(db),
        surface: ToolSurface.mcp,
      ),
    );
  });

  test('get_random_diary is registered for both surfaces as a read tool', () {
    final definition = moodiaryTools.singleWhere(
      (tool) => tool.name == 'get_random_diary',
    );
    expect(definition.surfaces, {ToolSurface.mcp, ToolSurface.assistant});
    expect(definition.effect, ToolEffect.read);
    expect(definition.idempotent, isFalse);
    for (final surface in ToolSurface.values) {
      expect(
        toolsFor(surface).where((tool) => tool.name == 'get_random_diary'),
        hasLength(1),
      );
    }
    final properties = definition.input.value['properties'] as Map;
    expect(
      properties.keys,
      containsAll(<String>['excludeIds', 'olderThanDays', 'onThisDay']),
    );
  });

  test('an empty library returns diary: null', () async {
    final result = await client.toolCall('get_random_diary');
    expect(result.data, {'diary': null});
  });

  test('markdown, metadata and media references stay readable', () async {
    final category = await client.newCategory('Journal');
    final tagIds = await tagRepo.ensureTags(['sunrise', 'walk']);
    final content = jsonEncode({
      'type': 'doc',
      'attrs': {'v': 3},
      'content': [
        {
          'type': 'heading',
          'attrs': {'level': 1},
          'content': [
            {'type': 'text', 'text': 'Sunrise'},
          ],
        },
        {
          'type': 'paragraph',
          'content': [
            {
              'type': 'text',
              'text': 'bright words',
              'marks': [
                {'type': 'bold'},
              ],
            },
          ],
        },
        {
          'type': 'image',
          'attrs': {'src': 'image-sun.png', 'name': 'sun.png'},
        },
      ],
    });
    await diaries.insertADiary(
      makeDiary(
        'rich',
        'Sunrise\nbright words',
        content: content,
        tagIds: tagIds,
        categoryId: category,
        mood: DiaryMood.good,
        time: DateTime.utc(2025, 3, 2, 9),
      ),
    );

    final result = await client.toolCall('get_random_diary');
    final diary = result.data['diary'] as Map<String, dynamic>;
    expect(diary.keys.toSet(), {
      'id',
      'time',
      'timeLocal',
      'mood',
      'tags',
      'categoryId',
      'categoryName',
      'markdown',
      'preview',
      'heading',
    });
    expect(diary['id'], 'rich');
    expect(diary['time'], '2025-03-02T09:00:00.000Z');
    expect(diary['mood'], 'good');
    expect(diary['categoryId'], category);
    expect(diary['categoryName'], 'Journal');
    expect(diary['tags'], ['sunrise', 'walk']);
    expect(diary['heading'], 'Sunrise');
    expect(diary['preview'], contains('Sunrise'));
    final markdown = diary['markdown'] as String;
    expect(markdown, contains('# Sunrise'));
    expect(markdown, contains('**bright words**'));
    expect(markdown, contains('![sun.png](image-sun.png)'));
  });

  test('excludeIds skips the diary that was already shown', () async {
    await diaries.insertDiaries([
      makeDiary('a', 'first'),
      makeDiary('b', 'second'),
    ]);
    for (var i = 0; i < 20; i++) {
      final result = await client.toolCall('get_random_diary', {
        'excludeIds': ['a'],
      });
      expect((result.data['diary'] as Map)['id'], 'b');
    }
    final exhausted = await client.toolCall('get_random_diary', {
      'excludeIds': ['a', 'b'],
    });
    expect(exhausted.data, {'diary': null});
  });

  test('onThisDay and olderThanDays follow the tool context clock', () async {
    final now = DateTime(2026, 6, 15, 10);
    final context = ToolContext(
      tags: tagRepo,
      diaries: diaries,
      categories: categories,
      insights: MoodInsightsRepository(db),
      surface: ToolSurface.mcp,
      now: () => now,
    );
    final clocked = TestToolClient(context);
    await diaries.insertDiaries([
      makeDiary('old-match', 'old', time: DateTime(2024, 6, 15, 8)),
      makeDiary('new-match', 'new', time: DateTime(2025, 6, 15, 8)),
      makeDiary('this-year', 'same', time: DateTime(2026, 6, 15, 8)),
      makeDiary('other-day', 'other', time: DateTime(2025, 6, 14, 8)),
    ]);
    final onThisDay = await clocked.toolCall('get_random_diary', {
      'onThisDay': true,
    });
    final picked = onThisDay.data['diary'] as Map;
    expect({'old-match', 'new-match'}, contains(picked['id']));
    final older = await clocked.toolCall('get_random_diary', {
      'olderThanDays': 400,
    });
    expect((older.data['diary'] as Map)['id'], 'old-match');
    final none = await clocked.toolCall('get_random_diary', {
      'onThisDay': true,
      'olderThanDays': 800,
    });
    expect(none.data, {'diary': null});
  });

  test('invalid arguments throw ToolArgumentException', () async {
    for (final arguments in <Map<String, dynamic>>[
      {'olderThanDays': 0},
      {'olderThanDays': -1},
      {'olderThanDays': 1.5},
      {'excludeIds': 'a'},
      {
        'excludeIds': [1],
      },
      {'onThisDay': 'true'},
      {'unknown': true},
    ]) {
      await expectLater(
        client.toolCall('get_random_diary', arguments),
        throwsA(
          isA<ToolArgumentException>().having(
            (error) => error.message,
            'message',
            contains('get_random_diary'),
          ),
        ),
        reason: '$arguments',
      );
    }
    // Omitted and null optional arguments use their defaults.
    expect(
      (await client.toolCall('get_random_diary', {
        'excludeIds': null,
        'olderThanDays': null,
        'onThisDay': null,
      })).data,
      {'diary': null},
    );
  });
}
