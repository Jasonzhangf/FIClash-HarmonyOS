import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/features/form/form.dart';
import 'package:fl_clash/l10n/l10n.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

String _adBlockSourceName(AppLocalizations l10n, AdBlockSource source) {
  if (source.name.isNotEmpty) {
    return source.name;
  }
  return switch (source.type) {
    AdBlockSourceType.builtin => l10n.adBlockSourceBuiltin,
    AdBlockSourceType.extras => l10n.adBlockSourceExtra,
    AdBlockSourceType.subscription => l10n.adBlockAddSubscription,
    AdBlockSourceType.local => l10n.adBlockImportLocal,
  };
}

Glyph _adBlockSourceGlyph(AdBlockSource source) {
  return switch (source.type) {
    AdBlockSourceType.builtin => AppGlyphs.block,
    AdBlockSourceType.subscription => AppGlyphs.cloudDownload,
    AdBlockSourceType.local => AppGlyphs.importFile,
    AdBlockSourceType.extras => AppGlyphs.addCircle,
  };
}

class AdBlockToggleItem extends ConsumerWidget {
  const AdBlockToggleItem({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.appLocalizations;
    final enabled = ref.watch(
      appSettingProvider.select((state) => state.adBlock),
    );
    final status = ref.watch(adBlockActionProvider);
    return ListItem.toggle(
      leading: const GlyphIcon(AppGlyphs.block),
      title: Text(l10n.adBlocking),
      subtitle: _subtitle(l10n, status, enabled),
      value: enabled,
      onChanged: (value) => ref
          .read(appSettingProvider.notifier)
          .update((state) => state.copyWith(adBlock: value)),
    );
  }

  Widget? _subtitle(AppLocalizations l10n, AdBlockStatus status, bool enabled) {
    if (!enabled) {
      return null;
    }
    if (status.error case final error?) {
      return Text(error);
    }
    final updatedAt = status.updatedAt;
    return updatedAt == null
        ? Text(l10n.adBlockingDesc)
        : LastUpdateTimeText(lastUpdateDate: updatedAt, compact: true);
  }
}

class AdBlockRefreshItem extends ConsumerWidget {
  const AdBlockRefreshItem({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.appLocalizations;
    final updating = ref.watch(isUpdatingProvider(adBlockUpdatingKey));
    final status = ref.watch(adBlockActionProvider);
    return ListItem(
      leading: const GlyphIcon(AppGlyphs.refresh),
      title: Text(l10n.adBlockRefresh),
      subtitle: Text(status.error ?? l10n.adBlockingDesc),
      trailing: updating ? const ActivityIndicator(size: 20) : null,
      onTap: updating
          ? null
          : () => unawaited(ref.read(adBlockActionProvider.notifier).refresh()),
    );
  }
}

class AdBlockSourcesView extends ConsumerWidget {
  const AdBlockSourcesView({super.key});

  Future<void> _handleAddSubscription(
    BuildContext context,
    WidgetRef ref,
  ) async {
    final l10n = context.appLocalizations;
    final sources = ref.read(adBlockActionProvider).sources;
    final res = await showNamedUrlForm(
      context,
      title: l10n.adBlockAddSubscription,
      labelValidator: (value) {
        final name = value?.trim() ?? '';
        if (name.isEmpty) {
          return l10n.emptyTip(l10n.name);
        }
        if (sources.any((source) => _adBlockSourceName(l10n, source) == name)) {
          return l10n.existsTip(l10n.name);
        }
        return null;
      },
      urlValidator: (value) {
        final url = value?.trim() ?? '';
        if (url.isEmpty) {
          return l10n.emptyTip(l10n.url);
        }
        if (!url.isUrl) {
          return l10n.urlTip(l10n.url);
        }
        if (sources.any(
          (source) =>
              source.type == AdBlockSourceType.subscription &&
              source.url == url,
        )) {
          return l10n.existsTip(l10n.url);
        }
        return null;
      },
    );
    if (res == null || !context.mounted) {
      return;
    }
    await ref
        .read(adBlockActionProvider.notifier)
        .addSubscription(name: res.label, url: res.url);
  }

  Future<void> _handleImportLocal(BuildContext context, WidgetRef ref) async {
    final file = await globalState.safeRun(picker.pickerFile);
    if (file == null || !context.mounted) {
      return;
    }
    final content = utf8.decode(await file.readBytes(), allowMalformed: true);
    if (!context.mounted) {
      return;
    }
    await ref
        .read(adBlockActionProvider.notifier)
        .importLocalFile(file.name, content);
  }

  Future<void> _handleExportBackup(BuildContext context, WidgetRef ref) async {
    final l10n = context.appLocalizations;
    await globalState.safeRun(() async {
      final content = await ref
          .read(adBlockActionProvider.notifier)
          .backupContent();
      final bytes = Uint8List.fromList(utf8.encode(content));
      final uri = await picker.saveFile(adBlockBackupFileName, bytes);
      if (uri != null) {
        dialogs.showBanner(l10n.adBlockBackupExported);
      }
    });
  }

  Future<void> _handleRestoreBackup(BuildContext context, WidgetRef ref) async {
    final file = await globalState.safeRun(picker.pickerFile);
    if (file == null || !context.mounted) {
      return;
    }
    final content = utf8.decode(await file.readBytes(), allowMalformed: true);
    if (!context.mounted) {
      return;
    }
    await ref
        .read(adBlockActionProvider.notifier)
        .restoreBackup(file.name, content);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.appLocalizations;
    final sources = ref.watch(
      adBlockActionProvider.select((state) => state.sources),
    );
    final updating = ref.watch(isUpdatingProvider(adBlockUpdatingKey));
    final actions = [
      ListItem(
        leading: const GlyphIcon(AppGlyphs.add),
        title: Text(l10n.adBlockAddSubscription),
        onTap: () => unawaited(_handleAddSubscription(context, ref)),
      ),
      ListItem(
        leading: const GlyphIcon(AppGlyphs.importFile),
        title: Text(l10n.adBlockImportLocal),
        onTap: () => unawaited(_handleImportLocal(context, ref)),
      ),
      ListItem(
        leading: const GlyphIcon(AppGlyphs.export),
        title: Text(l10n.adBlockExportBackup),
        onTap: () => unawaited(_handleExportBackup(context, ref)),
      ),
      ListItem(
        leading: const GlyphIcon(AppGlyphs.backupRestore),
        title: Text(l10n.adBlockRestoreBackup),
        onTap: () => unawaited(_handleRestoreBackup(context, ref)),
      ),
    ];
    return Scaffold(
      title: l10n.adBlockSources,
      iconActions: [
        IconButtonData(
          glyph: AppGlyphs.sync,
          tooltip: l10n.update,
          isLoading: updating,
          onPressed: updating
              ? null
              : () => unawaited(
                  ref.read(adBlockActionProvider.notifier).refresh(),
                ),
        ),
      ],
      body: CustomScrollView(
        slivers: [
          SliverPadding(
            padding: EdgeInsets.fromLTRB(
              16,
              context.contentTopPadding,
              16,
              16 + context.bottomInset,
            ),
            sliver: SliverMainAxisGroup(
              slivers: [
                generateSliverSection<AdBlockSource>(
                  items: sources,
                  itemBuilder: (source) => _AdBlockSourceItem(source: source),
                ),
                SliverToBoxAdapter(
                  child: generateSection(items: actions, last: true),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _AdBlockSourceItem extends ConsumerWidget {
  const _AdBlockSourceItem({required this.source});

  final AdBlockSource source;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.appLocalizations;
    final updatedAt = source.updatedAt;
    return ListItem(
      leading: GlyphIcon(_adBlockSourceGlyph(source)),
      title: Text(_adBlockSourceName(l10n, source)),
      subtitle: Wrap(
        spacing: 6,
        runSpacing: 2,
        children: [
          Text(l10n.adBlockSourceCount(source.count)),
          if (updatedAt != null)
            LastUpdateTimeText(lastUpdateDate: updatedAt, compact: true),
        ],
      ),
      trailing: Switch(
        value: source.enabled,
        onChanged: (value) => unawaited(
          ref
              .read(adBlockActionProvider.notifier)
              .setSourceEnabled(source.id, value),
        ),
      ),
      onTap: () => unawaited(
        BaseNavigator.push<void>(
          context,
          _AdBlockSourceRulesView(sourceId: source.id),
        ),
      ),
    );
  }
}

class _AdBlockSourceRulesView extends ConsumerStatefulWidget {
  const _AdBlockSourceRulesView({required this.sourceId});

  final String sourceId;

  @override
  ConsumerState<_AdBlockSourceRulesView> createState() =>
      _AdBlockSourceRulesViewState();
}

class _AdBlockSourceRulesViewState
    extends ConsumerState<_AdBlockSourceRulesView> {
  List<String>? _domains;
  var _query = '';

  @override
  void initState() {
    super.initState();
    unawaited(_loadDomains());
  }

  Future<void> _loadDomains() async {
    final domains = await ref
        .read(adBlockActionProvider.notifier)
        .domainsOfSource(widget.sourceId);
    if (!mounted) {
      return;
    }
    setState(() => _domains = domains);
  }

  Future<void> _updateSource() async {
    await ref
        .read(adBlockActionProvider.notifier)
        .updateSource(widget.sourceId);
    await _loadDomains();
  }

  Future<void> _removeSource(AdBlockSource source) async {
    final l10n = context.appLocalizations;
    final res = await dialogs.showMessage(
      title: l10n.tip,
      message: TextSpan(text: l10n.deleteTip(_adBlockSourceName(l10n, source))),
      destructive: true,
      confirmText: l10n.delete,
    );
    if (res != true || !mounted) {
      return;
    }
    final removed = await ref
        .read(adBlockActionProvider.notifier)
        .removeSource(widget.sourceId);
    if (removed && mounted) {
      Navigator.of(context).pop();
    }
  }

  String? _validateDomain(String? value, {String? except}) {
    final l10n = context.appLocalizations;
    final domain = value?.trim().toLowerCase() ?? '';
    if (domain.isEmpty) {
      return l10n.emptyTip(l10n.domain);
    }
    if (!isValidAdBlockDomain(domain)) {
      return l10n.adBlockDomainInvalid(domain);
    }
    if (domain != except && (_domains ?? const []).contains(domain)) {
      return l10n.adBlockDomainExists(domain);
    }
    return null;
  }

  Future<void> _addDomain() async {
    final l10n = context.appLocalizations;
    final domain = await dialogs.showCommonDialog<String>(
      child: InputDialog(
        title: l10n.add,
        value: '',
        labelText: l10n.domain,
        maxLength: TextInputLimits.domain,
        validator: (value) => _validateDomain(value),
      ),
    );
    if (domain == null || !mounted) {
      return;
    }
    final added = await ref
        .read(adBlockActionProvider.notifier)
        .addSourceDomain(widget.sourceId, domain);
    if (added) {
      await _loadDomains();
    }
  }

  Future<void> _editDomain(String domain) async {
    final l10n = context.appLocalizations;
    final next = await dialogs.showCommonDialog<String>(
      child: InputDialog(
        title: l10n.edit,
        value: domain,
        labelText: l10n.domain,
        maxLength: TextInputLimits.domain,
        validator: (value) => _validateDomain(value, except: domain),
      ),
    );
    if (next == null || !mounted) {
      return;
    }
    final edited = await ref
        .read(adBlockActionProvider.notifier)
        .editSourceDomain(widget.sourceId, domain, next);
    if (edited) {
      await _loadDomains();
    }
  }

  Future<void> _deleteDomain(String domain) async {
    final l10n = context.appLocalizations;
    final res = await dialogs.showMessage(
      title: l10n.tip,
      message: TextSpan(text: l10n.deleteTip(l10n.domain)),
      destructive: true,
      confirmText: l10n.delete,
    );
    if (res != true || !mounted) {
      return;
    }
    final removed = await ref
        .read(adBlockActionProvider.notifier)
        .removeSourceDomain(widget.sourceId, domain);
    if (removed) {
      await _loadDomains();
    }
  }

  List<String> _visibleDomains() {
    final domains = _domains ?? const <String>[];
    if (_query.trim().isEmpty) {
      return domains;
    }
    final query = SearchQuery(_query);
    return domains.where((domain) => query.matches([domain])).toList();
  }

  Widget _buildDomain(String domain, int index, int count) {
    final l10n = context.appLocalizations;
    return ItemPositionProvider(
      position: ItemPosition.get(index, count),
      child: DecorationListItem(
        title: Text(domain, maxLines: 1, overflow: TextOverflow.ellipsis),
        onPressed: () => unawaited(_editDomain(domain)),
        trailing: IconButton(
          tooltip: l10n.delete,
          icon: const GlyphIcon(AppGlyphs.delete),
          onPressed: () => unawaited(_deleteDomain(domain)),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.appLocalizations;
    final sources = ref.watch(
      adBlockActionProvider.select((state) => state.sources),
    );
    final source = sources
        .where((source) => source.id == widget.sourceId)
        .firstOrNull;
    final domains = _visibleDomains();
    return Scaffold(
      title: source == null
          ? l10n.adBlockSources
          : _adBlockSourceName(l10n, source),
      searchState: AppBarSearchState(
        onSearch: (query) => setState(() => _query = query),
      ),
      actions: [
        IconButton(
          tooltip: l10n.add,
          onPressed: () => unawaited(_addDomain()),
          icon: const GlyphIcon(AppGlyphs.addCircle),
        ),
      ],
      iconActions: [
        IconButtonData(
          glyph: AppGlyphs.sync,
          tooltip: l10n.update,
          onPressed: () => unawaited(_updateSource()),
        ),
        if (source?.isRemovable == true)
          IconButtonData(
            glyph: AppGlyphs.delete,
            tooltip: l10n.delete,
            onPressed: () => unawaited(_removeSource(source!)),
          ),
      ],
      body: Builder(
        builder: (context) => _domains == null
            ? const Center(child: ActivityIndicator())
            : PrismListView(
                padding: EdgeInsets.fromLTRB(
                  16,
                  context.contentTopPadding,
                  16,
                  16 + context.bottomInset,
                ),
                itemCount: domains.length,
                itemBuilder: (_, index) =>
                    _buildDomain(domains[index], index, domains.length),
              ),
      ),
    );
  }
}
