import 'dart:async';
import 'dart:io';

import 'package:fl_clash/plugins/app.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:rust_api/link.dart';
import 'package:url_launcher/url_launcher.dart';

import 'constant.dart';
import 'protocol.dart';
import 'string.dart';
import 'system.dart';

String? profileUrlFromQrCodes(Iterable<String?> values) {
  for (final value in values) {
    final text = value?.trim();
    if (text == null || text.isEmpty) {
      continue;
    }
    if (text.isUrl || text.isShareLink) {
      return text;
    }
    final uri = Uri.tryParse(text);
    if (uri == null || !protocolSchemes.contains(uri.scheme)) {
      continue;
    }
    final url = _installConfigUrl(uri);
    if (url != null) {
      return url;
    }
  }
  return null;
}

final _linkControlChars = RegExp(r'[\x00-\x1F\x7F\u202A-\u202E\u2066-\u2069]');

String? _installConfigUrl(Uri uri) {
  if (uri.host != 'install-config') {
    return null;
  }
  final url = uri.queryParameters['url']?.trim();
  if (url == null ||
      url.isEmpty ||
      _linkControlChars.hasMatch(url) ||
      !(url.isUrl || url.isShareLink)) {
    return null;
  }
  return url;
}

const _linkChannel = MethodChannel('$packageName/link');

/// The links Android hands MainActivity. The plugin holds those that come
/// before `takeLinks` and pushes the rest, holding again any nobody takes.
@visibleForTesting
Stream<Uri> androidLinks([MethodChannel channel = _linkChannel]) {
  late final StreamController<Uri> controller;
  void add(Object? link) {
    final uri = link is String ? Uri.tryParse(link) : null;
    if (uri != null) {
      controller.add(uri);
    }
  }

  controller = StreamController<Uri>(
    onListen: () async {
      channel.setMethodCallHandler((call) async {
        if (call.method != 'link') {
          throw MissingPluginException();
        }
        add(call.arguments);
      });
      final pending = await channel.invokeListMethod<String>('takeLinks');
      pending?.forEach(add);
    },
    onCancel: () {
      channel.setMethodCallHandler(null);
      return controller.close();
    },
  );
  return controller.stream;
}

/// The links the OHOS host holds: those it collected before the listener was
/// ready, then each new one while it stays ready.
Stream<Uri> ohosLinks() {
  late final StreamController<Uri> controller;
  void add(String? link) {
    final uri = link == null ? null : Uri.tryParse(link);
    if (uri != null) {
      controller.add(uri);
    }
  }

  controller = StreamController<Uri>(
    onListen: () async {
      app?.onAppLink = (link) async => add(link);
      while (true) {
        final pending = await app?.consumePendingLink();
        if (pending == null || pending.isEmpty) {
          break;
        }
        add(pending);
      }
      await app?.updateAppLinkListenerReady(true);
    },
    onCancel: () {
      app?.onAppLink = null;
      return controller.close();
    },
  );
  return controller.stream;
}

Future<bool> launchExternalUrl(Uri uri) async {
  if (system.isOhos) {
    return await app?.openExternalUrl(uri.toString()) ?? false;
  }
  return launchUrl(uri);
}

class LinkManager {
  static LinkManager? _instance;
  StreamSubscription? subscription;

  LinkManager._internal();

  @visibleForTesting
  Stream<Uri> Function() uriLinkStream = () => Platform.isAndroid
      ? androidLinks()
      : system.isOhos
      ? ohosLinks()
      : desktopLinks();

  Future<void> initAppLinksListen(
    Function(String url) installConfigCallBack,
  ) async {
    destroy();
    subscription = uriLinkStream().listen((uri) {
      _handle(uri, installConfigCallBack);
    });
  }

  void _handle(Uri uri, Function(String url) installConfigCallBack) {
    if (!protocolSchemes.contains(uri.scheme)) {
      return;
    }

    final url = _installConfigUrl(uri);
    if (url != null) {
      installConfigCallBack(url);
    }
  }

  void destroy() {
    if (subscription != null) {
      subscription?.cancel();
      subscription = null;
    }
  }

  factory LinkManager() {
    _instance ??= LinkManager._internal();
    return _instance!;
  }
}

final linkManager = LinkManager();
