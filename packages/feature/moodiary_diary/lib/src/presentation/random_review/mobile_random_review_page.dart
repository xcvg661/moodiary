import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:moodiary_components/moodiary_components.dart';
import 'package:moodiary_data/moodiary_data.dart';
import 'package:moodiary_editor/moodiary_editor.dart';
import 'package:moodiary_i18n/moodiary_i18n.dart';
import 'package:moodiary_logging/moodiary_logging.dart';
import 'package:moodiary_models/moodiary_models.dart';
import 'package:moodiary_router/moodiary_router.dart';

/// Shows one random visible diary at a time and lets the reader draw another.
///
/// The ids drawn in this session are remembered; once they are all used a new
/// round starts from the whole library.
class MobileRandomReviewPage extends ConsumerStatefulWidget {
  const MobileRandomReviewPage({super.key});

  @override
  ConsumerState<MobileRandomReviewPage> createState() =>
      _MobileRandomReviewPageState();
}

class _MobileRandomReviewPageState
    extends ConsumerState<MobileRandomReviewPage> {
  final _editor = MoodiaryEditorController();
  final Set<String> _seen = <String>{};

  Diary? _diary;
  bool _loading = true;
  bool _switching = false;
  bool _failed = false;
  int _token = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _token++;
    super.dispose();
  }

  Future<void> _load() async {
    final request = ++_token;
    try {
      final repository = ref.read(diaryRepositoryProvider);
      var diary = await repository.getRandomDiary(excludeIds: _seen.toList());
      var completedRound = false;
      if (diary == null && _seen.isNotEmpty) {
        _seen.clear();
        diary = await repository.getRandomDiary();
        completedRound = diary != null;
      }
      if (!mounted || request != _token) return;
      if (diary != null) _seen.add(diary.id);
      setState(() {
        _diary = diary;
        _loading = false;
        _switching = false;
        _failed = false;
      });
      if (completedRound) {
        toast.info(message: context.l10n.diary.randomReviewRoundDone);
      }
    } catch (error, stackTrace) {
      logger.e(
        'Random review load failed',
        error: error,
        stackTrace: stackTrace,
      );
      if (!mounted || request != _token) return;
      setState(() {
        _loading = false;
        _switching = false;
        _failed = _diary == null;
      });
      if (_diary != null) {
        toast.error(message: context.l10n.diary.randomReviewLoadFailed);
      }
    }
  }

  void _next() {
    if (_switching) return;
    setState(() => _switching = true);
    _load();
  }

  void _retry() {
    setState(() {
      _loading = true;
      _failed = false;
    });
    _load();
  }

  @override
  Widget build(BuildContext context) {
    return MScaffold(
      appBar: MAppBar(title: Text(context.l10n.diary.randomReview)),
      body: _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    final l10n = context.l10n;
    final diary = _diary;
    if (_loading && diary == null) {
      return const Center(child: MSpinner());
    }
    if (_failed && diary == null) {
      return Center(
        child: MEmptyState(
          icon: LucideIcons.cloudOff,
          title: l10n.diary.randomReviewLoadFailed,
          action: MButton(
            label: l10n.common.retry,
            icon: const Icon(LucideIcons.refreshCw),
            onPressed: _retry,
          ),
        ),
      );
    }
    if (diary == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: MEmptyState(
            icon: LucideIcons.shuffle,
            title: l10n.diary.randomReviewEmpty,
            description: l10n.diary.randomReviewEmptyHint,
            action: MButton(
              label: l10n.diary.writeFirstDiary,
              icon: const Icon(LucideIcons.plus),
              onPressed: () => const NewDiaryRoute().push(context),
            ),
          ),
        ),
      );
    }
    return _buildReview(context, diary);
  }

  Widget _buildReview(BuildContext context, Diary diary) {
    final l10n = context.l10n;
    final theme = context.theme;
    final colors = theme.colors;
    final typo = theme.typography;
    final tags = resolveTagNames(
      diary.tagIds,
      ref.watch(tagsByIdProvider).value ?? const {},
    );
    String? categoryName;
    for (final category
        in ref.watch(orderedCategoriesProvider).value ?? const <Category>[]) {
      if (category.id == diary.categoryId) {
        categoryName = category.categoryName;
        break;
      }
    }
    final mood = diary.mood;
    return Column(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: .stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 10),
                child: Column(
                  crossAxisAlignment: .start,
                  children: [
                    Row(
                      children: [
                        Icon(
                          LucideIcons.calendarDays,
                          size: 15,
                          color: colors.textMuted,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            formatEditorDateTime(context, diary.time),
                            style: typo.bodySmall.textMuted,
                          ),
                        ),
                        if (categoryName != null)
                          Text(categoryName, style: typo.labelSmall.textMuted),
                      ],
                    ),
                    if (mood != null || tags.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 12,
                        runSpacing: 6,
                        crossAxisAlignment: .center,
                        children: [
                          if (mood != null)
                            Row(
                              mainAxisSize: .min,
                              children: [
                                MoodGlyph(mood: mood, size: 18),
                                const SizedBox(width: 5),
                                Text(
                                  mood.label(context),
                                  style: typo.bodyMedium.text,
                                ),
                              ],
                            ),
                          for (final tag in tags)
                            Text(
                              '#${tag.name}',
                              style: typo.bodyMedium.textMuted,
                            ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              MDivider(color: colors.divider),
              Expanded(
                child: EditorBody(
                  key: ValueKey(diary.id),
                  type: DiaryType.fromValue(diary.type),
                  initialContent: diary.content,
                  initialContentText: diary.contentText,
                  editable: false,
                  editorController: _editor,
                  showBottomToolbar: false,
                  compactHeader: true,
                  onChanged: (_, _) {},
                  onOpenDiaryLink: (id) =>
                      DiaryRoute(diaryId: id).push(context),
                ),
              ),
            ],
          ),
        ),
        MDivider(color: colors.divider),
        Padding(
          padding: EdgeInsets.fromLTRB(
            16,
            10,
            16,
            10 + MediaQuery.paddingOf(context).bottom,
          ),
          child: Row(
            children: [
              Expanded(
                child: MButton(
                  label: l10n.diary.randomReviewAnother,
                  icon: const Icon(LucideIcons.shuffle),
                  busy: _switching,
                  onPressed: _switching ? null : _next,
                  expand: true,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: MButton(
                  label: l10n.diary.randomReviewOpen,
                  variant: .tonal,
                  icon: const Icon(LucideIcons.arrowUpRight),
                  onPressed: () => DiaryRoute(diaryId: diary.id).push(context),
                  expand: true,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
