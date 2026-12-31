library;

import 'package:flutter/foundation.dart' show internal;
import 'package:json_schema_builder/json_schema_builder.dart';
import 'package:moodiary_content/moodiary_content.dart';
import 'package:moodiary_data/moodiary_data.dart';

import '../ops/diary_display.dart';
import 'arguments.dart';
import 'diary_payloads.dart';
import 'output_schemas.dart';
import 'schemas.dart';
import 'tool_def.dart';

@internal
final List<ToolDef> randomTools = [
  ToolDef<_GetRandomDiaryInput>(
    name: 'get_random_diary',
    title: 'Get a random diary',
    description:
        'Return one random visible diary (recycled diaries are never returned), '
        'or diary: null when nothing matches. Optional filters narrow the pool: '
        'excludeIds skips ids already shown, olderThanDays keeps diaries at '
        'least that many days old, and onThisDay keeps only diaries from the '
        'same month and day in an earlier year. The diary has its metadata '
        'plus the full body as markdown (media kept as ![name](src)), a short '
        'plain-text preview and the lead heading. Call it again with the '
        'returned id added to excludeIds for another pick.',
    input: S.object(
      properties: {
        'excludeIds': nullableSchema(
          S.list(
            items: S.string(),
            description:
                'Diary ids to skip, for example entries already returned in '
                'this session. Omit for the first pick.',
          ),
          JsonType.list,
        ),
        'olderThanDays': nullableSchema(
          S.integer(
            minimum: 1,
            description:
                'Only return diaries at least this many days old (1 or more). '
                'Omit for no age filter.',
          ),
          JsonType.int,
        ),
        'onThisDay': nullableSchema(
          schemaWithDefault(
            S.boolean(
              description:
                  'true returns only diaries from the same month and day in '
                  'an earlier year. Defaults to false.',
            ),
            false,
          ),
          JsonType.boolean,
        ),
      },
      additionalProperties: false,
    ),
    surfaces: const {ToolSurface.mcp, ToolSurface.assistant},
    effect: ToolEffect.read,
    idempotent: false,
    output: _getRandomDiaryOutput,
    parse: _parseGetRandomDiary,
    run: _getRandomDiary,
  ),
];

typedef _GetRandomDiaryInput = ({
  List<String> excludeIds,
  int? olderThanDays,
  bool onThisDay,
});

_GetRandomDiaryInput _parseGetRandomDiary(Map<String, Object?> raw) {
  final args = ToolArguments('get_random_diary', raw);
  return (
    excludeIds: args.optionalStringList('excludeIds') ?? const <String>[],
    olderThanDays: (raw['olderThanDays'] as num?)?.toInt(),
    onThisDay: args.optionalBool('onThisDay') ?? false,
  );
}

Future<ToolResult> _getRandomDiary(
  _GetRandomDiaryInput input,
  ToolContext ctx,
) async {
  final diary = await ctx.diaries.getRandomDiary(
    excludeIds: input.excludeIds,
    olderThanDays: input.olderThanDays,
    onThisDay: input.onThisDay,
    now: ctx.now(),
  );
  if (diary == null) return const ToolResult({'diary': null});
  final names = await categoryNames(ctx.categories);
  final tags = await ctx.tags.getTagsByIds(diary.tagIds);
  return ToolResult({
    'diary': {
      'id': diary.id,
      'time': isoUtc(diary.time),
      'timeLocal': isoLocal(diary.time),
      'mood': diary.mood?.name,
      'tags': [for (final tag in resolveTagNames(diary.tagIds, tags)) tag.name],
      'categoryId': diary.categoryId,
      'categoryName': names[diary.categoryId],
      'markdown': truncate(diaryToMarkdown(diary), ctx.bodyChars),
      'preview': diarySnippet(diary.contentText, maxChars: 60),
      'heading': TiptapContent.extractLeadHeading(diary.content),
    },
  });
}

final _randomDiaryOutput = objectSchema({
  'id': stringOutputSchema,
  'time': stringOutputSchema,
  'timeLocal': stringOutputSchema,
  'mood': nullableStringOutputSchema,
  'tags': listOutputSchema(stringOutputSchema),
  'categoryId': nullableStringOutputSchema,
  'categoryName': nullableStringOutputSchema,
  'markdown': stringOutputSchema,
  'preview': stringOutputSchema,
  'heading': stringOutputSchema,
});

final _getRandomDiaryOutput = objectSchema({
  'diary': S.combined(oneOf: [_randomDiaryOutput, S.nil()]),
});
